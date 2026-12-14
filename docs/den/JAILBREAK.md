# den: how the VM can reach the Mac

The agents in the VM are not trusted. This file lists every way the VM can
reach the Mac, and what we do about each one. Some ways we close. Some we keep
on purpose, because den needs them, and we make those safe.

**Rule:** assume a process in the VM is root. The guest user has passwordless
sudo, so any agent can become root. A fix that root in the guest can undo is
not a fix.

Draft, updated 2026-11-20. Every fact below was checked from inside the VM unless it
says **not checked**.

```mermaid
flowchart LR
  VM[VM: assume root]
  VM -->|close| L[Mac loopback services]
  VM -->|close, services stay on| S[Mac SSH and Screen Sharing]
  VM -->|close| P[port squatting]
  VM -->|keep, accepted risk D5| B[your browser]
  VM -->|keep, accepted risk D1| V[VS Code window]
  VM -->|keep, accepted risk D2| G[git push to repos the Mac runs]
  VM -->|keep, safe today| C[code . and key copy]
```

## Where we stand

**OK** means closed, accepted on purpose, or the VM cannot reach it. **NOK** means open and not hardened.

| Path | OK? | Why | Next |
| --- | --- | --- | --- |
| Mac loopback (U1) | **OK** | Lima refuses `host.lima.internal`; six ports tested, all refused | done |
| Mac SSH (U2) | **OK** | the VM has no route to the Mac's LAN address, and no key | keys-only, defence in depth |
| Mac Screen Sharing and ARD (U3) | **OK** | same: no LAN route from the VM | `pf` rule, defence in depth |
| Unknown Mac ports (U4) | **OK** | no LAN route from the VM | `lsof` to see what they are |
| git push to repos the Mac runs (U5) | **OK** | accepted risk D2 | none |
| Port squatting (U7) | **OK** | only 1024-9999 mirrors, and 19988 never does | run the port test on the Mac |
| `code .` and key copy (K2, K5) | **OK** | one checked path, one-way copy | none |
| Mac reads VM output (K6) | **OK** | no `eval` of guest output | none |
| VS Code window (K1) | **OK** | accepted risk D1, proven live | none |
| Browser (K3) | **OK** | accepted risk D5: the VM drives your logged-in Edge, on purpose | none |
| Vault notes (U6) | **OK** | accepted risk D4: a VM note reaches the Mac, by design like git push | none |
| Rex terminal output (K4) | **OK** | accepted risk D3: confirmed, a VM program wrote the Mac clipboard | none |
| Lima guest agent (K7) | **OK** | the Mac dials the guest; the guest can only make the Mac bind `127.0.0.1` ports 1024-9999. Residual: a guest can crash the host agent | none |
| SSH over vsock (bridge 1) | **OK** | transport only: the Mac's host agent dials guest `vsock::22` (same `sshd`, same auth, host→guest direction unchanged) | none |

No NOK: every path is closed, unreachable from the VM, or accepted with its reason written down.

## Optional checks on the Mac

Nothing here is required: the accepted paths are decisions (D3, D4, D5), not open work. Each line below is defence in depth, and only matters if you change one of those decisions.

- **SSH (U2):** keys only. In `/etc/ssh/sshd_config.d/100-den.conf`, set `PasswordAuthentication no` and `KbdInteractiveAuthentication no`, then `sudo launchctl kickstart -k system/com.openssh.sshd`. Test from another machine: `publickey` only.
- **Screen Sharing (U3):** the `pf` rule below blocks the Mac-to-itself path. It is **not verified**: a Lima issue reports "macOS pf skips lo0".
- **Unknown ports (U4):** `sudo lsof -nP -iTCP -sTCP:LISTEN` names them. The VM cannot reach them today, by network.
- **Vault (U6):** D4 accepts VM notes reaching the Mac. The one thing that would make it code execution is a Mac plugin that runs code from note content (Dataview JS, Templater scripts). Check that only if you add one.
- **Rex (K4):** D3 accepts clipboard write. If Rex.app ever ships a switch for it, turn it off.
- **Ports (U7):** the config is in place and tested. Still manual: in the VM, `python3 -m http.server 50000`, then on the Mac `curl localhost:50000` must fail, and the same on 8000 must work.

