#!/usr/bin/env bash

[[ ${_MODEL_LOADED-} == 1 ]] && return 0
declare -gr _MODEL_LOADED=1
declare -Ag _MODEL_FIELDS=()
declare -Ag _MODEL_FIELD_EXISTS=()
declare -Ag _MODEL_FIELD_TYPE=()
declare -Ag _MODEL_FIELD_OPTIONAL=()
declare -Ag _MODEL_FIELD_HAS_DEFAULT=()
declare -Ag _MODEL_FIELD_DEFAULT=()
declare -Ag _MODEL_FIELD_MIN=()
declare -Ag _MODEL_FIELD_MAX=()
declare -Ag _MODEL_FIELD_PATTERN=()
declare -Ag _MODEL_FIELD_ENUM=()
declare -ag MODEL_ERRORS=()

function _model_panic {
	if declare -F _oop_panic >/dev/null; then
		_oop_panic "$*"
	else
		printf '%s\n' "$*" >&2
		return 1
	fi
}

function _model_identifier {
	if declare -F _oop_identifier >/dev/null; then
		_oop_identifier "$1"
	else
		[[ $1 =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]
	fi
}

function _model_number {
	[[ $1 =~ ^-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?$ ]]
}

function _model_pattern {
	local pattern=$1 status
	if [[ '' =~ $pattern ]]; then
		status=0
	else
		# shellcheck disable=SC2319 # This is the regex condition's status (1 valid, 2 invalid).
		status=$?
	fi
	((status < 2))
}

function _model_field {
	(($# >= 3)) \
		|| {
			_model_panic "$1 field: expected name type [constraints...]"
			return
		}
	local model=$1 field=$2 type=$3 key="$1.$2"
	local optional=0 has_default=0 default='' minimum='' maximum='' pattern='' enum=''
	shift 3

	_model_identifier "$field" \
		|| {
			_model_panic "$model field: invalid name $field"
			return
		}
	[[ ! ${_MODEL_FIELD_EXISTS[$key]+exists} ]] \
		|| {
			_model_panic "$model field: duplicate field $field"
			return
		}
	case $type in
		string | int | number | bool | json) ;;
		enum)
			(($#)) && [[ -n $1 ]] \
				|| {
					_model_panic "$model field $field: enum expects values separated by |"
					return
				}
			enum=$1
			shift
			;;
		*)
			_model_panic "$model field $field: unknown type $type"
			return
			;;
	esac

	while (($#)); do
		case $1 in
			optional)
				optional=1
				shift
				;;
			default)
				(($# >= 2)) \
					|| {
						_model_panic "$model field $field: default expects a value"
						return
					}
				has_default=1
				default=$2
				shift 2
				;;
			min | max | pattern)
				local modifier=$1 value
				(($# >= 2)) \
					|| {
						_model_panic "$model field $field: $modifier expects a value"
						return
					}
				value=$2
				shift 2
				case $modifier in
					min) minimum=$value ;;
					max) maximum=$value ;;
					pattern) pattern=$value ;;
				esac
				;;
			*)
				_model_panic "$model field $field: unknown constraint $1"
				return
				;;
		esac
	done

	if [[ -n $minimum || -n $maximum ]]; then
		[[ $type == int || $type == number ]] \
			|| {
				_model_panic "$model field $field: min/max require int or number"
				return
			}
		[[ -z $minimum ]] || _model_number "$minimum" \
			|| {
				_model_panic "$model field $field: invalid min $minimum"
				return
			}
		[[ -z $maximum ]] || _model_number "$maximum" \
			|| {
				_model_panic "$model field $field: invalid max $maximum"
				return
			}
	fi
	if [[ -n $pattern ]]; then
		[[ $type == string ]] \
			|| {
				_model_panic "$model field $field: pattern requires string"
				return
			}
		_model_pattern "$pattern" \
			|| {
				_model_panic "$model field $field: invalid pattern"
				return
			}
	fi

	_MODEL_FIELD_EXISTS[$key]=1
	_MODEL_FIELDS[$model]+=" $field"
	_MODEL_FIELD_TYPE[$key]=$type
	_MODEL_FIELD_OPTIONAL[$key]=$optional
	_MODEL_FIELD_HAS_DEFAULT[$key]=$has_default
	_MODEL_FIELD_DEFAULT[$key]=$default
	_MODEL_FIELD_MIN[$key]=$minimum
	_MODEL_FIELD_MAX[$key]=$maximum
	_MODEL_FIELD_PATTERN[$key]=$pattern
	_MODEL_FIELD_ENUM[$key]=$enum
}

function _model_type {
	local type=$1 value=$2 enum=${3-} choice
	local -a choices=()
	case $type in
		string) return 0 ;;
		int) [[ $value =~ ^-?(0|[1-9][0-9]*)$ ]] ;;
		number) _model_number "$value" ;;
		bool) [[ $value == true || $value == false ]] ;;
		json) command jq -es 'length == 1' >/dev/null 2>&1 <<<"$value" ;;
		enum)
			IFS='|' read -r -a choices <<<"$enum"
			for choice in "${choices[@]}"; do
				[[ $value == "$choice" ]] && return 0
			done
			return 1
			;;
	esac
}

