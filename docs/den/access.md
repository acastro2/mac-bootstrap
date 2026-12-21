# Den EC2 Mac access (Lima-free option)

Den can connect the Mac to the private EC2 workstation without Lima or `den link`.
This is an opt-in access mode. The default EC2 provider keeps the existing Lima
route for Mac AWS calls and the Lima SSM tunnel. Clients never hold AWS
configuration: SSH, Rex, the editor and the browser use only the `den-ec2` SSH
alias, so a future broker mode can remove the Mac AWS profile without changing
any client.

Decision, 2026-12-14: Mac access is independent of Lima when
`DEN_EC2_ACCESS=mac-ssm` is set in the Mac's 0600 `~/.config/den/link.env`.
The independent Lima guest link (`den link`) stays for VM-to-VM dev services.
A future `DEN_EC2_ACCESS=broker` mode is documented here but is not implemented;
setting it fails closed.

```mermaid
flowchart LR
  M[Mac clients: ssh, Rex, editor, browser] -->|ssh den-ec2 alias| A[Pinned den-ec2 SSH alias]
  A -->|127.0.0.1:43226| T[User SSM tunnel on Mac]
  T -->|existing SSM jump to EC2 private IP:22| E[EC2 workstation]
  M2[den desktop up|down|status] -->|Mac AWS CLI| AWS[AWS identity, describe, explicit start/stop only]
  T -->|aws ssm start-session, current user| AWS
  B[Future broker: no user AWS profile] -.->|short-lived private connection| A
  B -.->|server-side AWS role| AWS
  L[Lima guest] -->|den link only for VM-VM dev services| E
```

## Access modes

| `DEN_EC2_ACCESS` in `~/.config/den/link.env` | Status | Mac AWS CLI and profile | Mac SSH alias | Use |
| --- | --- | --- | --- | --- |
| absent or `lima` | Default, existing behavior | Not used for provider calls; AWS calls run in Lima over `ssh lima-agent` | `ProxyCommand ssh -W 127.0.0.1:43222 lima-agent` | Existing EC2 provider plus Lima `den link` |
| `mac-ssm` | Implemented | Required on the Mac for provider calls and the SSM tunnel | `HostName <DEN_EC2_IP>` and `ProxyCommand` to `127.0.0.1:43226`, no Lima | Mac-only access, no Lima and no `den link` |
| `broker` | Not implemented, fails closed | None for end users in the future mode | Same `den-ec2` alias pointed at a short-lived private connection | Future portal/app identity and backend owner authorization |

Any other value is rejected by `den_ec2_config_load`. `DEN_EC2_ACCESS=broker`
is rejected now because there is no broker backend and den does not fake one.

## Mac link config: `~/.config/den/link.env`

The Mac link config must be a regular file, not a symlink, owned by the current
user, with no group or other permissions (`chmod 600`). Den parses it line by
line as data and never sources it. The file has no credentials, private keys or
tokens. It holds only target identifiers and the access mode.

```sh
DEN_EC2_ACCESS=mac-ssm
DEN_AWS_PROFILE=<aws-profile-on-the-mac>
DEN_AWS_REGION=<aws-region>
DEN_EC2_IP=<private-ipv4>
DEN_SSM_JUMP=<jump-instance-id>
DEN_EC2_INSTANCE_ID=<ec2-instance-id>
DEN_AWS_ACCOUNT_ID=<12-digit-account-id>
```

`DEN_EC2_NAME` is optional and defaults to `den-ec2`. `DEN_SSM_JUMP` is optional
and may be omitted or empty when `DEN_EC2_ACCESS=mac-ssm`. A non-empty value
must be a valid token. Use private RFC1918 IPv4 for `DEN_EC2_IP`. Den never edits
`~/.ssh/config` and never writes AWS credentials.

## `DEN_EC2_ACCESS=mac-ssm` behavior

### Binaries and PATH

