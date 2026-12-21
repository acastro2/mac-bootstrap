#!/usr/bin/env bash
# ec2-code-shim-sync.sh HOST — push the den-owned code shim to the EC2 guest.
# Installs ~/.local/bin/code when missing; when its content differs, keeps the
# old file as code.bak.<YYYYmmddHHMMSS> and replaces it. Identical content is
# left untouched. Never deletes anything. Prints one line on success:
#   code shim: ok
#   code shim: installed
#   code shim: repaired (backup <path>)
set -u

HOST="${1:-}"
if [ -z "$HOST" ]; then
  printf 'ec2-code-shim-sync.sh: usage: ec2-code-shim-sync.sh HOST\n' >&2
  exit 2
fi
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$HERE/ec2-code-shim"
if [ ! -f "$SRC" ]; then
  printf 'ec2-code-shim-sync.sh: missing %s\n' "$SRC" >&2
  exit 1
fi

# Remote side: no single quotes here, so the whole script nests in "$HOST" "bash -c '...'".
# Variables below expand in the remote shell, not here.
# shellcheck disable=SC2016
remote='set -eu
dst="$HOME/.local/bin/code"
tmp=$(mktemp "${TMPDIR:-/tmp}/code-shim.XXXXXX") || exit 1
trap "rm -f \"$tmp\"" EXIT
cat >"$tmp"
if [ -L "$dst" ]; then
  bak="$dst.bak.$(date +%Y%m%d%H%M%S)"
  mv "$dst" "$bak"
  install -m 755 "$tmp" "$dst"
  printf "code shim: repaired (backup %s)\n" "$bak"
elif [ ! -e "$dst" ]; then
  mkdir -p "$HOME/.local/bin"
  install -m 755 "$tmp" "$dst"
  printf "code shim: installed\n"
elif cmp -s "$tmp" "$dst"; then
  printf "code shim: ok\n"
else
  bak="$dst.bak.$(date +%Y%m%d%H%M%S)"
  cp -p "$dst" "$bak"
  install -m 755 "$tmp" "$dst"
  printf "code shim: repaired (backup %s)\n" "$bak"
fi'

out=$(ssh -o BatchMode=yes -o ConnectTimeout=10 -o ForwardAgent=no "$HOST" "bash -c '$remote'" <"$SRC" 2>&1)
rc=$?
if [ "$rc" -ne 0 ]; then
  msg=$(printf '%s\n' "$out" | tr -d '\r' | awk 'NF { print; exit }')
  printf 'ec2-code-shim-sync.sh: ssh %s failed (exit %s)%s\n' "$HOST" "$rc" "${msg:+: $msg}" >&2
  exit 1
fi
line=$(printf '%s\n' "$out" | tr -d '\r' | grep -m1 '^code shim: ')
if [ -z "$line" ]; then
  printf 'ec2-code-shim-sync.sh: unexpected output from %s\n' "$HOST" >&2
  exit 1
fi
printf '%s\n' "$line"