function _model_safe_parse {
	(($# == 3)) \
		|| {
			MODEL_ERRORS=("usage: expected input and output associative arrays")
			return 1
		}
	local _MODEL_PARSE_MODEL=$1 _MODEL_PARSE_INPUT_NAME=$2 _MODEL_PARSE_OUTPUT_NAME=$3
	local _MODEL_PARSE_DECLARATION _MODEL_PARSE_FIELD _MODEL_PARSE_KEY
	local _MODEL_PARSE_VALUE _MODEL_PARSE_TYPE
	local -a _MODEL_PARSE_FIELDS=()
	local -A _MODEL_PARSE_VALUES=()
	MODEL_ERRORS=()

	_MODEL_PARSE_DECLARATION=$(declare -p "$_MODEL_PARSE_INPUT_NAME" 2>/dev/null) || :
	[[ $_MODEL_PARSE_DECLARATION == 'declare -A '* ]] \
		|| {
			MODEL_ERRORS+=("$_MODEL_PARSE_INPUT_NAME: expected associative array")
			return 1
		}
	_MODEL_PARSE_DECLARATION=$(declare -p "$_MODEL_PARSE_OUTPUT_NAME" 2>/dev/null) || :
	[[ $_MODEL_PARSE_DECLARATION == 'declare -A '* ]] \
		|| {
			MODEL_ERRORS+=("$_MODEL_PARSE_OUTPUT_NAME: expected associative array")
			return 1
		}
	local -n _MODEL_PARSE_INPUT=$_MODEL_PARSE_INPUT_NAME _MODEL_PARSE_OUTPUT=$_MODEL_PARSE_OUTPUT_NAME
	read -r -a _MODEL_PARSE_FIELDS <<<"${_MODEL_FIELDS[$_MODEL_PARSE_MODEL]-}"

	for _MODEL_PARSE_FIELD in "${!_MODEL_PARSE_INPUT[@]}"; do
		[[ ${_MODEL_FIELD_EXISTS["$_MODEL_PARSE_MODEL.$_MODEL_PARSE_FIELD"]+exists} ]] \
			|| MODEL_ERRORS+=("$_MODEL_PARSE_FIELD: unknown field")
	done
	for _MODEL_PARSE_FIELD in "${_MODEL_PARSE_FIELDS[@]}"; do
		_MODEL_PARSE_KEY="$_MODEL_PARSE_MODEL.$_MODEL_PARSE_FIELD"
		if [[ ${_MODEL_PARSE_INPUT[$_MODEL_PARSE_FIELD]+exists} ]]; then
			_MODEL_PARSE_VALUE=${_MODEL_PARSE_INPUT[$_MODEL_PARSE_FIELD]}
		elif ((_MODEL_FIELD_HAS_DEFAULT[$_MODEL_PARSE_KEY])); then
			_MODEL_PARSE_VALUE=${_MODEL_FIELD_DEFAULT[$_MODEL_PARSE_KEY]}
		elif ((_MODEL_FIELD_OPTIONAL[$_MODEL_PARSE_KEY])); then
			continue
		else
			MODEL_ERRORS+=("$_MODEL_PARSE_FIELD: required")
			continue
		fi

		_MODEL_PARSE_TYPE=${_MODEL_FIELD_TYPE[$_MODEL_PARSE_KEY]}
		if ! _model_type "$_MODEL_PARSE_TYPE" "$_MODEL_PARSE_VALUE" \
			"${_MODEL_FIELD_ENUM[$_MODEL_PARSE_KEY]}"; then
			MODEL_ERRORS+=("$_MODEL_PARSE_FIELD: expected $_MODEL_PARSE_TYPE")
			continue
		fi
		if [[ -n ${_MODEL_FIELD_MIN[$_MODEL_PARSE_KEY]} ]] && ! command jq -en \
			--arg value "$_MODEL_PARSE_VALUE" --arg bound "${_MODEL_FIELD_MIN[$_MODEL_PARSE_KEY]}" \
			'($value | tonumber) >= ($bound | tonumber)' >/dev/null; then
			MODEL_ERRORS+=("$_MODEL_PARSE_FIELD: must be >= ${_MODEL_FIELD_MIN[$_MODEL_PARSE_KEY]}")
			continue
		fi
		if [[ -n ${_MODEL_FIELD_MAX[$_MODEL_PARSE_KEY]} ]] && ! command jq -en \
			--arg value "$_MODEL_PARSE_VALUE" --arg bound "${_MODEL_FIELD_MAX[$_MODEL_PARSE_KEY]}" \
			'($value | tonumber) <= ($bound | tonumber)' >/dev/null; then
			MODEL_ERRORS+=("$_MODEL_PARSE_FIELD: must be <= ${_MODEL_FIELD_MAX[$_MODEL_PARSE_KEY]}")
			continue
		fi
		if [[ -n ${_MODEL_FIELD_PATTERN[$_MODEL_PARSE_KEY]} ]] \
			&& ! [[ $_MODEL_PARSE_VALUE =~ ${_MODEL_FIELD_PATTERN[$_MODEL_PARSE_KEY]} ]]; then
			MODEL_ERRORS+=("$_MODEL_PARSE_FIELD: does not match pattern")
			continue
		fi
		_MODEL_PARSE_VALUES[$_MODEL_PARSE_FIELD]=$_MODEL_PARSE_VALUE
	done

	((${#MODEL_ERRORS[@]} == 0)) || return 1
	_MODEL_PARSE_OUTPUT=()
	for _MODEL_PARSE_FIELD in "${!_MODEL_PARSE_VALUES[@]}"; do
		_MODEL_PARSE_OUTPUT["$_MODEL_PARSE_FIELD"]=${_MODEL_PARSE_VALUES["$_MODEL_PARSE_FIELD"]}
	done
}

function _model_raise {
	local error message=
	for error in "${MODEL_ERRORS[@]}"; do
		message+="${message:+; }$error"
	done
	if declare -F throw >/dev/null; then
		throw ValidationError "$message" 65
		return
	fi
	if declare -F _oop_panic >/dev/null; then
		_oop_panic "ValidationError: $message" || :
	else
		printf 'ValidationError: %s\n' "$message" >&2
	fi
	return 65
}

function _model_dispatch {
	local model=$1 operation=${2-}
	shift 2 || return
	case $operation in
		field) _model_field "$model" "$@" ;;
		safe_parse) _model_safe_parse "$model" "$@" ;;
		parse)
			if _model_safe_parse "$model" "$@"; then
				return 0
			fi
			_model_raise
			;;
		*) _model_panic "$model: expected field, parse, or safe_parse" ;;
	esac
}

function model {
	(($# == 1)) || {
		_model_panic 'model: expected name'
		return
	}
	local name=$1
	_model_identifier "$name" \
		|| {
			_model_panic "model: invalid name $name"
			return
		}
	[[ -z $(type -t "$name") ]] \
		|| {
			_model_panic "model: name already exists: $name"
			return
		}
	command -v jq >/dev/null 2>&1 \
		|| {
			_model_panic 'model: missing dependency: jq'
			return
		}
	_MODEL_FIELDS[$name]=
	eval "function $name { _model_dispatch '$name' \"\$@\"; }"
}
