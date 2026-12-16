#!/usr/bin/env bash
# lag-probe.sh — where does typing lag in a VM Rex tab come from? Run on the Mac.
#
#   bash vm/lag-probe.sh            # 20 samples per hop
#
# It times each hop a keystroke crosses, from the Mac:
#   ssh       a bare command over the Lima SSH ControlMaster (Mac -> VM)
#   rex       one Rex API call to the VM server (Mac -> SSH -> rex proxy -> server)
#   guest     wakeup lag and CPU pressure inside the VM (the agents' load)
# When the EC2 alias (DEN_EC2_SSH_HOST, default den-ec2) has a ProxyCommand, it
# also times echo and throughput across Lima and EC2, checks SSM TLS/TCP from
# the guest, and measures the EC2 box load and wakeup lag.
# The slowest hop is the one to fix. Read-only: it starts and changes nothing.
set -u
VM=${AGENT_VM:-agent}
N=${1:-20}
REX=${REX_CLI:-$HOME/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex}
CFG=$HOME/.lima/$VM/ssh.config
EC2_HOST=${DEN_EC2_SSH_HOST:-den-ec2}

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

ec2_has_proxy() {
  ssh -G "$EC2_HOST" 2>/dev/null | awk 'tolower($1) == "proxycommand" && tolower($2) != "none" && NF >= 2 { found=1 } END { exit !found }'
}

# Run a command bounded by timeout seconds (kills its process group on expiry).
run_bounded() {
  local secs=$1
  shift
  # shellcheck disable=SC2016  # Perl variables below, not Bash.
  perl -e '
    my ($secs, @cmd) = @ARGV;
    my $pid = fork();
    die "fork: $!\n" unless defined $pid;
    if ($pid == 0) {
      setpgrp(0, 0);
      exec @cmd;
      exit 127;
    }
    my $timed_out = 0;
    local $SIG{ALRM} = sub {
      $timed_out = 1;
      kill "TERM", -$pid;
      select(undef, undef, undef, 0.2);
      kill "KILL", -$pid;
    };
    alarm $secs;
    waitpid $pid, 0;
    my $rc = $?;
    alarm 0;
    exit 124 if $timed_out;
    exit 1 if ($rc & 127);
    exit($rc >> 8);
  ' "$secs" "$@"
}

# Measure keystroke-like echo round trip over one persistent SSH connection.
echo_hop() {
  local label=$1
  shift
  # shellcheck disable=SC2016  # Perl variables below, not Bash.
  perl -MIO::Select -MTime::HiRes=time,sleep -e '
    my ($label, @ssh_args) = @ARGV;
    $SIG{PIPE} = "IGNORE";
    pipe(my $cr, my $pw) or die "pipe: $!\n";
    pipe(my $pr, my $cw) or die "pipe: $!\n";
    my $pid = fork();
    die "fork: $!\n" unless defined $pid;
    if ($pid == 0) {
      setpgrp(0, 0);
      close $pw; close $pr;
      open(STDIN,  "<&", $cr) or exit 127;
      open(STDOUT, ">&", $cw) or exit 127;
      open(STDERR, ">", "/dev/null");
      close $cr; close $cw;
      exec("ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=15",
           "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=3",
           @ssh_args, "cat");
      exit 127;
    }
    close $cr; close $cw;
    $pw->autoflush(1);
    my $sel = IO::Select->new($pr);
    my $deadline = time + 30;
    my $timed_out = 0;
    my $read_line = sub {
      my $rem = $deadline - time;
      if ($rem <= 0) { $timed_out = 1; return undef; }
      my $wait = $rem < 15 ? $rem : 15;
      if (!$sel->can_read($wait)) { $timed_out = 1; return undef; }
      return scalar <$pr>;
    };
    print $pw "w\n";
    my $l = $read_line->();
    my @t;
    if (defined $l) {
      for (1 .. 30) {
        if (time >= $deadline) { $timed_out = 1; last; }
        my $t0 = time;
        print $pw "x\n";
        $l = $read_line->();
        defined $l or last;
        push @t, (time - $t0) * 1000;
        sleep 0.05;
      }
    }
    close $pw; close $pr;
    if ($timed_out || !@t) {
      kill "TERM", -$pid;
      select(undef, undef, undef, 0.2);
      kill "KILL", -$pid;
    }
    waitpid $pid, 0;
    @t = sort { $a <=> $b } @t;
    if (!@t) {
      printf "%-10s no samples\n", $label;
      exit 0;
    }
    printf "%-10s p50=%6.1f ms  p90=%6.1f ms  max=%6.1f ms  (n=%d)\n",
      $label, $t[int(@t * .5)], $t[int(@t * .9)], $t[-1], scalar @t;
  ' "$label" "$@"
}

