#!/usr/bin/env bash

set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
command bash "$root/test-types.sh" >/dev/null
source "$root/oop.bash"
# `class Name { fields }` is the local OOP DSL.
# shellcheck disable=SC1083
class ImportProbe { value }
ImportProbe import_probe
import_probe . value = cached
source "$root/oop.bash"
[[ $(import_probe . value) == cached ]]

EXCEPTION_TRACE=
function exception_leaf {
	EXCEPTION_TRACE+=leaf-before,
	throw IOError broken 42
	EXCEPTION_TRACE+=leaf-after,
}
function exception_mid {
	EXCEPTION_TRACE+=mid-before,
	exception_leaf
	EXCEPTION_TRACE+=mid-after,
}
function exception_catch {
	EXCEPTION_TRACE+="caught:$1:$2:$3,"
}
try exception_mid catch exception_catch
[[ $EXCEPTION_TRACE == 'mid-before,leaf-before,caught:42:IOError:broken,' ]]
[[ $- == *e* && $- != *E* ]]

EXCEPTION_TRACE=
function exception_command_failure {
	EXCEPTION_TRACE+=command-before,
	false
	EXCEPTION_TRACE+=command-after,
}
saved_err_trap=$(builtin trap -p ERR)
try exception_command_failure catch exception_catch
[[ $EXCEPTION_TRACE == 'command-before,caught:1:CommandError:exception_command_failure exited with status 1,' ]]
[[ $(builtin trap -p ERR) == "$saved_err_trap" ]]

EXCEPTION_TRACE=
function exception_rethrow { throw Wrapped wrapped 77; }
function exception_inner { try exception_mid catch exception_rethrow; }
function exception_outer_catch {
	EXCEPTION_TRACE+="outer:$1:$2:$3,"
}
try exception_inner catch exception_outer_catch
[[ $EXCEPTION_TRACE == 'mid-before,leaf-before,outer:77:Wrapped:wrapped,' ]]

set +e
if try exception_mid catch exception_catch 2>/dev/null; then
	conditional_status=0
else
	conditional_status=$?
fi
set -e
[[ $conditional_status == 2 ]]

tmp=$(mktemp -d "${TMPDIR:-/tmp}/bash-agent-test.XXXXXXXX")
server_pid=
chat_pid=
background_pid=

function cleanup {
	[[ -z $background_pid ]] || kill "$background_pid" 2>/dev/null || :
	[[ -z $chat_pid ]] || kill "$chat_pid" 2>/dev/null || :
	[[ -z $chat_pid ]] || wait "$chat_pid" 2>/dev/null || :
	[[ -z $server_pid ]] || kill "$server_pid" 2>/dev/null || :
	[[ -z $server_pid ]] || wait "$server_pid" 2>/dev/null || :
	rm -rf -- "$tmp"
}
trap cleanup EXIT

mkdir "$tmp/work" "$tmp/payloads"
cat >"$tmp/math.bash" <<'BASH'
math_leak=bad
function leaked { printf bad; }
function math::hidden { printf 40; }
function math::answer { printf '%s' "$(( $(math::hidden) + $1 ))"; }
BASH
from "$tmp/math.bash" import answer
[[ $(answer 2) == 42 ]]
from "$tmp/math.bash" import answer
[[ -z $(type -t hidden) && -z $(type -t leaked) && -z ${math_leak+x} ]]
from "$tmp/math.bash" import hidden
[[ $(hidden) == 40 ]]

python3 - "$tmp/port" "$tmp/payloads" >"$tmp/server.log" 2>&1 <<'PY' &
import json
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path


