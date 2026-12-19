# den: build contract

`den` sets up a Mac (and its Lima agent VM) in one shot and keeps it healthy.
This file is the contract every module is built against. Change it only on
purpose, in one commit with the code that needs the change.

## Rules every module follows

1. **Bash 3.2.** macOS `/bin/bash` is 3.2: no `mapfile`, no `${x,,}`, no
   associative arrays, no `case` inside `$( ... <<EOF )`. `shellcheck` clean.
2. **Ask first, then run unattended.** Every human input (sudo, 1Password,
   `gh` logins, wizard answers) happens in preflight, before the first phase.
   No phase reads `/dev/tty`.
3. **Do what access allows.** A phase whose needs are not met is **skipped**
   with a reason and a fix command, never fails the run. A phase that errors is
   **failed** with a reason and a fix, and the run continues.
4. **Idempotent and quiet when healthy.** A second run changes nothing and says
   so in one line per phase.
5. **No secret in logs, argv, or the repo.** Secret values move through files
   (mode 600, `umask 077`) or stdin, never command-line arguments.
   **Known exceptions:** two CLIs take the value no other way, so the secret
   rides argv and is exposed in the local process list (`ps`) for about a
   second: `opencode service set password`
   (`lib/phases/50-opencode-web.sh`) and the gated MCP URL passed to
   `claude mcp add` (`lib/phases/52-rex.sh` on the Mac; the `vm-mcp` phase,
   `lib/phases/72-vm-mcp.sh`, sends it to the guest on stdin and
   `vm/mcp-register.sh` runs `claude mcp add` there). Nothing else may take
   this path.
6. **Self-contained phases.** Each phase runs in a subshell. It cannot rely on a
   variable another phase set; it derives what it needs (helpers in core).

## Layout

```text
bootstrap.sh          stage 0: CLT, Homebrew, git, clone repo, 1Password app + CLI
                      (warn and continue on failure), exec bin/den up "$@".
                      Keeps every current flag (--only, --skip, --clean, --dump-*,
                      --export-*, --import-sessions, --strict) by passing them through.
bin/den               the CLI (see "CLI").
lib/ui.sh             output and prompts (see "UI").
lib/core.sh           config, phase registry, runner, needs, state (see "Core").
lib/secrets.sh        den.json load/render/purge (see "Secrets").
lib/registry.sh       managed install registry (moved as is from bootstrap.sh).
lib/phases/<NN>-<name>.sh   one file per phase; NN sets run order.
vm/                   lima-dev.yaml, vm-up.sh, guest-heal.sh, guest-provision.sh, burn.sh, burn.test.sh, README.md (VM lane).
config.env            public config (committed). Toggles live here.
profiles/<name>.env   profile overrides sourced after config.env (personal, work).
profiles/<name>.Brewfile  Mac Brewfile fragment for the active profile.
profiles/<name>.mise.toml host mise pins written by the host-mise phase.
```

## UI (lib/ui.sh)

Mode is chosen once: `gum` when `gum` is on PATH, stdout is a TTY and
`NO_COLOR` is unset; `ansi` when stdout is a TTY; `plain` otherwise (CI,
launchd, pipes). `DEN_UI=gum|ansi|plain` overrides. Every function works in
every mode; `plain` output has no escape codes.

| Function | Use |
| --- | --- |
| `ui_banner` | The den banner (small, fun, one per run). Skipped in `plain`. |
| `ui_section "Title"` | Start of a phase. |
| `ui_step "text"` | Something is happening. |
| `ui_ok "text"` / `ui_warn "text"` / `ui_err "text"` / `ui_skip "text"` / `ui_info "text"` | Outcome lines: ✓ ! ✗ ↷ ·. |
| `ui_spin "title" cmd args...` | Run a command with a spinner; returns its exit code; output shown only on failure. |
| `ui_confirm "question"` | Yes/no; returns 0/1. Non-TTY: returns 1 (never blocks). |
| `ui_input "prompt" "default"` | One line of text to stdout. Non-TTY: prints the default. |
| `ui_choose "prompt" opt...` | One option to stdout. Non-TTY: prints the first. |
| `ui_summary` | Reads the current run's results (core) and prints the table: phase, status icon, seconds, reason, fix. |

`bootstrap.sh` stage 0 must work before the repo exists, so it carries a
10-line plain fallback of `ui_step/ui_ok/ui_warn/ui_err` and does not source
`lib/`.

## Core (lib/core.sh)

### Config

