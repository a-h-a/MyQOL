#!/bin/sh
# dev/check.sh - syntax-check every shipped file and run the offline suite.
#
# Usage: dev/check.sh        (from anywhere; paths are resolved from this file)

set -eu

addon_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$addon_dir"

toolchain="$addon_dir/dev/.toolchain/lua-5.1.5/src"
if [ -x "$toolchain/lua" ] && [ -x "$toolchain/luac" ]; then
    lua="$toolchain/lua"
    luac="$toolchain/luac"
elif command -v lua5.1 >/dev/null 2>&1 && command -v luac5.1 >/dev/null 2>&1; then
    lua=lua5.1
    luac=luac5.1
elif command -v lua >/dev/null 2>&1 && command -v luac >/dev/null 2>&1; then
    lua=lua
    luac=luac
else
    echo "no Lua 5.1 interpreter found; see dev/README.md for the one-time build" >&2
    exit 2
fi

# Files that ship: everything the TOC loads (comments and directives skipped).
shipped=$(sed -e 's/[[:space:]]*$//' MyQol.toc | grep -E '\.lua$' || true)

status=0
for file in $shipped dev/mock/wow.lua dev/run.lua; do
    if ! "$luac" -p "$file"; then
        echo "syntax error: $file" >&2
        status=1
    fi
done
[ "$status" -eq 0 ] || exit "$status"

# A file on disk that the TOC forgot to list is a silent bug in-game.
for file in $(find . -name '*.lua' -not -path './dev/*' -not -path './wow-ui-source/*' -not -path './.agents/*' | sed 's|^\./||' | sort); do
    printf '%s\n' "$shipped" | grep -qxF "$file" || echo "warning: $file is not listed in MyQol.toc" >&2
done

exec "$lua" dev/run.lua