On the Mac, den looks for `aws` and `session-manager-plugin` in the caller's
`PATH`, then `$HOME/.local/bin`, then `/opt/homebrew/bin`. In the Lima guest,
the provider AWS calls add `$HOME/.local/bin` and `/home/linuxbrew/.linuxbrew/bin`
to `PATH`. Missing Mac binaries fail with a clear message. `den desktop up`
checks both binaries before it starts a tunnel.

### Provider calls on the Mac

With `DEN_EC2_ACCESS=mac-ssm`, `lib/ec2.sh` runs `aws` directly on the Mac for
identity, instance inspection and the explicit start/stop actions. It does not
call `ssh lima-agent` for provider calls.

Checks match the existing link contract:

| Check | How |
| --- | --- |
| Config owner and mode | Regular non-symlink file owned by you, no group or other bits |
| AWS identity and account | `aws sts get-caller-identity` account equals `DEN_AWS_ACCOUNT_ID` |
| Region and AZ | `--region DEN_AWS_REGION` and instance AZ starts with that region |
| Instance | `describe-instances --instance-ids DEN_EC2_INSTANCE_ID` exists |
| Instance name | `Name` tag equals `DEN_EC2_NAME` (default `den-ec2`) |
| Private IP | `PrivateIpAddress` equals `DEN_EC2_IP` |

The provider has only `start-instances` and `stop-instances`. `den vm up ec2`
is the only explicit start path and only runs when you type `ec2` on a stopped
or stopping instance. `den desktop up` never calls a start or stop action.

### User SSM tunnel on `127.0.0.1:43226`

`den desktop up` starts this user process in the background:

```sh
aws ssm start-session \
  --target "$DEN_SSM_JUMP" \
  --document-name AWS-StartPortForwardingSessionToRemoteHost \
  --parameters '{"host":["<DEN_EC2_IP>"],"portNumber":["22"],"localPortNumber":["43226"]}' \
  --profile "$DEN_AWS_PROFILE" \
  --region "$DEN_AWS_REGION"
```

The session goes through the existing SSM managed jump to the EC2 private IP on
port 22 and listens only on Mac loopback `127.0.0.1:43226`. It runs as the
current user, with no sudo, no root service and no Lima dependency. Den writes
the tunnel log and state only under `~/.local/state/den/desktop` (directory mode
700, files mode 600).

### Jump host auto-discovery

The SSM jump host rotates daily (a GitHub Actions job terminates it and starts a
replacement). The live host has the EC2 `Name` tag
`PR-USE2-BUILDER-TOOLS-SSMJUMP-VM01`.

Before `den desktop up` starts an SSM session (`lib/desktop.sh`,
`den_desktop_resolve_jump`), den checks the SSM `PingStatus` of `DEN_SSM_JUMP`:

- If `DEN_SSM_JUMP` is set and its `PingStatus` is `Online`, den uses it.
- Otherwise den finds running EC2 instances in `DEN_AWS_REGION` with Name tag
  `PR-USE2-BUILDER-TOOLS-SSMJUMP-VM01` that also report SSM `PingStatus` `Online`,
  and picks the newest `LaunchTime` (a tie takes one id deterministically). It sets
  `DEN_SSM_JUMP` to that id for this run only and logs the change. It never
  rewrites `~/.config/den/link.env`.
- If no such instance is found, or the AWS lookups fail, `den desktop up` fails
  with a clear error naming the tag and the region, and it starts no session.

You do not need to update `DEN_SSM_JUMP` in `link.env` after a rotation.

### Pinned `den-ec2` SSH alias

The Mac SSH alias stays the only client interface. For `mac-ssm`, add this once
to `~/.ssh/config` with your own values:

```sshconfig
Host den-ec2
  HostName <DEN_EC2_IP>
  User ubuntu
  IdentityFile ~/.ssh/<mac-ec2-key>
  ForwardAgent no
  ServerAliveInterval 15
  ServerAliveCountMax 3
  ProxyCommand nc 127.0.0.1 43226
```

`ServerAliveInterval 15` and `ServerAliveCountMax 3` make a dead tunnel fail SSH in about 45 s instead of hanging.