class Handler(BaseHTTPRequestHandler):
    capture_lock = threading.Lock()
    request_number = 0

    def log_message(self, *_):
        pass

    def do_POST(self):
        size = int(self.headers["Content-Length"])
        body = self.rfile.read(size)
        with self.capture_lock:
            request_number = self.request_number
            type(self).request_number += 1
        Path(sys.argv[2], f"{request_number:04d}.json").write_bytes(body)
        payload = json.loads(body)
        assert "max_completion_tokens" not in payload
        tool_names = [tool["function"]["name"] for tool in payload["tools"]]
        assert tool_names in (["bash"], ["bash", "read", "write", "edit"])

        messages = payload["messages"]
        tool_messages = [message for message in messages if message["role"] == "tool"]
        prompt = next(message["content"] for message in reversed(messages) if message["role"] == "user")
        for index, message in enumerate(messages):
            if message["role"] == "tool":
                calls = messages[index - 1]["tool_calls"]
                assert message["tool_call_id"] in [call["id"] for call in calls]

        round_number = len(tool_messages)
        if prompt == "exercise persistence" and round_number:
            assert tool_messages[-1]["content"] == f"{round_number}|fn|work"

        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()

        if prompt == "interrupt generation":
            events = [
                {"choices": [{"delta": {"content": "partial answer"}, "finish_reason": None}]},
                {"choices": [{"delta": {"tool_calls": [{"index": 0, "id": "interrupt-stream", "type": "function", "function": {"name": "bash", "arguments": ""}}]}, "finish_reason": None}]},
                {"choices": [{"delta": {"tool_calls": [{"index": 0, "function": {"arguments": '{"code":"printf '}}]}, "finish_reason": None}]},
                {"choices": [{"delta": {"tool_calls": [{"index": 0, "function": {"arguments": 'hello"}'}}]}, "finish_reason": None}]},
            ]
            for position, event in enumerate(events):
                serialized = json.dumps(event, separators=(",", ":"))
                self.wfile.write(f"data: {serialized}\r\n\r\n".encode())
                self.wfile.flush()
                if position in (1, 2):
                    time.sleep(0.3)
            time.sleep(30)
            return
        elif prompt == "fork child":
            assert [message["content"] for message in messages if message["role"] == "user"] == ["cache one", "cache two", "fork child"]
            assert payload["model"] == "macaron-v1-coding-venti"
            assert payload["tools"][0]["function"]["description"] == "Execute Bash at the top level of the persistent harness shell."
            events = [{"choices": [{"delta": {"content": "forked"}, "finish_reason": "stop"}]}]
        elif prompt == "resume child":
            assert [message["content"] for message in messages if message["role"] == "user"] == ["cache one", "cache two", "fork child", "resume child"]
            assert payload["model"] == "macaron-v1-coding-venti"
            events = [{"choices": [{"delta": {"content": "resumed"}, "finish_reason": "stop"}]}]
        elif prompt == "cache one":
            events = [{"choices": [{"delta": {"content": "cache saved"}, "finish_reason": "stop"}]}]
        elif prompt == "cache two":
            assert [message["content"] for message in messages if message["role"] == "user"] == ["cache one", "cache two"]
            assert payload["model"] == "macaron-v1-coding-venti"
            assert payload["tools"][0]["function"]["description"] == "Execute Bash at the top level of the persistent harness shell."
            events = [{"choices": [{"delta": {"content": "cache restored"}, "finish_reason": "stop"}]}]
        elif prompt == "background lock":
            if round_number == 0:
                code = '''command sleep 30 >/dev/null 2>&1 &
printf '%s' "$!" >"$PERSIST_TEST_DIR/background-pid"
printf started'''
                arguments = json.dumps({"code": code}, separators=(",", ":"))
                events = [{"choices": [{"delta": {"tool_calls": [{"index": 0, "id": "background-call", "type": "function", "function": {"name": "bash", "arguments": arguments}}]}, "finish_reason": "tool_calls"}]}]
            else:
                assert round_number == 1
                assert tool_messages[-1]["content"] == "started"
                events = [{"choices": [{"delta": {"content": "background started"}, "finish_reason": "stop"}]}]
        elif prompt == "interrupt tool":
            assert round_number == 0
            code = ''': >"$PERSIST_TEST_DIR/tool-started"
while true; do sleep 1; done'''
            arguments = json.dumps({"code": code}, separators=(",", ":"))
            events = [{"choices": [{"delta": {"tool_calls": [{"index": 0, "id": "interrupt-call", "type": "function", "function": {"name": "bash", "arguments": arguments}}]}, "finish_reason": "tool_calls"}]}]
        elif prompt == "history first":
            assert [message["content"] for message in messages if message["role"] == "user"] == ["history first"]
            events = [{"choices": [{"delta": {"content": "history saved"}, "finish_reason": "stop"}]}]
        elif prompt == "history second":
            assert [message["content"] for message in messages if message["role"] == "user"] == ["history first", "history second"]
            events = [{"choices": [{"delta": {"content": "history restored"}, "finish_reason": "stop"}]}]
        elif prompt == "incomplete":
            assert round_number == 0
            events = [{"choices": [{"delta": {}, "finish_reason": "tool_calls"}]}]
        elif prompt == "numeric id":
            assert round_number == 0
            arguments = json.dumps({"code": "printf should-not-run"}, separators=(",", ":"))
            events = [{"choices": [{"delta": {"tool_calls": [{"index": 0, "id": 7, "type": "function", "function": {"name": "bash", "arguments": arguments}}]}, "finish_reason": "tool_calls"}]}]
        elif prompt == "nul code":
            if round_number == 0:
                arguments = json.dumps({"code": "printf before\0printf after"}, separators=(",", ":"))
                events = [{"choices": [{"delta": {"tool_calls": [{"index": 0, "id": "nul-call", "type": "function", "function": {"name": "bash", "arguments": arguments}}]}, "finish_reason": "tool_calls"}]}]
            else:
                assert round_number == 1
                assert tool_messages[-1]["content"] == "invalid bash arguments: code must be non-empty and NUL-free"
                events = [
                    {"choices": [{"delta": {"content": "nul rejected"}, "finish_reason": None}]},
                    {"choices": [{"delta": {}, "finish_reason": "stop"}]},
                ]
        elif prompt == "return code":
            if round_number == 0:
                arguments = json.dumps({"code": "printf before; return 37; printf after"}, separators=(",", ":"))
                events = [{"choices": [{"delta": {"tool_calls": [{"index": 0, "id": "return-call", "type": "function", "function": {"name": "bash", "arguments": arguments}}]}, "finish_reason": "tool_calls"}]}]
            else:
                assert round_number == 1
                assert tool_messages[-1]["content"] == "before\n[exit 37]"
                events = [
                    {"choices": [{"delta": {"content": "return caught"}, "finish_reason": None}]},
                    {"choices": [{"delta": {}, "finish_reason": "stop"}]},
                ]
        elif prompt == "file tools":
            if round_number == 0:
                arguments = json.dumps(
                    {"path": "nested/note.txt", "content": "alpha\nbeta\n"},
                    separators=(",", ":"),
                )
                call = {"index": 0, "id": "write-call", "type": "function", "function": {"name": "write", "arguments": arguments}}
                events = [{"choices": [{"delta": {"tool_calls": [call]}, "finish_reason": "tool_calls"}]}]
            elif round_number == 1:
                assert tool_messages[-1]["content"] == "Successfully wrote 11 bytes to nested/note.txt."
                arguments = json.dumps(
                    {"path": "nested/note.txt", "offset": 2, "limit": 1},
                    separators=(",", ":"),
                )
                call = {"index": 0, "id": "read-call", "type": "function", "function": {"name": "read", "arguments": arguments}}
                events = [{"choices": [{"delta": {"tool_calls": [call]}, "finish_reason": "tool_calls"}]}]
            elif round_number == 2:
                assert tool_messages[-1]["content"] == "beta"
                arguments = json.dumps(
                    {"path": "nested/note.txt", "edits": [{"oldText": "beta", "newText": "gamma"}]},
                    separators=(",", ":"),
                )
                call = {"index": 0, "id": "edit-call", "type": "function", "function": {"name": "edit", "arguments": arguments}}
                events = [{"choices": [{"delta": {"tool_calls": [call]}, "finish_reason": "tool_calls"}]}]
            elif round_number == 3:
                assert tool_messages[-1]["content"] == "Successfully replaced 1 block(s) in nested/note.txt."
                arguments = json.dumps({"path": "nested/note.txt"}, separators=(",", ":"))
                call = {"index": 0, "id": "read-full-call", "type": "function", "function": {"name": "read", "arguments": arguments}}
                events = [{"choices": [{"delta": {"tool_calls": [call]}, "finish_reason": "tool_calls"}]}]
            elif round_number == 4:
                assert tool_messages[-1]["content"] == "alpha\ngamma\n"
                arguments = json.dumps(
                    {"path": "nested/note.txt", "edits": [{"oldText": "missing", "newText": "bad"}]},
                    separators=(",", ":"),
                )
                call = {"index": 0, "id": "edit-fail-call", "type": "function", "function": {"name": "edit", "arguments": arguments}}
                events = [{"choices": [{"delta": {"tool_calls": [call]}, "finish_reason": "tool_calls"}]}]
            else:
                assert round_number == 5
                assert "edit: each oldText must match exactly once" in tool_messages[-1]["content"]
                events = [{"choices": [{"delta": {"content": "file tools ok"}, "finish_reason": "stop"}]}]
        elif round_number == 35:
            events = [
                {"choices": [{"delta": {"content": "persistent shell ok"}, "finish_reason": None}]},
                {"choices": [{"delta": {}, "finish_reason": "stop"}]},
            ]
        else:
            if round_number == 0:
                code = '''declare PERSIST_TEST_COUNT=1
declare stream_fd=sentinel
function persist_test_value { printf fn; }
declare -F model >/dev/null || return 95
[[ :$PATH: == *":$AGENT_HOME/bin:"* ]] || return 93
[[ $AGENT_SESSION == persistence ]] || return 94
cd -- "$PERSIST_TEST_DIR"
(while [[ ! -e "$PERSIST_TEST_DIR/release" ]]; do sleep 0.01; done; printf stale) &
printf '%s|%s|%s' "$PERSIST_TEST_COUNT" "$(persist_test_value)" "${PWD##*/}"'''
            else:
                code = '''((PERSIST_TEST_COUNT += 1))
declare -F persist_test_value >/dev/null || return 90
[[ $PWD == "$PERSIST_TEST_DIR" ]] || return 91
[[ $stream_fd == sentinel ]] || return 92
if (( PERSIST_TEST_COUNT == 2 )); then
    : >"$PERSIST_TEST_DIR/release"
    sleep 0.05
fi
printf '%s|%s|%s' "$PERSIST_TEST_COUNT" "$(persist_test_value)" "${PWD##*/}"'''
            arguments = json.dumps({"code": code}, separators=(",", ":"))
            cuts = len(arguments) // 3, 2 * len(arguments) // 3
            parts = arguments[: cuts[0]], arguments[cuts[0] : cuts[1]], arguments[cuts[1] :]
            call_id = f"call-{round_number}"
            events = [
                {"choices": [{"delta": {"tool_calls": [{"index": 0, "id": call_id, "type": "function", "function": {"name": "bash", "arguments": parts[0]}}]}, "finish_reason": None}]},
                {"choices": [{"delta": {"tool_calls": [{"index": 0, "function": {"arguments": parts[1]}}]}, "finish_reason": None}]},
                {"choices": [{"delta": {"tool_calls": [{"index": 0, "function": {"arguments": parts[2]}}]}, "finish_reason": "tool_calls"}]},
            ]

        for position, event in enumerate(events):
            serialized = json.dumps(event, separators=(",", ":"))
            if prompt == "exercise persistence" and round_number == 0 and position == 0:
                cut = serialized.index(',"finish_reason"')
                line = f"data: {serialized[:cut]}\r\ndata: {serialized[cut:]}\r\n\r\n".encode()
            else:
                line = f"data: {serialized}\r\n\r\n".encode()
            midpoint = len(line) // 2
            self.wfile.write(line[:midpoint])
            self.wfile.flush()
            self.wfile.write(line[midpoint:])
            self.wfile.flush()
        self.wfile.write(b"data: [DONE]\r\n\r\n")
        self.wfile.flush()


