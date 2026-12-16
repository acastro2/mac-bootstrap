#!/bin/bash
# ec2-replace.test.sh: contract guard for the Den EC2 replace identity checks.
# Run from anywhere: bash vm/ec2-replace.test.sh
# Entry: bash vm/ec2-replace.sh [flags], with link.env passed through
# DEN_EC2_LINK_ENV and a stub `aws` first on PATH. The stub answers describe
# and get calls from fixture JSON, logs every call, and never reaches AWS.
# Rules come from docs/den/CONTRACT.md ("Mac to AWS") and docs/den/ec2.md:
# no AWS write call unless the live instance matches link.env (private IP,
# Name tag, AZ inside the region, account) and the expected instance id, and
# link.env is a regular 0600 file. --dry-run never writes and needs no
# --data-uuid (it falls back to LABEL=den-data); a malformed one is rejected.
# A write call is any ec2/sts call that is not describe-*, get-* or wait.
set -u
D=$(cd "$(dirname "$0")" && pwd)
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT
fail=0
cases=0
n=0
mkdir -p "$T/bin" "$T/home" "$T/tmp"

# Stub aws: fixtures and log come from the case directory in $STUB_DIR.
cat >"$T/bin/aws" <<'STUB'
#!/bin/bash
echo "$*" >>"$STUB_LOG"
while [ $# -gt 0 ]; do
  case $1 in
    --profile | --region) shift 2 ;;
    *) break ;;
  esac
done
svc=${1:-} op=${2:-} ids="" vols="" query=0
for a in "$@"; do
  [ "$a" = --query ] && query=1
done
prev=""
for a in "$@"; do
  [ "$prev" = --instance-ids ] && ids=$a
  [ "$prev" = --volume-ids ] && vols=$a
  prev=$a
done
case "$svc $op" in
  "sts get-caller-identity") echo "$(cat "$STUB_DIR/account")" ;;
  "ec2 describe-instances")
    if [ "$ids" != "$(cat "$STUB_DIR/live-id")" ] && [ "$ids" != i-0new0000000000000 ]; then
      echo "InvalidInstanceID.NotFound: $ids" >&2
      exit 254
    fi
    cat "$STUB_DIR/instance.json"
    ;;
  "ec2 describe-volumes")
    if [ "$query" = 1 ]; then
      echo in-use
    elif [ "$vols" = vol-root ]; then
      cat "$STUB_DIR/root.json"
    else
      cat "$STUB_DIR/data.json"
    fi
    ;;
  "ec2 describe-images") echo snap-0ami ;;
  "ec2 create-snapshot") echo snap-0new ;;
  "ec2 run-instances") echo i-0new0000000000000 ;;
  "ec2 wait" | "ec2 stop-instances" | "ec2 detach-volume" | "ec2 attach-volume") ;;
  "ec2 terminate-instances") ;;
  *) echo "stub aws: unexpected call: $*" >&2; exit 97 ;;
esac
STUB
chmod +x "$T/bin/aws"
if [ "$(PATH="$T/bin:$PATH" command -v aws)" != "$T/bin/aws" ]; then
  echo "FAIL: stub aws is not first on PATH"
  exit 1
fi

# Case knobs, reset by defaults(). L_* go into link.env, F_* into the live fixture.
defaults() {
  L_ID=i-0123456789abcdef0 L_IP=10.0.1.23 L_REGION=us-east-2 L_ACCT=111122223333
  L_NAME="" F_IP=10.0.1.23 F_NAME=den-ec2 F_AZ=us-east-2a F_ACCT=111122223333
  LINK_MODE=600 LINK_SYMLINK=0
}