Den validates the alias with `ssh -G den-ec2`:

- `hostname` must equal `DEN_EC2_IP`.
- `proxycommand` must point at loopback `127.0.0.1:43226` (space or colon form).
- The proxy command must not use `lima-agent` or `limactl`.

Den never edits `~/.ssh/config`. Keep the EC2 host key in the Mac known hosts
under your normal SSH policy; do not copy keys or known-hosts files from Lima.

Clients use only the alias:

| Client | Connection | Needs AWS credentials on Mac? |
| --- | --- | --- |
| Plain SSH | `ssh den-ec2` | No; the alias and tunnel are enough |
| Rex | Add Remote Host `ssh://den-ec2` | No |
| VS Code | Remote-SSH to `den-ec2`, URI `vscode-remote://ssh-remote+den-ec2<path>` | No |
| Paired browser | `ssh -N -L 127.0.0.1:19988:127.0.0.1:19988 den-ec2` | No; browser authentication on EC2 stays separate |

No client reads `~/.config/den/link.env`, runs `aws`, or uses an AWS profile.
Tunnel ownership and the `den-ec2` alias are separate from client configuration,
so the future `broker` mode keeps the same clients and alias.

### `den desktop up`, `down`, `status`

| Command | What it does |
| --- | --- |
| `den desktop up` | Validates config, mode, binaries, alias, AWS identity and instance checks. Requires state `running`; if stopped it fails and never starts EC2. Reuses a healthy owned tunnel, or stops a stale owned tunnel and starts a new SSM tunnel with bounded retries. Waits for loopback 43226 and `ssh den-ec2 true` within `DEN_DESKTOP_TIMEOUT` seconds (default 30) and `DEN_DESKTOP_ATTEMPTS` tries (default 3). Cleans up its own process on failure. |
| `den desktop down` | Stops only the tunnel process group den started. Sends TERM, waits a bounded time, then KILL only after re-checking ownership. Removes its state files. Never stops the EC2 instance and never kills an unrelated process. |
| `den desktop status` | Read-only. Prints config, process ownership, AWS checks, tunnel state on 127.0.0.1:43226, alias state, SSH reachability and log path. Creates no files and starts or kills nothing. |
| `den desktop help` | Usage text. |

When the EC2 bridge is enabled (`~/.local/state/rex-vm/ec2-bridge.enabled`),
the vm-up login agent probes the tunnel `127.0.0.1:43226` for an `SSH-2.0`
banner every 5 s. Two failed probes in a row, or a dead PID in `ssm.pid`, run
`den desktop up` once, bounded to 120 s, and log the result. A failed heal
waits 300 s before the next heal attempt; probes continue. Heal success
restarts the bridge `ssh -L` forward at once. A dead or stalled tunnel is
detected in about 10 s and heals at once; VS Code Remote-SSH reconnects by
itself because its server waits up to 3 h for the client.

