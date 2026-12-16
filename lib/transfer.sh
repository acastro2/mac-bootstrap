# shellcheck shell=bash
# lib/transfer.sh — move one idle OpenCode session between Lima and EC2.
# The Mac orchestrates over the pinned ssh aliases lima-agent and den-ec2,
# with no SSH agent forwarding. Worktree content moves as a self-verifying
# bundle from vm/transfer.py; the chat moves with opencode session export and
# import --directory; portable harness context moves through `harness transfer`
# prepare/stage/release/activate. No raw SQLite database or harness state is
# copied. Bash 3.2.

# shellcheck disable=SC2016  # expanded by the remote shell, not the Mac shell
DEN_TRANSFER_REMOTE_ENV='PATH="$HOME/.local/share/mise/shims:$HOME/.local/bin:$HOME/.agents/skills/harness/bin:$HOME/.opencode/bin:/home/linuxbrew/.linuxbrew/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"; export PATH; if [ -d "${XDG_RUNTIME_DIR:-/run/user/$(id -u)}" ]; then XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"; export XDG_RUNTIME_DIR; fi; '
DEN_TRANSFER_SSH_OPTS=(-o BatchMode=yes -o ForwardAgent=no -o ClearAllForwardings=yes -o PermitLocalCommand=no -o ConnectTimeout=15 -o ServerAliveInterval=15 -o ServerAliveCountMax=3)

# Globals used by the EXIT trap for rollback and recovery.
DEN_TRANSFER_RUNNING=0
DEN_TRANSFER_PHASE=""
DEN_TRANSFER_SESSION=""
DEN_TRANSFER_ID=""
DEN_TRANSFER_SOURCE=""
DEN_TRANSFER_TARGET=""
DEN_TRANSFER_SOURCE_WORKTREE=""
DEN_TRANSFER_TARGET_WORKTREE=""
DEN_TRANSFER_DEST_SESSION=""
DEN_TRANSFER_SOURCE_PREPARED=0
DEN_TRANSFER_TARGET_UNPACKED=0
DEN_TRANSFER_STATE_DIR=""
DEN_TRANSFER_STATE_FILE=""
DEN_TRANSFER_PREPARE_STATE=""
DEN_TRANSFER_RELEASE_STATE=""
DEN_TRANSFER_STAGE_STATE=""
DEN_TRANSFER_LOCK=""
DEN_TRANSFER_TMP=""

den_transfer_shq() {
  local s=${1-}
  printf "'%s'" "$(printf '%s' "$s" | sed "s/'/'\\\\''/g")"
}

den_transfer_ssh() { # ALIAS REMOTE_COMMAND
  local alias=${1:-} cmd=${2:-}
  # shellcheck disable=SC2029  # command and remote PATH expand on this Mac on purpose
  ssh "${DEN_TRANSFER_SSH_OPTS[@]}" "$alias" "${DEN_TRANSFER_REMOTE_ENV}${cmd}"
}

den_transfer_valid_id() { # VALUE
  case ${1:-} in
    ''|*[!A-Za-z0-9._-]*|.*) return 1 ;;
  esac
  return 0
}

den_transfer_tail() { # FILE
  tail -n 3 "$1" 2>/dev/null | tr '\n' ' '
}

den_transfer_cleanup_tmp() {
  if [ -n "${DEN_TRANSFER_TMP:-}" ] && [ -d "$DEN_TRANSFER_TMP" ]; then
    rm -rf -- "$DEN_TRANSFER_TMP"
  fi
  DEN_TRANSFER_TMP=""
}

den_transfer_state_remove() {
  if [ -n "${DEN_TRANSFER_STATE_FILE:-}" ]; then
    rm -f -- "$DEN_TRANSFER_STATE_FILE"
  fi
  if [ -n "${DEN_TRANSFER_PREPARE_STATE:-}" ]; then
    rm -f -- "$DEN_TRANSFER_PREPARE_STATE"
  fi
  if [ -n "${DEN_TRANSFER_RELEASE_STATE:-}" ]; then
    rm -f -- "$DEN_TRANSFER_RELEASE_STATE"
  fi
  if [ -n "${DEN_TRANSFER_STAGE_STATE:-}" ]; then
    rm -f -- "$DEN_TRANSFER_STAGE_STATE"
  fi
}

den_transfer_release_lock() {
  if [ -n "${DEN_TRANSFER_LOCK:-}" ]; then
    rm -f -- "$DEN_TRANSFER_LOCK/pid" 2>/dev/null || true
    rmdir -- "$DEN_TRANSFER_LOCK" 2>/dev/null || true
    DEN_TRANSFER_LOCK=""
  fi
}

den_transfer_state_write() {
  [ -n "${DEN_TRANSFER_STATE_FILE:-}" ] || return 1
  mkdir -p "$DEN_TRANSFER_STATE_DIR" || return 1
  chmod 700 "$DEN_TRANSFER_STATE_DIR" 2>/dev/null || true
  python3 - "$DEN_TRANSFER_STATE_FILE" "$DEN_TRANSFER_PHASE" \
    "$DEN_TRANSFER_SESSION" "$DEN_TRANSFER_ID" "$DEN_TRANSFER_SOURCE" \
    "$DEN_TRANSFER_TARGET" "$DEN_TRANSFER_SOURCE_WORKTREE" \
    "$DEN_TRANSFER_TARGET_WORKTREE" "$DEN_TRANSFER_DEST_SESSION" \
    "$DEN_TRANSFER_SOURCE_PREPARED" "$DEN_TRANSFER_TARGET_UNPACKED" \
    "$DEN_TRANSFER_PREPARE_STATE" "$DEN_TRANSFER_RELEASE_STATE" "$DEN_TRANSFER_STAGE_STATE" <<'PY'
import json, os, sys, tempfile
(path, phase, session, tid, source, target, swt, twt, dest,
 sp, tu, prep, rel, stage) = sys.argv[1:15]
obj = {
    "phase": phase,
    "session": session,
    "transfer_id": tid,
    "source": source,
    "target": target,
    "source_worktree": swt,
    "target_worktree": twt,
    "dest_session": dest,
    "source_prepared": sp == "1",
    "target_unpacked": tu == "1",
    "prepare_file": prep or "",
    "release_file": rel or "",
    "stage_file": stage or "",
}
d = os.path.dirname(path)
fd, tmp = tempfile.mkstemp(prefix=".transfer-state-", dir=d)
try:
    with os.fdopen(fd, "w") as fh:
        json.dump(obj, fh, sort_keys=True)
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)
except Exception:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    raise
PY
}

den_transfer_state_field() { # FILE KEY
  python3 - "$1" "$2" <<'PY'
import json, sys
try:
    with open(sys.argv[1], "r", encoding="utf-8") as fh:
        obj = json.load(fh)
except Exception:
    sys.exit(1)
if not isinstance(obj, dict):
    sys.exit(1)
v = obj.get(sys.argv[2], "")
if isinstance(v, bool):
    print("1" if v else "0")
elif v is None:
    print("")
else:
    print(str(v))
PY
}