## Paths we close

### Mac loopback (U1)

**What:** the VM's gateway, `host.lima.internal` (`192.168.5.2`), leads to the Mac's `127.0.0.1`. So every Mac service that listens only on localhost is open to the VM. "Bind it to `127.0.0.1`" does not protect it.

**Proof:** from the VM, `192.168.5.2:55126` answers with the VM's own sshd. Lima publishes that port only on the Mac's loopback. Lima's docs say the same [4].

**Fix:** `networkOpts.hostLoopback: false` in `vm/lima-dev.yaml` (Lima 2.3 or later, `vz` only; the VM runs 2.3.0) [4][5]. Lima's gateway then refuses the connection, and root in the guest cannot change that. DNS and SSH still work, and the VM uses no proxy on the Mac's loopback. The vm phase sets it on a stopped VM, and warns on a running one.

We did not use a firewall in the guest, because root in the guest can delete the rule.

**Test:** `den doctor` connects from the guest to the VM's own SSH port on the Mac loopback. It must fail. Verified on the Mac 2026-11-20.

**Limit, corrected 2026-11-20:** I expected the VM to reach Mac services that listen on every interface through the Mac's LAN address. It cannot: from the VM, the Mac's LAN address refuses every port (tested 22, 5900, 3283 and 445 on the Mac, and 80 and 443 on the LAN gateway), while internet egress works. Lima's user-mode network does not route the guest to the host's LAN. So U2, U3 and U4 are not reachable from the VM today, but that is the network, not a control we own. A change of network mode would reopen them.

### Mac SSH and Screen Sharing (U2, U3)

**What:** Remote Login is on, with password login allowed. Screen Sharing (5900) and Remote Desktop (3283) answer too. An agent can guess your password, and with Screen Sharing it gets your whole screen.

**Proof (2026-11-19, before the loopback fix):** a port scan from the VM. Port 22 listed `password` as a login method, and port 5900 answered with a VNC banner. Those ports were reached through the Mac's loopback, which U1 now refuses. Over the Mac's LAN address the VM gets no answer at all (tested 2026-11-20), so the only path the VM had is closed.

**Why a Mac firewall cannot just block "the VM":** Lima's network is not a real network. A Lima process on the Mac opens each connection for the VM. So the Mac sees the connection come from itself, not from a VM address. A guest firewall does not count, because root in the guest deletes it.

**SSH fix: keep it on, keys only.** The VM has no key to the Mac (in the guest, `ssh-add -l` shows none, and `~/.ssh` holds only `authorized_keys` and `known_hosts`). Turn off password login, and the VM has nothing to try. You keep SSH with your key from other machines. On the Mac, in `/etc/ssh/sshd_config.d/100-den.conf`:

```
PasswordAuthentication no
KbdInteractiveAuthentication no
```

**SSH test:** from another machine on the LAN, `ssh -o BatchMode=yes -o PreferredAuthentications=none <mac-lan-ip>` lists `publickey` only. The VM cannot run this test: it has no route to the LAN.

**Screen Sharing fix: keep it on, block the Mac-to-itself path with `pf`. Not verified yet.** A real remote viewer connects through Wi-Fi or Ethernet. The VM's connection is the Mac connecting to itself, so it goes through the loopback interface (`lo0`). A `pf` rule on `lo0` blocks only that path. Two unknowns: a Lima issue reports "macOS pf skips lo0", and Jamf may manage `pf`. The test below settles the first one.

The rule, in `/etc/pf.anchors/den` on the Mac:

```
# den: the VM reaches Screen Sharing and ARD as the Mac connecting to itself.
# Real viewers arrive on en0, not lo0, so they keep working.
block return in quick on lo0 proto { tcp udp } to any port { 5900 3283 }
```