server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
Path(sys.argv[1]).write_text(str(server.server_port))
server.serve_forever()
PY
server_pid=$!

for ((attempt = 0; attempt < 100; attempt++)); do
	[[ -s $tmp/port ]] && break
	kill -0 "$server_pid" 2>/dev/null || break
	sleep 0.02
done
[[ -s $tmp/port ]] || {
	cat "$tmp/server.log" >&2
	exit 1
}

port=$(<"$tmp/port")

python3 - "$root/chat.sh" "$tmp" "$port" <<'PY'
import json
import fcntl
import os
import pty
import select
import signal
import subprocess
import sys
import termios
import time
from pathlib import Path

chat, tmp, port = sys.argv[1:]
env = os.environ.copy()
env.update(
    MINTCN_API_KEY="test",
    MINTCN_API_URL=f"http://127.0.0.1:{port}",
    PERSIST_TEST_DIR=f"{tmp}/work",
    AGENT_HOME=f"{tmp}/agent",
    AGENT_CONFIG=str(Path(chat).parent / ".agent/config/agent.json"),
)
master, slave = pty.openpty()


def child_terminal():
    os.setsid()
    fcntl.ioctl(slave, termios.TIOCSCTTY, 0)


process = subprocess.Popen(
    [chat, "interrupt-generation"],
    stdin=slave,
    stdout=slave,
    stderr=slave,
    env=env,
    preexec_fn=child_terminal,
)
os.close(slave)
output = bytearray()


