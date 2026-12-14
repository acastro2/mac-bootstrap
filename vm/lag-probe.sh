#!/usr/bin/env bash
# lag-probe.sh — where does typing lag in a VM Rex tab come from? Run on the Mac.
#
#   bash vm/lag-probe.sh            # 20 samples per hop
#
# It times each hop a keystroke crosses, from the Mac:
#   ssh       a bare command over the Lima SSH ControlMaster (Mac -> VM)
#   rex       one Rex API call to the VM server (Mac -> SSH -> rex proxy -> server)
#   guest     wakeup lag and CPU pressure inside the VM (the agents' load)
# The slowest hop is the one to fix. Read-only: it starts and changes nothing.
set -u
VM=${AGENT_VM:-agent}
N=${1:-20}
REX=${REX_CLI:-$HOME/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex}
CFG=$HOME/.lima/$VM/ssh.config

ms() { perl -MTime::HiRes=time -e 'printf "%.0f", time*1000'; }

stats() { # label then one number per line on stdin
  sort -n | awk -v l="$1" '{a[NR]=$1} END {
    if (NR == 0) { printf "%-6s no samples\n", l; exit }
    printf "%-6s p50=%4d ms  p90=%4d ms  max=%4d ms  (n=%d)\n", l, a[int(NR*.5)+1], a[int(NR*.9)+1 > NR ? NR : int(NR*.9)+1], a[NR], NR }'
}

hop() { # label cmd...
  local label=$1 i t0 t1
  shift
  for ((i = 0; i < N; i++)); do
    t0=$(ms)
    "$@" >/dev/null 2>&1 || continue
    t1=$(ms)
    echo $((t1 - t0))
  done | stats "$label"
}

[ -f "$CFG" ] || { echo "no $CFG: is the $VM VM created?" >&2; exit 1; }
hop ssh ssh -F "$CFG" "lima-$VM" true
if [ -x "$REX" ]; then
  hop rex "$REX" -S vm api call server.version
else
  echo "rex    skipped: no Rex CLI at $REX"
fi
# shellcheck disable=SC2016  # runs in the guest.
ssh -F "$CFG" "lima-$VM" 'python3 -I -c "
import time
late=[]
for _ in range(400):
    t=time.perf_counter(); time.sleep(0.005); late.append((time.perf_counter()-t-0.005)*1000)
late.sort(); q=lambda p: late[min(399,int(p*400))]
print(\"guest  wakeup p50=%.1f ms  p99=%.1f ms  max=%.1f ms\" % (q(.5), q(.99), late[-1]))
"; printf "guest  load %s  " "$(cut -d" " -f1-3 /proc/loadavg)"; sed -n "s/^some avg10=\([^ ]*\) avg60=\([^ ]*\).*/cpu pressure \1% (10s) \2% (60s)/p" /proc/pressure/cpu'
