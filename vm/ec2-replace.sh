#!/usr/bin/env bash
# ec2-replace.sh — replace the Den EC2 instance around its persistent home volume.
# Runs where the AWS CLI runs (the Lima guest), reading ~/.config/den/link.env
# as data. Never sources link.env and never terminates the old instance unless
# --terminate-old is passed after a successful launch and attachment.
#
# Default flow:
#   1. describe old instance, root volume, data volume and tags
#   2. create and wait for a snapshot of the data volume
#   3. stop the old instance (do not terminate)
#   4. detach the data volume
#   5. launch a fresh instance from the same AMI/type/network/profile/AZ,
#      encrypted gp3 root (same size unless --root-size-gib), copied user tags,
#      and cloud-init that waits for the data filesystem, writes fstab by UUID,
#      mounts /home/ubuntu and recreates /home/acastro20.guest -> /home/ubuntu
#   6. attach the existing data volume, wait for volume-in-use and status ok
#   7. print KEY=value results; old instance stays stopped for rollback unless
#      --terminate-old is given
#
# Fixes bootstrap pieces on the new root later with:
#   den vm up ec2 --provision --bridge
set -euo pipefail

LINK_ENV="${DEN_EC2_LINK_ENV:-$HOME/.config/den/link.env}"
DRY_RUN=0
CONFIRM=0
SNAPSHOT=1
TERMINATE_OLD=0
UPDATE_LINK_ENV=0
INSTANCE_TYPE=""
ROOT_SIZE=""
AMI=""
DATA_VOLUME=""
DATA_UUID=""
EXPECTED_ID=""
DATA_DEVICE="${DEN_EC2_DATA_DEVICE:-/dev/sdf}"
TMP=""
NEW_ID=""
DATA_VOL=""
SNAPSHOT_ID=""

say() { printf 'ec2-replace: %s\n' "$*" >&2; }
die() { printf 'ec2-replace: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
ec2-replace — replace the Den EC2 instance without losing the home data volume.

Usage (inside Lima, where the AWS CLI and ~/.config/den/link.env live):
  bash vm/ec2-replace.sh --dry-run [options]
  bash vm/ec2-replace.sh --yes [options]

Options:
  --dry-run              Check AWS state and print the plan; change nothing.
  --yes                  Required for a live replacement.
  --no-snapshot          Skip the pre-replacement snapshot (not recommended).
  --terminate-old        Terminate the old instance after the new instance is
                         running with the data volume attached and checks pass.
                         Default: leave old stopped for rollback.
  --instance-type TYPE   Override the instance type (for example c9g.16xlarge).
  --root-size-gib N      New encrypted gp3 root size. Default: old root size.
  --ami AMI_ID           Override the old instance AMI.
  --data-volume VOL_ID   Use this data volume (needed if the old instance has
                         more than one non-root EBS volume).
  --data-uuid UUID       Filesystem UUID mounted by cloud-init. Default: find
                         the data volume by ext4 label den-data.
  --expected-instance-id ID
                         Refuse unless DEN_EC2_INSTANCE_ID in link.env equals ID.
  --update-link-env      Update ~/.config/den/link.env in this environment
                         with the new instance ID and private IP.
  --help                 Show this help.

Root disk, /etc units and Docker data are disposable; /home/ubuntu on the
separate encrypted EBS data volume is preserved. The old instance is not
terminated unless explicitly requested.
EOF
}