def read_until(needle, start=0):
    deadline = time.monotonic() + 5
    while needle not in output[start:] and time.monotonic() < deadline:
        ready, _, _ = select.select([master], [], [], 0.1)
        if ready:
            try:
                output.extend(os.read(master, 4096))
            except OSError:
                break
        if process.poll() is not None:
            break
    assert needle in output[start:], output


try:
    os.write(master, b"interrupt generation\n")
    read_until(b"partial answer")
    read_until(b"tool> ")
    assert b"tool> ." not in output
    read_until(b'tool> {"code":"printf ')
    read_until(b'tool> {"code":"printf hello"}')
    interrupted_at = len(output)
    os.write(master, b"\x03")
    read_until(b"\r\n> ", interrupted_at)
    os.write(master, b"/exit\n")
    process.wait(timeout=3)
    assert process.returncode == 0, (process.returncode, output)
finally:
    if process.poll() is None:
        os.killpg(process.pid, signal.SIGKILL)
        process.wait()
    os.close(master)

messages = json.loads(
    Path(tmp, "agent/session/interrupt-generation/messages.json").read_text()
)
assert [message["role"] for message in messages] == ["system", "user", "assistant"]
assert messages[-1]["content"] == "partial answer"
PY

function run_chat {
	local prompt=$1
	local session=$2
	local config=${3:-"$root/.agent/config/agent.json"}
	printf '%s\n/exit\n' "$prompt" \
		| MINTCN_API_KEY=test \
			MINTCN_API_URL="http://127.0.0.1:$port" \
			PERSIST_TEST_DIR="$tmp/work" \
			AGENT_HOME="$tmp/agent" \
			AGENT_CONFIG="$config" \
			"$root/chat.sh" "$session"
}

