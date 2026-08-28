#!/usr/bin/env bash

set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
source "$root/oop.bash"
source "$root/types.bash"

model User
User field name string pattern '^[A-Z][A-Za-z]+$'
User field age int optional min 0 max 130
User field score number optional min 0 max 10
User field role enum 'admin|editor|viewer'
User field active bool default true
User field meta json optional

# shellcheck disable=SC2034 # Passed by name to the model's nameref API.
declare -A raw=(
	[name]=Ada
	[age]=37
	[score]=9.5
	[role]=admin
	[meta]='{"language":"bash"}'
)
declare -A user=()
User parse raw user
[[ ${user[name]} == Ada ]]
[[ ${user[age]} == 37 ]]
[[ ${user[score]} == 9.5 ]]
[[ ${user[role]} == admin ]]
[[ ${user[active]} == true ]]
[[ ${user[meta]} == '{"language":"bash"}' ]]

# shellcheck disable=SC2034 # Passed by name to the model's nameref API.
declare -A bad=(
	[name]=ada
	[age]=131
	[score]=many
	[role]=root
	[active]=yes
	[meta]='{'
	[extra]=nope
)
declare -A unchanged=([keep]=yes)
if User safe_parse bad unchanged; then
	exit 1
fi
[[ ${unchanged[keep]} == yes && ${#unchanged[@]} == 1 ]]
errors=" ${MODEL_ERRORS[*]} "
[[ $errors == *' extra: unknown field '* ]]
[[ $errors == *' name: does not match pattern '* ]]
[[ $errors == *' age: must be <= 130 '* ]]
[[ $errors == *' score: expected number '* ]]
[[ $errors == *' role: expected enum '* ]]
[[ $errors == *' active: expected bool '* ]]
[[ $errors == *' meta: expected json '* ]]

# shellcheck disable=SC2034 # Passed by name to the model's nameref API.
declare -A missing=([name]=Ada [role]=viewer)
declare -A parsed=()
User safe_parse missing parsed
[[ ${parsed[active]} == true && ! ${parsed[age]+exists} ]]

# shellcheck disable=SC2034 # Passed by name to the model's nameref API.
declare -A required=([name]=Ada)
if User safe_parse required parsed; then
	exit 1
fi
[[ ${MODEL_ERRORS[*]} == *'role: required'* ]]

validation_caught=
function catch_validation {
	validation_caught="$1:$2:$3"
}
try User parse bad parsed catch catch_validation
[[ $validation_caught == 65:ValidationError:* ]]

printf 'ok\n'