while [ $# -gt 0 ]; do
  case $1 in
    --dry-run) DRY_RUN=1 ;;
    --yes) CONFIRM=1 ;;
    --no-snapshot) SNAPSHOT=0 ;;
    --terminate-old) TERMINATE_OLD=1 ;;
    --update-link-env) UPDATE_LINK_ENV=1 ;;
    --instance-type) shift; [ $# -gt 0 ] || die "--instance-type needs a value"; INSTANCE_TYPE=$1 ;;
    --root-size-gib) shift; [ $# -gt 0 ] || die "--root-size-gib needs a value"; ROOT_SIZE=$1 ;;
    --ami) shift; [ $# -gt 0 ] || die "--ami needs a value"; AMI=$1 ;;
    --data-volume) shift; [ $# -gt 0 ] || die "--data-volume needs a value"; DATA_VOLUME=$1 ;;
    --data-uuid) shift; [ $# -gt 0 ] || die "--data-uuid needs a value"; DATA_UUID=$1 ;;
    --expected-instance-id) shift; [ $# -gt 0 ] && [ -n "$1" ] || die "--expected-instance-id needs a value"; EXPECTED_ID=$1 ;;
    --help|-h) usage; exit 0 ;;
    *) usage >&2; die "unknown argument: $1" ;;
  esac
  shift
done

case $ROOT_SIZE in ''|*[!0-9]*) [ -z "$ROOT_SIZE" ] || die "--root-size-gib must be a number" ;; esac
case $DATA_UUID in ''|*[!0-9a-fA-F-]*) [ -z "$DATA_UUID" ] || die "--data-uuid must contain only hex digits and dashes" ;; esac
[ ! -L "$LINK_ENV" ] || die "$LINK_ENV must be a regular file, not a symlink"
[ -f "$LINK_ENV" ] && [ -r "$LINK_ENV" ] || die "cannot read $LINK_ENV"
case $(uname -s) in
  Darwin) link_mode=$(stat -f '%Lp' "$LINK_ENV" 2>/dev/null || true) ;;
  *) link_mode=$(stat -c '%a' "$LINK_ENV" 2>/dev/null || true) ;;
esac
[ "$link_mode" = 600 ] || die "$LINK_ENV must have mode 0600 (got ${link_mode:-unknown})"
command -v aws >/dev/null 2>&1 || die "aws CLI is not installed in this environment"
command -v jq >/dev/null 2>&1 || die "jq is required"
command -v base64 >/dev/null 2>&1 || die "base64 is required"

CFG_PROFILE="" CFG_REGION="" CFG_ACCOUNT="" CFG_OLD_ID="" CFG_OLD_IP="" CFG_NAME=""
while IFS= read -r line || [ -n "$line" ]; do
  line=${line%$'\r'}
  line=${line#"${line%%[![:space:]]*}"}
  case $line in ''|'#'*) continue ;; *=*) ;; *) continue ;; esac
  key=${line%%=*}
  val=${line#*=}
  case $val in \"*\") val=${val#\"}; val=${val%\"} ;; \'*\') val=${val#\'}; val=${val%\'} ;; esac
  case $key in
    DEN_AWS_PROFILE) CFG_PROFILE=$val ;;
    DEN_AWS_REGION) CFG_REGION=$val ;;
    DEN_AWS_ACCOUNT_ID) CFG_ACCOUNT=$val ;;
    DEN_EC2_INSTANCE_ID) CFG_OLD_ID=$val ;;
    DEN_EC2_IP) CFG_OLD_IP=$val ;;
    DEN_EC2_NAME) CFG_NAME=$val ;;
    *) ;;
  esac
done <"$LINK_ENV"
[ -n "$CFG_PROFILE" ] || die "missing DEN_AWS_PROFILE in $LINK_ENV"
[ -n "$CFG_REGION" ] || die "missing DEN_AWS_REGION in $LINK_ENV"
[ -n "$CFG_ACCOUNT" ] || die "missing DEN_AWS_ACCOUNT_ID in $LINK_ENV"
[ -n "$CFG_OLD_ID" ] || die "missing DEN_EC2_INSTANCE_ID in $LINK_ENV"
[ -n "$CFG_OLD_IP" ] || die "missing DEN_EC2_IP in $LINK_ENV"
[ -n "$CFG_NAME" ] || CFG_NAME="den-ec2"
if [ -n "$EXPECTED_ID" ] && [ "$CFG_OLD_ID" != "$EXPECTED_ID" ]; then
  die "instance ID mismatch: link.env has $CFG_OLD_ID, expected $EXPECTED_ID"
