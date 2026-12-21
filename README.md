> **Archived:** This repository has been consolidated into [acastro2/setup](https://github.com/acastro2/setup) and archived.
>
> Migrate an existing host (dry-run first):
>
> ```bash
> curl -fsSL https://raw.githubusercontent.com/acastro2/setup/main/scripts/migrate-host.sh | bash -s -- --dry-run
> ```

---

# den

Sets up a Mac and its agent VM, then keeps both healthy. **A fresh Mac takes two passes:** the first run creates and starts the VM; after you sign in to 1Password, `den fix` loads secrets, runs the VM's gh/Obsidian login prompts against the existing VM, and `vm-login` configures Obsidian Sync. On the `work` profile the first run also starts before `~/.config/den/local.env` exists: run `den setup` (or fill `local.env`), then run `den up` again so the work git identity, vault and backup overrides apply.

<picture>
  <source media="(prefers-color-scheme: light)" srcset="docs/den/img/den-light.svg">
  <img alt="The anatomy of a den: a caged den of wild robot animals (a wolf, a fox, and a raccoon at a crate) run from outside by a robot T-Rex at a console. One blue cable runs from the console into the den, a gold key cartridge is fed into the den through a hatch, and a green beacon glows on the den's back corner." src="docs/den/img/den-dark.svg">
</picture>

The agents are wild animals: fast, strong, and not to be trusted with your Mac. So they live in a den, and you run it from the outside.

| In the picture | What it is in den |
| --- | --- |
| The den: thick walls, cage bars, no door | The Lima VM `agent`. You can see in; nothing gets out: no shared folders, no SSH agent, no way into the Mac. One exception, accepted on purpose: an open VS Code window on the VM (see [VM escape spec](docs/den/JAILBREAK.md)). |
| The wolf, the fox, the raccoon at its crate (orange, cyan, violet eyes) | The agents and their tools: Claude Code, OpenCode, Docker containers. |
| The server rack on the back wall | The Rex server, where your terminal tabs run. |
| The robot T-Rex at the console | You, on the Mac. Huge, but it steers the whole den with tiny arms on one lever: `den`. |
| The blue cable through the sealed gland | SSH: Rex and VS Code reaching in. The only wire, and it starts at your console. |
| The gold key cartridge, half-way into the feeding hatch | The only way keys go in: 1Password Document `den` → `~/.config/zsh/.api-keys.zsh` in the VM. |
| The green beacon | `vm-up`, the login agent that keeps the den alive and heals it. |

Everything that does cross the boundary is in [The bridges](#the-bridges). The picture is code: `node docs/den/scenes/den/build.mjs` (needs the `anatomy` skill).

## Why it is built this way

Coding agents run with few permission prompts. On a Mac, one wrong command from an agent can break the OS install, and on a managed Mac that can mean a wipe. So the agents live in a Lima VM, and the Mac is only the window, the keys, the browser and the VM host. A bad command in the VM can only damage the VM, and `den vm rebuild` gets you a new one.

The VM is a real dev box, not a jail: it gets every API key, its own GitHub login, Docker, and a synced copy of your vault. What it never gets is your Mac's files, your SSH agent, or a way into your Mac login.

There is one hole, accepted on purpose: **VS Code Remote-SSH**. When a VS Code window is open on a VM folder, VS Code trusts the VM, and a compromised VM can use that window to run a command on the Mac. This is how Remote-SSH works, not a bug in den. `docs/den/JAILBREAK.md` lists every path and the decision. The `code .` bridge itself is safe: it only asks the Mac to open a window on a path it validates.

## The bridges

The Mac and the VM touch in exactly these places. **The Mac opens every connection**: the VM cannot log in to the Mac, cannot read its files, and cannot start anything there except two things: browser actions through the browse relay (bridge 4) and a VS Code window (bridge 5). The one thing a VM process can reach on the Mac is the browse relay, through a tunnel the Mac opened.

<picture>
  <source media="(prefers-color-scheme: light)" srcset="docs/den/img/bridges-light.svg">
  <img alt="The nine bridges between the Mac and the agent VM. Blue: the Mac sends into the VM (1 Rex SSH, 2 VS Code Remote-SSH, 3 key copy, 6 control). Amber: VM traffic that reaches the Mac through a door the Mac opened (4 browse tunnel, 5 code . inbox pulled by the Mac, 7 Lima port mirror). Grey: GitHub and Obsidian Sync, no direct link." src="docs/den/img/bridges-dark.svg">
</picture>

| # | Bridge | Who opens it | What crosses | The guard |
| --- | --- | --- | --- | --- |
| 1 | Rex tabs | Rex.app, over SSH to `lima-agent` | your keystrokes and the terminal | the Rex server listens only on a Unix socket in the VM (mode 600); SSH is the only way to it |
| 2 | VS Code | VS Code Remote-SSH | files of the folder you open, **and commands the VM runs on the Mac** | the editor runs on the Mac, the files stay in the VM. **Accepted risk:** Remote-SSH trusts the VM. While a window is open, the VM can ask the window to run a command as you. See [JAILBREAK.md](docs/den/JAILBREAK.md) |
| 3 | API keys and the browse relay token | den and vm-up, with `limactl copy` | two files | mode 600; copied by `den up`, then by vm-up only when the content changes |
| 4 | Browser control | vm-up runs `rex forward` from the Mac into the VM | browse commands from VM agents to your browser | VM port 19988 reaches only the relay; the tunnel lives in its own Rex session `den`. Pair the browser with `browse pair` **on the Mac**: a code made in the VM never works, because the relay reads only the Mac's codes |
| 5 | `code .` | vm-up pulls the inbox over SSH | one folder path per line | absolute path only, 1024 characters max, no control characters, an immediate repeat of the same path within 10 s is refused, 5 opens a minute at most |
| 6 | Lifecycle | vm-up and `den up` | start and restart, the guest heal script, a copy of this repo | one way, Mac to VM |
| 7 | Dev servers | your Mac browser, through Lima | HTTP to `localhost:<port>` | only guest ports 1024-9999 are mirrored (not 19988), so dev servers open on the Mac but the VM can never take a Mac ephemeral port (49152-65535) that a CLI login waits on. The VM cannot reach Mac loopback services (`networkOpts.hostLoopback: false`). See [JAILBREAK.md](docs/den/JAILBREAK.md) |
| 8 | GitHub | each side on its own | code, through pushes and pulls | the VM has its own `gh` login; the Mac's SSH agent never goes in. **Accepted risk D2:** a VM push reaches the Mac at its next pull |
| 9 | Obsidian | each side on its own | notes | config sync is off in the VM (`--configs ""`), so it can never push plugins to the Mac. **Accepted risk D4:** a VM note reaches the Mac vault |

The picture is code: `python3 docs/den/scenes/bridges/build.py`.

**What never crosses:** your Mac's files (no shared folders), your SSH agent (no forwarding), and your Mac login (the VM has no way in).

**What does cross at the VM's request:** browser actions through the relay (bridge 4), a VS Code window on a path the Mac validates (bridge 5), and — while that window is open — whatever commands the VM asks the window to run, which includes a terminal on the Mac (bridge 2). That last one breaks the isolation claim, and it is an accepted risk. Every path, with its evidence and control: [docs/den/JAILBREAK.md](docs/den/JAILBREAK.md).

## Quick start

On a fresh Mac:

```bash
curl -fsSL https://raw.githubusercontent.com/acastro2/mac-bootstrap/main/bootstrap.sh | bash
```

Stage 0 installs the Xcode Command Line Tools (they bring git), Homebrew, gum and jq, clones this repo, installs the 1Password app into `/Applications` and the 1Password CLI if missing (it warns and continues on failure), then runs `den up`. If git is still missing after that, it stops and says so.

On a Mac that already has this repo:

```bash
den up
```

**A fresh Mac takes two passes.** The first `den up` starts before you sign in to 1Password, so phases that need secrets skip; the other phases create and start the VM. Sign in to 1Password, then run `den fix`: preflight now finds the VM, prompts for gh and Obsidian logins, and `vm-login` syncs keys and configures Obsidian Sync. On a run that is already signed in, the VM still does not exist during preflight, so `vm-login` skips after the VM is created and tells you to run `den fix`; run it to do the logins and setup. On the `work` profile the first run also starts before `~/.config/den/local.env` exists: run `den setup` (or fill `local.env`), then run `den up` again explicitly so the work git identity, 1Password vault and backup overrides apply.

**What you do in the first minute.** Preflight asks everything up front, so the rest runs while you are away:

1. Your password once for sudo. After the Touch ID phase, sudo asks for your finger instead, in Rex tabs too.
2. 1Password, if it is locked. den reads one Document, `den`, which holds every key. On a fresh Mac the first run can finish before you sign in to 1Password: sign in to 1Password, then run `den fix` (also the pass that signs in gh and Obsidian inside the VM once it exists).
3. GitHub login for the Mac and for the VM (each is its own login, so the VM never borrows the Mac's SSH agent).
4. Obsidian Sync login inside the VM, and which vault to sync.
5. The macOS privacy clicks that no script can make (see [Permissions](#permissions)).

Then every phase runs unattended. Each one ends **done**, **skipped** (with the reason and the exact command that fixes it), or **failed** (same). A failed phase never stops the run.

![den up on a real Mac: 13 done, 2 skipped, each skip with its reason and the command that fixes it](docs/den/img/den-up.png)

## The den command

| Command | What it does |
| --- | --- |
| `den` | Dashboard: the VM, the browse relay and the tunnel right now, then the last run and what to run next. |
| `den up [--only a,b] [--skip a,b] [--dry-run]` | Run the phases. `--dry-run` still runs preflight (in a terminal it can ask for sudo and sign you in), then lists each phase and what it needs. It runs no phase and writes `last-dry-run.json`, never `last-run.json`. |
| `den fix` | Run again only what was skipped or failed last time. |
| `den doctor [--strict]` | Read-only health: managed installs, host drift, permissions, the VM, and move-readiness warnings. `--strict` exits 1 when something is broken; warnings never fail. |
| `den phases` | Every phase, its toggle, what it needs, what it does. |
| `den setup` | A short wizard: picks the profile (writes `~/.config/den/profile`) and writes machine values (`OP_VAULT`, `GIT_NAME`, `GIT_EMAIL`, `AGENT_VM` and the toggles; also the work git keys on `work`) to `~/.config/den/local.env` (mode 600), never the committed `config.env`. |
| `den secrets import <file>` / `den secrets status` | Use a `den.json` file when 1Password is not reachable. Import records the file; the next run that writes the keys deletes it. |
| `den vm up` / `down` / `restart` / `shell` / `status` / `logs` / `rebuild` / `obsidian-sync` | The agent VM. `down` really stops it: it turns off both login agents first, so nothing starts it again. `obsidian-sync` restarts the guest sync service. |
| `den vm list` / `den vm <verb> <name>` | Workstation registry and provider contract for local Lima or cloud EC2. Built-ins are `local` (Lima) and `ec2`; named workstations use `~/.config/den/workstations/<name>.env`. Details: [docs/den/workstation.md](docs/den/workstation.md). |
| `den vm up` / `down` / `restart` / `replace` / `shell` / `status` `ec2` | Opt-in 64-core EC2 workstation beside Lima with home on a separate encrypted EBS data volume. `up` starts an existing instance; `down` stops (never terminates); `replace` launches a fresh instance around the same data volume and leaves the old instance stopped for rollback. No AWS CLI on the Mac: AWS calls run in Lima through `ssh lima-agent`, and SSH reaches EC2 through the preconfigured `den-ec2` alias and the SSM loopback tunnel in Lima. Opt-in setup copies no privilege rules, kernel packages or raw credentials; the Mac bridge (`code .`, paired browser local forward, Rex SSH) is opt-in and idle when disabled; the independent EC2 60-minute idle-stop timer resets on boot and exempts only precise known idle infrastructure. Details: [docs/den/ec2.md](docs/den/ec2.md). |
| `den desktop up` / `down` / `status` | Mac-only EC2 access with `DEN_EC2_ACCESS=mac-ssm`: user SSM tunnel on Mac `127.0.0.1:43226`, no Lima or `den link`. Verify and control the tunnel without starting/stopping EC2. |
| `den permissions` / `den permissions fix` | The macOS privacy grants: check them, or walk the Settings panes. |
| `den clean [--dry-run] [--host-drift] [--yes]` | Remove only what den installed. `--host-drift` lists undeclared Homebrew leaves. It shows the plan and asks you to type `clean`. `--yes` skips that for den's own installs, never with `--host-drift`. |
| `den sessions export` / `import <file>` | Move agent chats to a new Mac. Import takes a snapshot first and never leaves you half-restored. |
| `den update` | `git pull --ff-only`, then `den up`. |
| `den nightly` | Mac and EC2 Linux: unattended 04:00 pull, Homebrew upgrade, `den up`, and idle-only Rex or host/VM restart. |

![den phases: every phase, its toggle, what it needs, and what it does](docs/den/img/den-phases.png)

## Profiles: personal or work

A profile chooses what installs on the Mac. The **personal** profile is the default: the VM plus host dev tools, host mise toolchains, host agents, and the host agent privacy rows. The **work** profile is lean: the VM only, with Edge on the Mac and Bun on host mise.

| Profile | `DEN_VM` | `DEN_HOST_MISE` | `DEN_HOST_AGENTS` | On the Mac |
| --- | --- | --- | --- | --- |
| `personal` (default) | 1 | 1 | 1 | common `Brewfile` + `profiles/personal.Brewfile` (host dev tools, personal apps), `profiles/personal.mise.toml` host runtimes, host agent permissions rows |
| `work` | 1 | 0 | 0 | common `Brewfile` + `profiles/work.Brewfile` (Microsoft Edge), `profiles/work.mise.toml` (Bun only), no host agent permission rows |

Selection, first match wins:

1. `DEN_PROFILE` in the environment.
2. The first line of `~/.config/den/profile` (written by `den setup`).
3. `personal`.

An unknown profile stops with the valid list. `DEN_PROFILE` belongs in the environment or the first line of `~/.config/den/profile`, not `~/.config/den/local.env`; a mismatch there stops with an error. A non-empty `DEN_PROFILE` passed to `den up` is saved to `~/.config/den/profile` after config load (never on `--dry-run`), so `DEN_PROFILE=work ... | bash` sticks for later `den up` runs. Config load order is `config.env`, then `profiles/<profile>.env`, then `~/.config/den/local.env` (machine overrides win).

The `host-mise` phase writes `~/.config/mise/config.toml` from `profiles/<profile>.mise.toml` and runs `mise install`; `den doctor` host drift reads the active profile mise file. On the Mac, `brew bundle` merges the common `Brewfile` with the active profile fragment, so every Brewfile consumer includes the profile fragment. Casks that Jamf/MDM keeps in `/Applications` stay skipped; a manual user-owned app already in `/Applications` that brew does not own is also skipped with a warning naming the app and fix, so `brew bundle` does not fail on it. The appdir phase moves only brew-installed casks (`brew list --cask`) and Rex; it never runs `brew uninstall --cask` on an unmanaged app, and `den doctor` flags only brew-installed casks left in `/Applications`.

## Mac or VM: where each tool lives

The VM is the dev box. The Mac keeps what needs the Mac. The `personal` profile adds host dev tools and personal agent apps on the Mac; the `work` profile stays lean.

| Where | What |
| --- | --- |
| **Both** | Claude Code, OpenCode and their configs and skills, the Claude plugins enabled in `settings.json`, git, gh (alias `co`), the shell (zsh, Zim, starship, carapace, fzf, eza, bat, ripgrep, fd, jq, yq, neovim, gum), Rex Agent Restore, uv, ffmpeg |
| **Mac only** | 1Password, Rex, Lima, VS Code with Remote-SSH, the browse relay, Obsidian, Hex and the scribe stack, peekaboo, Rectangle, the desktop apps, shellcheck for this repo, the Session Manager plugin cask. Common `Brewfile` also adds Tailscale (`tailscale-app`) and OneDrive (`onedrive`). Personal profile adds host dev tools (Go, Node via mise, Docker/Colima, kubectl, Helm, awscli, Azure CLI, Snowflake CLI, Postgres, Redis, and more), apps (Brave, Claude, Codex, OpenCode desktop, Copilot CLI, and more) and `opentunnel` (`profiles/personal.Brewfile`; the VM also has it). |
| **VM only** | mise and every toolchain (Node LTS, .NET LTS, latest Go, Python, OpenTofu, pnpm), Docker Engine, kubectl, k9s, helm, awscli, the Snowflake CLI, PostgreSQL (latest), redis, Playwright, browser-use, Unity Gateway (`ug`, `ucode`), Pants, the Session Manager plugin, `oc-watchdog` and `vm-disk-cleanup`, asdf, the Rex server, Obsidian Headless. On the work profile, everything except Bun stays in the VM. |

`Brewfile` is the Mac list, `Brewfile.linux` is the VM list. `profiles/<profile>.Brewfile` is the profile fragment spliced into the Mac `Brewfile`. `den doctor` on the Mac reports anything installed that the Mac `Brewfile` and active profile fragment do not declare, with the command to remove it. A VM-only tool installed on the Mac counts as drift too, except tools the personal profile declares (Colima, Docker, Copilot CLI, Claude/Codex/OpenCode desktop, opentunnel). Nothing is removed until you run `den clean --host-drift` and confirm.

## How a run flows

```mermaid
flowchart TD
  A[den up] --> P[Preflight: what can this machine do?<br/>sudo · network · 1Password · gh · disk]
  P --> H[Ask everything now<br/>sudo once · op · gh · ob · privacy panes]
  H --> R[Mac phases up to secrets]
  R --> FG[Remaining Mac phases]
  R -->|DEN_PARALLEL=1| VM[VM lane in background<br/>vm · vm-mcp · vm-backup · vm-harness]
  FG & VM --> J[Join VM lane + print its log]
  J --> D{each phase}
  D -->|needs met| OK[done]
  D -->|missing access| SK[skipped: reason + fix]
  D -->|error| FL[failed: reason + fix, run continues]
  OK & SK & FL --> S[Summary + ~/.local/state/den/last-run.json]
  S --> F[den fix reruns only skipped and failed]
```

With `DEN_PARALLEL=1` (the default), the VM phases run in one background lane after `secrets` while the remaining Mac phases finish, then join before the summary. The VM phase runs the same `den` inside the guest. It streams the Mac's checkout in first, so the guest always runs the same version as the Mac, with no push and no clone.

## Self-healing

A login agent, `io.mac-bootstrap.vm-up`, keeps the VM side working with nothing to remember.

| What breaks | How fast | What it does |
| --- | --- | --- |
| The VM stops or hangs after login | within 5 minutes | Starts it, with back-off, so a broken VM is never retried in a loop. |
| The VM is deleted | next check | Rebuilds it with the VM phase, at most once an hour. |
| The browser relay on the Mac is down | within a minute | Starts `browse serve`. |
| The tunnel from the VM to the relay stalls | within a minute | Probes it from the VM side and restarts it. |
| API keys or the relay token change on the Mac | within 5 minutes | Copies them into the VM (mode 600) only when the content changed. |
| A Node upgrade breaks the browse link, or the Rex server, Docker or vault sync stops | within 5 minutes | `vm/guest-heal.sh` repairs it inside the VM. |

`den vm down` is how you keep the VM off, because it turns the login agents off first. Logs: `den vm logs`.

## Staying current

A macOS launchd agent (`io.mac-bootstrap.nightly`, installed by `lib/phases/80-nightly.sh`) runs `den nightly` at 04:00 every night, or when the Mac wakes from sleep. It keeps the Mac and the VM updated without killing live agent work.

On an EC2 Linux host (detected via `/sys/class/dmi/id/sys_vendor`, or any Linux host with `DEN_NIGHTLY_LOCAL=1`), the same `nightly` phase installs `den-nightly.service` and `den-nightly.timer` in `~/.config/systemd/user/` with `Nice=10` and `IOSchedulingClass=idle` so upgrades do not starve running agents. Set `DEN_NIGHTLY_TZ` in `~/.config/den/local.env` (for example `DEN_NIGHTLY_TZ="America/Chicago"`) when the host clock is UTC. Lima guests stay driven by the Mac and never install the timer unless `DEN_NIGHTLY_LOCAL=1` is set.

| Host | Scheduler | When | What runs | Log | Turn off |
| --- | --- | --- | --- | --- | --- |
| **Mac + Lima VM** | launchd `io.mac-bootstrap.nightly` | 04:00 local (or wake) | `git pull --ff-only`, `DEN_BREW_UPGRADE=1 den up` (Mac + VM), idle-gated guest `rex.service` or `den vm restart` | `~/.local/state/den/nightly.log` | `DEN_NIGHTLY=0` + `den up --only=nightly` |
| **EC2 Linux box** | systemd user `den-nightly.timer` | 04:00 host time or `DEN_NIGHTLY_TZ` (`Persistent=true`) | `git pull --ff-only`, `DEN_BREW_UPGRADE=1 den up`, local idle-gated `rex.service` or `sudo -n systemctl reboot` | `~/.local/state/den/nightly.log` | `DEN_NIGHTLY=0` + `den up --only=nightly` |

```mermaid
flowchart LR
  A[04:00 launchd / systemd: den nightly] --> B[git pull --ff-only<br/>default branch + clean tree only]
  B --> C[DEN_BREW_UPGRADE=1 den up<br/>brew update + brew bundle --upgrade]
  C --> D[Idle check<br/>vm/rex-idle-restart.sh]
  D -->|pending + every pane idle| E[Restart rex.service<br/>or reboot on reboot-required]
  D -->|any pane busy| F[Wait for next night]
  D -->|nothing pending| G[No restart]
  E & F & G --> H[Write last-nightly.json]
  H -->|any failure| I[macOS notification or log + den dashboard]
```

**What never happens on its own:**

- Never restarts the Rex server or the VM/host while any terminal pane is busy. A pane is idle only when `program_status` reports `idle` (or has no record) and the foreground process is a shell (`zsh`, `bash`, `sh`) or a resumable agent (`claude`, `opencode`) that reported `idle`. Any other foreground command (a build, server, `ssh`, `tail`, `vim`) or any non-idle status marks the pane busy, and the restart waits for the next night.
- Never pulls when the checkout is on a feature branch or has uncommitted changes.
- Never prompts for sudo or 1Password (runs with `DEN_UI=plain` and no TTY; phases that need secrets skip when 1Password does not answer). On EC2, a pending reboot skips with a log line if passwordless sudo is unavailable.
- Never runs `den vm backup` (backups stay manual).

**How to turn it off:** set `DEN_NIGHTLY=0` in `~/.config/den/local.env` (or `config.env`) and run `den up --only=nightly`. On macOS, that unloads `io.mac-bootstrap.nightly` and removes `~/Library/LaunchAgents/io.mac-bootstrap.nightly.plist`. On EC2 Linux, it disables `den-nightly.timer` and removes `den-nightly.service` and `den-nightly.timer`.

**Logs and status:** full output goes to `~/.local/state/den/nightly.log`. The last run summary lives in `~/.local/state/den/last-nightly.json`, and `den` shows one status line for it on the dashboard. Check idle state manually with `bash vm/rex-idle-restart.sh --check`.

## Rex inside the den

The `rex-config` phase (`lib/phases/55-rex-config.sh`) keeps the VM's Rex binary current and installs den's Rex config (`vm/rex/den.lua`). It runs only on Linux and is gated by `DEN_REX`.

- **Upgrade:** checks `https://blob.superlogical.com/api/releases/rex/stable`, downloads the matching Linux tarball, checks its `sha256`, verifies `./rex version`, and swaps `~/.local/bin/rex` atomically. It never restarts the running Rex server. Restart when you are ready with `systemctl --user restart rex.service` (this ends running programs, and resume rules bring agents back).
- **Config:** symlinks `~/.config/rex/den.lua` to `vm/rex/den.lua`, adds a guarded `pcall(require, "den")` block to `~/.config/rex/init.lua` without touching other lines, and validates with `~/.local/bin/rex config check`. Reload into a running server with `rex config reload`.

### Palette actions

All four actions live in category `den` and ship with no default key bindings.

| Action | What it does |
| --- | --- |
| `den_open_project` | Picks a git repo under `~/Developer` and opens a shell window there (label: repo basename). |
| `den_open_opencode` | Picks a git repo under `~/Developer` and opens a window running `opencode` in that directory. |
| `den_open_claude` | Picks a git repo under `~/Developer` and opens a window running `claude` in that directory. |
| `den_status` | Opens a shell window and runs `den` so the dashboard stays readable. |

Bind any action to a key in `~/.config/rex/init.lua`:

```lua
rex.bind("cmd+shift+o", "den_open_project")
```

### Resume rules

`vm/rex/den.lua` registers two `detect` resume rules so OpenCode sessions come back after a Rex restart:

- `opencode-session`: matches `opencode -s <id>` (or `--session <id>`).
- `opencode-session-dir`: matches `opencode -s <id> <dir>` for any directory under `~`.

A plain `opencode` (new empty chat) is not matched. Claude Code uses Rex's built-in rule.

## Secrets: one Document

Everything secret is in one 1Password Document named `den` (file `den.json`):

```json
{
  "version": 1,
  "env": { "OPENCODE_API_KEY": "...", "EXA_API_KEY": "..." },
  "opencode_web": { "password": "..." },
  "rex": { "appcast": "...", "mcp": "..." }
}
```

`env` becomes `~/.config/zsh/.api-keys.zsh` (mode 600, single-quoted, so a `$` in a key is never expanded) and `~/.config/opencode/.secrets/<KEY>` (directory mode 700, files mode 600, every valid env key), which the OpenCode config reads through `{file:...}` MCP references such as jev, context7 and exa. If 1Password is not reachable, put the file at `~/den.json` or run `den secrets import <file>`. den validates it and uses it. If `op` is missing or 1Password is not signed in, den warns you to sign in to 1Password and run `den fix`. The run that writes the keys deletes the file and says so. den does not upload it anywhere: if 1Password does not hold the `den` Document yet, save it there before your next Mac. No secret is ever written to this public repo, a log, or a command line, with two exceptions: `opencode service set password` and the gated MCP URL passed to `claude mcp add`. Neither CLI takes the value any other way, so it shows in the process list for about a second.

## Permissions

macOS does not let any script grant privacy permissions without MDM, so den checks them and walks you through the required panes once. The login-item rows are only reported, with the fix. Grant them to **Rex Server**, not to the Rex app, because every shell in a Rex tab belongs to the server. `den permissions fix` also walks the three host agent rows when `DEN_HOST_AGENTS=1`, opening each pane and reporting them as opened/done for a manual check (there is no read-only detector); preflight walks only missing required grants.

| Grant | For |
| --- | --- |
| Rex Server: Full Disk Access | scribe reading Voice Memos |
| Rex Server: Accessibility, Screen Recording | peekaboo clicks, typing and screenshots from a Rex tab |
| Hex: Microphone, Accessibility | dictation |
| Login items: vm-up, Lima | the VM starts at login |
| Host agents: Full Disk Access, Accessibility, Screen Recording | only shown when `DEN_HOST_AGENTS=1` (personal profile); manual check only (no read-only detector), never counted as a missing required grant. `den permissions fix` opens all three panes; hidden on work. |

Browser control does not use Apple Events: it goes through the browse relay, so **Allow JavaScript from Apple Events** stays off in every browser.

den never enables Developer Tools mode, never calls `tccutil`, and never edits the TCC database. The research behind this, with sources: [docs/den/macos-permissions.md](docs/den/macos-permissions.md).

## Configuration

`config.env` is public and committed: identity, repos, and one toggle per feature. Put machine-only overrides in `~/.config/den/local.env`; `den setup` writes `OP_VAULT`, `GIT_NAME`, `GIT_EMAIL`, `AGENT_VM` and its toggles (and work keys) there (mode 600), never to `config.env`.

| Toggle | Turns off |
| --- | --- |
| `DEN_MACOS_DEFAULTS` | Dock, key repeat, Finder and dark mode settings |
| `DEN_TOUCHID_SUDO` | Touch ID for sudo |
| `DEN_REX` | the Rex app, its skill, Rex Agent Restore, VM Rex config and upgrades |
| `DEN_AGENTS` | the agent CLIs: a list (`opencode claude cortex`), or `0` to turn the phase off |
| `DEN_OPENCODE_WEB` | the OpenCode web UI on the tailnet |
| `DEN_VM` | the agent VM and its login agent |
| `DEN_BROWSE_TUNNEL` | VM agents driving the Mac browser |
| `DEN_NIGHTLY` | the 04:00 nightly update agent (macOS LaunchAgent / EC2 systemd timer; `0` disables it) |
| `DEN_HOST_MISE` | host mise toolchains on the Mac (`profiles/<profile>.mise.toml`) |
| `DEN_HOST_AGENTS` | host agent permission rows on the Mac |

Profiles set these toggles in `profiles/<profile>.env` after `config.env`: the personal profile turns `DEN_HOST_MISE` and `DEN_HOST_AGENTS` on; the work profile keeps them off.

### Git identity

Global `user.name` and `user.email` stay personal on both profiles. On a work Mac, set `GIT_WORK_NAME`, `GIT_WORK_EMAIL`, `GIT_WORK_ORGS` and `GIT_WORK_DIRS` in `~/.config/den/local.env` (`den setup` asks for the first three on the work profile). When `GIT_WORK_EMAIL` is set, the git phase writes `~/.config/git/work.gitconfig` and `~/.config/git/den-profile.gitconfig` with `includeIf` rules for the orgs (HTTPS and SSH) and directories, then includes it once from the global config. With `GIT_WORK_EMAIL` empty, no work config is written. Pushes to `GIT_PERSONAL_OWNERS` (default `acastro2`) use the `acastro2` gh account without changing the active account.

To fork it: change `GIT_NAME`, `GIT_EMAIL`, `OP_VAULT`, the repo URLs and the toggles, create your own `den` Document, then run the one-liner with `REPO_URL` pointing at your fork.

## Rex, the window

Rex is the terminal. Its server runs in the VM, so a tab on the `vm` host is a zsh in Linux. Add the host once in the Rex app: press ⌘⇧P, run **Add Remote Host…**, enter `ssh://lima-agent` (`lima-` plus `AGENT_VM` from `config.env`), then **Switch Host**. den prints this reminder when it installs the Rex server, because the app keeps its own host list and refuses scripted actions unless Remote Control is on (it stays off, so no local process can drive the app).

## Moving to a new Mac

1. On the old Mac: push your config repos, then `den sessions export`. It writes a mode-600 tarball to `~/.local/state/den/exports/`, and says to carry it by AirDrop or USB. See [MIGRATION.md](MIGRATION.md) for the full checklist, including the `den doctor` move-readiness warnings.
2. On the new personal Mac: run the one-liner, sign in to 1Password (then `den fix` if secrets were skipped), then `den sessions import <file>` and `browse pair` on the Mac.
3. On a new work Mac: run `curl -fsSL https://raw.githubusercontent.com/acastro2/mac-bootstrap/main/bootstrap.sh | DEN_PROFILE=work bash` (it saves `work` to `~/.config/den/profile`; its first `den up` starts before `local.env` exists), pick `work` in `den setup` or fill `~/.config/den/local.env` for work git, vault, OneDrive, backup and orgs, then run `den up` again explicitly so those overrides apply; add the work `gh` login plus the `acastro2` login.

Import checks every path in the archive, takes a snapshot of what it replaces, extracts to a temp folder, and only then swaps the files in. A bad archive leaves your current data untouched.

`den doctor` prints move-readiness warnings for dirty or unpushed config repos (`~/.config/opencode`, `~/.claude`, `~/.agents/skills`) and for local private key files in `~/.ssh`. They are warnings only: `den doctor` exits 0. den's ssh phase uses the 1Password IdentityAgent, so import those keys into 1Password, or set `IdentityAgent` explicitly in `~/.ssh/config` to use the default agent; remove unused local files.

## When something goes wrong

- **A phase was skipped.** The summary has the fix command. Run it, then `den fix`.
- **`den doctor` shows host drift.** Something was installed outside the Brewfiles. Add it to the right Brewfile, or remove it with `den clean --host-drift`.
- **`den doctor` shows a move-readiness warning.** Commit or push the config repo, or import local private key files in `~/.ssh` into 1Password (or set `IdentityAgent` in `~/.ssh/config` explicitly to the default agent, and remove unused local files). These are warnings; they never fail the run.
- **Certificate or proxy errors.** Corporate TLS inspection (Cisco Umbrella, Secure Access, GSA). Drop the CA bundle at `~/.config/corporate-ca-bundle.pem`; the shell exports it to Node, Python, curl, git and the AWS SDKs.
- **The VM is not coming back.** `den vm status`, then `den vm logs`. `den vm rebuild` starts over, and it asks you to type the VM name first.
- **Typing in a VM Rex tab lags.** Run `bash vm/lag-probe.sh` on the Mac. It times each hop a keystroke crosses (SSH, the Rex API call, wakeup lag and CPU pressure in the guest) and changes nothing. In the VM, lag comes from agent load: at load 30 on 12 vCPUs (40-50% CPU pressure) a woken task waited up to 66 ms; at normal load, 3 ms. If the guest line is the slow one, close idle agents (`burn`) or give the VM more CPUs (`VM_CPUS` in `~/.config/den/local.env`). Do not cap the agents with a cgroup instead: an interleaved A/B (2026-12-14, 24 busy loops, CPU pressure ~55%) showed no p99 gain, and a CPUQuota made the worst wakeup worse (7.5 to 13.1 ms) through throttling bursts. When the `den-ec2` SSH alias exists, it also measures keystroke echo (`echo lima`, `echo ec2`), throughput (`thru lima`, `thru ec2`, and compressible text with and without `-C`), SSM TLS and TCP connect from the guest (`ssm`), and box wakeup and load (`ec2 box`). Read the two summary lines to split the path: compare `Lima hop` against `SSM + AWS + jump host` for keystroke lag, and compare `thru ec2` against `text` and `with -C` to see if SSM throughput throttles full-screen redraws.

## Working on den

Read [docs/den/CONTRACT.md](docs/den/CONTRACT.md) first: the rules every phase follows, the layout, and the hooks. Then [docs/den/JAILBREAK.md](docs/den/JAILBREAK.md): every path from the VM to the Mac, what closes it, and the risk we accepted on purpose. Each phase is one file in `lib/phases/`. CI runs `shellcheck` on every script and `zsh -n` on the dotfiles. There is no test suite: prove a change by running it. The pictures are code too: the den is `node docs/den/scenes/den/build.mjs`, the bridges are `python3 docs/den/scenes/bridges/build.py`, and the terminal shots are `docs/den/scenes/term/render.py` over real saved output (the file explains how to capture them).
