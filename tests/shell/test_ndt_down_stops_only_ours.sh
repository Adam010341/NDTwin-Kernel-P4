#!/usr/bin/env bash
#
# `ndt down`'s [0/3] with BOTH kinds of process on the field: this checkout's orphan and another
# worktree's test fixture. One of them is stopped; the other is listed and left alone.
#
# [Co-developed with claude code -- Adam]
#
# WHY THIS FILE EXISTS. A change on 2026-09-12 taught `ndt` to tell its own processes
# from another checkout's, and it was measured on both halves -- but never on both halves AT
# ONCE through cmd_down: the post-fix teardown it was measured with had only
# the foreign process on the field, so it proved "it does not stop theirs" and nothing about
# "it still stops ours". The [0/3] gate is `app_probe` (G-6), and `apps orphans`' cells cannot
# support it: somebody who changed that gate back to `app_running` would leave every orphans
# cell green. This file is the one report with one of each in it.
#
# Sections 4 to 11 are the same question one step later: the app has ended, and processes it started
# have not. Those of this checkout are stopped; one that nothing ties to the app is named and left. What
# was found and not stopped is in the exit status (11).
#
# What went wrong before the 2026-09-12 checkout-attribution change, verbatim from the 15:4x restore log of 2026-09-12:
#     !!  sim is running untracked (pid 1166836) -- stopping it by pid
#     XX  could NOT stop sim
# -- one tree's teardown reaching for another tree's running test.
#
# 🔴 OFFLINE, AND IT STAYS OFFLINE. The shape is tests/shell/test_ndt_down_claim_guard.sh's:
# `ndt` is sourced (it returns early when sourced), REPO is a temp dir, $STACK and $LAB are
# fixture scripts, `sudo` is a shell function that only records, and every reading that would
# describe this machine is answered from the fixture. The lab, :8000 and root are never reached.
# What is REAL is everything this file is about: cmd_down's [0/3] loop, app_probe,
# app_claims_pid, proc_checkout, app_stop and the signal it sends.
#
# 🔴 THE FIXTURES HAVE THEIR OWN SESSIONS (setsid) and this script kills them by exact pid when
# it is done, then reads /proc back and says whether they are gone -- printed, not assumed. They
# also carry a TTL so that a SIGKILLed run cannot leave them behind; the TTL is the backstop, the
# kill is the cleanup, and the line this script prints says which one the reader is looking at.
#
# Run:  bash tests/shell/test_ndt_down_stops_only_ours.sh
# Env:  NDT_UNDER_TEST=<path>   (a mutation gate points this at a copy)
# Exit: 0 every check passed, 1 some check failed
set -uo pipefail
export NO_COLOR=1
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NDT="${NDT_UNDER_TEST:-$HERE/../../tools/test_workflow/ndt}"
[[ -r "$NDT" ]] || { echo "  FAILED   no ndt at $NDT"; echo "Ran 1 checks, 1 failed"; exit 1; }
command -v setsid >/dev/null 2>&1 || {
    echo "  FAILED   this suite needs setsid: a fixture that shares this shell's process group"
    echo "           is one app_kill_group REFUSES to signal, so the run would prove nothing"
    echo "Ran 1 checks, 1 failed"; exit 1; }

PASS=0; FAIL=0
check() {   # <name> <expected> <actual>
    if [[ "$2" == "$3" ]]; then PASS=$((PASS+1)); printf '  ok       %s\n' "$1"
    else FAIL=$((FAIL+1)); printf '  FAILED   %s\n             expected: [%s]\n             actual:   [%s]\n' "$1" "$2" "$3"; fi
}
has()   { grep -qF -- "$2" <<<"$3" && { PASS=$((PASS+1)); printf '  ok       %s\n' "$1"; } \
          || { FAIL=$((FAIL+1)); printf '  FAILED   %s\n             no match for: [%s]\n' "$1" "$2"; }; }
hasnt() { grep -qF -- "$2" <<<"$3" && { FAIL=$((FAIL+1)); printf '  FAILED   %s\n             unexpected: [%s]\n' "$1" "$2"; } \
          || { PASS=$((PASS+1)); printf '  ok       %s\n' "$1"; }; }
section() { printf '\n%s\n' "$1"; }
alive()  { [[ -d "/proc/$1" ]] && echo yes || echo no; }

FIX="$(mktemp -d "${TMPDIR:-/tmp}/ndt-down-ours-XXXXXX")"
mkdir -p "$FIX/.test_run/pids" "$FIX/.test_run/logs" "$FIX/tools/test_workflow" "$FIX/etc"
# The other tree: a directory with a .git in it is a checkout of its own, and a path inside it
# belongs to THAT tree -- which is the rule every wt-* worktree on this machine needs, since they
# all live under the main checkout.
OTHER_TREE="$FIX/scratch/wt-other"
mkdir -p "$OTHER_TREE"
printf 'gitdir: /nowhere\n' > "$OTHER_TREE/.git"
echo '{"switches":[]}' > "$FIX/manifest.json"
printf 'helper\n' > "$FIX/installed-ndtwin-lab"
cat > "$FIX/stack.sh" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STACK_LOG"
echo "stopped kernel"
exit 0
FAKE
chmod +x "$FIX/stack.sh"

# --- the fixtures --------------------------------------------------------------------------
TE_SIG=Traffic-engineering-App.py
OURS_ARGV="python3 /nonexistent/NDT-TEST-FIXTURE-NDT11-OURS/$TE_SIG"
THEIRS_ARGV="python3 /nonexistent/NDT-TEST-FIXTURE-NDT11-THEIRS/$TE_SIG"
FIXTURE_TTL=120
OURS=""; THEIRS=""