fi

export AWS_PAGER=""
awsx() { aws --profile "$CFG_PROFILE" --region "$CFG_REGION" "$@"; }

acct=$(awsx sts get-caller-identity --query Account --output text 2>&1) ||
  die "AWS identity check failed: $acct"
[ "$acct" = "$CFG_ACCOUNT" ] || die "AWS account mismatch: got $acct, expected $CFG_ACCOUNT"

TMP=$(mktemp -d "${TMPDIR:-/tmp}/den-ec2-replace.XXXXXX")
cleanup() { [ -n "$TMP" ] && rm -rf "$TMP"; }
trap cleanup EXIT

on_err() {
  local rc=$? vol_state=""
  trap - ERR
  say "replacement failed (exit $rc); old instance $CFG_OLD_ID was not terminated."
  if [ -n "$DATA_VOL" ]; then
    vol_state=$(awsx ec2 describe-volumes --volume-ids "$DATA_VOL" --query 'Volumes[0].State' --output text 2>/dev/null || true)
    say "data volume $DATA_VOL state=${vol_state:-unknown}"
    if [ "$vol_state" = available ]; then
      say "rollback option (reattach to old and start it):"
      say "  aws --profile $CFG_PROFILE --region $CFG_REGION ec2 attach-volume --volume-id $DATA_VOL --instance-id $CFG_OLD_ID --device $DATA_DEVICE"
      say "  aws --profile $CFG_PROFILE --region $CFG_REGION ec2 start-instances --instance-ids $CFG_OLD_ID"
    fi
  fi
  exit "$rc"
}
trap on_err ERR

OLD_JSON="$TMP/old.json"
awsx ec2 describe-instances --instance-ids "$CFG_OLD_ID" >"$OLD_JSON"
STATE=$(jq -r '.Reservations[0].Instances[0].State.Name // empty' "$OLD_JSON")
[ -n "$STATE" ] || die "instance $CFG_OLD_ID was not found"
[ "$STATE" != terminated ] || die "instance $CFG_OLD_ID is already terminated"
OLD_IP=$(jq -r '.Reservations[0].Instances[0].PrivateIpAddress // empty' "$OLD_JSON")
OLD_AZ=$(jq -r '.Reservations[0].Instances[0].Placement.AvailabilityZone // empty' "$OLD_JSON")
OLD_NAME=$(jq -r '(.Reservations[0].Instances[0].Tags // [] | map(select(.Key == "Name")) | .[0].Value) // empty' "$OLD_JSON")
[ "$OLD_IP" = "$CFG_OLD_IP" ] || die "private IP mismatch: live instance has ${OLD_IP:-empty}, link.env has $CFG_OLD_IP"
[ "$OLD_NAME" = "$CFG_NAME" ] || die "instance Name tag mismatch: live instance has ${OLD_NAME:-none}, expected $CFG_NAME"
case $OLD_AZ in
  "$CFG_REGION"[a-z]) ;;
  *) die "region mismatch: instance AZ ${OLD_AZ:-empty} is not in $CFG_REGION" ;;