den_transfer_state_load() { # FILE
  local f=$1 v
  DEN_TRANSFER_PHASE=$(den_transfer_state_field "$f" phase) || return 1
  DEN_TRANSFER_SESSION=$(den_transfer_state_field "$f" session) || return 1
  DEN_TRANSFER_ID=$(den_transfer_state_field "$f" transfer_id) || return 1
  DEN_TRANSFER_SOURCE=$(den_transfer_state_field "$f" source) || return 1
  DEN_TRANSFER_TARGET=$(den_transfer_state_field "$f" target) || return 1
  DEN_TRANSFER_SOURCE_WORKTREE=$(den_transfer_state_field "$f" source_worktree) || return 1
  DEN_TRANSFER_TARGET_WORKTREE=$(den_transfer_state_field "$f" target_worktree) || return 1
  DEN_TRANSFER_DEST_SESSION=$(den_transfer_state_field "$f" dest_session) || return 1
  v=$(den_transfer_state_field "$f" source_prepared) || return 1
  DEN_TRANSFER_SOURCE_PREPARED=$v
  v=$(den_transfer_state_field "$f" target_unpacked) || return 1
  DEN_TRANSFER_TARGET_UNPACKED=$v
  DEN_TRANSFER_PREPARE_STATE=$(den_transfer_state_field "$f" prepare_file) || return 1
  DEN_TRANSFER_RELEASE_STATE=$(den_transfer_state_field "$f" release_file) || return 1
  DEN_TRANSFER_STAGE_STATE=$(den_transfer_state_field "$f" stage_file) || return 1
  if [ -z "$DEN_TRANSFER_SESSION" ] || [ -z "$DEN_TRANSFER_ID" ] ||
    [ -z "$DEN_TRANSFER_SOURCE" ] || [ -z "$DEN_TRANSFER_TARGET" ]; then
    return 1
  fi
  local dir
  dir=$(dirname "$f")
  if [ -z "$DEN_TRANSFER_PREPARE_STATE" ]; then
    DEN_TRANSFER_PREPARE_STATE="$dir/$DEN_TRANSFER_ID.prepare.json"
  fi
  if [ -z "$DEN_TRANSFER_RELEASE_STATE" ]; then
    DEN_TRANSFER_RELEASE_STATE="$dir/$DEN_TRANSFER_ID.release.json"
  fi
  if [ -z "$DEN_TRANSFER_STAGE_STATE" ]; then
    DEN_TRANSFER_STAGE_STATE="$dir/$DEN_TRANSFER_ID.stage.json"
  fi
  return 0
}

den_transfer_lock_acquire() {
  mkdir -p "$DEN_TRANSFER_STATE_DIR" || return 1
  chmod 700 "$DEN_TRANSFER_STATE_DIR" 2>/dev/null || true
  DEN_TRANSFER_LOCK="$DEN_TRANSFER_STATE_DIR/lock"
  if ! mkdir "$DEN_TRANSFER_LOCK" 2>/dev/null; then
    local pid=""
    pid=$(cat "$DEN_TRANSFER_LOCK/pid" 2>/dev/null) || pid=""
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
      ui_err "another den sessions move is running (PID $pid)"
      DEN_TRANSFER_LOCK=""
      return 1
    fi
    ui_warn "clearing a stale transfer lock"
    rm -f -- "$DEN_TRANSFER_LOCK/pid" 2>/dev/null || true
    rmdir -- "$DEN_TRANSFER_LOCK" 2>/dev/null || {
      DEN_TRANSFER_LOCK=""
      return 1
    }
    mkdir "$DEN_TRANSFER_LOCK" 2>/dev/null || {
      DEN_TRANSFER_LOCK=""
      return 1
    }
  fi
  printf '%s\n' "$$" >"$DEN_TRANSFER_LOCK/pid" 2>/dev/null || true
  return 0
}

den_transfer_new_id() {
  local rnd=""
  rnd=$(od -An -N6 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n') || rnd=""
  [ -n "$rnd" ] || rnd="$$$(date +%s)"
  printf 'tr-%s-%s' "$(date -u +%Y%m%dT%H%M%SZ)" "$rnd"
}

den_transfer_preflight() { # ALIAS LABEL
  local alias=$1 label=$2 out=""
  # shellcheck disable=SC2016  # remote shell expands $c
  out=$(den_transfer_ssh "$alias" \
    'for c in opencode harness python3 git; do command -v "$c" >/dev/null 2>&1 || { echo "missing:$c"; exit 1; }; done' 2>/dev/null) || {
    ui_err "$label: missing required guest command (${out:-ssh failed})"
    return 1
  }
  return 0
}

den_transfer_active_check() { # ALIAS SESSION LABEL
  local alias=$1 session=$2 label=$3 out="" rc=0
  if ! out=$(den_transfer_ssh "$alias" 'opencode api GET /api/session/active' 2>/dev/null); then
    ui_err "$label: cannot read OpenCode active sessions (fail closed)"
    return 1
  fi
  printf '%s' "$out" | python3 -c '
import json, sys
sid = sys.argv[1]
try:
    obj = json.load(sys.stdin)
except Exception:
    sys.exit(2)
data = obj.get("data") if isinstance(obj, dict) else None
if not isinstance(data, dict):
    sys.exit(2)
sys.exit(1 if sid in data else 0)
' "$session"
  rc=$?
  case $rc in
    0) return 0 ;;
    1) ui_err "$label: session $session is active; stop its tasks and retry"; return 1 ;;
    *) ui_err "$label: unknown OpenCode active-session state (fail closed)"; return 1 ;;
  esac
}

den_transfer_session_get_file() { # ALIAS SESSION OUT_FILE LABEL
  local alias=$1 session=$2 out_file=$3 label=$4 rc=0
  if ! den_transfer_ssh "$alias" "opencode api GET $(den_transfer_shq "/api/session/$session")" >"$out_file" 2>"$DEN_TRANSFER_TMP/session.err"; then
    ui_err "$label: session $session was not found (or OpenCode failed): $(den_transfer_tail "$DEN_TRANSFER_TMP/session.err")"
    return 1
  fi
  return 0
}

den_transfer_validate_session_file() { # FILE SESSION EXPECTED_WORKTREE LABEL
  python3 - "$1" "$2" "$3" "$4" <<'PY'
import json, sys
path, sid, wt, label = sys.argv[1:5]
try:
    with open(path, "r", encoding="utf-8") as fh:
        obj = json.load(fh)
except Exception:
    sys.stderr.write("%s: invalid OpenCode session JSON\n" % label)
    sys.exit(1)
data = obj.get("data") if isinstance(obj, dict) else None
if not isinstance(data, dict) or data.get("id") != sid:
    sys.stderr.write("%s: session id mismatch\n" % label)
    sys.exit(1)
loc = data.get("location")
directory = loc.get("directory") if isinstance(loc, dict) else None
if not isinstance(directory, str) or directory.rstrip("/") != wt.rstrip("/"):
    sys.stderr.write("%s: session belongs to a different project worktree (fail closed)\n" % label)
    sys.exit(1)
PY
}

