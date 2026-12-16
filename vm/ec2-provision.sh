#!/bin/bash
# ec2-provision.sh — opt-in guest setup for the Den EC2 workstation.
# Runs on the EC2 instance as the login user, streamed over `ssh den-ec2`
# by `den vm up ec2 --provision`. Idempotent and safe to run again.
#
# Safety boundary:
#   - verifies EC2 host identity with IMDSv2 (instance-id) and matches the
#     expected id passed by the Mac when present,
#   - installs only Docker Engine (best effort), the code . inbox, the browse
#     relay user service and the independent den-ec2-idle timer,
#   - never writes privilege policy rules, never installs kernel images or
#     extra modules, never configures swap devices, and never copies Mac keys,
#     credentials or tokens to EC2.
set -euo pipefail

say() { printf 'den ec2: %s\n' "$*"; }
die() { printf 'den ec2: %s\n' "$*" >&2; exit 1; }
IMDS=http://169.254.169.254

imds_get() { # imds_get PATH
  local tok val
  command -v curl >/dev/null 2>&1 || return 1
  tok=$(curl -fsS --connect-timeout 2 -m 3 -X PUT "$IMDS/latest/api/token" \
    -H 'X-aws-ec2-metadata-token-ttl-seconds: 60' 2>/dev/null) || return 1
  [ -n "$tok" ] || return 1
  val=$(curl -fsS --connect-timeout 2 -m 3 -H "X-aws-ec2-metadata-token: $tok" \
    "$IMDS/latest/meta-data/$1" 2>/dev/null) || return 1
  [ -n "$val" ] || return 1
  printf '%s' "$val"
}

valid_iid() {
  case ${1:-} in i-*) ;; *) return 1 ;; esac
  case ${1#i-} in ''|*[!0-9a-f]*) return 1 ;; esac
}

[ "$(uname -s)" = Linux ] || die "this setup runs on the EC2 Linux guest only"

iid=$(imds_get instance-id) || iid=""
valid_iid "$iid" || die "cannot read an EC2 instance-id from IMDSv2; refusing to opt in this host"
if [ -n "${DEN_EC2_EXPECTED_ID:-}" ] && [ "$DEN_EC2_EXPECTED_ID" != "$iid" ]; then
  die "host identity mismatch: live $iid, link config says $DEN_EC2_EXPECTED_ID"
fi
say "host identity: $iid"

sudo -n true 2>/dev/null || die "passwordless sudo must already exist for the EC2 login user"
user_name=$(id -un)
[ "$user_name" != root ] || die "run as the login user, not root"
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"

