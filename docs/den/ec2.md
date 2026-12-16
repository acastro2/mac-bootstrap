# Den EC2 workstation provider (opt-in)

Den adds an opt-in EC2 workstation beside Lima. Lima stays the default.
Nothing in this path runs unless you pass `ec2` to `den vm` or run one of the
EC2 scripts. The EC2 box is a private 64-core Ubuntu ARM64 workstation whose
home directory lives on a separate encrypted EBS data volume. The root disk
is disposable: `den vm replace ec2` launches a fresh instance around the same
data volume and keeps the old instance stopped for rollback.

```mermaid
flowchart LR
  M[Mac: den vm ... ec2 + browser] -->|ssh lima-agent| L[Lima guest: AWS CLI]
  M -->|ssh den-ec2 alias| T[SSM tunnel 127.0.0.1:43222 in Lima]
  T --> E[EC2 instance: root disk disposable]
  L -->|describe / start / stop / replace| A[AWS API]
  E -->|mount UUID in /etc/fstab| D[Encrypted EBS data volume: /home/ubuntu]
  E -->|browser local forward 19988| R[EC2 browse-relay.service]
  E -->|den-ec2-idle.timer every 5 min| P[guarded OS poweroff, stop on shutdown]
```

## Why a separate data volume, not EFS

SQLite databases live in the home directory: OpenCode at
`~/.local/share/opencode/opencode.db` and Harness at
`~/.local/state/harness/ledger.db`. Network filesystems such as EFS have weak
POSIX locking and sync semantics; a live SQLite database on NFS can corrupt.
Local EBS also gives low latency for git worktrees, builds and agent logs.
Use one encrypted gp3 EBS data volume in the same availability zone as the
instance. EFS is only reasonable later for a separate shared directory that
contains no live SQLite database.

## Data layout

| On the persistent data volume (`/home/ubuntu`) | On the disposable root disk |
| --- | --- |
| `~/Developer`: repos, worktrees, `obsidian/` | Ubuntu OS, packages, kernel, cloud-init |
| `~/.config`, `~/.agents/skills`, dotfiles, `.zshrc`/`.bashrc` | `/etc/fstab`, `/etc/den-ec2`, `/usr/local/lib/den` |
| `~/.claude`, `~/.claude.json`, `~/.claude/` history | root systemd units: `den-ec2-idle.service/.timer` |
| `~/.local/share/opencode`, OpenCode config/auth/logins, pairing | Docker Engine and `/var/lib/docker` (disposable unless backed up) |
| `~/.local/state/harness` and `ledger.db` | SSH host private keys (`/etc/ssh/ssh_host_*`) |
| `~/.aws`, `~/.ssh`, tokens and API keys | `/home/ubuntu.root-old` rollback copy from a manual migration |
| `~/.config/systemd/user`: Rex, Harness, Claude RC, browse relay | `/home/ubuntu` mountpoint and `/home/acastro20.guest` symlink |

The data volume mounts directly at `/home/ubuntu` by filesystem UUID:

```fstab
# den-data-home: persistent home volume
UUID=<filesystem-uuid> /home/ubuntu ext4 defaults,noatime 0 2
```

The volume is ext4 with label `den-data`, mounted with `noatime`, owned
`ubuntu:ubuntu` mode `0750`. A root-owned compatibility symlink
`/home/acastro20.guest -> /home/ubuntu` must exist because configs and worktree
`.git` files migrated from Lima hardcode that path. `mount` recreates it; the
replacement cloud-init recreates it; a manual rebuild must recreate it too.
The ext4 `lost+found` directory appears inside `/home/ubuntu`; do not delete
the mount to hide it.

Keeping the home volume in the same AZ is required for attachment. A separate
volume protects data from instance replacement, not from a bad delete or AZ
failure: keep snapshots (the replace script creates one by default).

## What you provision by hand for a new EC2

Den does not create a brand-new workstation from nothing; it starts, stops,
provisions and replaces an existing EC2 instance. Provision the instance
yourself with these properties:

