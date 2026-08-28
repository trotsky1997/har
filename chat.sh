#!/usr/bin/env bash

__HAR_ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
source "$__HAR_ROOT/oop.bash"
source "$__HAR_ROOT/types.bash"

function __har_usage {
	printf 'usage: %s [session]\n       %s resume <session>\n       %s fork <source> <target>\n' \
		"$0" "$0" "$0" >&2
	exit 2
}

__HAR_MODE=open
__HAR_FORK_SOURCE=
case $# in
	0) __HAR_SESSION=${AGENT_SESSION:-default} ;;
	1)
		[[ $1 != resume && $1 != fork ]] || __har_usage
		__HAR_SESSION=$1
		;;
	2)
		[[ $1 == resume ]] || __har_usage
		__HAR_MODE=resume
		__HAR_SESSION=$2
		;;
	3)
		[[ $1 == fork ]] || __har_usage
		__HAR_MODE=fork
		__HAR_FORK_SOURCE=$2
		__HAR_SESSION=$3
		;;
	*) __har_usage ;;
esac
[[ $__HAR_SESSION =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] \
	|| {
		printf 'invalid session name: %s\n' "$__HAR_SESSION" >&2
		exit 2
	}
if [[ $__HAR_MODE == fork ]]; then
	[[ $__HAR_FORK_SOURCE =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] \
		|| {
			printf 'invalid session name: %s\n' "$__HAR_FORK_SOURCE" >&2
			exit 2
		}
	[[ $__HAR_FORK_SOURCE != "$__HAR_SESSION" ]] \
		|| {
			printf 'fork source and target must differ\n' >&2
			exit 2
		}
fi
__HAR_AGENT_HOME=${AGENT_HOME:-"$PWD/.agent"}
if ! command mkdir -p -- \
	"$__HAR_AGENT_HOME/session" \
	"$__HAR_AGENT_HOME/bin" \
	"$__HAR_AGENT_HOME/config"; then
	printf 'failed to initialize agent directory: %s\n' "$__HAR_AGENT_HOME" >&2
	exit 1
fi
__HAR_AGENT_HOME=$(cd -- "$__HAR_AGENT_HOME" && pwd)
__HAR_SESSION_DIR="$__HAR_AGENT_HOME/session/$__HAR_SESSION"
__HAR_FORK_SOURCE_DIR=
if [[ $__HAR_MODE == resume ]]; then
	[[ -f $__HAR_SESSION_DIR/messages.json ]] \
		|| {
			printf 'session not found: %s\n' "$__HAR_SESSION" >&2
			exit 1
		}
elif [[ $__HAR_MODE == fork ]]; then
	__HAR_FORK_SOURCE_DIR="$__HAR_AGENT_HOME/session/$__HAR_FORK_SOURCE"
	[[ -f $__HAR_FORK_SOURCE_DIR/messages.json ]] \
		|| {
			printf 'session not found: %s\n' "$__HAR_FORK_SOURCE" >&2
			exit 1
		}
	[[ ! -e $__HAR_SESSION_DIR/messages.json && ! -e $__HAR_SESSION_DIR/prompt.json ]] \
		|| {
			printf 'session already exists: %s\n' "$__HAR_SESSION" >&2
			exit 1
		}
fi
command mkdir -p -- "$__HAR_SESSION_DIR" \
	|| {
		printf 'failed to initialize session directory: %s\n' "$__HAR_SESSION" >&2
		exit 1
	}
__HAR_CONFIG=${AGENT_CONFIG:-"$__HAR_AGENT_HOME/config/agent.json"}
AGENT_HOME=$__HAR_AGENT_HOME
AGENT_SESSION=$__HAR_SESSION
AGENT_CONFIG=$__HAR_CONFIG
PATH="${PATH:+$PATH:}$AGENT_HOME/bin"
export AGENT_HOME AGENT_SESSION AGENT_CONFIG PATH

for __HAR_DEPENDENCY in curl jq base64 mktemp flock; do
	command -v "$__HAR_DEPENDENCY" >/dev/null 2>&1 \
		|| {
			printf 'missing dependency: %s\n' "$__HAR_DEPENDENCY" >&2
			exit 1
		}
done

function __har_write_default_config {
	local target=$1
	# The generated prompt intentionally names runtime shell variables literally.
	# shellcheck disable=SC2016
	local next system='You are a coding assistant. Use read to inspect files, write to create or replace complete files, edit for exact text replacements, and bash for persistent shell commands. Tool code is sourced at the top level of the persistent harness shell: variables, declare bindings, sourced .bash modules, functions, cwd, exports, and background jobs survive across calls in this process. Across harness restarts, messages and files persist, but shell variables, functions, cwd, file descriptors, and job handles do not; verify or recreate live resources before use. Persistent files belong under $AGENT_HOME: reusable commands go in $AGENT_HOME/bin, which is already on PATH; session history is managed by the harness; configuration lives in $AGENT_HOME/config. Paths for read, write, and edit are relative to the current working directory unless absolute. Use read offset and limit for large files. Use edit with edits:[{oldText,newText}], where each oldText must match exactly once. Check failures explicitly. For structured errors use try command... catch handler..., where catch receives status, type, message; use throw Type message status inside try. Runtime validation is available with model Name; Name field field_name string|int|number|bool|json [optional] [default value] [min n] [max n] [pattern regex], or Name field field_name enum '"'"'a|b'"'"'; Name parse input_assoc output_assoc throws ValidationError, while Name safe_parse input_assoc output_assoc returns nonzero and fills MODEL_ERRORS. Outside try, use return with a nonzero status to abort the current tool call. Never use exit or set -e. Start localhost servers in the background, redirect their logs to files, and print their URL. Split long implementations across multiple complete tool calls. The __HAR_, _OOP_, and _MODEL_ namespaces belong to the harness but remain directly accessible.'
	next=$(command mktemp "$target.next.XXXXXXXX") || return
	if command jq -cn --arg system "$system" '{
		api_url:"https://mintcn.macaron.xin/v1/chat/completions",
		model:"macaron-v1-coding-venti",
		system:$system,
		tools:[
			{
				type:"function",
				function:{
					name:"bash",
					description:"Execute Bash at the top level of the persistent harness shell.",
					parameters:{
						type:"object",
						properties:{code:{
							type:"string",
							description:"Bash code to execute in the harness shell."
						}},
						required:["code"],
						additionalProperties:false
					}
				}
			},
			{
				type:"function",
				function:{
					name:"read",
					description:"Read a text file. Paths are relative to the current working directory unless absolute.",
					parameters:{
						type:"object",
						properties:{
							path:{type:"string",description:"Path to the file to read."},
							offset:{type:"integer",minimum:1,description:"1-indexed line to start reading from."},
							limit:{type:"integer",minimum:0,description:"Maximum number of lines to read."}
						},
						required:["path"],
						additionalProperties:false
					}
				}
			},
			{
				type:"function",
				function:{
					name:"write",
					description:"Create or overwrite a text file, creating parent directories as needed.",
					parameters:{
						type:"object",
						properties:{
							path:{type:"string",description:"Path to the file to write."},
							content:{type:"string",description:"Complete file contents."}
						},
						required:["path","content"],
						additionalProperties:false
					}
				}
			},
			{
				type:"function",
				function:{
					name:"edit",
					description:"Edit a text file with exact replacements. Every edits[].oldText must match exactly once in the original file.",
					parameters:{
						type:"object",
						properties:{
							path:{type:"string",description:"Path to the file to edit."},
							edits:{
								type:"array",
								minItems:1,
								items:{type:"object",properties:{
									oldText:{type:"string",description:"Exact text to replace; must be unique."},
									newText:{type:"string",description:"Replacement text."}
								},required:["oldText","newText"],additionalProperties:false}
							}
						},
						required:["path","edits"],
						additionalProperties:false
					}
				}
			}
		]
	}' >"$next" && command mv -f -- "$next" "$target"; then
		return 0
	fi
	command rm -f -- "$next"
	return 1
}

if [[ ! -e $__HAR_CONFIG ]] && ! __har_write_default_config "$__HAR_CONFIG"; then
	printf 'failed to initialize agent config: %s\n' "$__HAR_CONFIG" >&2
	exit 1
fi
unset -f __har_write_default_config

__HAR_LOCK_READY="$__HAR_SESSION_DIR/.lock.ready.$$"
__HAR_LOCK_STOP="$__HAR_SESSION_DIR/.lock.stop.$$"
__HAR_LOCK_GUARD_PID=
function __har_release_lock {
	if [[ -n $__HAR_LOCK_GUARD_PID ]]; then
		: >"$__HAR_LOCK_STOP"
		builtin wait "$__HAR_LOCK_GUARD_PID" 2>/dev/null || :
		__HAR_LOCK_GUARD_PID=
	fi
	command rm -f -- "$__HAR_LOCK_READY" "$__HAR_LOCK_STOP"
}
trap __har_release_lock EXIT

# This is a script for the child Bash process, not text expanded by this shell.
# shellcheck disable=SC2016
command flock -n -o "$__HAR_SESSION_DIR/.lock" bash -c '
	ready=$1 stop=$2 parent=$3
	: >"$ready" || exit 1
	while kill -0 "$parent" 2>/dev/null && [[ ! -e $stop ]]; do
		sleep 0.05
	done
' _ "$__HAR_LOCK_READY" "$__HAR_LOCK_STOP" "$$" &
__HAR_LOCK_GUARD_PID=$!
for ((__HAR_LOCK_ATTEMPT = 0; __HAR_LOCK_ATTEMPT < 100; __HAR_LOCK_ATTEMPT++)); do
	[[ -e $__HAR_LOCK_READY ]] && break
	builtin kill -0 "$__HAR_LOCK_GUARD_PID" 2>/dev/null || break
	command sleep 0.01
done
if [[ ! -e $__HAR_LOCK_READY ]]; then
	builtin wait "$__HAR_LOCK_GUARD_PID" 2>/dev/null || :
	__HAR_LOCK_GUARD_PID=
	printf 'session already in use: %s\n' "$__HAR_SESSION" >&2
	exit 1
fi
command rm -f -- "$__HAR_LOCK_READY"

[[ -n ${MINTCN_API_KEY-} ]] \
	|| {
		printf 'MINTCN_API_KEY is not set\n' >&2
		exit 1
	}

function _chat_decode {
	printf '%s' "$1" | command base64 --decode
}

function _chat_error {
	local message=$1
	local detail=${2-}
	printf '\nerror> %s' "$message"
	if [[ -n $detail && -s $detail ]]; then
		printf ': '
		command cat "$detail"
	fi
	printf '\n'
}

# `class Name { fields }` is the local OOP DSL.
# shellcheck disable=SC1083
class Chat { api_url model dir messages pending }

function _chat_fork_session {
	local source_dir=$1
	local target_dir=$2
	local config=$3
	local configured_model=$4
	local source_messages="$source_dir/messages.json"
	local source_prompt="$source_dir/prompt.json"
	local target_messages="$target_dir/messages.json"
	local target_prompt="$target_dir/prompt.json"
	local source_lock_fd prompt_next messages_next
	local prompt_moved=0 status=0

	exec {source_lock_fd}>"$source_dir/.lock" \
		|| {
			_oop_panic "fork: failed to open source session lock"
			return
		}
	if ! command flock -n "$source_lock_fd"; then
		exec {source_lock_fd}>&-
		_oop_panic "fork: source session in use: ${source_dir##*/}"
		return 1
	fi

	if [[ -e $target_messages || -e $target_prompt ]]; then
		_oop_panic "fork: target session already exists: ${target_dir##*/}"
		status=1
	elif ! command jq -e '
		type == "array" and length > 0 and
		.[0].role == "system" and
		(.[0].content | type == "string") and
		all(.[]; type == "object")
	' "$source_messages" >/dev/null 2>&1; then
		_oop_panic "fork: invalid source session: ${source_dir##*/}"
		status=1
	elif [[ -e $source_prompt ]] && ! command jq -e \
		--slurpfile messages "$source_messages" '
		type == "object" and
		(.model | type == "string" and length > 0) and
		(.system | type == "string" and . == $messages[0][0].content) and
		(.tools | type == "array" and length > 0 and
			all(.[]; .type == "function" and
				(.function.name | type == "string" and IN("bash", "read", "write", "edit"))))
	' "$source_prompt" >/dev/null 2>&1; then
		_oop_panic "fork: invalid source prompt: ${source_dir##*/}"
		status=1
	fi

	if ((status == 0)); then
		prompt_next=$(command mktemp "$target_prompt.next.XXXXXXXX") || status=1
	fi
	if ((status == 0)); then
		messages_next=$(command mktemp "$target_messages.next.XXXXXXXX") || status=1
	fi
	if ((status == 0)); then
		if [[ -e $source_prompt ]]; then
			command cp -- "$source_prompt" "$prompt_next" || status=1
		else
			command jq -Sc --arg model "$configured_model" \
				--slurpfile messages "$source_messages" '
				{model:$model,system:$messages[0][0].content,tools:.tools}
			' "$config" >"$prompt_next" || status=1
		fi
	fi
	if ((status == 0)); then
		command cp -- "$source_messages" "$messages_next" || status=1
	fi
	if ((status == 0)); then
		if command mv -f -- "$prompt_next" "$target_prompt"; then
			prompt_moved=1
		else
			status=1
		fi
	fi
	if ((status == 0)) && ! command mv -f -- "$messages_next" "$target_messages"; then
		status=1
	fi

	exec {source_lock_fd}>&-
	((status == 0)) && return 0
	[[ -z ${prompt_next-} ]] || command rm -f -- "$prompt_next"
	[[ -z ${messages_next-} ]] || command rm -f -- "$messages_next"
	((prompt_moved == 0)) || command rm -f -- "$target_prompt"
	_oop_panic "fork: failed to copy session ${source_dir##*/}"
	return 1
}

function ctor_Chat {
	local this=$1
	local dir=$2
	local session_dir=$3
	local config=$4
	local fork_source_dir=${5-}
	local api_url configured_model model messages prompt next prompt_status

	if ! command jq -e '
		type == "object" and
		(.api_url | type == "string" and length > 0) and
		(.model | type == "string" and length > 0) and
		(.system | type == "string" and length > 0) and
		(.tools | type == "array" and length > 0 and
			all(.[];
				.type == "function" and
				(.function.name | type == "string" and IN("bash", "read", "write", "edit"))
			)
		)
	' "$config" >/dev/null 2>&1; then
		_oop_panic "Chat: invalid config $config"
		return 1
	fi
	api_url=$(command jq -r '.api_url' "$config") || return
	configured_model=$(command jq -r '.model' "$config") || return
	api_url=${MINTCN_API_URL:-$api_url}
	configured_model=${MINTCN_MODEL:-$configured_model}
	messages="$session_dir/messages.json"
	prompt="$session_dir/prompt.json"
	if [[ -n $fork_source_dir ]] \
		&& ! _chat_fork_session \
			"$fork_source_dir" "$session_dir" "$config" "$configured_model"; then
		return 1
	fi

	if [[ ! -e $prompt ]]; then
		if [[ -e $messages ]] && ! command jq -e '
			type == "array" and length > 0 and .[0].role == "system" and
			(.[0].content | type == "string") and all(.[]; type == "object")
		' "$messages" >/dev/null 2>&1; then
			_oop_panic "Chat: invalid session $messages"
			return 1
		fi
		next=$(command mktemp "$prompt.next.XXXXXXXX") || return
		if [[ -e $messages ]]; then
			command jq -Sc --arg model "$configured_model" \
				--slurpfile messages "$messages" '
				{model:$model,system:$messages[0][0].content,tools:.tools}
			' "$config" >"$next"
		else
			command jq -Sc --arg model "$configured_model" '
				{model:$model,system:.system,tools:.tools}
			' "$config" >"$next"
		fi
		prompt_status=$?
		if ((prompt_status != 0)) || ! command mv -f -- "$next" "$prompt"; then
			command rm -f -- "$next"
			_oop_panic 'Chat: failed to initialize prompt snapshot'
			return 1
		fi
	fi

	if ! command jq -e '
		type == "object" and
		(.model | type == "string" and length > 0) and
		(.system | type == "string" and length > 0) and
		(.tools | type == "array" and length > 0 and
			all(.[]; .type == "function" and
				(.function.name | type == "string" and IN("bash", "read", "write", "edit"))))
	' "$prompt" >/dev/null 2>&1; then
		_oop_panic "Chat: invalid prompt snapshot $prompt"
		return 1
	fi
	model=$(command jq -r '.model' "$prompt") || return

	if [[ -e $messages ]]; then
		if ! command jq -e --slurpfile prompt "$prompt" '
			type == "array" and length > 0 and
			.[0].role == "system" and
			.[0].content == $prompt[0].system and
			all(.[]; type == "object")
		' "$messages" >/dev/null 2>&1; then
			_oop_panic "Chat: session does not match prompt snapshot $messages"
			return 1
		fi
	else
		next=$(command mktemp "$messages.next.XXXXXXXX") || return
		if ! command jq -c '[{role:"system",content:.system}]' "$prompt" >"$next" \
			|| ! command mv -f -- "$next" "$messages"; then
			command rm -f -- "$next"
			_oop_panic 'Chat: failed to initialize session'
			return 1
		fi
	fi

	if ! command jq -Sc '.tools' "$prompt" >"$dir/tools.json" \
		|| ! printf '[]' >"$dir/pending.json"; then
		_oop_panic 'Chat: failed to initialize state'
		return 1
	fi

	$this . api_url = "$api_url"
	$this . model = "$model"
	$this . dir = "$dir"
	$this . messages = "$messages"
	$this . pending = "$dir/pending.json"
}

function append_Chat {
	local this=$1
	local batch=$2
	local messages next
	messages=$($this . messages)
	next=$(command mktemp "$messages.next.XXXXXXXX") || return
	if command jq -e 'type == "array" and length > 0 and all(.[]; type == "object")' \
		"$batch" >/dev/null \
		&& command jq -cs '.[0] + .[1]' "$messages" "$batch" >"$next" \
		&& command mv -f -- "$next" "$messages"; then
		return 0
	fi
	command rm -f -- "$next"
	return 1
}

function user_Chat {
	local this=$1
	local input=$2
	local dir
	dir=$($this . dir)
	printf '%s' "$input" >"$dir/input.txt" \
		&& command jq -cn --rawfile content "$dir/input.txt" \
			'[{role:"user",content:$content}]' >"$dir/message.json" \
		&& $this ! append "$dir/message.json"
}

function tool_Chat {
	local this=$1
	local id=$2
	local output=$3
	local dir message batch next
	dir=$($this . dir)
	message="$dir/tool-message.json"
	batch="$dir/tool-batch.json"
	next="$dir/tool-batch.next.json"
	command jq -cn --arg id "$id" --rawfile content "$output" \
		'{role:"tool",content:$content,tool_call_id:$id}' >"$message" \
		&& command jq -cs '.[0] + [.[1]]' "$batch" "$message" >"$next" \
		&& command mv -f -- "$next" "$batch"
}

function commit_Chat {
	local this=$1
	local batch
	batch="$($this . dir)/tool-batch.json"
	command jq -e '
		.[0] as $assistant | .[1:] as $tools |
		length >= 2 and
		$assistant.role == "assistant" and
		($assistant.tool_calls | type == "array" and length > 0) and
		all($tools[]; .role == "tool") and
		(($assistant.tool_calls | map(.id) | sort) ==
			($tools | map(.tool_call_id) | sort))
	' "$batch" >/dev/null \
		&& $this ! append "$batch"
}

function request_Chat {
	local this=$1
	local dir messages model api_url
	local payload answer body deltas pending fragment curl_error stream_error event_file
	local line data event records kind value tool_argument
	local finish_reason=''
	local done=0 stream_failed=0 event_lines=0 eof=0 tool_streaming=0
	local stream_fd curl_pid curl_status curl_detail
	local interrupted=0 saved_int_trap
	dir=$($this . dir)
	messages=$($this . messages)
	model=$($this . model)
	api_url=$($this . api_url)
	payload="$dir/payload.json"
	answer="$dir/answer.txt"
	body="$dir/body.txt"
	deltas="$dir/deltas.jsonl"
	pending=$($this . pending)
	fragment="$dir/fragment.txt"
	curl_error="$dir/curl-error.txt"
	stream_error="$dir/stream-error.txt"
	event_file="$dir/event.txt"
	: >"$answer"
	: >"$body"
	: >"$deltas"
	: >"$stream_error"
	: >"$event_file"

	if ! command jq -c --arg model "$model" --slurpfile tools "$dir/tools.json" '
		{model:$model,tools:$tools[0],tool_choice:"auto",stream:true,messages:.}
	' "$messages" >"$payload"; then
		_chat_error 'failed to build API request'
		return 1
	fi

	saved_int_trap=$(builtin trap -p INT)
	builtin trap '
		interrupted=1
		[[ -z ${curl_pid-} ]] || builtin kill "$curl_pid" 2>/dev/null || :
	' INT
	printf 'assistant> '
	exec {stream_fd}< <(
		command curl --no-buffer --silent --show-error --fail-with-body \
			"$api_url" \
			-H "Authorization: Bearer ${MINTCN_API_KEY}" \
			-H 'Content-Type: application/json' \
			--data-binary @"$payload" \
			2>"$curl_error"
	)
	curl_pid=$!
	if ((interrupted)); then
		builtin kill "$curl_pid" 2>/dev/null || :
	fi

	while true; do
		line=
		eof=0
		IFS= read -r line <&"$stream_fd" || eof=1
		line=${line%$'\r'}

		if ((done || stream_failed)); then
			((eof)) && break
			continue
		elif [[ $line == data:* ]]; then
			data=${line#data:}
			data=${data# }
			((event_lines)) && printf '\n' >>"$event_file"
			printf '%s' "$data" >>"$event_file"
			((event_lines += 1))
		elif [[ -n $line ]]; then
			printf '%s\n' "$line" >>"$body"
		fi

		if ((event_lines)) && { [[ -z $line ]] || ((eof)); }; then
			data=$(<"$event_file")
			: >"$event_file"
			event_lines=0
			if [[ $data == '[DONE]' ]]; then
				done=1
			elif [[ -n $data ]]; then
				if ! event=$(command jq -ce . <<<"$data" 2>/dev/null); then
					printf 'invalid JSON event from API' >"$stream_error"
					stream_failed=1
				elif ! records=$(command jq -er '
					if .error then
						[["error", ((.error.message // (.error | tostring)) | @base64)]]
					else
						(.choices[0] // {}) as $choice |
						[
							["finish", ($choice.finish_reason // "")],
							["content", (($choice.delta.content // "") | @base64)]
						] + [
							$choice.delta.tool_calls[]? |
							[
								"tool",
								(tojson | @base64),
								((.function.arguments // "") | @base64)
							]
						]
					end | .[] | @tsv
				' <<<"$event" 2>/dev/null); then
					printf 'invalid completion event from API' >"$stream_error"
					stream_failed=1
				else
					while IFS=$'\t' read -r kind value tool_argument; do
						case $kind in
							finish)
								[[ -n $value ]] && finish_reason=$value
								if [[ $value == length || $value == max_tokens ]]; then
									printf 'completion truncated (%s)' "$value" >"$stream_error"
									stream_failed=1
								fi
								;;
							content)
								_chat_decode "$value" >"$fragment"
								command cat "$fragment"
								command cat "$fragment" >>"$answer"
								;;
							error)
								_chat_decode "$value" >"$stream_error"
								stream_failed=1
								;;
							tool)
								_chat_decode "$value" >"$fragment"
								command cat "$fragment" >>"$deltas"
								printf '\n' >>"$deltas"
								if ((!tool_streaming)); then
									tool_streaming=1
									[[ ! -s $answer ]] || printf '\n'
									[[ -t 1 ]] && printf 'tool> '
								fi
								if [[ -t 1 ]]; then
									if [[ -n $tool_argument ]]; then
										_chat_decode "$tool_argument" >"$fragment"
										command cat "$fragment"
									fi
								fi
								;;
						esac
					done <<<"$records"
				fi
			fi
		fi
		((eof)) && break
	done
	exec {stream_fd}<&-
	if wait "$curl_pid"; then curl_status=0; else curl_status=$?; fi
	builtin trap - INT
	[[ -z $saved_int_trap ]] || builtin eval "$saved_int_trap"

	if ((interrupted)); then
		printf '\n'
		if [[ -s $answer ]] \
			&& { ! command jq -cn --rawfile content "$answer" \
				'[{role:"assistant",content:$content}]' >"$dir/message.json" \
				|| ! $this ! append "$dir/message.json"; }; then
			_chat_error 'failed to append interrupted assistant message'
			return 1
		fi
		return 130
	fi

	if ((stream_failed)); then
		_chat_error "$(<"$stream_error")"
		return 1
	elif ((curl_status != 0)); then
		curl_detail=$(<"$curl_error")
		printf '%s' "$curl_detail" >"$stream_error"
		[[ -s $body ]] && command cat "$body" >>"$stream_error"
		_chat_error 'API request failed' "$stream_error"
		return 1
	elif ((!done)); then
		_chat_error 'stream ended before [DONE]'
		return 1
	fi

	printf '\n'
	if [[ ! -s $deltas ]]; then
		if [[ $finish_reason == tool_calls || $finish_reason == function_call ]]; then
			_chat_error 'incomplete tool call from API'
			return 1
		elif ! command jq -cn --rawfile content "$answer" \
			'[{role:"assistant",content:$content}]' >"$dir/message.json" \
			|| ! $this ! append "$dir/message.json"; then
			_chat_error 'failed to append assistant message'
			return 1
		fi
		return 0
	fi

	if ! command jq -cs '
		if all(.[];
			(.index | type) == "number" and .index >= 0 and
			.index == (.index | floor)
		) then
			reduce .[] as $delta ({};
				($delta.index | tostring) as $index |
				.[$index] = (
					(.[$index] // {
						index: $delta.index, id: "", type: "function",
						function: {name: "", arguments: ""}
					}) |
					.id = (if ($delta.id // "") != "" then $delta.id else .id end) |
					.function.name = (
						if ($delta.function.name // "") != ""
						then $delta.function.name else .function.name end
					) |
					.function.arguments += ($delta.function.arguments // "")
				)
			) | [.[]] | sort_by(.index)
		else error("invalid tool call index") end
	' "$deltas" >"$pending"; then
		_chat_error 'invalid tool call deltas from API'
		return 1
	fi
	if ! command jq -e '
		length > 0 and all(.[];
			(.index | type) == "number" and .index >= 0 and
			.index == (.index | floor) and
			(.id | type) == "string" and (.id | length) > 0 and
			(.function.name | type) == "string" and
			(.function.name | length) > 0 and
			(.function.arguments | type) == "string" and
			(.function.arguments | try (fromjson | type == "object") catch false)
		)
	' "$pending" >/dev/null; then
		_chat_error 'incomplete tool call from API'
		return 1
	fi

	if ! command jq -cn --rawfile content "$answer" --slurpfile calls "$pending" '
		[{
			role:"assistant",
			content:(if $content == "" then null else $content end),
			tool_calls:($calls[0] | map(del(.index)))
		}]
	' >"$dir/tool-batch.json"; then
		_chat_error 'failed to stage assistant tool call'
		return 1
	fi
	return 10
}

__HAR_TMPDIR=$(command mktemp -d "${TMPDIR:-/tmp}/bash-agent.XXXXXXXX") \
	|| {
		printf 'failed to create harness state directory\n' >&2
		exit 1
	}
function __har_cleanup {
	command rm -f -- "$__HAR_TMPDIR"/* 2>/dev/null || :
	command rmdir -- "$__HAR_TMPDIR" 2>/dev/null || :
	__har_release_lock
}
trap __har_cleanup EXIT

Chat __HAR_CHAT \
	"$__HAR_TMPDIR" "$__HAR_SESSION_DIR" "$__HAR_CONFIG" "$__HAR_FORK_SOURCE_DIR" \
	|| exit 1
__HAR_INTERACTIVE=0
[[ -t 1 ]] && __HAR_INTERACTIVE=1

while true; do
	printf '> '
	if ! IFS= read -r __HAR_INPUT; then
		printf '\n'
		break
	fi
	[[ $__HAR_INPUT == /exit ]] && break
	[[ -z $__HAR_INPUT ]] && continue
	if ! __HAR_CHAT ! user "$__HAR_INPUT"; then
		_chat_error 'failed to append user message'
		exit 1
	fi

	while true; do
		__HAR_CHAT ! request
		__HAR_REQUEST_STATUS=$?
		case $__HAR_REQUEST_STATUS in
			0) break ;;
			10) ;;
			*) break ;;
		esac

		__HAR_PENDING=$(__HAR_CHAT . pending)
		while IFS= read -r __HAR_INDEX; do
			__HAR_ID=$(command jq -r ".[$__HAR_INDEX].id" "$__HAR_PENDING")
			__HAR_NAME=$(command jq -r ".[$__HAR_INDEX].function.name" "$__HAR_PENDING")
			__HAR_ARGUMENTS_FILE="$__HAR_TMPDIR/arguments.json"
			__HAR_CODE_FILE="$__HAR_TMPDIR/code.sh"
			__HAR_OUTPUT_FILE=$(command mktemp "$__HAR_TMPDIR/output.XXXXXXXX") \
				|| {
					_chat_error 'failed to create tool output'
					exit 1
				}
			__HAR_STATUS=0
			((__HAR_INTERACTIVE)) && printf 'tool> %s\n' "$__HAR_NAME"

			if ! command jq -cje ".[$__HAR_INDEX].function.arguments | fromjson |
				if type == \"object\" then . else error(\"expected object\") end" "$__HAR_PENDING" \
				>"$__HAR_ARGUMENTS_FILE" 2>/dev/null; then
				__HAR_STATUS=2
				printf 'invalid %s arguments: expected object' "$__HAR_NAME" \
					>"$__HAR_OUTPUT_FILE"
			elif [[ $__HAR_NAME == bash ]]; then
				if ! command jq -jre '
					if type != "object" or
						(keys | any(.[]; . != "code")) or
						(.code | type != "string" or length == 0 or
							contains("\u0000"))
					then error("invalid bash arguments")
					else .code
					end
				' \
					"$__HAR_ARGUMENTS_FILE" >"$__HAR_CODE_FILE" 2>/dev/null; then
					__HAR_STATUS=2
					printf 'invalid bash arguments: code must be non-empty and NUL-free' \
						>"$__HAR_OUTPUT_FILE"
				else
					if ((__HAR_INTERACTIVE)); then
						while IFS= read -r __HAR_CODE_LINE || [[ -n $__HAR_CODE_LINE ]]; do
							printf '  %s\n' "$__HAR_CODE_LINE"
						done <"$__HAR_CODE_FILE"
					fi
					if builtin source "$__HAR_CODE_FILE" >"$__HAR_OUTPUT_FILE" 2>&1; then
						__HAR_STATUS=0
					else
						__HAR_STATUS=$?
					fi
					[[ -s $__HAR_OUTPUT_FILE ]] \
						|| printf '(no output)' >"$__HAR_OUTPUT_FILE"
					if ((__HAR_STATUS != 0)); then
						printf '\n[exit %s]' "$__HAR_STATUS" >>"$__HAR_OUTPUT_FILE"
					fi
				fi
			elif [[ $__HAR_NAME == read ]]; then
				if ! command jq -e '
					type == "object" and
					(keys | all(.[]; IN("path", "offset", "limit"))) and
					has("path") and
					(.path | type == "string" and length > 0 and
						(contains("\u0000") | not)) and
					((has("offset") | not) or
						(.offset | type == "number" and . >= 1 and . == floor)) and
					((has("limit") | not) or
						(.limit | type == "number" and . >= 0 and . == floor))
				' "$__HAR_ARGUMENTS_FILE" >/dev/null 2>&1; then
					__HAR_STATUS=2
					printf 'invalid read arguments: path must be non-empty; offset >= 1; limit >= 0' \
						>"$__HAR_OUTPUT_FILE"
				else
					__HAR_PATH=$(command jq -r '.path' "$__HAR_ARGUMENTS_FILE")
					__HAR_OFFSET=$(command jq -r '.offset // 1' "$__HAR_ARGUMENTS_FILE")
					__HAR_LIMIT=$(command jq -r '.limit // -1' "$__HAR_ARGUMENTS_FILE")
					if [[ ! -f $__HAR_PATH ]]; then
						__HAR_STATUS=1
						printf 'read: file not found: %s' "$__HAR_PATH" >"$__HAR_OUTPUT_FILE"
					elif [[ ! -r $__HAR_PATH ]]; then
						__HAR_STATUS=1
						printf 'read: file not readable: %s' "$__HAR_PATH" >"$__HAR_OUTPUT_FILE"
					elif command jq -e '.offset == null and .limit == null' \
						"$__HAR_ARGUMENTS_FILE" >/dev/null; then
						if command cat -- "$__HAR_PATH" >"$__HAR_OUTPUT_FILE" 2>&1; then
							__HAR_STATUS=0
						else
							__HAR_STATUS=$?
						fi
					elif command jq -Rrsj \
						--argjson offset "$__HAR_OFFSET" --argjson limit "$__HAR_LIMIT" '
						split("\n") as $lines |
						if $offset > ($lines | length) then
							error("read: offset is beyond end of file")
						elif $limit < 0 then $lines[$offset - 1:] | join("\n")
						else $lines[$offset - 1:$offset - 1 + $limit] | join("\n")
						end
					' "$__HAR_PATH" >"$__HAR_OUTPUT_FILE" 2>&1; then
						__HAR_STATUS=0
					else
						__HAR_STATUS=$?
					fi
				fi
			elif [[ $__HAR_NAME == write ]]; then
				__HAR_CONTENT_FILE="$__HAR_TMPDIR/content.txt"
				if ! command jq -e '
					type == "object" and
					(keys | all(.[]; IN("path", "content"))) and
					has("path") and has("content") and
					(.path | type == "string" and length > 0 and
						(contains("\u0000") | not)) and
					(.content | type == "string")
				' "$__HAR_ARGUMENTS_FILE" >/dev/null 2>&1 \
					|| ! command jq -j '.content' "$__HAR_ARGUMENTS_FILE" \
						>"$__HAR_CONTENT_FILE"; then
					__HAR_STATUS=2
					printf 'invalid write arguments: path and content must be strings' \
						>"$__HAR_OUTPUT_FILE"
				else
					__HAR_PATH=$(command jq -r '.path' "$__HAR_ARGUMENTS_FILE")
					__HAR_PARENT=$(command dirname -- "$__HAR_PATH")
					__HAR_WRITE_FILE=
					if [[ -e $__HAR_PATH && ! -f $__HAR_PATH ]]; then
						__HAR_STATUS=1
						printf 'write: target is not a regular file: %s' "$__HAR_PATH" >"$__HAR_OUTPUT_FILE"
					elif command mkdir -p -- "$__HAR_PARENT" \
						2>"$__HAR_OUTPUT_FILE"; then
						if __HAR_WRITE_FILE=$(command mktemp "$__HAR_PARENT/.har-write.XXXXXXXX" \
							2>>"$__HAR_OUTPUT_FILE"); then
							if command cp -- "$__HAR_CONTENT_FILE" "$__HAR_WRITE_FILE" \
								2>>"$__HAR_OUTPUT_FILE" \
								&& command mv -f -- "$__HAR_WRITE_FILE" "$__HAR_PATH" \
									2>>"$__HAR_OUTPUT_FILE"; then
								__HAR_BYTES=$(command wc -c <"$__HAR_CONTENT_FILE")
								printf 'Successfully wrote %s bytes to %s.' \
									"$__HAR_BYTES" "$__HAR_PATH" >"$__HAR_OUTPUT_FILE"
							else
								__HAR_STATUS=$?
							fi
						else
							__HAR_STATUS=$?
						fi
					else
						__HAR_STATUS=$?
					fi
					[[ -z $__HAR_WRITE_FILE ]] || [[ ! -e $__HAR_WRITE_FILE ]] || command rm -f -- "$__HAR_WRITE_FILE"
				fi
			elif [[ $__HAR_NAME == edit ]]; then
				if ! command jq -e '
					type == "object" and
					(keys | all(.[]; IN("path", "edits"))) and
					has("path") and has("edits") and
					(.path | type == "string" and length > 0 and
						(contains("\u0000") | not)) and
					(.edits | type == "array" and length > 0 and all(.[ ];
						type == "object" and
						(keys | all(.[]; IN("oldText", "newText"))) and
						has("oldText") and has("newText") and
						(.oldText | type == "string" and length > 0 and
							(contains("\u0000") | not)) and
						(.newText | type == "string" and
							(contains("\u0000") | not))))
				' "$__HAR_ARGUMENTS_FILE" >/dev/null 2>&1; then
					__HAR_STATUS=2
					printf 'invalid edit arguments: expected path and non-empty edits' \
						>"$__HAR_OUTPUT_FILE"
				else
					__HAR_PATH=$(command jq -r '.path' "$__HAR_ARGUMENTS_FILE")
					__HAR_PARENT=$(command dirname -- "$__HAR_PATH")
					__HAR_EDIT_FILE=
					if [[ ! -f $__HAR_PATH ]]; then
						__HAR_STATUS=1
						printf 'edit: file not found: %s' "$__HAR_PATH" >"$__HAR_OUTPUT_FILE"
					elif [[ ! -r $__HAR_PATH || ! -w $__HAR_PATH ]]; then
						__HAR_STATUS=1
						printf 'edit: file not readable and writable: %s' \
							"$__HAR_PATH" >"$__HAR_OUTPUT_FILE"
					elif __HAR_EDIT_FILE=$(command mktemp "$__HAR_PARENT/.har-edit.XXXXXXXX" \
						2>"$__HAR_OUTPUT_FILE"); then
						if command jq -Rrsj --slurpfile arguments "$__HAR_ARGUMENTS_FILE" '
						. as $text |
						($arguments[0].edits | map(
							. as $edit |
							($text | indices($edit.oldText)) as $matches |
							if ($matches | length) != 1 then
								error("edit: each oldText must match exactly once")
							else {
								start:$matches[0],
								end:($matches[0] + ($edit.oldText | length)),
								replacement:$edit.newText
							} end
						) | sort_by(.start)) as $changes |
						if [range(1; $changes | length) as $index |
							$changes[$index].start < $changes[$index - 1].end] | any then
							error("edit: replacements must not overlap")
						else reduce ($changes | reverse[]) as $change ($text;
							.[:$change.start] + $change.replacement + .[$change.end:])
						end
						' "$__HAR_PATH" >"$__HAR_EDIT_FILE" 2>"$__HAR_OUTPUT_FILE" \
							&& command mv -f -- "$__HAR_EDIT_FILE" "$__HAR_PATH" \
								2>>"$__HAR_OUTPUT_FILE"; then
							__HAR_EDIT_COUNT=$(command jq '.edits | length' \
								"$__HAR_ARGUMENTS_FILE")
							printf 'Successfully replaced %s block(s) in %s.' \
								"$__HAR_EDIT_COUNT" "$__HAR_PATH" >"$__HAR_OUTPUT_FILE"
						else
							__HAR_STATUS=$?
							[[ -s $__HAR_OUTPUT_FILE ]] \
								|| printf 'edit: failed: %s' "$__HAR_PATH" >"$__HAR_OUTPUT_FILE"
						fi
					else
						__HAR_STATUS=$?
					fi
					[[ -z $__HAR_EDIT_FILE ]] || [[ ! -e $__HAR_EDIT_FILE ]] \
						|| command rm -f -- "$__HAR_EDIT_FILE"
				fi
			else
				__HAR_STATUS=127
				printf 'unknown tool: %s' "$__HAR_NAME" >"$__HAR_OUTPUT_FILE"
			fi

			if ((__HAR_INTERACTIVE)); then
				printf 'tool> exit %s\nresult>\n' "$__HAR_STATUS"
				command cat "$__HAR_OUTPUT_FILE"
				printf '\n'
			fi

			if ! __HAR_CHAT ! tool "$__HAR_ID" "$__HAR_OUTPUT_FILE"; then
				command rm -f -- "$__HAR_OUTPUT_FILE"
				_chat_error 'failed to append tool message'
				exit 1
			fi
			command rm -f -- "$__HAR_OUTPUT_FILE"
		done < <(command jq -r 'keys[]' "$__HAR_PENDING")
		if ! __HAR_CHAT ! commit; then
			_chat_error 'failed to commit tool messages'
			exit 1
		fi
	done
done