# spawn <argv0> <cwd> -- a process wearing that command line, in a session of its own; its pid is
# left in FIXTURE_PID.
# 🔴 setsid, and it is load-bearing twice: app_kill_group REFUSES to signal this shell's own
# group (it would take the test down with it), and a fixture sharing this shell's group would
# make the stop that IS supposed to happen degrade to the per-pid path -- a different code path
# from the one a real app takes.
#
# [Co-developed with claude code -- Adam]
# 🔴 CALLED AS A PLAIN COMMAND, NEVER AS X="$(spawn ...)" (2026-10-01). It used to be, with
# `|| { echo "Ran ..."; exit 1; }` after it: the failure was counted, but the fixture it gave up on
# was in no list the cleanup reads (OURS and THEIRS were still empty), so it outlived the run, and
# the poll gave up after 2 s. Every pid is now registered in SPAWNED_REG before the poll, so the EXIT
# trap reaps it either way; the premise is a check THIS shell counts, on success too, and a failure
# ends the run with its summary. The poll waits up to FIXTURE_ARGV_WAIT seconds: a slow exec on a
# loaded machine is not a defect in `ndt down`. Same shape as the helpers of the six suites
# tests/shell/mutate_fixture_spawn_helpers.sh covers, and that gate covers this one too.
FIXTURE_ARGV_WAIT=30
FIXTURE_PID=""
# Every pid spawn() starts, one per line. A FILE since 2026-10-01, written inside the substitution
# that starts the fixture: a signal sent to this shell while that substitution runs is handled after
# it returns, and the EXIT trap then finds the pid here. An array appended after the assignment
# could miss it. A signal to the whole process group still has a window: test_ndt_app_orphans.sh's
# spawn_fixture says which.
SPAWNED_REG="$FIX/spawned.pids"
: > "$SPAWNED_REG"
spawn() {
    # [Co-developed with claude code -- Adam] In this shell or not at all (2026-10-01): see
    # test_ndt_app_orphans.sh's spawn_fixture. A call from a subshell ends the run, loudly.
    [[ $BASHPID == "$$" ]] || { echo "  FAILED   ${FUNCNAME[0]} called outside this suite's own shell (BASHPID $BASHPID, suite $$): ending the run" >&2; kill -TERM "$$"; exit 1; }
    local want="$1" dir="$2" pid deadline
    local -a argv=()
    FIXTURE_PID=""
    # From a command substitution of its own, as before: the fixture is never a child of this
    # shell, so a stopped one is reaped at once and /proc stops showing it -- the "OURS IS GONE"
    # check below reads /proc. The redirections keep it off that substitution's pipe.
    pid="$( setsid bash -c "cd '$dir' && exec -a '$want' sleep $FIXTURE_TTL" \
            >/dev/null 2>&1 </dev/null & echo "$!" >> "$SPAWNED_REG"; echo "$!" )"
    deadline=$(( SECONDS + FIXTURE_ARGV_WAIT ))
    while :; do
        argv=()
        mapfile -d '' -t argv 2>/dev/null < "/proc/$pid/cmdline" || true
        if [[ "${argv[0]:-}" == "$want" ]]; then
            check "fixture took argv0=$want" "$want" "${argv[0]}"
            FIXTURE_PID="$pid"
            return 0
        fi
        (( SECONDS < deadline )) || break
        sleep 0.1
    done
    check "fixture took argv0=$want" "$want" \
          "${argv[0]:-nothing readable} (pid $pid, after ${FIXTURE_ARGV_WAIT}s)"
    echo
    # The exit is on the summary's own line, like every other early summary in this file:
    # tests/shell/mutate_l1_shell_scoring.sh uses this suite as the one whose summaries other than
    # the last all have their exit <non-zero> on the same line.
    echo "Ran $((PASS+FAIL)) checks, $FAIL failed"; exit 1
}

# 🔴 The cleanup is an ASSERTION, not a trap nobody reads. The 2026-09-12 post-fix
# round could not tell "the TTL expired" from "I cleaned up", because every log line it had was
# taken BEFORE the kill. This kills by exact pid, re-reads /proc afterwards, and prints both.
# Every pid spawn() started is in SPAWNED_REG, including one it gave up on and the section-2 control.
cleanup() {
    # [Co-developed with claude code -- Adam] First, so a second signal cannot cut the cleaning
    # short (2026-10-03): an INT or TERM arriving in here would run its trap, and the shell would
    # exit with the rest of this undone.
    # The price: a signal that lands while a run that was ending anyway cleans up is ignored,
    # and that run still ends 0 or 1, not 130 or 143.
    trap '' INT TERM
    local p
    local -a spawned=()
    [[ -f "${SPAWNED_REG:-}" ]] && mapfile -t spawned < "$SPAWNED_REG"
    for p in "${spawned[@]}"; do
        [[ "$p" =~ ^[0-9]+$ ]] || continue
        [[ "$(cat "/proc/$p/comm" 2>/dev/null)" == sleep || "$(tr '\0' ' ' 2>/dev/null < "/proc/$p/cmdline")" == *"$FIX/"* ]] && kill -KILL "$p" 2>/dev/null
    done
    sleep 0.3
    for p in "${spawned[@]}"; do
        [[ "$p" =~ ^[0-9]+$ ]] || continue
        printf '### FIXTURE %s after kill: /proc/%s exists = %s\n' "$p" "$p" "$(alive "$p")"
    done
    [[ -n "${FIX:-}" && "$FIX" == "${TMPDIR:-/tmp}/ndt-down-ours-"* ]] && rm -rf "$FIX"
    return 0
}
# [Co-developed with claude code -- Adam] A signal ENDS the run (2026-10-01), as in
# test_ndt_app_orphans.sh. The handler used to clean up and return, so on INT or TERM the suite
# went on running with its fixtures reaped and $FIX deleted. The EXIT trap does the cleaning on
# the way out; INT and TERM only end the run, 128+signal.
trap cleanup EXIT
# [Co-developed with claude code -- Adam] INT kills the shell with INT again rather than exiting
# 130 (2026-10-03), as in test_ndt_app_orphans.sh: the status is still 130, and a script that
# called this one stops too.
trap 'trap - INT; kill -INT $$' INT
trap 'exit 143' TERM