| Item | Requirement |
| --- | --- |
| OS and arch | Ubuntu 24.04 LTS ARM64 |
| Instance type | 64-core example: `c9g.16xlarge` (not hardcoded in checks) |
| Root disk | Encrypted gp3, disposable. 100 GiB is enough for a fresh box; live old boxes may have 500 GiB. `replace` keeps the old root size unless `--root-size-gib` is given |
| Data disk | Separate encrypted gp3 EBS volume in the same AZ, attached as `/dev/sdf` (Nitro appears as `/dev/nvme1n1`) |
| Metadata | IMDSv2 required (token-based) |
| Shutdown behavior | `stop` (instance stop, not terminate) |
| Network | Private only, no public SSH port, outbound SSM agent access |
| SSM | IAM instance profile that allows Session Manager |
| Tag | `Name` matching `DEN_EC2_NAME` (default `den-ec2`; the current live box uses `alex-den-hibernate`) |

### First-time setup runbook

1. Launch the private Ubuntu instance with an encrypted root disk and no public
   IPv4. Use a private subnet and security group with no inbound SSH from the
   internet. Ensure SSM agent/role works and shutdown behavior is `stop`.
2. Create an encrypted gp3 data volume in the same AZ (same KMS key as root if
   using a customer managed key), tag it `Name=<name>-data`, and attach it to
   the instance as `/dev/sdf`.
3. Configure the Den link and SSH alias on the Mac; `den vm status ec2` must
   show account/region/instance/Name/IP and SSH checks passing.
4. Copy `vm/ec2-home-volume.sh` to the guest and run it once:

   ```sh
   ssh den-ec2 'cat > /tmp/ec2-home-volume.sh' < vm/ec2-home-volume.sh
   ssh den-ec2 'sudo bash /tmp/ec2-home-volume.sh init /dev/nvme1n1 --yes'
   ```

   `init` confirms the device is not the root disk, formats it ext4 label
   `den-data`, copies the current `/home/ubuntu` (including
   `.ssh/authorized_keys`, so SSH keeps working) onto it, adds the UUID to
   `/etc/fstab`, mounts it at `/home/ubuntu` and creates
   `/home/acastro20.guest -> /home/ubuntu`. `--force` is required to wipe an
   existing filesystem. Use `mount` instead for an existing data volume.
5. Check the mapping:

   ```sh
   ssh den-ec2 'sudo bash /tmp/ec2-home-volume.sh status'
   ```

   It must report `home_source=/dev/nvme1n1`, `root_device=/dev/nvme0n1`,
   `home_fstype=ext4`, UUID, `home_fstab=yes`, `guest_symlink=yes`.
6. Provision root-side pieces and enable the Mac bridge:

   ```sh
   den vm up ec2 --provision --bridge
   ```

   This installs Docker Engine (best effort), the `code .` inbox, the
   `browse-relay.service` user service when the browse CLI exists, and the
   `den-ec2-idle.timer` plus its `/etc/den-ec2` identity record. It also
   installs Rex over `ssh den-ec2`.
7. Pair the browser on EC2 once (`browse pair` on the EC2 side, then connect
   the Mac Edge profile through the local forward). Pairing state is stored in
   the home volume, so it persists across reboot and replacement. Den does
   not copy the Mac relay token or browser pairing credentials to EC2.
8. Update root packages/tools only as needed. Everything under home survives
   replacement; `/var/lib/docker` does not.

### Migrating an existing home to a new data volume

The first migration was done live on the C9g with a temporary staging mount
and a final mount switch. Lessons to keep:

- Copy bulk while services still run, then stop every home writer before the
  final rsync. Streaming agents reconnect; check `/proc/*/cwd` and stop user
  services (`rex`, `harness-serve`, `claude-rc`, `browse-relay`) as well as any
  `rex server run`, `opencode`, Claude and MCP children. A final rsync exit
  code `24` ("some files vanished") means a writer was still alive.
