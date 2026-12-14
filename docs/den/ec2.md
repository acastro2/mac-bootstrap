# Den EC2 workstation provider (opt-in)

Den adds an opt-in EC2 workstation provider beside Lima. Lima stays the default.
Nothing in this path runs unless you pass `ec2` to `den vm`, and only `up` can
start an instance.

Example shape: a manually provisioned, private Ubuntu 24.04 ARM64 instance of
type `c9g.16xlarge` (64 cores), 500 GiB encrypted gp3 volume, IMDSv2 required,
shutdown behavior `stop`, and no public SSH port. The type is an example only:
den checks account, region, instance, Name tag and private IP, not the instance
family.

```mermaid
flowchart LR
  M[Mac: den vm ... ec2] -->|ssh lima-agent| L[Lima guest: AWS CLI]
  M -->|ssh den-ec2 alias| T[SSM tunnel 127.0.0.1:43222 in Lima]
  T --> E[EC2 workstation]
  L -->|describe/start/stop only| A[AWS API]
  M -->|code . inbox + browse local forward| E
  E -->|den-ec2-idle.timer every 5 min| P[guarded OS poweroff, stop on shutdown]
```

## What you provision by hand

Den never creates or terminates an instance. Provision the instance yourself
with these properties:

| Item | Requirement |
| --- | --- |
| OS and arch | Ubuntu 24.04 LTS ARM64 |
| Instance type | 64-core example: `c9g.16xlarge` (not hardcoded in checks) |
| Disk | 500 GiB gp3, encrypted |
| Metadata | IMDSv2 required (token-based) |
| Shutdown behavior | `stop` (instance stop, not terminate) |
| Network | Private only, no public SSH port, outbound SSM agent access |
| SSM | IAM instance profile that allows Session Manager |
| Tag | `Name` matching the expected name (default `den-ec2`) |

## Link contract (separate worker)

A separate `den link up|down|status` implementation owns the private link from
Lima to EC2. It writes the link config as data at `~/.config/den/link.env` with
these fields:

```text
DEN_AWS_PROFILE=<aws-profile>
DEN_AWS_REGION=<aws-region>
DEN_EC2_IP=<private-ip>
DEN_SSM_JUMP=<ssm-jump>
DEN_EC2_INSTANCE_ID=<instance-id>
DEN_AWS_ACCOUNT_ID=<aws-account-id>
```

It also manages the SSM port-forward listener on Lima's `127.0.0.1:43222`.
Den reads this file as data, never sources it. An optional `DEN_EC2_NAME`
field overrides the expected `Name` tag (default `den-ec2`).

`den vm up ec2` runs `den link up` as a subprocess automatically after the
instance is running and before waiting for SSH. `den vm down ec2` runs
`den link down` to tear the transport down on an explicit stop (and
`den vm restart ec2` does both through down then up).

The Mac has no AWS CLI. The Mac runs AWS CLI commands inside the Lima guest
over `ssh lima-agent`. Configure the AWS profile in Lima, not on the Mac, and
never copy AWS credentials onto EC2.

## Mac SSH alias

Add this once to `~/.ssh/config` on the Mac, with your own values. Keep an
IdentityFile that exists only on the Mac for EC2 SSH:

```text
Host den-ec2
  HostName <private-ip>
  User ubuntu
  IdentityFile ~/.ssh/<ec2-key>
  ForwardAgent no
  ProxyCommand ssh -W 127.0.0.1:43222 lima-agent
```

`den vm ... ec2` checks that the alias hostname equals `DEN_EC2_IP` and that
its ProxyCommand uses `127.0.0.1:43222` through `lima-agent`. It never edits
`~/.ssh/config`.

## Commands

`den vm` keeps Lima as the default. Every command below only acts when `ec2`
is named:

```sh
den vm up ec2                    # explicit start, den link up, wait for running and ssh
den vm up ec2 --provision        # start, then opt-in guest setup (safe subset)
den vm up ec2 --bridge           # start, then enable the Mac bridge in vm-up.sh
den vm status ec2                # state, checks, tunnel, ssh, bridge, idle dry check
den vm shell ec2                 # exec ssh -o ForwardAgent=no den-ec2
den vm restart ec2               # stop, wait stopped, start again
den vm down ec2                  # disable bridge, den link down, stop-instances (never terminate)
```

What the provider checks before every operation:

| Check | How |
| --- | --- |
| AWS identity | `sts get-caller-identity` account equals `DEN_AWS_ACCOUNT_ID` |
| Region | `--region DEN_AWS_REGION` and instance AZ starts with that region |
| Instance | `describe-instances --instance-ids DEN_EC2_INSTANCE_ID` |
| Name | `Name` tag equals `DEN_EC2_NAME` (default `den-ec2`) |
| Private IP | `PrivateIpAddress` equals `DEN_EC2_IP` |
| Mac alias | `ssh -G den-ec2`: hostname equals `DEN_EC2_IP`, ProxyCommand uses `127.0.0.1:43222 lima-agent` |

