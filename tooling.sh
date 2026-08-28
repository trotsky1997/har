#!/usr/bin/env bash

set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
agent_home=${AGENT_HOME:-"$root/.agent"}
bin="$agent_home/bin"
tool_home="$agent_home/tooling"
export PATH="$bin${PATH:+:$PATH}"
export SHELLCHECKJS_RELEASE=v0.11.0
export SHELLCHECKJS_LOGGER_LEVEL=error

function usage {
	printf 'usage: %s {install|lint|format|check|lsp}\n' "$0" >&2
	exit 2
}

function require_tools {
	local tool
	for tool in "$@"; do
		[[ -x $bin/$tool ]] || {
			printf 'missing %s; run %s install\n' "$tool" "$0" >&2
			exit 127
		}
	done
}

function source_files {
	command find "$root" \
		-type d -name .agent -prune -o \
		-type f \( -name '*.sh' -o -name '*.bash' \) -print0 \
		| command sort -z
}

function install_tools {
	local dependency
	for dependency in npm go; do
		command -v "$dependency" >/dev/null || {
			printf 'missing install dependency: %s\n' "$dependency" >&2
			exit 127
		}
	done

	command mkdir -p -- "$bin" "$tool_home"
	command npm install --prefix "$tool_home" \
		--no-save --no-package-lock --omit=dev --no-audit --no-fund \
		bash-language-server@5.6.0 shellcheck@4.1.0
	command ln -sfn ../tooling/node_modules/.bin/bash-language-server \
		"$bin/bash-language-server"
	command ln -sfn ../tooling/node_modules/.bin/shellcheck "$bin/shellcheck"
	GOBIN="$bin" \
		GOPATH="$tool_home/go" \
		GOMODCACHE="$tool_home/go/pkg/mod" \
		GOCACHE="$tool_home/go/cache" \
		command go install mvdan.cc/sh/v3/cmd/shfmt@v3.13.1

	"$bin/shellcheck" --version
	"$bin/shfmt" --version
	"$bin/bash-language-server" --version
}

function lint {
	local -a files=()
	mapfile -d '' -t files < <(source_files)
	((${#files[@]})) || return 0
	require_tools shellcheck
	"$bin/shellcheck" --external-sources "${files[@]}"
}

function format {
	local -a files=()
	mapfile -d '' -t files < <(source_files)
	((${#files[@]})) || return 0
	require_tools shfmt
	"$bin/shfmt" -ci -bn -w "${files[@]}"
}

function check {
	local file
	local -a files=()
	mapfile -d '' -t files < <(source_files)
	((${#files[@]})) || return 0
	require_tools shellcheck shfmt
	for file in "${files[@]}"; do
		command bash -n "$file"
	done
	"$bin/shellcheck" --external-sources "${files[@]}"
	"$bin/shfmt" -ci -bn -d "${files[@]}"
}

(($# == 1)) || usage
case $1 in
	install) install_tools ;;
	lint) lint ;;
	format) format ;;
	check) check ;;
	lsp)
		require_tools bash-language-server shellcheck shfmt
		exec "$bin/bash-language-server" start
		;;
	*) usage ;;
esac