- Keep the old root home as `/home/ubuntu.root-old` until the new mount and all
  services are verified. That copy is on the root disk and is disposable.
- Move the mount only after the final sync succeeds:

  ```sh
  sudo mv /home/ubuntu /home/ubuntu.root-old
  sudo install -d -o ubuntu -g ubuntu -m 0750 /home/ubuntu
  sudo umount /data
  sudo mount /home/ubuntu          # reads the UUID line from /etc/fstab
  ```

- Stale Rex sockets live under `/run/user/1000/rex/`. Stop `rex.service` and
  `rex.socket`, kill any unmanaged `rex server run`, remove the stale
  `server.sock`/`login-server.sock` files, then start the user services.
- Verify with `findmnt /home/ubuntu`, `df -h /home/ubuntu`, `den vm status ec2`
  and the OpenCode API/DB counts. Keep Lima as the backup copy until the new
  box has been used.

## Link contract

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
field overrides the expected `Name` tag (default `den-ec2`; the current live
box uses `alex-den-hibernate`).

`den vm up ec2` runs `den link up` as a subprocess automatically after the
instance is running and before waiting for SSH. `den vm down ec2` runs
`den link down` to tear the transport down on an explicit stop (and
`den vm restart ec2` does both through down then up; `den vm replace ec2`
does it around the replacement flow described below).

By default the Mac has no AWS CLI: Mac commands run AWS CLI inside the Lima
guest over `ssh lima-agent` and never copy AWS credentials onto EC2. The Lima
AWS SSO token expires: when it does, `den-link-transport.service` and
`den-link.service` restart-loop with `AWS identity check failed`, Lima port
`43222` is closed, and Mac `ssh den-ec2`/Rex fails with
`Connection closed by UNKNOWN port 65535`. Renew the SSO session with the
`aws-sso-login` skill, then check `ss -Hltn '( sport = :43222 )'` in Lima.

For Mac-only access without Lima, set `DEN_EC2_ACCESS=mac-ssm` in the Mac's
0600 `~/.config/den/link.env`, install `aws` and `session-manager-plugin` on
the Mac, pin the `den-ec2` alias ProxyCommand to `nc 127.0.0.1 43226`, and use
`den desktop up|down|status` (see [access.md](access.md)). In that mode AWS
CLI calls run on the Mac, `den link` is not used, and the tunnel listens on
`127.0.0.1:43226`. This is the path to remove Lima from the cloud control
plane once the Mac AWS SSO profile is configured.

## Mac SSH alias

Add this once to `~/.ssh/config` on the Mac, with your own values. Keep an
IdentityFile that exists only on the Mac for EC2 SSH:

```text
Host den-ec2
  HostName <private-ip>
  User ubuntu
  IdentityFile ~/.ssh/<ec2-key>
  HostKeyAlias alex-den
  UserKnownHostsFile ~/.ssh/alex-den.known_hosts
  StrictHostKeyChecking yes
  ForwardAgent no
  ProxyCommand ssh -W 127.0.0.1:43222 lima-agent
```

`den vm ... ec2` checks that the alias hostname equals `DEN_EC2_IP` and that
its ProxyCommand uses `127.0.0.1:43222` through `lima-agent`. `den vm replace
ec2` is the one command that updates the `HostName` line and the known-hosts
entry for the alias (after taking backups); all other commands never edit
`~/.ssh/config`. A raw `ssh ubuntu@10.72.37.181` from the Mac does not use the
ProxyCommand and is not reachable; always use the alias.

## Commands

`den vm` keeps Lima as the default. The provider-neutral registry and
`den vm list` / `den vm <verb> <name>` interface is documented in
[workstation.md](workstation.md); `local` is the built-in Lima workstation and
`ec2` is the built-in EC2 workstation. Every EC2 command below only acts when
`ec2` is named (or its registered workstation name):