den_transfer_session_absent() { # ALIAS SESSION LABEL
  local alias=$1 session=$2 label=$3 out="" err="" rc=0
  out=$(den_transfer_ssh "$alias" "opencode api GET $(den_transfer_shq "/api/session/$session")" 2>"$DEN_TRANSFER_TMP/absent.err") || rc=$?
  if [ "$rc" -eq 0 ]; then
    ui_err "$label: session $session already exists on target (refusing overwrite)"
    return 1
  fi
  err=$(cat "$DEN_TRANSFER_TMP/absent.err" 2>/dev/null || true)
  case $out$err in
    *SessionNotFoundError*|*"Session not found"*|*"HTTP 404"*) return 0 ;;
  esac
  ui_err "$label: could not confirm session $session is absent (fail closed): $(printf '%s' "$err" | tr '\n' ' ')"
  return 1
}

den_transfer_validate_prepare() { # FILE TRANSFER_ID
  python3 - "$1" "$2" <<'PY'
import json, os, sys
path, tid = sys.argv[1:3]
try:
    with open(path, "r", encoding="utf-8") as fh:
        obj = json.load(fh)
except Exception:
    sys.stderr.write("source prepare output is not valid JSON\n")
    sys.exit(1)
if not isinstance(obj, dict):
    sys.stderr.write("source prepare output is not a JSON object\n")
    sys.exit(1)
if "payload" in obj or "transferId" in obj or "commitment" in obj:
    if obj.get("version") not in (None, 1):
        sys.stderr.write("source prepare JSON version is not supported\n")
        sys.exit(1)
    if obj.get("transferId") != tid:
        sys.stderr.write("source prepare JSON transfer id mismatch\n")
        sys.exit(1)
    token = obj.get("token")
    commitment = obj.get("commitment")
    if not isinstance(token, str) or not token or token != commitment:
        sys.stderr.write("source prepare JSON token or commitment is invalid\n")
        sys.exit(1)
    payload = obj.get("payload")
    if not isinstance(payload, dict):
        sys.stderr.write("source prepare JSON is missing payload\n")
        sys.exit(1)
    if set(payload.keys()) - {"title", "objective", "steps"}:
        sys.stderr.write("source prepare payload has unexpected fields\n")
        sys.exit(1)
    if not isinstance(payload.get("title"), (str, type(None))) or not isinstance(payload.get("objective"), (str, type(None))):
        sys.stderr.write("source prepare payload title or objective is invalid\n")
        sys.exit(1)
    steps = payload.get("steps")
    if not isinstance(steps, list):
        sys.stderr.write("source prepare JSON is missing steps\n")
        sys.exit(1)
    for step in steps:
        if not isinstance(step, dict) or not isinstance(step.get("text"), str):
            sys.stderr.write("source prepare payload step is invalid\n")
            sys.exit(1)
else:
    if not isinstance(obj.get("title"), str) or not isinstance(obj.get("objective"), str):
        sys.stderr.write("source prepare JSON is missing title or objective\n")
        sys.exit(1)
    if not isinstance(obj.get("steps"), list):
        sys.stderr.write("source prepare JSON is missing steps\n")
        sys.exit(1)
wt = obj.get("worktree")
if not isinstance(wt, str) or not wt:
    sys.stderr.write("source prepare JSON is missing worktree\n")
    sys.exit(1)
if any(ord(c) < 0x20 or ord(c) == 0x7f for c in wt):
    sys.stderr.write("source prepare worktree has control characters\n")
    sys.exit(1)
if not os.path.isabs(wt):
    sys.stderr.write("source prepare worktree is not absolute\n")
    sys.exit(1)
wt = os.path.normpath(wt)
if wt == "/":
    sys.stderr.write("source prepare worktree is the filesystem root\n")
    sys.exit(1)
print(wt)
PY
}

den_transfer_validate_export() { # FILE SESSION EXPECTED_WORKTREE
  python3 - "$1" "$2" "$3" <<'PY'
import json, sys
path, sid, wt = sys.argv[1:4]
try:
    with open(path, "r", encoding="utf-8") as fh:
        obj = json.load(fh)
except Exception:
    sys.stderr.write("opencode session export is not valid JSON\n")
    sys.exit(1)
if not isinstance(obj, dict):
    sys.stderr.write("opencode session export is not an object\n")
    sys.exit(1)
info = obj.get("info")
messages = obj.get("messages")
if not isinstance(info, dict) or not isinstance(messages, list):
    sys.stderr.write("opencode session export is missing info or messages\n")
    sys.exit(1)
if info.get("id") != sid:
    sys.stderr.write("opencode session export id mismatch\n")
    sys.exit(1)
if info.get("parentID"):
    sys.stderr.write("child session export is not supported (move the root session)\n")
    sys.exit(1)
loc = info.get("location")
directory = loc.get("directory") if isinstance(loc, dict) else None
if not isinstance(directory, str) or directory.rstrip("/") != wt.rstrip("/"):
    sys.stderr.write("opencode session export belongs to a different worktree (fail closed)\n")
    sys.exit(1)
PY
}

den_transfer_rewrite_export() { # SRC_EXPORT SRC_SESSION OUT_FILE
  python3 - "$1" "$2" "$3" <<'PY'
import json, os, re, secrets, sys, tempfile, time

src, old_sid, out_path = sys.argv[1:4]
ALPHABET = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
counter = 0


def fail(msg):
    sys.stderr.write(msg + "\n")
    sys.exit(1)


def fresh_id(prefix):
    global counter
    counter += 1
    value = ((int(time.time() * 1000) << 12) + counter) & ((1 << 48) - 1)
    return prefix + format(value, "012x") + "".join(secrets.choice(ALPHABET) for _ in range(14))


try:
    with open(src, "r", encoding="utf-8") as fh:
        obj = json.load(fh)
except Exception:
    fail("opencode session export is not valid JSON")
if not isinstance(obj, dict) or not isinstance(obj.get("info"), dict) or not isinstance(obj.get("messages"), list):
    fail("opencode session export is missing info or messages")
info = obj["info"]
messages = obj["messages"]
if info.get("id") != old_sid:
    fail("opencode session export id mismatch before rewrite")
if info.get("parentID"):
    fail("child session export is not supported (move the root session)")
if info.get("fork") is not None or info.get("revert") is not None:
    fail("session fork or revert state is not supported for fresh-id import (fail closed)")

mapping = {}
new_sid = fresh_id("ses_")
if new_sid == old_sid:
    fail("could not generate a fresh session id")
mapping[old_sid] = new_sid
for msg in messages:
    if not isinstance(msg, dict):
        fail("session export message is not an object")
    mid = msg.get("id")
    if not isinstance(mid, str) or not mid or mid in mapping:
        fail("session export message id is missing or duplicated")
    if not re.match(r"^[A-Za-z0-9][A-Za-z0-9._-]*$", mid):
        fail("session export message id is unsafe")
    fresh_mid = fresh_id("msg_")
    while fresh_mid in mapping or fresh_mid == mid:
        fresh_mid = fresh_id("msg_")
    mapping[mid] = fresh_mid


def remap(value):
    if isinstance(value, str):
        return mapping.get(value, value)
    if isinstance(value, list):
        return [remap(v) for v in value]
    if isinstance(value, dict):
        out = {}
        for key, val in value.items():
            new_key = mapping.get(key, key) if isinstance(key, str) else str(key)
            out[new_key] = remap(val)
        return out
    return value


rewritten = remap(obj)
if rewritten["info"].get("id") != new_sid:
    fail("rewritten export session id mismatch")
new_ids = [m.get("id") for m in rewritten["messages"]]
if len(set(new_ids)) != len(new_ids) or any(not isinstance(x, str) or not x.startswith("msg_") for x in new_ids):
    fail("rewritten export message ids are invalid")
old_ids = set(mapping.keys())


def has_old(value):
    if isinstance(value, str):
        return value in old_ids
    if isinstance(value, list):
        return any(has_old(v) for v in value)
    if isinstance(value, dict):
        return any(has_old(k) or has_old(v) for k, v in value.items())
    return False


if has_old(rewritten):
    fail("old session or message id remained after rewrite")

parent = os.path.dirname(out_path) or "."
fd, tmp = tempfile.mkstemp(prefix=".den-import-", dir=parent)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        json.dump(rewritten, fh, ensure_ascii=False, separators=(",", ":"))
        fh.write("\n")
    os.chmod(tmp, 0o600)
    os.replace(tmp, out_path)
except Exception:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    raise
print(new_sid)
PY
}

