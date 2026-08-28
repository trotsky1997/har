#!/usr/bin/env bash
##
## Minimal OOP syntax adapted from lenormf/bash-oop.
## Upstream: https://github.com/lenormf/bash-oop
## License: MIT, see LICENSE.bash-oop
##

[[ ${_OOP_LOADED-} == 1 ]] && return 0
declare -gr _OOP_LOADED=1
declare -Ag _OOP_CLASS_FIELDS=()
declare -Ag _OOP_OBJECT_CLASS=()
declare -Ag _OOP_VALUES=()
declare -Ag _OOP_MODULES=()
declare -Ag _OOP_PACKAGE_PATHS=()
declare -Ag _OOP_IMPORTS=()
declare -g _OOP_EXCEPTION_TYPE=
declare -g _OOP_EXCEPTION_MESSAGE=
declare -g _OOP_EXCEPTION_STATUS=0

function _oop_panic {
	printf '%s\n' "$*" >&2
	return 1
}

function _oop_identifier {
	[[ $1 =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]
}

function throw {
	(($# == 2 || $# == 3)) \
		|| {
			_oop_panic 'throw: expected type message [status]'
			return
		}
	local type=$1
	local message=$2
	local status=${3:-1}
	_oop_identifier "$type" \
		|| {
			_oop_panic "throw: invalid exception type $type"
			return
		}
	if [[ ! $status =~ ^[0-9]+$ ]] || ((status <= 0 || status >= 256)); then
		_oop_panic "throw: invalid status $status"
		return
	fi
	_OOP_EXCEPTION_TYPE=$type
	_OOP_EXCEPTION_MESSAGE=$message
	_OOP_EXCEPTION_STATUS=$status
	return "$status"
}

function try {
	local _OOP_TRY_SIDE=try
	local _OOP_TRY_ARGUMENT _OOP_TRY_SAVED_TRAP
	local _OOP_TRY_ACTION_STATUS=0 _OOP_TRY_CATCH_STATUS=0
	local _OOP_TRY_ERROR_TYPE _OOP_TRY_ERROR_MESSAGE
	local _OOP_TRY_UNWIND_STATUS=0 _OOP_TRY_PROBE=1 _OOP_TRY_SUPPRESSED=0
	local _OOP_TRY_HAD_ERRTRACE=0 _OOP_TRY_HAD_ERREXIT=0
	local -a _OOP_TRY_ACTION=()
	local -a _OOP_TRY_HANDLER=()
	for _OOP_TRY_ARGUMENT in "$@"; do
		if [[ $_OOP_TRY_SIDE == try && $_OOP_TRY_ARGUMENT == catch ]]; then
			_OOP_TRY_SIDE=catch
		elif [[ $_OOP_TRY_SIDE == try ]]; then
			_OOP_TRY_ACTION+=("$_OOP_TRY_ARGUMENT")
		else
			_OOP_TRY_HANDLER+=("$_OOP_TRY_ARGUMENT")
		fi
	done
	((${#_OOP_TRY_ACTION[@]} && ${#_OOP_TRY_HANDLER[@]})) \
		|| {
			_oop_panic 'try: expected command... catch handler...'
			return
		}

	_OOP_TRY_SAVED_TRAP=$(builtin trap -p ERR)
	[[ $- == *E* ]] && _OOP_TRY_HAD_ERRTRACE=1
	[[ $- == *e* ]] && _OOP_TRY_HAD_ERREXIT=1
	builtin set +e
	builtin set -E
	builtin trap '
		_OOP_TRY_UNWIND_STATUS=$?
		if (( _OOP_TRY_PROBE )); then
			_OOP_TRY_PROBE=0
		elif [[ ${FUNCNAME[0]-} != try ]]; then
			builtin return "$_OOP_TRY_UNWIND_STATUS"
		fi
	' ERR

	false
	((_OOP_TRY_PROBE)) && _OOP_TRY_SUPPRESSED=1
	_OOP_EXCEPTION_TYPE=
	_OOP_EXCEPTION_MESSAGE=
	_OOP_EXCEPTION_STATUS=0
	if ((!_OOP_TRY_SUPPRESSED)); then
		"${_OOP_TRY_ACTION[@]}"
		_OOP_TRY_ACTION_STATUS=$?
		if ((_OOP_TRY_ACTION_STATUS != 0)); then
			_OOP_TRY_ERROR_TYPE=${_OOP_EXCEPTION_TYPE:-CommandError}
			_OOP_TRY_ERROR_MESSAGE=${_OOP_EXCEPTION_MESSAGE:-${_OOP_TRY_ACTION[0]} exited with status $_OOP_TRY_ACTION_STATUS}
			_OOP_EXCEPTION_TYPE=
			_OOP_EXCEPTION_MESSAGE=
			_OOP_EXCEPTION_STATUS=0
			"${_OOP_TRY_HANDLER[@]}" \
				"$_OOP_TRY_ACTION_STATUS" \
				"$_OOP_TRY_ERROR_TYPE" \
				"$_OOP_TRY_ERROR_MESSAGE"
			_OOP_TRY_CATCH_STATUS=$?
			if ((_OOP_TRY_CATCH_STATUS == 0)); then
				_OOP_EXCEPTION_TYPE=
				_OOP_EXCEPTION_MESSAGE=
				_OOP_EXCEPTION_STATUS=0
			elif [[ -z $_OOP_EXCEPTION_TYPE ]]; then
				_OOP_EXCEPTION_TYPE=CatchError
				_OOP_EXCEPTION_MESSAGE="${_OOP_TRY_HANDLER[0]} exited with status $_OOP_TRY_CATCH_STATUS"
				_OOP_EXCEPTION_STATUS=$_OOP_TRY_CATCH_STATUS
			fi
		fi
	fi

	builtin trap - ERR
	[[ -z $_OOP_TRY_SAVED_TRAP ]] || builtin eval "$_OOP_TRY_SAVED_TRAP"
	((_OOP_TRY_HAD_ERRTRACE)) || builtin set +E
	if ((_OOP_TRY_SUPPRESSED)); then
		printf '%s\n' 'try: cannot run in if/while/until/&&/||/! context' >&2
		_OOP_TRY_CATCH_STATUS=2
	elif ((_OOP_TRY_ACTION_STATUS == 0)); then
		_OOP_TRY_CATCH_STATUS=0
	fi
	((_OOP_TRY_HAD_ERREXIT)) && builtin set -e
	builtin return "$_OOP_TRY_CATCH_STATUS"
}

# math.bash exports math::add; `from ./math.bash import add` binds only `add`.
function from {
	(($# >= 3)) && [[ $2 == import ]] \
		|| {
			_oop_panic 'from: expected module import symbol...'
			return
		}
	local module=$1
	shift 2
	[[ $module == *.bash ]] || module+=.bash

	local module_file=${module##*/}
	local module_dir=${module%/*}
	local package_name=${module_file%.bash}
	local module_path definitions symbol qualified existing imported
	[[ $module_dir != "$module" ]] || module_dir=.
	_oop_identifier "$package_name" \
		|| {
			_oop_panic "from: invalid package name $package_name"
			return
		}
	module_dir=$(cd -- "$module_dir" 2>/dev/null && pwd) \
		|| {
			_oop_panic "from: package directory not found: $module_dir"
			return
		}
	module_path="$module_dir/$module_file"
	[[ -r $module_path ]] \
		|| {
			_oop_panic "from: package not readable: $module_path"
			return
		}

	existing=${_OOP_PACKAGE_PATHS[$package_name]-}
	[[ -z $existing || $existing == "$module_path" ]] \
		|| {
			_oop_panic "from: package $package_name already loaded from $existing"
			return
		}

	if [[ ! ${_OOP_MODULES[$module_path]+loaded} ]]; then
		# ponytail: function-only modules; serialize namespaced variables if modules need them.
		definitions=$(
			# Package paths are intentionally resolved at runtime.
			# shellcheck disable=SC1090
			source "$module_path" >/dev/null || exit "$?"
			while read -r _ _ qualified; do
				[[ $qualified == "$package_name::"* ]] \
					&& declare -f "$qualified"
			done < <(declare -F)
			:
		) || {
			_oop_panic "from: failed to load package $module_path"
			return
		}
		[[ -n $definitions ]] \
			|| {
				_oop_panic "from: package exports no $package_name:: functions"
				return
			}
		eval "$definitions" \
			|| {
				_oop_panic "from: invalid package $module_path"
				return
			}
		_OOP_MODULES[$module_path]=$package_name
		_OOP_PACKAGE_PATHS[$package_name]=$module_path
	fi

	for symbol in "$@"; do
		_oop_identifier "$symbol" \
			|| {
				_oop_panic "from $package_name: invalid symbol $symbol"
				return
			}
		qualified="$package_name::$symbol"
		declare -F "$qualified" >/dev/null \
			|| {
				_oop_panic "from $package_name: no export $symbol"
				return
			}
		imported=${_OOP_IMPORTS[$symbol]-}
		[[ -z $imported || $imported == "$qualified" ]] \
			|| {
				_oop_panic "from $package_name: name $symbol already imported"
				return
			}
		[[ -z $(type -t "$symbol") || $imported == "$qualified" ]] \
			|| {
				_oop_panic "from $package_name: name $symbol already exists"
				return
			}
	done

	for symbol in "$@"; do
		qualified="$package_name::$symbol"
		eval "function $symbol { '$qualified' \"\$@\"; }"
		_OOP_IMPORTS[$symbol]=$qualified
	done
}

function _oop_new {
	local class_name=$1
	local instance_name=${2-}
	shift 2 || return

	_oop_identifier "$instance_name" \
		|| {
			_oop_panic "$class_name: invalid instance name $instance_name"
			return
		}
	[[ ! ${_OOP_OBJECT_CLASS[$instance_name]+exists} ]] \
		|| {
			_oop_panic "$class_name: instance $instance_name already exists"
			return
		}
	[[ $(type -t "$instance_name") != function ]] \
		|| {
			_oop_panic "$class_name: function $instance_name already exists"
			return
		}

	_OOP_OBJECT_CLASS[$instance_name]=$class_name
	eval "function $instance_name { _oop_dispatch '$instance_name' \"\$@\"; }"

	if declare -F "ctor_${class_name}" >/dev/null \
		&& ! "ctor_${class_name}" "$instance_name" "$@"; then
		local key
		for key in "${!_OOP_VALUES[@]}"; do
			[[ $key == "$instance_name."* ]] && unset "_OOP_VALUES[$key]"
		done
		unset "_OOP_OBJECT_CLASS[$instance_name]"
		unset -f "$instance_name"
		return 1
	fi
}

function _oop_dispatch {
	local instance_name=$1
	local operator=${2-}
	local member=${3-}
	local class_name=${_OOP_OBJECT_CLASS[$instance_name]}
	shift 3 || return

	_oop_identifier "$member" \
		|| {
			_oop_panic "$instance_name: invalid member $member"
			return
		}

	case $operator in
		.)
			[[ ${_OOP_CLASS_FIELDS["$class_name.$member"]+exists} ]] \
				|| {
					_oop_panic "$instance_name: no field $member"
					return
				}
			if (($# == 0)); then
				printf '%s' "${_OOP_VALUES["$instance_name.$member"]-}"
			elif [[ $1 == = && $# == 2 ]]; then
				_OOP_VALUES["$instance_name.$member"]=$2
			else
				_oop_panic "$instance_name: use '$member' or '$member = value'"
			fi
			;;
		!)
			local method="${member}_${class_name}"
			declare -F "$method" >/dev/null \
				|| {
					_oop_panic "$instance_name: no method $member"
					return
				}
			"$method" "$instance_name" "$@"
			;;
		*)
			_oop_panic "$instance_name: unknown operator $operator"
			;;
	esac
}

function class {
	(($# >= 3)) || {
		_oop_panic 'class: expected name { fields }'
		return
	}
	local class_name=$1
	[[ $2 == \{ && ${!#} == \} ]] \
		|| {
			_oop_panic "class $class_name: missing braces"
			return
		}
	_oop_identifier "$class_name" \
		|| {
			_oop_panic "class: invalid name $class_name"
			return
		}
	[[ $(type -t "$class_name") != function ]] \
		|| {
			_oop_panic "class: $class_name already exists"
			return
		}

	shift 2
	while (($# > 1)); do
		_oop_identifier "$1" \
			|| {
				_oop_panic "class $class_name: invalid field $1"
				return
			}
		_OOP_CLASS_FIELDS["$class_name.$1"]=1
		shift
	done

	eval "function $class_name { _oop_new '$class_name' \"\$@\"; }"
}