output=$(run_chat 'exercise persistence' persistence)
[[ $output == *'assistant> persistent shell ok'* ]]
[[ $output != *'error>'* ]]
output=$(run_chat incomplete incomplete)
[[ $output == *'error> incomplete tool call from API'* ]]
output=$(run_chat 'numeric id' numeric-id)
[[ $output == *'error> incomplete tool call from API'* ]]
output=$(run_chat 'nul code' nul-code)
[[ $output == *'assistant> nul rejected'* && $output != *should-not-run* ]]
output=$(run_chat 'return code' return-code)
[[ $output == *'assistant> return caught'* && $output != *after* ]]
output=$(run_chat 'history first' history)
[[ $output == *'assistant> history saved'* ]]
output=$(run_chat 'history second' history)
[[ $output == *'assistant> history restored'* ]]
command jq -e '
	[.[] | select(.role == "user") | .content] == ["history first", "history second"]
' "$tmp/agent/session/history/messages.json" >/dev/null
[[ -f $tmp/agent/session/history/prompt.json ]]
[[ -d $tmp/agent/bin ]]

mkdir "$tmp/file-work"
output=$(
	cd -- "$tmp/file-work"
	printf 'file tools\n/exit\n' \
		| MINTCN_API_KEY=test \
			MINTCN_API_URL="http://127.0.0.1:$port" \
			AGENT_HOME="$tmp/file-agent" \
			"$root/chat.sh" file-tools
)
[[ $output == *'assistant> file tools ok'* ]]
[[ $output != *'error>'* ]]
[[ $(<"$tmp/file-work/nested/note.txt") == $'alpha\ngamma' ]]
command jq -e '
	[.[] | select(.role == "tool") | .content] | any(.[]; contains("beta"))