spawn "$OURS_ARGV" "$FIX"; OURS="$FIXTURE_PID"
spawn "$THEIRS_ARGV" "$OTHER_TREE"; THEIRS="$FIXTURE_PID"

# --- the seam ------------------------------------------------------------------------------
# app_probe, app_claims_pid, proc_checkout, app_stop, app_kill_group and cmd_down itself are
# REAL. app_ps_snapshot is bounded to these two fixtures for the reason
# tests/shell/test_ndt_app_orphans.sh gives: a unit test must never be able to signal a real app
# on the machine it runs on. The identity check still reads the real /proc.
STUBS='
REPO="'"$FIX"'"
HERE="'"$FIX"'/tools/test_workflow"
LAB="'"$FIX"'/installed-ndtwin-lab"
STACK="'"$FIX"'/stack.sh"
MANIFEST="'"$FIX"'/manifest.json"
CLAIM="$REPO/.test_run/lab.claim"; HANDOFF="$REPO/.test_run/lab.handoff"
LAB_CONF="'"$FIX"'/etc/ndtwin-lab.conf"
LAB_DEFAULT_KERNEL_DIR="'"$FIX"'"
APP_NAMES="te"
export STACK_LOG="'"$FIX"'/stack.log"
sudo() { printf "sudo %s\n" "$*" >> "'"$FIX"'/sudo.log"; return 0; }
bmv2_count() { echo 0; }
mn_count() { echo 0; }
fabric_host_count() { echo 0; }
topo_session() { return 1; }
in_flight() { :; }
foreign_claim() { :; }
measuring_declared() { :; }
guard_no_live_ovs() { return 0; }
check_up_target() { UP_TARGET_PROBLEMS=(); return 0; }
ndt_sudo_report() { return 0; }
ndt_sudo_rows() { echo one-row; }
git_lines() { :; }
ovs_bridge_count() { echo 0; }
ovs_daemon_running() { return 1; }
netem_count() { echo 0; }
port_open() { return 1; }
ndt_port_open() { return 1; }
ndt_port_listener_pids() { return 0; }
http_get_graph() { :; }
curl() { return 1; }
wait_reaped() { return 0; }
# The candidate list is a FILE, so each section says what is on the field by writing it --
# no nested quoting, and the stub itself never changes between sections.
app_ps_snapshot() { cat "'"$FIX"'/snapshot" 2>/dev/null; return 0; }
'
drive() {   # drive <shell-code> -> its output plus a trailing RC=<n>
    bash -c "source '$NDT' >/dev/null 2>&1
$STUBS
$1
echo \"RC=\$?\"" 2>&1
}
rc_of() { sed -n 's/^RC=//p' <<<"$1" | tail -1; }

# =============================================================================================
section "0. the premises -- without these the run below discriminates nothing"
# =============================================================================================
check "the two fixtures are different processes"          "no" "$([[ "$OURS" == "$THEIRS" ]] && echo yes || echo no)"
check "ours is alive before the teardown"                 "yes" "$(alive "$OURS")"
check "theirs is alive before the teardown"               "yes" "$(alive "$THEIRS")"
check "🔴 both wear an app's signature (argv alone cannot tell them apart)" "yes yes" \
      "$(drive "printf '%s %s\n' \"\$(pid_is_app $OURS te && echo yes || echo no)\" \"\$(pid_is_app $THEIRS te && echo yes || echo no)\"" | head -1)"
OUT="$(drive "proc_checkout $OURS >/dev/null")"
check "  proc_checkout says ours is ours"                 "0" "$(rc_of "$OUT")"
OUT="$(drive "proc_checkout $THEIRS >/dev/null")"
check "  and theirs belongs to another tree"              "1" "$(rc_of "$OUT")"
# 🔴 Each fixture in a session of its own. Without this app_kill_group refuses to signal at all
# and the "ours was stopped" half below would be measuring the refusal, not the stop.
check "🔴 ours has a process group of its own"            "$OURS" "$(ps -o pgid= -p "$OURS" 2>/dev/null | tr -d ' ')"
check "🔴 theirs has one too"                             "$THEIRS" "$(ps -o pgid= -p "$THEIRS" 2>/dev/null | tr -d ' ')"

# =============================================================================================
section "1. 🔴 one teardown, two processes: ours is stopped, theirs is listed and left alive"
# =============================================================================================
rm -f "$FIX/.test_run/pids"/app_*.pid "$FIX/sudo.log" "$FIX/stack.log"
: > "$FIX/sudo.log"; : > "$FIX/stack.log"
printf '%s %s\n%s %s\n' "$OURS" "$OURS_ARGV" "$THEIRS" "$THEIRS_ARGV" > "$FIX/snapshot"
DOWN="$(NDT_OWNER=ndt11-test drive 'cmd_down')"
DOWN_RC="$(rc_of "$DOWN")"