den_transfer_imported_id() { # STDOUT_FILE STDERR_FILE
  python3 - "$1" "$2" <<'PY'
import re, sys
try:
    out = open(sys.argv[1], "r", encoding="utf-8").read()
    err = open(sys.argv[2], "r", encoding="utf-8").read()
except Exception:
    sys.exit(1)
if "Session already exists" in err:
    sys.stderr.write("target OpenCode session already exists\n")
    sys.exit(1)
m = re.search(r"^Imported session: ([A-Za-z0-9][A-Za-z0-9._-]*)\s*$", out, re.M)
if not m:
    sys.stderr.write("target import did not print an imported session id\n")
    sys.exit(1)
print(m.group(1))
PY
}

den_transfer_verify_target_session() { # ALIAS DEST SESSION WORKTREE
  local alias=$1 dest=$2 wt=$3 out="$DEN_TRANSFER_TMP/target.session.json"
  if ! den_transfer_session_get_file "$alias" "$dest" "$out" "target"; then
    return 1
  fi
  if ! den_transfer_validate_session_file "$out" "$dest" "$wt" "target"; then
    return 1
  fi
  den_transfer_active_check "$alias" "$dest" "target"
}

den_transfer_verify_target_history() { # ALIAS DEST SESSION WORKTREE EXPECTED_EXPORT
  local alias=$1 dest=$2 wt=$3 expected=$4 out="$DEN_TRANSFER_TMP/target.export.json"
  if ! den_transfer_ssh "$alias" "opencode session export $(den_transfer_shq "$dest")" \
    >"$out" 2>"$DEN_TRANSFER_TMP/target-export.err"; then
    ui_err "target: could not export imported session $dest to verify history: $(den_transfer_tail "$DEN_TRANSFER_TMP/target-export.err")"
    return 1
  fi
  python3 - "$out" "$expected" "$dest" "$wt" <<'PY'
import json, sys
target_path, expected_path, dest, wt = sys.argv[1:5]
try:
    with open(target_path, "r", encoding="utf-8") as fh:
        target = json.load(fh)
    with open(expected_path, "r", encoding="utf-8") as fh:
        expected = json.load(fh)
except Exception:
    sys.stderr.write("target session export is not valid JSON\n")
    sys.exit(1)
if not isinstance(target, dict) or not isinstance(target.get("info"), dict) or not isinstance(target.get("messages"), list):
    sys.stderr.write("target session export is missing info or messages\n")
    sys.exit(1)
info = target["info"]
if info.get("id") != dest:
    sys.stderr.write("target session export id mismatch\n")
    sys.exit(1)
loc = info.get("location")
directory = loc.get("directory") if isinstance(loc, dict) else None
if not isinstance(directory, str) or directory.rstrip("/") != wt.rstrip("/"):
    sys.stderr.write("target imported session belongs to a different worktree (fail closed)\n")
    sys.exit(1)
if not isinstance(expected, dict) or target["messages"] != expected.get("messages"):
    sys.stderr.write("target session conversation history does not match the imported session (fail closed)\n")
    sys.exit(1)
PY
}

den_transfer_path_state() { # ALIAS PATH
  local out=""
  out=$(den_transfer_ssh "$1" "if [ -e $(den_transfer_shq "$2") ] || [ -L $(den_transfer_shq "$2") ]; then echo exists; else echo absent; fi" 2>/dev/null) || return 2
  case $out in
    exists|absent) printf '%s' "$out"; return 0 ;;
  esac
  return 2
}

den_transfer_choose_target_worktree() { # ALIAS BASE_PATH TRANSFER_ID LABEL
  local alias=$1 base=$2 tid=$3 label=$4 state="" cand=""
  if ! state=$(den_transfer_path_state "$alias" "$base"); then
    ui_err "$label: cannot inspect target worktree $base (fail closed)"
    return 1
  fi
  if [ "$state" = absent ]; then
    printf '%s' "$base"
    return 0
  fi
  cand="$base-$tid"
  if ! state=$(den_transfer_path_state "$alias" "$cand"); then
    ui_err "$label: cannot inspect target worktree $cand (fail closed)"
    return 1
  fi
  if [ "$state" = absent ]; then
    printf '%s' "$cand"
    return 0
  fi
  ui_err "$label: fresh target worktree $cand already exists (refusing overwrite)"
  return 1
}

den_transfer_target_path() { # SOURCE_HOME TARGET_HOME SOURCE_WORKTREE
  python3 - "$1" "$2" "$3" <<'PY'
import os, sys
sh, th, sw = sys.argv[1:4]
if not os.path.isabs(sh) or not os.path.isabs(th) or not os.path.isabs(sw):
    sys.stderr.write("worktree path mapping needs absolute home and worktree paths\n")
    sys.exit(1)
sh = os.path.normpath(sh)
th = os.path.normpath(th)
sw = os.path.normpath(sw)
prefix = sh.rstrip("/") + "/"
if sw.startswith(prefix):
    tw = os.path.normpath(th.rstrip("/") + "/" + sw[len(prefix):])
else:
    tw = sw
if tw == "/" or tw == th.rstrip("/"):
    sys.stderr.write("refusing unsafe target worktree path\n")
    sys.exit(1)
print(tw)
PY
}

den_transfer_remote_home() { # ALIAS
  # shellcheck disable=SC2016  # remote shell expands $HOME
  den_transfer_ssh "$1" 'printf %s "$HOME"' 2>/dev/null
}

den_transfer_target_session_at() { # ALIAS SESSION WORKTREE
  local alias=$1 sid=$2 wt=$3 out=""
  out=$(den_transfer_ssh "$alias" "opencode api GET $(den_transfer_shq "/api/session/$sid")" 2>/dev/null) || return 1
  printf '%s' "$out" | python3 -c '
import json, sys
sid, wt = sys.argv[1], sys.argv[2].rstrip("/")
try:
    obj = json.load(sys.stdin)
except Exception:
    sys.exit(1)
data = obj.get("data") if isinstance(obj, dict) else None
if not isinstance(data, dict) or data.get("id") != sid:
    sys.exit(1)
loc = data.get("location")
d = loc.get("directory") if isinstance(loc, dict) else None
if not isinstance(d, str) or d.rstrip("/") != wt:
    sys.exit(1)
' "$sid" "$wt"
}