# Time a ~2 MB download over SSH to /dev/null and print MB/s (bounded at 30s).
thru_hop() {
  local label=$1 remote_cmd=$2
  shift 2
  # shellcheck disable=SC2016  # Perl variables below, not Bash.
  perl -MIO::Select -MTime::HiRes=time -e '
    my ($label, $rcmd, @ssh_args) = @ARGV;
    pipe(my $pr, my $cw) or die "pipe: $!\n";
    my $t0 = time;
    my $pid = fork();
    die "fork: $!\n" unless defined $pid;
    if ($pid == 0) {
      setpgrp(0, 0);
      close $pr;
      open(STDIN,  "<", "/dev/null");
      open(STDOUT, ">&", $cw) or exit 127;
      open(STDERR, ">", "/dev/null");
      close $cw;
      exec("ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=15",
           "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=3",
           @ssh_args, $rcmd);
      exit 127;
    }
    close $cw;
    my $sel = IO::Select->new($pr);
    my $deadline = $t0 + 30;
    my $bytes = 0;
    my $timed_out = 0;
    while (1) {
      my $rem = $deadline - time;
      if ($rem <= 0) {
        $timed_out = 1;
        last;
      }
      if (!$sel->can_read($rem)) {
        $timed_out = 1;
        last;
      }
      my $n = sysread($pr, my $buf, 65536);
      last unless defined($n) && $n > 0;
      $bytes += $n;
    }
    close $pr;
    if ($timed_out) {
      kill "TERM", -$pid;
      select(undef, undef, undef, 0.2);
      kill "KILL", -$pid;
      waitpid $pid, 0;
      printf "%-18s failed (timeout)\n", $label;
      exit 0;
    }
    waitpid $pid, 0;
    my $rc = $?;
    my $elapsed = time - $t0;
    $elapsed = 0.001 if $elapsed < 0.001;
    if ($rc != 0 || $bytes == 0) {
      printf "%-18s failed\n", $label;
      exit 0;
    }
    my $mbps = ($bytes / 1_000_000) / $elapsed;
    printf "%-18s %6.2f MB/s  (%.2f MB in %.2f s)\n",
      $label, $mbps, $bytes / 1_000_000, $elapsed;
  ' "$label" "$remote_cmd" "$@"
}

probe_ssm() {
  local reg=${DEN_AWS_REGION:-}
  case "$reg" in
    *[!a-zA-Z0-9-]*) reg="" ;;
  esac
  local out
  # shellcheck disable=SC2016,SC2029  # runs in the guest; $reg is validated above.
  if ! out=$(run_bounded 35 ssh -o BatchMode=yes -o ConnectTimeout=15 -o ServerAliveInterval=5 -o ServerAliveCountMax=3 -F "$CFG" "lima-$VM" 'r="'"$reg"'";
    if [ -z "$r" ] && [ -r "$HOME/.config/den/link.env" ]; then
      r=$(sed -n "s/^[[:space:]]*DEN_AWS_REGION=//p" "$HOME/.config/den/link.env" | head -n 1 | tr -d "\"'\''[:space:]")
    fi
    [ -n "$r" ] || r="us-east-2"
    host="ssmmessages.$r.amazonaws.com"
    issuer=$(timeout 10 openssl s_client -servername "$host" -connect "$host:443" </dev/null 2>/dev/null | openssl x509 -noout -issuer 2>/dev/null | sed "s/^issuer=[[:space:]]*//")
    if [ -z "$issuer" ]; then
      tls_msg="TLS failed"
    else
      case "$issuer" in
        *Amazon*) tls_msg="TLS Amazon (not intercepted)" ;;
        *) tls_msg="TLS $issuer (INTERCEPTED by a proxy)" ;;
      esac
    fi
    tcp=""
    i=0
    while [ "$i" -lt 5 ]; do
      if t=$(timeout 4 curl -ks -o /dev/null -w "%{time_connect}" --connect-timeout 3 --max-time 4 "https://$host" 2>/dev/null); then
        case "$t" in
          ""|*[!0-9.]*) ;;
          *)
            ms_t=$(awk -v s="$t" "BEGIN { printf \"%.1f\", s * 1000 }")
            tcp="${tcp:+$tcp }$ms_t"
            ;;
        esac
      fi
      i=$((i + 1))
    done
    if [ -n "$tcp" ]; then tcp_msg="tcp connect $tcp ms"; else tcp_msg="tcp connect failed"; fi
    printf "ssm        region %s  %s  %s\n" "$r" "$tls_msg" "$tcp_msg"
  ' 2>/dev/null) || [ -z "$out" ]; then
    echo "ssm        failed"
    return
  fi
  printf '%s\n' "$out"
}

