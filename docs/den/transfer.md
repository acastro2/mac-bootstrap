# Move a session between Lima and EC2

`den sessions move <session> lima|ec2` moves one idle OpenCode session, its
worktree content and its portable Harness context from the Mac. The argument is
the destination, so `lima` moves from EC2 to Lima and `ec2` moves from Lima to
EC2. Decided 2026-12-14 for the Den EC2 handoff.

It uses only the pinned SSH aliases `lima-agent` and `den-ec2`. SSH agent
forwarding is off (`ForwardAgent=no`). The Mac never copies a raw SQLite
database, an SSH key, a Harness grant, a passkey or agent state. The session
transcript moves with `opencode session export` and `opencode session import`.
The worktree moves as a verified bundle from `vm/transfer.py`. Portable
Harness context moves through the remote `harness transfer` commands.

## Flow

```mermaid
flowchart LR
  M[Mac: den sessions move] --> P[source: harness transfer prepare]
  P --> E[source: opencode session export]
  E --> W[Mac: rewrite fresh session and message ids]
  W --> B[source: transfer.py pack]
  B --> U[target: transfer.py unpack fresh path]
  U --> I[target: opencode session import --directory]
  I --> V[verify target session and full message history]
  V --> S[target: harness transfer stage]
  S --> R[source: harness transfer release]
  R --> A[target: harness transfer activate]
```

Before release, the source owns the session and Harness context. After release
and before activate, no side owns it, so the target can never own a live copy
next to the source. After activate, the target owns it.

| Step | Host | Exact command or action |
| --- | --- | --- |
| Preflight | both | `opencode api GET /api/session/active` must parse and not list the session. Source session must exist. Target session must return `SessionNotFoundError`. |
| Prepare | source | `harness transfer prepare <session> <transfer-id>` returns JSON `{version, transferId, token, commitment, payload:{title,objective,steps}, worktree}`. |
| Export | source | `opencode session export <session>` writes JSON to the Mac temp dir only. |
| Rewrite | Mac | Give the session a fresh `ses_...` id and every message a fresh `msg_...` id, and remap every exact linked reference to the old ids in the export. Refuse unsupported linked state (child session, fork or revert) and missing, duplicate or unsafe message ids. The rewritten export stays in the private temp dir. |
| Pack | source | `python3 - pack <worktree>` reads `vm/transfer.py` on stdin and writes the bundle on stdout. |
| Unpack | target | Stream `vm/transfer.py` and the bundle by `tar` on stdin. If the mapped target path exists, a fresh sibling `<mapped>-<transfer-id>` is chosen; an existing path is never overwritten. Unpack refuses an existing path and builds atomically. |
| Import | target | Confirm the fresh session id is absent on target, then `opencode session import --directory <target-worktree> <file>`. The printed `Imported session: <id>` must equal the generated fresh id. |
| Verify | target | `GET /api/session/<fresh-id>` must match the fresh id and target worktree, the session must be idle, and `opencode session export <fresh-id>` must have the exact message list of the rewritten import JSON. |
| Stage | target | `harness transfer stage <new-session> <transfer-id> <worktree>` reads the prepare JSON on stdin and prints a JSON destination confirmation on stdout. The exact bytes are saved durably (mode 600) before release and never logged. |
| Release | source | `harness transfer release <session> <transfer-id>` reads the exact destination confirmation JSON on stdin and prints the release receipt JSON. Every retry sends the same confirmation. |
| Activate | target | `harness transfer activate <new-session> <transfer-id>` reads the release receipt on stdin. |
| Cancel | source | `harness transfer cancel <session> <transfer-id>` is allowed only before release. |

A missing or invalid stage confirmation fails closed before release. The
release receipt is stored unchanged and fed unchanged to activate.

`vm/transfer.py` and the guest tools are streamed or must exist on the guest
PATH (`opencode`, `harness`, `python3`, `git`). A missing tool or missing
`harness transfer` integration fails the move closed before release.

## OpenCode V2 export and import semantics

