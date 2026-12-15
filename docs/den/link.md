# Den link: private Lima to EC2 services

Den link gives the Linux Lima guest a private path to selected loopback TCP dev
services on EC2, in both directions. It is on demand: no share is active until
`den link share` asks for one. Lima owns the SSM transport and the restricted
SSH tunnel. The Mac runs no AWS tunnel and no relay process.

Decision, 2026-12-14: the link is independent of the Mac. The Mac delegates
commands to Lima and can use the raw transport for operator SSH, but it does
not carry service traffic. Agents create and revoke allowlisted service
forwards with `den link share` and `den link unshare`, with no prompt.

```mermaid
flowchart LR
  LS[Lima service 127.0.0.1:src] -->|ssh -R bind dest on EC2| SSHT[Lima ssh control master]
  SSHT -->|SSM host=EC2 port 22 local 43222| TUN[127.0.0.1:43222]
  TUN -->|SSM jump managed node| EC2SSH[EC2 sshd port 22]
  EC2SSH -->|permitlisten dest| ES[EC2 listener 127.0.0.1:dst]
  EC2SSH -->|permitopen src| ESVC[EC2 service 127.0.0.1:src]
  SSHT -->|ssh -L bind dest on Lima| LL[Lima listener 127.0.0.1:dst]
  LL --> ESVC
```

## Host that runs each command

| Command | Host that executes it | What it does |
| --- | --- | --- |
| `den link check [CONFIG]` | Current host, plain file check | Validates a services allowlist. No network or AWS call. Default is `~/.config/den/services.conf` on this host. |
| `den link transport` | Linux Lima guest | Foreground SSM tunnel only. It does not read `services.conf`. |
| `den link up` | Linux Lima guest | Validates config, installs managed user units, enables linger, and starts transport and control master. |
| `den link down` | Linux Lima guest | Stops and disables both units, clears share state, and closes the control master. |
| `den link share PEER SOURCE [DEST]` | Linux Lima guest | Adds or refreshes one temporary allowlisted forward. Non-interactive. |
| `den link unshare PEER SOURCE [DEST]` | Linux Lima guest | Revokes one matching forward, or all forwards for that peer and source when DEST is omitted. Non-interactive. |
| `den link status` | Linux Lima guest | Prints host, unit state, allowlist state, target summary, and each active share with expiry. |

On the Mac, `transport`, `up`, `down`, `share`, `unshare`, and `status` delegate
through `limactl shell` to the Linux Lima guest. Delegation refuses to start a
stopped VM. `den link check` runs on the current host because it reads one file.
`den link up`, `den link transport`, and `den link share` never call
`aws ec2 start-instances` or any other cloud start action.

Every command reads only user-owned config files and never sources them.

## Files and state

| Path | Role |
| --- | --- |
| `lib/link.sh` | `den_cmd_link`: CLI dispatch, Mac delegation to Lima, Bash 3.2 |
| `vm/link.sh` | Linux guest side: validation, transport, share state, control master, units |
| `vm/den-link-transport.service` | systemd user unit for the SSM transport only |
| `vm/den-link.service` | systemd user unit for the SSH control master and expiry loop |
| `vm/link.test.sh` | Allowlist guard, run with `bash vm/link.test.sh` |
| `docs/den/link.md` | This guide |
| `~/.config/den/link.env` | User-only target config, mode 600, parsed, never sourced |
| `~/.config/den/services.conf` | User-only named allowlist, mode 600, parsed, never sourced |
| `~/.local/state/den-link/shares` | On-demand state, mode 600, one line per share: `name peer src dst expiry-epoch` |
| `~/.local/state/den-link/active` | Applied forward key list, mode 600, used for stale cleanup |
| `~/.local/state/den-link/control.sock` | SSH ControlMaster socket, mode 600 under state dir 700 |
| `~/.local/share/den-link/link.sh` | Installed copy used by the systemd units |
| `~/.config/systemd/user/den-link*.service` | Installed managed user units |

## Named allowlist: `~/.config/den/services.conf`

The allowlist names the only services that `share` can activate. It is
user-only, parsed, never sourced. Each rule has four whitespace-separated
fields:

```text
name lima|ec2 source_port destination_port
```