probe_ec2_box() {
  local out
  # shellcheck disable=SC2016  # runs on the EC2 box.
  if ! out=$(run_bounded 30 ssh -o BatchMode=yes -o ConnectTimeout=15 -o ServerAliveInterval=5 -o ServerAliveCountMax=3 "$EC2_HOST" 'python3 -I -c "
import time
late=[]
for _ in range(400):
    t=time.perf_counter(); time.sleep(0.005); late.append((time.perf_counter()-t-0.005)*1000)
late.sort(); q=lambda p: late[min(399,int(p*400))]
print(\"ec2 box    wakeup p50=%.1f ms  p99=%.1f ms  max=%.1f ms\" % (q(.5), q(.99), late[-1]))
"; printf "ec2 box    load %s  " "$(cut -d" " -f1-3 /proc/loadavg)"; if [ -r /proc/pressure/cpu ]; then cp=$(sed -n "s/^some avg10=\([^ ]*\) avg60=\([^ ]*\).*/cpu pressure \1% (10s) \2% (60s)/p" /proc/pressure/cpu); echo "${cp:-cpu pressure n/a}"; else echo "cpu pressure n/a"; fi' 2>/dev/null) || [ -z "$out" ]; then
    echo "ec2 box    failed"
    return
  fi
  printf '%s\n' "$out"
}

extract_p50() {
  sed -n 's/.*p50= *\([0-9.]*\).*/\1/p'
}

extract_mbps() {
  awk '{ for (i = 1; i <= NF; i++) if ($i == "MB/s" && i > 1) { print $(i - 1); exit } }'
}

fmt_mbps() {
  if [ -n "$1" ]; then
    printf '%s MB/s' "$1"
  else
    printf 'n/a'
  fi
}

if ec2_has_proxy; then
  TEXT_CMD='awk '\''BEGIN{e=sprintf("%c",27); l=e"[32mOK"e"[0m  assistant: reading src/main.ts  tokens=1234  latency=12.3ms  status=running\n"; while(n<2000000){printf "%s",l; n+=length(l)}}'\'''

  lima_echo_line=$(echo_hop "echo lima" -F "$CFG" "lima-$VM")
  printf '%s\n' "$lima_echo_line"
  ec2_echo_line=$(echo_hop "echo ec2" "$EC2_HOST")
  printf '%s\n' "$ec2_echo_line"

  thru_hop "thru lima" "head -c 2000000 /dev/urandom" -F "$CFG" "lima-$VM"
  ec2_thru_line=$(thru_hop "thru ec2" "head -c 2000000 /dev/urandom" "$EC2_HOST")
  printf '%s\n' "$ec2_thru_line"
  text_thru_line=$(thru_hop "thru ec2 (text)" "$TEXT_CMD" "$EC2_HOST")
  printf '%s\n' "$text_thru_line"
  text_c_thru_line=$(thru_hop "thru ec2 -C (text)" "$TEXT_CMD" -C "$EC2_HOST")
  printf '%s\n' "$text_c_thru_line"

  probe_ssm
  probe_ec2_box

  lima_p50=$(printf '%s\n' "$lima_echo_line" | extract_p50)
  ec2_p50=$(printf '%s\n' "$ec2_echo_line" | extract_p50)
  if [ -n "$lima_p50" ] && [ -n "$ec2_p50" ]; then
    diff_ms=$(awk -v e="$ec2_p50" -v l="$lima_p50" 'BEGIN { d = e - l; if (d < 0) d = 0; printf "%.1f", d }')
    printf 'keystroke round trip ~ %s ms: Lima hop %s ms, SSM + AWS + jump host ~ %s ms\n' "$ec2_p50" "$lima_p50" "$diff_ms"
  else
    printf 'keystroke round trip: unavailable (echo lima: %s; echo ec2: %s)\n' "${lima_p50:-no samples}" "${ec2_p50:-no samples}"
  fi

  ec2_mbps=$(printf '%s\n' "$ec2_thru_line" | extract_mbps)
  text_mbps=$(printf '%s\n' "$text_thru_line" | extract_mbps)
  text_c_mbps=$(printf '%s\n' "$text_c_thru_line" | extract_mbps)
  printf 'throughput ec2 %s (text %s, with -C %s)\n' \
    "$(fmt_mbps "$ec2_mbps")" "$(fmt_mbps "$text_mbps")" "$(fmt_mbps "$text_c_mbps")"
fi