Only `start-instances` and `stop-instances` exist in `lib/ec2.sh`. No create,
run, launch or terminate call exists. `up` is the only start path, and only
when you type `ec2`.

## Opt-in guest setup

`den vm up ec2 --provision` streams this checkout's tracked files (git
`ls-files`; never untracked files from the Mac) to `~/.local/share/den` on
EC2. It stages the archive first and refuses to replace an existing directory
that is not a den checkout; an existing den checkout is updated in place
without deleting its files. Then it runs `vm/ec2-provision.sh` over
`ssh den-ec2`. That script:

1. Reads the live instance-id with IMDSv2 and requires it to match
   `DEN_EC2_INSTANCE_ID` from the link config when given.
2. Installs Docker Engine from Docker's apt repository (best effort).
3. Creates the `code .` request inbox at `~/.local/state/vm-open/requests`
   and a `code` helper for shells without the VS Code CLI.
4. When the browse CLI is installed, installs and enables the user
   `browse-relay.service` (`127.0.0.1:19988`). Browser pairing stays in the
   user's home, so a persistent home volume keeps it across reboot and rebuild.
5. Installs and enables the independent `den-ec2-idle.timer` on EC2, with the
   host identity record and opt-in marker in `/etc/den-ec2`.

Safety boundary: the EC2 setup never writes privilege policy rules (no
`/etc/sudoers.d` file), never installs kernel packages, extra modules or zram,
and never copies Mac keys, API keys, tokens, AWS credentials or any raw
credential file onto EC2. It does not run the full Linux Den phases; install
extra tools on EC2 yourself. There are no public ports and no SSH agent
forwarding. The EC2 guest keeps its own git and gh login, like Lima.

## Mac bridge (VS Code, browser, Rex)

`den vm up ec2 --bridge` writes the opt-in marker
`~/.local/state/rex-vm/ec2-bridge.enabled`. `vm/vm-up.sh` runs the bridge loops
only while that marker exists. With no marker the loop only checks for the
file every 10 seconds: no ssh call, no log line and no state file is written.

| Parity feature | How |
| --- | --- |
| `code .` from EC2 | EC2 writes an absolute path to `~/.local/state/vm-open/requests`; the Mac validates it, limits the rate, logs it, and opens VS Code Remote-SSH with `vscode-remote://ssh-remote+den-ec2<path>` |
| Paired browser | Local forward tunnel: `ssh -N -L 127.0.0.1:19988:127.0.0.1:19988 den-ec2` makes the Mac browser reach the EC2 browse relay on loopback 19988. When the marker is enabled, `vm-up.sh` stops a local `browse serve` listener so the forward can bind, and `ensure_relay` does not restart it. `--provision` installs `browse-relay.service` on EC2; pair the browser on EC2 once, and its state persists on the persistent home volume. Den does not copy the Mac relay token or any raw credential to EC2 |
| Rex SSH | Rex connects with `ssh://den-ec2`. `--provision` tries `rex server install ssh://den-ec2 --label ec2 --yes`; if the CLI is absent, add the remote host by hand |

`den vm down ec2` disables the marker first. `vm/vm-up.sh` owns its bridge
child processes and stops only those direct children when the marker goes
away. `vm/ec2-bridge.sh disable` removes the marker and never kills a PID read
from a state file, so a stale PID cannot hit an unrelated process. The bridge
never forwards an SSH agent.

## Idle-stop timer on EC2

The EC2 guest has an independent systemd timer (`vm/den-ec2-idle.timer`)
running `vm/ec2-idle.sh run` every 5 minutes. It does not depend on the Mac,
Lima or the link. It powers off the OS only when all conditions hold:

1. Host identity passes: `/etc/den-ec2/idle-stop-enabled` exists,
   `/etc/den-ec2/instance-id` matches the live IMDSv2 instance-id, and the
   live instance-id is valid. No IMDS answer, no marker or a mismatch means
   keep.
2. Activity is `idle`. Only precise known idle infrastructure is exempt:
   - processes: systemd user basics, idle `claude remote-control`, `ob sync`,
     the Rex server, Harness `bun` serve, vscode-server/obsidian-headless
     node, and the exact code-bridge command
     `tail -c +N -F "$HOME/.local/state/vm-open/requests"` with its shell
     parent;
   - user-owned TCP listeners: only loopback port 4317 with process `bun`
     running Harness serve, or loopback port 19988 with process
     `browse serve` or `sshd`/`ssh` (the browser relay or SSH relay). Process,
     exact port and loopback address must all match. Any other listener, such
     as bun on another port or sshd on another port, is a dev service and
     keeps the instance awake;
   - no login or tty session (`who`, `pts/*`), no other user process, no
     running Docker container.
   Any check error, missing process info or unknown process means
   `unknown`/`busy`, and the script keeps the instance. Busy details name only
   the process name, PID and port; process arguments are never logged.