| Field | Rule |
| --- | --- |
| `name` | Unique service label. Starts with a letter or digit. Only `A-Z a-z 0-9 _ . -` allowed. |
| `peer` | Exactly `lima` or `ec2`. This is the side where the service listens. |
| `source_port` | Loopback TCP port on `peer`, integer 1024 to 9999. |
| `destination_port` | Loopback TCP port on the other side, integer 1024 to 9999. |

Example:

```text
api lima 3000 4000
web ec2 5000 8080
```

- `api lima 3000 4000`: service `api` listens on Lima `127.0.0.1:3000`. When
  shared, the SSH control master adds `-R 127.0.0.1:4000:127.0.0.1:3000`, so
  EC2 can reach it at `127.0.0.1:4000`.
- `web ec2 5000 8080`: service `web` listens on EC2 `127.0.0.1:5000`. When
  shared, Lima adds `-L 127.0.0.1:8080:127.0.0.1:5000`, so Lima can reach it at
  `127.0.0.1:8080`.

Blank lines and full-line `#` comments are ignored. At least one rule is
required for `check` and `share`. `share` matches one rule by peer, source port,
and optional destination port. If you omit DEST and several rules match, the
command fails and asks for DEST. If a rule is not in the allowlist, `share`
fails.

The validator rejects:

| Rejection | Reason |
| --- | --- |
| Empty config, wrong field count, unknown peer, non-numeric port | Malformed rule |
| Port below 1024 or above 9999 | Range guard; port 22 and privileged ports stay out |
| Service name starting with `-` or containing shell metacharacters | Argument and shell injection guard |
| Duplicate service name | Ambiguous allowlist |
| Duplicate destination port on the same peer | Two listeners cannot bind the same loopback port |
| Port cycle on one peer or across peers, for example `lima 3000 4000` with `lima 4000 3000` or `ec2 4000 3000` | Forwarding loop guard |

`share` and `unshare` also reject an unknown peer, non-numeric port, port outside
1024-9999, or a leading `-` argument. There is no wildcard peer, no `all`, and
no full SSH mode. The user chooses named service access from the allowlist.

## User-only target config: `~/.config/den/link.env`

The file must be a regular file owned by the current user with no group or
other permissions (`chmod 600`). It is parsed line by line, never sourced or
evaluated. Unknown keys, duplicate keys, missing keys, unmatched quotes, empty
values, and shell metacharacters are rejected.

| Key | Required value |
| --- | --- |
| `DEN_AWS_PROFILE` | AWS CLI profile name in Lima, for example `den-link` |
| `DEN_AWS_REGION` | AWS region, for example `us-east-1` |
| `DEN_EC2_IP` | Private RFC1918 IPv4 address of `DEN_EC2_INSTANCE_ID` |
| `DEN_SSM_JUMP` | SSM managed jump instance ID (`i-...` or `mi-...`) |
| `DEN_EC2_INSTANCE_ID` | Target EC2 instance ID (`i-...`) |
| `DEN_AWS_ACCOUNT_ID` | 12 digit AWS account ID for the identity check |

Example with placeholders only. Put real values only in Lima's `link.env`, mode
600, never in the repo.

```sh
DEN_AWS_PROFILE=den-link
DEN_AWS_REGION=<region>
DEN_EC2_IP=<private-ipv4>
DEN_SSM_JUMP=<i-or-mi-jump-id>
DEN_EC2_INSTANCE_ID=<i-ec2-instance-id>
DEN_AWS_ACCOUNT_ID=<12-digit-account-id>
```

Before the transport, control master, or share starts, `vm/link.sh` checks the
real AWS values. `aws sts get-caller-identity` must return
`DEN_AWS_ACCOUNT_ID`. `aws ec2 describe-instances` for
`DEN_EC2_INSTANCE_ID` must return `DEN_EC2_IP` as the private IP and state
`running`. A stopped or mismatched instance fails with a fix message. Den never
starts or stops an EC2 instance.

`unshare` does not call AWS. Revocation must still work when AWS is down or the
config changed. `unshare` only needs the local state and control socket.

## On-demand shares: `share`, `unshare`, and status

The default is empty: `den link status` prints `shares: none (empty default)`
until a `share` runs. `share` activates only a rule already in `services.conf`:

```sh
den link share lima 3000
den link share ec2 5000 8080
den link share lima 3000 --ttl 600
den link unshare lima 3000
den link unshare ec2 5000 8080
den link status
```

Rules for `share`:

- It is non-interactive. It never prompts and never edits `services.conf`.
- The default TTL is 3600 seconds. Use `--ttl SECONDS` or `DEN_LINK_TTL` to
  change it. Minimum is 1 second, maximum is 604800 seconds (7 days).
- If the same share exists, `share` refreshes its expiry instead of adding a
  duplicate listener.
- If the SSH control master is not running, `share` starts the managed units
  first. If transport or EC2 refuses the port, `share` rolls the state back and
  exits nonzero.
- `unshare` removes every matching share for `PEER SOURCE`, or only the matching
  `DEST` when given. It cancels the active forward and exits 0 when the share
  is already absent.
- Shares auto-expire. The `den-link.service` supervisor checks state every
  `DEN_LINK_EXPIRE_INTERVAL` seconds (default 5), removes expired entries, and
  cancels their active forwards. A stale share whose allowlist rule disappeared
  is also removed. A malformed state line is dropped. Restarting the SSH
  master clears all active forwards and reapplies only unexpired, allowlisted
  shares.

`den link status` shows each live share with its service name, direction, local
loopback ports, expiry, and `active` or `pending` state. Typical output:

```text
host: Linux Lima guest (commands run here; Mac delegates through limactl)
transport: active (den-link-transport.service, enabled)
forwards: active (den-link.service, enabled)
allowlist: 2 allowed services (/home/<user>/.config/den/services.conf)
target: <instance-id> -> <private-ipv4> via <jump-id> (<region>)
share: api peer=lima 127.0.0.1:3000 -> 127.0.0.1:4000 expires-in=3588s active
```

## Protect active sessions during changes

`share`, `unshare`, and the expiry loop never restart `den-link-transport.service`.
The SSM transport session stays up across all share changes. The SSH control
master (`den-link.service`) stays up too. `share` and `unshare` add or cancel
one forward with `ssh -O forward` and `ssh -O cancel` over the existing control
socket. Other active forwards on the same master keep working. `den link up`
uses `systemctl --user start`, never `restart`, so it also keeps an active
transport session. Only `den link down` stops the transport and closes the
master.

## Transport without services

`den link transport` runs only the foreground SSM tunnel. It does not read
`services.conf`, so it works before any allowlist exists. It reads and
validates `link.env`, then runs:

```sh
aws ssm start-session \
  --target "$DEN_SSM_JUMP" \
  --document-name AWS-StartPortForwardingSessionToRemoteHost \
  --parameters '{"host":["'"$DEN_EC2_IP"'"],"portNumber":["22"],"localPortNumber":["43222"]}' \
  --profile "$DEN_AWS_PROFILE" \
  --region "$DEN_AWS_REGION"
```

Lima listens on `127.0.0.1:43222`, which is above Lima's 1024-9999 port mirror,
so the transport is not mirrored to the Mac. The tunnel goes through the
existing SSM managed jump to private EC2 port 22.

An operator on the Mac can use this transport for SSH through Lima's SSH stdio
forward. It needs no Mac side AWS tunnel and no `services.conf`:

```sshconfig
Host den-ec2
  HostName 127.0.0.1
  User <ec2-user>
  IdentityFile ~/.ssh/<mac-ec2-key>
  HostKeyAlias <instance-id>
  ProxyCommand ssh -W 127.0.0.1:43222 lima-agent
```

`ssh -W 127.0.0.1:43222 lima-agent` carries only bytes to EC2 port 22. It uses
no service rule. This operator path is not the agent service path. Agents use
`den link share` and get only named allowlisted loopback services, not an SSH
shell on either VM.

## Setup: restricted endpoint and scopes

Do these steps once per EC2 host and once per Lima guest. Replace every
placeholder with your own values. Keep real account IDs, instance IDs, IPs,
private keys, and public keys out of this repo.

Provision the restricted endpoint only over an existing approved host
connection, such as the current SSM Session Manager admin session or the
existing private admin path. Den itself never edits sshd, authorized_keys,
security groups, IAM, or firewall rules. Do not open a new public path. Do not
make live changes from a Den/Harness request.

### 1. EC2 restricted endpoint

On EC2, over the approved connection, create a dedicated `den-link` user with
no shell login:

```sh
sudo useradd --system --create-home --shell /usr/sbin/nologin den-link
sudo usermod -p '*' den-link
sudo install -d -m 700 -o den-link -g den-link /home/den-link/.ssh
```