den_transfer_remove_worktree() { # ALIAS WORKTREE
  local alias=$1 wt=$2 py
  py='import os, sys, shutil
p = sys.argv[1]
if os.path.islink(p):
    sys.exit(1)
if not os.path.exists(p):
    sys.exit(0)
if not os.path.isdir(os.path.join(p, ".git")):
    sys.exit(1)
shutil.rmtree(p)'
  den_transfer_ssh "$alias" "python3 -c $(den_transfer_shq "$py") $(den_transfer_shq "$wt")" >/dev/null 2>&1
}

den_transfer_cleanup_target() {
  local ok=1 sid=""
  sid=$DEN_TRANSFER_DEST_SESSION
  if [ -n "$sid" ] && [ -n "$DEN_TRANSFER_TARGET_WORKTREE" ] &&
    den_transfer_target_session_at "$DEN_TRANSFER_TARGET" "$sid" "$DEN_TRANSFER_TARGET_WORKTREE"; then
    if ! den_transfer_ssh "$DEN_TRANSFER_TARGET" "opencode session delete $(den_transfer_shq "$sid")" >/dev/null 2>&1; then
      ui_warn "could not delete staged target session $sid"
      ok=0
    fi
  fi
  if [ "$DEN_TRANSFER_TARGET_UNPACKED" = 1 ] && [ -n "$DEN_TRANSFER_TARGET_WORKTREE" ]; then
    if ! den_transfer_remove_worktree "$DEN_TRANSFER_TARGET" "$DEN_TRANSFER_TARGET_WORKTREE"; then
      ui_warn "could not remove fresh target worktree $DEN_TRANSFER_TARGET_WORKTREE"
      ok=0
    fi
  fi
  [ "$ok" = 1 ]
}

den_transfer_rollback() {
  local ok=1
  case ${DEN_TRANSFER_PHASE:-} in
    releasing|released|activating)
      return 1
      ;;
  esac
  if [ "$DEN_TRANSFER_PHASE" != "cancel_pending" ]; then
    if ! den_transfer_cleanup_target; then
      ok=0
    elif [ -n "${DEN_TRANSFER_STATE_FILE:-}" ] && [ -f "$DEN_TRANSFER_STATE_FILE" ]; then
      DEN_TRANSFER_PHASE="cancel_pending"
      den_transfer_state_write || true
    fi
  fi
  if [ "$ok" = 1 ] && [ "$DEN_TRANSFER_SOURCE_PREPARED" = 1 ]; then
    if ! den_transfer_ssh "$DEN_TRANSFER_SOURCE" \
      "harness transfer cancel $(den_transfer_shq "$DEN_TRANSFER_SESSION") $(den_transfer_shq "$DEN_TRANSFER_ID")" \
      >/dev/null 2>"$DEN_TRANSFER_TMP/cancel.err"; then
      ui_warn "source cancel failed: $(den_transfer_tail "$DEN_TRANSFER_TMP/cancel.err")"
      ok=0
    else
      DEN_TRANSFER_SOURCE_PREPARED=0
    fi
  fi
  if [ "$ok" = 1 ]; then
    den_transfer_state_remove
    DEN_TRANSFER_PHASE=""
  fi
  [ "$ok" = 1 ]
}

den_transfer_validate_confirmation() { # FILE
  [ -s "$1" ] || return 1
  python3 - "$1" <<'PY'
import json, sys
try:
    with open(sys.argv[1], "rb") as fh:
        data = fh.read()
    if not data.strip():
        sys.exit(1)
    obj = json.loads(data.decode("utf-8"))
except Exception:
    sys.exit(1)
if obj is None:
    sys.exit(1)
PY
}

den_transfer_save_durable() { # SRC DEST
  python3 - "$1" "$2" <<'PY'
import os, sys, tempfile
src, dst = sys.argv[1:3]
try:
    with open(src, "rb") as fh:
        data = fh.read()
except Exception:
    sys.exit(1)
if not data.strip():
    sys.exit(1)
d = os.path.dirname(dst)
os.makedirs(d, mode=0o700, exist_ok=True)
fd, tmp = tempfile.mkstemp(prefix=".transfer-", dir=d)
try:
    with os.fdopen(fd, "wb") as fh:
        fh.write(data)
        fh.flush()
        os.fsync(fh.fileno())
    os.chmod(tmp, 0o600)
    os.replace(tmp, dst)
    try:
        dfd = os.open(d, os.O_RDONLY)
        try:
            os.fsync(dfd)
        finally:
            os.close(dfd)
    except OSError:
        pass
except Exception:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    raise
PY
}

den_transfer_release_step() { # OUT_FILE ERR_FILE
  local out=${1:-$DEN_TRANSFER_TMP/release.json} err=${2:-$DEN_TRANSFER_TMP/release.err} conf=${DEN_TRANSFER_STAGE_STATE:-}
  if [ -z "$conf" ] || ! den_transfer_validate_confirmation "$conf" >/dev/null 2>&1; then
    ui_err "destination stage confirmation is missing or invalid; refusing release (fail closed)"
    return 1
  fi
  if ! den_transfer_ssh "$DEN_TRANSFER_SOURCE" \
    "harness transfer release $(den_transfer_shq "$DEN_TRANSFER_SESSION") $(den_transfer_shq "$DEN_TRANSFER_ID")" \
    <"$conf" >"$out" 2>"$err"; then
    ui_err "source release failed; state is unknown, fail closed (state: $DEN_TRANSFER_STATE_FILE): $(den_transfer_tail "$err")"
    return 1
  fi
  return 0
}

den_transfer_activate_step() {
  local out="$DEN_TRANSFER_TMP/activate.out" err="$DEN_TRANSFER_TMP/activate.err"
  if [ -z "${DEN_TRANSFER_RELEASE_STATE:-}" ] || [ ! -s "$DEN_TRANSFER_RELEASE_STATE" ]; then
    ui_err "release receipt is missing; cannot activate target (state kept at $DEN_TRANSFER_STATE_FILE)"
    return 1
  fi
  # Keep phase released while activate runs: a failed or interrupted activate
  # leaves the source released and the receipt ready, so a rerun can retry it
  # without cancelling the source or touching the target worktree.
  if ! den_transfer_ssh "$DEN_TRANSFER_TARGET" \
    "harness transfer activate $(den_transfer_shq "$DEN_TRANSFER_DEST_SESSION") $(den_transfer_shq "$DEN_TRANSFER_ID")" \
    <"$DEN_TRANSFER_RELEASE_STATE" >"$out" 2>"$err"; then
    ui_err "target activate failed (source is released; do not cancel it; state kept at $DEN_TRANSFER_STATE_FILE; rerun to retry): $(den_transfer_tail "$err")"
    return 1
  fi
  DEN_TRANSFER_PHASE=""
  DEN_TRANSFER_RUNNING=0
  den_transfer_state_remove
  return 0
}

