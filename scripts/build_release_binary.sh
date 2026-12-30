#!/bin/sh
# Builds the archive a release carries for this system: OUT/flint-<linux|darwin>-<x86_64|arm64>.tar.gz. The binary must
# run on a machine without Crystal or its libraries, so the build fails when it needs one the system does not have.
#
# Usage: scripts/build_release_binary.sh OUT [VERSION]     VERSION: fail unless the binary says it is this one
#
# Linux: run it in crystallang/crystal:<version>-alpine after `apk add sqlite-static`. macOS: Crystal's own archive,
# which brings static libraries, and Homebrew's openssl@3 (SQLite is part of the system there).
set -eu

out=${1:?usage: $0 OUT [VERSION]}
expected=${2:-}
cd "$(dirname "$0")/.."

case "$(uname -s)" in
  Linux) os=linux ;;
  Darwin) os=darwin ;;
  *) echo "no release binary for $(uname -s)" >&2; exit 1 ;;
esac
case "$(uname -m)" in
  x86_64) cpu=x86_64 ;;
  arm64 | aarch64) cpu=arm64 ;;
  *) echo "no release binary for $(uname -m)" >&2; exit 1 ;;
esac

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$out" "$work/static"
[ -d lib/cql ] || shards install --production

if [ "$os" = linux ]; then
  crystal build src/cli.cr -o "$work/flint" --no-debug --static
  strip "$work/flint"
  linked=$(readelf -d "$work/flint" | grep NEEDED || true)
else
  # The linker takes the first directory that has a library, and there is no .dylib in this one.
  for library in ssl crypto; do
    ln -s "$(brew --prefix openssl@3)/lib/lib$library.a" "$work/static/"
  done
  for library in gc pcre2-8 yaml; do
    ln -s "$(crystal env CRYSTAL_LIBRARY_PATH | tr : '\n' | tail -n 1)/lib$library.a" "$work/static/"
  done
  for file in "$work"/static/*.a; do
    [ -f "$file" ] || { echo "no static library at $(readlink "$file")" >&2; exit 1; }
  done
  crystal build src/cli.cr -o "$work/flint" --no-debug --link-flags "-L$work/static"
  linked=$(otool -L "$work/flint" | tail -n +2 | grep -vE '^[[:space:]]+(/usr/lib/|/System/)' || true)
fi
if [ -n "$linked" ]; then
  echo "the binary needs libraries a user may not have:" >&2
  echo "$linked" >&2
  exit 1
fi

said=$("$work/flint" version | sed -n 's/^flint //p')
if [ -n "$expected" ] && [ "$said" != "$expected" ]; then
  echo "the binary says it is $said, not $expected" >&2
  exit 1
fi

cp LICENSE "$work/"
archive="flint-$os-$cpu.tar.gz"
tar -czf "$out/$archive" -C "$work" flint LICENSE
echo "$out/$archive: flint $said"