`useradd --system` leaves the password field locked (`!`), and OpenSSH rejects a
locked account before key auth. `usermod -p '*'` clears the lock without
allowing password login; `PasswordAuthentication no` stays set.

Add an sshd drop-in at `/etc/ssh/sshd_config.d/90-den-link.conf`. Keep password
login off and keep remote forwarding on loopback only:

```text
Match User den-link
  PubkeyAuthentication yes
  PasswordAuthentication no
  KbdInteractiveAuthentication no
  AllowTcpForwarding yes
  GatewayPorts no
  AllowAgentForwarding no
  AllowStreamLocalForwarding no
  X11Forwarding no
  PermitTTY no
  ForceCommand /usr/sbin/nologin
```

Check with `sudo sshd -t` and reload sshd only after the test passes. The EC2
security group and network ACL must allow TCP 22 to the private EC2 instance
only from the SSM jump path. Do not open port 22 to the internet for this link.

In Lima, generate one dedicated key pair. Do not reuse a personal or admin key:

```sh
ssh-keygen -t ed25519 -N '' -f ~/.ssh/den-link-ed25519
chmod 600 ~/.ssh/den-link-ed25519
cat ~/.ssh/den-link-ed25519.pub
```

Put one line in `/home/den-link/.ssh/authorized_keys`, owned by `den-link`, mode
600. The options restrict the key to port forwarding only, disable shell, PTY,
agent and X11 forwarding, and limit each port in the full allowlist.

For every allowlist rule with peer `lima`, add
`permitlisten="127.0.0.1:<destination_port>"`. For every allowlist rule with
peer `ec2`, add `permitopen="127.0.0.1:<source_port>"`.

Example for `api lima 3000 4000` and `web ec2 5000 8080`:

```text
restrict,port-forwarding,permitlisten="127.0.0.1:4000",permitopen="127.0.0.1:5000",command="/bin/false" ssh-ed25519 <lima-key-public> den-link
```

Regenerate this line only for an allowlist change, using the approved host
connection. Every share in the allowlist is then allowed on EC2 without another
endpoint change. Keep the key scopes equal to the allowlist. A remote listen
outside `permitlisten` fails in `share` and rolls back. A local target outside
`permitopen` can bind its Lima listener, but EC2 denies every connection to
that target, so the service never receives traffic.

`restrict` disables PTY, agent, X11, user rc and forwarding first.
`port-forwarding` re-enables only TCP forwarding, then `permitlisten` and
`permitopen` limit it to explicit loopback ports. `command="/bin/false"` and
the `nologin` shell deny an unrestricted login. Lima never gets a shell on EC2,
and EC2 never gets a shell on Lima.

### 2. Pin the EC2 host key in Lima

Write `~/.ssh/den-link-known_hosts` in Lima with mode 600. Store the EC2 host
key under the alias `DEN_EC2_INSTANCE_ID`, because the ssh client uses
`HostKeyAlias` equal to the instance ID:

```text
<instance-id> ssh-ed25519 <ec2-host-public-key>
```

Get the host key from a trusted path, such as the EC2 console or the existing
approved admin connection, and compare the fingerprint before writing the file.
Never accept a key learned on first use over the tunnel. Den runs ssh with
`StrictHostKeyChecking=yes`, `UserKnownHostsFile=~/.ssh/den-link-known_hosts`,
`GlobalKnownHostsFile=/dev/null`, `UpdateHostKeys=no`, `-F /dev/null`, and the
dedicated key only.

### 3. SSM jump and AWS scopes in Lima

The SSM jump must be an online SSM managed node with an instance role that
allows Session Manager, for example `AmazonSSMManagedInstanceCore`. The jump
must reach the private EC2 address on TCP 22. Lima needs AWS CLI v2 and the
Session Manager plugin.