den_transfer_on_exit() {
  local rc=$?
  trap - EXIT INT TERM HUP
  if [ "$DEN_TRANSFER_RUNNING" = 1 ]; then
    case ${DEN_TRANSFER_PHASE:-} in
      prepared|unpacked|imported|staged|cancel_pending)
        ui_warn "transfer failed or interrupted before release; rolling back"
        if ! den_transfer_rollback; then
          ui_warn "rollback incomplete; state kept at $DEN_TRANSFER_STATE_FILE"
        fi
        ;;
      releasing|released|activating)
        ui_warn "transfer is in phase $DEN_TRANSFER_PHASE; no automatic rollback (fail closed). State: $DEN_TRANSFER_STATE_FILE"
        ;;
    esac
    DEN_TRANSFER_RUNNING=0
  fi
  den_transfer_cleanup_tmp
  den_transfer_release_lock
  exit "$rc"
}

den_transfer_recover() { # STATE_FILE
  if ! den_transfer_state_load "$1"; then
    ui_err "transfer state file is corrupt or unknown: $1 (fail closed)"
    return 1
  fi
  DEN_TRANSFER_RUNNING=1
  case $DEN_TRANSFER_PHASE in
    released)
      if [ -z "$DEN_TRANSFER_DEST_SESSION" ] || [ -z "$DEN_TRANSFER_RELEASE_STATE" ] ||
        [ ! -s "$DEN_TRANSFER_RELEASE_STATE" ]; then
        ui_err "released transfer is missing its receipt or destination session; fail closed"
        return 1
      fi
      if ! den_transfer_activate_step; then
        return 1
      fi
      ui_ok "recovered: activated $DEN_TRANSFER_DEST_SESSION ($DEN_TRANSFER_SESSION) on ${DEN_TRANSFER_TARGET}"
      ui_info "worktree: $DEN_TRANSFER_TARGET_WORKTREE"
      return 0
      ;;
    prepared|unpacked|imported|staged|cancel_pending)
      if [ "$DEN_TRANSFER_PHASE" = "staged" ] || [ "$DEN_TRANSFER_PHASE" = "imported" ] ||
        [ "$DEN_TRANSFER_PHASE" = "unpacked" ] || [ "$DEN_TRANSFER_PHASE" = "prepared" ]; then
        DEN_TRANSFER_SOURCE_PREPARED=1
      fi
      if ! den_transfer_rollback; then
        ui_err "recovery rollback incomplete; state kept at $DEN_TRANSFER_STATE_FILE"
        return 1
      fi
      DEN_TRANSFER_RUNNING=0
      ui_ok "recovered incomplete transfer for $DEN_TRANSFER_SESSION (target cleaned, source cancelled)"
      return 10
      ;;
    releasing)
      if [ -z "$DEN_TRANSFER_STAGE_STATE" ] ||
        ! den_transfer_validate_confirmation "$DEN_TRANSFER_STAGE_STATE" >/dev/null 2>&1; then
        ui_err "releasing transfer is missing its destination confirmation; fail closed"
        return 1
      fi
      if ! den_transfer_release_step "$DEN_TRANSFER_TMP/release.json" "$DEN_TRANSFER_TMP/release.err"; then
        return 1
      fi
      if ! den_transfer_save_durable "$DEN_TRANSFER_TMP/release.json" "$DEN_TRANSFER_RELEASE_STATE"; then
        ui_err "could not save release receipt; fail closed (state: $DEN_TRANSFER_STATE_FILE)"
        return 1
      fi
      if ! den_transfer_validate_release "$DEN_TRANSFER_RELEASE_STATE"; then
        ui_err "source release receipt failed validation; state kept at $DEN_TRANSFER_STATE_FILE"
        return 1
      fi
      DEN_TRANSFER_PHASE="released"
      DEN_TRANSFER_SOURCE_PREPARED=0
      den_transfer_state_write || {
        ui_err "could not record released state; receipt kept at $DEN_TRANSFER_RELEASE_STATE"
        return 1
      }
      if [ -z "$DEN_TRANSFER_DEST_SESSION" ]; then
        ui_err "released transfer is missing destination session; fail closed"
        return 1
      fi
      if ! den_transfer_activate_step; then
        return 1
      fi
      ui_ok "recovered: released and activated $DEN_TRANSFER_DEST_SESSION ($DEN_TRANSFER_SESSION) on ${DEN_TRANSFER_TARGET}"
      ui_info "worktree: $DEN_TRANSFER_TARGET_WORKTREE"
      return 0
      ;;
    activating)
      ui_err "transfer $DEN_TRANSFER_ID is in unknown state '$DEN_TRANSFER_PHASE' (fail closed); inspect source and target, state: $DEN_TRANSFER_STATE_FILE"
      return 1
      ;;
    *)
      ui_err "transfer state has an unknown phase: ${DEN_TRANSFER_PHASE:-?} (fail closed)"
      return 1
      ;;
  esac
}

den_transfer_validate_release() { # FILE
  python3 - "$1" <<'PY'
import json, sys
try:
    with open(sys.argv[1], "r", encoding="utf-8") as fh:
        obj = json.load(fh)
except Exception:
    sys.stderr.write("release receipt is not valid JSON\n")
    sys.exit(1)
if not isinstance(obj, dict):
    sys.stderr.write("release receipt is not a JSON object\n")
    sys.exit(1)
PY
}