REPO_DIR=${DEN_GUEST_DIR:-$HOME/.local/share/den}
case $REPO_DIR in /*) ;; *) REPO_DIR=$HOME/$REPO_DIR ;; esac
if [ ! -x "$REPO_DIR/bin/den" ] || [ ! -f "$REPO_DIR/vm/ec2-idle.sh" ]; then
  say "den checkout missing at $REPO_DIR; cloning from GitHub"
  mkdir -p "$(dirname "$REPO_DIR")"
  git clone "${DEN_REPO_URL:-https://github.com/acastro2/mac-bootstrap.git}" "$REPO_DIR" ||
    die "could not clone the den repo into $REPO_DIR"
fi

# 0. Keep the compatibility symlink and report whether home is on the data
#    volume. The persistent mount itself is managed by ec2-home-volume.sh or
#    replacement cloud-init, not by this provisioning step.
if [ ! -e /home/acastro20.guest ] && [ ! -L /home/acastro20.guest ]; then
  if sudo -n ln -s /home/ubuntu /home/acastro20.guest >/dev/null 2>&1; then
    say "created /home/acastro20.guest -> /home/ubuntu"
  else
    say "could not create /home/acastro20.guest -> /home/ubuntu"
  fi
elif [ "$(readlink /home/acastro20.guest 2>/dev/null || true)" != /home/ubuntu ]; then
  say "warning: /home/acastro20.guest is not a symlink to /home/ubuntu"
fi
home_src=$(findmnt -n -o SOURCE /home/ubuntu 2>/dev/null || true)
root_src=$(findmnt -n -o SOURCE / 2>/dev/null || true)
if [ -n "$home_src" ] && [ "$home_src" = "$root_src" ]; then
  say "warning: /home/ubuntu is on the root disk; use vm/ec2-home-volume.sh to move it to the data volume"
fi

# 1. Docker Engine from Docker's apt repository (best effort). No kernel
#    packages, no modules and no privilege policy files are written.
install_docker() {
  export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l
  if ! {
    sudo install -m 0755 -d /etc/apt/keyrings
    sudo curl -fsSL --connect-timeout 15 -m 300 https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
    sudo chmod a+r /etc/apt/keyrings/docker.asc
    # shellcheck disable=SC1091  # os-release exists on the guest, not here.
    codename=$(. /etc/os-release && printf '%s' "${VERSION_CODENAME:-noble}")
    arch=$(dpkg --print-architecture)
    printf 'deb [arch=%s signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu %s stable\n' \
      "$arch" "$codename" | sudo tee /etc/apt/sources.list.d/docker.list >/dev/null
    sudo apt-get update -qq
    sudo apt-get install -y -qq docker-ce docker-ce-cli containerd.io \
      docker-buildx-plugin docker-compose-plugin
  }; then
    say "Docker Engine install failed; continuing without it"
    return 0
  fi
  sudo systemctl enable --now docker >/dev/null 2>&1 || say "docker.service is not active yet"
  sudo groupadd -f docker >/dev/null 2>&1 || true
  sudo usermod -aG docker "$user_name" >/dev/null 2>&1 || say "could not add $user_name to the docker group"
  say "installed Docker Engine"
}

if ! command -v docker >/dev/null 2>&1 || ! docker compose version >/dev/null 2>&1; then
  install_docker
fi

# 2. code . inbox and a code helper for non-zsh shells. Only the absolute
#    folder path is written; the Mac bridge validates and opens VS Code.
mkdir -p "$HOME/.local/state/vm-open"
chmod 700 "$HOME/.local/state/vm-open"
: >>"$HOME/.local/state/vm-open/requests"
#    The den owns ~/.local/bin/code: install it when missing, repair drift
#    from vm/ec2-code-shim, and keep the replaced file as code.bak.<stamp>.
shim_src="$REPO_DIR/vm/ec2-code-shim"
[ -f "$shim_src" ] || die "missing $shim_src in the den checkout"
if [ -L "$HOME/.local/bin/code" ]; then
  bak="$HOME/.local/bin/code.bak.$(date +%Y%m%d%H%M%S)"
  mv "$HOME/.local/bin/code" "$bak"
  install -m 755 "$shim_src" "$HOME/.local/bin/code"
  say "repaired code shim at $HOME/.local/bin/code (backup $bak)"
elif [ ! -e "$HOME/.local/bin/code" ]; then
  mkdir -p "$HOME/.local/bin"
  install -m 755 "$shim_src" "$HOME/.local/bin/code"
  say "installed code shim at $HOME/.local/bin/code"
elif ! cmp -s "$shim_src" "$HOME/.local/bin/code"; then
  bak="$HOME/.local/bin/code.bak.$(date +%Y%m%d%H%M%S)"
  cp -p "$HOME/.local/bin/code" "$bak"
  install -m 755 "$shim_src" "$HOME/.local/bin/code"
  say "repaired code shim at $HOME/.local/bin/code (backup $bak)"
fi

# 3. Browse relay user service. The Mac browser reaches this relay through the
#    SSH local forward when the EC2 bridge is enabled. Pairing state stays in
#    the user's home (and therefore on the persistent data volume), not copied
#    from the Mac by this script.
if [ -x "$HOME/.local/bin/browse" ] || command -v browse >/dev/null 2>&1; then
  mkdir -p "$HOME/.config/systemd/user"
  install -m 0644 "$REPO_DIR/vm/browse-relay.service" "$HOME/.config/systemd/user/browse-relay.service"
  sudo -n loginctl enable-linger "$user_name" >/dev/null 2>&1 || true
  systemctl --user daemon-reload >/dev/null 2>&1 || true
  if systemctl --user enable --now browse-relay.service >/dev/null 2>&1; then
    say "browse relay: $(systemctl --user is-active browse-relay.service 2>/dev/null || true) on 127.0.0.1:19988"
  else
    say "browse relay service did not start; check: systemctl --user status browse-relay.service"
  fi
else
  say "browse CLI missing; skipped browse-relay.service (install @opencode/browse, then run den vm up ec2 --provision again)"
fi

# 4. Independent idle-stop timer, guarded by the host identity record.
say "installing den-ec2-idle timer (opt-in marker for $iid)"
sudo install -d -m 0755 /etc/den-ec2 /usr/local/lib/den
printf '%s\n' "$iid" | sudo tee /etc/den-ec2/instance-id >/dev/null
sudo chmod 644 /etc/den-ec2/instance-id
printf '%s\n' "$user_name" | sudo tee /etc/den-ec2/work-user >/dev/null
sudo chmod 644 /etc/den-ec2/work-user
sudo install -m 0755 -o root -g root "$REPO_DIR/vm/ec2-idle.sh" /usr/local/lib/den/ec2-idle.sh
sudo install -m 0644 -o root -g root "$REPO_DIR/vm/den-ec2-idle.service" /etc/systemd/system/den-ec2-idle.service
sudo install -m 0644 -o root -g root "$REPO_DIR/vm/den-ec2-idle.timer" /etc/systemd/system/den-ec2-idle.timer
printf '%s\n' "$iid" | sudo tee /etc/den-ec2/idle-stop-enabled >/dev/null
sudo chmod 644 /etc/den-ec2/idle-stop-enabled
sudo systemctl daemon-reload
sudo systemctl enable --now den-ec2-idle.timer
say "idle timer: $(systemctl is-enabled den-ec2-idle.timer 2>/dev/null || true) / $(systemctl is-active den-ec2-idle.timer 2>/dev/null || true)"
say "idle check (dry, no poweroff):"
sudo /usr/local/lib/den/ec2-idle.sh check || true
say "disable idle stop: sudo systemctl disable --now den-ec2-idle.timer && sudo rm -f /etc/den-ec2/idle-stop-enabled"
say "EC2 guest setup done for $iid"