If a heal fails, vm-up runs `aws sts get-caller-identity --profile
$DEN_AWS_PROFILE` (profile read from `~/.config/den/link.env` as data). When
that fails with SSO expiry text ("Token has expired", "Error loading SSO
Token", "SSO session", or "refresh failed"), vm-up runs the
`aws-sso-login` login script once with `--profile` and `--timeout 180`,
bounded to 200 s, and appends its output to `ec2-bridge.log`. Login success
logs `ec2: sso renew: ok` and retries the heal on the next loop pass. Login
failure or timeout logs `ec2: sso renew: failed (...)`; a missing bun or
login script logs `ec2: sso renew: unavailable (...)`. On either failure,
vm-up sends one macOS notification ("Den EC2") telling you to run
`aws sso login` and then `den desktop up`, and waits 3600 s before trying the
login again. The notification fires at most once per expiry episode; a
successful probe or heal resets the episode. Any other heal failure keeps
the plain 300 s backoff. Overrides: `DEN_SSO_LOGIN` sets the login script
path (default `~/.agents/skills/aws-sso-login/scripts/login.ts`), and
`DEN_BUN` sets the bun binary (default: `bun` on PATH, then the mise shim,
then the newest mise bun install). `den desktop` itself still installs
nothing to autostart.

Process ownership rules:

- State is `ssm.pid` plus `ssm.tag` in `den_desktop_state_dir` (default
  `~/.local/state/den/desktop`).
- A process belongs to den only when its PID is alive, the process UID matches
  the current user, and its command line contains the unique
  `den-desktop-tag:<tag>` from this launch.
- A stale PID, a PID with a mismatched tag, or a PID owned by another user is
  never signaled. Den only clears its own state files.
- If `127.0.0.1:43226` is already listening and no owned tunnel owns it, `up`
  fails closed and leaves the listener alone.
- The tunnel wrapper runs in its own session/process group when `setsid` is
  available. Den kills only that process group after it proves ownership.
- No launch agent, login item, shell rc hook or EC2 autostart is installed.
  Nothing starts EC2 on login or on a timer. `den desktop up` also never starts
  or stops EC2.
- No login material is copied. Den never copies `~/.aws`, SSH private keys,
  tokens, API keys or relay tokens to EC2 or Lima, and never forwards an SSH
  agent.

Lima agent and a Lima VM are not needed for `den desktop up`, `down`, `status`,
SSH, Rex, VS Code or the browser local forward. The independent `den link`
remains a separate Lima guest transport for VM-to-VM dev services and is not
required for Mac access.

## Default mode and `den link`

With no `DEN_EC2_ACCESS` or with `DEN_EC2_ACCESS=lima`, behavior is unchanged:
provider AWS calls run in Lima over `ssh lima-agent`, the alias uses
`ProxyCommand ssh -W 127.0.0.1:43222 lima-agent`, and `den vm ... ec2` manages
the link through `den link`. `den link` is the independent Lima guest link for
selected VM-to-VM dev services. It is not used by `DEN_EC2_ACCESS=mac-ssm`.

## Future `DEN_EC2_ACCESS=broker` (documented only, fail closed)

`DEN_EC2_ACCESS=broker` is reserved for a future backend-owned connection. It
is not implemented in this change. The config loader rejects it with a clear
error. This is fail-closed: there is no fake broker, no partial fallback to
`mac-ssm` or Lima, and no end-user AWS profile or CLI requirement in this mode
(no user AWS profile on the Mac).

Intended flow:

```mermaid
sequenceDiagram
  participant C as Mac client and den desktop
  participant P as Portal or app identity
  participant B as Backend authorization and broker
  participant R as Server-side AWS role
  participant E as EC2 workstation
  C->>P: User portal/app login (OIDC or equivalent identity)
  P->>B: Authenticated identity assertion
  B->>B: Fail-closed owner authorization (owner, account, name, IP)
  B->>R: Assume server-side role via STS (short-lived credentials)
  R->>E: SSM session through existing jump to private IP port 22
  B-->>C: Short-lived private connection credential or local tunnel endpoint
  C->>C: Pinned den-ec2 alias to local private connection
  C->>E: SSH, Rex, editor, browser over alias only
```

Rules for the future broker mode:

- **No end-user AWS identity.** Users do not install an AWS profile, own an AWS
  access key, or run AWS CLI or SSM plugin on the Mac for access.
- **Fail-closed identity.** The portal or app login is verified by the backend.
  A missing, expired, unverified or wrong identity fails closed. Clients cannot
  assert an owner identity or account in a request field.
- **Backend owner authorization.** The backend maps the authenticated identity
  to the owning owner/account and checks the expected AWS account, instance
  Name tag and private IP. Missing owner, account mismatch, name mismatch, IP
  mismatch or uncertain state denies access. Deny by default; never fall back
  to another instance or mode.
- **Server-side AWS role only.** The backend assumes a scoped AWS role with STS
  for the session. The role allows SSM session start/end and the exact read
  checks needed. It holds no long-lived keys on the Mac, never creates or
  terminates instances, and never copies credentials to the client.
- **Short-lived private connection.** The backend returns a short-TTL,
  instance-and-port-scoped private connection or token, revocable and
  re-authorized on expiry. It never exposes AWS credentials or a broad network
  path. The client points the same `den-ec2` alias at that private connection.
- **Client coupling stays on the alias.** SSH, Rex, VS Code and the browser
  browser local forward does not change when `mac-ssm` is replaced by `broker`.

Until that backend exists, setting `DEN_EC2_ACCESS=broker` fails at config load.
That fails closed instead of pretending a broker is present.

## Files and state

| Path | Role |
| --- | --- |
| `lib/ec2.sh` | Config as data, owner/mode check, access mode routing, provider checks and explicit start/stop |
| `lib/desktop.sh` | `den desktop up|down|status|help`, user SSM tunnel, bounded startup/reconnect, ownership |
| `docs/den/ec2.md` | EC2 provider, guest setup, bridge and idle stop |
| `docs/den/access.md` | This guide: modes, Mac SSM access, alias coupling and future broker rules |
| `~/.config/den/link.env` | User-only Mac link config, mode 600, parsed never sourced |
| `~/.local/state/den/desktop/ssm.pid` | Owned wrapper PID, mode 600 |
| `~/.local/state/den/desktop/ssm.tag` | Unique ownership tag for this launch, mode 600 |
| `~/.local/state/den/desktop/ssm.log` | Tunnel log, mode 600 |

## Security rules and limits

- Parse `link.env` as data; never source it. Require owner and user-only mode.
- Never put credentials, private keys or tokens in `link.env`, `ssm.log` or
  the repo. The SSM tunnel reads the Mac AWS profile in place.
- Never copy login material to EC2 or Lima. No agent forwarding.
- Never start or stop EC2 from `den desktop up` or `down`; only explicit
  `den vm up ec2` starts and `den vm down ec2` stops.
- Never kill a PID unless it proves ownership by user UID and the per-launch
  tag. Never kill a listener den did not start.
- Keep the alias pinned to `DEN_EC2_IP` and loopback `127.0.0.1:43226`. Do not
  route the Mac SSM mode through `lima-agent` or `den link`.
- Keep client configuration on the `den-ec2` alias only. Do not add AWS
  profiles or credentials to SSH, Rex, VS Code or browser configuration.
- Keep `DEN_EC2_ACCESS=broker` fail-closed until a real backend exists.

Limits in this change:

- `mac-ssm` needs an AWS CLI profile and Session Manager plugin on the Mac.
  The future broker mode exists to remove that user AWS requirement.
- The SSM session can close on idle timeout or network loss. Run
  `den desktop up` to reconnect. When the EC2 bridge is enabled, the vm-up
  login agent also probes and heals it. `den desktop` itself installs no
  background daemon or login autostart.
- `den desktop down` leaves the EC2 instance running. Use `den vm down ec2` to
  stop the instance explicitly.
- `den vm up ec2 --bridge` works in `mac-ssm` mode: `vm/ec2-bridge.sh` checks
  the alias by the rule of `den_ec2_alias_check` for the mode `den` passes it,
  so it accepts `nc 127.0.0.1 43226` and refuses a Lima ProxyCommand. Mac
  desktop clients use the `den-ec2` alias directly for SSH, Rex, VS Code, the
  browser local forward and the port mirror. No Lima or `den link` process is
  involved in those alias connections.
- No cloud, IAM or host setup runs from this code. It only reads Mac link
  config, calls AWS with your profile, and manages the user SSM tunnel process.

## Verify

```sh
shellcheck lib/ec2.sh lib/desktop.sh
bash -n lib/ec2.sh
bash -n lib/desktop.sh
bash bin/den desktop help
bash bin/den desktop status
git diff --check
```

Expected: shellcheck and bash syntax are silent and exit 0. `den desktop help`
exits 0 and prints the commands above. `den desktop status` prints `access=mac-ssm`
when enabled, or reports the default `access=lima` without starting anything.