has   "the apps step ran"                                 "[0/3] apps" "$DOWN"
has   "🔴 ours is named as untracked and stopped by pid"  "te is running untracked (pid $OURS) -- stopping it by pid" "$DOWN"
has   "  and the teardown says it stopped it"             "stopped te" "$DOWN"
check "🔴 OURS IS GONE"                                   "no"  "$(alive "$OURS")"
check "🔴 THEIRS IS STILL ALIVE"                          "yes" "$(alive "$THEIRS")"
has   "🔴 theirs is named in the elsewhere column"        "seen elsewhere (not this checkout): 1 process(es)" "$DOWN"
has   "  with its pid"                                    "$THEIRS" "$DOWN"
has   "  and why it was not counted"                      "nothing ties it to $FIX" "$DOWN"
has   "  and that this teardown will not stop it"         "does not stop them" "$DOWN"
# The note as the teardown prints it: from its header to the line after `Whoever owns that`. It
# ends at who stops them, and carries no internal label and no date of any form. The per-process
# lines are left out of the shape checks: they carry this run's pids and temp paths.
ELSE_NOTE="$(awk '/seen elsewhere \(not this checkout\)/ {f=1} f {print} f && w {exit} f && /Whoever owns that/ {w=1}' <<<"$DOWN")"
ELSE_OWN="$(grep -vE ' pid [0-9]+ |nothing ties it to' <<<"$ELSE_NOTE")"
check "  🔴 the note ends at who stops them"              "yes" \
      "$(tail -1 <<<"$ELSE_NOTE" | grep -qE 'tree stops them\.$' && echo yes || echo no)"
check "  🔴 with no internal label"                       "no" \
      "$(grep -qE 'C[0-9]+-[0-9]+' <<<"$ELSE_OWN" && echo yes || echo no)"
check "  🔴 and no internal date"                         "no" \
      "$(grep -qE '20[0-9]{2}-[0-9]{2}-[0-9]{2}' <<<"$ELSE_OWN" && echo yes || echo no)"
hasnt "🔴 theirs was never called untracked"              "te is running untracked (pid $THEIRS)" "$DOWN"
hasnt "  and the teardown never says it could not stop it" "could NOT stop te" "$DOWN"
# It is still wearing its own command line: what survived is the fixture, not a recycled number.
check "  and theirs is still the process it was"          "yes" \
      "$(drive "pid_is_app $THEIRS te && echo yes || echo no" | head -1)"
# 🔴 The teardown went on to do the rest of its job over the foreign process: a confinement that
# turned [0/3] into an abort would pass every check above.
has   "  the teardown carried on to [1/3]"                "[1/3] kernel + proxy/Ryu" "$DOWN"
has   "  and reached the sweep"                           "[3/3] sweep" "$DOWN"
check "🔴 and a foreign process is not a refusal (rc is not 5)" "no" \
      "$([[ "$DOWN_RC" == 5 ]] && echo yes || echo no)"

# =============================================================================================
section "1b. 🔴 an untracked app of ours, and a program that has the number of its old process group"
# =============================================================================================
# [Co-developed with claude code -- Adam] The teardown stops the app through the same stop as 'ndt apps
# stop', which used to signal every process in the group an old app_te.pgid names. The number was written
# down an hour ago and is another tree's now. Found by reading the code, not seen on a live fabric.
spawn "$OURS_ARGV" "$FIX"; OURS2="$FIXTURE_PID"
spawn "NDT-TEST-FIXTURE-NDT11-LATER" "$OTHER_TREE"; LATER="$FIXTURE_PID"
printf '%s %s\n' "$OURS2" "$OURS_ARGV" > "$FIX/snapshot"
printf '%s\n' "$LATER" > "$FIX/.test_run/pids/app_te.pgid"
touch -d '1 hour ago' "$FIX/.test_run/pids/app_te.pgid"
OUT="$(NDT_OWNER=ndt11-test drive 'cmd_down')"
has   "ours is stopped by pid"                            "te is running untracked (pid $OURS2) -- stopping it by pid" "$OUT"
check "  and it is gone"                                  "no" "$(alive "$OURS2")"
check "🔴 the program with the old group's number is alive" "yes" "$(alive "$LATER")"
hasnt "  and the teardown does not call that a failure"   "could NOT stop te" "$OUT"
rm -f "$FIX/.test_run/pids/app_te.pgid"

# =============================================================================================
section "2. the control -- with ONLY the foreign process on the field, nothing is stopped"
# =============================================================================================
# The 2026-09-12 post-fix teardown is this case and only this case. Kept as the control: a [0/3] that had
# stopped reaching apps altogether would pass it, which is why section 1 above is the finding.
spawn "$THEIRS_ARGV" "$OTHER_TREE"; THEIRS2="$FIXTURE_PID"
printf '%s %s\n' "$THEIRS2" "$THEIRS_ARGV" > "$FIX/snapshot"
OUT="$(NDT_OWNER=ndt11-test drive 'cmd_down')"
check "🔴 the other tree's process survives a teardown"   "yes" "$(alive "$THEIRS2")"
hasnt "  and nothing claims to have stopped te"           "stopped te" "$OUT"
has   "  it is listed instead"                            "seen elsewhere (not this checkout)" "$OUT"
kill -KILL "$THEIRS2" 2>/dev/null
sleep 0.2
printf '### CONTROL FIXTURE %s after kill: /proc/%s exists = %s\n' "$THEIRS2" "$THEIRS2" "$(alive "$THEIRS2")"

# =============================================================================================
section "3. the other control -- a clean field is not a teardown that stopped something"
# =============================================================================================
: > "$FIX/snapshot"
OUT="$(NDT_OWNER=ndt11-test drive 'cmd_down')"
hasnt "nothing is stopped when nothing is running"        "stopped te" "$OUT"
hasnt "  and no elsewhere column is printed"              "seen elsewhere (not this checkout)" "$OUT"
has   "  the teardown still ran"                          "[1/3] kernel + proxy/Ryu" "$OUT"