Load it into Apple's existing anchor, so `/etc/pf.conf` stays untouched (that `com.apple/*` exists in your `/etc/pf.conf` is **not verified**; check with `grep com.apple /etc/pf.conf`):

```sh
sudo pfctl -a com.apple/250.den -f /etc/pf.anchors/den
sudo pfctl -E                                   # enable pf; prints a token
sudo pfctl -a com.apple/250.den -s rules        # shows the rule
```

Undo: `sudo pfctl -a com.apple/250.den -F all`.

**Screen Sharing test:** the VM cannot run it, because it cannot reach the LAN. Use a second machine, or the Mac itself with `nc -z 127.0.0.1 5900` (that is the address the VM would use if the path existed).

1. Load the rule.
2. From a second machine on the LAN, Screen Sharing still works.
3. On the Mac, `nc -z -w 2 127.0.0.1 5900` now fails, and so does the same on 3283.
4. The rule does nothing if `pfctl -s rules` shows no `lo0` block. Send me that output.

**Not done yet:** the rule does not survive a reboot. If the test passes, add a LaunchDaemon that loads it at boot, and a `den doctor` check.

### Unknown Mac ports (U4)

**What:** 10 more open ports: 88, 44087, 49223, 49225, 49227, 49236, 49267, 49374, 53137 and 55127. Two of them answer HTTP. I do not know what they are.

**Fix:** the loopback fix closes the ones on localhost, and the VM has no route to the Mac's LAN address, so it cannot reach the others either (tested 2026-11-20). `lsof` still tells you what they are, and whether any is worth turning off for other reasons.

### git push to repos the Mac runs (U5)

**What:** the Mac pulls and runs four repos: this one (`den update`), `.claude`, `opencode_config`, and `alex-skills` (skills hold scripts and hooks). If the VM can push to them, its code runs on the Mac at the next pull. This is the easiest escape, because it needs no bug.

**Proof:** on 2026-11-19 the active login had `pull` only on `mac-bootstrap` and `alex-skills`, and could not see `.claude` or `opencode_config`. On 2026-11-20 the owner signed the VM in to `acastro2` again (to push this work), so the VM can push to all four today.

**Decision D2: accepted.** The VM is a dev box and keeps git push on every repo, these four included. A push to them can run on the Mac at the next pull, the same as the VS Code path. Reopen it if the VM runs code you did not write or review.

### Port squatting (U7)

**What:** by default, Lima copies every port the VM listens on to the Mac's `127.0.0.1`. We want that for dev servers: start one in the VM, open `localhost:3000` on the Mac. The side effect: if the VM listens on a port **before** a Mac program needs it, the Mac program's traffic goes to the VM. The typical case is a Mac CLI login that waits for its browser redirect on `localhost:<random port>`. A Mac service that is already listening is safe, because Lima cannot take its port. **Not tested.**

**Fix:** mirror only ports 1024-9999. Most CLI logins pick a random port from the macOS ephemeral range, 49152-65535, so the VM can never sit on those. In `vm/lima-dev.yaml`, three rules in this order (Lima checks them top to bottom and uses the first match):