```sh
den vm up ec2                    # explicit start, den link up, wait for running and ssh
den vm up ec2 --provision        # start, then opt-in guest setup (safe subset)
den vm up ec2 --bridge           # start, then enable the Mac bridge in vm-up.sh
den vm status ec2                # state, checks, tunnel, ssh, bridge, idle dry check
den vm shell ec2                 # exec ssh -o ForwardAgent=no den-ec2
den vm restart ec2               # stop, wait stopped, start again
den vm down ec2                  # disable bridge, den link down, stop-instances (never terminate)
den vm replace ec2 --dry-run     # validate AWS/volume plan only; no changes
den vm snapshot ec2 [--dry-run] # create an EBS snapshot of the encrypted data volume
den vm replace ec2 --yes         # fresh instance around the same data volume
```

What the provider checks before every operation:

| Check | How |
| --- | --- |
| AWS identity | `sts get-caller-identity` account equals `DEN_AWS_ACCOUNT_ID` |
| Region | `--region DEN_AWS_REGION` and instance AZ starts with that region |
| Instance | `describe-instances --instance-ids DEN_EC2_INSTANCE_ID` |
| Name | `Name` tag equals `DEN_EC2_NAME` |
| Private IP | `PrivateIpAddress` equals `DEN_EC2_IP` |
| Mac alias | `ssh -G den-ec2`: hostname equals `DEN_EC2_IP`, ProxyCommand uses `127.0.0.1:43222 lima-agent` |

`up` only starts/stops the existing instance. `replace` is the single explicit
path that launches a replacement instance and detaches/reattaches the data
volume; it leaves the old instance stopped unless `--terminate-old` is given.

## Replace the EC2 without losing data

Run from the Mac. The command calls AWS in Lima, stops the old instance,
detaches the encrypted data volume, launches a fresh instance from the same
AMI/type/network/key/tags/AZ and an encrypted gp3 root, bootstraps the mount
from cloud-init, attaches the existing data volume, updates the link configs
and SSH host key, and re-provisions root-side pieces.

```mermaid
sequenceDiagram
  participant Mac
  participant Lima as Lima (AWS CLI)
  participant Old as Old EC2
  participant Vol as EBS data volume
  participant New as New EC2
  Mac->>Lima: den vm replace ec2 --dry-run
  Lima->>Old: describe instance, root/data volumes
  Mac->>Mac: verify home is on separate volume (or --data-uuid)
  Mac->>Mac: backup + update Mac link.env, SSH HostName, known_hosts
  Lima->>Vol: snapshot (default), stop Old, detach Vol
  Lima->>New: run-instances (same AMI/spec, cloud-init waits for Vol)
  Lima->>Vol: attach /dev/sdf to New
  New->>Vol: cloud-init fstab UUID mount + /home/acastro20.guest symlink
  Lima->>Mac: output NEW_INSTANCE_ID, NEW_PRIVATE_IP, SNAPSHOT_ID
  Mac->>Lima: den link up with new link.env
  Mac->>New: provision + bridge enable; old stays stopped
```

Use:

```sh
# 1. Check the plan; changes nothing
den vm replace ec2 --dry-run

# 2. Replace; old instance is left stopped for rollback
den vm replace ec2 --yes

# Optional: different hardware/root size on the fresh root disk
den vm replace ec2 --dry-run --instance-type c9g.16xlarge --root-size-gib 120
den vm replace ec2 --yes --instance-type c9g.16xlarge --root-size-gib 120
```

Options: `--dry-run`, `--yes`, `--no-snapshot`, `--terminate-old`,
`--skip-provision`, `--instance-type TYPE`, `--root-size-gib N`, `--ami ID`,
`--data-volume VOL_ID`, `--data-uuid UUID`. The data volume defaults to the
single non-root EBS volume on the old instance; pass `--data-volume` if there
are several. The data filesystem UUID is read over SSH from the old instance;
pass `--data-uuid` when the old instance is stopped or unreachable.