# =============================================================================================
# What an app left running after it ended. [Co-developed with claude code -- Adam]
#
# viz is a launcher script and the Java programs under it, and only the launcher carries the app's
# name. When the launcher has ended and they have not, app_probe answers not-running, and `ndt down`
# passed them over without a word. This was found by reading the code; it was not seen on a live fabric.
#
# The fixtures are the real shape: a launcher in a session of its own that starts its children and
# ends, so the children are in a process group whose leader is gone. It has ended and been collected
# before anything is asked, and every child has its command line, so no cell waits for a race.
# =============================================================================================
LEFT_ARGV=NDT-TEST-FIXTURE-LEFT-BEHIND
LEFT_GROUP=""; LEFT_PIDS=()
VIZ_LOG="$FIX/.test_run/logs/app_viz.log"
VIZ_PID="$FIX/.test_run/pids/app_viz.pid"
VIZ_PGID="$FIX/.test_run/pids/app_viz.pgid"
# leave_behind <cwd> <output file>... -- one child per file, writing (append) to that file. Their pids
# are in LEFT_PIDS and the group they are in, whose leader is gone, in LEFT_GROUP. The launcher writes
# each pid to SPAWNED_REG itself, so the EXIT trap reaps it whatever happens here.
leave_behind() {
    local dir="$1" pid n=0 deadline
    shift
    : > "$FIX/left.pids"
    setsid bash -c '
        cd "$1" || exit 1
        reg="$2"; pids="$3"; name="$4"; ttl="$5"; shift 5
        for out in "$@"; do
            ( exec -a "$name" sleep "$ttl" >>"$out" 2>&1 </dev/null ) &
            echo "$!" >> "$reg"; echo "$!" >> "$pids"
        done' launcher "$dir" "$SPAWNED_REG" "$FIX/left.pids" "$LEFT_ARGV" "$FIXTURE_TTL" "$@" \
        >/dev/null 2>&1 </dev/null &
    LEFT_GROUP=$!
    wait "$LEFT_GROUP"
    mapfile -t LEFT_PIDS < "$FIX/left.pids"
    deadline=$(( SECONDS + FIXTURE_ARGV_WAIT ))
    for pid in "${LEFT_PIDS[@]}"; do
        until [[ "$(tr '\0' ' ' 2>/dev/null < "/proc/$pid/cmdline")" == "$LEFT_ARGV "* ]]; do
            (( SECONDS < deadline )) || break
            sleep 0.1
        done
        [[ "$(ps -o pgid= -o args= -p "$pid" 2>/dev/null)" =~ ^\ *"$LEFT_GROUP $LEFT_ARGV " ]] && n=$((n+1))
    done
    check "premise: the launcher is gone, and $# process(es) it started run in its group" "no $#" \
          "$(alive "$LEFT_GROUP") $n"
}
viz_reset() { rm -f "$VIZ_LOG" "$VIZ_PID" "$VIZ_PGID"; rm -rf "$FIX/.test_run/apps"; }
viz_record() { printf '%s\n' "$1" > "$VIZ_PID"; printf '%s\n' "$1" > "$VIZ_PGID"; }
there() { [[ -e "$1" ]] && echo present || echo absent; }
# down_left [shell code] -- cmd_down with viz as the only app, no fabric, and no file of this machine's
# lab in reach, so a teardown with nothing to do ends 3. The code runs after the stubs.
down_left() {
    NDT_OWNER=ndt11-test drive 'APP_NAMES=viz
MANIFEST="$REPO/no-manifest.json"
LINK_TELEMETRY_MANIFEST="$REPO/no-link-manifest.json"
HB_PIDFILE="$REPO/no-heartbeat.pid"
'"${1:-}"'
cmd_down' | sed -E 's/[0-9]{2}:[0-9]{2}:[0-9]{2}/<time>/g'
}
# The same teardown with the question switched off: what `ndt down` printed before it was asked.
NOT_ASKED='app_left_behind() { return 1; }'
: > "$FIX/snapshot"

# =============================================================================================
section "4. control: an app that left nothing running changes no byte and no exit status"
# =============================================================================================
viz_reset
true & GONE=$!; wait "$GONE"
echo "viz wrote this" > "$VIZ_LOG"; printf '%s\n' "$GONE" > "$VIZ_PGID"
OFF="$(down_left "$NOT_ASKED")"
OUT="$(down_left)"
check "premise: nothing is up, so the teardown ends 3"    "3" "$(rc_of "$OFF")"
check "🔴 nothing left: the output is exactly as before"  "$OFF" "$OUT"
hasnt "  and the apps step is not shown"                  "[0/3] apps" "$OUT"

# =============================================================================================
section "5. 🔴 the launcher has ended and its children have not: they are stopped"
# =============================================================================================
# Two children: one writes to the log, one has its output elsewhere and is found by the group only.
viz_reset
leave_behind / "$VIZ_LOG" /dev/null
viz_record "$LEFT_GROUP"
WRITER="${LEFT_PIDS[0]:-none}"; QUIET="${LEFT_PIDS[1]:-none}"
OUT="$(down_left)"
has   "the apps step is shown"                            "[0/3] apps" "$OUT"
has   "🔴 both are named"                                 "viz has ended, but what it started is still running (pid $WRITER $QUIET) -- stopping it" "$OUT"
has   "  and the teardown says it stopped them"           "stopped what viz left running" "$OUT"
check "🔴 the child that writes to the log is gone"       "no" "$(alive "$WRITER")"
check "🔴 the child only the process group names is gone" "no" "$(alive "$QUIET")"
check "  viz's records went with them"                    "absent absent" "$(there "$VIZ_PID") $(there "$VIZ_PGID")"
check "  the teardown ends 0"                             "0" "$(rc_of "$OUT")"
has   "  and it went on to [1/3]"                         "[1/3] kernel + proxy/Ryu" "$OUT"

# =============================================================================================
section "6. 🔴 no pidfile and no group on record: the log alone finds it"
# =============================================================================================
viz_reset
leave_behind / "$VIZ_LOG"
WRITER="${LEFT_PIDS[0]:-none}"
OUT="$(down_left)"
has   "🔴 found by the log: it is named"                  "viz has ended, but what it started is still running (pid $WRITER) -- stopping it" "$OUT"
check "🔴 found by the log: it is gone"                   "no" "$(alive "$WRITER")"
check "  the exit status is an untracked app's: 3, nothing on record was up" "3" "$(rc_of "$OUT")"

