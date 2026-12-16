#!/bin/bash
# burn: free the agent VM fast. Run it INSIDE the guest when it is starved.
# Kills every process of this user that is not an agent, an agent's MCP server
# or infrastructure, closes idle agent TUIs (SIGTERM only), stops all Docker
# containers, and cleans disk (old agent files, Docker build cache/unused
# images, user journal). No prompt.
#   burn            list, kill, close idle agents, stop containers, clean disk, show uptime and free
#   burn -n         dry run: list kill set, idle agent report, and dry disk report; touch nothing
#   burn --disk     clean disk only (live: agent files, Docker cache/images, user journal); no kill, no containers
#   burn --disk -n  dry disk report only; delete nothing
#   burn --plan     pure classifier: a TAB process table on stdin
#                   (pid, ppid, user, comm, args) -> KILL/KEEP lines. For tests.
# Env knobs: BURN_DAYS (default 7), BURN_IDLE_HOURS (default 24), BURN_MCP_GRACE (default 300).
# The rules live in one awk program, so live mode and --plan cannot drift.
set -u

say() { printf 'burn: %s\n' "$*"; }

# classify: process table on stdin, one KILL/KEEP line per process of $user.
# First matching rule wins (see the README: "burn: free the guest fast").
classify() { # classify USER SELF
  awk -v user="$1" -v self="$2" '
BEGIN { FS = "\t" }
{
  pid = $1; par[pid] = $2; usr[pid] = $3; cm[pid] = $4
  a = $5
  for (i = 6; i <= NF; i++) a = a "\t" $i
  ar[pid] = a; order[++n] = pid
}
function isshell(c) { return c == "zsh" || c == "bash" || c == "sh" || c == "fish" || c == "dash" }
# istofu(pid): 1 when pid or any ancestor is tofu or terraform.
function istofu(p,   g) {
  for (g = 0; p != "" && (p in par) && g < 4096; g++) {
    if (cm[p] == "tofu" || cm[p] == "terraform") return 1
    p = par[p]
  }
  return 0
}
# prog(p): the program basename of pid, from argv0, or from argv1 when argv0 is
# a runtime (node, bun): a shim or an update can change comm, not the program.
function prog(p,   a, b, t) {
  a = ar[p]; gsub(/\t/, " ", a); sub(/^ +/, "", a)
  b = a; sub(/ .*/, "", b); sub(/.*\//, "", b)
  if (b == "node" || b == "bun" || b == "deno") {
    t = a; sub(/^[^ ]+ +/, "", t)
    while (t ~ /^-/) sub(/^[^ ]+ */, "", t) # skip runtime flags
    sub(/ .*/, "", t); sub(/.*\//, "", t); b = t
  }
  return b
}
# isagent(pid): claude and opencode under any comm (claude runs as its
# version, e.g. 2.1.331), including the opencode server and claude --print.
function isagent(p,   c, b) {
  c = cm[p]; b = prog(p)
  return c == "claude" || c == "opencode" || c ~ /^[0-9]+\.[0-9]+\.[0-9]+$/ ||
    b == "claude" || b == "opencode" || index(ar[p], "/claude/versions/") > 0
}
# isinfra(pid): never touched. rex server and the harness serve by args too.
function isinfra(p,   c) {
  c = cm[p]
  return c == "systemd" || c == "(sd-pam)" || c == "dbus-daemon" || c == "rex" || c == "sshd" ||
    c == "ssh-agent" || c == "gpg-agent" || c == "tmux" ||
    prog(p) == "rex" || index(ar[p], "/harness/src/serve/") > 0
}
function iseditor(c) {
  return c == "vim" || c == "nvim" || c == "nano" || c == "less" || c == "man" ||
    c == "htop" || c == "top" || c == "btop"
}
# up(pid, needle): 1 when pid or any ancestor has needle in its args.
function up(p, needle,   g) {
  for (g = 0; p != "" && (p in par) && g < 4096; g++) {
    if (index(ar[p], needle) > 0) return 1
    p = par[p]
  }
  return 0
}
END {
  p = self
  while (p != "" && !(p in sa)) { sa[p] = 1; if (!(p in par)) break; p = par[p] }
  for (k = 1; k <= n; k++) {
    pid = order[k]
    if (usr[pid] != user) continue
    c = cm[pid]; v = "KILL"; why = "not an agent"
    if (pid in sa) { v = "KEEP"; why = "self" }
    else if (isagent(pid)) { v = "KEEP"; why = "agent" }
    else if (isinfra(pid)) { v = "KEEP"; why = "infra" }
    else if (up(pid, "/.vscode-server/")) { v = "KEEP"; why = "vscode" }
    else if (up(pid, "ob sync") || up(pid, "obsidian-headless")) { v = "KEEP"; why = "obsidian" }
    else if (iseditor(c)) { v = "KEEP"; why = "editor" }
    else if (isshell(c) && (par[pid] in cm) &&
             (cm[par[pid]] == "rex" || cm[par[pid]] == "sshd" || cm[par[pid]] == "tmux")) {
      v = "KEEP"; why = "pane shell"
    } else {
      # Any shell between the process and its nearest agent makes it a tool
      # run: a sandbox wrapper (bwrap) may sit between the agent and the shell.
      q = pid; found = 0; sh = 0
      for (g = 0; (q in par) && g < 4096; g++) {
        if (isshell(cm[q])) sh = 1
        if (!(par[q] in cm)) break
        if (isagent(par[q])) { found = 1; break }
        q = par[q]
      }
      if (found) {
        if (sh) { v = "KILL"; why = "agent tool run" }
        else { v = "KEEP"; why = "agent MCP or helper" }
      }
    }
    # tofu, terraform and their providers get SIGINT only (see main).
    if (v == "KILL" && istofu(pid)) why = "tofu"
    gsub(/ /, "_", c)
    print v, pid, c, why
  }
}'
}

# table: this host process table as the TAB format classify reads. Drops the
# helpers of this script (ppid = $$), so burn never lists its own ps and awk.
# comm is padded to 16 columns so a comm with spaces still parses.
table() { # table SELF
  ps -e -w -w -o pid=,ppid=,user:32=,comm:16=,args= | awk -v self="$1" '
{
  line = $0
  sub(/^ +/, "", line); pid = line; sub(/ .*/, "", pid); sub(/^[^ ]+ +/, "", line)
  ppid = line; sub(/ .*/, "", ppid); sub(/^[^ ]+ +/, "", line)
  usr = line; sub(/ .*/, "", usr); sub(/^[^ ]+ +/, "", line)
  comm = substr(line, 1, 16); sub(/ +$/, "", comm)
  args = substr(line, 18)
  if (ppid == self) next
  printf "%s\t%s\t%s\t%s\t%s\n", pid, ppid, usr, comm, args
}'
}

# stat_of PID: field 22 of /proc/PID/stat (clock ticks since boot), the one
# value that tells a reused PID from the process we listed. Prints the state
# letter too, so a zombie counts as gone.
stat_of() { # stat_of PID -> "STATE START"
  local s
  s=$(cat "/proc/$1/stat" 2>/dev/null) || return 1
  s=${s##*) } # cut "pid (comm) "; the comm may hold spaces and parentheses
  local -a f
  read -ra f <<<"$s"
  printf '%s %s\n' "${f[0]}" "${f[19]}"
}

# ticks_of PLAN: "pid ticks" (utime + stime, fields 14 and 15 of the full
# stat line) for every pid in the plan; a pid that is gone prints nothing.
ticks_of() { # ticks_of PLAN
  local pid s
  local -a f
  while read -r _ pid _; do
    s=$(cat "/proc/$pid/stat" 2>/dev/null) || continue
    s=${s##*) } # cut "pid (comm) "; the comm may hold spaces and parentheses
    read -ra f <<<"$s"
    printf '%s %s\n' "$pid" $((${f[11]:-0} + ${f[12]:-0}))
  done <"$1"
}

# sample_cpu PLAN: "pid cpu%" per plan pid, from two /proc samples 1 s apart
# (CPU use now, not the lifetime average of ps). "-" when a pid is gone.
sample_cpu() { # sample_cpu PLAN
  local t1 t2 e0 e1 hz
  t1=$(mktemp)
  t2=$(mktemp)
  hz=$(getconf CLK_TCK 2>/dev/null) || hz=100
  e0=${EPOCHREALTIME:-0}
  ticks_of "$1" >"$t1"
  sleep 1
  ticks_of "$1" >"$t2"
  e1=${EPOCHREALTIME:-1}
  awk -v hz="$hz" -v e0="${e0/,/.}" -v e1="${e1/,/.}" -v f1="$t1" -v f2="$t2" '
FILENAME == f1 { a[$1] = $2; next }
FILENAME == f2 { b[$1] = $2; next }
{
  el = e1 - e0; if (el <= 0) el = 1
  # plan lines are "KILL pid comm why": the pid is $2
  if (($2 in a) && ($2 in b)) printf "%s %.1f\n", $2, (b[$2] - a[$2]) / hz / el * 100
  else printf "%s -\n", $2
}' "$t1" "$t2" "$1"
  rm -f "$t1" "$t2"
}

# render_table PLAN PSFILE CPUFILE TBLFILE: the kill list as a boxed table,
# grouped by owning agent (subtotal per group, groups by RSS), rows by RSS then
# CPU, with a totals row and the summary line. PLAN is KILL lines, PSFILE is
# "pid rss-KiB etime", CPUFILE is "pid cpu%" ("-" = gone), TBLFILE is the TAB
# process table (pid ppid user comm args). Color only on a terminal.
# Strings are padded before color and borders are added: mawk length() counts bytes.
render_table() { # render_table PLAN PSFILE CPUFILE TBLFILE
  local color=0
  if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then color=1; fi
  awk -v f1="$1" -v f2="$2" -v f3="$3" -v f4="$4" -v color="$color" '
FILENAME == f4 {
  n4 = split($0, t, "\t"); q = t[1]
  tpp[q] = t[2]; tcm[q] = t[4]
  a = t[5]; for (i = 6; i <= n4; i++) a = a " " t[i]
  targs[q] = a; next
}
FILENAME == f1 {
  if ($1 != "KILL" || ($2 in seen)) next
  seen[$2] = 1; ids[++n] = $2; cm[$2] = $3
  w = $4; for (i = 5; i <= NF; i++) w = w " " $i
  why[$2] = w; next
}
FILENAME == f2 { rss[$1] = $2; et[$1] = $3; next }
FILENAME == f3 { cpu[$1] = $2; next }
function pad(s, w, right) { return sprintf(right ? "%" w "s" : "%-" w "s", s) }
function cv(p) { return ((p in cpu) && cpu[p] != "-") ? cpu[p] + 0 : -1 }
function cs(p) { return cv(p) < 0 ? "-" : sprintf("%.1f", cv(p)) }
# kc(p): the command to kill this one row by hand, the same way burn would:
# SIGTERM, but SIGINT for tofu/terraform; their providers end with tofu.
function kc(p) {
  if (why[p] != "tofu") return "kill " p
  return (cm[p] == "tofu" || cm[p] == "terraform") ? "kill -INT " p : "# ends with its tofu"
}
function base(s) { sub(/ .*/, "", s); sub(/.*\//, "", s); return s }
# pname(p): real program from args: argv0 basename; past node/bun/deno/python
# flags, python -m X gives X, else the next arg basename. Falls back to comm.
function pname(p,   nt, tk, i, b, py, r) {
  if (!(p in targs)) return substr(cm[p], 1, 20)
  nt = split(targs[p], tk, " "); b = base(tk[1]); r = b
  py = (b ~ /^python[0-9.]*$/)
  if (py || b == "node" || b == "bun" || b == "deno") {
    i = 2
    while (i <= nt && tk[i] ~ /^-/) {
      if (py && tk[i] == "-m" && tk[i + 1] != "") { i++; r = tk[i]; i = nt + 2; break }
      i++
    }
    if (i <= nt) r = base(tk[i])
  }
  if (r == "") r = cm[p]
  return substr(r, 1, 20)
}
function isag(q,   c, a, a0, a1) {
  c = tcm[q]; a = targs[q]
  a0 = base(a); sub(/^[^ ]+ +/, "", a); a1 = base(a)
  return c == "claude" || c == "opencode" || c ~ /^[0-9]+\.[0-9]+\.[0-9]+$/ ||
    a0 == "claude" || a0 == "opencode" || a1 == "claude" || a1 == "opencode" ||
    index(targs[q], "/claude/versions/") > 0
}
# owner(p): label of the nearest agent ancestor of p, or the orphan group.
function owner(p,   q, g, a, k, s, f, id) {
  q = tpp[p]
  for (g = 0; q != "" && (q in tcm) && g < 4096; g++) {
    if (isag(q)) {
      a = targs[q]; a0 = base(a); a1 = a; sub(/^[^ ]+ +/, "", a1); a1 = base(a1)
      k = (tcm[q] == "opencode" || a0 == "opencode" || a1 == "opencode") ? "opencode" : "claude"
      s = k " " q
      if (match(targs[q], /--(session|resume)[ =][^ ]+/)) {
        f = substr(targs[q], RSTART, RLENGTH); id = f
        sub(/[ =].*/, "", f); sub(/^[^ =]+[ =]/, "", id)
        s = s " " f " " substr(id, 1, 12)
      }
      return s
    }
    q = tpp[q]
  }
  return "no agent (orphans and your jobs)"
}
function wmax(k, s) { if (length(s) > W[k]) W[k] = length(s) }
function paint(c, s) { return (color + 0 && c != "") ? c s esc "[0m" : s }
function border(l, m, r,   s, k, d, i) {
  s = l
  for (k = 1; k <= 7; k++) {
    d = ""; for (i = 0; i < W[k] + 2; i++) d = d "─"
    s = s d (k < 7 ? m : r)
  }
  print s
}
# line(c1..c7, st, cc): cells are already padded plain text; st colors the row, cc the CPU cell.
function line(c1, c2, c3, c4, c5, c6, c7, st, cc) {
  print "│ " paint(st, c1) " │ " paint(st, c2) " │ " paint(cc != "" ? cc : st, c3) " │ " paint(st, c4) " │ " paint(st, c5) " │ " paint(st, c6) " │ " paint(st, c7) " │"
}
END {
  if (n == 0) { print "burn: nothing to kill"; exit }
  # insertion sort: RSS desc, then CPU desc
  for (i = 1; i <= n; i++) {
    x = ids[i]; j = i - 1
    while (j >= 1 && (rss[ids[j]] + 0 < rss[x] + 0 ||
           (rss[ids[j]] + 0 == rss[x] + 0 && cv(ids[j]) < cv(x)))) { ids[j + 1] = ids[j]; j-- }
    ids[j + 1] = x
  }
  # group every killed pid under its nearest agent ancestor
  for (i = 1; i <= n; i++) {
    p = ids[i]; g = owner(p); own[p] = g
    if (!(g in gk)) { gl[++ng] = g; gk[g] = 0 }
    gk[g] += rss[p]; gn[g]++; gc[g] += (cv(p) >= 0 ? cv(p) : 0)
    tk += rss[p]; tc += (cv(p) >= 0 ? cv(p) : 0)
  }
  for (i = 2; i <= ng; i++) {
    x = gl[i]; j = i - 1
    while (j >= 1 && gk[gl[j]] < gk[x]) { gl[j + 1] = gl[j]; j-- }
    gl[j + 1] = x
  }
  ts = sprintf("%.1f", tc); tm = int(tk / 1024)
  # widths from the plain text
  W[1] = 3; W[2] = 7; W[3] = 4; W[4] = 7; W[5] = 3; W[6] = 3; W[7] = 9
  for (i = 1; i <= n; i++) {
    p = ids[i]; prg[p] = pname(p)
    wmax(1, p); wmax(2, prg[p]); wmax(3, cs(p)); wmax(4, int(rss[p] / 1024))
    wmax(5, (p in et) ? et[p] : "-"); wmax(6, why[p]); wmax(7, kc(p))
  }
  wmax(1, n); wmax(2, "TOTAL"); wmax(2, "subtotal"); wmax(3, ts); wmax(4, tm)
  for (i = 1; i <= ng; i++) {
    g = gl[i]; wmax(1, gn[g]); wmax(3, sprintf("%.1f", gc[g])); wmax(4, int(gk[g] / 1024))
  }
  tw = 18; for (k = 1; k <= 7; k++) tw += W[k]
  for (i = 1; i <= ng; i++) if (length(gl[i]) > tw) { W[7] += length(gl[i]) - tw; tw = length(gl[i]) }
  esc = sprintf("%c", 27)
  B = esc "[1m"; D = esc "[2m"; R = esc "[31m"; Y = esc "[33m"
  border("┌", "┬", "┐")
  line(pad("PID", W[1], 1), pad("PROGRAM", W[2], 0), pad("CPU%", W[3], 1), pad("RSS MiB", W[4], 1), pad("AGE", W[5], 0), pad("WHY", W[6], 0), pad("KILL WITH", W[7], 0), B)
  for (i = 1; i <= ng; i++) {
    g = gl[i]
    border("├", "┴", "┤")
    print "│ " paint(B, pad(g, tw, 0)) " │"
    border("├", "┬", "┤")
    for (r = 1; r <= n; r++) {
      p = ids[r]; if (own[p] != g) continue
      st = (cv(p) < 1) ? D : ""
      cc = cv(p) >= 50 ? R : (cv(p) >= 10 ? Y : st)
      line(pad(p, W[1], 1), pad(prg[p], W[2], 0), pad(cs(p), W[3], 1), pad(int(rss[p] / 1024), W[4], 1), pad((p in et) ? et[p] : "-", W[5], 0), pad(why[p], W[6], 0), pad(kc(p), W[7], 0), st, cc)
    }
    border("├", "┼", "┤")
    line(pad(gn[g], W[1], 1), pad("subtotal", W[2], 0), pad(sprintf("%.1f", gc[g]), W[3], 1), pad(int(gk[g] / 1024), W[4], 1), pad("", W[5], 0), pad("", W[6], 0), pad("", W[7], 0), B)
  }
  border("├", "┼", "┤")
  line(pad(n, W[1], 1), pad("TOTAL", W[2], 0), pad(ts, W[3], 1), pad(tm, W[4], 1), pad("", W[5], 0), pad("", W[6], 0), pad("", W[7], 0), B)
  border("└", "┴", "┘")
  printf "burn: %d process(es) to kill, %d MiB RSS, %s%% CPU now\n", n, tm, ts
}' "$1" "$2" "$3" "$4"
}

K_PIDS=()
K_START=()

alive() { # alive IDX: the listed process still runs (same start time, not a zombie)
  local st
  st=$(stat_of "${K_PIDS[$1]}") || return 1
  [ "${st%% *}" != Z ] && [ "${st##* }" = "${K_START[$1]}" ]
}

sig() { # sig SIGNAL IDX: signal only an owned, live, same-start process
  local pid=${K_PIDS[$2]}
  [ "$pid" -gt 1 ] || return 0
  [ -O "/proc/$pid" ] || return 0
  alive "$2" || return 0
  kill "-$1" "$pid" 2>/dev/null || true
}

wait_gone() { # wait_gone SECONDS IDXS...: up to SECONDS for them all to exit
  local secs=$1 i n left
  shift
  for ((n = 0; n < secs * 5; n++)); do
    left=0
    for i in "$@"; do alive "$i" && left=1; done
    [ "$left" = 0 ] && return 0
    sleep 0.2
  done
  return 0
}

stop_containers() {
  if ! command -v docker >/dev/null 2>&1; then
    say "docker is not installed; no containers to stop"
    return 0
  fi
  local ids names id
  if ! ids=$(docker ps -q 2>/dev/null); then
    say "docker does not answer; containers not stopped"
    return 0
  fi
  if [ -z "$ids" ]; then
    say "no running containers"
    return 0
  fi
  names=$(docker ps --format '{{.Names}}' 2>/dev/null | tr '\n' ' ')
  local -a list=()
  while IFS= read -r id; do list+=("$id"); done <<<"$ids"
  say "stopping ${#list[@]} container(s): $names"
  docker stop -t 5 "${list[@]}" >/dev/null 2>&1 || say "docker stop reported an error"
}

clean_claude_versions() { # clean_claude_versions DRY UID HOME_PREFIX
  local dry=$1 uid=$2 vdir="$3/.local/share/claude/versions"
  [ -d "$vdir" ] && [ ! -L "$vdir" ] || return 0

  local -a versions=()
  local f
  while IFS= read -r -d '' f; do
    [ -n "$f" ] && versions+=("$f")
  done < <(find "$vdir" -maxdepth 1 -xdev -type f -user "$uid" -print0 2>/dev/null | sort -zV)

  local nv=${#versions[@]}
  [ "$nv" -gt 1 ] || return 0

  local -A exe_set=()
  local p
  while IFS= read -r -d '' p; do
    [ -n "$p" ] && exe_set["$p"]=1
  done < <(printf '%s\0' /proc/[0-9]*/exe | xargs -0 -r readlink -z 2>/dev/null)

  local -a cmd_hits=()
  local tok
  while IFS= read -r -d '' tok; do
    case $tok in *"$vdir"*) cmd_hits+=("$tok") ;; esac
  done < <(printf '%s\0' /proc/[0-9]*/cmdline | xargs -0 -r cat 2>/dev/null)

  local i count=0 bytes=0 size in_use rest
  # Stop at nv - 1 so the newest version (last after sort -V) is always kept.
  for ((i = 0; i < nv - 1; i++)); do
    f=${versions[$i]}
    [ -n "${open_fds[$f]:-}" ] && continue
    in_use=0
    if [ -n "${exe_set[$f]:-}" ]; then
      in_use=1
    elif [ "${#cmd_hits[@]}" -gt 0 ]; then
      for tok in "${cmd_hits[@]}"; do
        if [ "$tok" = "$f" ]; then
          in_use=1
          break
        elif [[ "$tok" == *"$f"* ]]; then
          rest=${tok#*"$f"}
          # Guard against prefix false-match (e.g. 2.1.3 inside 2.1.336).
          case $rest in "" | [[:space:]]* | \"* | \'* | \;* | \&* | \|* | \)*)
            in_use=1
            break
            ;;
          esac
        fi
      done
    fi
    [ "$in_use" = 1 ] && continue

    size=$(stat -c %s -- "$f" 2>/dev/null) || size=0
    if [ "$dry" = 1 ]; then
      count=$((count + 1))
      bytes=$((bytes + size))
    elif rm -f -- "$f" 2>/dev/null; then
      count=$((count + 1))
      bytes=$((bytes + size))
    fi
  done

  if [ "$count" -gt 0 ]; then
    say "disk $vdir: $count file(s), $((bytes / 1048576)) MiB"
    disk_total_bytes=$((disk_total_bytes + bytes))
  fi
  return 0
}

clean_age_root() { # clean_age_root DRY UID DAYS ROOT [PATH_GLOB]
  local dry=$1 uid=$2 days=$3 root=$4 path_glob=${5:-}
  [ -d "$root" ] && [ ! -L "$root" ] || return 0

  local -a extra=()
  local -a dir_extra=()
  if [ -n "$path_glob" ]; then
    # Anchor to the root: -path matches the whole path, and HOME may hold the pattern too.
    extra=(-path "$root/$path_glob/*")
    dir_extra=(-path "$root/$path_glob")
  fi

  # Snapshot old dirs before unlinking files: unlinking bumps parent mtime to now.
  local dirs_file="" list_file=""
  if [ "$dry" = 0 ]; then
    dirs_file=$(mktemp)
    list_file=$(mktemp)
    find "$root" -depth -mindepth 1 -xdev -type d -user "$uid" "${dir_extra[@]}" -mtime "+$days" -print0 2>/dev/null >"$dirs_file"
  fi

  local count=0 bytes=0
  if command -v gawk >/dev/null 2>&1; then
    read -r count bytes < <(
      find "$root" -xdev -type f -user "$uid" "${extra[@]}" -mtime "+$days" -printf '%s\0%p\0' 2>/dev/null |
        gawk -v f1="$open_fds_file" -v dry="$dry" -v out="$list_file" '
          BEGIN { RS = "\0"; c = 0; b = 0 }
          FILENAME == f1 { if ($0 != "") open_fd[$0] = 1; next }
          {
            sz = $0
            if ((getline path) <= 0) exit
            if (path == "" || (path in open_fd)) next
            c++; b += sz
            if (!dry) printf "%s%c", path, 0 > out
          }
          END {
            if (!dry && c > 0) close(out)
            printf "%d %d\n", c, b
          }
        ' "$open_fds_file" -
    )
  else
    local size path
    while IFS= read -r -d '' size && IFS= read -r -d '' path; do
      [ -n "$path" ] || continue
      [ -n "${open_fds[$path]:-}" ] && continue
      count=$((count + 1))
      bytes=$((bytes + size))
      [ "$dry" = 0 ] && printf '%s\0' "$path" >>"$list_file"
    done < <(find "$root" -xdev -type f -user "$uid" "${extra[@]}" -mtime "+$days" -printf '%s\0%p\0' 2>/dev/null)
  fi

  if [ "$dry" = 0 ]; then
    if [ "$count" -gt 0 ] && [ -s "$list_file" ]; then
      xargs -0 -r rm -f -- <"$list_file" 2>/dev/null || true
    fi
    if [ -s "$dirs_file" ]; then
      xargs -0 -r rmdir -- <"$dirs_file" 2>/dev/null || true
    fi
    rm -f "$list_file" "$dirs_file"
  fi

  if [ "$count" -gt 0 ]; then
    say "disk $root: $count file(s), $((bytes / 1048576)) MiB"
    disk_total_bytes=$((disk_total_bytes + bytes))
  fi
  return 0
}

clean_docker() { # clean_docker DRY
  local dry=$1
  if ! command -v docker >/dev/null 2>&1; then
    say "disk docker: docker is not installed; skipping"
    return 0
  fi
  if [ "$dry" = 1 ]; then
    local df_out lines
    if ! df_out=$(docker system df 2>/dev/null); then
      say "disk docker: docker does not answer; skipping"
      return 0
    fi
    lines=$(printf '%s\n' "$df_out" | awk '
      $1 == "Images" && NF >= 5 {
        r = $5; for (i = 6; i <= NF; i++) r = r " " $i
        printf "burn: disk docker: Images %s reclaimable\n", r
      }
      $1 == "Build" && $2 == "Cache" && NF >= 6 {
        r = $6; for (i = 7; i <= NF; i++) r = r " " $i
        printf "burn: disk docker: Build Cache %s reclaimable\n", r
      }
    ')
    if [ -n "$lines" ]; then
      printf '%s\n' "$lines"
    else
      say "disk docker: 0B reclaimable"
    fi
    return 0
  fi

  if ! docker info >/dev/null 2>&1; then
    say "disk docker: docker does not answer; skipping"
    return 0
  fi
  local b_out i_out err=0
  b_out=$(docker builder prune -a -f 2>/dev/null) || err=1
  i_out=$(docker image prune -a -f 2>/dev/null) || err=1
  say "disk docker: pruned build cache and unused images"
  printf '%s\n%s\n' "$b_out" "$i_out" | awk '/Total reclaimed space/ { printf "burn: disk docker: %s\n", $0 }'
  [ "$err" = 1 ] && say "disk docker: prune reported an error"
  return 0
}

clean_journal() { # clean_journal DRY DAYS
  local dry=$1 days=$2
  if ! command -v journalctl >/dev/null 2>&1; then
    say "disk journal: journalctl is not installed; skipping"
    return 0
  fi
  if [ "$dry" = 1 ]; then
    local out
    if out=$(journalctl --user --disk-usage 2>/dev/null) && [ -n "$out" ]; then
      say "disk journal: $out"
    else
      say "disk journal: unable to read user journal usage"
    fi
    return 0
  fi
  if journalctl --user --quiet --vacuum-time="${days}d" >/dev/null 2>&1; then
    say "disk journal: vacuumed user journal older than ${days}d"
  else
    say "disk journal: unable to vacuum user journal"
  fi
  return 0
}

clean_disk() { # clean_disk dry|live
  local dry=0
  [ "${1:-}" = dry ] && dry=1

  local home=${BURN_HOME:-$HOME}
  local tmp=${BURN_TMPDIR:-/tmp}
  local days=${BURN_DAYS:-7}
  local uid
  uid=$(id -u)
  home=${home%/}
  tmp=${tmp%/}

  # Build the open-file set once before deleting so we never unlink an active fd.
  local open_fds_file
  open_fds_file=$(mktemp)
  printf '%s\0' /proc/[0-9]*/fd/* | xargs -0 -r readlink -z 2>/dev/null >"$open_fds_file"
  local -A open_fds=()
  local p
  while IFS= read -r -d '' p; do
    [ -n "$p" ] && open_fds["$p"]=1
  done <"$open_fds_file"

  local disk_total_bytes=0
  clean_claude_versions "$dry" "$uid" "$home"
  clean_age_root "$dry" "$uid" "$days" "$home/.cache/claude-cli-nodejs" "*/mcp-logs-*"
  clean_age_root "$dry" "$uid" "$days" "$home/.local/share/opencode/shell"
  clean_age_root "$dry" "$uid" "$days" "$home/.local/share/opencode/tool-output"
  clean_age_root "$dry" "$uid" "$days" "$home/.local/share/opencode/log"
  clean_age_root "$dry" "$uid" "$days" "$home/.claude/debug"
  clean_age_root "$dry" "$uid" "$days" "$home/.claude/shell-snapshots"
  clean_age_root "$dry" "$uid" "$days" "$home/.claude/paste-cache"
  clean_age_root "$dry" "$uid" "$days" "$tmp/claude-$uid"
  clean_age_root "$dry" "$uid" "$days" "$tmp/opencode"
  rm -f "$open_fds_file"

  local total_mib=$((disk_total_bytes / 1048576))
  if [ "$dry" = 1 ]; then
    say "disk: would free $total_mib MiB"
  else
    say "disk: freed $total_mib MiB"
  fi
  clean_docker "$dry"
  clean_journal "$dry" "$days"
  return 0
}

# find_idle_agents UPS_FILE SELF IDLE_HOURS MCP_GRACE: emit TAB rows for old claude/opencode
# TUI sessions of this user (excluding opencode serve, --print/-p, burn's ancestors,
# and burn's own tty).
find_idle_agents() { # find_idle_agents UPS_FILE SELF IDLE_HOURS MCP_GRACE
  awk -v self="$2" -v min_sec="$(($3 * 3600))" -v mcp_grace="$4" '
{
  line = $0
  sub(/^ +/, "", line); pid = line; sub(/ .*/, "", pid); sub(/^[^ ]+ +/, "", line)
  ppid = line; sub(/ .*/, "", ppid); sub(/^[^ ]+ +/, "", line)
  r = line; sub(/ .*/, "", r); sub(/^[^ ]+ +/, "", line)
  ets = line; sub(/ .*/, "", ets); sub(/^[^ ]+ +/, "", line)
  et = line; sub(/ .*/, "", et); sub(/^[^ ]+ +/, "", line)
  tt = line; sub(/ .*/, "", tt); sub(/^[^ ]+ +/, "", line)
  c = substr(line, 1, 16); sub(/ +$/, "", c)
  a = substr(line, 18)
  par[pid] = ppid; rss[pid] = r; etimes[pid] = ets; etime[pid] = et
  tty[pid] = tt; cm[pid] = c; ar[pid] = a; order[++n] = pid
}
function isshell(c) { return c == "zsh" || c == "bash" || c == "sh" || c == "fish" || c == "dash" }
function base(s) { sub(/ .*/, "", s); sub(/.*\//, "", s); return s }
function prog_a(a,   b, t) {
  gsub(/\t/, " ", a); sub(/^ +/, "", a)
  b = base(a)
  if (b == "node" || b == "bun" || b == "deno") {
    t = a; sub(/^[^ ]+ +/, "", t)
    while (t ~ /^-/) sub(/^[^ ]+ */, "", t)
    b = base(t)
  }
  return b
}
function isag(p,   c, a, b, a0, a1) {
  c = cm[p]; a = ar[p]; b = prog_a(a)
  a0 = base(a); a1 = a; sub(/^[^ ]+ +/, "", a1); a1 = base(a1)
  return c == "claude" || c == "opencode" || c ~ /^[0-9]+\.[0-9]+\.[0-9]+$/ ||
    b == "claude" || b == "opencode" || a0 == "claude" || a0 == "opencode" ||
    a1 == "claude" || a1 == "opencode" || index(a, "/claude/versions/") > 0
}
END {
  p = self
  while (p != "" && !(p in sa)) { sa[p] = 1; if (!(p in par)) break; p = par[p] }
  self_tty = (self in tty) ? tty[self] : "?"
  for (k = 1; k <= n; k++) {
    q = order[k]
    is_sh = isshell(cm[q])
    r = par[q]
    for (g = 0; r != "" && (r in par) && g < 4096; g++) {
      if (is_sh || ((etimes[r] + 0) - (etimes[q] + 0) > mcp_grace + 0)) has_sh[r] = 1
      r = par[r]
    }
  }
  for (k = 1; k <= n; k++) {
    p = order[k]
    if (tty[p] == "?" || tty[p] == "") continue
    if (p in sa) continue
    if (self_tty != "?" && self_tty != "" && tty[p] == self_tty) continue
    if (etimes[p] + 0 < min_sec) continue
    if (!isag(p)) continue
    a = ar[p]; gsub(/\t/, " ", a)
    if (a ~ /(^|[[:space:]])serve([[:space:]]|$)/) continue
    if (a ~ /(^|[[:space:]])(--print|-p)([[:space:]=]|$)/) continue
    a0 = base(a); a1 = a; sub(/^[^ ]+ +/, "", a1); a1 = base(a1); b = prog_a(a)
    kind = (cm[p] == "opencode" || b == "opencode" || a0 == "opencode" || a1 == "opencode") ? "opencode" : "claude"
    printf "%s\t%s\t%s\t%s\t%s\t%d\t%s\n", p, rss[p], etime[p], tty[p], kind, (p in has_sh) ? 1 : 0, a
  }
}' "$1"
}

# eval_idle_agents CAND_FILE CPU_FILE DRY IDLE_HOURS CLOSE_OUT:
# check session last activity (>= IDLE_HOURS), CPU < 1%, and no shell descendant;
# render table and write PIDs to close into CLOSE_OUT.
eval_idle_agents() { # eval_idle_agents CAND_FILE CPU_FILE DRY IDLE_HOURS CLOSE_OUT
  local cand=$1 cpu_file=$2 dry=$3 idle_hours=$4 close_out=$5
  if [ ! -s "$cand" ]; then
    say "no idle agent sessions older than ${idle_hours} h"
    return 0
  fi

  local home=${BURN_HOME:-$HOME}
  home=${home%/}
  local db="$home/.local/share/opencode/opencode.db"
  local have_sql=0
  if command -v sqlite3 >/dev/null 2>&1 && [ -r "$db" ]; then have_sql=1; fi

  local now enriched pid rss etime tty kind has_sh args cwd
  local sid ts age_sec last_h last_state slug pdir
  now=$(date +%s)
  enriched=$(mktemp)
  while IFS=$'\t' read -r pid rss etime tty kind has_sh args; do
    [ -n "$pid" ] || continue
    cwd=$(readlink "/proc/$pid/cwd" 2>/dev/null || true)
    last_h=-1
    last_state="no_activity_data"
    if [ "$kind" = opencode ]; then
      sid=$(printf '%s\n' "$args" | awk '
        match($0, /(^| )(-s|--session)[ =][^ ]+/) {
          s = substr($0, RSTART, RLENGTH)
          sub(/^ /, "", s); sub(/^(-s|--session)[ =]/, "", s)
          print s
        }
      ')
      if [ -z "$sid" ]; then
        last_state="no_session_id"
      elif [ "$have_sql" = 1 ] && [[ "$sid" =~ ^[A-Za-z0-9_.:-]+$ ]]; then
        ts=$(sqlite3 -readonly -cmd ".timeout 2000" "$db" "
          SELECT MAX(t) FROM (
            SELECT time_updated AS t FROM session_v2 WHERE id = '$sid' OR parent_id = '$sid'
            UNION ALL
            SELECT m.time_updated AS t FROM session_message m
              JOIN session_v2 s ON m.session_id = s.id
              WHERE s.id = '$sid' OR s.parent_id = '$sid'
          );
        " 2>/dev/null) || ts=""
        if [[ "$ts" =~ ^[0-9]+$ ]]; then
          [ "$ts" -gt 100000000000 ] && ts=$((ts / 1000))
          age_sec=$((now - ts))
          [ "$age_sec" -lt 0 ] && age_sec=0
          last_h=$((age_sec / 3600))
          if [ "$age_sec" -ge $((idle_hours * 3600)) ]; then
            last_state="idle"
          else
            last_state="active"
          fi
        fi
      fi
    else
      if [ -z "$cwd" ]; then
        last_state="no_transcript"
      else
        slug=${cwd//[\/.]/-}
        pdir="$home/.claude/projects/$slug"
        if [ ! -d "$pdir" ]; then
          last_state="no_transcript"
        else
          ts=$(find "$pdir" -type f -name '*.jsonl' -printf '%T@\n' 2>/dev/null |
            awk 'BEGIN { m = -1 } { if ($1 + 0 > m) m = $1 + 0 } END { if (m >= 0) printf "%d\n", m }')
          if [[ "$ts" =~ ^[0-9]+$ ]]; then
            age_sec=$((now - ts))
            [ "$age_sec" -lt 0 ] && age_sec=0
            last_h=$((age_sec / 3600))
            if [ "$age_sec" -ge $((idle_hours * 3600)) ]; then
              last_state="idle"
            else
              last_state="active"
            fi
          else
            last_state="no_transcript"
          fi
        fi
      fi
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$pid" "$rss" "$etime" "$tty" "$kind" "$has_sh" "$last_h" "$last_state" "$cwd" "$args" >>"$enriched"
  done <"$cand"

  awk -v f1="$enriched" -v f2="$cpu_file" -v dry="$dry" \
      -v idle_h="$idle_hours" -v out="$close_out" '
FILENAME == f2 { cpu[$1] = $2; next }
FILENAME == f1 {
  nf = split($0, t, "\t")
  p = t[1]
  ids[++n] = p
  rss[p] = t[2]; et[p] = t[3]; tty[p] = t[4]; kind[p] = t[5]
  has_sh[p] = t[6] + 0; lasth[p] = t[7] + 0; lstate[p] = t[8]; cwd[p] = t[9]
  a = t[10]; for (i = 11; i <= nf; i++) a = a " " t[i]
  args[p] = a
}
function pad(s, w, right) { return sprintf(right ? "%" w "s" : "%-" w "s", s) }
function wmax(k, s) { if (length(s) > W[k]) W[k] = length(s) }
function resume_cmd(p,   a, s, c) {
  if (kind[p] == "opencode") {
    a = args[p]
    if (match(a, /(^| )(-s|--session)[ =][^ ]+/)) {
      s = substr(a, RSTART, RLENGTH)
      sub(/^ /, "", s); sub(/^(-s|--session)[ =]/, "", s)
      return "opencode -s " s
    }
    c = cwd[p]
    if (c != "") {
      if (index(c, " ") > 0) return "cd \x27" c "\x27 && opencode -c"
      return "cd " c " && opencode -c"
    }
    return "opencode -c"
  }
  return "claude --resume"
}
END {
  if (n == 0) {
    printf "burn: no idle agent sessions older than %s h\n", idle_h
    exit
  }
  # sort by RSS desc
  for (i = 1; i <= n; i++) {
    x = ids[i]; j = i - 1
    while (j >= 1 && rss[ids[j]] + 0 < rss[x] + 0) { ids[j + 1] = ids[j]; j-- }
    ids[j + 1] = x
  }
  W[1] = 3; W[2] = 7; W[3] = 3; W[4] = 3; W[5] = 4; W[6] = 7; W[7] = 6
  nc = 0; nk = 0; ck = 0
  for (i = 1; i <= n; i++) {
    p = ids[i]
    laststr[p] = (lasth[p] < 0) ? "-" : (lasth[p] "h")
    if (lstate[p] == "no_session_id") {
      verd[p] = "keep: no session id"; is_close[p] = 0
    } else if (lstate[p] == "no_transcript") {
      verd[p] = "keep: no transcript"; is_close[p] = 0
    } else if (lstate[p] == "no_activity_data") {
      verd[p] = "keep: no activity data"; is_close[p] = 0
    } else if (lstate[p] == "active") {
      verd[p] = "keep: active " lasth[p] "h ago"; is_close[p] = 0
    } else if (!(p in cpu) || cpu[p] == "-") {
      verd[p] = "keep: exited"; is_close[p] = 0
    } else if (cpu[p] + 0 >= 1.0) {
      verd[p] = sprintf("keep: busy %.1f%% cpu", cpu[p] + 0); is_close[p] = 0
    } else if (has_sh[p] == 1) {
      verd[p] = "keep: tool running"; is_close[p] = 0
    } else {
      verd[p] = (dry + 0) ? "would close" : "close"; is_close[p] = 1
    }
    res[p] = resume_cmd(p)
    if (is_close[p]) {
      nc++; ck += rss[p]
      if (out != "") print p > out
    } else {
      nk++
    }
    wmax(1, p); wmax(2, int(rss[p] / 1024)); wmax(3, et[p])
    wmax(4, tty[p]); wmax(5, laststr[p]); wmax(6, verd[p]); wmax(7, res[p])
  }
  if (nc > 0 && out != "") close(out)
  printf "burn: idle agent sessions older than %s h (last activity >= %s h, cpu < 1%%, no tool running):\n", idle_h, idle_h
  printf "  %s  %s  %s  %s  %s  %s  %s\n", \
    pad("PID", W[1], 1), pad("RSS MiB", W[2], 1), pad("AGE", W[3], 0), \
    pad("TTY", W[4], 0), pad("LAST", W[5], 1), pad("VERDICT", W[6], 0), pad("RESUME", W[7], 0)
  for (i = 1; i <= n; i++) {
    p = ids[i]
    printf "  %s  %s  %s  %s  %s  %s  %s\n", \
      pad(p, W[1], 1), pad(int(rss[p] / 1024), W[2], 1), pad(et[p], W[3], 0), \
      pad(tty[p], W[4], 0), pad(laststr[p], W[5], 1), pad(verd[p], W[6], 0), pad(res[p], W[7], 0)
  }
  if (dry + 0) {
    printf "burn: idle agents: %d would close (%d MiB RSS), %d kept\n", nc, int(ck / 1024), nk
  } else {
    printf "burn: idle agents: %d to close (%d MiB RSS), %d kept\n", nc, int(ck / 1024), nk
  }
}' "$cpu_file" "$enriched"
  rm -f "$enriched"
}

I_PIDS=()
I_START=()

close_idle_agents() {
  [ "${#I_PIDS[@]}" -gt 0 ] || return 0
  say "closing ${#I_PIDS[@]} idle agent session(s) with SIGTERM"
  local i pid st n left
  for i in "${!I_PIDS[@]}"; do
    pid=${I_PIDS[$i]}
    [ "$pid" -gt 1 ] || continue
    [ -O "/proc/$pid" ] || continue
    st=$(stat_of "$pid") || continue
    [ "${st%% *}" != Z ] && [ "${st##* }" = "${I_START[$i]}" ] || continue
    kill -TERM "$pid" 2>/dev/null || true
  done
  # Wait up to 5 s; never escalate to STOP or KILL.
  for ((n = 0; n < 25; n++)); do
    left=0
    for i in "${!I_PIDS[@]}"; do
      st=$(stat_of "${I_PIDS[$i]}") || continue
      [ "${st%% *}" != Z ] && [ "${st##* }" = "${I_START[$i]}" ] && left=1
    done
    [ "$left" = 0 ] && return 0
    sleep 0.2
  done
  for i in "${!I_PIDS[@]}"; do
    st=$(stat_of "${I_PIDS[$i]}") || continue
    if [ "${st%% *}" != Z ] && [ "${st##* }" = "${I_START[$i]}" ]; then
      say "idle agent ${I_PIDS[$i]} still alive after 5 s; leaving it alone"
    fi
  done
  return 0
}

main() {
  local mode=live
  case $# in
  0) ;;
  1)
    case $1 in
    -n) mode=dry ;;
    --plan) mode=plan ;;
    --disk) mode=disk-live ;;
    *)
      printf 'usage: burn [-n | --plan | --disk [-n]]\n' >&2
      return 2
      ;;
    esac
    ;;
  2)
    if [ "$1" = --disk ] && [ "$2" = -n ]; then
      mode=disk-dry
    else
      printf 'usage: burn [-n | --plan | --disk [-n]]\n' >&2
      return 2
    fi
    ;;
  *)
    printf 'usage: burn [-n | --plan | --disk [-n]]\n' >&2
    return 2
    ;;
  esac

  if [ "$mode" = disk-live ]; then
    clean_disk live
    return 0
  elif [ "$mode" = disk-dry ]; then
    clean_disk dry
    return 0
  fi

  local user=${BURN_USER:-${USER:-$(id -un)}}
  local self=${BURN_SELF:-$$}

  if [ "$mode" = plan ]; then
    classify "$user" "$self"
    return 0
  fi

  local tbl plan rss cpu ups cand sample_list idle_close
  local idle_hours=${BURN_IDLE_HOURS:-24}
  local mcp_grace=${BURN_MCP_GRACE:-300}
  tbl=$(mktemp)
  plan=$(mktemp)
  rss=$(mktemp)
  cpu=$(mktemp)
  ups=$(mktemp)
  cand=$(mktemp)
  sample_list=$(mktemp)
  idle_close=$(mktemp)
  # No $(...) around ps: its children must have this shell as parent (table()).
  table "$self" >"$tbl"
  classify "$user" "$self" <"$tbl" | awk '$1 == "KILL"' >"$plan"
  ps -e -o pid=,rss=,etime= >"$rss" 2>/dev/null
  ps -u "$(id -u)" -w -w -o pid=,ppid=,rss=,etimes=,etime=,tty=,comm:16=,args= >"$ups" 2>/dev/null
  find_idle_agents "$ups" "$self" "$idle_hours" "$mcp_grace" >"$cand"
  rm -f "$ups"

  cat "$plan" >"$sample_list"
  awk -F'\t' '{ print "AGENT", $1 }' "$cand" >>"$sample_list"
  if [ -s "$sample_list" ]; then
    say "sampling CPU for 1 s..."
    sample_cpu "$sample_list" >"$cpu"
  fi
  rm -f "$sample_list"
  render_table "$plan" "$rss" "$cpu" "$tbl"

  if [ "$mode" = dry ]; then
    eval_idle_agents "$cand" "$cpu" 1 "$idle_hours" ""
    say "dry run: nothing killed, no container stopped"
    rm -f "$tbl" "$plan" "$rss" "$cpu" "$cand" "$idle_close"
    clean_disk dry
    return 0
  fi

  eval_idle_agents "$cand" "$cpu" 0 "$idle_hours" "$idle_close"

  local pid st why comm i
  local tofu=() rest=() tfint=() # tofu: SIGINT only; rest: STOP, TERM, KILL
  while read -r _ pid comm why; do
    [ "$pid" -gt 1 ] 2>/dev/null || continue
    st=$(stat_of "$pid") || continue
    K_PIDS+=("$pid")
    K_START+=("${st##* }")
    i=$((${#K_PIDS[@]} - 1))
    if [ "$why" = tofu ]; then
      tofu+=("$i")
      case $comm in tofu | terraform) tfint+=("$i") ;; esac
    else
      rest+=("$i")
    fi
  done <"$plan"
  while read -r pid; do
    [ "$pid" -gt 1 ] 2>/dev/null || continue
    st=$(stat_of "$pid") || continue
    I_PIDS+=("$pid")
    I_START+=("${st##* }")
  done <"$idle_close"
  rm -f "$tbl" "$plan" "$rss" "$cpu" "$cand" "$idle_close"

  if [ "${#K_PIDS[@]}" -gt 0 ]; then
    # 1. Freeze the rest so a loop cannot start a new job between steps.
    say "freezing ${#rest[@]} process(es)"
    for i in "${rest[@]}"; do sig STOP "$i"; done
    # 2. tofu and terraform only get INT, so they can release state locks.
    say "SIGINT to ${#tfint[@]} tofu/terraform process(es)"
    for i in "${tfint[@]}"; do sig INT "$i"; done
    # 3. TERM, then CONT so stopped processes can act on the TERM.
    say "SIGTERM"
    for i in "${rest[@]}"; do sig TERM "$i"; done
    for i in "${rest[@]}"; do sig CONT "$i"; done
    # 4. Give them 5 s, then SIGKILL what is left.
    wait_gone 5 "${rest[@]}"
    local left=0
    for i in "${rest[@]}"; do
      if alive "$i"; then
        left=$((left + 1))
        sig KILL "$i"
      fi
    done
    say "SIGKILL to $left stubborn process(es)"
  fi

  # 5. Idle agent TUIs (SIGTERM only, no escalation).
  close_idle_agents

  # 6. Containers.
  stop_containers

  # 7. Give tofu up to 60 s to finish; it never gets STOP, TERM or KILL.
  if [ "${#tofu[@]}" -gt 0 ]; then
    wait_gone 60 "${tofu[@]}"
    for i in "${tofu[@]}"; do
      alive "$i" && say "tofu ${K_PIDS[$i]} still finishing; let it end, or run tofu force-unlock later if its lock stays"
    done
  fi

  # 8. Disk cleanup.
  clean_disk live

  uptime
  free -h
}

main "$@"