RC=0 LOG="" OUT=""
# run_case ARGS...: build fixtures and link.env, run the script, set RC/LOG/OUT.
run_case() {
  n=$((n + 1))
  local c="$T/c$n" link
  mkdir -p "$c"
  LOG="$c/aws.log"
  : >"$LOG"
  printf '%s\n' "$L_ID" >"$c/live-id"
  printf '%s\n' "$F_ACCT" >"$c/account"
  cat >"$c/instance.json" <<EOF
{"Reservations":[{"Instances":[{"InstanceId":"$L_ID","State":{"Name":"running"},
 "PrivateIpAddress":"$F_IP","Placement":{"AvailabilityZone":"$F_AZ"},
 "InstanceType":"c9g.4xlarge","ImageId":"ami-0123","KeyName":"den","SubnetId":"subnet-0123",
 "SecurityGroups":[{"GroupId":"sg-0123"}],
 "IamInstanceProfile":{"Arn":"arn:aws:iam::111122223333:instance-profile/den"},
 "MetadataOptions":{"HttpTokens":"required","HttpPutResponseHopLimit":1,"HttpEndpoint":"enabled"},
 "Tags":[{"Key":"Name","Value":"$F_NAME"},{"Key":"aws:cloudformation:stack-name","Value":"x"}],
 "RootDeviceName":"/dev/sda1",
 "BlockDeviceMappings":[{"DeviceName":"/dev/sda1","Ebs":{"VolumeId":"vol-root"}},
  {"DeviceName":"/dev/sdf","Ebs":{"VolumeId":"vol-data"}}]}]}]}
EOF
  printf '{"Volumes":[{"VolumeId":"vol-root","Size":100,"KmsKeyId":"kms-1"}]}\n' >"$c/root.json"
  cat >"$c/data.json" <<EOF
{"Volumes":[{"VolumeId":"vol-data","AvailabilityZone":"$F_AZ","State":"in-use","Encrypted":true,
 "Size":500,"KmsKeyId":"kms-1","Attachments":[{"InstanceId":"$L_ID"}]}]}
EOF
  link="$c/link.env"
  {
    printf 'DEN_AWS_PROFILE=den\nDEN_AWS_REGION=%s\nDEN_AWS_ACCOUNT_ID=%s\n' "$L_REGION" "$L_ACCT"
    printf 'DEN_EC2_INSTANCE_ID=%s\nDEN_EC2_IP=%s\n' "$L_ID" "$L_IP"
    [ -z "$L_NAME" ] || printf 'DEN_EC2_NAME=%s\n' "$L_NAME"
  } >"$c/real.env"
  chmod "$LINK_MODE" "$c/real.env"
  if [ "$LINK_SYMLINK" = 1 ]; then ln -s "$c/real.env" "$link"; else mv "$c/real.env" "$link"; fi
  OUT=$(env PATH="$T/bin:$PATH" STUB_DIR="$c" STUB_LOG="$LOG" DEN_EC2_LINK_ENV="$link" \
    HOME="$T/home" TMPDIR="$T/tmp" AWS_EC2_METADATA_DISABLED=true \
    bash "$D/ec2-replace.sh" "$@" 2>&1 </dev/null)
  RC=$?
}

writes() {
  grep -E -v '^(--profile [^ ]+ --region [^ ]+ )?(ec2 (describe-|wait )|sts get-)' "$LOG" || true
}

bad() {
  echo "FAIL [$1] $2 rc=$RC writes=[$(writes | sed -E 's/^(--profile [^ ]+ --region [^ ]+ )?ec2 ([a-z-]+).*/\2/' | tr '\n' ' ')] out=[$(printf '%s' "$OUT" | tail -n 2 | tr '\n' '|')]"
  fail=1
}

# refuses NAME: nonzero exit and no write call.
refuses() {
  cases=$((cases + 1))
  if [ "$RC" -eq 0 ] || [ "$RC" -eq 127 ]; then
    bad "$1" "want refusal, got exit"
  elif [ -n "$(writes)" ]; then
    bad "$1" "want no write call"
  fi
}

# proceeds NAME: exit 0 and the write calls start with stop-instances.
proceeds() {
  cases=$((cases + 1))
  if [ "$RC" -ne 0 ]; then
    bad "$1" "want exit 0"
  elif ! writes | grep -q 'ec2 stop-instances'; then
    bad "$1" "want stop-instances in the log"
  fi
}

DU=(--data-uuid 0123abcd-4567-89ef-0123-456789abcdef)