Create a Lima profile such as `den-link` with credentials, SSO, or a role that
grants only the validation and session actions Den uses. Example IAM policy
with placeholders:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "ValidateIdentity",
      "Effect": "Allow",
      "Action": "sts:GetCallerIdentity",
      "Resource": "*"
    },
    {
      "Sid": "ValidateDestination",
      "Effect": "Allow",
      "Action": "ec2:DescribeInstances",
      "Resource": "*"
    },
    {
      "Sid": "StartPortForwardOnly",
      "Effect": "Allow",
      "Action": "ssm:StartSession",
      "Resource": [
        "arn:aws:ssm:<region>:<account-id>:document/AWS-StartPortForwardingSessionToRemoteHost",
        "arn:aws:ec2:<region>:<account-id>:instance/<jump-instance-id>"
      ]
    },
    {
      "Sid": "EndOwnSessions",
      "Effect": "Allow",
      "Action": "ssm:TerminateSession",
      "Resource": "arn:aws:ssm:<region>:<account-id>:session/*"
    }
  ]
}
```

The policy has no EC2 start or stop actions. Put AWS credentials only in
Lima's AWS config or SSO cache, never in `link.env` and never in this repo.

### 4. Write config and start

In Lima:

```sh
install -d -m 700 ~/.config/den
# Edit ~/.config/den/link.env and ~/.config/den/services.conf, then:
chmod 600 ~/.config/den/link.env ~/.config/den/services.conf
chmod 600 ~/.ssh/den-link-ed25519 ~/.ssh/den-link-known_hosts
den link check ~/.config/den/services.conf
den link up
den link share lima 3000
den link status
den link unshare lima 3000
```

`den link up` copies `vm/link.sh` to `~/.local/share/den-link/link.sh` and
installs `den-link-transport.service` and `den-link.service` in
`~/.config/systemd/user/`. It enables linger and both units with
`systemctl --user enable` and `systemctl --user start`. The units restart on
failure and start again at boot through `default.target` while linger is on.
The default forward set is empty. `den link share` also starts the units when
they are not running, so an agent can share without a prior `up`. Logs:

```sh
journalctl --user -u den-link-transport.service -u den-link.service -f
```

Stop and disable the managed services and clear all shares with:

```sh
den link down
den link status
```

## Security rules and limits

| Rule | Why |
| --- | --- |
| Parse `link.env`, `services.conf`, and share state, never source them | A file in the guest can hold shell text; parsing keeps it data |
| Require user-only mode and owner on config, keys, known_hosts, and state | Other users cannot change the link target, allowlist, or shares |
| Require RFC1918 `DEN_EC2_IP` and check STS account plus EC2 describe match | A changed config cannot point the transport at another account or host |
| Require state `running`; never call a cloud start action | The link never creates or wakes compute |
| Dedicated restricted key on EC2, `restrict,port-forwarding`, `permitopen`, `permitlisten`, `command="/bin/false"`, `nologin` | No shell login on EC2, no reach to unlisted ports |
| Pinned host key under `HostKeyAlias` equal to `DEN_EC2_INSTANCE_ID` | No trust on first use through the SSM path |
| Explicit peer `lima` or `ec2`, explicit `127.0.0.1` bind and target, ports 1024-9999, no wildcard | Only explicit loopback TCP services cross the link |
| `share` requires an allowlist rule and matches its direction and ports | The user chooses named service access, not full SSH between VMs |
| Transport local port 43222 | Above Lima's 1024-9999 mirror, so it stays inside Lima |
| Share and unshare use the control master; never restart transport | Active SSM sessions are protected from dropped connections |
| Shares have expiry, supervisor prunes stale entries, `down` clears state | No permanent or leaked forwards |
| Mac delegates to Lima and never runs an AWS tunnel | No Mac relay process; Mac SSH uses transport only |
| No account values, IPs, or keys in the repo | Config stays user-only in Lima |

What not to do:

- Do not add a public bind address or `GatewayPorts yes`.
- Do not reuse `den-link-ed25519` for SSH login or another host.
- Do not put AWS keys in `link.env`, `services.conf`, or share state.
- Do not add `ssm:StartSession` for a document other than the port-forwarding document.
- Do not edit `authorized_keys` or sshd from a share request; use the approved host connection for provisioning only.
- Do not run `den link up` expecting it to start a stopped EC2 or Lima VM.
- Do not edit `vm/link.test.sh` to accept a new rule without changing this guide and `vm/link.sh` together.

## Verification

```sh
bash vm/link.test.sh
shellcheck lib/link.sh vm/link.sh
bash -n lib/link.sh
bash -n vm/link.sh
git diff --check
```

Expected: `PASS link config check (20 cases)` and exit 0 from every command.
A live duplex check needs a disposable Linux localhost or EC2 target with the
restricted endpoint above. Without live AWS, prove config validation and the
local SSH loopback path with a disposable Linux host.