# =============================================================================================
section "7. 🔴 a recorded group that nothing ties to viz is named and never signalled"
# =============================================================================================
viz_reset
leave_behind / /dev/null
viz_record "$LEFT_GROUP"
QUIET="${LEFT_PIDS[0]:-none}"
OUT="$(down_left 'claim_note_down() { echo "NOTE rc=$1 unverified=[$2]"; }')"
check "🔴 it was not signalled"                           "yes" "$(alive "$QUIET")"
has   "🔴 it is named as not stopped"                     "what may be left of viz is still running and was NOT stopped:" "$OUT"
has   "  🔴 with its pid and how it was found"            "pid $QUIET  (process group $LEFT_GROUP)" "$OUT"
has   "  and how to look at it"                           "ps -fp $QUIET" "$OUT"
has   "  and where its group is recorded"                 "process group $LEFT_GROUP is recorded for viz in $VIZ_PGID," "$OUT"
has   "  and the file to remove when it is not viz's"     "remove its record:  $(printf 'rm %q' "$VIZ_PGID")" "$OUT"
hasnt "  nothing says it was stopped"                     "stopped what viz left running" "$OUT"
check "🔴 the teardown ends 1 over it"                    "1" "$(rc_of "$OUT")"
has   "  🔴 the claim note is told what was not verified" "NOTE rc=1 unverified=[what viz left running]" "$OUT"
has   "  🔴 and after 'verify clean' it says not clean"   "not clean: an app or what it left running (named under [0/3]) is still running: viz" "$OUT"
check "  the records that name it are kept"               "present present" "$(there "$VIZ_PID") $(there "$VIZ_PGID")"
has   "  the teardown carried on to the sweep"            "[3/3] sweep" "$OUT"
# Beside it, one that writes to the log from another group: that one is viz's and is stopped.
DOUBT_GROUP="$LEFT_GROUP"
leave_behind / "$VIZ_LOG"
WRITER="${LEFT_PIDS[0]:-none}"
OUT="$(down_left)"
check "🔴 a log writer beside such a group is stopped"    "no" "$(alive "$WRITER")"
has   "  and the teardown says so"                        "stopped what viz left running" "$OUT"
check "🔴 and the group beside it is still not signalled" "yes" "$(alive "$QUIET")"
has   "  🔴 it is named"                                  "pid $QUIET  (process group $DOUBT_GROUP)" "$OUT"
hasnt "  the stop is not called a failure"                "could NOT stop what viz left running" "$OUT"
check "🔴 and the teardown ends 1 over what is left"      "1" "$(rc_of "$OUT")"

# It writes to the log, but its open files cannot be read, as for a process of another user: the log
# names nobody, and the group is all there is.
viz_reset
leave_behind / "$VIZ_LOG"
viz_record "$LEFT_GROUP"
HIDDEN="${LEFT_PIDS[0]:-none}"
OUT="$(down_left 'app_log_writers() { return 0; }
app_fd_readable() { return 1; }')"
check "🔴 one that cannot be looked inside is not signalled" "yes" "$(alive "$HIDDEN")"
has   "🔴 the one that cannot be looked inside is named"  "pid $HIDDEN  (process group $LEFT_GROUP)" "$OUT"
has   "  with what could not be read"                     "CANNOT READ /proc/$HIDDEN/fd" "$OUT"
check "  🔴 and the teardown ends 1 over it too"          "1" "$(rc_of "$OUT")"
# It has our viz's log open for writing, and a deleted log counts too: every teardown after this one that can
# look inside it would stop it, and the next section is about a field with nothing of ours on it.
kill -KILL "$HIDDEN" 2>/dev/null; while [[ -d "/proc/$HIDDEN" ]]; do sleep 0.1; done

# =============================================================================================
section "8. 🔴 another checkout's processes are neither signalled nor counted"
# =============================================================================================
# Its viz ended the same way: the child writes to that tree's log.
viz_reset
mkdir -p "$OTHER_TREE/.test_run/logs"
leave_behind "$OTHER_TREE" "$OTHER_TREE/.test_run/logs/app_viz.log"
THEIR_KID="${LEFT_PIDS[0]:-none}"
OFF="$(down_left "$NOT_ASKED")"
OUT="$(down_left)"
check "🔴 a child of another checkout's viz is alive"     "yes" "$(alive "$THEIR_KID")"
check "🔴 and changes no byte and no exit status here"    "$OFF" "$OUT"

# The number of our ended group, written down an hour ago, is that of their process group now.
spawn "NDT-TEST-FIXTURE-THEIR-LEADER" "$OTHER_TREE"; LEADER="$FIXTURE_PID"
viz_reset
printf '%s\n' "$LEADER" > "$VIZ_PGID"; touch -d '1 hour ago' "$VIZ_PGID"
OUT="$(down_left)"
check "🔴 a group number they use now: alive"             "yes" "$(alive "$LEADER")"
check "🔴 a group number they use now: no byte and no exit status changes" "$OFF" "$OUT"
# The same, told by the pidfile: it is the older of the two files, and it is stale.
viz_record "$LEADER"; touch -d '1 hour ago' "$VIZ_PID"
OUT="$(down_left)"
check "🔴 a stale pidfile with that number: alive"        "yes" "$(alive "$LEADER")"
check "🔴 a stale pidfile with that number: not counted"  "3" "$(rc_of "$OUT")"
hasnt "  and not named"                                   "NOT stopped" "$OUT"