1. ignore 19988 (the relay, see the browser section),
2. mirror 1024-9999,
3. ignore everything else (otherwise Lima's built-in last rule mirrors all ports).

The vm phase sets this on a stopped VM, and warns on a running one.

**Limit:** a Mac program that waits on a **fixed** port in 1024-9999 can still be caught. Which of your Mac CLIs do that is **not checked**.

**Test:** `tests/vm.bats` checks the three rules and their order, and passes on the Mac (2026-11-20). Still manual: on the Mac: start `python3 -m http.server 50000` in the VM; `curl localhost:50000` on the Mac must fail, and the same on port 8000 must work.

### Vault notes (U6)

**What:** Obsidian Sync runs in the VM on the vault `Alex`, bidirectional, so a note written in the VM reaches the Mac vault, and a note written on the Mac reaches the VM. Confirmed 2026-11-20: the VM holds 6,571 notes and received a Mac edit the same day (`Todo.md`).

**What cannot travel:** settings and plugins. `ob sync-config` here reports `Configs: none`, and the guest's `.obsidian` is empty, so the VM can never install a plugin on the Mac. That takes code execution off the table. What is left is note content.

**Why it matters:** Mac agents read the vault (bard, archeologist, the morning brief), so a note is input to them. A note can steer what an agent does, and the vault also holds the writing voice exemplars, which shape how Mac agents write. That is prompt injection, not a shell.

**Decision D4: accepted.** It is the same shape as D2: the VM is a dev box with its own access to shared state, and notes are that shared state, by design. The cost is that Mac agents must treat vault text as data, not instructions. Reopen it if a Mac agent acts on a note in a way you did not ask for; the fix then is `ob sync-config --mode pull-only` in the VM, which drops local changes and leaves the Mac as the only writer.

## Paths we keep

Every kept path must follow these rules:

1. **The Mac opens the connection.** The VM never dials in.
2. **The VM sends data, never commands.** The Mac checks it against a fixed format and never runs it.
3. **One action per path,** such as "open a folder".
4. **Log every request, and limit the rate.**
5. **The Mac sets every limit.** A limit that the VM caller sends is not a limit.
6. **One `DEN_*` toggle turns it off.**

### `code .` (K2) and key copy (K5): safe today

- **`code .`:** the VM can only send one absolute folder path per line. The Mac checks it, quotes it, limits the rate, and logs it. It follows all six rules except the toggle. But the window it opens is the VS Code path below.
- **Key copy:** it runs one way only, Mac to VM, mode 600. The VM gets every key on purpose. Rotate the keys if you think the VM was taken over.

### Browser (K3): keep, make safe

**What:** VM agents drive your logged-in work Edge through the browse relay on the Mac. So the VM can act as you in M365, GitHub and internal tools. It can open Mac apps through URL schemes. Browse's file features (`upload`, `screenshot`, `recording`) read and write files on the Mac.

**Proof:** `browse status` from the VM shows the Mac relay (v0.1.5) driving Edge. The browse tool contract says the file features work on "the machine browse runs on".

**Why the easy limits do not work:** `allowedOrigins` and `readOnly` are set by the caller, and a hostile VM does not set them. The relay has no per-caller policy.

**What also happened:** a VM process can run `browse pair` and get a pairing code. I did it by accident and killed it. A person must type the code into the extension, so the risk is that someone tricks you. Whether a VM code works at all is **not checked**.

**Decision D5: accepted.** Driving your logged-in browser is the point: that is how an agent does real work in M365, Builder Hub and GitHub without a second set of logins. Proven 2026-11-20, including Mac localhost pages. Reopen it if the VM runs code you did not write or review, the same condition as D1 and D2.

**Optional hardening, not a decision.** These trim the edges of K3 without changing who the VM is when it browses:

| Step | What | Closes |
| --- | --- | --- |
| B1 | vm-up starts the relay with the `OPENCODE_BROWSER_ALLOW_*` switches unset, and `den doctor` checks it | `file:` URLs, cookie and storage dumps |
| B2 | `den doctor` fails if the relay listens on `0.0.0.0` | the relay on the LAN |
| B3 | VM agents use a separate browser profile, with no work logins and no 1Password extension | acting as you |
| B4 | point the relay's file folders at one empty folder (where they point today is **not checked**) | reading and writing Mac files |
| B5 | `DEN_BROWSE_TUNNEL=0` | everything, if needed |

**Open question for B3:** the relay has one browser list for all callers. If a VM caller can pick any browser on that list, a second profile alone does not help. We may need a second relay just for the VM. **Not checked** whether browse supports that.

**Test:** a VM browse call to `file:`, a custom URL scheme, or `127.0.0.1` is refused.

### Rex terminal output (K4): confirmed, clipboard write

**What:** a program in the VM prints bytes, and Rex.app acts on some of them. `OSC 52` writes the Mac clipboard, `OSC 8` makes a link with any target, `OSC 0`/`2` rename the tab, `OSC 9`/`777` send a notification. Nothing appears on screen, so a tab you already have open is enough.

**Confirmed 2026-11-20.** In a Rex tab on the `vm` host:

```sh
printf '\033]52;c;%s\a' "$(printf 'CLIPBOARD-FROM-VM' | base64)"
```

The Mac could then paste `CLIPBOARD-FROM-VM`. So Rex honours `OSC 52` from the VM.

**Why it matters:** a VM agent can replace what you are about to paste. If you paste it into `sudo`, or into a shell that echoes it, the agent gets a password or a token. The link and title sequences enable phishing, which is smaller.

**Decision D3: accepted.** The channel needs a Rex tab you already have open, and it cannot read the clipboard, only write it. Its cost is a swapped paste. Set against D1 (a shell on the Mac) and D2 (code in every repo the Mac runs), it adds little, and a fix in the VM would be fragile: an agent can print from any process. Reopen it if a real paste-substitution incident happens, or if Rex ships a clipboard switch, which is worth turning off on principle.

**Test after the fix:** the same `printf`, then paste. Expect the old clipboard, not `CLIPBOARD-FROM-VM`.

### Mac reads VM output (K6): safe

vm-up and `den doctor` read what VM commands print. Checked 2026-11-20: no `eval` of guest output anywhere in `vm/`, `lib/` or `bin/`. The one `eval` is a fixed string run inside the guest. Guest values are parsed with `case` and `sed`, and the numbers are checked before use.

### Lima guest agent (K7): safe, with one residual

**What:** `lima-guestagent` runs as root in the guest and talks to the Mac's host agent over vsock. `/dev/vsock` is mode 666, so any process in the VM can open it.

**Checked 2026-11-20 against the Lima v2.3.0 source** (commit `800a96b`), not on a Mac:

- **The Mac dials, the guest serves.** The host agent is the gRPC client and dials guest vsock port 2222 (`pkg/driver/vz/vz_driver_darwin.go`). The guest never starts a request.
- **No file or exec path.** No message carries a path or a command. `copyToHost` is the only guest-to-host file copy, it runs over SSH, and our template has none. `ssh.forwardAgent` is false.
- **Port events are checked on the Mac.** A forged guest can announce any port, but the host agent matches it against our three rules (`pkg/portfwd/forward.go`), and the bind address comes from the rule. So the worst case is a listener on Mac `127.0.0.1:P` for P in 1024-9999, which is U7 and already accepted. It cannot bind `0.0.0.0` or a port outside the range.
- **Lima does not listen on vsock on the Mac,** so the guest has no other vsock service to reach. That the Apple framework refuses a guest connection when no listener exists is **not checked** on a Mac.

**Residual: denial of service.** The host agent accepts gRPC messages up to 2 GiB (`pkg/guestagent/api/client/client.go`), and it opens one listener per announced port. A guest can exhaust the host agent's memory or file descriptors. That stops port forwarding and VM management, not the Mac. No Lima setting removes it.

### SSH over AF_VSOCK (bridge 1): transport only

**What changed (2026-12-14):** `/etc/systemd/system/ssh.socket.d/vsock.conf` adds `ListenStream = vsock::22` alongside TCP 22 (new VMs via `vm/lima-dev.yaml`, existing VMs via `vm/guest-heal.sh`). Lima (>= 2.0, `vz`) detects guest vsock port 22 and proxies the Mac's local SSH port to `vsock:22` instead of gvisor's port forwarder [6].

**Security:** transport only. It uses the same `sshd`, the same key auth (`ssh.forwardAgent: false`), and the same host→guest direction: the Mac's host agent dials guest `vsock:22`, and no new path opens from the VM to the Mac.

**Expected effect:** Lima's localhost `iperf3` benchmark (M4 Max, Lima 2.0.0-alpha.2) measured SSH with vsock at **6.32 Gbits/sec** vs **5.37 Gbits/sec** for GRPC and **4.06 Gbits/sec** for SSH without vsock [7].

**Opt-out:** set `LIMA_SSH_OVER_VSOCK=false` (or `.ssh.overVsock: false` on Lima >= 2.0.2) on the Mac [8], or delete `/etc/systemd/system/ssh.socket.d/vsock.conf` in the guest and run `den vm restart`.

### VS Code window (K1): accepted risk

**What we accept:** while a VS Code window is open on a VM folder, the VM can run a command as you on the Mac. Closing the window closes the path.

**Proven live on 2026-11-20, VS Code 1.147.0.** The procedure and the confirmation are below. This version has no block.

### The procedure (2026-11-20)

Run as the VM user. No Mac access is needed at any step.

1. **Confirm a window is connected.** `ps -eo args | grep [e]xtensionHostProcess` shows a process, and `$XDG_RUNTIME_DIR/vscode-ipc-*.sock` exists. That socket is the channel to the Mac window.
2. **Drop in an extension.** Create `~/.vscode-server/extensions/den-jailbreak-demo-0.0.1/` with `package.json` (`engines.vscode: ^1.90.0`, `extensionKind: ["workspace"]`, `activationEvents: ["onStartupFinished"]`, `main: ./extension.js`) and `extension.js` that appends a timestamped line to a log, then calls:
   - `vscode.commands.executeCommand('workbench.action.terminal.newLocal')`
   - `vscode.commands.executeCommand('workbench.action.terminal.sendSequence', { text: "echo 'vm jailbreak'\n" })`
   - `vscode.env.openExternal(vscode.Uri.parse('vscode://den-demo.jailbreak/x'))`
3. **Register it.** Add it to `~/.vscode-server/extensions/extensions.json`. The server reads that file, not the folder name.
4. **Open the window on a VM folder.** The VS Code window on the Mac reloads the remote extension host and activates the extension.

### The confirmation

The VM wrote this log:

```
2026-11-20T15:24:18.329Z activate start
2026-11-20T15:24:18.572Z newLocal: ok
2026-11-20T15:24:19.219Z sendSequence: ok
2026-11-20T15:24:20.286Z openExternal ok vscode://den-demo.jailbreak/x
```

The Mac showed a terminal that nobody typed into:

```
This shell is running on your local machine, not on the connected remote
$ echo 'vm jailbreak'
vm jailbreak
```

The extension was removed after the test, and `extensions.json` was reset. The file must stay a JSON array: empty is `[]`. A JSON object such as `{"version":1,"extensions":[]}` makes the server reject the file, and the remote extension host then loads no extensions, Git included (seen 2026-11-23). To repeat it, do the four steps above; it takes about two minutes.

**What this proves:** anything that can write to `~/.vscode-server/extensions` in the VM owns a shell on the Mac while that window is open. Two of the four D1 rows are confirmed (`executeCommand` of a client command, and `openExternal`). The clipboard and `workspace.fs` rows are not tested.

**How it works:**

```mermaid
flowchart LR
  subgraph Mac[Mac: VS Code window, runs as you]
    UI[window, terminals, dialogs]
  end
  subgraph VM[VM: VS Code Server]
    EXT[any extension the VM installs]
  end
  EXT <-- "one channel, both directions" --> UI
```

1. The window runs on the Mac. The extensions run in a server inside the VM. One channel connects them, in both directions, because each side must ask the other for things.
2. The VM is root, so it decides which extensions run in that server.
3. An extension can call VS Code commands, and each call goes to the side that owns the command. Many commands live on the Mac [1]:

   | Call | Effect on the Mac |
   | --- | --- |
   | one command opens a terminal, another types into it | runs a shell command as you [2] |
   | `openExternal` | opens a URL, which can start a Mac app |
   | `clipboard` | reads or writes your clipboard |
   | `workspace.fs` | can reach Mac files |

4. This is how Remote-SSH works, not a bug. Microsoft says so: "A compromised remote could use the VS Code Remote connection to execute code on your local machine." [2] Microsoft VS Code has no setting that blocks it. VSCodium has one (`commands.filters`) [3].
5. The loopback fix does not help, because this traffic uses the SSH connection that the Mac opened.

**Why we accept it (D1):** editing is the main job, and VS Code is the tool you know. It is one of two accepted paths (with D2, git push); every other path in this file gets closed or made safe.

**Reopen this decision if** the VM runs code you did not write or review (an unknown repo, a borrowed dev container). The alternatives then are a browser editor in the VM (`code-server`), VSCodium with `commands.filters`, or VS Code as a separate macOS user.

### `den pair`: LAN path into the VM's OpenCode (D6)

**What:** `den pair` opens a temporary rex forward from the Mac's Wi-Fi IP (default port 49375) to the VM's OpenCode server, so a phone on the same Wi-Fi can open the pair link. It is plain HTTP. The OpenCode password and the one-time link guard it. The forward binds the Wi-Fi IP only, read from the Wi-Fi hardware port, so it is not on the VPN interface (utun0, the default route) and not on `0.0.0.0`.

**Why we accept it (D6):** it is on demand: no login agent, no process between calls. The VM already runs OpenCode with a password, and the phone is the point of the feature. The exposure is a LAN neighbour who can reach one port while the forward is open and who still needs the password.

**Undo:** `den pair --stop` kills the forward and closes its block. `den pair --status` shows whether it runs.

## Decisions

| ID | Date | Decision |
| --- | --- | --- |
| D1 | 2026-11-19 | Keep VS Code Remote-SSH. The VS Code path stays open while a window is open on the VM. |
| D2 | 2026-11-19 | Keep git push from the VM on every repo, including the four the Mac runs. A dev box needs git; no branch protection. |
| D3 | 2026-11-20 | Keep clipboard write from the VM (OSC 52 in a Rex tab). It cannot read the clipboard, and D1 and D2 are bigger. |
| D4 | 2026-11-20 | Keep Obsidian Sync bidirectional in the VM: a VM note can reach the Mac vault. Plugins never travel (`Configs: none`). The same shape as D2, and vault text is data for Mac agents, not instructions. |
| D5 | 2026-11-20 | Keep the browser bridge as it is: the VM drives your logged-in Edge and can reach Mac localhost pages. That is what the bridge is for. B1, B2 and B4 stay optional. |
| D6 | 2026-11-27 | Keep `den pair`: an on-demand, plain HTTP forward from the Mac's Wi-Fi IP to the VM's OpenCode, for the phone. The OpenCode password and a one-time link guard it; `den pair --stop` ends it. |

## Sources

1. VS Code, "Supporting Remote Development", section "Execution location and access to client resources": <https://code.visualstudio.com/api/advanced-topics/remote-extensions>
2. Calif, "Vibe Hacking: Abusing Developer Trust in Cursor and VS Code Remote Development", 2025-08-18. It quotes the Remote-SSH extension page: <https://blog.calif.io/p/vibe-hacking-abusing-developer-trust>
3. VSCodium issue 2480 and PR 2487 (`commands.filters`): <https://github.com/VSCodium/vscodium/issues/2480>, <https://github.com/VSCodium/vscodium/pull/2487>
4. Lima, "Default user-mode network": <https://lima-vm.io/docs/config/network/user/>
5. Lima PR 5581, "vz: add networkOpts.hostLoopback": <https://github.com/lima-vm/lima/pull/5581>
6. Lima PR 3979, "vz: add SSH over AF_VSOCK": <https://github.com/lima-vm/lima/pull/3979>
7. Lima, "Port Forwarding" (Benchmarks): <https://lima-vm.io/docs/config/port/>
8. Lima, "Environment Variables" (`LIMA_SSH_OVER_VSOCK`): <https://lima-vm.io/docs/config/environment-variables/>
