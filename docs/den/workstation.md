# Den workstations: local Lima and cloud EC2

Den manages workstations through one provider contract. A workstation has a
name, a provider (`lima` or `ec2`), an SSH alias for Mac clients, persistent
state, and a capability list. Existing commands keep working:
`den vm up` with no name is the Lima default, and `den vm ... ec2` is the
built-in EC2 workstation.

```mermaid
flowchart LR
  CLI[den CLI] --> W[Workstation contract: registry + capabilities]
  W --> L[providers/lima.sh]
  W --> E[providers/ec2.sh]
  L --> LM[Lima VM + persistent home disk]
  E --> EC[EC2 instance + encrypted EBS home volume]
  CLI --> D[den desktop: Mac SSM tunnel\nDEN_EC2_ACCESS=mac-ssm]
  D --> EC
  CLIENT[SSH, Rex, VS Code, browser] --> A[Workstation SSH alias]
  A --> LM
  A --> EC
```

## Commands

```sh
den vm list                     # name, provider, alias, state, capabilities
den vm <verb> <name> [args]     # act on a named/built-in workstation
den vm status local             # built-in Lima provider
den vm status ec2               # built-in EC2 provider
den vm replace ec2 --dry-run    # capability check + replacement plan
den vm snapshot ec2 --dry-run   # check the encrypted data-volume snapshot plan
den vm shell work               # any registered workstation
```

Existing forms remain valid:

```sh
den vm up                      # default Lima, no name
den vm up ec2 --provision      # EC2 compatibility selector
den vm rebuild                 # Lima only
```

A verb that the provider does not support fails clearly instead of pretending:

```text
[err] workstation local (provider lima) does not support replace; supported: up,down,restart,shell,status,logs,rebuild,backup,restore,pair
```

## Built-ins and registry

Built-ins work with no setup:

| Name | Provider | VM/config | Alias | Capabilities |
| --- | --- | --- | --- | --- |
| `local` | `lima` | `AGENT_VM` from config.env | `lima-${AGENT_VM}` | `up down restart shell status logs rebuild backup restore pair` |
| `ec2` | `ec2` | `~/.config/den/link.env` | `den-ec2` | `up down restart replace provision snapshot shell status` |

Add or override named workstations with data files in
`${DEN_WORKSTATIONS_DIR:-$HOME/.config/den/workstations}/<name>.env`.
The files are parsed as data and never sourced. Use mode `0600` for files
that point at link configs or aliases:

```sh
mkdir -p ~/.config/den/workstations
cat > ~/.config/den/workstations/work.env <<'EOF'
DEN_WORKSTATION_PROVIDER=ec2
DEN_WORKSTATION_ALIAS=den-ec2
DEN_WORKSTATION_LINK_ENV=/Users/you/.config/den/work.env
EOF
chmod 600 ~/.config/den/workstations/work.env
```

Keys:

| Key | Meaning |
| --- | --- |
| `DEN_WORKSTATION_PROVIDER` | `lima` or `ec2` (required in a registry file) |
| `DEN_WORKSTATION_ALIAS` | SSH alias clients use; defaults to provider alias |
| `DEN_WORKSTATION_LINK_ENV` | EC2 provider config/file; defaults to `$DEN_EC2_LINK_ENV` or `~/.config/den/link.env` |
| `DEN_WORKSTATION_VM` | Lima VM name; defaults to `AGENT_VM` |

A registry file with the name `local` or `ec2` overrides that built-in.

## Provider contract

`lib/workstation.sh` owns the registry and resolves a workstation name into
`WS_NAME`, `WS_PROVIDER`, `WS_ALIAS`, `WS_VM`, and `WS_LINK_ENV`. It checks
capabilities and dispatches to `lib/providers/<provider>.sh`.

Each provider exposes:

| Function | Purpose |
| --- | --- |
| `ws_<p>_capabilities` | Space-separated supported verbs |
| `ws_<p>_state` | Best-effort state for `den vm list`; never fail the list |
| `ws_<p>_run VERB [provider args...] [ARGS...]` | Execute one verb against the existing backend |

Provider-specific arguments stay behind the adapter. Providers call existing
Den functions, not `den_cmd_vm`, so there is no recursion. Adding a provider
means adding its adapter and exposing its capabilities; clients still use the
same CLI and SSH alias.

## Persistent state and lifecycle

| Concern | Lima provider | EC2 provider |
| --- | --- | --- |
| Compute | local Lima VM | private EC2 instance |
| Home | Lima VM disk | encrypted EBS data volume at `/home/ubuntu` |
| Lifecycle | `up down restart shell status logs rebuild backup restore pair` | `up down restart replace provision snapshot shell status` |
| Replacement | no `replace` yet; `rebuild` creates a new VM and loses VM data unless backed up | `den vm replace ec2` snapshots the data volume, launches a fresh instance around it, and leaves old stopped for rollback; `den vm snapshot ec2` creates an on-demand EBS snapshot |
| Connection | `lima-agent` alias / vsock | `den-ec2` alias through SSM tunnel (Lima by default, or Mac `DEN_EC2_ACCESS=mac-ssm` via `den desktop`) |

EC2 dev ports `1024-9999` are mirrored automatically on the Mac by `vm/ec2-port-mirror.sh` from Rex `ports_changed` events (browser relay `19988` excluded, local busy ports skipped; explicit `ssh -fN -L` for high ports). EC2 guest bootstrap is `vm/ec2-provision.sh` (Docker, code inbox,
`browse-relay.service`, idle timer); home volume management is
`vm/ec2-home-volume.sh`; replacement is `vm/ec2-replace.sh`. With
`DEN_EC2_ACCESS=mac-ssm`, AWS CLI calls and the SSM tunnel run on the Mac and
do not need Lima; see [access.md](access.md). The default EC2 route still runs
AWS CLI in Lima and uses `den link` on `127.0.0.1:43222`.

## Verify

```sh
DEN_ROOT=$PWD ./bin/den vm list
DEN_ROOT=$PWD ./bin/den vm status local | head -n 12
DEN_ROOT=$PWD ./bin/den vm replace ec2 --dry-run
bash -n lib/workstation.sh lib/providers/*.sh lib/vm.sh lib/ec2.sh lib/desktop.sh bin/den
shellcheck -x lib/workstation.sh lib/providers/*.sh lib/vm.sh lib/ec2.sh lib/desktop.sh
```

## Code map

| Path | Role |
| --- | --- |
| `lib/workstation.sh` | Registry, built-ins, capability checks, unified `den vm list` and named dispatch |
| `lib/providers/lima.sh` | Lima adapter over existing `lib/vm.sh` functions |
| `lib/providers/ec2.sh` | EC2 adapter over existing `lib/ec2.sh` commands |
| `lib/vm.sh` | `den vm` front door: list/help, named dispatch, legacy Lima + `ec2` compatibility |
| `lib/ec2.sh` | EC2 checks/actions/provision/replace and access-mode selection |
| `lib/desktop.sh` | Mac-only SSM tunnel (`den desktop up|down|status`) |