' "$tmp/file-agent/session/file-tools/messages.json" >/dev/null

command cp -- "$root/.agent/config/agent.json" "$tmp/cache-config.json"
output=$(run_chat 'cache one' cache-stable "$tmp/cache-config.json")
[[ $output == *'assistant> cache saved'* ]]
command jq '
	.model = "changed-model" |
	.tools[0].function.description = "changed tool"
' "$tmp/cache-config.json" >"$tmp/cache-config.next.json"
command mv -f -- "$tmp/cache-config.next.json" "$tmp/cache-config.json"
output=$(run_chat 'cache two' cache-stable "$tmp/cache-config.json")
[[ $output == *'assistant> cache restored'* ]]
command jq -e '
	.model == "macaron-v1-coding-venti" and
	.tools[0].function.description ==
		"Execute Bash at the top level of the persistent harness shell."
' "$tmp/agent/session/cache-stable/prompt.json" >/dev/null
command cp -- \
	"$tmp/agent/session/cache-stable/messages.json" "$tmp/source-before-fork.json"
read -r source_hash _ \
	< <(command sha256sum "$tmp/agent/session/cache-stable/messages.json")
output=$(
	printf 'fork child\n/exit\n' \
		| MINTCN_API_KEY=test \
			MINTCN_API_URL="http://127.0.0.1:$port" \
			PERSIST_TEST_DIR="$tmp/work" \
			AGENT_HOME="$tmp/agent" \
			AGENT_CONFIG="$tmp/cache-config.json" \
			"$root/chat.sh" fork cache-stable cache-branch
)
[[ $output == *'assistant> forked'* ]]
command cmp \
	"$tmp/agent/session/cache-stable/prompt.json" \
	"$tmp/agent/session/cache-branch/prompt.json"
command jq -e --slurpfile source "$tmp/source-before-fork.json" '
	($source[0] | length) as $length |
	.[:$length] == $source[0]
' "$tmp/agent/session/cache-branch/messages.json" >/dev/null
read -r source_hash_after _ \
	< <(command sha256sum "$tmp/agent/session/cache-stable/messages.json")
[[ $source_hash_after == "$source_hash" ]]

output=$(
	printf 'resume child\n/exit\n' \
		| MINTCN_API_KEY=test \
			MINTCN_API_URL="http://127.0.0.1:$port" \
			PERSIST_TEST_DIR="$tmp/work" \
			AGENT_HOME="$tmp/agent" \
			AGENT_CONFIG="$tmp/cache-config.json" \
			"$root/chat.sh" resume cache-branch
)
[[ $output == *'assistant> resumed'* ]]

set +e
resume_output=$(
	MINTCN_API_KEY=test AGENT_HOME="$tmp/agent" \
		"$root/chat.sh" resume missing-session </dev/null 2>&1
)
resume_status=$?
fork_output=$(
	MINTCN_API_KEY=test AGENT_HOME="$tmp/agent" \
		"$root/chat.sh" fork cache-stable cache-branch </dev/null 2>&1
)
fork_status=$?
set -e
[[ $resume_status != 0 && $resume_output == *'session not found: missing-session'* ]]
[[ ! -e $tmp/agent/session/missing-session ]]
[[ $fork_status != 0 && $fork_output == *'session already exists: cache-branch'* ]]

python3 - "$tmp/payloads" "$tmp/source-before-fork.json" <<'PY'
import json
import sys
from pathlib import Path


payloads = []
for path in sorted(Path(sys.argv[1]).glob("*.json")):
    raw = path.read_bytes()
    payloads.append((raw, json.loads(raw)))


def request_for(last_user):
    return next(
        item
        for item in payloads
        if [message["content"] for message in item[1]["messages"] if message["role"] == "user"][-1]
        == last_user
    )