`den_config_load` picks the profile and sources config files in order:
`config.env` from the repo root (never from `$PWD`), then
`profiles/<DEN_PROFILE>.env`, then `~/.config/den/local.env` if present
(machine overrides, not committed, wins last). Unknown keys are allowed. The
repo root is `DEN_ROOT` (resolved from `bin/den`'s real path).

Profile selection, first match wins: `DEN_PROFILE` from the environment; else
the first line of `~/.config/den/profile`; else `personal`. The name must match
`[a-z0-9][a-z0-9-]*` and `profiles/<profile>.env` must be readable. An invalid
or unknown profile calls `den_die` with the valid list (`den_profiles_valid`).
`DEN_PROFILE` belongs in the environment or `~/.config/den/profile`, never in
`~/.config/den/local.env`: if local.env changes it from the chosen value,
`den_config_load` calls `den_die` with that rule. A non-empty `DEN_PROFILE` on
`den up` is saved to `~/.config/den/profile` (mode 600) after config load, not
on `--dry-run`; a failed write warns.

| Profile | Settings | Meaning |
| --- | --- | --- |
| `personal` (default) | `DEN_VM=1`, `DEN_HOST_MISE=1`, `DEN_HOST_AGENTS=1` | VM plus host mise toolchains, host dev tools and host agent permission rows |
| `work` | `DEN_VM=1`, `DEN_HOST_MISE=0`, `DEN_HOST_AGENTS=0` | VM only; common Brewfile plus Edge, host mise only Bun |

`den setup` rejects an invalid profile by re-prompting until `personal|work|1|2`
(never falling back to personal from a typo), then writes the chosen profile to
`~/.config/den/profile`. It writes
machine values (`OP_VAULT`, `GIT_NAME`, `GIT_EMAIL`, `AGENT_VM` and its
toggles) to `~/.config/den/local.env` (mode 600), never to the committed
`config.env`. On `work`, it also asks for `GIT_WORK_NAME`, `GIT_WORK_EMAIL`,
`GIT_WORK_ORGS` and writes them to `local.env`. `GIT_WORK_DIRS` is read from
`local.env` only.

Toggles (all default as shown in `config.env`; profile `.env` may override):

| Variable | Phases it gates |
| --- | --- |
| `DEN_MACOS_DEFAULTS=1` | macos-defaults |
| `DEN_TOUCHID_SUDO=1` | sudo-touchid |
| `DEN_AGENTS="opencode claude cortex"` | which agent CLIs install |
| `DEN_REX=1` | rex, rex-restore, rex-config |
| `DEN_OPENCODE_WEB=1` | opencode-web |
| `DEN_VM=1` | vm, vm-mcp, vm-harness, vm-backup (and the vm-up login agent) |
| `DEN_PARALLEL=1` | run the VM phases (`--lane vm`) in one background lane during `den up` |
| `DEN_BROWSE_TUNNEL=1` | browse relay + tunnel in vm-up |
| `DEN_NIGHTLY=1` | `nightly` phase: installs `~/Library/LaunchAgents/io.mac-bootstrap.nightly.plist` on macOS, or `~/.config/systemd/user/den-nightly.{service,timer}` on EC2 Linux (04:00 `den nightly`); `0` disables and removes them |
| `DEN_NIGHTLY_TZ=""` | optional IANA timezone for the Linux `den-nightly.timer` `OnCalendar` line (empty = host time; set per machine in `~/.config/den/local.env`; validated with `systemd-analyze calendar`) |
| `DEN_NIGHTLY_LOCAL=0` | set `1` to allow `den nightly` and the `nightly` systemd timer on a non-EC2 Linux host (Lima guests stay driven by the Mac when unset) |
| `DEN_HOST_MISE=0` | host-mise (macOS mise toolchains from `profiles/<profile>.mise.toml`) |
| `DEN_HOST_AGENTS=0` | host agent permission rows in `den permissions` / `den doctor` |

Runtime env: `DEN_BREW_UPGRADE=1` makes `lib/phases/20-packages.sh` run `brew update` and `brew bundle --upgrade` instead of `--no-upgrade`, and `lib/phases/70-vm.sh` passes it into the guest `den up`. Set by `den nightly`.

### Phase registry

A phase file registers itself and defines its body:

```bash
den_phase rex-restore \
  --title "Rex Agent Restore" \
  --about "Resume Claude Code and Cursor chats after a Rex restart" \
  --os macos|linux|any \
  --toggle DEN_REX \
  --needs "brew rex-app" \
  --lane vm \
  --after secrets
phase_rex_restore() { ...; }
```

`den_phase` appends to the ordered registry. Names are lowercase with `-`;
the function is `phase_` plus the name with `-` → `_`. `--lane <name>` and
`--after <phase>` are optional: phases in `--lane vm` run together in one
background job when `DEN_PARALLEL=1`.

### Needs

Vocabulary: `sudo net brew op gh secrets tty vm rex-app disk:<GiB> macos linux`.
`den_need <need>` returns 0 when met, else 1 and sets `DEN_NEED_REASON` and
`DEN_NEED_FIX` (exact command the user runs). Preflight computes them once;
`den_need` reads the cache.

### Preflight (`den_preflight`)

Runs once before phases, in this order, each step skippable when not needed by
any selected phase:

1. Probe: OS, arch, free disk, network (`curl -fsS -m 5 https://github.com`),
   brew, TTY.
2. sudo: if any selected phase needs `sudo` and a TTY exists, `sudo -v` once
   and keep it alive (background `sudo -n -v` every 50 s, killed on exit).
3. Secrets: `den_secrets_load` (see Secrets). No `op signin` offer: a recorded
   file or `~/den.json` is used without asking 1Password, and otherwise
   `op document get` may show the 1Password approval prompt on each run.
4. gh: if any selected phase needs `gh` and a TTY exists and `gh auth status`
   fails, run `gh auth login --web --git-protocol https` once.
5. Print a short preflight table (what is available, what will be skipped).

### Runner (`den_run`)

For each registered phase in order:

1. Not selected (`--only`/`--skip`, toggle off, wrong OS): not shown.
2. Unknown names in `--only`/`--skip` → `die` with the valid list (before
   preflight).
3. Needs unmet → status `skipped` with reason + fix.
4. `--dry-run` → status `dry-run`, prints title + about + needs; runs nothing.
5. Else run `( set -euo pipefail; phase_<name> )`, timed. Exit 0 → `done`.
   A phase may call `den_skip "reason" "fix"` (exit 0, status `skipped`) or
   `den_fail "reason" "fix"` (status `failed`). Any other nonzero exit →
   `failed` with reason `exited <code>` and fix `den up --only=<name>`.

**Background lane (`--lane vm`, `DEN_PARALLEL=1`).** When `DEN_PARALLEL=1`,
`--dry-run` is off, and at least one selected phase declares `--lane vm`:

- **Ordering rule:** all selected `vm` lane phases run in registry order inside
  one background job, started right after the `--after` phase of the lane's
  first selected phase has finished (or been skipped/not selected). The
  foreground writes `$DEN_RUNTIME/done/<phase>` after each non-lane phase (and
  `_fg_done` when the foreground loop finishes); any later lane phase with its
  own `--after <phase>` (e.g. `vm-harness --after harness`) waits for that
  marker (bounded by `DEN_LANE_WAIT_TIMEOUT`, default 1800 s) before running.
  A lane phase body may also call `den_lane_wait_for <phase>` mid-phase (no-op
  outside a background lane; e.g. `vm` waits for `rex` before `vm_rex_server`).
- **Output:** the lane redirects stdout/stderr to `$DEN_RUNTIME/lane-vm.log`
  (no interleaving). The parent prints one `ui_info` line when the lane starts,
  joins the lane PID after the foreground finishes, then prints the log before
  `ui_summary`. Interrupts (`INT`/`TERM`/`HUP`) kill the lane's process tree.
- **Results file:** inside the lane, `den_record` appends one tab-separated
  line per phase (`phase`, `status`, `seconds`, `reason`, `fix`) to
  `$DEN_RUNTIME/lane-vm.results` (with its own `DEN_PHASE_STATUS_FILE`). After
  the join, the parent reads it and calls `den_record` in registry order so
  `ui_summary`, `last-run.json`, and `den fix` see every phase once. Any
  selected lane phase missing from the file (lane crashed) is recorded as
  `failed` with reason `background lane exited` and fix `den up --only=<phase>`.
- `DEN_PARALLEL=0`, `--dry-run`, or a run with no selected `--lane vm` phases
  (including every non-macOS host) runs sequentially.

### State

`~/.local/state/den/last-run.json` (a `--dry-run` writes `last-dry-run.json`
instead, so it never hides the real run; a partial `--only` run, which `den fix`
uses, keeps the rows of phases it did not run; written atomically, mode 600, valid JSON
built with `printf` + escaping — jq may not exist yet):

```json
{"version":1,"started":"<iso>","finished":"<iso>","host":"<hostname>","os":"macos",
 "args":"--only=...","results":[
  {"phase":"vm","status":"done|skipped|failed|dry-run","seconds":12,
   "reason":"","fix":""}]}
```

`den fix` reruns phases whose last status was `skipped` or `failed`.

### Move-ready doctor (`den_doctor_move_ready`)

`den doctor` adds warnings only (always returns 0, never counted as broken):

- `~/.config/opencode`, `~/.claude`, `~/.agents/skills` when a config repo has
  uncommitted changes, unpushed commits, or commits with no upstream. The
  message names the repo and the count.
- local private key files in `~/.ssh`, naming the key files and saying ssh
  uses the 1Password IdentityAgent, so import them into 1Password (or set
  `IdentityAgent` explicitly in `~/.ssh/config` to the default agent) and
  remove unused local files; den's ssh phase writes the 1Password
  IdentityAgent. No ssh-agent identity claim is made.

## Secrets (lib/secrets.sh)

Source of truth: the 1Password **Document** titled `den` (file `den.json`) in
`$OP_VAULT`. A file at `~/den.json`, or one recorded with
`den secrets import <path>`, works without asking 1Password:

```json
{"version":1,
 "env":{"OPENCODE_API_KEY":"...","...":"..."},
 "opencode_web":{"password":"..."},
 "rex":{"appcast":"...","mcp":"..."}}
```

`den_secrets_load`, first match wins:

1. A recorded import path (from `den secrets import <path>`), else `~/den.json`.
   When a file exists it is used as it is and 1Password is not asked. An
   invalid file is rejected and kept for the user to fix.
2. Only when there is no file: `op document get den --vault "$OP_VAULT"` (no
   `op whoami` gate, because under the 1Password app integration it says "not
   signed in" while reads work). The 1Password app may show an approval prompt
   on each run; a prompt nobody answers is killed after `DEN_OP_TIMEOUT`
   seconds (default 60).
3. Neither: phases that need `secrets` are skipped with fix
   "drop den.json at ~/den.json, or approve the 1Password prompt".

No `op signin` is offered at any point. When `op` is missing, or 1Password is
not signed in and the read fails, `den_secrets_load` warns the user to sign in
to 1Password, then run `den fix`. No `op account list` gate.

The JSON is validated (`version` 1, `env` an object of strings). It is held in
a mode-600 file under `$DEN_RUNTIME` (`mktemp -d`, removed on exit), never in
argv. After derived files are written, a source file from step 1 is deleted
and the run says so.

`den_secret <jq path>` prints one value (e.g. `.rex.appcast`). Empty string
when absent.

`den_render_env <out>` writes `export KEY='value'` lines with single-quote
escaping (`'` → `'\''`), mode 600, then `zsh -n`. It never replaces an
existing file with an empty set: if the bundle has no `env`, it skips with a
reason. The old file is kept as `<out>.bak` before replace.

`den_render_secret_files <dir>` writes each `env` key as its own raw file
(`<dir>/<KEY>`, no trailing newline, mode 600) in `<dir>` (mode 700), using
`umask 077` and temp-file rename. `phase_secrets` renders
`~/.config/opencode/.secrets` before `den_render_env` (which purges a local
source file), and `vm_sync_keys` copies those files into the Lima VM, so
OpenCode can read keys via `{file:...}` even when started without an
interactive shell. The files are what the OpenCode config's MCP `{file:...}`
references read (jev, context7, exa).

## Git identity (lib/phases/32-git.sh)

Global `user.name` and `user.email` stay personal (`GIT_NAME`, `GIT_EMAIL`) on
both profiles. `den_git_gh_helper` makes `gh` the github.com credential helper
when none is set. `den_git_personal_helpers` routes pushes to the owners in
`GIT_PERSONAL_OWNERS` (default `acastro2`) to the `acastro2` gh token without
changing the active account, and sets `credential.https://github.com.useHttpPath`.

Work identity is machine-local and never in the public repo. `den_git_work_config`:

- Writes nothing when `GIT_WORK_EMAIL` is empty.
- Writes `~/.config/git/work.gitconfig` (mode 600): `user.name` from
  `GIT_WORK_NAME` (else `GIT_NAME`), `user.email` from `GIT_WORK_EMAIL`.
- Writes `~/.config/git/den-profile.gitconfig` with `includeIf` rules:
  `hasconfig:remote.*.url:https://github.com/<org>/**` and
  `hasconfig:remote.*.url:git@github.com:<org>/**` for each entry in
  `GIT_WORK_ORGS`, and `gitdir:<dir>/` for each entry in `GIT_WORK_DIRS`.
- Adds `include.path` for `den-profile.gitconfig` to the global git config
  once.

## Host mise (lib/phases/42-mise.sh)

`host-mise` (macOS, toggle `DEN_HOST_MISE`, needs `net`) copies
`profiles/<profile>.mise.toml` to `~/.config/mise/config.toml`, runs
`mise trust`, then `mise install`. The personal profile pins host runtimes;
the work profile pins only Bun 1.4.5. The `mise` phase (Linux) is unchanged.
`den doctor` host drift reads the active profile mise file and treats its
declared tools as declared.

## Config repos (lib/phases/48-config-repos.sh)

After syncing `~/.config/opencode`, `~/.claude` and `~/.agents/skills`, the
phase runs `~/.config/opencode/bin/install.sh` when it is executable (refreshes
the jev/jev-mcp CLI links) and links `~/.local/bin/kb` to
`~/.agents/skills/kb/bin/kb` when that file is executable.

## CLI (bin/den)

```text
den                     dashboard: VM, relay, tunnel now; last run; next steps; fun line
den up [--only a,b] [--skip a,b] [--dry-run]   run phases (preflight first)
den fix                 rerun what was skipped or failed last time
den doctor [--strict]   read-only health, incl. VM, relay, tunnel, vm-up agent, move_ready warnings
den phases              list phases: name, toggle, needs, about
den setup               wizard: writes ~/.config/den/profile and machine values to ~/.config/den/local.env (mode 600), never config.env; offers den up
den secrets import <path> | status
den vm up|down|shell|status|logs|rebuild|obsidian-sync
den vm up|down|restart|shell|status ec2   opt-in EC2 workstation (lib/ec2.sh, docs/den/ec2.md)
den vm backup|restore  one encrypted copy of the VM in a restic repo (OneDrive); manual, no schedule
den clean [--dry-run] [--host-drift] [--yes]   safe: only registry/Brewfile items, snapshot, typed confirm (--host-drift never takes --yes)
den sessions export|import <file>   safe import: snapshot, temp extract, verify, swap
den update              git pull --ff-only, then den up
den nightly             Mac / EC2 Linux: 04:00 unattended pull, DEN_BREW_UPGRADE=1 den up, idle-only Rex/VM/host restart, notify/log on failure
den help [cmd] / den --version
```

`den vm down` stops the vm-up login agent and Lima autostart **before**
stopping the VM, so nothing restarts it; `den vm up` turns both back on.

`den vm backup` runs `vm/vm-backup.sh` in the foreground; `den vm restore`
runs it with `--restore`. Nothing schedules it: there is no launchd job. The
restic password is `vm.backup_password` in the den bundle only: both commands
load the bundle like `den up` does, so each run may show a 1Password approval
prompt, and the script reads the password through
`RESTIC_PASSWORD_COMMAND` (`jq` on `DEN_SECRETS_FILE`), never argv. The
`vm-backup` phase (`lib/phases/74-vm-backup.sh`, toggle `DEN_VM`, needs
`secrets`) skips when the bundle has no `vm.backup_password` and runs
`restic init` on the repo when it has no `config` file. The repo is
`VM_BACKUP_REPO`, else `den-vm-backup` in the first
`~/Library/CloudStorage/OneDrive-*` folder. The backup freezes the
guest root filesystem (`fsfreeze`) for about 0.1 s while it clones `disk`,
`vz-efi`, `vz-identifier` and `lima.yaml`, so the VM never stops. The repo
keeps one copy: each run replaces it, and only after the new snapshot
succeeded. `den vm status` and `den doctor` print `vm: backup OK (last <date>)`
and warn when no backup finished or the last one is over 14 days old.

## Host vs VM

Isolation is part of this contract. `docs/den/JAILBREAK.md` lists every path
from the VM to the Mac, each with its evidence and its control, and the
decision log for any risk accepted on purpose. A change that opens a new path,
or reopens an accepted one, changes this contract: update that file in the
same commit.


The VM is the dev box; the Mac is the window, the keys, the browser and the VM
host. Coding happens in the VM. The `personal` profile also puts host dev tools
and host agents on the Mac; the `work` profile stays lean. Details: `profiles/`
and the Profiles section of `README.md`.

| Installs on | What |
| --- | --- |
| **Both** | Claude Code, OpenCode, their config repos (`~/.claude`, `~/.config/opencode`), skills (`~/.agents/skills`), Claude Code marketplaces and enabled plugins from `~/.claude/settings.json`, git, gh (alias `co` = `pr checkout`), chezmoi, zsh + Zim, starship, carapace, fzf, eza, bat, ripgrep, fd, jq, yq, neovim, gum, rex-agent-restore, uv, ffmpeg (Mac: for scribe only) |
| **Mac only** | 1Password app + `op`, Rex.app, Lima, VS Code (+ Remote-SSH), browse relay, fonts, shellcheck, desktop apps (Jumpcut, Beyond Compare, KeepingYouAwake), Session Manager plugin (cask). Common Brewfile also adds Tailscale (`tailscale-app`) and OneDrive (`onedrive`). On the `personal` profile the Mac also gets host dev tools and agent apps (`profiles/personal.Brewfile`), `opentunnel` (the VM also has it), host mise toolchains (`profiles/personal.mise.toml`) and host agent permission rows. On `work` the Mac stays lean: common Brewfile + Edge (`profiles/work.Brewfile`) and host mise only Bun. |
| **VM only** | mise and every toolchain it pins (go, node, pnpm, python, dotnet, opentofu, Playwright, ctx7), Docker Engine, kubectl, k9s, helm, awscli, snowflake-cli, pgcli, crane, tflint, pre-commit, gitleaks, repomix, doggo, PostgreSQL (latest major), redis, asdf, cortex, tgrep, Playwright + browser-use (uv), Unity Gateway (`ug`, `ucode` via uv), Pants, Session Manager plugin, `oc-watchdog` and `vm-disk-cleanup`, the Rex server. On the work profile, everything except Bun stays in the VM. |
| **Nowhere** | Zed, Ghostty, Claude desktop, Cursor CLI, pi, herdr, reverse-engineer-anything (REA) and Hopper, Copilot CLI, mas, Colima/docker/docker-compose on the Mac. Exceptions in the `personal` profile: Colima/docker/docker-compose, Copilot CLI, and Claude/Codex/OpenCode desktop install on the personal Mac through `profiles/personal.Brewfile`. |

Additions decided 2026-11-18:

- **Mac Brewfile adds:** `gum`, `mcat`, `uv`, `ffmpeg`, `shellcheck`,
  `bats-core`, `peekaboo` (tap `openclaw/tap`), casks `obsidian`, `rectangle`,
  `hex` (tap `anomalyco/tap`; scribe's speech-to-text), `tailscale-app` and
  `onedrive`. Every Mac Brewfile consumer also reads the active profile
  fragment `profiles/<profile>.Brewfile`; casks Jamf/MDM already keeps in
  `/Applications` (`DEN_EXTERNAL_APPS`, root-owned app) are still skipped.
  A user-owned app already in `/Applications` that is not in `brew list
  --cask` is also skipped by `packages`, with a warning naming the app and fix
  so `brew bundle` does not fail. `appdir` moves only brew-installed casks and
  Rex, never uninstalls an unmanaged app, and `den doctor`'s app check flags
  only brew-installed casks left in `/Applications`.
- **Brewfile.linux adds:** `gum`, `mcat`, `uv`, `ffmpeg`, `asdf`, and
  `opentunnel` (tap `anomalyco/tap`). The personal profile installs
  `opentunnel` on the Mac too (the VM also has it). Nothing else from the
  undeclared list.
- **Versions in the VM:** the LTS release wherever one exists (Node `lts`,
  .NET LTS, Java LTS if Java is ever added, Ubuntu 24.04 LTS image); latest
  stable for everything without LTS (Go, Python, OpenTofu, pnpm, Playwright,
  ctx7). **PostgreSQL: the latest major** (unversioned `postgresql` formula or
  the newest `postgresql@NN`), not `@16`. Verify each mise selector (`lts`,
  `latest`) against current mise docs before writing it.
- **`cat` alias:** `alias cat=mcat` only when `mcat` is on PATH.
- **Host drift** (reported by `den doctor`; `den clean --host-drift` removes
  the Homebrew leaves after a typed confirmation of the exact list, and mise
  tools are reported only): every Homebrew leaf and mise tool on the Mac that the Mac Brewfile and active profile file do not
  declare, e.g. `asdf nvm pyenv go dog gcx pi-coding-agent qemu mosh aria2
  coreutils bash p7zip unar scrcpy ideviceinstaller xcodegen xdelta rsync`
  and everything in the VM-only row the active profile does not declare
  (`opentunnel` is drift on the work profile; the personal profile installs it
  on the Mac). Undeclared **casks** (apps) are
  reported but never removed by den.

`Brewfile` is the Mac list (plus the active `profiles/<profile>.Brewfile`
fragment), `Brewfile.linux` the VM list. The mise global config is written in
the VM, and on the Mac by `host-mise` from `profiles/<profile>.mise.toml`.
`den doctor` on the Mac reports host drift: Homebrew leaves and mise installs
that no Brewfile or active profile mise file declares, with the command to
remove each. Nothing is uninstalled without `den clean --host-drift` and a
typed confirmation.

### Permissions host rows

With `DEN_HOST_AGENTS=1` (the `personal` profile), `den permissions` and
`den doctor` add three host agent rows: Full Disk Access, Accessibility and
Screen Recording (`host_agents_fda`, `host_agents_accessibility`,
`host_agents_screen_recording`). Each is manual check only: the probe reports
`unknown`, so a row is never counted as a missing required grant. With
`DEN_HOST_AGENTS=0` (the `work` profile) the rows are hidden.
`den permissions fix` (force walk) includes these three rows: it opens their
panes and reports each as opened/done for a manual check, never claiming a
read-only detector; preflight still walks only missing required grants. den
makes no TCC edits in either case.

## VM guest

The `vm` phase needs `brew` (`lib/phases/70-vm.sh`): it creates and starts
the VM and provisions the guest. `vm-login` runs after `vm` in the same lane,
needs `secrets vm`, and configures Obsidian Sync after the interactive pass.
`den_preflight_hook_vm` runs its guest gh, acastro2, `ob login`/`sync-setup`
and Remote Control prompts when either `vm` or `vm-login` is selected; it can
prompt only once the VM exists. On a fresh sign-in run the hook finds no VM,
`vm` creates it, and `vm-login` skips with fix `den fix` (or skips for missing
secrets when signed out of 1Password). The `den fix` pass loads secrets, runs
the prompts in preflight (setting `DEN_VM_LOGIN_CHANGED=1`), and `vm-login`
syncs keys and the relay token and reprovisions the guest so the Obsidian
service is configured. When no prompt ran and logins/sync setup are complete,
`vm-login` is ok and does not reprovision.

The VM is the dev box: it gets every key in `den.json`, its own `gh` login
(no SSH agent forwarding from the Mac), and a container engine.

- **Docker Engine** from Docker's apt repository (`docker-ce`, `docker-ce-cli`,
  `containerd.io`, `docker-buildx-plugin`, `docker-compose-plugin`), rootful,
  the user in the `docker` group. Root in the guest is fine: the guest is the
  sandbox. The group is added **before** the Rex server and the systemd user
  manager start, or tabs lack it until the VM restarts.
- `Brewfile.linux` carries no `docker`, `docker-compose`, `colima` or `lima`:
  Homebrew's `docker` shadows `/usr/bin/docker`.
- `den doctor` checks, in the guest: `docker info` works as the user, and
  `docker compose version`.
- **Obsidian vault**: Obsidian Headless (`npm i -g obsidian-headless`, `ob`,
  Node 22+ from the VM's mise) syncs the remote vault into `~/Developer/obsidian` through
  Obsidian Sync. No mount, no Mac bridge, no OneDrive in the VM. Setup:
  `ob login` (interactive, in preflight), `ob sync-setup --vault <name>
  --path ~/Developer/obsidian --device-name <instance>`, then `ob sync-config --configs ""
  --mode bidirectional --conflict-strategy merge`. The empty `--configs` means
  the VM never syncs `.obsidian/`, so it cannot push plugins (code) to the Mac.
  `--file-types` leaves out `unsupported`, so files like `*.pem` stay off the
  VM. A systemd user unit `obsidian-sync.service` runs `ob sync --continuous`
  (linger is on); guest-heal restarts it. `OBSIDIAN_VAULT=~/Developer/obsidian` in the VM.
  Remote vault name and an E2EE password, if the vault uses one, come from
  `den.json` (`obsidian.vault`) or the wizard. An E2EE vault password is asked in preflight, never stored.
- **Claude Remote Control**: the user unit `claude-rc.service` runs
  `claude remote-control` in `~/Developer` (same-dir spawn). guest-provision
  step 9 sets it up. It needs two one-time human answers in the VM: the Remote
  Control consent and the `~/Developer` trust. den asks once in preflight
  (den up, den fix) and writes both flags only on yes. den doctor reports
  claude-rc. A terminal `claude rc` in `~/Developer` blocks the service; it is
  reported, never stopped. guest-heal starts the service once that stops.
- **Scribe stays on the Mac** (HiDock over USB, Voice Memos, Hex on the Apple
  GPU). It writes notes into the Mac vault; Obsidian Sync carries them to the
  VM. HiDock in the VM waits for macOS 27 USB passthrough in Lima's vz driver.
  So `uv` and `ffmpeg` also install on the Mac, for scribe only.
- Passwordless sudo is a den-managed `/etc/sudoers.d/<user>` (checked with
  `visudo -cf`), not Lima's cloud-init file.

## EC2 workstation provider (opt-in)

The EC2 provider (`lib/ec2.sh`, `vm/ec2-*.sh`, `docs/den/ec2.md`) sits beside
the Lima VM and changes no Lima default. Every command requires the literal
`ec2` selector: `den vm up|down|restart|shell|status ec2`. The user manually
provisions one private Ubuntu 24.04 ARM64 instance (example type
`c9g.16xlarge`, 64 cores; 500 GiB encrypted gp3; IMDSv2 required; shutdown
behavior `stop`). den never creates or terminates instances, never forwards an
SSH agent and opens no public ports.

- **Workstation providers:** `lib/workstation.sh` resolves named workstations
  from `~/.config/den/workstations/<name>.env` (data only, never sourced) with
  built-ins `local` (Lima) and `ec2`. Capabilities are explicit per provider
  (`lima`: up/down/restart/shell/status/logs/rebuild/backup/restore/pair;
  `ec2`: up/down/restart/replace/provision/snapshot/shell/status). `den vm list` lists
  them; `den vm <verb> <name>` dispatches through `lib/providers/<provider>.sh`
  and fails clearly when a provider lacks a verb. Existing `den vm` and
  `den vm ... ec2` commands stay compatible. Contract:
  [workstation.md](workstation.md), [ec2.md](ec2.md).
- **Mac access mode:** `DEN_EC2_ACCESS=mac-ssm` in the Mac's 0600
  `~/.config/den/link.env` runs AWS CLI calls on the Mac and lets `den desktop
  up|down|status` own a user SSM tunnel on Mac `127.0.0.1:43226` to EC2 private
  IP port 22. No Lima VM or `den link` is required; the `den-ec2` alias pins
  `ProxyCommand` to `127.0.0.1:43226`. `DEN_EC2_ACCESS=broker` is reserved and
  fails closed. Default unset/lima keeps the Lima SSM tunnel below.
- **Link contract:** a separate `den link up|down|status` owns the SSM
  listener `127.0.0.1:43222` in Lima and writes `~/.config/den/link.env` with
  `DEN_AWS_PROFILE`, `DEN_AWS_REGION`, `DEN_EC2_IP`, `DEN_SSM_JUMP`,
  `DEN_EC2_INSTANCE_ID`, `DEN_AWS_ACCOUNT_ID` (optional `DEN_EC2_NAME`,
  default `den-ec2`). `lib/ec2.sh` reads the file as data, never sources it.
- **Mac to AWS:** the Mac has no AWS CLI. AWS CLI calls run in the Lima guest
  over `ssh lima-agent`. Before start/stop/status/replace den checks the
  expected AWS account, region, instance, `Name` tag and private IP. `up`
  starts the existing instance only when explicitly requested; `replace`
  (explicit `den vm replace ec2 --yes`, after `--dry-run`) is the only path
  that snapshots/stops/detaches the data volume, launches a replacement
  instance in the same AZ and attaches the data volume. The old instance is
  left stopped unless `--terminate-old` is explicitly given.
- **Mac SSH alias:** `den-ec2` is preconfigured on the Mac with hostname
  equal to `DEN_EC2_IP` and
  `ProxyCommand ssh -W 127.0.0.1:43222 lima-agent`. `den vm shell ec2` runs
  `ssh -o ForwardAgent=no den-ec2`.
- **Opt-in guest setup:** `den vm up ec2 --provision` streams the checkout and
  runs `vm/ec2-provision.sh`. It installs Docker Engine (best effort), the
  `code .` inbox, the user `browse-relay.service` (when the browse CLI is
  present) and the idle timer, and verifies EC2 identity. The home directory
  lives on a separate encrypted ext4 EBS data volume mounted at `/home/ubuntu`
  by UUID (`/home/acastro20.guest -> /home/ubuntu` compatibility symlink);
  `vm/ec2-home-volume.sh` manages it and `vm/ec2-replace.sh` replaces the
  disposable instance around it. It never writes
  privilege policy rules such as `/etc/sudoers.d`, never installs kernel
  packages, modules or zram, and never copies Mac keys, API keys, tokens, AWS
  credentials or any raw credential file onto EC2. `--bridge` writes
  `~/.local/state/rex-vm/ec2-bridge.enabled`; `vm/vm-up.sh` then runs opt-in
  loops for the `code .` inbox (VS Code Remote-SSH to `den-ec2`) and the
  paired browser local forward (`ssh -N -L
  127.0.0.1:19988:127.0.0.1:19988 den-ec2`, with the Mac browse serve yielding
  port 19988). No relay token or other raw
  credential is copied; browser auth on EC2 is separate. With no marker,
  `vm-up.sh` writes no EC2 state, makes no ssh call and logs nothing. Disable
  removes the marker only; no process is killed from a recorded PID file.
  Rex connects with `ssh://den-ec2`.
- **Idle stop:** `vm/den-ec2-idle.timer` runs `vm/ec2-idle.sh run` on EC2
  every 5 minutes, independently of Mac and Lima. It powers off only when the
  host identity passes (opt-in marker, recorded instance-id equals live
  IMDSv2 instance-id), no session, user job, container or non-exempt user dev
  listener is active, and the current boot has been idle for at least 3600 s
  (`NOW - LAST_BUSY >= 3600`). Only precise known idle infrastructure is
  exempt: Harness `bun` on loopback port 4317, browser relay
  `browse serve` or SSH relay `sshd`/`ssh` on loopback port 19988 (exact
  process AND port AND loopback),
  the exact code-bridge `tail -c +N -F "$HOME/.local/state/vm-open/requests"`
  and its shell parent, and idle systemd/claude-rc/ob-sync/Rex processes. Any
  other listener or process is busy; any bad input or uncertainty keeps.
  Process arguments are never logged. The boot id is stored with last-busy: a
  new boot resets last-busy to NOW and keeps, so a previous boot can never
  trigger immediate poweroff; the first idle observation on a boot records NOW
  and keeps. Identity and activity are checked again immediately before
  poweroff. It never starts anything, never kills a session and has no
  poweroff path outside the opted-in target. Dry check:
  `/usr/local/lib/den/ec2-idle.sh check`. Rule entry:
  `bash vm/ec2-idle.sh decide NOW LAST_BUSY ACTIVITY`; test:
  `bash vm/ec2-idle.test.sh`. Parity limits and setup: `docs/den/ec2.md`.

## Exit codes

`0` all selected phases done or skipped; `1` any phase failed (`den up`,
`den fix`) or `--strict` doctor found a broken managed install; `2` usage error.
## Hooks

- Preflight: a lib may define `den_preflight_hook_<name> "$needs"` for an up-front human step (e.g. the VM's `gh auth login`). Never prompt without a TTY.
- Commands: a lib defines `den_cmd_<name>`; `bin/den` sources every `lib/*.sh` and dispatches `den <name>` to it.
- Doctor: a lib defines `den_doctor_<name>`; `den doctor` runs them all (sorted), prints their lines, and with `--strict` exits 1 if any returns nonzero.