esac
OLD_TYPE=$(jq -r '.Reservations[0].Instances[0].InstanceType // empty' "$OLD_JSON")
OLD_AMI=$(jq -r '.Reservations[0].Instances[0].ImageId // empty' "$OLD_JSON")
OLD_KEY=$(jq -r '.Reservations[0].Instances[0].KeyName // empty' "$OLD_JSON")
OLD_SUBNET=$(jq -r '.Reservations[0].Instances[0].SubnetId // empty' "$OLD_JSON")
OLD_GROUPS=$(jq -c '.Reservations[0].Instances[0].SecurityGroups // [] | map(.GroupId)' "$OLD_JSON")
OLD_PROFILE=$(jq -c '.Reservations[0].Instances[0].IamInstanceProfile // null | if . == null then null else {Arn: .Arn} end' "$OLD_JSON")
OLD_METADATA=$(jq -c '.Reservations[0].Instances[0].MetadataOptions // {} | {HttpTokens, HttpPutResponseHopLimit, HttpEndpoint, HttpProtocolIpv6, InstanceMetadataTags}' "$OLD_JSON")
OLD_TAGS=$(jq -c '.Reservations[0].Instances[0].Tags // [] | map(select((.Key // "") | startswith("aws:") | not))' "$OLD_JSON")
OLD_TERM=$(jq -r '.Reservations[0].Instances[0].DisableApiTermination // false' "$OLD_JSON")
ROOT_DEV=$(jq -r '.Reservations[0].Instances[0].RootDeviceName // empty' "$OLD_JSON")
[ -n "$ROOT_DEV" ] || die "could not read RootDeviceName of $CFG_OLD_ID"
ROOT_VOL=$(jq -r --arg d "$ROOT_DEV" '.Reservations[0].Instances[0].BlockDeviceMappings[] | select(.DeviceName == $d) | .Ebs.VolumeId // empty' "$OLD_JSON" | head -n 1)
[ -n "$ROOT_VOL" ] || die "could not find root EBS volume for $ROOT_DEV"

ROOT_JSON="$TMP/root-volume.json"
awsx ec2 describe-volumes --volume-ids "$ROOT_VOL" >"$ROOT_JSON"
OLD_ROOT_SIZE=$(jq -r '.Volumes[0].Size' "$ROOT_JSON")
ROOT_KMS=$(jq -r '.Volumes[0].KmsKeyId // empty' "$ROOT_JSON")
[ -n "$INSTANCE_TYPE" ] || INSTANCE_TYPE=$OLD_TYPE
[ -n "$AMI" ] || AMI=$OLD_AMI
ROOT_SIZE_GIB=${ROOT_SIZE:-$OLD_ROOT_SIZE}

if [ -z "$DATA_VOLUME" ]; then
  candidates=$(jq -r --arg d "$ROOT_DEV" '.Reservations[0].Instances[0].BlockDeviceMappings[] | select(.DeviceName != $d) | .Ebs.VolumeId // empty' "$OLD_JSON" | sed '/^$/d')
  count=$(printf '%s\n' "$candidates" | sed '/^$/d' | wc -l | tr -d ' ')
  [ "$count" -eq 1 ] || die "found $count non-root EBS volumes on $CFG_OLD_ID; pass --data-volume VOL_ID"
  DATA_VOLUME=$candidates
fi
DATA_VOL=$DATA_VOLUME

VOL_JSON="$TMP/data-volume.json"
awsx ec2 describe-volumes --volume-ids "$DATA_VOL" >"$VOL_JSON"
VOL_AZ=$(jq -r '.Volumes[0].AvailabilityZone // empty' "$VOL_JSON")
VOL_STATE=$(jq -r '.Volumes[0].State // empty' "$VOL_JSON")
VOL_ENC=$(jq -r '.Volumes[0].Encrypted // false' "$VOL_JSON")
VOL_ATT_INST=$(jq -r '.Volumes[0].Attachments[0].InstanceId // empty' "$VOL_JSON")
VOL_KMS=$(jq -r '.Volumes[0].KmsKeyId // empty' "$VOL_JSON")
[ -n "$VOL_AZ" ] || die "data volume $DATA_VOL was not found"
[ "$VOL_ENC" = true ] || die "data volume $DATA_VOL is not encrypted; refusing replacement"
[ "$VOL_AZ" = "$OLD_AZ" ] || die "data volume $DATA_VOL is in $VOL_AZ, instance is in $OLD_AZ; keep them in the same AZ"
case $VOL_STATE in
  in-use)
    [ "$VOL_ATT_INST" = "$CFG_OLD_ID" ] || die "data volume $DATA_VOL is attached to $VOL_ATT_INST, not $CFG_OLD_ID"
    ;;
  available) ;;
  *) die "data volume $DATA_VOL is $VOL_STATE; wait for it to settle" ;;