Verified on 2026-12-14 with OpenCode v2.5.1 (`--standalone`, isolated disposable
`HOME`, `XDG_CONFIG_HOME`, `XDG_DATA_HOME`, `XDG_STATE_HOME` and
`XDG_CACHE_HOME`), with no access to live user databases:

- `opencode session export <id>` prints `{"info": ..., "messages": [...]}`.
- `opencode session import --directory <dir> <file>` prints
  `Imported session: <id>` on stdout and keeps the exported `info.id` and every
  message `id`. It stores the session location at the target worktree and gives
  it the target project id.
- A session id or message id that already exists on the target fails with
  HTTP 409. The CLI still exits 0 with empty stdout and
  `Session already exists` on stderr, and overwrites nothing. The move checks
  stderr, requires the printed id to equal the generated fresh id, and verifies
  the result with `GET /api/session/<id>`.
- Import drops session `fork` and `revert` fields, so the move refuses exports
  that carry them (fail closed).
- A Lima -> EC2 -> Lima round trip works: each move gets a fresh session id,
  fresh message ids and, when the mapped worktree path exists, a fresh worktree
  path. The old frozen OpenCode session, messages and worktree on both hosts
  stay untouched. A synthetic message and exact linked ids in metadata were
  verified across both moves; the target export message list matched the
  rewritten import exactly.
- `GET /api/session/active` returns `{"data":{}}` for an idle session. A session
  present in `data` is active. The move checks source before prepare, target
  after import, and source again before release. Unknown JSON fails closed.
- `GET /api/session/<id>` returns `data.id` and `data.location.directory`. The
  move requires both to match the expected session and worktree. A missing
  session returns `SessionNotFoundError` and exit 1.

## Worktree bundle

`vm/transfer.py` is stdlib Python and works on Linux and macOS.

```sh
python3 vm/transfer.py pack ABS_WORKTREE > bundle
python3 vm/transfer.py unpack ABS_NEW_WORKTREE < bundle
```

The bundle carries:

- the git bundle for the current branch and its local commits, or a detached
  `HEAD`;
- the exact index, including staged blobs not reachable from `HEAD`;
- every non-ignored tracked file with unstaged edits, plus untracked files;
- path, mode, type and symlink handling for eligible files;
- the sanitized `origin` URL, with credentials, query and fragment removed;
- per-entry SHA-256 and a payload SHA-256.

It leaves out ignored files, hooks, git config credentials, unmerged index
entries and submodules (both fail closed). Pack and unpack reject absolute
paths, `..`, backslashes, control characters, `.git` members, file/symlink
prefix conflicts, and escaping symlink targets. A secret-looking path (`.env`,
keys, `.netrc`, `.npmrc`, credential/secret files, `.ssh`, `.gnupg`, `.aws`,
`.kube`) or private-key/token content fails the pack closed. Unpack verifies
the whole stream and every checksum before creating a sibling temp directory,
then renames it to the fresh destination. A corrupt, truncated or partial
bundle never leaves a destination.

## Recovery and interruption

State is stored in `~/.local/state/den/transfers/<session>.json` (mode 600)
with the planned fresh destination session id, the prepare JSON, the saved
destination confirmation and the release receipt. The confirmation is opaque
and is never printed. The temporary bundle, export and rewritten import live
only in a private temp directory and are not kept. Rollback deletes only a
target session whose id is the planned fresh id and whose location is the fresh
target worktree; it never falls back to the source session id, so an old frozen
copy or an unrelated target session is never deleted.

