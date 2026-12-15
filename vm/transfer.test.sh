#!/bin/bash
# transfer.test.sh: regression guard for Den VM handoff pack/unpack.
# Run from anywhere: bash vm/transfer.test.sh
# Rules from the handoff contract:
#  - unpack of pack output reproduces a standalone checkout with the original
#    branch, local commits, staged, unstaged and untracked work; ignored files
#    stay out.
#  - unpack refuses an existing destination and leaves it untouched.
#  - unpack fails closed on a corrupt or truncated bundle.
set -eu

D=$(cd "$(dirname "$0")" && pwd)
cd "$D/.." || exit 1
TMP=$(mktemp -d "${TMPDIR:-/tmp}/transfer-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

# Hermetic git: no user or system config, no prompts, no network.
export GIT_CONFIG_NOSYSTEM=1
export GIT_CONFIG_GLOBAL=/dev/null
export GIT_TERMINAL_PROMPT=0

fail=0
check_eq() {
  # label want got
  if [ "$2" != "$3" ]; then
    echo "FAIL: $1: got [$3] want [$2]"
    fail=1
  fi
}

src="$TMP/src"
git init -q "$src"
git -C "$src" symbolic-ref HEAD refs/heads/main
git -C "$src" config user.name "Transfer Test"
git -C "$src" config user.email "transfer@example.invalid"
git -C "$src" config commit.gpgsign false
printf 'base\n' > "$src/shared.txt"
printf 'ignored.log\n' > "$src/.gitignore"
git -C "$src" add shared.txt .gitignore
git -C "$src" commit -q -m "base"
git -C "$src" checkout -q -b work/handoff
printf 'local commit\n' > "$src/local.txt"
git -C "$src" add local.txt
git -C "$src" commit -q -m "local commit"
printf 'staged\n' > "$src/shared.txt"
git -C "$src" add shared.txt
printf 'unstaged\n' > "$src/shared.txt"
printf 'untracked\n' > "$src/untracked.txt"
printf 'ignored\n' > "$src/ignored.log"
src_head=$(git -C "$src" rev-parse HEAD)

bundle="$TMP/bundle"
if python3 vm/transfer.py pack "$src" > "$bundle" 2>"$TMP/pack.err"; then
  pack_status=0
else
  pack_status=$?
fi
if [ "$pack_status" -ne 0 ]; then
  echo "FAIL: setup pack (exit $pack_status): $(cat "$TMP/pack.err")"
  exit 1
fi
if [ ! -s "$bundle" ]; then
  echo "FAIL: setup pack wrote an empty bundle"
  exit 1
fi

# Rule 1: full work state restored in an independent checkout; ignored excluded.
dst="$TMP/dst"
if python3 vm/transfer.py unpack "$dst" < "$bundle" 2>"$TMP/unpack.err"; then
  unpack_status=0
else
  unpack_status=$?
fi
if [ "$unpack_status" -ne 0 ]; then
  echo "FAIL: roundtrip unpack (exit $unpack_status): $(cat "$TMP/unpack.err")"
  fail=1
fi
rm -rf "$src"
got=$(git -C "$dst" symbolic-ref --short HEAD 2>/dev/null) || got=""
check_eq "roundtrip branch (source removed)" "work/handoff" "$got"
got=$(git -C "$dst" rev-parse HEAD 2>/dev/null) || got=""
check_eq "roundtrip local commit HEAD" "$src_head" "$got"
got=$(git -C "$dst" show :shared.txt 2>/dev/null) || got=""
check_eq "roundtrip staged index" "staged" "$got"
got=$(cat "$dst/shared.txt" 2>/dev/null) || got=""
check_eq "roundtrip unstaged worktree" "unstaged" "$got"
got=$(cat "$dst/untracked.txt" 2>/dev/null) || got=""
check_eq "roundtrip untracked file" "untracked" "$got"
got=$(cat "$dst/local.txt" 2>/dev/null) || got=""
check_eq "roundtrip local commit file" "local commit" "$got"
if [ -e "$dst/ignored.log" ]; then
  echo "FAIL: roundtrip included ignored file ignored.log"
  fail=1
fi

# Rule 2: existing destinations refused and left untouched.
existing="$TMP/existing"
mkdir -p "$existing"
printf 'keep\n' > "$existing/keep.txt"
if python3 vm/transfer.py unpack "$existing" < "$bundle" >/dev/null 2>"$TMP/err"; then
  echo "FAIL: existing destination: unpack exited 0"
  fail=1
fi
got=$(cat "$existing/keep.txt" 2>/dev/null) || got=""
check_eq "existing destination sentinel unchanged" "keep" "$got"
if [ -e "$existing/.git" ] || [ -e "$existing/shared.txt" ]; then
  echo "FAIL: existing destination was written into"
  fail=1
fi
empty="$TMP/existing-empty"
mkdir -p "$empty"
if python3 vm/transfer.py unpack "$empty" < "$bundle" >/dev/null 2>"$TMP/err"; then
  echo "FAIL: existing empty destination: unpack exited 0"
  fail=1
fi
if [ ! -d "$empty" ]; then
  echo "FAIL: existing empty destination was removed"
  fail=1
elif [ -n "$(ls -A "$empty" 2>/dev/null)" ]; then
  echo "FAIL: existing empty destination was written into"
  fail=1
fi

# Rule 3a: a corrupt bundle is refused without creating the destination.
corrupt_bundle="$TMP/corrupt.bundle"
python3 - "$bundle" "$corrupt_bundle" <<'PY'
import sys
data = bytearray(open(sys.argv[1], "rb").read())
data[len(data) // 2] ^= 0xFF
open(sys.argv[2], "wb").write(data)
PY
corrupt_dst="$TMP/corrupt-dst"
if python3 vm/transfer.py unpack "$corrupt_dst" < "$corrupt_bundle" >/dev/null 2>"$TMP/err"; then
  echo "FAIL: corrupt bundle: unpack exited 0"
  fail=1
fi
if [ -e "$corrupt_dst" ]; then
  echo "FAIL: corrupt bundle: destination left behind"
  fail=1
fi

# Rule 3b: a truncated bundle is refused without creating the destination.
truncated_bundle="$TMP/truncated.bundle"
python3 - "$bundle" "$truncated_bundle" <<'PY'
import sys
data = open(sys.argv[1], "rb").read()
open(sys.argv[2], "wb").write(data[: len(data) // 2])
PY
truncated_dst="$TMP/truncated-dst"
if python3 vm/transfer.py unpack "$truncated_dst" < "$truncated_bundle" >/dev/null 2>"$TMP/err"; then
  echo "FAIL: truncated bundle: unpack exited 0"
  fail=1
fi
if [ -e "$truncated_dst" ]; then
  echo "FAIL: truncated bundle: destination left behind"
  fail=1
fi

if [ "$fail" -eq 0 ]; then
  echo "PASS transfer handoff contract (roundtrip state, existing destination, corrupt and truncated bundles)"
fi
exit "$fail"
