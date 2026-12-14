# Research: Performance, Security, and UX Improvements for `den`

Scope: read-only synthesis of concrete, novel improvements for `den` (Bash 3.2 CLI in `bin/den`, `lib/`, `vm/`, `Brewfile`, `Brewfile.linux`), grounded in the current codebase (`vm/vm-up.sh`, `vm/lima-dev.yaml`, `vm/guest-provision.sh`, `vm/guest-heal.sh`, `vm/rex-server.apparmor`, `lib/vm.sh`, `lib/core.sh`, `lib/phases/*`, `docs/den/CONTRACT.md`, `docs/den/JAILBREAK.md`), Rex docs (api rev 19), Lima 2.x internals, OpenSSH, Homebrew, `mise`, and Linux sandboxing primitives.

Priority order: **Performance** (runtime + faster `den up`) -> **Security** -> **User Experience**.
Claims without a published measurement in primary sources are tagged **`[UNMEASURED]`** and listed again in the register at the end.

---

## Top 10 Ranked Ideas

| # | Area | Idea | Expected / Documented Effect | Effort | Risk | Primary Source |
| --- | --- | --- | --- | --- | --- | --- |
| 1 | Perf | Enable SSH `ControlMaster`/`ControlPersist` in `~/.lima/*/ssh.config` + replace `vm-up` `limactl` polling with `limactl watch --json` | Eliminates ~5-10 cold SSH handshakes/5 min and 60s `limactl list` forks `[UNMEASURED]` | S | Low | [OpenSSH ssh_config(5)](https://man7.org/linux/man-pages/man5/ssh_config.5.html), [limactl watch](https://lima-vm.io/docs/reference/limactl_watch/) |
| 2 | Perf | Speed up `den up` (`HOMEBREW_NO_AUTO_UPDATE=1`, `HOMEBREW_NO_INSTALL_CLEANUP=1`, `HOMEBREW_NO_ENV_HINTS=1`, `HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK=1`, `MISE_JOBS`) + parallel non-brew phases | Skips 30d cleanup & dependent re-checks on every run; parallelizes `shell`/`git`/`ssh`/`config-repos` `[UNMEASURED]` | M | Med | [Homebrew Manpage](https://docs.brew.sh/Manpage), [mise install](https://mise.jdx.dev/cli/install.html) |
| 3 | Perf | Enable SSH over `AF_VSOCK` (`vsock::22` drop-in on Ubuntu 24.04 or upgrade image to 26.04 LTS) | vs Lima's default GRPC forwarder: 6.32 vs 5.37 Gbit/s TCP (+17.7%), 7.47 vs 7.11 Gbit/s reverse (+5%), Lima docs benchmark. Bulk throughput only; den's small SSH calls are latency-bound, gain there `[UNMEASURED]` | S | Med | [Lima Port Docs](https://lima-vm.io/docs/config/port/), [Lima PR #3979](https://github.com/lima-vm/lima/pull/3979) |
| 4 | Perf | Collapse `vm_guest_provision` & `heal` multi-`limactl` calls into one streamed script + one `tar` + single-command hash check | Cuts 4-9 SSH/CLI round-trips per 5-min heal and per `den up --only=vm` down to 1 `[UNMEASURED]` | S | Low | [Lima SSH Docs](https://github.com/lima-vm/lima/blob/master/website/content/en/docs/usage/ssh.md) |
| 5 | Sec | Replace ambient `~/.config/zsh/.api-keys.zsh` with `systemd` `LoadCredential=` / `$CREDENTIALS_DIRECTORY` (or `env` wrappers / local proxy) | Stops every agent child/tool call from inheriting all secrets in `/proc/<pid>/environ` | M | Med | [systemd Credentials](https://systemd.io/CREDENTIALS/) |
| 6 | Sec | Replace `/etc/apparmor.d/bwrap` `flags=(unconfined)` (`76-vm-harness.sh`) with confined child profile (or Ubuntu 26.04 `unpriv_bwrap` fix) | Closes full-capability `userns` bypass via `bwrap` and prevents breakage on Ubuntu 26.04 | S | Med | [claude-code#87680](https://github.com/anthropics/claude-code/issues/87680), [Esokia AppArmor analysis](https://labs.esokia.com/post/sandboxing-claude-code-cli-linux-bubblewrap/) |
| 7 | Sec | Sandbox VM agent tool shells with `bwrap --unshare-net` + Unix-socket `socat` domain proxy (`sandbox-runtime` pattern) or `nftables` `meta skuid` | Blocks arbitrary internet/LAN exfiltration while allowing allowlisted APIs/registries | M | Med | [Anthropic sandbox-runtime](https://github.com/anthropics/sandbox-runtime), [nftables meta](https://wiki.nftables.org/wiki-nftables/index.php/Matching_packet_metainformation) |
| 8 | Sec | Deploy Rex `device-policy.jsonc` (`allow_remote_access: false`, `websocket_origins: []`) on Mac and guest | Blocks Tailscale/anonymous/pairing listeners even if a guest process starts a Rex server | S | Low | [Rex Device Policy](https://www.superlogical.com/rex/docs/server/device-policy) |
| 9 | UX | Emit `OSC 7501` (Program Status Protocol) from `den up`, `tofu`, and agent wrappers | Live tab spinners, `blocked` badges (`permission`/`auth`/`question`), and `done`/`error` states | S | Low | [Rex OSC 7501](https://www.superlogical.com/rex/docs/build/program-status) |
| 10 | UX | Add Rex Lua `rex.action` + `rex.ui.pick` palette commands and `rex.on` auto-tab-labeling (`terminal.pwd_changed`) | One-keystroke `burn -n`, `den vm status`, `den pair`, and live repo-named tabs | S | Low | [Rex Custom UI](https://www.superlogical.com/rex/docs/customize/custom-ui), [Rex Lua Events](https://www.superlogical.com/rex/docs/automate/lua-events) |

---

## 1. Performance (Runtime, Bridges, and Faster `den up`)

Ranked highest to lowest expected impact.

### P1. Multiplex VM SSH (`ControlMaster`/`ControlPersist`) and Replace `vm-up.sh` Polling with `limactl watch --json`

- **What it is:**
  1. Today `vm/vm-up.sh` calls `limactl list "$VM"` every 60s (`watch_loop`, line 423), runs `confirm_status` retries with `sleep 10`, spawns `limactl shell "$VM" -- curl ...` every 60s (`guest_relay_up`, line 125), runs `heal` every 5 min with up to 9 separate `limactl shell`/`limactl copy` calls (`sync_file` x2 + `guest-heal.sh`, lines 268-305), and opens a separate `ssh` process for `open_bridge` (line 395).
  2. Replace the 60s VM status poll with a background `limactl watch --json "$VM"` stream (added in Lima PR #4489) to react immediately to `running`/`stopped`/port-forward events instead of polling.
  3. Add an SSH `ControlMaster auto` / `ControlPersist 10m` / `ControlPath ~/.lima/%n/ssh.sock` override ahead of `Include ~/.lima/*/ssh.config` (or use `ssh -F "$HOME/.lima/$VM/ssh.config" lima-$VM` directly instead of `limactl shell` for non-interactive probes, since `limactl shell` spawns Go CLI setup + `ssh` every call).
- **Documented / Measured Effect:**
  - Lima PR #4489 (`limactl watch`) streams port-forwarding, vsock, and instance lifecycle events as NDJSON without spawning `limactl list` per tick.
  - OpenSSH `ControlMaster` + `ControlPersist` reuses one authenticated TCP/vsock session and skips TCP + key-exchange + userauth per command (`ssh_config(5)`). Exact ms savings per `den` tick are **`[UNMEASURED]`**.
- **Effort:** `S` (SSH `ControlMaster` snippet + `ssh -F` wrapper) to `M` (`limactl watch --json` event loop in `vm-up.sh`).
- **Risk:** Low. Stale control sockets after VM sleep/stop must be cleaned or bypassed with `-o ControlPath=none` on failure (`den_vm_stop` already handles `ha.pid`; `ssh -O check` or `ServerAliveInterval=15` clears dead masters).
- **Citations:**
  - <https://lima-vm.io/docs/reference/limactl_watch/>
  - <https://github.com/lima-vm/lima/pull/4489>
  - <https://man7.org/linux/man-pages/man5/ssh_config.5.html>
  - <https://github.com/lima-vm/lima/blob/master/website/content/en/docs/usage/ssh.md>

### P2. Speed Up `den up` via Homebrew Env Flags, `MISE_JOBS`, and Parallel Non-Brew Phases

- **What it is:**
  1. `lib/phases/20-packages.sh` runs `brew tap` + `brew trust` sequentially, then `brew bundle --file="$brewfile" --no-upgrade` (with a full retry on failure) without setting Homebrew's speed/noise flags. Set `HOMEBREW_NO_AUTO_UPDATE=1` (once per `den up`, letting `den update` own updates), `HOMEBREW_NO_ENV_HINTS=1`, `HOMEBREW_NO_INSTALL_CLEANUP=1` (deferring cleanup to `den clean` / `burn --disk`), and `HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK=1` (opt-in or only in `guest-provision.sh` fresh builds). Note: modern Homebrew already sets `HOMEBREW_DOWNLOAD_CONCURRENCY=auto` (2x CPU cores) and Bootsnap on by default.
  2. In `lib/phases/42-mise.sh`, explicitly set `MISE_JOBS` (default in `mise` is `4`; on an 8-16 vCPU Mac/VM, bumping `jobs` to `nproc` speeds parallel downloads/unpacks of `go`, `node`, `pnpm`, `python`, `dotnet`, `opentofu`).
  3. In `lib/core.sh` (`den_run`), phases run strictly sequentially (`for ((i = 0; i < DEN_PHASE_COUNT; i++))`), even when independent. After `20-packages` finishes (so Homebrew's exclusive `FileLock` is never contested — see `Homebrew/brew#22297`), run independent phases concurrently in Bash 3.2 (`&` + per-phase temp status files + `wait`) grouped into dependency waves:
     - Wave 1 (serial, holds brew): `20-packages`, `22-appdir`, `28-sudo-touchid`
     - Wave 2 (parallel): `24-app-clis`, `26-macos-defaults`, `30-shell`, `32-git`, `34-ssh`, `40-agents`, `42-mise`, `44-browser`, `46-secrets`, `48-config-repos`
     - Wave 3 (parallel after Wave 2): `50-opencode-web`, `52-rex`, `54-rex-restore`, `56-harness`
     - Wave 4 (VM): `70-vm` -> (`72-vm-mcp`, `74-vm-backup`, `76-vm-harness` in parallel once `70-vm` finishes; note `70-vm`'s `guest-provision.sh` runs `den up --skip=secrets`, which inherits the same speedup on Linux).
  4. In `lib/phases/40-agents.sh` and `44-browser.sh`, skip `uv tool install --upgrade playwright` / `browser-use` when already installed unless `--upgrade` is requested (currently `44-browser.sh:75-83` runs `--upgrade` on every VM `den up`).
- **Documented / Measured Effect:**
  - Homebrew `HOMEBREW_DOWNLOAD_CONCURRENCY=auto` uses 2x CPU cores based on Homebrew benchmarks (`docs.brew.sh/Manpage`); `HOMEBREW_NO_AUTO_UPDATE`, `HOMEBREW_NO_INSTALL_CLEANUP`, and `HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK` skip git/API index refreshes, 30-day full cleanup sweeps, and reverse-dependency linkage scans.
  - `mise install --jobs` installs configured tool versions concurrently (`mise.jdx.dev`).
  - Total wall-clock reduction for `den up` is **`[UNMEASURED]`** (depends on cold vs warm cache and Mac/VM core count).
- **Effort:** `S` (Homebrew env vars + `MISE_JOBS` + `44-browser.sh` idempotency) / `M` (Wave-parallel `den_run` in Bash 3.2 with ordered UI output).
- **Risk:** Medium for parallel phases (must serialize `brew` calls because Homebrew's `FormulaInstaller#lock` locks recursive deps; `Homebrew/brew#22297` shows concurrent brew races fail; also `den_phase_status_write` currently uses one `$DEN_PHASE_STATUS_FILE`, which must become per-phase `$DEN_RUNTIME/status/$name`). Low for env flags (restrict `HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK=1` to `--no-upgrade` / fresh VM provision to avoid stale linkage on upgrades).
- **Citations:**
  - <https://docs.brew.sh/Manpage>
  - <https://docs.brew.sh/Versions>
  - <https://docs.brew.sh/Brew-Bundle-and-Brewfile>
  - <https://github.com/Homebrew/brew/pull/22297>
  - <https://mise.jdx.dev/cli/install.html>
  - <https://mise.jdx.dev/configuration/settings.html>

### P3. Enable SSH over `AF_VSOCK` in `vm/lima-dev.yaml`

- **What it is:**
  - `vm/lima-dev.yaml` uses Ubuntu 24.04 (`noble`, systemd 255). Lima >= 2.0 enables `.ssh.overVsock: true` by default on Linux `vz` VMs (`vz_driver_darwin.go`), **but** automatic `AF_VSOCK` port 22 binding requires `systemd >= 256` (Ubuntu 24.10+). On Ubuntu 24.04, Lima falls back to virtual networking / gRPC unless `ssh.socket` is configured to listen on `vsock::22` (documented by `@norio-nomura` in Lima PR #3979: `/etc/systemd/system/ssh.socket.d/vsock.conf` with `ListenStream=vsock::22`), or the base image moves to **Ubuntu 26.04 LTS** (which ships systemd >= 256 out of the box).
  - Additionally, testing `LIMA_SSH_PORT_FORWARDER=true` when `AF_VSOCK` is active switches Lima port forwarding onto vsock-backed SSH.
- **Documented / Measured Effect:**
  - Lima official port-forwarding benchmarks (M4 Max, macOS 26.0.1, Lima 2.0.0-alpha.2):
    - TCP localhost: **6.32 Gbit/s** (SSH w/ VSOCK) vs **5.37 Gbit/s** (GRPC) vs **4.06 Gbit/s** (SSH w/o VSOCK) -> **+17.7% over GRPC, +55.7% over non-vsock SSH**.
    - TCP Reverse localhost: **7.47 Gbit/s** (SSH w/ VSOCK) vs **7.11 Gbit/s** (GRPC) vs **3.84 Gbit/s** (SSH w/o VSOCK) -> **+94.5% over non-vsock SSH**.
  - Lima PR #3979 (M2 Pro, macOS 15.7): `iperf3` **3.57 Gbit/s** (SSH over `AF_VSOCK`) vs **2.98 Gbit/s** (gRPC) vs **2.34 Gbit/s** (SSH over gvisor).
- **Effort:** `S` (either add the `vsock.conf` drop-in in `vm/lima-dev.yaml` or bump image to Ubuntu 26.04 LTS once validated with `guest-provision.sh` and `bwrap`).
- **Risk:** Medium. On Ubuntu 24.04, PR #3979 notes `sshd` socket activation had upstream `AF_VSOCK` quirks (verify 24.04's `openssh-server` supports `vsock::22` before committing). Upgrading to 26.04 LTS also requires adopting the `bwrap-userns-restrict` fix (see S2). Note also: `LIMA_SSH_PORT_FORWARDER=true` drops UDP port forwarding (`lima-vm.io/docs/config/port/`).
- **Citations:**
  - <https://lima-vm.io/docs/config/port/>
  - <https://github.com/lima-vm/lima/pull/3979>
  - <https://github.com/lima-vm/lima/blob/v2.3.1/pkg/driver/vz/vz_driver_darwin.go>

### P4. Collapse `vm_guest_provision`, `heal`, and `sync_file` into Single-Shot Piped Commands

- **What it is:**
  - `vm/vm-up.sh` `sync_file` (lines 268-289) spawns up to 4 separate `limactl` invocations **per file** (`shell sha256sum`, `shell mkdir/chmod`, `limactl copy`, `shell chmod 600`) for two files, plus another `limactl shell` for `guest-heal.sh`.
  - Combine key sync + relay token sync + `guest-heal.sh` into **one** `tar` or `base64` stdin stream (matching `lib/phases/76-vm-harness.sh`'s `hashes`/`put` pattern) compared against a single cached local hash (`$STATE/synced.<name>.sha256` + remote hash verification returned on the same `guest-heal` call).
  - Similarly, in `lib/phases/70-vm.sh`, combine `vm_sync_keys`, `vm_sync_relay_token`, `vm_guest_provision`, `vm_browse_cli`, and `vm_user_bus` into fewer guest round-trips, and skip re-running `den up --skip=secrets` inside `guest-provision.sh` when `DEN_ROOT` + `Brewfile.linux` hashes match a guest stamp.
- **Documented / Measured Effect:**
  - Eliminates 6-8 `limactl` subprocess + SSH session setups per 5-minute heal and redundant `brew bundle` / `mise` runs on idempotent `den up --only=vm`. Exact seconds saved **`[UNMEASURED]`**.
- **Effort:** `S`.
- **Risk:** Low. Keep secret values on stdin (`umask 077`), never in argv, preserving `docs/den/CONTRACT.md` rule 5.
- **Citations:**
  - <https://github.com/lima-vm/lima/blob/master/website/content/en/docs/usage/ssh.md>

### P5. Replace `vm-up` Tunnel Kill-and-Restart (`exit 1`) with Direct Rex Supervision + `rex events`

- **What it is:**
  - Currently `vm/vm-up.sh` runs `rex -S vm forward new -R 127.0.0.1:19988:127.0.0.1:19988` in the foreground, and `watch_loop` polls `guest_relay_up` every 60s. When the tunnel breaks, `watch_loop` runs `kill -TERM "$$" && exit 1` so `launchd` waits `ThrottleInterval` (30s in `lib/vm.sh:184`) and restarts all of `vm-up.sh` (including `open_bridge`).
  - Use two documented Rex behaviors (`rex` CLI reference):
    1. `rex forward new` already reconnects automatically when the server connection drops and reclaims its block on restart from the same machine.
    2. Use `rex events -s "$TUNNEL_SID" --json` (or `rex wait`) to detect session/block closure immediately rather than killing the whole `launchd` agent, and run the tunnel in its own supervised child loop with `tunnel_reap` + backoff instead of tearing down `open_bridge` and hitting the 30s `launchd` throttle.
    3. Use a dedicated Rex session label (`den-tunnel`, parallel to `DEN_PAIR_SESSION=den-pair` in `lib/vm.sh:689`) instead of picking `head -n 1` of arbitrary user sessions (`vm-up.sh:510-512`), so closing/attaching a work session never disrupts the browse tunnel.
- **Documented / Measured Effect:**
  - Cuts tunnel recovery delay from 30-90s (up to 60s poll + 30s `ThrottleInterval`) to immediate event-driven reconnect; avoids restarting `open_bridge` SSH tail. Exact recovery latency **`[UNMEASURED]`**.
- **Effort:** `M`.
- **Risk:** Low. Keep `tunnel_reap` (`rex forward close -s den-tunnel --orphaned`) before each re-bind.
- **Citations:**
  - <https://www.superlogical.com/rex/docs/reference/cli>
  - <https://www.superlogical.com/rex/docs/automate/shell-scripting>
  - <https://www.superlogical.com/rex/docs/reference/events>

### P6. Enable ASIF Disk Image Format on macOS 26+ (`vmOpts.vz.diskImageFormat: asif`) and Guest `fstrim`

- **What it is:**
  - Lima PR #4327 (`Support ASIF as diffdisk`, merged Dec 2025, present in Lima 2.0.3+) adds `vmOpts.vz.diskImageFormat: asif` for macOS 26+ (`vz_driver_darwin.go`). Lima defaults `diskImageFormat` to `raw` for Linux guests and `asif` only for macOS guests. Apple Sparse Image Format (`ASIF`) is Apple Virtualization's native sparse container format (`diskutil image create ... --format ASIF`), enabling fast sparse allocation/cloning alongside `cp -c` in `vm/vm-backup.sh`.
  - Pair with `fstrim -av` (or `fstrim.timer`) inside the guest so deleted Docker layers/caches actually punch holes back to macOS APFS instead of leaving host disk bloat.
- **Documented / Measured Effect:**
  - Lima PR #4327 shows 100 GiB ASIF creation/sparse conversion at ~932 MB/s; Linux guest IOPS/latency delta vs `raw` on APFS and `fstrim` reclaim rate are **`[UNMEASURED]`**.
- **Effort:** `S` (set `vmOpts.vz.diskImageFormat: asif` gated on macOS >= 26 in `lib/phases/70-vm.sh` / `lima-dev.yaml` + test `vm-backup.sh` `cp -c` compatibility).
- **Risk:** Medium. `asif` requires macOS 26+, cannot convert back to `raw` (`PR #4327`), and `vm/vm-backup.sh` restore/size checks must be verified with ASIF files.
- **Citations:**
  - <https://github.com/lima-vm/lima/pull/4327>
  - <https://github.com/lima-vm/lima/blob/v2.3.1/pkg/driver/vz/vz_driver_darwin.go>
  - <https://lima-vm.io/docs/config/mount/>

### P7. Mitigate VZ Non-Reclaimable RAM (`lima#4220`) via Idle Memory Policy + `zram` Tuning

- **What it is:**
  - `lib/vm.sh:26-28` documents a measured limitation: Apple Virtualization (`vz`) does not shrink host RSS after guest `drop_caches`. Lima issue #4220 (`Support memory ballooning in VMs`, still open as of Dec 2026) confirms that while Lima registers `VirtioTraditionalMemoryBalloonDeviceConfiguration`, it has no dynamic balloon target controller yet.
  - Mitigation inside the guest (`vm/guest-provision.sh`):
    1. Tune `vm.swappiness=100` (with `zram` `zstd`, already active at `ram / 2`) and `vm.page-cluster=0` (`zram` has no seek penalty, so single-page swap-in cuts latency).
    2. Add `systemd` `MemoryHigh=` guardrails on `docker.service` and `claude-rc.service` / agent scopes so runaway builds hit guest cgroup reclaim (and `zram`) before faulting untouched physical guest pages that VZ never returns to macOS.
- **Documented / Measured Effect:**
  - `lima#4220` confirms dynamic VZ balloon reclaim is unimplemented upstream; bounding guest working-set expansion keeps Mac host RSS from pinning at `VM_MEM_GB`. Exact Mac RSS savings **`[UNMEASURED]`**.
- **Effort:** `S`.
- **Risk:** Low. Set `MemoryHigh=` generously (e.g., 75-85% of `VM_MEM_GB`) so builds are throttled rather than killed.
- **Citations:**
  - <https://github.com/lima-vm/lima/issues/4220>

### P8. Keep `rex.socket` On-Demand Activation Clean & Bound Guest `journald` Disk Usage

- **What it is:**
  - `vm/guest-heal.sh:66` starts `rex.socket` on demand, and `vm/guest-provision.sh:333` filters Rex `INFO` lines out of syslog. Ensure `rex.service` is **not** enabled independently (`systemctl --user disable rex.service` while `rex.socket` stays enabled) so an idle boot consumes zero Rex RAM until first connect (`rex/docs/linux/shared-server` notes socket activation starts `rex.service` only on first socket open).
  - Also pre-set `SystemMaxUse=200M` in `/etc/systemd/journald.conf.d/den.conf` so Rex/Docker logs stay bounded between `burn --disk` runs.
- **Documented / Measured Effect:**
  - `vm/guest-provision.sh:335` measured Rex `INFO` logs hitting **4.4 GB in a week** (98% of syslog). Capping `journald` bounds the remaining journal copy cleanly; idle boot RAM saved is **`[UNMEASURED]`**.
- **Effort:** `S`.
- **Risk:** Low.
- **Citations:**
  - <https://www.superlogical.com/rex/docs/linux/shared-server>
  - <https://www.superlogical.com/rex/docs/linux/installation>

---

## 2. Security (Host↔VM Boundary, Secret Exposure, and Agent Containment)

Ranked highest to lowest expected impact.

### S1. Stop Exporting All API Keys into Every Agent Process (`LoadCredential=` / Scoped Secret Delivery)

- **What it is:**
  - Today `vm/vm-up.sh` copies `~/.config/zsh/.api-keys.zsh` (mode 600) into the VM, and interactive shells source it (`lib/phases/46-secrets.sh`, `30-shell.sh`). Every agent (`claude`, `opencode`, `cortex`) and every untrusted child script or `npm`/`pip` postinstall hook started from that shell inherits **every API key in `env`** (`/proc/<pid>/environ` is readable by any same-UID process).
  - Improvements:
    1. **For systemd services (`obsidian-sync`, `claude-rc`, `opencode` web, `harness-serve`)**: pass secrets via `systemd` `LoadCredential=` / `LoadCredentialEncrypted=` (`$CREDENTIALS_DIRECTORY`), which mounts them in non-swappable `ramfs` visible only to that unit and **not** inherited down `env` (`systemd.io/CREDENTIALS/`).
    2. **For CLI tools / agents in shells**: replace global `export ...` in `.api-keys.zsh` with per-tool wrappers (injecting only the single key that CLI needs, or holding keys in a `memfd_create(2)` / mode-600 secret store read on demand) — or route LLM traffic through a local credential-injecting HTTP proxy on `127.0.0.1` so untrusted agent child processes never hold raw upstream API keys in `env`.
- **Documented / Measured Effect:**
  - `systemd` credentials keep secrets out of `environ` (no child-process inheritance, `ramfs`-backed, 1 MiB limit, optional host-key encryption via `systemd-creds`).
  - `memfd_create(2)` holds secrets in anonymous RAM with zero disk footprint and automatic release on fd close.
- **Effort:** `M` (per-service `LoadCredential=` + per-CLI wrappers) to `L` (local credential-injecting HTTP proxy for LLM APIs).
- **Risk:** Medium. Some tools expect env vars directly; per-agent wrappers handle this transparently, though child `bash` tools spawned by an agent still inherit that agent's single key unless a local proxy injects headers.
- **Citations:**
  - <https://systemd.io/CREDENTIALS/>
  - <https://man7.org/linux/man-pages/man2/memfd_create.2.html>

### S2. Remove `flags=(unconfined)` from `/etc/apparmor.d/bwrap` (`lib/phases/76-vm-harness.sh`)

- **What it is:**
  - `lib/phases/76-vm-harness.sh:50-65` writes `/etc/apparmor.d/bwrap` with `profile bwrap /usr/bin/bwrap flags=(unconfined) { userns, ... }`.
  - Two documented issues:
    1. **Security bypass:** As Ubuntu Launchpad and Esokia's security analysis note, `flags=(unconfined)` removes MAC confinement from `bwrap` and lets **any** local process use `/usr/bin/bwrap` to spawn a new user namespace with full capabilities inside it — defeating `kernel.apparmor_restrict_unprivileged_userns=1` (Canonical notes 44% of kernel/container exploits in a Google study relied on unprivileged `userns`).
    2. **Forward incompatibility (Ubuntu 26.04):** `anthropics/claude-code#87680` documents that Ubuntu 26.04 ships `/etc/apparmor.d/bwrap-userns-restrict`, which already declares `/usr/bin/bwrap` and transitions children into `unpriv_bwrap` (denying capabilities so nested `userns` / `apply-seccomp` fails, and refusing duplicate profile declarations).
  - Replace `flags=(unconfined)` with a **confined `bwrap` profile** that transitions children to a restricted child profile (and align with Ubuntu 26.04's `local/unpriv_bwrap` hook before upgrading the VM base image).
- **Documented / Measured Effect:**
  - Prevents arbitrary local processes from bypassing `apparmor_restrict_unprivileged_userns=1` via `bwrap`, and prevents Bash sandbox outages if `lima-dev.yaml` moves to Ubuntu 26.04.
- **Effort:** `S`.
- **Risk:** Medium. If the child profile strips `CAP_SYS_ADMIN`, Claude Code's `apply-seccomp` nested `userns` fails (`claude-code#87680`); test `bwrap --ro-bind ...` AND Claude's sandboxed Bash tool together.
- **Citations:**
  - <https://github.com/anthropics/claude-code/issues/87680>
  - <https://labs.esokia.com/post/sandboxing-claude-code-cli-linux-bubblewrap/>
  - <https://dev.to/gabrielanhaia/ubuntu-2404-restricts-user-namespaces-thats-why-your-agents-sandbox-wont-start-5abm>

### S3. Network Egress Allowlisting for Untrusted Agents (`bwrap --unshare-net` + `socat` Proxy / `nftables` `meta skuid`)

- **What it is:**
  - `docs/den/JAILBREAK.md` closes Mac loopback (`hostLoopback: false`), and `vm/lima-dev.yaml` already installs `bubblewrap` and `socat`, **but** inside the VM any agent or `npm`/`pip` dependency has unrestricted outbound internet access (arbitrary exfiltration of repo code, `.api-keys.zsh`, or `obsidian` notes).
  - Two layered options:
    1. **Anthropic `sandbox-runtime` (`srt`) pattern**: run agent tool calls / MCP servers inside `bwrap --unshare-net` (empty network namespace) with HTTP + SOCKS5 filtering proxies bridged into the sandbox over bind-mounted Unix domain sockets via `socat`, enforcing a domain allowlist (`github.com`, `api.anthropic.com`, `registry.npmjs.org`, `pypi.org`) with zero root privileges per run.
    2. **OS-level `nftables` `meta skuid`**: run untrusted agent workloads under a dedicated non-sudo UID so `nftables` `output` chain rules matching `meta skuid <uid>` restrict outbound TCP/UDP only to the proxy/DNS set (note: `guest-provision.sh` grants `NOPASSWD:ALL` to the main user, so UID separation is required for `nftables` to hold against root-capable agents).
- **Documented / Measured Effect:**
  - `anthropic-experimental/sandbox-runtime` enforces both filesystem (`denyRead`/`allowWrite`) and domain-allowlisted network isolation at the OS level without containers.
- **Effort:** `M` (`srt` / `bwrap`+`socat` wrapper for MCPs and agent tool shells) to `L` (non-sudo agent UID + `nftables` `meta skuid`).
- **Risk:** Medium. Domain allowlists can block newly added dev endpoints unless easily configurable.
- **Citations:**
  - <https://github.com/anthropics/sandbox-runtime>
  - <https://wiki.nftables.org/wiki-nftables/index.php/Matching_packet_metainformation>

### S4. Deploy Rex `device-policy.jsonc` on Mac and Guest (`allow_remote_access: false`, `websocket_origins: []`)

- **What it is:**
  - Rex supports a root-owned, fail-closed `device-policy.jsonc` at `/Library/Application Support/rex/device-policy.jsonc` (macOS) and `/etc/rex/device-policy.jsonc` (Linux). Rex ignores user-writable files or symlinks and **disables all remote features if tampered with**.
  - Set `"allow_remote_access": false` (disables Tailscale, `tailnet://`, plain TCP listeners, `--allow-anonymous`, and pairing) and `"websocket_origins": []` (blocks browser WebSocket connections). `ssh://lima-agent` still works because it connects over SSH to the local Unix socket.
- **Documented / Measured Effect:**
  - Hard-locks Rex to local Unix socket only (`rex/docs/server/device-policy`); fail-closed semantics disable all network listeners on tampering or misconfiguration.
- **Effort:** `S` (install root-owned `0644` `/etc/rex/device-policy.jsonc` in `vm/guest-provision.sh`, verify with `rex server device-policy`).
- **Risk:** Low. Verify that `den pair` (`rex -S vm forward new -L`) is unaffected by `allow_remote_access: false` (or use `"allow_tailscale": false, "allow_anonymous": false, "allow_pairing": false, "websocket_origins": []` if `allow_remote_access` gates forwards — **`[UNMEASURED]`** / untested).
- **Citations:**
  - <https://www.superlogical.com/rex/docs/server/device-policy>
  - <https://www.superlogical.com/rex/docs/linux/remote-access>

### S5. Harden Rex Session Resume Rules + `obsidian-sync` / `claude-rc` Process Boundaries

- **What it is:**
  1. **Rex Resume Rules (`~/.config/rex/init.lua`)**: `54-rex-restore.sh` installs `rex-agent-restore`. Add explicit trust guardrails (`rex/docs/features/session-restore`):
     ```lua
     rex.set("resume.trust.claude.dir", "~/code")
     rex.set("resume.trust.claude.flags.--dangerously-skip-permissions", "drop")
     ```
     so a Claude session started with `--dangerously-skip-permissions` never silently resumes unprotected across restarts.
  2. **Landlock / `systemd` confinement on `obsidian-sync.service` and MCP servers**: restrict `obsidian-sync.service` (`ReadWritePaths=%h/Developer/obsidian %h/.config/obsidian`, `NoNewPrivileges=yes`, or a Landlock wrapper enforcing filesystem + TCP port rules) so a compromised npm dependency in `obsidian-headless` cannot read `~/.ssh` or `.api-keys.zsh`.
- **Documented / Measured Effect:**
  - Stops `--dangerously-skip-permissions` persistence across Rex restarts (`rex/docs/features/session-restore`); enforces kernel-level filesystem/TCP least privilege via Landlock (`docs.kernel.org/userspace-api/landlock.html`).
- **Effort:** `S`.
- **Risk:** Low. Test `systemd --user` directives under Ubuntu 24.04 (`ProtectSystem=strict` needs mount namespaces; unprivileged `Landlock` needs only `PR_SET_NO_NEW_PRIVS` and works without `userns`).
- **Citations:**
  - <https://www.superlogical.com/rex/docs/features/session-restore>
  - <https://www.superlogical.com/rex/docs/customize/resume-rules>
  - <https://docs.kernel.org/userspace-api/landlock.html>

### S6. Close Remaining `JAILBREAK.md` Optional Edges (`B1`/`B2`/`B4`, `U3`, and `argv` Secrets)

- **What it is:**
  1. **`browse` relay (`B1`, `B2`, `B4` in `JAILBREAK.md:191-196`)**: Ensure `vm/vm-up.sh` `ensure_relay` launches `browse serve` with `OPENCODE_BROWSER_ALLOW_*` unset, verify in `den doctor` that `127.0.0.1:19988` is not bound on `0.0.0.0`, and point `browse` download/upload root to an empty sandbox directory (`B4`).
  2. **Test and persist `pf` rule for Screen Sharing (`U3`, `JAILBREAK.md:93-119`)**: Verify `com.apple/*` in `/etc/pf.conf` and test `nc -z -w 2 127.0.0.1 5900` on the Mac.
  3. **Close `52-rex.sh` / `vm/mcp-register.sh` `argv` leak (`CONTRACT.md` rule 5)**: write the `superlogical` MCP entry directly to `~/.claude.json` via `jq` (`umask 077`, mode 600) instead of passing the gated URL on `claude mcp add` `argv` — zero `ps` exposure on Mac or VM.
- **Documented / Measured Effect:**
  - Eliminates the 1-second `ps` exposure of the gated Superlogical MCP URL on Mac and VM and closes `JAILBREAK.md` `B1`/`B2`/`B4` gaps.
- **Effort:** `S`.
- **Risk:** Low (validate with `claude mcp get superlogical` after `jq` write).
- **Citations:**
  - `docs/den/JAILBREAK.md`
  - `docs/den/CONTRACT.md`

### S7. Enable Post-Quantum SSH Key Exchange (`mlkem768x25519-sha256`) for `lima-agent`

- **What it is:**
  - Rex's Post-Quantum docs (`rex/docs/security/post-quantum`, verified on macOS 27.2.1) note that Apple's `/usr/bin/ssh` reads `/etc/ssh/crypto.conf`, which prioritizes classical `ecdh-sha2-nistp256` ahead of post-quantum KEX even when the server supports `mlkem768x25519-sha256`.
  - Check `ssh -v lima-agent true 2>&1 | grep 'kex: algorithm'` and prefer `sntrup761x25519-sha512@openssh.com` / `mlkem768x25519-sha256` via Homebrew OpenSSH 10+ or explicit `KexAlgorithms` in `~/.ssh/config` for `Host lima-*` (matching what guest `sshd` supports).
- **Documented / Measured Effect:**
  - Protects `ssh://lima-agent` (Rex sessions, `open_bridge`, VS Code Remote-SSH) against harvest-now-decrypt-later attacks (`rex/docs/security/post-quantum`).
- **Effort:** `S`.
- **Risk:** Low. Query `ssh -Q kex` on both host and guest before pinning `KexAlgorithms` so connections never fail on older OpenSSH.
- **Citations:**
  - <https://www.superlogical.com/rex/docs/security/post-quantum>
  - <https://man7.org/linux/man-pages/man5/ssh_config.5.html>

---

## 3. User Experience (Visibility, Ergonomics, and Rex-Native Workflows)

Ranked highest to lowest expected impact.

### U1. Emit Rex `OSC 7501` (Program Status Protocol) from `den`, `tofu`, and Agent Wrappers

- **What it is:**
  - Rex renders `OSC 7501` (`ESC ] 7501 ; ... ST`) states in unfocused tab headers (spinners for `working`, badges for `blocked` with `kind=permission|question|auth`, and persistent `done`/`error` indicators in the session picker).
  - Add a tiny helper in `lib/ui.sh` (active only when `[ -n "${REX_BLOCK:-}" ]` or `TERM=xterm-rex` and stdout is a TTY) emitting:
    - `state=working:app=den:id=<phase>:msg=<base64>` per `den up` phase
    - `state=blocked:kind=auth:app=den:msg=<base64>` during `sudo`, `1Password`, `gh auth login`, or `ob login` prompts in preflight
    - `state=done` / `state=error` on completion.
  - Wrap `tofu`/`terraform` and agent hooks (`terminal.program_status_changed`) so background tabs notify immediately when waiting for approval or finished.
- **Documented / Measured Effect:**
  - Zero-overhead escape sequence (<= 4096 bytes, safely ignored by terminals that do not implement OSC 7501) turning background tabs into live state indicators (`rex/docs/build/program-status`).
- **Effort:** `S`.
- **Risk:** Low. Base64-encode `msg` with no control characters (`tr -d '\n'`).
- **Citations:**
  - <https://www.superlogical.com/rex/docs/build/program-status>
  - <https://www.superlogical.com/rex/docs/automate/lua-events>

### U2. Replace `open_bridge` SSH `tail` with a Rex Custom Action or Multiplexed `ControlMaster`

- **What it is:**
  - Today `vm/vm-up.sh:376-400` maintains a dedicated `ssh` session solely to `tail -c +$((off+1)) -F ~/.local/state/vm-open/requests` and launch `code --folder-uri ...` on the Mac.
  - Either reuse P1's SSH `ControlMaster` socket (zero extra TCP/SSH connection, still works when Rex.app is closed) or add a Rex custom action (`rex.action("open_in_vscode", ...)` in Mac `~/.config/rex/init.lua` calling `rex.exec{"code", "--folder-uri", ...}`) invoked via `rex do`.
- **Documented / Measured Effect:**
  - Removes the standalone `ssh tail -F` process (Rex action) or collapses its connection onto the shared `ControlMaster` socket (`[UNMEASURED]` latency difference).
- **Effort:** `S` (`ControlMaster`) to `M` (Rex action).
- **Risk:** Medium for pure Rex action (must preserve `JAILBREAK.md` K2 absolute-path check + 5/min rate limit, and note UI actions require Rex.app running).
- **Citations:**
  - <https://www.superlogical.com/rex/docs/customize/actions>
  - <https://www.superlogical.com/rex/docs/automate/lua-scripts>

### U3. Rex `init.lua` Productivity Actions (`rex.ui.pick`, `rex.exec.session`) & Auto-Labeling (`terminal.pwd_changed`, `terminal.ports_changed`)

- **What it is:**
  - Ship a `chezmoi`-managed `~/.config/rex/den.lua` (loaded via `require("den")` from `init.lua`) using verified Rex Lua APIs:
    1. **Auto-label panes by directory** via `rex.on("terminal.pwd_changed", ...)` (`rex/docs/automate/lua-events`).
    2. **Command-palette VM actions** via `rex.action` + `rex.ui.pick` + `rex.exec.session`: one-keystroke menu for `den vm status`, `burn -n` / `burn`, `den pair` / `den pair --stop`, and `den doctor` inside `Cmd-Shift-P`.
    3. **Port range hints**: subscribe to `terminal.ports_changed` (`rex/docs/reference/events`) to warn when a VM process binds outside `1024-9999` (ports not mirrored by `lima-dev.yaml`).
    4. **Enable `--session-naming` in `lib/phases/52-rex.sh`**: `rex skill setup --session-naming` (`rex/docs/automate/agent-skill`) tells agents to name sessions after their task.
- **Documented / Measured Effect:**
  - Eliminates manual tab naming and blind port-range debugging (`1024-9999` vs `49374`/`30000+`) using built-in Rex events (`rex/docs/reference/events`).
- **Effort:** `S`.
- **Risk:** Low.
- **Citations:**
  - <https://www.superlogical.com/rex/docs/customize/config>
  - <https://www.superlogical.com/rex/docs/customize/custom-ui>
  - <https://www.superlogical.com/rex/docs/automate/lua-events>
  - <https://www.superlogical.com/rex/docs/automate/agent-skill>
  - <https://www.superlogical.com/rex/docs/reference/events>

### U4. `den` CLI Speed & Diagnostic Visibility (`--display-times`, `den doctor` JSON Reuse, `limactl watch`)

- **What it is:**
  - Pass `--display-times` (or `HOMEBREW_DISPLAY_INSTALL_TIMES=1`) in `20-packages.sh` when `DEN_UI` is interactive so slow `Brewfile` items are immediately visible.
  - Deduplicate `limactl list` calls in `den_doctor_vm` (`den_vm_status` + `den_vm_json`, `lib/vm.sh:871,890`) by fetching `den_vm_json` once and extracting both `status` and `sshLocalPort`.
  - In `lib/vm.sh:325-335` (`den_vm_up`), replace the `sleep 2` x 23 polling loop with `limactl watch --json "$VM"` (stop as soon as `status == Running`).
- **Documented / Measured Effect:**
  - Surfaces exact `Brewfile` bottlenecks natively (`docs.brew.sh/Manpage`); removes up to 2s polling jitter on `den vm up` and redundant `limactl list` forks in `den doctor`. Exact time saved **`[UNMEASURED]`**.
- **Effort:** `S`.
- **Risk:** Low.
- **Citations:**
  - <https://docs.brew.sh/Manpage>
  - <https://lima-vm.io/docs/reference/limactl_watch/>

---

## Register of Unsourced / Unmeasured Claims

Every item below has **no published benchmark** in the cited upstream docs and must be measured locally on your Mac + Lima VM:

1. **P1 (`ControlMaster` + `limactl watch` savings in `vm-up.sh`)**: Exact CPU wakeups/sec and per-command SSH latency reduction (cold `limactl shell` vs warm `ControlMaster` socket) on Apple Silicon + Lima 2.3.x.
2. **P2 (`den up` wall-clock speedup)**: Combined savings from `HOMEBREW_NO_AUTO_UPDATE=1`, `HOMEBREW_NO_INSTALL_CLEANUP=1`, `HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK=1`, `MISE_JOBS`, and Wave-parallel phases on warm vs cold runs.
3. **P4 (Single-shot `heal` and `guest-provision` collapse)**: Exact seconds saved across `vm_sync_keys` + `vm_sync_relay_token` + `guest-heal.sh`.
4. **P5 (`rex events` tunnel recovery latency)**: Real reconnect timing vs `launchd` `ThrottleInterval=30` restart.
5. **P6 (`ASIF` disk I/O & `fstrim` reclaim on Linux VMs)**: Lima PR #4327 measures disk creation (~932 MB/s), not Linux guest `ext4` IOPS/latency or `vm-backup.sh` `cp -c` behavior with ASIF on macOS 26+.
6. **P7 (`MemoryHigh=` impact on Mac VZ RSS)**: How much Mac host RSS stays unallocated under `MemoryHigh=` + `zram` `swappiness=100` during real `go`/`node`/`docker` builds.
7. **P8 (`rex.socket` idle RAM saving)**: Exact memory footprint saved on boot before first Rex client attaches.
8. **S4 (`allow_remote_access: false` vs `rex forward`)**: Whether Rex's `allow_remote_access: false` policy affects `rex -S vm forward new` over SSH/Unix socket (docs explicitly name Tailscale, plain TCP, and pairing; behavior with `forward` must be tested once).
9. **U2 (`rex.action` vs SSH `ControlMaster` for `open_bridge`)**: End-to-end latency difference for `code .` from inside a VM tab.
10. **U4 (`den doctor` + `den vm up` polling removal)**: Milliseconds/seconds saved on `den doctor` and `den vm up`.