3. The current boot has been observed idle for at least 3600 seconds. The
   boot id (`/proc/sys/kernel/random/boot_id`) is stored in
   `/var/lib/den-ec2/boot-id` with `/var/lib/den-ec2/last-busy`. A new boot
   resets `last-busy` to NOW and keeps, so state from a previous boot never
   powers the instance off right after startup. The first idle observation on
   a boot also records NOW and keeps.
4. Identity and activity are checked again immediately before poweroff.
   Identity mismatch or any change from `idle` to busy/unknown keeps the
   instance.

The script never starts anything and never kills a session. On stop it calls
`systemctl poweroff`; EC2 stops the instance because shutdown behavior is
`stop`. It has no path to power off a host without the opt-in marker and
matching identity record.

Observable dry check inside EC2 (no writes, no poweroff):

```sh
sudo /usr/local/lib/den/ec2-idle.sh check
```

It prints host identity, activity with detail, boot state, effective and
recorded `last_busy`, and the decision. Rule entry point used by the test
contract:

```sh
bash vm/ec2-idle.sh decide NOW LAST_BUSY ACTIVITY   # prints stop or keep
bash vm/ec2-idle.test.sh                             # six rules, isolated
```

Disable idle stop on the instance:

```sh
sudo systemctl disable --now den-ec2-idle.timer
sudo rm -f /etc/den-ec2/idle-stop-enabled
```

## Parity limits and what stays on the Mac or Lima

| Area | EC2 provider limit |
| --- | --- |
| `den vm backup` / `restore` | Lima only (restic OneDrive copy of `~/.lima/agent`) |
| `den pair` phone QR | Lima only (`den pair` targets the Lima OpenCode port) |
| `den vm rebuild` | Lima only; EC2 is never created or terminated by den |
| Preflight logins (`gh`, `ob`, Claude Remote Control) | Lima preflight only; on EC2 run them by hand in `den vm shell ec2` |
| Full Linux Den phases, Homebrew, Obsidian, claude-rc, harness | Not installed automatically on EC2; set up manually if needed. EC2 setup writes no privilege policy, kernel packages or zram |
| Mac keys and tokens | No root CA private key, no bulk API keys, no `.secrets`, no relay token, no AWS credentials on EC2 |
| Browser pairing | Reverse loopback tunnel only; relay token or pairing on EC2 is manual and never copied from the Mac |
| Autostart | No Mac login agent starts EC2. Only `den vm up ec2` starts it. `vm-up.sh` bridge loops run only while the opt-in marker exists and write nothing when opted out |
| Idle stop | Active terminal, session, user job, container or non-exempt user listener keeps it awake; new boot resets the 60-minute clock; wake/unknown keeps |

## Verify

Isolated checks (no AWS, no live host, no power commands):

```sh
bash vm/ec2-idle.test.sh
shellcheck lib/ec2*.sh lib/vm.sh vm/ec2*.sh vm/vm-up.sh
bash bin/den help vm
git diff --check
```

Live checks once the instance, link and SSH alias exist:

```sh
den link status                  # separate worker: Lima SSM listener 127.0.0.1:43222
den vm status ec2                # checks account/region/instance/Name/IP, tunnel, ssh, bridge, idle
den vm up ec2 --provision        # opt-in setup; prints dry idle check at the end
den vm shell ec2                 # then: systemctl list-timers den-ec2-idle.timer
sudo systemctl start den-ec2-idle.service
sudo /usr/local/lib/den/ec2-idle.sh check
den vm down ec2                  # stop only; confirm AWS state is stopped/stopping
```

`den-ec2-idle.service` is a oneshot run by the timer; starting it by hand runs
the same dry-style decision and logs one line (`keep` or `stop`). Use
`journalctl -u den-ec2-idle.service -n 20 --no-pager` to confirm it reports
`keep: activity=idle ...` while the known idle infrastructure is present with
no active work, and `stop` only after the clock expires. Do not run
`den vm down ec2` as a live test unless you intend to stop the instance.

## Code map

| Path | Role |
| --- | --- |
| `lib/ec2.sh` | Link config as data, checks, `den vm ... ec2` commands, Lima AWS CLI calls |
| `lib/vm.sh` | Routes `den vm <sub> ec2` to `lib/ec2.sh`; Lima paths unchanged |
| `vm/ec2-provision.sh` | Opt-in guest setup on EC2; Docker, code inbox, browse relay, idle timer; no privilege/kernel/credential copy |
| `vm/browse-relay.service` | EC2 user service running `browse serve` on loopback 19988 |
| `vm/ec2-bridge.sh` | Enables/disables/shows the Mac bridge marker for `vm-up.sh`; no PID-file kills |
| `vm/vm-up.sh` | Runs opt-in EC2 code inbox and browse local forward loops; idle when opted out |
| `vm/ec2-idle.sh` | Decision rule, precise activity detection, boot reset, identity guard, dry check, guarded poweroff |
| `vm/den-ec2-idle.service` | systemd oneshot running `/usr/local/lib/den/ec2-idle.sh run` |
| `vm/den-ec2-idle.timer` | 5-minute timer on EC2 |
| `vm/ec2-idle.test.sh` | Isolated contract test for `decide` |