first_raw, first = request_for("cache one")
second_raw, second = request_for("cache two")
fork_raw, forked = request_for("fork child")
resume_raw, resumed = request_for("resume child")
marker = b'"messages":'
for raw in (first_raw, second_raw, fork_raw, resume_raw):
    assert raw.index(b'"tools":') < raw.index(marker)
    assert raw.split(marker, 1)[0] == first_raw.split(marker, 1)[0]
for payload in (second, forked, resumed):
    assert first["model"] == payload["model"]
    assert first["tools"] == payload["tools"]
assert first["messages"] == second["messages"][: len(first["messages"])]
source = json.loads(Path(sys.argv[2]).read_bytes())
assert source == forked["messages"][: len(source)]
assert forked["messages"] == resumed["messages"][: len(forked["messages"])]
PY

printf 'interrupt tool\n' >"$tmp/interrupt.input"
MINTCN_API_KEY=test \
	MINTCN_API_URL="http://127.0.0.1:$port" \
	PERSIST_TEST_DIR="$tmp/work" \
	AGENT_HOME="$tmp/agent" \
	AGENT_CONFIG="$root/.agent/config/agent.json" \
	"$root/chat.sh" interrupted \
	<"$tmp/interrupt.input" >"$tmp/interrupt.log" 2>&1 &
chat_pid=$!
for ((attempt = 0; attempt < 100; attempt++)); do
	[[ -e $tmp/work/tool-started ]] && break
	kill -0 "$chat_pid" 2>/dev/null || break
	sleep 0.02
done
[[ -e $tmp/work/tool-started ]]
set +e
lock_output=$(
	MINTCN_API_KEY=test \
		AGENT_HOME="$tmp/agent" \
		AGENT_CONFIG="$root/.agent/config/agent.json" \
		"$root/chat.sh" interrupted </dev/null 2>&1
)
lock_status=$?
fork_lock_output=$(
	MINTCN_API_KEY=test \
		AGENT_HOME="$tmp/agent" \
		AGENT_CONFIG="$root/.agent/config/agent.json" \
		"$root/chat.sh" fork interrupted interrupted-fork </dev/null 2>&1
)
fork_lock_status=$?
set -e
[[ $lock_status != 0 && $lock_output == *'session already in use: interrupted'* ]]
[[ $fork_lock_status != 0 && $fork_lock_output == *'fork: source session in use: interrupted'* ]]
[[ ! -e $tmp/agent/session/interrupted-fork/messages.json ]]
kill "$chat_pid"
wait "$chat_pid" 2>/dev/null || :
chat_pid=
command jq -e '
	map(.role) == ["system", "user"] and
	(all(.[]; has("tool_calls") | not))
' "$tmp/agent/session/interrupted/messages.json" >/dev/null

output=$(run_chat 'background lock' background-lock)
[[ $output == *'assistant> background started'* ]]
background_pid=$(<"$tmp/work/background-pid")
kill -0 "$background_pid"
output=$(
	printf '/exit\n' \
		| MINTCN_API_KEY=test \
			AGENT_HOME="$tmp/agent" \
			AGENT_CONFIG="$root/.agent/config/agent.json" \
			"$root/chat.sh" background-lock
)
[[ $output != *'session already in use'* ]]
kill "$background_pid"
background_pid=

mkdir "$tmp/blank"
output=$(
	cd -- "$tmp/blank"
	printf 'history first\n/exit\n' \
		| MINTCN_API_KEY=test \
			MINTCN_API_URL="http://127.0.0.1:$port" \
			"$root/chat.sh" blank
)
[[ $output == *'assistant> history saved'* ]]
[[ -f $tmp/blank/.agent/config/agent.json ]]
[[ -f $tmp/blank/.agent/session/blank/messages.json ]]
[[ -f $tmp/blank/.agent/session/blank/prompt.json ]]
[[ -d $tmp/blank/.agent/bin ]]
command jq -e '
	.api_url == "https://mintcn.macaron.xin/v1/chat/completions" and
	.model == "macaron-v1-coding-venti" and
	(.tools | map(.function.name)) == ["bash", "read", "write", "edit"]
' "$tmp/blank/.agent/config/agent.json" >/dev/null
[[ ! -s $tmp/server.log ]] || {
	cat "$tmp/server.log" >&2
	exit 1
}
printf 'ok\n'