den_cmd_sessions_move() {
  if [ $# -ne 2 ]; then
    den_die "usage: den sessions move <session> lima|ec2"
  fi
  local session=$1 dest=$2 dest_alias source source_alias out="" rc=0 target_base=""
  if ! den_transfer_valid_id "$session"; then
    den_die "invalid session id (use letters, digits, dot, dash, underscore)"
  fi
  case $dest in
    lima)
      dest_alias="lima-agent"
      source="ec2"
      source_alias="den-ec2"
      ;;
    ec2)
      dest_alias="den-ec2"
      source="lima"
      source_alias="lima-agent"
      ;;
    *) den_die "usage: den sessions move <session> lima|ec2" ;;
  esac
  if [ "$(den_os)" != macos ]; then
    den_die "den sessions move runs from the Mac"
  fi
  if ! command -v ssh >/dev/null 2>&1 || ! command -v python3 >/dev/null 2>&1; then
    den_die "den sessions move needs ssh and python3 on this Mac"
  fi
  if [ ! -r "${DEN_ROOT:-}/vm/transfer.py" ]; then
    den_die "missing ${DEN_ROOT:-}/vm/transfer.py"
  fi

  DEN_TRANSFER_SESSION=$session
  DEN_TRANSFER_SOURCE=$source_alias
  DEN_TRANSFER_TARGET=$dest_alias
  DEN_TRANSFER_STATE_DIR="${DEN_STATE_DIR:-$HOME/.local/state/den}/transfers"
  DEN_TRANSFER_STATE_FILE="$DEN_TRANSFER_STATE_DIR/$session.json"

  DEN_TRANSFER_TMP=$(mktemp -d "${TMPDIR:-/tmp}/den-transfer.XXXXXX") || den_die "den sessions move: no temp dir"
  chmod 700 "$DEN_TRANSFER_TMP" 2>/dev/null || true
  DEN_TRANSFER_RUNNING=1
  trap den_transfer_on_exit EXIT
  trap 'exit 130' INT TERM HUP

  if ! den_transfer_lock_acquire; then
    ui_err "could not acquire transfer lock in $DEN_TRANSFER_STATE_DIR"
    exit 1
  fi

  if [ -f "$DEN_TRANSFER_STATE_FILE" ]; then
    rc=0
    den_transfer_recover "$DEN_TRANSFER_STATE_FILE" || rc=$?
    case $rc in
      0) exit 0 ;;
      10)
        ui_info "rerun den sessions move $session $dest to start a fresh move"
        exit 1
        ;;
      *) exit 1 ;;
    esac
  fi

  ui_section "Sessions: move $session ($source -> $dest)"
  if ! den_transfer_preflight "$DEN_TRANSFER_SOURCE" "source $source ($source_alias)"; then
    exit 1
  fi
  if ! den_transfer_preflight "$DEN_TRANSFER_TARGET" "target $dest ($dest_alias)"; then
    exit 1
  fi

  # Fail closed before any remote mutation: source must be idle and present,
  # target must not already have this session.
  den_transfer_active_check "$DEN_TRANSFER_SOURCE" "$session" "source $source" || exit 1
  den_transfer_session_get_file "$DEN_TRANSFER_SOURCE" "$session" \
    "$DEN_TRANSFER_TMP/source.session.json" "source $source" || exit 1
  den_transfer_active_check "$DEN_TRANSFER_TARGET" "$session" "target $dest" || exit 1
  den_transfer_session_absent "$DEN_TRANSFER_TARGET" "$session" "target $dest" || exit 1

  DEN_TRANSFER_ID=$(den_transfer_new_id) || DEN_TRANSFER_ID=""
  if ! den_transfer_valid_id "$DEN_TRANSFER_ID"; then
    ui_err "could not generate a transfer id"
    exit 1
  fi
  DEN_TRANSFER_PREPARE_STATE="$DEN_TRANSFER_STATE_DIR/$DEN_TRANSFER_ID.prepare.json"
  DEN_TRANSFER_RELEASE_STATE="$DEN_TRANSFER_STATE_DIR/$DEN_TRANSFER_ID.release.json"
  DEN_TRANSFER_STAGE_STATE="$DEN_TRANSFER_STATE_DIR/$DEN_TRANSFER_ID.stage.json"

  local prep_local="$DEN_TRANSFER_TMP/prepare.json"
  if ! den_transfer_ssh "$DEN_TRANSFER_SOURCE" \
    "harness transfer prepare $(den_transfer_shq "$session") $(den_transfer_shq "$DEN_TRANSFER_ID")" \
    >"$prep_local" 2>"$DEN_TRANSFER_TMP/prepare.err"; then
    ui_err "source prepare failed (missing harness integration or active tasks): $(den_transfer_tail "$DEN_TRANSFER_TMP/prepare.err")"
    DEN_TRANSFER_RUNNING=0
    exit 1
  fi
  DEN_TRANSFER_SOURCE_PREPARED=1
  DEN_TRANSFER_PHASE="prepared"
  mkdir -p "$DEN_TRANSFER_STATE_DIR" || {
    ui_err "could not create transfer state dir; rolling back"
    exit 1
  }
  chmod 700 "$DEN_TRANSFER_STATE_DIR" 2>/dev/null || true
  cp -- "$prep_local" "$DEN_TRANSFER_PREPARE_STATE" || {
    ui_err "could not save prepare JSON; rolling back"
    exit 1
  }
  chmod 600 "$DEN_TRANSFER_PREPARE_STATE" 2>/dev/null || true

  if ! DEN_TRANSFER_SOURCE_WORKTREE=$(den_transfer_validate_prepare "$DEN_TRANSFER_PREPARE_STATE" "$DEN_TRANSFER_ID"); then
    ui_err "source prepare output failed validation; rolling back"
    exit 1
  fi
  den_transfer_state_write || {
    ui_err "could not record transfer state; rolling back"
    exit 1
  }

  if ! den_transfer_validate_session_file "$DEN_TRANSFER_TMP/source.session.json" \
    "$session" "$DEN_TRANSFER_SOURCE_WORKTREE" "source $source"; then
    exit 1
  fi

  if ! den_transfer_ssh "$DEN_TRANSFER_SOURCE" \
    "opencode session export $(den_transfer_shq "$session")" \
    >"$DEN_TRANSFER_TMP/session.json" 2>"$DEN_TRANSFER_TMP/export.err"; then
    ui_err "source session export failed: $(den_transfer_tail "$DEN_TRANSFER_TMP/export.err")"
    exit 1
  fi
  if ! den_transfer_validate_export "$DEN_TRANSFER_TMP/session.json" "$session" "$DEN_TRANSFER_SOURCE_WORKTREE"; then
    exit 1
  fi
  if ! DEN_TRANSFER_DEST_SESSION=$(den_transfer_rewrite_export \
    "$DEN_TRANSFER_TMP/session.json" "$session" "$DEN_TRANSFER_TMP/import.json" \
    2>"$DEN_TRANSFER_TMP/rewrite.err"); then
    ui_err "source export cannot be imported safely: $(den_transfer_tail "$DEN_TRANSFER_TMP/rewrite.err")"
    exit 1
  fi
  if ! den_transfer_valid_id "$DEN_TRANSFER_DEST_SESSION" ||
    [ "$DEN_TRANSFER_DEST_SESSION" = "$session" ]; then
    ui_err "could not create a fresh destination session id (fail closed)"
    exit 1
  fi
  den_transfer_session_absent "$DEN_TRANSFER_TARGET" "$DEN_TRANSFER_DEST_SESSION" "target $dest fresh id" || exit 1

  if ! den_transfer_ssh "$DEN_TRANSFER_SOURCE" \
    "python3 - pack $(den_transfer_shq "$DEN_TRANSFER_SOURCE_WORKTREE")" \
    <"$DEN_ROOT/vm/transfer.py" >"$DEN_TRANSFER_TMP/bundle" 2>"$DEN_TRANSFER_TMP/pack.err"; then
    ui_err "source worktree pack failed: $(den_transfer_tail "$DEN_TRANSFER_TMP/pack.err")"
    exit 1
  fi
  if [ ! -s "$DEN_TRANSFER_TMP/bundle" ]; then
    ui_err "source worktree pack produced an empty bundle"
    exit 1
  fi

  local source_home="" target_home=""
  if ! source_home=$(den_transfer_remote_home "$DEN_TRANSFER_SOURCE") ||
    [ -z "$source_home" ]; then
    ui_err "could not read source home directory"
    exit 1
  fi
  if ! target_home=$(den_transfer_remote_home "$DEN_TRANSFER_TARGET") ||
    [ -z "$target_home" ]; then
    ui_err "could not read target home directory"
    exit 1
  fi
  if ! target_base=$(den_transfer_target_path "$source_home" "$target_home" "$DEN_TRANSFER_SOURCE_WORKTREE"); then
    ui_err "could not map the source worktree path to the target home"
    exit 1
  fi
  if ! DEN_TRANSFER_TARGET_WORKTREE=$(den_transfer_choose_target_worktree \
    "$DEN_TRANSFER_TARGET" "$target_base" "$DEN_TRANSFER_ID" "target $dest"); then
    exit 1
  fi
  den_transfer_state_write || {
    ui_err "could not record target worktree path; rolling back"
    exit 1
  }

  cp -- "$DEN_ROOT/vm/transfer.py" "$DEN_TRANSFER_TMP/transfer.py" || {
    ui_err "could not stage transfer.py"
    exit 1
  }
  if ! tar -cf - -C "$DEN_TRANSFER_TMP" transfer.py bundle |
    den_transfer_ssh "$DEN_TRANSFER_TARGET" \
      "d=\$(mktemp -d) || exit 1; umask 077; trap 'rm -rf \"\$d\"' EXIT; tar -xf - -C \"\$d\" || exit 1; python3 \"\$d/transfer.py\" unpack $(den_transfer_shq "$DEN_TRANSFER_TARGET_WORKTREE") < \"\$d/bundle\"" \
      >"$DEN_TRANSFER_TMP/unpack.out" 2>"$DEN_TRANSFER_TMP/unpack.err"; then
    ui_err "target unpack failed: $(den_transfer_tail "$DEN_TRANSFER_TMP/unpack.err")"
    exit 1
  fi
  DEN_TRANSFER_TARGET_UNPACKED=1
  DEN_TRANSFER_PHASE="unpacked"
  den_transfer_state_write || {
    ui_err "could not record unpacked state; rolling back"
    exit 1
  }

  if ! den_transfer_ssh "$DEN_TRANSFER_TARGET" \
    "umask 077; f=\$(mktemp) || exit 1; trap 'rm -f \"\$f\"' EXIT; cat >\"\$f\" || exit 1; opencode session import --directory $(den_transfer_shq "$DEN_TRANSFER_TARGET_WORKTREE") \"\$f\"" \
    <"$DEN_TRANSFER_TMP/import.json" >"$DEN_TRANSFER_TMP/import.out" 2>"$DEN_TRANSFER_TMP/import.err"; then
    ui_err "target session import failed: $(den_transfer_tail "$DEN_TRANSFER_TMP/import.err")"
    exit 1
  fi
  local imported_id=""
  if ! imported_id=$(den_transfer_imported_id \
    "$DEN_TRANSFER_TMP/import.out" "$DEN_TRANSFER_TMP/import.err"); then
    ui_err "target session import was not confirmed (fail closed)"
    exit 1
  fi
  if [ "$imported_id" != "$DEN_TRANSFER_DEST_SESSION" ]; then
    ui_err "target import returned session id $imported_id instead of the fresh id $DEN_TRANSFER_DEST_SESSION (fail closed)"
    exit 1
  fi
  if ! den_transfer_verify_target_session "$DEN_TRANSFER_TARGET" \
    "$DEN_TRANSFER_DEST_SESSION" "$DEN_TRANSFER_TARGET_WORKTREE"; then
    exit 1
  fi
  if ! den_transfer_verify_target_history "$DEN_TRANSFER_TARGET" \
    "$DEN_TRANSFER_DEST_SESSION" "$DEN_TRANSFER_TARGET_WORKTREE" "$DEN_TRANSFER_TMP/import.json"; then
    exit 1
  fi
  DEN_TRANSFER_PHASE="imported"
  den_transfer_state_write || {
    ui_err "could not record imported state; rolling back"
    exit 1
  }

  if ! den_transfer_ssh "$DEN_TRANSFER_TARGET" \
    "harness transfer stage $(den_transfer_shq "$DEN_TRANSFER_DEST_SESSION") $(den_transfer_shq "$DEN_TRANSFER_ID") $(den_transfer_shq "$DEN_TRANSFER_TARGET_WORKTREE")" \
    <"$DEN_TRANSFER_PREPARE_STATE" >"$DEN_TRANSFER_TMP/stage.out" 2>"$DEN_TRANSFER_TMP/stage.err"; then
    ui_err "target harness stage failed: $(den_transfer_tail "$DEN_TRANSFER_TMP/stage.err")"
    exit 1
  fi
  if ! den_transfer_validate_confirmation "$DEN_TRANSFER_TMP/stage.out"; then
    ui_err "target harness stage returned no valid destination confirmation (fail closed)"
    exit 1
  fi
  if ! den_transfer_save_durable "$DEN_TRANSFER_TMP/stage.out" "$DEN_TRANSFER_STAGE_STATE"; then
    ui_err "could not save destination confirmation durably (fail closed)"
    exit 1
  fi
  DEN_TRANSFER_PHASE="staged"
  den_transfer_state_write || {
    ui_err "could not record staged state; rolling back"
    exit 1
  }

  # Re-check source right before release; a resumed source turn must fail closed.
  den_transfer_active_check "$DEN_TRANSFER_SOURCE" "$session" "source $source" || exit 1

  if [ -z "$DEN_TRANSFER_STAGE_STATE" ] ||
    ! den_transfer_validate_confirmation "$DEN_TRANSFER_STAGE_STATE" >/dev/null 2>&1; then
    ui_err "destination stage confirmation is missing or invalid; refusing release (fail closed)"
    exit 1
  fi
  DEN_TRANSFER_PHASE="releasing"
  if ! den_transfer_state_write; then
    DEN_TRANSFER_PHASE="staged"
    ui_err "could not record releasing state; rolling back"
    exit 1
  fi
  if ! den_transfer_release_step "$DEN_TRANSFER_TMP/release.json" "$DEN_TRANSFER_TMP/release.err"; then
    DEN_TRANSFER_RUNNING=0
    exit 1
  fi
  if ! den_transfer_save_durable "$DEN_TRANSFER_TMP/release.json" "$DEN_TRANSFER_RELEASE_STATE"; then
    ui_err "could not save release receipt; fail closed (state: $DEN_TRANSFER_STATE_FILE)"
    DEN_TRANSFER_RUNNING=0
    exit 1
  fi
  DEN_TRANSFER_PHASE="released"
  DEN_TRANSFER_SOURCE_PREPARED=0
  den_transfer_state_write || {
    ui_err "could not record released state; receipt kept at $DEN_TRANSFER_RELEASE_STATE"
    DEN_TRANSFER_RUNNING=0
    exit 1
  }
  if ! den_transfer_validate_release "$DEN_TRANSFER_RELEASE_STATE"; then
    ui_err "source release receipt failed validation; state kept at $DEN_TRANSFER_STATE_FILE"
    DEN_TRANSFER_RUNNING=0
    exit 1
  fi

  if ! den_transfer_activate_step; then
    exit 1
  fi

  ui_ok "moved session $session: $source -> $dest"
  ui_info "session mapping: $session -> $DEN_TRANSFER_DEST_SESSION"
  ui_info "worktree: $DEN_TRANSFER_TARGET_WORKTREE"
  ui_info "resume in $dest: opencode -s $DEN_TRANSFER_DEST_SESSION"
  exit 0
}