Before its first AWS write, the script refuses an instance that does not match
`link.env`: the live private IP must equal `DEN_EC2_IP`, the `Name` tag must
equal `DEN_EC2_NAME` (default `den-ec2`), and the AZ must be in
`DEN_AWS_REGION`. `den vm replace ec2` also passes `--expected-instance-id`
with the instance it verified on the Mac, so a stale `link.env` in Lima cannot
point the replacement at another instance. `link.env` must be a regular file
with mode 0600. `bash vm/ec2-replace.test.sh` proves these rules with a stub
`aws`.

What the replacement does and why:

1. **Checks**: same AWS account, region, instance Name/IP/state; data volume
   must be encrypted, in the same AZ, and attached to the old instance; never
   use the root volume as data.
2. **Snapshot** (default): creates an EBS snapshot of the data volume and
   waits for it before stopping anything. `--no-snapshot` is for lab use only.
3. **Stop and detach**: stops the old instance and waits for stopped, detaches
   the data volume and waits for available. The old instance is not terminated.
4. **Fresh instance**: launches from the same AMI, instance type, key,
   subnet/security groups, IAM profile, metadata options, shutdown behavior
   and user tags in the same AZ, with an encrypted gp3 root. The root device
   size defaults to the old root size unless `--root-size-gib` is set.
5. **Cloud-init mount**: the new root has no fstab entry yet. User-data waits
   up to 10 minutes for the attached ext4 data device (UUID or label
   `den-data`), writes `UUID=<uuid> /home/ubuntu ext4 defaults,noatime 0 2`
   to `/etc/fstab`, mounts `/home/ubuntu`, and recreates
   `/home/acastro20.guest -> /home/ubuntu`.
6. **Attach and verify**: attaches the existing data volume as `/dev/sdf`,
   waits for `volume-in-use` and instance status checks `ok`.
7. **Update access**: updates Lima's `link.env` from inside Lima; the Mac
   updates its `link.env`, backs up `~/.ssh/config`, updates the `HostName`
   under `Host den-ec2`, runs `den link up`, fetches the new host public keys
   through Lima's `127.0.0.1:43222`, and replaces the alias entry in
   `~/.ssh/alex-den.known_hosts`. Backups are named `*.bak.<timestamp>`.
8. **Provision and bridge**: waits for `ssh den-ec2`, runs
   `den vm up ec2 --provision` (Docker, code inbox, browse relay unit, idle
   timer, Rex), and re-enables the Mac bridge if it was enabled.

On failure after detach, the script never terminates the old instance. It
prints the snapshot ID and, when the data volume is still `available`, the
exact `attach-volume` and `start-instances` rollback commands for the old
instance. After the new box is verified, terminate the old stopped instance
yourself (or use `--terminate-old` on a run you trust):

```sh
aws --profile <profile> --region <region> ec2 terminate-instances --instance-ids <old-instance-id>
```

The Idle-stop timer and `browse-relay.service` are reinstalled by provision;
things not on the data volume (OS packages, `/etc` changes, Docker images and
volumes, root disk old-home backup, SSH host keys) are new/disposable. Root
size must be large enough for those packages; the default keeps the old size.
Downtime is the stop + launch + attach + boot time (usually a few minutes)
plus snapshot time before the stop. Pairing persists on the data volume.

If you run the AWS script directly inside Lima:

```sh
limactl shell agent -- bash -s -- --dry-run < vm/ec2-replace.sh
```

The standalone script prints `KEY=value` lines and does not edit the Mac
files unless invoked through `den vm replace ec2`.

## Persistent home volume script

`vm/ec2-home-volume.sh` runs on the EC2 guest as root (`sudo`):

```sh
sudo bash vm/ec2-home-volume.sh status
sudo bash vm/ec2-home-volume.sh init /dev/nvme1n1 --yes [--force]
sudo bash vm/ec2-home-volume.sh mount /dev/nvme1n1 | UUID=... | LABEL=den-data [--force]
```

- `status` is read-only and fails if home is still on root, fstab is missing
  the UUID, or the guest symlink is wrong.