# Both at once: a child of ours that writes to our log, and their group under our old number.
viz_reset
leave_behind / "$VIZ_LOG"
WRITER="${LEFT_PIDS[0]:-none}"
printf '%s\n' "$LEADER" > "$VIZ_PGID"; touch -d '1 hour ago' "$VIZ_PGID"
OUT="$(down_left)"
check "🔴 ours beside their group: theirs is alive"       "yes" "$(alive "$LEADER")"
has   "  ours is named, and only ours"                    "still running (pid $WRITER) -- stopping it" "$OUT"
check "🔴 ours beside their group: ours is gone"          "no" "$(alive "$WRITER")"
hasnt "  theirs is not named"                             "pid $LEADER " "$OUT"
check "  and nothing is left to fail over"                "3" "$(rc_of "$OUT")"

# =============================================================================================
section "9. what the stop answers"
# =============================================================================================
viz_reset
leave_behind / "$VIZ_LOG"
WRITER="${LEFT_PIDS[0]:-none}"
OUT="$(down_left 'app_stop() { return 1; }')"
has   "🔴 a stop that failed is said"                     "could NOT stop what viz left running (pid $WRITER now) -- rerun 'ndt apps stop viz' to see why" "$OUT"
check "🔴 a stop that failed: the teardown ends 1"        "1" "$(rc_of "$OUT")"
check "premise: the child was alive through it"           "yes" "$(alive "$WRITER")"
OUT="$(down_left "app_stop() { kill -KILL $WRITER; while [[ -d /proc/$WRITER ]]; do sleep 0.1; done; return 2; }")"
has   "a stop that found nothing any more says so"        "what viz left running had already exited" "$OUT"
check "  and is not a failure"                            "3" "$(rc_of "$OUT")"

# What is there after the stop decides, not the list from before it. One that starts another process when it
# is told to end, and that other one writes to the log too.
cat > "$FIX/handoff.sh" <<'HANDOFF'
#!/usr/bin/env bash
# $1 seconds to live, $2 a fifo, $3 the register, $4 where the successor's pid goes, $5 the successor's argv0
trap '( exec -a "$5" sleep "$1" ) & echo "$!" >> "$3"; echo "$!" > "$4"; exit 0' TERM
while (( SECONDS < $1 )); do read -r -t 1 _ <> "$2"; done
HANDOFF
mkfifo "$FIX/handoff.fifo"
viz_reset; rm -f "$FIX/successor.pid"
FIRST="$( setsid bash "$FIX/handoff.sh" "$FIXTURE_TTL" "$FIX/handoff.fifo" "$SPAWNED_REG" "$FIX/successor.pid" "$LEFT_ARGV" \
          >>"$VIZ_LOG" 2>&1 </dev/null & echo "$!" >> "$SPAWNED_REG"; echo "$!" )"
HANDOFF_END=$(( SECONDS + FIXTURE_ARGV_WAIT ))
# Its trap is set by its first command, and it is waiting on the fifo after that.
until [[ "$(ls -l "/proc/$FIRST/fd" 2>/dev/null)" == *handoff.fifo* ]]; do (( SECONDS < HANDOFF_END )) || break; sleep 0.1; done
OUT="$(down_left)"
NEXT="$(cat "$FIX/successor.pid" 2>/dev/null)"; NEXT="${NEXT:-none}"
check "premise: the first is gone and its successor runs" "no yes" "$(alive "$FIRST") $(alive "$NEXT")"
has   "🔴 a successor started at the stop is named"       "could NOT stop what viz left running (pid $NEXT now)" "$OUT"
check "🔴 a successor started at the stop: the teardown ends 1" "1" "$(rc_of "$OUT")"
kill -KILL "$FIRST" "$NEXT" 2>/dev/null
# And a group in doubt that ended while the other process was stopped is not named any more.
viz_reset
leave_behind / /dev/null
QUIET="${LEFT_PIDS[0]:-none}"; printf '%s\n' "$LEFT_GROUP" > "$VIZ_PGID"
leave_behind / "$VIZ_LOG"
WRITER="${LEFT_PIDS[0]:-none}"
OUT="$(down_left 'eval "real_$(declare -f app_stop)"
app_stop() { kill -KILL '"$QUIET"'; while [[ -d /proc/'"$QUIET"' ]]; do sleep 0.1; done; real_app_stop "$@"; }')"
check "premise: both are gone"                            "no no" "$(alive "$QUIET") $(alive "$WRITER")"
hasnt "🔴 a group in doubt that ended during the stop is not named" "NOT stopped" "$OUT"
check "  🔴 and is not a failure"                         "3" "$(rc_of "$OUT")"

# =============================================================================================
section "10. what is not a process left behind"
# =============================================================================================
viz_reset
OFF="$(down_left "$NOT_ASKED")"
OUT="$(down_left 'true & ENDED=$!; wait "$ENDED"
app_log_writers() { echo "$ENDED"; }')"
check "🔴 one that has ended by then changes no byte"     "$OFF" "$OUT"
OUT="$(down_left 'app_log_writers() { return 2; }')"
has   "🔴 a search that could not be made is said"        "viz is not running; whether it left something running could not be checked everywhere: log writers: find is not installed" "$OUT"
check "  and the exit status stays"                       "$(rc_of "$OFF")" "$(rc_of "$OUT")"
# energy and sim are the lab helper's: app_stop cannot stop what they left, so they are not asked.
leave_behind / "$FIX/.test_run/logs/app_sim.log"
SIM_KID="${LEFT_PIDS[0]:-none}"
OFF="$(down_left "APP_NAMES=sim
$NOT_ASKED")"
OUT="$(down_left 'APP_NAMES=sim')"
check "🔴 sim is not asked: no byte changes"              "$OFF" "$OUT"
check "  and its child is not signalled"                  "yes" "$(alive "$SIM_KID")"