# R6: every value matches, so the script goes on to the write calls.
test_all_match_proceeds() {
  defaults
  run_case --yes "${DU[@]}"
  proceeds "R6 Given all values match, when --yes, then stop-instances is called"
}

# R7: --dry-run reads but never writes.
test_dry_run_no_write() {
  defaults
  run_case --dry-run "${DU[@]}"
  local name="R7 Given all values match, when --dry-run, then exit 0 and no write call"
  cases=$((cases + 1))
  if [ "$RC" -ne 0 ]; then
    bad "$name" "want exit 0"
  elif ! grep -q 'describe-instances' "$LOG"; then
    bad "$name" "want describe-instances in the log"
  elif [ -n "$(writes)" ]; then
    bad "$name" "want no write call"
  fi
}

# R9: the account check still refuses a mismatch.
test_account_mismatch() {
  defaults
  F_ACCT=999988887777
  run_case --yes "${DU[@]}"
  refuses "R9 Given caller account differs from DEN_AWS_ACCOUNT_ID, when --yes, then refuse"
}

# R1: live private IP differs from DEN_EC2_IP.
test_ip_mismatch() {
  defaults
  F_IP=10.0.9.99
  run_case --yes "${DU[@]}"
  refuses "R1 Given live IP differs from DEN_EC2_IP, when --yes, then refuse"
}

# R2: live Name tag differs from DEN_EC2_NAME (den-ec2 when unset).
test_name_mismatch() {
  defaults
  F_NAME=other-box
  run_case --yes "${DU[@]}"
  refuses "R2 Given Name tag differs and DEN_EC2_NAME is unset, when --yes, then refuse"
  defaults
  L_NAME=den-ec2-b F_NAME=den-ec2-b
  run_case --yes "${DU[@]}"
  proceeds "R2 Given DEN_EC2_NAME is set and the Name tag equals it, when --yes, then proceed"
}

# R3: live AZ is not the region plus one letter.
test_az_outside_region() {
  defaults
  F_AZ=us-west-2a
  run_case --yes "${DU[@]}"
  refuses "R3 Given live AZ is outside DEN_AWS_REGION, when --yes, then refuse"
}

# R4: --expected-instance-id. Test as a pair: an unknown flag also exits nonzero.
test_expected_instance_id() {
  defaults
  run_case --yes "${DU[@]}" --expected-instance-id i-0123456789abcdef0
  proceeds "R4 Given --expected-instance-id equals DEN_EC2_INSTANCE_ID, when --yes, then proceed"
  defaults
  run_case --yes "${DU[@]}" --expected-instance-id i-0fffffffffffffff1
  refuses "R4 Given --expected-instance-id differs from DEN_EC2_INSTANCE_ID, when --yes, then refuse"
}

# R5: link.env must be a regular file with mode 0600.
test_link_env_file() {
  defaults
  LINK_SYMLINK=1
  run_case --yes "${DU[@]}"
  refuses "R5 Given link.env is a symlink, when --yes, then refuse"
  defaults
  LINK_MODE=644
  run_case --yes "${DU[@]}"
  refuses "R5 Given link.env mode is 0644, when --yes, then refuse"
}

# R8: --dry-run with no --data-uuid is accepted; a malformed one is rejected.
test_data_uuid() {
  defaults
  run_case --dry-run
  cases=$((cases + 1))
  if [ "$RC" -ne 0 ]; then
    bad "R8 Given --dry-run with no --data-uuid, then accept (LABEL=den-data fallback)" "want exit 0"
  fi
  defaults
  run_case --dry-run --data-uuid "not-a-uuid!"
  refuses "R8 Given a malformed --data-uuid, when --dry-run, then refuse"
}

test_all_match_proceeds
test_dry_run_no_write
test_account_mismatch
test_ip_mismatch
test_name_mismatch
test_az_outside_region
test_expected_instance_id
test_link_env_file
test_data_uuid

if [ "$fail" = 0 ]; then
  echo "PASS ec2-replace identity checks (9 rules, $cases cases)"
fi
exit "$fail"