- `init` formats a whole, unmounted block device ext4 label `den-data`,
  copies the current root home (including `.ssh`) onto it, writes fstab,
  mounts and creates the symlink. Before any write it resolves symlinks and
  refuses a path that is not a block device, the root disk (also through a
  `/dev/disk/by-id` link), and a device with a mounted partition. Without
  `--force` it also refuses a device that holds a filesystem, a partition
  table or partitions; `--force` wipes them.
- `mount` adopts an existing data volume without formatting, adds fstab when
  missing, mounts and creates the symlink. Without `--force` it refuses to
  hide a non-empty root `/home/ubuntu`; replacement cloud-init always passes
  `--force`-equivalent behavior.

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
   `browse-relay.service` (`127.0.0.1:19988`) and enables lingering. Browser
   pairing stays in the user's home, so a persistent home volume keeps it
   across reboot and rebuild.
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
`~/.local/state/rex-vm/ec2-bridge.enabled`. It works in both access modes:
before it writes the marker, `vm/ec2-bridge.sh` checks the `den-ec2` alias by
the same rule as `den vm up ec2` (Lima `127.0.0.1:43222` by default, the Mac
tunnel `127.0.0.1:43226` for `DEN_EC2_ACCESS=mac-ssm`, see
[access.md](access.md)). `vm/vm-up.sh` runs the bridge loops
only while that marker exists. With no marker the loop only checks for the
file every 10 seconds: no ssh call, no log line and no state file is written.

| Parity feature | How |
| --- | --- |
| `code .` from EC2 | EC2 writes an absolute path to `~/.local/state/vm-open/requests`; the Mac validates it, limits the rate, logs it, and opens VS Code Remote-SSH with `vscode-remote://ssh-remote+den-ec2<path>` |
| Paired browser | Local forward tunnel: `ssh -N -L 127.0.0.1:19988:127.0.0.1:19988 den-ec2` with `ControlMaster=no` makes the Mac browser reach the EC2 browse relay on loopback 19988. When the marker is enabled, `vm-up.sh` stops a local `browse serve` listener so the forward can bind, and `ensure_relay` does not restart it. `--provision` installs `browse-relay.service` on EC2; pair the browser on EC2 once, and its state persists on the persistent home volume. Den does not copy the Mac relay token or any raw credential to EC2 |
| Dev server ports | `vm/ec2-port-mirror.sh` (started by the EC2 bridge loop) keeps one `rex forward new -L 127.0.0.1:<port>:127.0.0.1:<port>` per open EC2 TCP port in `1024-9999` on `127.0.0.1` or `0.0.0.0`. When it attaches, it first reads each terminal's current ports (`rex block ls --all -q`, then `rex block call -b ID ports`), because Rex sends no event for ports that were already open. Then it follows `rex -S den-ec2 events --json --all` for `terminal.ports_changed` and `block_closed`. It drops a forward only on a complete scan (`status` `ok`) or a closed block, never on a `partial` scan, which can miss ports. It skips `19988` and any port already held on the Mac; no polling. `bash vm/ec2-port-mirror.test.sh` proves these rules with a stub `rex`. High ports or unusual ports need an explicit `ssh -fN -L` forward. |
| Rex SSH | Rex connects with `ssh://den-ec2`. `--provision` tries `rex server install ssh://den-ec2 --label ec2 --yes`; if the CLI is absent, add the remote host by hand |

The den owns `~/.local/bin/code` on the EC2. `vm-up` repairs it on each bridge
connect, and a replaced file is kept as `code.bak.<stamp>`. Always use the
`den-ec2` alias, never the raw IP.