# =============================================================================================
section "11. 🔴 an app that was found and could not be stopped is a teardown that did not finish"
# =============================================================================================
# [Co-developed with claude code -- Adam] It said so and ended 0, or 3 on a lab that was down.
viz_reset
spawn "$OURS_ARGV" "$FIX"; OURS3="$FIXTURE_PID"
printf '%s %s\n' "$OURS3" "$OURS_ARGV" > "$FIX/snapshot"
OUT="$(down_left 'APP_NAMES=te
app_stop() { return 1; }
claim_note_down() { echo "NOTE rc=$1 unverified=[$2]"; }')"
has   "it is said, as before"                             "could NOT stop te -- rerun 'ndt apps stop te' to see why" "$OUT"
check "🔴 an app that could not be stopped: the teardown ends 1" "1" "$(rc_of "$OUT")"
has   "  🔴 the claim note is told about the app"         "NOTE rc=1 unverified=[stopping te]" "$OUT"
has   "  🔴 and 'verify clean' is not the last word"      "not clean: an app or what it left running (named under [0/3]) is still running: te" "$OUT"
has   "  the teardown carried on to the sweep after it"   "[3/3] sweep" "$OUT"
OUT="$(down_left 'APP_NAMES=te
app_stop() { return 2; }')"
has   "an app that had already exited is said"            "te had already exited" "$OUT"
check "  and is not a failure: the exit status of a lab that was down" "3" "$(rc_of "$OUT")"
# The stop answers 1 and the app is gone: a pidfile it refused to read, for one.
OUT="$(down_left "APP_NAMES=te
app_stop() { kill -KILL $OURS3; while [[ -d /proc/$OURS3 ]]; do sleep 0.1; done; return 1; }")"
check "🔴 the stop answered 1 and nothing is left: not a failure" "3" "$(rc_of "$OUT")"
hasnt "  and nothing is called not clean"                 "not clean:" "$OUT"
# An untracked app that is stopped, and a recorded group beside it that nothing ties to it.
spawn "$OURS_ARGV" "$FIX"; OURS4="$FIXTURE_PID"
printf '%s %s\n' "$OURS4" "$OURS_ARGV" > "$FIX/snapshot"
leave_behind / /dev/null
QUIET="${LEFT_PIDS[0]:-none}"
printf '%s\n' "$LEFT_GROUP" > "$FIX/.test_run/pids/app_te.pgid"
OUT="$(down_left 'APP_NAMES=te')"
check "the untracked app is stopped, the group beside it is not signalled" "no yes" "$(alive "$OURS4") $(alive "$QUIET")"
check "🔴 a group in doubt beside a stopped app: the teardown ends 1" "1" "$(rc_of "$OUT")"
rm -f "$FIX/.test_run/pids/app_te.pgid"; : > "$FIX/snapshot"
# An app in the group of whatever started it, and a child of its that does not write the log: the stop names the
# child and leaves it, and once the app is gone nothing would find it again.
cat > "$FIX/family.sh" <<'FAMILY'
#!/usr/bin/env bash
# $1 the app's argv0, $2 the others', $3 seconds to live, $4 the log, $5 the register, $6 prefix of the pid files
( (   ( exec -a "$2" sleep "$3" >/dev/null 2>&1 </dev/null ) &
      echo "$!" | tee -a "$5" > "$6.quiet"
      exec -a "$1" sleep "$3" >>"$4" 2>&1 </dev/null ) &
  echo "$!" | tee -a "$5" > "$6.app" )
exec -a "$2" sleep "$3" >/dev/null 2>&1 </dev/null
FAMILY
STARTER="$( setsid bash "$FIX/family.sh" "$OURS_ARGV" "$LEFT_ARGV" "$FIXTURE_TTL" "$FIX/.test_run/logs/app_te.log" "$SPAWNED_REG" "$FIX/fam" \
            >/dev/null 2>&1 </dev/null & echo "$!" >> "$SPAWNED_REG"; echo "$!" )"
FAM_END=$(( SECONDS + FIXTURE_ARGV_WAIT ))
until [[ -s "$FIX/fam.quiet" && -s "$FIX/fam.app" ]] && [[ "$(tr '\0' ' ' 2>/dev/null < "/proc/$(cat "$FIX/fam.app")/cmdline")" == "$OURS_ARGV "* ]] \
      && [[ "$(tr '\0' ' ' 2>/dev/null < "/proc/$(cat "$FIX/fam.quiet")/cmdline")" == "$LEFT_ARGV "* ]]; do
    (( SECONDS < FAM_END )) || break
    sleep 0.1
done
OURS5="$(cat "$FIX/fam.app" 2>/dev/null)"; QUIET="$(cat "$FIX/fam.quiet" 2>/dev/null)"
check "premise: the app and its child run in the starter's group" "$STARTER $STARTER" \
      "$(ps -o pgid= -p "${OURS5:-0}" 2>/dev/null | tr -d ' ') $(ps -o pgid= -p "${QUIET:-0}" 2>/dev/null | tr -d ' ')"
printf '%s\n' "$OURS5" > "$FIX/.test_run/pids/app_te.pid"; printf '%s %s\n' "$OURS5" "$OURS_ARGV" > "$FIX/snapshot"
OUT="$(down_left 'APP_NAMES=te')"
check "the app is stopped, its starter and its child are not signalled" "no yes yes" "$(alive "$OURS5") $(alive "$STARTER") $(alive "$QUIET")"
check "🔴 a child the stop could only name: the teardown ends 1" "1" "$(rc_of "$OUT")"
# [Co-developed with claude code -- Adam] The stop's output is not shown, and the next stop will not find the child.
has   "  🔴 and it is named, with what to do"             "pid $QUIET, which ndt found as te's, is still running and was NOT stopped: once te has ended, 'ndt apps stop te' will not find it unless it writes to te's log" "$OUT"
rm -f "$FIX/.test_run/pids/app_te.pid" "$FIX/.test_run/logs/app_te.log"; : > "$FIX/snapshot"

printf '\n'
echo "Ran $((PASS+FAIL)) checks, $FAIL failed"
(( FAIL == 0 ))