| State when interrupted | What happens | Recovery |
| --- | --- | --- |
| Before release (`prepared`, `unpacked`, `imported`, `staged`) | Trap cleans the fresh target worktree and the planned fresh imported session (if present), then calls `harness transfer cancel` on source and removes state. Old frozen copies and unrelated sessions stay untouched. | Rerun the same command. |
| `cancel_pending` | Target cleanup is done; source cancel is pending. | Rerun the same command; it retries cancel. |
| `releasing` | Source release may have happened and its reply may be lost. The confirmation is kept. | Rerun `den sessions move <session> lima\|ec2`; it retries `harness transfer release` with the same saved confirmation, then activates. |
| After release (`released`) | Source is released and receipt is kept. Target activate may have failed or never ran. | Rerun `den sessions move <session> lima\|ec2`; it retries `harness transfer activate` with the stored receipt. Do not cancel the source. |
| `activating` from an older or unknown file | Fail closed. Nothing is cancelled or deleted. | Inspect both hosts and remove `~/.local/state/den/transfers/<session>.json` by hand only after checking ownership. |

A failed `harness transfer activate` keeps the `released` state, so the rerun
path is the normal recovery. A signal or lost reply during release keeps
`releasing`; the rerun retries release with the saved confirmation because the
hardened harness release is idempotent. Missing confirmation fails closed. The lock is
`~/.local/state/den/transfers/lock`; a stale lock from a dead PID is cleared.

## Limitations

- One root session at a time. A child session (`parentID`) fails closed because
  the parent must be imported first. A session with `fork` or `revert` state
  fails closed because OpenCode V2 import does not keep those linked fields.
- Import requires fresh session and message ids. The move refuses an export
  message without a safe unique id, or a target that returns another session
  id or a different conversation history than the rewritten import.
- Each move leaves the source copy in place (frozen after release). A return
  move creates a new fresh session and, if the mapped worktree path exists, a
  fresh sibling worktree path; old copies are never overwritten.
- Source and target both need `opencode`, `harness` with the `transfer`
  subcommands, `git` and `python3`. Both need the pinned SSH aliases in
  `~/.ssh/config`.
- The session must be idle. Active tasks or an unknown active-session response
  stop the move. Harness transfer commands also fail closed on active tasks,
  missing integration and unknown state.
- Source worktree path maps under the target home when it is under the source
  home; otherwise the same absolute path is used. If that path already exists
  on target (for example the retained copy on a return move), a fresh sibling
  `<mapped>-<transfer-id>` is used and must be absent.
- The source worktree and source OpenCode session are not deleted. Release
  transfers ownership; the old session, messages and worktree stay frozen and
  are not overwritten. Cleanup of the old copy is separate and out of scope.
- The pack refuses submodules, unmerged conflict state and secret-looking files
  or contents. `.env.example`, `.env.sample` and `.env.template` are allowed.
- The bundle is a snapshot of the idle working tree. Changes made after pack
  are not included; source active-session check before release catches a
  resumed turn, not silent file edits.
- The destination stage confirmation is required by the Harness CLI protocol.
  If the installed harness on a guest does not return it, or does not accept it
  on stdin to `harness transfer release`, the move fails closed before release.

## Commands

```sh
den sessions move ses_abc123 ec2   # Lima -> EC2
den sessions move ses_abc123 lima  # EC2 -> Lima
den help sessions
bash vm/transfer.test.sh
shellcheck lib/transfer.sh lib/cli.sh bin/den
git diff --check
```

Verify the worktree helper directly:

```sh
bash vm/transfer.test.sh
# expect: PASS transfer handoff contract (roundtrip state, existing destination, corrupt and truncated bundles)
```

Verify the move reports the mapping and keeps no pending state on success:

```sh
den sessions move ses_abc123 ec2
# expect: [ok] moved session ... and [info] session mapping: <source> -> <fresh-dest>
den sessions move <fresh-dest> lima
# expect: fresh session id, fresh worktree path, old copies unchanged
ls ~/.local/state/den/transfers/
```

## Code

- `vm/transfer.py`: pack and unpack with validation, secret and path guards.
- `lib/transfer.sh`: `den_cmd_sessions_move`, SSH transport, state machine and
  rollback/recovery.
- `lib/cli.sh`: `sessions move` dispatch.
- `bin/den`: `sessions` help text.
- `vm/transfer.test.sh`: roundtrip, existing destination, corrupt and truncated
  bundle regression guard.