`den vm down ec2` disables the marker first. `vm/vm-up.sh` owns its bridge
child processes and stops only those direct children when the marker goes
away. `vm/ec2-bridge.sh disable` removes the marker and never kills a PID read
from a state file, so a stale PID cannot hit an unrelated process. The bridge
never forwards an SSH agent. A live tunnel is an SSH process that must not
use the Mac alias's `ControlMaster=auto`; without `-o ControlMaster=no` the
forward attaches to the control master and disappears when the master expires.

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
| `den vm rebuild` | Lima only; EC2 replacement is `den vm replace ec2` around a persistent data volume |
| Preflight logins (`gh`, `ob`, Claude Remote Control) | Lima preflight only; on EC2 run them by hand in `den vm shell ec2` |
| Full Linux Den phases, Homebrew, Obsidian, claude-rc, harness | Not installed automatically on EC2; set up manually if needed. EC2 setup writes no privilege policy, kernel packages or zram |
| Mac keys and tokens | No root CA private key, no bulk API keys, no `.secrets`, no relay token, no AWS credentials on EC2 |
| Browser pairing | EC2 relay `browse-relay.service` with Mac local forward; pair on EC2 once; state persists on data volume, never copied from the Mac by Den |
| Root disk data | OS packages, `/etc` changes, root SSH host keys and `/var/lib/docker` are disposable; back up Docker data separately if needed |
| Autostart | No Mac login agent starts EC2. Only `den vm up ec2` starts it. `vm-up.sh` bridge loops run only while the opt-in marker exists and write nothing when opted out |
| Idle stop | Active terminal, session, user job, container or non-exempt user listener keeps it awake; new boot resets the 60-minute clock; wake/unknown keeps |

## Verify

Isolated checks (no AWS, no live host, no power commands):

```sh
bash vm/ec2-idle.test.sh
bash -n lib/ec2.sh lib/vm.sh vm/ec2*.sh vm/vm-up.sh
git diff --check
```

Live checks once the instance, link and SSH alias exist:

```sh
den link status                  # Lima SSM listener 127.0.0.1:43222
den vm status ec2                # checks account/region/instance/Name/IP, tunnel, ssh, bridge, idle
den vm replace ec2 --dry-run     # validates replacement plan without changing anything
ssh den-ec2 'sudo bash ~/.local/share/den/vm/ec2-home-volume.sh status'
den vm up ec2 --provision        # opt-in setup; prints dry idle check at the end
den vm shell ec2                 # then: systemctl list-timers den-ec2-idle.timer
sudo /usr/local/lib/den/ec2-idle.sh check
```

## Code map

| Path | Role |
| --- | --- |
| `lib/ec2.sh` | Link config as data, checks, `den vm ... ec2` commands including explicit `replace`, Lima AWS CLI calls |
| `lib/vm.sh` | Routes `den vm <sub> ec2` to `lib/ec2.sh`; Lima paths unchanged |
| `vm/ec2-home-volume.sh` | On-EC2 data-volume status/init/mount helper and guest symlink |
| `vm/ec2-replace.sh` | Lima-side AWS replacement orchestrator (snapshot, stop, detach, launch, attach, rollback hints) |
| `vm/ec2-provision.sh` | Opt-in guest setup on EC2; Docker, code inbox, browse relay, idle timer; no privilege/kernel/credential copy |
| `vm/browse-relay.service` | EC2 user service running `browse serve` on loopback 19988 |
| `vm/ec2-bridge.sh` | Enables/disables/shows the Mac bridge marker for `vm-up.sh`; no PID-file kills |
| `vm/ec2-port-mirror.sh` | Rex event-driven EC2 dev-port mirror `1024-9999` on Mac loopback; skips 19988 and busy local ports |
| `vm/vm-up.sh` | Runs opt-in EC2 code inbox and browse local forward loops; idle when opted out |
| `vm/ec2-idle.sh` | Decision rule, precise activity detection, boot reset, identity guard, dry check, guarded poweroff |
| `vm/den-ec2-idle.service` | systemd oneshot running `/usr/local/lib/den/ec2-idle.sh run` |
| `vm/den-ec2-idle.timer` | 5-minute timer on EC2 |
| `vm/ec2-idle.test.sh` | Isolated contract test for `decide` |