esac
[ "$DATA_VOL" != "$ROOT_VOL" ] || die "data volume equals root volume $ROOT_VOL; refusing"
[ -n "$ROOT_KMS" ] || ROOT_KMS=$VOL_KMS
# Root size override may not be smaller than the AMI snapshot; AWS rejects that.
AMI_SNAP=$(awsx ec2 describe-images --image-ids "$AMI" \
  --query "Images[0].BlockDeviceMappings[?DeviceName=='$ROOT_DEV'].Ebs.SnapshotId | [0]" --output text 2>/dev/null || true)
[ "$AMI_SNAP" != None ] || AMI_SNAP=""
ROOT_BDM=$(jq -cn --arg dev "$ROOT_DEV" --argjson size "$ROOT_SIZE_GIB" --arg kms "$ROOT_KMS" --arg snap "$AMI_SNAP" '
  {DeviceName:$dev, Ebs: ({VolumeSize:$size, VolumeType:"gp3", DeleteOnTermination:true, Encrypted:true}
    + (if $snap != "" then {SnapshotId:$snap} else {} end)
    + (if $kms != "" then {KmsKeyId:$kms} else {} end))}')

# Cloud-init waits for the data filesystem, pins it in fstab by UUID, mounts
# it at /home/ubuntu and recreates the compatibility symlink. It runs before
# SSH logins matter and hides only cloud-init's root-disk home stubs.
USER_DATA_FILE="$TMP/user-data.sh"
{
  printf '%s\n' '#!/bin/bash'
  printf '%s\n' 'set -euo pipefail'
  printf '%s\n' 'exec >>/var/log/den-home-mount.log 2>&1'
  printf "DATA_UUID='%s'\n" "$DATA_UUID"
  cat <<'REST'
dev=""
for i in $(seq 1 600); do
  if [ -n "$DATA_UUID" ]; then
    dev=$(blkid -U "$DATA_UUID" 2>/dev/null || true)
  else
    dev=$(blkid -L den-data 2>/dev/null || true)
  fi
  [ -n "$dev" ] && break
  sleep 1
done
[ -n "$dev" ] || { echo "den-home: data volume not found"; exit 1; }
fstype=$(blkid -s TYPE -o value "$dev" 2>/dev/null || true)
[ "$fstype" = ext4 ] || { echo "den-home: $dev is not ext4"; exit 1; }
uuid=$(blkid -s UUID -o value "$dev")
[ -n "$uuid" ] || exit 1
if ! grep -q "UUID=$uuid /home/ubuntu" /etc/fstab; then
  printf '\n# den-data-home: persistent home volume\nUUID=%s /home/ubuntu ext4 defaults,noatime 0 2\n' "$uuid" >> /etc/fstab
fi
mkdir -p /home/ubuntu
if ! mountpoint -q /home/ubuntu; then
  mount /home/ubuntu
fi
ln -sfn /home/ubuntu /home/acastro20.guest
REST
} >"$USER_DATA_FILE"
USER_DATA_B64=$(base64 <"$USER_DATA_FILE" | tr -d '\n')

RUN_JSON="$TMP/run-instances.json"
jq -n \
  --arg image "$AMI" --arg type "$INSTANCE_TYPE" --arg key "$OLD_KEY" \
  --arg az "$OLD_AZ" --arg subnet "$OLD_SUBNET" --argjson groups "$OLD_GROUPS" \
  --argjson profile "$OLD_PROFILE" --argjson metadata "$OLD_METADATA" \
  --argjson rootbdm "$ROOT_BDM" --argjson tags "$OLD_TAGS" \
  --arg userdata "$USER_DATA_B64" --argjson term "$OLD_TERM" '
  {
    ImageId:$image,
    InstanceType:$type,
    Placement:{AvailabilityZone:$az},
    MetadataOptions:$metadata,
    InstanceInitiatedShutdownBehavior:"stop",
    BlockDeviceMappings:[$rootbdm],
    TagSpecifications:[{ResourceType:"instance",Tags:$tags}],
    UserData:$userdata,
    NetworkInterfaces:[{DeviceIndex:0,SubnetId:$subnet,Groups:$groups,AssociatePublicIpAddress:false,DeleteOnTermination:true}]
  }
  + (if $key != "" then {KeyName:$key} else {} end)
  + (if $profile != null then {IamInstanceProfile:$profile} else {} end)
  + (if $term == true then {DisableApiTermination:true} else {} end)' >"$RUN_JSON"

say "old instance $CFG_OLD_ID state=$STATE ip=$OLD_IP az=$OLD_AZ type=$OLD_TYPE"
say "data volume $DATA_VOL state=$VOL_STATE size=$(jq -r '.Volumes[0].Size' "$VOL_JSON")GiB encrypted=$VOL_ENC"
say "new instance AMI=$AMI type=$INSTANCE_TYPE az=$OLD_AZ root=${ROOT_SIZE_GIB}GiB gp3 encrypted subnet=$OLD_SUBNET groups=$OLD_GROUPS"
if [ "$SNAPSHOT" = 1 ]; then
  say "snapshot: create and wait for data volume $DATA_VOL"
else
  say "snapshot: skipped (--no-snapshot)"
fi
if [ "$DRY_RUN" = 1 ]; then
  say "dry run only; no changes made"
  printf 'DRY_RUN=1\nOLD_INSTANCE_ID=%s\nDATA_VOLUME_ID=%s\nNEW_INSTANCE_TYPE=%s\nNEW_ROOT_GIB=%s\n' \
    "$CFG_OLD_ID" "$DATA_VOL" "$INSTANCE_TYPE" "$ROOT_SIZE_GIB"
  exit 0
fi
[ "$CONFIRM" = 1 ] || die "live replacement requires --yes (use --dry-run first)"

if [ "$SNAPSHOT" = 1 ]; then
  SNAPSHOT_ID=$(awsx ec2 create-snapshot --volume-id "$DATA_VOL" \
    --description "den ec2 replace preflight $(date -u +%Y%m%dT%H%M%SZ) old=$CFG_OLD_ID" \
    --tag-specifications 'ResourceType=snapshot,Tags=[{Key=CreatedBy,Value=den-ec2-replace}]' \
    --query SnapshotId --output text)
  say "snapshot $SNAPSHOT_ID created; waiting for completion"
  awsx ec2 wait snapshot-completed --snapshot-ids "$SNAPSHOT_ID"
  say "snapshot $SNAPSHOT_ID complete"
fi

if [ "$STATE" != stopped ]; then
  say "stopping old instance $CFG_OLD_ID"
  awsx ec2 stop-instances --instance-ids "$CFG_OLD_ID" >/dev/null
  awsx ec2 wait instance-stopped --instance-ids "$CFG_OLD_ID"
  say "old instance stopped"
fi

VOL_STATE=$(awsx ec2 describe-volumes --volume-ids "$DATA_VOL" --query 'Volumes[0].State' --output text)
if [ "$VOL_STATE" = in-use ]; then
  say "detaching data volume $DATA_VOL"
  awsx ec2 detach-volume --volume-id "$DATA_VOL" >/dev/null
  awsx ec2 wait volume-available --volume-ids "$DATA_VOL"
  say "data volume detached and available"
fi

say "launching replacement instance"
NEW_ID=$(awsx ec2 run-instances --cli-input-json "file://$RUN_JSON" \
  --query 'Instances[0].InstanceId' --output text)
[ -n "$NEW_ID" ] || die "run-instances returned no instance id"
say "new instance $NEW_ID started; waiting for running"
awsx ec2 wait instance-running --instance-ids "$NEW_ID"
say "attaching data volume $DATA_VOL to $NEW_ID as $DATA_DEVICE"
awsx ec2 attach-volume --volume-id "$DATA_VOL" --instance-id "$NEW_ID" --device "$DATA_DEVICE" >/dev/null
awsx ec2 wait volume-in-use --volume-ids "$DATA_VOL"
say "waiting for instance status checks"
awsx ec2 wait instance-status-ok --instance-ids "$NEW_ID"
NEW_JSON="$TMP/new.json"
awsx ec2 describe-instances --instance-ids "$NEW_ID" >"$NEW_JSON"
NEW_IP=$(jq -r '.Reservations[0].Instances[0].PrivateIpAddress // empty' "$NEW_JSON")
NEW_AZ=$(jq -r '.Reservations[0].Instances[0].Placement.AvailabilityZone // empty' "$NEW_JSON")
NEW_STATE=$(jq -r '.Reservations[0].Instances[0].State.Name // empty' "$NEW_JSON")

if [ "$UPDATE_LINK_ENV" = 1 ]; then
  tmp_link=$(mktemp "$(dirname "$LINK_ENV")/.link.env.XXXXXX") || die "cannot create temp link.env"
  while IFS= read -r line || [ -n "$line" ]; do
    case $line in
      DEN_EC2_INSTANCE_ID=*) printf 'DEN_EC2_INSTANCE_ID=%s\n' "$NEW_ID" ;;
      DEN_EC2_IP=*) printf 'DEN_EC2_IP=%s\n' "$NEW_IP" ;;
      *) printf '%s\n' "$line" ;;
    esac
  done <"$LINK_ENV" >"$tmp_link"
  grep -q '^DEN_EC2_INSTANCE_ID=' "$tmp_link" || printf 'DEN_EC2_INSTANCE_ID=%s\n' "$NEW_ID" >>"$tmp_link"
  grep -q '^DEN_EC2_IP=' "$tmp_link" || printf 'DEN_EC2_IP=%s\n' "$NEW_IP" >>"$tmp_link"
  chmod 600 "$tmp_link"
  mv -f "$tmp_link" "$LINK_ENV"
  say "updated $LINK_ENV"
fi

printf 'OLD_INSTANCE_ID=%s\n' "$CFG_OLD_ID"
printf 'NEW_INSTANCE_ID=%s\n' "$NEW_ID"
printf 'NEW_PRIVATE_IP=%s\n' "$NEW_IP"
printf 'NEW_AZ=%s\n' "$NEW_AZ"
printf 'NEW_STATE=%s\n' "$NEW_STATE"
printf 'DATA_VOLUME_ID=%s\n' "$DATA_VOL"
printf 'DATA_UUID=%s\n' "$DATA_UUID"
printf 'SNAPSHOT_ID=%s\n' "$SNAPSHOT_ID"

if [ "$TERMINATE_OLD" = 1 ]; then
  say "terminating old instance $CFG_OLD_ID (--terminate-old)"
  awsx ec2 terminate-instances --instance-ids "$CFG_OLD_ID" >/dev/null
  printf 'OLD_INSTANCE_STATE=shutting-down\n'
else
  printf 'OLD_INSTANCE_STATE=stopped\n'
  say "old instance $CFG_OLD_ID left stopped for rollback; terminate it after verifying the new box:"
  say "  aws --profile $CFG_PROFILE --region $CFG_REGION ec2 terminate-instances --instance-ids $CFG_OLD_ID"
fi
say "done. Next: update the Mac/Lima link.env/SSH hostname, run den vm up ec2 --provision --bridge, then verify /home/ubuntu is mounted on the data volume."
