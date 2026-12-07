#!/usr/bin/env bash
#
# Tests for ndt's three-state app stop: running / not-running / pidfile-lost-but-alive.
#
# [Co-developed with claude code -- Adam]
#
# What went wrong, measured live 2026-08-31 (doc/KNOWN-ISSUES.md §G): the previous session's
# TE-App sat in a crash loop for 20h07m02s and every interface agreed it was not there --
# `ndt status` said "apps none running", `ndt apps` said "te -", and `ndt apps stop te` returned
# 0 with the message "te not running". All three read one predicate whose only witness was
# .test_run/pids/app_te.pid, and the crash had taken the pidfile with it. An app that is
# invisible is also unkillable.
#
# The duration is the crash loop's, measured from the log's own timestamps before the 100 MB
# file was deleted. That day's orphan installed no flow rules either -- every error in the file is
# ":8000 connection refused" -- so what makes it worth a test suite is that it was unstoppable,
# not what it did.
#
# So the property under test is not "does stop kill a pid" but "can stop tell a machine with no
# app on it from a machine whose app it has lost track of". A test that only ever runs against a
# clean machine cannot see the difference -- it passes either way -- which is why every check
# below that asserts NOTHING is there is paired with one that asserts the scan ran (group 3) and
# one that puts a real process there and demands it be found (group 2).
#
# How the fixtures work, and why they are safe on a shared machine:
#
#   * A fixture is `( exec -a "<fake argv0>" sleep N )&`. exec keeps the pid from subshell to
#     sleep, so the pid really is the process wearing the fake command line, and /proc/<pid>/
#     cmdline really does read like a TE-App. Nothing is stubbed on the identity side: every
#     check below goes through the real /proc.
#   * REPO is redirected to a temp dir before anything runs, so no real .test_run/pids/ file is
#     read, written or deleted. (There is a real stale one on this machine -- app_viz.pid has
#     named a dead pid since 08-30 -- and this suite must not touch it.)
#   * Every check that can SIGNAL something replaces app_ps_snapshot with a fixed list holding
#     only this test's own fixtures, so a unit test can never reach a real app on the machine it
#     is running on. The identity check still reads real /proc; only the candidate list is bounded.
#   * The checks that use the real machine-wide ps are read-only and one-directional: "the
#     fixture I just started is in the result" and "the decoy I just started is not". Both are
#     true whatever else is running, so a busy machine cannot turn this suite red.
#
# Run:  bash tests/shell/test_ndt_app_orphans.sh
set -uo pipefail

export NO_COLOR=1                     # deterministic output to match on
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Env:  NDT_UNDER_TEST=<path>   -- point it at a copy to watch this suite go red. Added
# 2026-09-12: section 10's red is a one-line edit to `ndt`'s fail-closed branch,
# and a red nobody can reproduce from the repo is a red that exists only in a log.
NDT="${NDT_UNDER_TEST:-$HERE/../../tools/test_workflow/ndt}"

PASS=0
FAIL=0
check() {
    local what="$1" expected="$2" actual="$3"
    if [[ "$expected" == "$actual" ]]; then
        echo "  ok       $what"
        PASS=$((PASS + 1))
    else
        echo "  FAILED   $what"
        echo "             expected: $expected"
        echo "             actual:   $actual"
        FAIL=$((FAIL + 1))
    fi
}
yn() { if "$@"; then echo yes; else echo no; fi; }
has() { case "$2" in *"$1"*) echo yes ;; *) echo no ;; esac; }

# ndt returns early when sourced (same seam as stack.sh:925), so this defines its functions
# without dispatching on argv.
# shellcheck source=/dev/null
source "$NDT" || { echo "  FAILED   could not source $NDT"; echo "Ran 1 checks, 1 failed"; exit 1; }

TMPROOT="$(mktemp -d /tmp/ndt-app-orphans-XXXXXX)"
# [Co-developed with claude code -- Adam] 🔴 THIS SUITE'S OWN sudo (2026-09-27): every sudo it
# makes is recorded and REFUSED rc 1 in sudo's own words, whatever this machine's grants or lab --
# the ANSWERS are fixed, and nothing it runs reaches root. Its PATH through ndt is not: ps,
# command -v, the lab ports, curl :8000 and the p4 manifest still decide which probes it makes
# (tests/shell/lib_probe_stub.sh, "WHAT THE STUB FIXES"). The closing check fails on any call
# outside the allow-list, and on a sudo on PATH that is not this stub.
# (from this file's own directory: a suite that sources ndt first has had its HERE replaced by
# ndt's -- the first version of this line found no lib there and the stub never ran)
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib_probe_stub.sh" \
    || { echo "  FAILED   no tests/shell/lib_probe_stub.sh beside this suite"; echo "Ran 1 checks, 1 failed"; exit 1; }
probe_stub_install "$TMPROOT" -- 'sudo ndtwin-lab status'
REPO="$TMPROOT"                       # every app_pidfile call now lands here, not in the workspace
PIDDIR="$TMPROOT/.test_run/pids"
mkdir -p "$PIDDIR"

FIXTURE_TTL=90                        # self-reaps even if this script is SIGKILLed
# The fixture register is a FILE, not an array. spawn_fixture was called from inside a command
# substitution until 2026-09-28, so `FIXTURE_PIDS+=(...)` appended in a subshell and the parent's
# trap saw an empty list -- measured here: an earlier draft leaked every fixture it started, and
# `ndt apps orphans` found fourteen of them still running. A suite that tests orphan detection
# must not be a source of orphans.
FIXTURE_REG="$TMPROOT/fixtures"
: > "$FIXTURE_REG"

# reap_fixtures -- kill every fixture this run started; echo how many are still alive after.
reap_fixtures() {
    local pid left=0
    while read -r pid; do
        [[ "$pid" =~ ^[0-9]+$ ]] || continue
        # Identity before signal, the same rule the code under test follows: only ever kill
        # something that is still the `sleep` this script started.
        [[ "$(cat "/proc/$pid/comm" 2>/dev/null)" == sleep ]] || continue
        kill -KILL "$pid" 2>/dev/null
    done < "$FIXTURE_REG"
    sleep 0.3
    while read -r pid; do
        [[ "$pid" =~ ^[0-9]+$ ]] || continue
        [[ "$(cat "/proc/$pid/comm" 2>/dev/null)" == sleep ]] && left=$((left + 1))
    done < "$FIXTURE_REG"
    echo "$left"
}

cleanup_fixtures() {
    # [Co-developed with claude code -- Adam] First, so a second signal cannot cut the cleaning
    # short (2026-10-03): an INT or TERM arriving in here would run its trap, and the shell would
    # exit with the rest of this undone.
    # The price: a signal that lands while a run that was ending anyway cleans up is ignored,
    # and that run still ends 0 or 1, not 130 or 143.
    trap '' INT TERM
    [[ -f "$FIXTURE_REG" ]] && reap_fixtures >/dev/null
    declare -F reap_args >/dev/null && reap_args >/dev/null
    declare -F reap_hr >/dev/null && reap_hr >/dev/null
    [[ -n "${HR_FIFODIR:-}" && "$HR_FIFODIR" == /tmp/ndt-hr-fifo-* ]] && rm -rf "$HR_FIFODIR"
    [[ -n "${HR_OTHER:-}" && "$HR_OTHER" == /tmp/ndt-hr-other-* ]] && rm -rf "$HR_OTHER"
    [[ -n "${TMPROOT:-}" && "$TMPROOT" == /tmp/ndt-app-orphans-* ]] && rm -rf "$TMPROOT"
    return 0
}
# [Co-developed with claude code -- Adam] A signal ENDS the run (2026-09-28). The handler used to
# clean up and return, so on INT or TERM the suite went on running with its probe stubs (TMPROOT) deleted,
# and its next sudo went to whatever sudo came next on PATH -- on a machine with a NOPASSWD grant,
# to root. The EXIT trap does the cleaning on the way out; INT and TERM only end the
# run, with the shell's usual 128+signal status.
trap cleanup_fixtures EXIT
# [Co-developed with claude code -- Adam] INT kills the shell with INT again rather than exiting
# 130 (2026-10-03). A shell that EXITS 130 has, as far as a calling bash can tell, handled the
# Ctrl-C itself, so a script running suites one after another (tools/test_workflow/
# l1_unit_tests.sh) went on to the next one. Killed by the signal, this shell still ends with
# 130 and runs its EXIT trap, and the caller stops as well.
trap 'trap - INT; kill -INT $$' INT
trap 'exit 143' TERM

# spawn_fixture <argv0> [cwd] -- start a process wearing that command line; its pid is left in
# FIXTURE_PID.
#
# Asserts its own success before returning. A fixture that silently failed to take the fake argv
# would make every "not found" check below pass for the wrong reason, which is the one way this
# suite could go green while testing nothing.
#
# [Co-developed with claude code -- Adam]
# 🔴 C10-8 (2026-09-12): the working directory is now part of the fixture, because it is part of
# the ANSWER. `ndt` asks of every pid the machine-wide scan produces whether it belongs to this
# checkout (proc_checkout), and a fixture inherits the cwd of whoever started it -- which for
# this suite is whatever tree it was launched from. Defaulting to $TMPROOT, the REPO every check
# below runs against, is what makes these fixtures orphans OF THIS CHECKOUT; section 8 passes a
# directory outside it on purpose and is the control for the other side.
#
# [Co-developed with claude code -- Adam]
# 🔴 CALLED AS A PLAIN COMMAND, NEVER AS X="$(spawn_fixture ...)" (2026-09-28). Inside a command
# substitution the `exit 1` below left only that subshell: the suite ran on with the helper's own
# summary text where a pid should be, and the FAILED line was never counted -- measured on 3368412d
# by tests/shell/mutate_fixture_spawn_helpers.sh, 59 FAILED lines under "Ran 104 checks, 52 failed".
# The premise is now a check THIS shell counts, on success too, and a failure ends the run with its
# summary. The poll waits up to FIXTURE_ARGV_WAIT seconds rather than one: a slow exec on a loaded
# machine is not a defect in the code under test.
FIXTURE_ARGV_WAIT=30
FIXTURE_PID=""
spawn_fixture() {
    # [Co-developed with claude code -- Adam] In this shell or not at all (2026-10-01). FIXTURE_PID,
    # the premise check and the `exit 1` below mean something only in the suite's own shell; a call
    # from a ( ... ), a pipeline or a $( ) spread over several lines -- forms a read of the source
    # does not see -- would keep all three in a subshell. So such a call ends the run, loudly.
    [[ $BASHPID == "$$" ]] || { echo "  FAILED   ${FUNCNAME[0]} called outside this suite's own shell (BASHPID $BASHPID, suite $$): ending the run" >&2; kill -TERM "$$"; exit 1; }
    local want="$1" dir="${2:-$TMPROOT}" pid deadline
    local -a argv=()
    FIXTURE_PID=""
    # Started from a command substitution of its own, so the fixture is never a job of this shell.
    # The redirections are load-bearing, not tidiness: a background child that inherits that
    # substitution's pipe keeps it open, and the caller blocks for the fixture's whole lifetime
    # (measured here -- the first draft hung for FIXTURE_TTL seconds per fixture and had to be
    # killed). The pid is registered INSIDE the substitution (2026-10-01): a signal sent to THIS
    # shell while the substitution runs is handled after it returns, and by then the EXIT trap's
    # register already holds the pid; registered after the assignment, it could be lost. Not
    # closed: a signal sent to the whole process group (a Ctrl-C) also reaches the substitution's
    # own subshell, which can die between starting the fixture and writing its pid -- a window
    # under a millisecond. A fixture in this shell's group usually dies of that same Ctrl-C; one
    # in a session of its own (setsid) does not, and is then left to its TTL.
    pid="$( ( cd "$dir" && exec -a "$want" sleep "$FIXTURE_TTL" ) \
            >/dev/null 2>&1 </dev/null & echo "$!" >> "$FIXTURE_REG"; echo "$!" )"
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
    echo "Ran $((PASS + FAIL)) checks, $FAIL failed"
    exit 1
}

TE_SIG=Traffic-engineering-App.py
# A plausible orphan: the shape app_spawn leaves behind, with an unmistakable path so that a
# leaked fixture cannot be mistaken for a real TE-App by a human or by `ndt status`.
FIX_ARGV="python3 /nonexistent/NDT-TEST-FIXTURE/$TE_SIG"

# [Co-developed with claude code -- Adam]
# spawn_args <argv0> <output file> <shell code> [argument]... -- a process with that argv[0] and arguments of
# their own, in this checkout, in a session of its own; its pid is left in ARGS_PID. The fixtures above have
# one argv element with spaces in it, and which program has the app's file as an ARGUMENT needs several. It is
# bash waiting on a fifo: `<argv0> -c "<wait>; <shell code>" <fifo> <argument>...`. The code is there to be
# read in the command line; it is not reached before FIXTURE_TTL. Called as a plain command only.
ARGS_FIFO="$TMPROOT/args.fifo"; mkfifo "$ARGS_FIFO"
ARGS_REG="$TMPROOT/args.pids"; : > "$ARGS_REG"
ARGS_PID=""
spawn_args() {
    [[ $BASHPID == "$$" ]] || { echo "  FAILED   ${FUNCNAME[0]} called outside this suite's own shell (BASHPID $BASHPID, suite $$): ending the run" >&2; kill -TERM "$$"; exit 1; }
    local a0="$1" out="$2" code="read -r -t $FIXTURE_TTL _ <>\"\$0\"; $3" end=$(( SECONDS + FIXTURE_ARGV_WAIT )) up=no
    shift 3
    ARGS_PID="$( setsid bash -c 'cd "$1" || exit 1; fifo="$2"; a0="$3"; code="$4"; out="$5"; shift 5
                                 exec -a "$a0" bash -c "$code" "$fifo" "$@" >>"$out" 2>&1 </dev/null' \
                 _ "$TMPROOT" "$ARGS_FIFO" "$a0" "$code" "$out" "$@" >/dev/null 2>&1 </dev/null \
                 & echo "$!" >> "$ARGS_REG"; echo "$!" )"
    while (( SECONDS < end )); do
        [[ "$(tr '\0' ' ' 2>/dev/null < "/proc/$ARGS_PID/cmdline")" == "$a0 -c read -r -t "* ]] && { up=yes; break; }
        sleep 0.1
    done
    check "premise: stand-in $ARGS_PID runs as $a0"   yes "$up"
}
# args_alive <pid> -- is that pid still a stand-in THIS run started (its argv carries this run's fifo)?
args_alive() { [[ "$(tr '\0' ' ' 2>/dev/null < "/proc/$1/cmdline")" == *"$ARGS_FIFO"* ]] && echo yes || echo no; }
end_args() { local p; for p in "$@"; do [[ "$(args_alive "$p")" == yes ]] && kill -KILL "$p" 2>/dev/null; done; return 0; }
# reap_args -- end every stand-in of spawn_args by exact pid; echo how many are still there.
reap_args() {
    local p left=0
    local -a all=()
    mapfile -t all < "$ARGS_REG"
    end_args ${all[@]+"${all[@]}"}
    sleep 0.3
    for p in ${all[@]+"${all[@]}"}; do [[ "$(args_alive "$p")" == yes ]] && left=$((left + 1)); done
    echo "$left"
}

# --- 1. identity: /proc decides, and it decides argument-wise ----------------------
echo "identity (pid_is_app reads /proc; a mention is not a match)"

spawn_fixture "$FIX_ARGV"; FIX="$FIXTURE_PID"
# A decoy that MENTIONS the signature without being it -- the shape that made the first draft of
# app_scan_pids match every fork of its own shell (2026-08-31, reproduced before it shipped). A real one:
# argv[0] is bash, which can run an app, and the name is in the middle of the -c argument.
spawn_args bash /dev/null "echo restarting $TE_SIG now"; DECOY="$ARGS_PID"
spawn_fixture "sleep-with-no-signature-at-all"; PLAIN="$FIXTURE_PID"

check "the fixture is te"                        yes "$(yn pid_is_app "$FIX" te)"
check "the fixture is NOT nsr"                   no  "$(yn pid_is_app "$FIX" nsr)"
check "a command line that only MENTIONS te is not te" no "$(yn pid_is_app "$DECOY" te)"
check "an unrelated process is not te"           no  "$(yn pid_is_app "$PLAIN" te)"
check "a pid that does not exist is not te"      no  "$(yn pid_is_app 999999 te)"
check "pid 1 is refused outright"                no  "$(yn pid_is_app 1 te)"
check "an empty pid is refused"                  no  "$(yn pid_is_app '' te)"

# [Co-developed with claude code -- Adam]
# Who runs the file. nsr, viz and te are scripts, so the name is an argument of an editor that has one open
# too. What `ndt` does about such an editor is section 5b. Found by reading the code.
TE_FILE="/nonexistent/NDT-TEST-FIXTURE-FILE/$TE_SIG"
for a0 in /opt/env/bin/python python3 /usr/bin/python3.10 /bin/bash sh env setsid nohup "$TE_FILE"; do
    spawn_args "$a0" /dev/null : "$TE_FILE"
    check "run by $a0 -> it is the app"          yes "$(yn pid_is_app "$ARGS_PID" te)"
    end_args "$ARGS_PID"
done
for a0 in /usr/bin/less git /usr/share/code/code sudo; do
    spawn_args "$a0" /dev/null : "$TE_FILE"
    check "🔴 the file is an argument of $a0 -> not the app" no "$(yn pid_is_app "$ARGS_PID" te)"
    end_args "$ARGS_PID"
done
# TE_PY may point to an interpreter with any name. What `ndt apps te` starts writes to the app's log, and that
# is asked of the process itself: the second one runs while the first one writes there.
mkdir -p "$TMPROOT/.test_run/logs"
spawn_args /opt/te/bin/te-python "$(app_logfile te)" : "$TE_FILE"; TEPY="$ARGS_PID"
spawn_args /opt/te/bin/te-python /dev/null : "$TE_FILE"; TEPY2="$ARGS_PID"
check "🔴 an interpreter of another name that writes to the app's log -> it is the app" yes "$(yn pid_is_app "$TEPY" te)"
check "🔴 one that does not write to the log -> not the app" no "$(yn pid_is_app "$TEPY2" te)"
end_args "$TEPY" "$TEPY2"
rm -f "$(app_logfile te)"

# --- 2. the scan finds a real process on the real machine -------------------------
#
# Real ps, no stub. One-directional so that whatever else is running cannot change the answer.
echo "machine-wide scan (real ps, read-only)"

scan="$(app_scan_pids te)"
check "real scan finds the live fixture"         yes "$(has "$FIX" $'\n'"$scan"$'\n')"
check "real scan does not report the decoy"      no  "$(has "$DECOY" $'\n'"$scan"$'\n')"
check "real scan does not report this shell"     no  "$(has "$$" $'\n'"$scan"$'\n')"

# --- 3. the three states ----------------------------------------------------------
#
# From here on app_ps_snapshot is replaced, so nothing outside this test's own fixtures can be
# reached. The verdict on each candidate is still the real /proc.
echo "three states"

SNAPSHOT_LINES=""
# The call counter goes to a FILE, not a variable. app_scan_pids reads the snapshot through
# `< <(app_ps_snapshot)`, and process substitution runs in a subshell, so a variable incremented
# inside it never reaches this shell -- the first draft of the group-4 control read 0 for every
# call and would have reported "the scan never ran" no matter what the code did.
SNAPSHOT_LOG="$TMPROOT/snapshot-calls"
: > "$SNAPSHOT_LOG"
app_ps_snapshot() {
    echo x >> "$SNAPSHOT_LOG"
    # printf with a trailing newline: `while read` never runs its body for an unterminated last
    # line, so a stub that omits it silently presents an EMPTY machine to the code under test.
    [[ -n "$SNAPSHOT_LINES" ]] && printf '%s\n' "$SNAPSHOT_LINES"
    return 0
}
snapshot_calls() { wc -l < "$SNAPSHOT_LOG" | tr -d ' '; }
fix_line() { printf '%s %s' "$1" "$2"; }

rm -f "$PIDDIR/app_te.pid"
SNAPSHOT_LINES=""
app_probe te
check "no pidfile, nothing alive -> not-running"  not-running "$APP_STATE"
check "  and it names no pids"                    0 "${#APP_LIVE_PIDS[@]}"

SNAPSHOT_LINES="$(fix_line "$FIX" "$FIX_ARGV")"
app_probe te
check "no pidfile, one alive -> pidfile-lost-but-alive" pidfile-lost-but-alive "$APP_STATE"
check "  and it names the live pid"               "$FIX" "${APP_LIVE_PIDS[*]}"

echo "$FIX" > "$PIDDIR/app_te.pid"
app_probe te
check "pidfile names the live one -> running"     running "$APP_STATE"
check "  and it names it once, not twice"         "$FIX" "${APP_LIVE_PIDS[*]}"

echo 999999 > "$PIDDIR/app_te.pid"
app_probe te
check "stale pidfile + live orphan -> pidfile-lost-but-alive" pidfile-lost-but-alive "$APP_STATE"
check "  and it names the orphan, not the stale pid" "$FIX" "${APP_LIVE_PIDS[*]}"

SNAPSHOT_LINES=""
app_probe te
check "stale pidfile, nothing alive -> not-running" not-running "$APP_STATE"

# A pid that exists but is somebody else -- the recycled-pid case. The old app_stop sent SIGTERM
# to whatever number the pidfile held, without ever asking what it was.
echo "$PLAIN" > "$PIDDIR/app_te.pid"
app_probe te
check "pidfile names a LIVE stranger -> not-running" not-running "$APP_STATE"
check "  and the stranger is not on the kill list" 0 "${#APP_LIVE_PIDS[@]}"

ln -sf /etc/hostname "$PIDDIR/app_te.pid"
SNAPSHOT_LINES="$(fix_line "$FIX" "$FIX_ARGV")"
app_probe te
check "symlinked pidfile + live app -> pidfile-lost-but-alive" pidfile-lost-but-alive "$APP_STATE"
check "  the link is not followed"                "$FIX" "${APP_LIVE_PIDS[*]}"
rm -f "$PIDDIR/app_te.pid"

# --- 4. the scan really runs (the force-green control) ----------------------------
#
# Every "not-running" check above would also pass if app_probe had quietly stopped scanning --
# which is the shape of half the failures in this repo's history. This is the check that tells
# "nothing found" from "nothing looked".
echo "the scan is actually executed on the negative path"

SNAPSHOT_LINES=""
: > "$SNAPSHOT_LOG"
app_probe te
check "not-running, and the scan ran anyway"      not-running "$APP_STATE"
check "  the process snapshot was taken"          yes "$( (( $(snapshot_calls) >= 1 )) && echo yes || echo no)"

: > "$SNAPSHOT_LOG"
app_stop te >/dev/null 2>&1
check "stop's not-running path also scans"        yes "$( (( $(snapshot_calls) >= 1 )) && echo yes || echo no)"

# --- 5. stop -- the state that used to report success while the app ran -----------
echo "stop"

# [Co-developed with claude code -- Adam]
# 2026-09-02, G-6: this check asserted rc 0 and now asserts rc 2. It is not a test being
# weakened -- it is the contract changing, and this line is where the old contract was written
# down. app_stop's "there was nothing to stop" used to be indistinguishable from "it was
# running and now is not", which is how a live teardown recorded APPS_STOP_ALL_RC=0 for a
# teardown that stopped three of five apps. The prose here was already honest; only the exit
# code was not, and a driver script reads the exit code.
SNAPSHOT_LINES=""
rm -f "$PIDDIR/app_te.pid"
out="$(app_stop te 2>&1)"; rc=$?
check "nothing running -> rc 2 (was 0 before G-6)" 2 "$rc"
check "  says not running"                        yes "$(has "not running" "$out")"
# [Co-developed with claude code -- Adam]
# 2026-09-03, with the apps-stop fix: this sentence grew from two witnesses to four, and
# it is pinned here because it IS the contract -- "not running" has to say what it looked at.
# The old wording was true by its own lights and still wrong: "no live instance found by pid or
# by scan" was printed on 09-02 while two JVMs ran for another 1h54m, because a pid and an argv
# are the two things a reparented child is invisible to. The process group and the log's writers
# are the two that would have seen them.
check "  and says how it knows"                   yes "$(has "nothing found by pid, by scan, by process group or by log" "$out")"

spawn_fixture "python3 /nonexistent/NDT-TEST-FIXTURE-VICTIM/$TE_SIG"; VICTIM="$FIXTURE_PID"
SNAPSHOT_LINES="$(fix_line "$VICTIM" "python3 /nonexistent/NDT-TEST-FIXTURE-VICTIM/$TE_SIG")"
rm -f "$PIDDIR/app_te.pid"
out="$(app_stop te 2>&1)"; rc=$?
check "pidfile lost, app alive -> rc 0"           0 "$rc"
check "  names the state"                         yes "$(has "pidfile-lost-but-alive" "$out")"
check "  does NOT claim it is not running"        no  "$(has "te not running" "$out")"
check "  names the pid it found"                  yes "$(has "$VICTIM" "$out")"
check "  the process is actually gone"            no  "$(yn pid_is_app "$VICTIM" te)"

# The recycled-pid case again, this time through the killing path: a stale pidfile pointing at a
# live stranger must not get that stranger signalled.
echo "$PLAIN" > "$PIDDIR/app_te.pid"
SNAPSHOT_LINES=""
out="$(app_stop te 2>&1)"; rc=$?
# rc 2 for the same reason as above: the stranger is not this app, so nothing was stopped.
check "stale pidfile naming a stranger -> rc 2"   2 "$rc"
check "  the stranger is still alive"             yes "$(yn test -d "/proc/$PLAIN")"
check "  and the bad pidfile was discarded"       no  "$(yn test -e "$PIDDIR/app_te.pid")"

# A poisoned pidfile must not be followed, must not be deleted -- and must no longer stop the
# app from being found. The old code returned 1 here before looking at anything, so the live app
# survived behind the bad link.
spawn_fixture "python3 /nonexistent/NDT-TEST-FIXTURE-LINKED/$TE_SIG"; VICTIM2="$FIXTURE_PID"
SNAPSHOT_LINES="$(fix_line "$VICTIM2" "python3 /nonexistent/NDT-TEST-FIXTURE-LINKED/$TE_SIG")"
ln -sf /etc/hostname "$PIDDIR/app_te.pid"
out="$(app_stop te 2>&1)"; rc=$?
check "symlinked pidfile -> rc 1 (still poisoned)" 1 "$rc"
check "  says it is a symlink"                    yes "$(has "is a symlink" "$out")"
check "  the link is left for the operator"       yes "$(yn test -L "$PIDDIR/app_te.pid")"
check "  and /etc/hostname was not read as a pid" no  "$(has "$(cat /etc/hostname)" "$out")"
check "  but the app was still stopped"           no  "$(yn pid_is_app "$VICTIM2" te)"
rm -f "$PIDDIR/app_te.pid"

# --- 5b. an editor that has the app's file open ------------------------------------
#
# [Co-developed with claude code -- Adam]
# Started in this checkout, so whose it is does not save it: it was counted as a running app nobody tracks,
# and a stop, and with it `ndt down`, ended it.
echo "an editor on the app's file (it is not the app, and it is not signalled)"

rm -f "$PIDDIR"/app_*.pid
spawn_args /usr/bin/vim /dev/null : "$TE_FILE"; VIM="$ARGS_PID"
SNAPSHOT_LINES="$(fix_line "$VIM" "vim $TE_FILE")"
app_probe te
check "🔴 an editor on the app's file, started here: no app is running" not-running "$APP_STATE"
out="$(apps_orphans 2>&1)"; rc=$?
check "  🔴 and apps orphans does not count it"   0 "$rc"
out="$(app_stop te 2>&1)"; rc=$?
sleep 0.5                                       # a signal that was sent has ended it by then
check "🔴 the editor is not signalled"            yes "$(args_alive "$VIM")"
check "  and there was nothing to stop (rc 2)"    2 "$rc"
end_args "$VIM"
SNAPSHOT_LINES=""

# --- 6. the pre-run check ---------------------------------------------------------
echo "apps orphans (the gate a measurement runs before it starts)"

SNAPSHOT_LINES=""
rm -f "$PIDDIR"/app_*.pid
out="$(apps_orphans 2>&1)"; rc=$?
check "clean machine -> rc 0"                     0 "$rc"
check "  and it says so"                          yes "$(has "no untracked app processes" "$out")"

SNAPSHOT_LINES="$(fix_line "$FIX" "$FIX_ARGV")"
out="$(apps_orphans 2>&1)"; rc=$?
check "an untracked app -> rc 1"                  1 "$rc"
check "  names the app"                           yes "$(has "te: pidfile-lost-but-alive" "$out")"
check "  names the pid"                           yes "$(has "$FIX" "$out")"
check "  says how to stop it"                     yes "$(has "ndt apps stop te" "$out")"

# --- 7. the interfaces that were blind ---------------------------------------------
echo "the three interfaces that all said 'not there'"

out="$(apps_status 2>&1)"
check "apps_status shows ORPHAN, not '-'"         yes "$(has "ORPHAN" "$out")"
check "  and names the pid"                       yes "$(has "$FIX" "$out")"

SNAPSHOT_LINES=""
out="$(apps_status 2>&1)"
check "apps_status is quiet when there is none"   no  "$(has "ORPHAN" "$out")"

# --- 8. the scan is machine-wide, the verdict is this checkout's ------------
#
# [Co-developed with claude code -- Adam]
# Measured 2026-09-12 15:05:14 (the same shape was seen earlier that day, at 05:50).
# Another worktree of this repo was running tests/shell/test_ndt_helper_apps_window.sh, whose
# fixtures wear an app's argv on purpose. `ndt apps orphans` in the MAIN checkout counted them
# as its own -- `VERDICT: NOT CLEAN`, over a lab that was down, clean and bridge-free -- and the
# night's regression grid stopped on it; the same round's `ndt down` printed `!! sim is running
# untracked (pid 1166836) -- stopping it by pid` and tried to kill another tree's test.
#
# So this section has two halves and needs both: a process from another checkout is NOT this
# one's orphan (and is not signalled), AND a genuine orphan of this checkout still is. A
# confinement that swallowed the second would be a worse defect than the one it fixes, which is
# why the discriminating check below puts one of each in the same report.
echo "confinement (another checkout's process is not this checkout's orphan)"

# The rule everything here rests on. The nested case is the one a prefix test gets wrong: every
# wt-* worktree on this machine lives UNDER the main checkout, so "starts with $REPO" says
# "mine" about every other tree.
mkdir -p "$TMPROOT/scratch/wt-other/tests/shell"
printf 'gitdir: /nowhere\n' > "$TMPROOT/scratch/wt-other/.git"
check "a path inside \$REPO is this checkout's"   yes "$(yn path_under_this_checkout "$TMPROOT/tools")"
check "  \$REPO itself is"                        yes "$(yn path_under_this_checkout "$TMPROOT")"
check "a path outside it is not"                  no  "$(yn path_under_this_checkout "/etc/hostname")"
check "a relative path is not a path here"        no  "$(yn path_under_this_checkout "tools/x")"
check "🔴 a path inside a NESTED checkout is not" no  "$(yn path_under_this_checkout "$TMPROOT/scratch/wt-other/tests/shell/t.sh")"
check "  nor the nested checkout's own directory" no  "$(yn path_under_this_checkout "$TMPROOT/scratch/wt-other")"
check "  while the directory above it still is"   yes "$(yn path_under_this_checkout "$TMPROOT/scratch")"

# A fixture that belongs to that other tree: same argv shape as ours, running in ITS directory.
OTHER_ARGV="python3 /nonexistent/NDT-TEST-FIXTURE-OTHERTREE/$TE_SIG"
spawn_fixture "$OTHER_ARGV" "$TMPROOT/scratch/wt-other"; OTHERFIX="$FIXTURE_PID"
check "the other tree's fixture is still te by argv" yes "$(yn pid_is_app "$OTHERFIX" te)"
check "  but proc_checkout says it is not ours"   1   "$(proc_checkout "$OTHERFIX"; echo $?)"
check "  and our own fixture is ours"             0   "$(proc_checkout "$FIX"; echo $?)"

rm -f "$PIDDIR"/app_*.pid
SNAPSHOT_LINES="$(fix_line "$OTHERFIX" "$OTHER_ARGV")"
app_probe te
check "🔴 app_probe does not adopt it"            not-running "$APP_STATE"
check "  and it names no pids"                    0 "${#APP_LIVE_PIDS[@]}"

out="$(apps_orphans 2>&1)"; rc=$?
check "🔴 another checkout's process -> rc 0"     0   "$rc"
check "  the process half is clean"               yes "$(has "no untracked app processes" "$out")"
check "  it is NOT called pidfile-lost-but-alive" no  "$(has "pidfile-lost-but-alive" "$out")"
check "  nor counted as running with nothing tracking it" no "$(has "app(s) are running with nothing tracking them" "$out")"
check "🔴 it is named in a column of its own"     yes "$(has "seen elsewhere (not this checkout)" "$out")"
check "  with its pid"                            yes "$(has "$OTHERFIX" "$out")"
check "  and why it was not counted"              yes "$(has "nothing ties it to" "$out")"
check "  and that this teardown will not stop it" yes "$(has "does not stop them" "$out")"
check "  🔴 and ends at who stops them"          yes "$(grep -qE 'tree stops them\.$' <<<"$out" && echo yes || echo no)"
check "  🔴 with no internal label"              no  "$(has "C10-8" "$out")"
check "  🔴 and no internal date"                no  "$(has "2026-09-12" "$out")"
# The two needles above name what was taken out; these catch a new label or date of the same kind.
# Over the note only, without its per-process lines (they carry this run's pids and paths).
else_note="$(awk '/seen elsewhere \(not this checkout\)/ {f=1} f {print} f && w {exit} f && /Whoever owns that/ {w=1}' <<<"$out" |
             grep -vE ' pid [0-9]+ |nothing ties it to')"
check "  the note is cut out to its last line"     yes "$(has "tree stops them." "$else_note")"
check "  🔴 with no label of that shape"          no  "$(yn grep -qE '\((H|C)[0-9]' <<<"$else_note")"
check "  🔴 and no date of any form"              no  "$(yn grep -qE '[0-9]{2}-[0-9]{2}' <<<"$else_note")"

# The killing half, which is the branch `ndt down` takes for an app it finds untracked
# (cmd_down's [0/3] gate is app_probe, G-6). Nothing may be signalled here.
out="$(app_stop te 2>&1)"; rc=$?
check "🔴 stop has nothing of ours to stop -> rc 2" 2 "$rc"
check "  and the other tree's process is ALIVE"   yes "$(yn test -d "/proc/$OTHERFIX")"
check "  and it is still wearing its own argv"    yes "$(yn pid_is_app "$OTHERFIX" te)"

# 🔴 The discriminator. One report, two processes, two columns: the confinement must not be a
# way of never finding anything.
SNAPSHOT_LINES="$(fix_line "$FIX" "$FIX_ARGV")
$(fix_line "$OTHERFIX" "$OTHER_ARGV")"
out="$(apps_orphans 2>&1)"; rc=$?
check "🔴 ours and theirs together -> rc 1"       1   "$rc"
check "  OURS is the orphan"                      yes "$(has "te: pidfile-lost-but-alive" "$out")"
check "  and the report names our pid"            yes "$(has "$FIX" "$out")"
check "  theirs is in the elsewhere column"       yes "$(has "seen elsewhere (not this checkout): 1 process(es)" "$out")"
check "  and the elsewhere column names theirs"   yes "$(has "$OTHERFIX" "$out")"

# apps_status: the other interface that used to print the same adopted pid.
out="$(apps_status 2>&1)"
check "apps_status reports ours as ORPHAN"        yes "$(has "$FIX" "$out")"

SNAPSHOT_LINES="$(fix_line "$OTHERFIX" "$OTHER_ARGV")"
out="$(apps_status 2>&1)"
check "  and says nothing of theirs"              no  "$(has "ORPHAN" "$out")"

SNAPSHOT_LINES=""
rm -f "$PIDDIR"/app_*.pid

# --- 10. the process nobody could attribute is counted as OURS --------
#
# [Co-developed with claude code -- Adam]
# `proc_checkout` answers 2 -- "could not tell" -- when BOTH
# /proc/<pid>/cwd and /proc/<pid>/fd are unreadable, every caller treats a 2 as ours, and the
# report says so instead of claiming to know. That is the whole of the attribution check's safety side: the apps
# `sudo ndtwin-lab` starts run as root, where both readings are refused, and treating "cannot
# tell" as foreign would hand this checkout a clean verdict over exactly the orphan class it most
# needs to find. Until now it had a red and a green only in tests/shell/test_orphans_verdict.sh
# -- on a SYNTHETIC report, i.e. on the reader's handling of a sentence somebody typed. `ndt`'s
# own branch had never been driven: it needs a candidate process this user may not look inside.
#
# 🔴 NO ROOT, NO NAMESPACE, NO SECOND UID. The two readings are a seam (proc_cwd_link /
# proc_fd_links) and this section replaces them, so the process below is a real live fixture with
# a real /proc entry and only the two channels are blinded. What that costs is stated rather than
# hidden: this section proves what proc_checkout DOES with a blind pair, not that root processes
# produce one -- the second half is an OS fact (measured live on 2026-09-12: `/proc/<pid>/fd of a
# root process could not be read`) and is out of an offline suite's reach.
#
# 🔴 AND IT NEEDS THE DISCRIMINATING CONTROL. "Cannot tell -> ours" and "another tree's -> not
# ours" are two answers to two inputs, and a proc_checkout that answered 2 to everything would
# pass every check in the first group. The control is the same fixture with the seam intact.
echo "fail-closed (a pid nobody could attribute is counted as this checkout's)"

# The fixture's cwd is $TMPROOT -- this checkout -- so with the seam intact it is OURS by cwd.
# Blinding both channels is what makes it the unattributable case rather than a foreign one.
blind_both='proc_cwd_link() { return 1; }; proc_fd_links() { return 2; }'
blind_cwd_only='proc_cwd_link() { return 1; }'
# The whole thing runs in a child shell so the seam never leaks into the sections above or below.
in_ndt() {   # in_ndt <extra shell> <code>  -> its output
    bash -c "source '$NDT' >/dev/null 2>&1
REPO='$TMPROOT'
APP_NAMES='te'
$1
$2" 2>&1
}

check "🔴 both channels blind -> could not tell (rc 2)" 2 \
      "$(in_ndt "$blind_both" "proc_checkout $FIX >/dev/null; echo \$?")"
check "  and it says who owns it was not established" yes \
      "$(has "who owns it was NOT established" "$(in_ndt "$blind_both" "proc_checkout $FIX >/dev/null; printf '%s' \"\$PROC_CHECKOUT_WHY\"")")"
check "  naming the two channels it could not read"   yes \
      "$(has "cannot read /proc/$FIX/cwd or /proc/$FIX/fd" "$(in_ndt "$blind_both" "proc_checkout $FIX >/dev/null; printf '%s' \"\$PROC_CHECKOUT_WHY\"")")"

# 🔴 The half this is FOR: it is counted, not merely described. app_claims_pid answers 0 for a 2,
# and carries the reason so the report can print it.
check "🔴 app_claims_pid COUNTS it as ours"            0 \
      "$(in_ndt "$blind_both" "app_claims_pid te $FIX; echo \$?")"
check "  and records why it could not be established"  yes \
      "$(has "who owns it was NOT established" "$(in_ndt "$blind_both" "app_claims_pid te $FIX; printf '%s' \"\$APP_ATTRIB_BLIND\"")")"
check "  and it is NOT filed under elsewhere"          0 \
      "$(in_ndt "$blind_both" "app_claims_pid te $FIX; echo \${#APP_ELSEWHERE[@]}")"

# 🔴 It reaches the verdict. A fail-closed that stopped at the sentence would be a report that
# says "I could not tell" over a rc 0 -- the could-not-check-looks-clean shape with the sign flipped.
OUT10="$(in_ndt "$blind_both" "app_ps_snapshot() { printf '%s %s\n' $FIX '$FIX_ARGV'; }
rm -f '$PIDDIR'/app_*.pid
apps_orphans; echo \"ORPHANS_RC=\$?\"")"
check "🔴 apps orphans is rc 1 over it"               ORPHANS_RC=1 "$(grep -o 'ORPHANS_RC=[0-9]*' <<<"$OUT10")"
check "  it is the orphan, by name"                   yes "$(has "te: pidfile-lost-but-alive" "$OUT10")"
check "  and the report prints the fail-closed line"  yes "$(has "who owns these could NOT be established, so they are counted as this checkout's" "$OUT10")"
check "  it is not in the elsewhere column"           no  "$(has "seen elsewhere (not this checkout)" "$OUT10")"

# --- the controls. Each one is an input that must NOT produce "could not tell".
spawn_fixture "python3 /nonexistent/NDT-TEST-FIXTURE-BLIND-CONTROL/$TE_SIG" "$TMPROOT/scratch/wt-other"; OTHER10="$FIXTURE_PID"
check "🔴 CONTROL: the same code, seam intact, other tree -> 1" 1 \
      "$(in_ndt "" "proc_checkout $OTHER10 >/dev/null; echo \$?")"
check "  and that one IS filed under elsewhere"        1 \
      "$(in_ndt "" "app_claims_pid te $OTHER10; echo \${#APP_ELSEWHERE[@]}")"
check "  while our own fixture, seam intact, is 0"     0 \
      "$(in_ndt "" "proc_checkout $FIX >/dev/null; echo \$?")"
# 🔴 ONE channel blind is not "could not tell". The fd channel is what attributes our own apps
# (they run from a sibling repo, so cwd is another checkout by design), so a cwd that cannot be
# read must still let the fd answer -- and must still be able to say "not ours" when it does not.
check "🔴 cwd blind, fd readable, other tree -> 1"     1 \
      "$(in_ndt "$blind_cwd_only" "proc_checkout $OTHER10 >/dev/null; echo \$?")"
check "  cwd blind, fd readable, nothing of ours -> 1" 1 \
      "$(in_ndt "$blind_cwd_only" "proc_checkout $FIX >/dev/null; echo \$?")"
check "🔴 cwd blind, but an fd under \$REPO -> ours"   0 \
      "$(in_ndt "$blind_cwd_only
proc_fd_links() { printf '%s\n' /dev/null '$TMPROOT/.test_run/logs/app_te.log'; return 0; }" \
        "proc_checkout $FIX >/dev/null; echo \$?")"
check "  and it says which fd said so"                 yes \
      "$(has "it holds $TMPROOT/.test_run/logs/app_te.log open" "$(in_ndt "$blind_cwd_only
proc_fd_links() { printf '%s\n' /dev/null '$TMPROOT/.test_run/logs/app_te.log'; return 0; }" \
        "proc_checkout $FIX >/dev/null; printf '%s' \"\$PROC_CHECKOUT_WHY\"")")"
# And an fd inside a NESTED checkout is still not ours -- the path rule applies to this channel
# too, which is the one place a `-lname "$REPO/*"` prefilter could quietly get it wrong.
check "🔴 an fd inside a nested checkout is not ours"  1 \
      "$(in_ndt "$blind_cwd_only
proc_fd_links() { printf '%s\n' '$TMPROOT/scratch/wt-other/x.log'; return 0; }" \
        "proc_checkout $FIX >/dev/null; echo \$?")"

# The seam itself, against the real /proc, so that a test which mocks it is still anchored to
# something real: the fixture's own fds and cwd are readable and are what they should be.
check "proc_cwd_link reads the fixture's real cwd"     "$TMPROOT" \
      "$(in_ndt "" "proc_cwd_link $FIX")"
check "proc_fd_links reads its real fds"              0 \
      "$(in_ndt "" "proc_fd_links $FIX >/dev/null; echo \$?")"
check "  and a pid that is gone is 'could not read'"  2 \
      "$(in_ndt "" "proc_fd_links 999999 >/dev/null; echo \$?")"

SNAPSHOT_LINES=""
rm -f "$PIDDIR"/app_*.pid

# --- 11. a program run by hand from examples/ is counted, and `ndt down` names it ------
#
# [Co-developed with claude code -- Adam]
# Measured live on a P4 fabric (the energy-saving example, started by hand per its README, kept
# alive across `ndt down` / `ndt clean` / `ndt up`): `ndt apps orphans` answered CLEAN three
# times over it, and the next fabric was changed by it. `energy_saving_sdk.py` carries none of
# the five app signatures, so no channel above could have seen it. The cells below are HR1-HR6.
#
# 🔴 REAL PROCESSES WITH REAL ARGV. The fixtures above are `exec -a "<one fake argv0>" sleep`:
# a single argv element with spaces in it, which is not the shape of a hand-run program. These
# are python3 itself, started as `python3 -c <sleeper> <fifo> <ttl> <script.py>`, so /proc really
# shows argv[0]=python3 and a later element ending in .py. Each one is in a session of its own,
# says "up" through a FIFO when it is running (the suite waits with `read -t`, never a sleep), is
# killed by its exact pid, and has a TTL so that a SIGKILLed suite cannot leave it behind.
#
# 🔴 THE CONTROLS ARE INPUTS THAT MUST NOT BE COUNTED, each one the opposite of one condition the
# scan tests: argv[0] not python (HR2), a script that is not under examples/ (HR2b) or not a file
# there (HR2c), another checkout's copy (HR3), a pid the stack's own *.pid names (HR4).
echo "a program run by hand from examples/ (HR1-HR6)"

command -v python3 >/dev/null 2>&1 || { check "this section needs python3 on PATH" yes no; echo; echo "Ran $((PASS + FAIL)) checks, $FAIL failed"; exit 1; }
command -v setsid  >/dev/null 2>&1 || { check "this section needs setsid on PATH" yes no; echo; echo "Ran $((PASS + FAIL)) checks, $FAIL failed"; exit 1; }
HR_TTL=90
HR_FIFODIR="$(mktemp -d /tmp/ndt-hr-fifo-XXXXXX)"      # outside $REPO: a fifo fd must not attribute a fixture to it
HR_OTHER="$(mktemp -d /tmp/ndt-hr-other-XXXXXX)"       # another tree with its own examples/, outside $REPO
HR_REG="$HR_FIFODIR/pids"; : > "$HR_REG"
HR_REL=examples/p4_energy_saving/energy_saving_sdk.py
mkdir -p "$TMPROOT/examples/p4_energy_saving" "$HR_OTHER/examples/p4_energy_saving" "$TMPROOT/tools"
: > "$TMPROOT/$HR_REL"; : > "$HR_OTHER/$HR_REL"; : > "$TMPROOT/tools/helper.py"
: > "$TMPROOT/examples/p4_energy_saving/data.txt"
HR_CODE='import sys, time
open(sys.argv[1], "w").write("up\n")
time.sleep(float(sys.argv[2]))'
HR_PID=""; HR_N=0

# hr_alive <pid> -- is that pid still the fixture THIS run started (its argv carries this run's fifo directory)?
hr_alive() {
    local cl
    cl="$(tr '\0' ' ' 2>/dev/null < "/proc/$1/cmdline")"
    [[ "$cl" == *"$HR_FIFODIR"* ]] && echo yes || echo no
}
# reap_hr -- kill every fixture of this section by exact pid; echo how many are still alive.
reap_hr() {
    local pid left=0
    [[ -f "$HR_REG" ]] || { echo 0; return 0; }
    while read -r pid; do
        [[ "$pid" =~ ^[0-9]+$ ]] || continue
        [[ "$(hr_alive "$pid")" == yes ]] && kill -KILL "$pid" 2>/dev/null
        wait "$pid" 2>/dev/null
    done < "$HR_REG"
    while read -r pid; do
        [[ "$pid" =~ ^[0-9]+$ ]] || continue
        [[ "$(hr_alive "$pid")" == yes ]] && left=$((left + 1))
    done < "$HR_REG"
    echo "$left"
}
# spawn_hr <cwd> <argv0> <script-arg>... -- python3 wearing that argv[0], in <cwd>, in a session of
# its own; its pid is left in HR_PID. Called as a plain command, never from a substitution.
spawn_hr() {
    [[ $BASHPID == "$$" ]] || { echo "  FAILED   ${FUNCNAME[0]} called outside this suite's own shell (BASHPID $BASHPID, suite $$): ending the run" >&2; kill -TERM "$$"; exit 1; }
    local dir="$1" a0="$2" fifo fd line="" pid argv0 sid
    shift 2
    HR_N=$((HR_N + 1)); fifo="$HR_FIFODIR/f$HR_N"; HR_PID=""
    mkfifo "$fifo" || { check "mkfifo $fifo" yes no; exit 1; }
    exec {fd}<>"$fifo"
    HR_CODE="$HR_CODE" setsid bash -c 'cd "$1" || exit 1; a0="$2"; shift 2; exec -a "$a0" python3 -c "$HR_CODE" "$@"' \
        _ "$dir" "$a0" "$fifo" "$HR_TTL" "$@" >/dev/null 2>&1 </dev/null {fd}>&- &
    pid=$!
    echo "$pid" >> "$HR_REG"
    read -t 30 -r -u "$fd" line
    exec {fd}>&-
    argv0="$(tr '\0' '\n' 2>/dev/null < "/proc/$pid/cmdline" | head -1)"
    sid="$(ps -o sid= -p "$pid" 2>/dev/null | tr -d ' ')"
    check "fixture $HR_N is running ($line), argv0=$a0, in a session of its own" "up $a0 $pid" "$line $argv0 $sid"
    HR_PID="$pid"
    [[ "$line" == up ]] || { echo; echo "Ran $((PASS + FAIL)) checks, $FAIL failed"; exit 1; }
}
orph_rc() { local o; o="$(apps_orphans 2>&1)"; ORPH_RC=$?; ORPH_OUT="$o"; }

rm -f "${PIDDIR:?}"/*.pid "${PIDDIR:?}"/*.pgid
spawn_hr "$TMPROOT" python3 "$HR_REL";               HR1="$HR_PID"
spawn_hr "$TMPROOT" tail "$HR_REL";                  HR2="$HR_PID"
spawn_hr "$TMPROOT" python3 tools/helper.py;         HR2B="$HR_PID"
spawn_hr "$TMPROOT" python3 examples/nonesuch.py;    HR2C="$HR_PID"
spawn_hr "$HR_OTHER" python3 "$HR_REL";              HR3="$HR_PID"
spawn_hr "$TMPROOT/examples/p4_energy_saving" python3 energy_saving_sdk.py; HR1B="$HR_PID"
spawn_hr "$TMPROOT" python3 tools/helper.py examples/p4_energy_saving/data.txt; HR2D="$HR_PID"
# HR1c: this checkout's own example, started from the checkout's PARENT directory by a relative path.
spawn_hr "${TMPROOT%/*}" python3 "${TMPROOT##*/}/$HR_REL"; HR1C="$HR_PID"
HR1_LINE="$(fix_line "$HR1" "python3 -c x $HR_REL")"
HR2_LINE="$(fix_line "$HR2" "tail -f $HR_REL")"
HR2B_LINE="$(fix_line "$HR2B" "python3 -c x tools/helper.py")"
HR2C_LINE="$(fix_line "$HR2C" "python3 -c x examples/nonesuch.py")"
HR3_LINE="$(fix_line "$HR3" "python3 -c x $HR_REL")"
HR1B_LINE="$(fix_line "$HR1B" "python3 -c x energy_saving_sdk.py")"
HR2D_LINE="$(fix_line "$HR2D" "python3 -c x tools/helper.py examples/p4_energy_saving/data.txt")"
HR1C_LINE="$(fix_line "$HR1C" "python3 -c x ${TMPROOT##*/}/$HR_REL")"
check "premise: the first fixture is this checkout's by cwd"      0 "$(proc_checkout "$HR1" >/dev/null; echo $?)"
check "premise: the other tree's fixture is not"                  1 "$(proc_checkout "$HR3" >/dev/null; echo $?)"

# HR1: the process nothing tracks.
SNAPSHOT_LINES="$HR1_LINE"
orph_rc
check "HR1 a hand-run example -> rc 1"                            1 "$ORPH_RC"
check "  it is named, with its pid"                               yes "$(has "hand-run: pid $HR1" "$ORPH_OUT")"
check "  and it is in the tally line orphans_verdict.sh reads"    yes "$(has "1 app(s) are running with nothing tracking them" "$ORPH_OUT")"
check "  the remedy is the pid"                                   yes "$(has "kill $HR1" "$ORPH_OUT")"
check "  it does not say the machine is clean"                    no  "$(has "ok  no untracked app processes" "$ORPH_OUT")"
check "  and it is still alive (nothing here signals)"            yes "$(hr_alive "$HR1")"

# HR1b: run from inside examples/, by bare filename: only the process's cwd says where the script is.
SNAPSHOT_LINES="$HR1B_LINE"; orph_rc
check "HR1b run from inside examples/ by bare filename -> rc 1"   1 "$ORPH_RC"
check "  and it is named"                                         yes "$(has "hand-run: pid $HR1B" "$ORPH_OUT")"

# HR1c: the same example, started from OUTSIDE the checkout by a relative path (cwd is the parent
# directory): its script still resolves into this checkout, so it is ours, not "elsewhere".
check "premise: its cwd is not inside this checkout"              no  "$(path_under_this_checkout "$(readlink "/proc/$HR1C/cwd")" && echo yes || echo no)"
SNAPSHOT_LINES="$HR1C_LINE"; orph_rc
check "HR1c relative path from outside the checkout -> rc 1"      1 "$ORPH_RC"
check "  it is named, with its pid"                               yes "$(has "hand-run: pid $HR1C" "$ORPH_OUT")"
check "  and it is not filed under seen elsewhere"                no  "$(has "seen elsewhere" "$ORPH_OUT")"

# HR2: the controls. Each is rc 0 and says nothing about hand-run.
SNAPSHOT_LINES="$HR2_LINE"; orph_rc
check "HR2 argv[0] is not python (tail -f the same file) -> rc 0" 0 "$ORPH_RC"
check "  and no hand-run line"                                    no  "$(has "hand-run:" "$ORPH_OUT")"
SNAPSHOT_LINES="$HR2B_LINE"; orph_rc
check "HR2b a script outside examples/ -> rc 0"                   0 "$ORPH_RC"
SNAPSHOT_LINES="$HR2C_LINE"; orph_rc
check "HR2c examples/nonesuch.py, not a file there -> rc 0"       0 "$ORPH_RC"
check "  and no hand-run line"                                    no  "$(has "hand-run:" "$ORPH_OUT")"
SNAPSHOT_LINES="$HR2D_LINE"; orph_rc
check "HR2d a data file under examples/ beside a script outside it -> rc 0" 0 "$ORPH_RC"

# HR3: another checkout's copy of the same example.
SNAPSHOT_LINES="$HR3_LINE"; orph_rc
check "HR3 another checkout's copy -> rc 0"                       0 "$ORPH_RC"
check "  listed under seen elsewhere"                             yes "$(has "seen elsewhere (not this checkout): 1 process(es)" "$ORPH_OUT")"
check "  by pid, as a hand-run"                                   yes "$(has "hand-run  pid $HR3" "$ORPH_OUT")"
check "  and not as an orphan"                                    no  "$(has "hand-run: pid" "$ORPH_OUT")"
check "  nor in the tally"                                        no  "$(has "app(s) are running with nothing tracking them" "$ORPH_OUT")"
SNAPSHOT_LINES="$HR1_LINE
$HR3_LINE"; orph_rc
check "HR3 ours and theirs together -> rc 1"                      1 "$ORPH_RC"
check "  ours is the orphan"                                      yes "$(has "hand-run: pid $HR1" "$ORPH_OUT")"
check "  theirs is not"                                           no  "$(has "hand-run: pid $HR3" "$ORPH_OUT")"
check "  one counted, one elsewhere"                              yes "$(has "1 app(s) are running with nothing tracking them" "$ORPH_OUT")"
check "  elsewhere names theirs"                                  yes "$(has "hand-run  pid $HR3" "$ORPH_OUT")"

# HR4: a pid the stack's own *.pid names is the stack's.
SNAPSHOT_LINES="$HR1_LINE"
echo "$HR1" > "$PIDDIR/hr_stack_member.pid"
orph_rc
check "HR4 a pid named in .test_run/pids/*.pid -> rc 0"           0 "$ORPH_RC"
check "  and no hand-run line"                                    no  "$(has "hand-run:" "$ORPH_OUT")"
rm -f "${PIDDIR:?}/hr_stack_member.pid"
orph_rc
check "HR4 control: the same process without the file -> rc 1"    1 "$ORPH_RC"

# HR7: a process this user cannot look inside (cwd and fds unreadable) is counted, and says so --
# the same fail-closed reading section 10 pins for the five apps.
SNAPSHOT_LINES="$HR1_LINE"
HR7_OUT="$(in_ndt "$blind_both" "app_ps_snapshot() { printf '%s %s\n' $HR1 'python3 -c x $HR_REL'; }
rm -f '$PIDDIR'/app_*.pid
apps_orphans; echo \"ORPHANS_RC=\$?\"")"
check "HR7 cwd and fds unreadable -> rc 1"                        ORPHANS_RC=1 "$(grep -o 'ORPHANS_RC=[0-9]*' <<<"$HR7_OUT")"
check "  it is named"                                             yes "$(has "hand-run: pid $HR1" "$HR7_OUT")"
check "  and the report says who owns it was not established"     yes "$(has "who owns these could NOT be established" "$HR7_OUT")"

# HR6: `ndt down` and `ndt up` say so, and do not stop it. The teardown is the real cmd_down over a
# stubbed stack (the shape of tests/shell/test_ndt_down_stops_only_ours.sh): no lab, no root.
mkdir -p "$TMPROOT/tools/test_workflow" "$TMPROOT/etc" "$TMPROOT/.test_run/logs"
printf 'helper\n' > "$TMPROOT/installed-ndtwin-lab"
printf '#!/usr/bin/env bash\necho "stopped kernel"\nexit 0\n' > "$TMPROOT/stack.sh"; chmod +x "$TMPROOT/stack.sh"
HR_STUBS='
REPO="'"$TMPROOT"'"
HERE="'"$TMPROOT"'/tools/test_workflow"
LAB="'"$TMPROOT"'/installed-ndtwin-lab"
STACK="'"$TMPROOT"'/stack.sh"
MANIFEST="'"$TMPROOT"'/manifest.json"
CLAIM="$REPO/.test_run/lab.claim"; HANDOFF="$REPO/.test_run/lab.handoff"
LAB_CONF="'"$TMPROOT"'/etc/ndtwin-lab.conf"
LAB_DEFAULT_KERNEL_DIR="'"$TMPROOT"'"
APP_NAMES="te"
sudo() { return 0; }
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
app_ps_snapshot() { cat "'"$TMPROOT"'/hr_snapshot" 2>/dev/null; return 0; }
'
hr_drive() {   # hr_drive <shell-code> -> its output plus a trailing RC=<n>
    bash -c "source '$NDT' >/dev/null 2>&1
$HR_STUBS
$1
echo \"RC=\$?\"" 2>&1
}
hr_rc() { sed -n 's/^RC=//p' <<<"$1" | tail -1; }

printf '%s\n' "$HR1_LINE" > "$TMPROOT/hr_snapshot"
HR_DOWN="$(NDT_OWNER=hr-test hr_drive cmd_down)"
check "HR6 down: the apps step is shown"                          yes "$(has "[0/3] apps" "$HR_DOWN")"
check "  it names the hand-run program, not stopped"              yes "$(has "hand-run: still running, not started by ndt, NOT stopped: pid $HR1" "$HR_DOWN")"
check "  with the remedy"                                         yes "$(has "stop it yourself:  kill $HR1" "$HR_DOWN")"
check "  🔴 the program is still running after the teardown"      yes "$(hr_alive "$HR1")"
check "  and the teardown went on to [1/3]"                       yes "$(has "[1/3] kernel + proxy/Ryu" "$HR_DOWN")"
: > "$TMPROOT/hr_snapshot"
HR_DOWN0="$(NDT_OWNER=hr-test hr_drive cmd_down)"
check "  control: nothing on the field -> no hand-run line"       no  "$(has "hand-run:" "$HR_DOWN0")"
check "  premise: that teardown ends 3 (nothing was up), so a changed rc shows" 3 "$(hr_rc "$HR_DOWN0")"
check "  🔴 and the exit status is the same with and without it"  "$(hr_rc "$HR_DOWN0")" "$(hr_rc "$HR_DOWN")"
printf '%s\n' "$HR3_LINE" > "$TMPROOT/hr_snapshot"
HR_DOWN3="$(NDT_OWNER=hr-test hr_drive cmd_down)"
check "  control: another checkout's copy is not warned about as ours" no "$(has "hand-run: still running" "$HR_DOWN3")"
check "  it is in the elsewhere column"                           yes "$(has "seen elsewhere (not this checkout): 1 process(es)" "$HR_DOWN3")"
# up: the warning is its own function, and the `up)` arm must call it before the plan runs.
printf '%s\n' "$HR1_LINE" > "$TMPROOT/hr_snapshot"
HR_UP="$(hr_drive 'hand_run_scan; hand_run_warn up')"
check "HR6 up: the same program is named"                         yes "$(has "hand-run: pid $HR1" "$HR_UP")"
check "  and it says it will act on the fabric being built"       yes "$(has "it will act on" "$HR_UP")"
check "  🔴 the up) arm of ndt calls it before the plan runs"     yes \
      "$(awk '/^    up\)$/ {f=1} f && /hand_run_scan/ {h=NR} f && /^        \$plan$/ {p=NR; exit} END {print (h && p && h < p) ? "yes" : "no"}' "$NDT")"
: > "$TMPROOT/hr_snapshot"
check "  control: nothing on the field -> up says nothing"        "RC=0" "$(hr_drive 'hand_run_scan; hand_run_warn up')"

# --- 12. `ndt status` names a hand-run program, and `--check` does not count it (C1-C5) -----
#
# [Co-developed with claude code -- Adam]
# Measured live (2026-11-22): `energy_saving_sdk.py --every 120` started by hand on a `basic` fabric.
# `ndt apps orphans` said NOT CLEAN over it while `ndt status` printed `apps  none running`. Decided
# 2026-11-23: status NAMES it and nothing else -- `--check` keeps its exit status and its problem
# lines, because `ndt apps orphans` is the verdict on this class. The same real python3 fixtures as
# above (HR1: this checkout's, HR3: another tree's) under the real cmd_status; only what describes
# THIS machine is stubbed (the shape of tests/shell/test_ndt_status_residue_row.sh).
echo "ndt status names a hand-run program, report-only (C1-C5)"
cat > "$TMPROOT/status_stubs.sh" <<'STUBEOF'
REPO="$ST_REPO"
HERE="$ST_REPO/tools/test_workflow"
CLAIM="$REPO/.test_run/lab.claim"; HANDOFF="$REPO/.test_run/lab.handoff"
MANIFEST="$REPO/manifest.json"
LAB_CONF="$ST_REPO/etc/ndtwin-lab.conf"
# [Co-developed with claude code -- Adam] The heartbeat row reads this file; on a machine where a heartbeat
# has run it is a real report whose age is printed in seconds, so two renders a second apart differ. A path in
# the fixture that does not exist gives the constant "no report" line on every machine.
HB_REPORT="$ST_REPO/run/ndtwin-lab/heartbeat.json"
APP_NAMES="te"
sudo() { return 0; }
claim_line() { echo none; }
git_lines() { :; }
in_flight() { :; }
foreign_claim() { :; }
sample_rate() { echo 256; }
rate_source() { echo fixture; }
bmv2_binary() { echo fixture-bmv2; }
stale_pipeline() { return 1; }
source_ahead_of_build() { return 1; }
bmv2_count() { echo 0; }
mn_count() { echo 0; }
fabric_host_count() { echo 0; }
ovs_bridge_count() { echo 0; }
ovs_daemon_running() { return 1; }
topo_session() { return 1; }
live_dataplane_kind() { echo ovs; }
lab_kernel_dir() { echo "$REPO"; }
port_open() { return 1; }
ndt_port_open() { return 1; }
ndt_port_listener_pids() { return 0; }
http_get_graph() { :; }
curl() { return 1; }
netem_count() { echo 0; }
ndt_sudo_report() { return 0; }
ndt_sudo_rows() { echo one-row; }
check_up_target() { UP_TARGET_PROBLEMS=(); return 0; }
lab_version_verdict() { echo "same fixture-sha fixture-sha"; }
measuring_declared() { :; }
app_ps_snapshot() { cat "$ST_REPO/st_snapshot" 2>/dev/null; return 0; }
app_probe() { APP_STATE=not-running; APP_LIVE_PIDS=(); [[ -n "${ST_APP_RUNNING:-}" && "$1" == "$ST_APP_RUNNING" ]] && APP_STATE=running
              [[ -n "${ST_APP_ORPHAN:-}" && "$1" == "$ST_APP_ORPHAN" ]] && { APP_STATE=pidfile-lost-but-alive; APP_LIVE_PIDS=(4242); }; return 0; }
STUBEOF
# st_page <args> -> the page (STDOUT only: a row printed to stderr is not on the page a pipe reads), then a
# trailing RC=<n>. ST_PRE is shell code run after the stubs.
st_page() {
    ST_REPO="$TMPROOT" ST_APP_RUNNING="${ST_APP_RUNNING:-}" ST_APP_ORPHAN="${ST_APP_ORPHAN:-}" bash -c "source '$NDT' >/dev/null 2>&1
source '$TMPROOT/status_stubs.sh'
${ST_PRE:-}
cmd_status ${1:-}
echo \"RC=\$?\"" 2>/dev/null
}
st_rc() { sed -n 's/^RC=//p' <<<"$1" | tail -1; }
st_problems() { sed -n '/^check: /,$p;/^  - /p' <<<"$1" | grep -v '^RC=' ; }
# st_row <label> <page> -- the page's row with that label, and its continuation lines (those with an empty label)
st_row() { awk -v l="$1" '$0 ~ "^  " l "( |$)" {p=1; print; next} p && /^                 [^ ]/ {print; next} {p=0}' <<<"$2"; }

printf '%s\n' "$HR1_LINE" > "$TMPROOT/st_snapshot"
ST1="$(st_page)"
ST1_APPS="$(st_row apps "$ST1")"
ST1_HR="$(st_row hand-run "$ST1")"
check "C1 a live hand-run program -> a hand-run row names its pid"  yes "$(has "pid $HR1  " "$ST1_HR")"
check "  the row names its argv (the script)"                     yes "$(has "$HR_REL" "$ST1_HR")"
check "  and says it is tracked by nothing and not stopped by ndt" yes "$(has "tracked by nothing; ndt does not stop it (kill $HR1)" "$ST1_HR")"
check "  and that it was started by hand from this checkout's examples/" yes "$(has "started by hand from this checkout's examples/" "$ST1_HR")"
check "  the apps row is not a bare 'none running'"              no  "$(has "none running" "$ST1_APPS")"
check "  it says none was started by ndt and points at the row"   yes "$(has "none started by ndt -- see the hand-run row(s) below" "$ST1_APPS")"
check "  one pid, exactly two lines"                              2 "$(wc -l <<<"$ST1_HR" | tr -d ' ')"
ST1B="$(ST_APP_RUNNING=te st_page)"
check "C1b an app ndt started AND a hand-run one: the apps row is exactly the app" "  apps           te" "$(sed -n '/^  apps /p' <<<"$ST1B")"
check "  and the hand-run row is still there"                    yes "$(has "pid $HR1  " "$(st_row hand-run "$ST1B")")"
# C1c: an app ndt started whose pidfile is gone (running, untracked) AND a hand-run one. The page must not
# say none was started by ndt: one was, and its untracked row names it.
ST1C="$(ST_APP_ORPHAN=te st_page)"
check "C1c an app ndt started with no pidfile AND a hand-run one: the apps row does not say none was started by ndt" no "$(has "none started by ndt" "$(st_row apps "$ST1C")")"
check "  the apps row is the base's own text"                    "  apps           none running" "$(sed -n '/^  apps /p' <<<"$ST1C")"
check "  the untracked row names the app"                         yes "$(has "te(4242)" "$(st_row untracked "$ST1C")")"
check "  and the hand-run row is still there"                    yes "$(has "pid $HR1  " "$(st_row hand-run "$ST1C")")"

# C2: --check -- the exit status and the problem lines are the same with and without the program.
ST2="$(st_page --check)"
: > "$TMPROOT/st_snapshot"
ST2_0="$(st_page --check)"
check "C2 --check names the hand-run row too"                     yes "$(has "pid $HR1  " "$(st_row hand-run "$ST2")")"
check "  premise: the same fixture state without the program has no hand-run row" no "$(has "hand-run" "$ST2_0")"
check "  🔴 --check ends with the same rc with and without it"     "$(st_rc "$ST2_0")" "$(st_rc "$ST2")"
check "  🔴 and with the same problem lines"                       "$(st_problems "$ST2_0")" "$(st_problems "$ST2")"
check "  nothing in the problem lines mentions it"                no  "$(has "$HR1" "$(st_problems "$ST2")")"

# C3: no hand-run program -> the scan ran, and it added no byte to the page.
: > "$TMPROOT/st_snapshot"
ST3="$(st_page)"
ST3_OFF="$(ST_PRE='hand_run_scan() { HAND_RUN=(); }' st_page)"
rm -f "$TMPROOT/st_scan_ran"
ST_PRE='eval "$(declare -f hand_run_scan | sed "1s/.*/hand_run_scan_real ()/")"; hand_run_scan() { : > "$ST_REPO/st_scan_ran"; hand_run_scan_real; }' st_page >/dev/null
check "C3 plain status runs the hand-run scan"                    yes "$([[ -e "$TMPROOT/st_scan_ran" ]] && echo yes || echo no)"
check "  with no hand-run program the apps row reads none running" yes "$(has "none running" "$(st_row apps "$ST3")")"
check "  and the page has no hand-run row"                        no  "$(has "hand-run" "$ST3")"
check "  the apps row is exactly that, with no byte after it"      "  apps           none running" "$(sed -n '/^  apps /p' <<<"$ST3")"
check "  and the next line is the blank that ends the block"      "" "$(awk '/^  apps /{getline; print; exit}' <<<"$ST3")"
check "  🔴 and it is byte-identical to the page with the scan switched off" "$ST3_OFF" "$ST3"
ST3C="$(printf '%s\n%s\n' "$HR2_LINE" "$HR2C_LINE" > "$TMPROOT/st_snapshot"; st_page)"
check "  nor do processes that are not candidates change a byte"   "$ST3_OFF" "$ST3C"

# C4: another checkout's copy goes to the elsewhere row and gets no hand-run row.
printf '%s\n' "$HR3_LINE" > "$TMPROOT/st_snapshot"
ST4="$(st_page)"
check "C4 another checkout's copy -> an elsewhere row naming it"  yes "$(has "hand-run($HR3) -- another checkout's; not counted, not stopped" "$(st_row elsewhere "$ST4")")"
check "  no hand-run row"                                         no  "$(has "pid $HR3" "$(st_row hand-run "$ST4")")"
check "  and the apps row still reads none running"               yes "$(has "none running" "$(st_row apps "$ST4")")"
printf '%s\n%s\n' "$HR1_LINE" "$HR3_LINE" > "$TMPROOT/st_snapshot"
ST4B="$(st_page)"
check "  ours and theirs together: ours has the row"              yes "$(has "pid $HR1  " "$(st_row hand-run "$ST4B")")"
check "  theirs is only in elsewhere"                             yes "$(has "($HR3)" "$(st_row elsewhere "$ST4B")")"
check "  and not in a hand-run row"                               no  "$(has "pid $HR3" "$(st_row hand-run "$ST4B")")"

# C5: a pid whose owner could not be established is named, says so, and is still no problem.
printf '%s\n' "$HR1_LINE" > "$TMPROOT/st_snapshot"
ST5="$(ST_PRE="$blind_both" st_page --check)"
: > "$TMPROOT/st_snapshot"
check "C5 owner not established -> the row says so"               yes "$(has "who owns it could not be established" "$(st_row hand-run "$ST5")")"
check "  and --check still has the same rc and problem lines"     "$(st_rc "$ST2_0")|$(st_problems "$ST2_0")" "$(st_rc "$ST5")|$(st_problems "$ST5")"
: > "$TMPROOT/st_snapshot"

# --- 13. a process that ends during the scan is not a running app (E1-E9) ------------------
#
# [Co-developed with claude code -- Adam]
# Found by reading the code, not seen on a live fabric. The scan first decides that a pid is an app
# and then asks whose it is. A process that ended between the two has no cwd and no files to read,
# which is also how a live process of another user looks, so it was counted as a running app nobody
# tracks. A pid that is gone or a zombie by then is no process: not counted, not listed as another
# checkout's, no "could not be established". A pid that went to another program is not the app.
#
# 🔴 THE OTHER HALF IS THE CONTROLS. "Cannot look inside it" must still be counted whenever the
# process is alive, so every reading that drops a process here has a live one beside it that has to
# stay: both channels unreadable, the state unreadable, a first thread that ended while others run,
# a listener without the app's signature, a start time that cannot be read.
#
# 🔴 NOTHING HERE WAITS FOR A RACE. A process that has to end during the scan is a child of THIS
# shell, ended and reaped from inside the function the scan calls at that point (e_end_in), so it is
# gone when that function goes on; apps_orphans then runs in this shell, not in a $( ), because only
# a process's own parent can reap it. The zombie is a child whose parent waits for its end without
# collecting it (WNOWAIT). A number that went to another program is a live process with another
# argv, handed over by the first stage of the scan as if it had been the app a moment ago.
echo "a process that ends during the scan (E1-E9)"

E_NONE='rc=0 counted=no elsewhere=no unattributed=no'
E_OURS='rc=1 counted=yes elsewhere=no unattributed=no'
E_BLIND='rc=1 counted=yes elsewhere=no unattributed=yes'
e_state() {   # <rc> <output of apps_orphans> -> the four facts on one line
    printf 'rc=%s counted=%s elsewhere=%s unattributed=%s' "$1" \
           "$(has "running with nothing tracking them" "$2")" "$(has "seen elsewhere" "$2")" \
           "$(has "could NOT be established" "$2")"
}
E_STATE=""
e_orphans() {   # apps_orphans in THIS shell -> E_STATE
    local rc
    apps_orphans > "$HR_FIFODIR/e.out" 2>&1; rc=$?
    E_STATE="$(e_state "$rc" "$(cat "$HR_FIFODIR/e.out")")"
}
e_child() {   # <extra shell> <pid> <args> -> the state in a child shell whose process list is that one line
    local o
    o="$(in_ndt "$1" "app_ps_snapshot() { printf '%s %s\n' $2 '$3'; }
apps_orphans; echo \"ORPHANS_RC=\$?\"")"
    e_state "$(sed -n 's/^ORPHANS_RC=//p' <<<"$o")" "$o"
}
# e_end_in <function> <pid> -- from now on that function of ndt first ends <pid> and reaps it, then does
# its own work. e_restore <function> puts the original back, after either of the two.
e_end_in() {
    eval "$(declare -f "$1" | sed "1s/.*/${1}_real ()/")"
    eval "$1() { kill -KILL $2 2>/dev/null; wait $2 2>/dev/null; ${1}_real \"\$@\"; }"
}
# e_end_after <function> <pid> -- the same, but the function does its work on the live process first, and
# <pid> has ended when its answer comes back.
e_end_after() {
    eval "$(declare -f "$1" | sed "1s/.*/${1}_real ()/")"
    eval "$1() { local e_rc; ${1}_real \"\$@\"; e_rc=\$?; kill -KILL $2 2>/dev/null; wait $2 2>/dev/null; return \$e_rc; }"
}
e_restore() { eval "$(declare -f "${1}_real" | sed "1s/.*/$1 ()/")"; unset -f "${1}_real"; }
e_there() { yn test -d "/proc/$1"; }

E_TE="/nonexistent/NDT-TEST-FIXTURE-ENDS/$TE_SIG"
E_TE_ARGS="python3 -c x $E_TE"
HR_ARGS="python3 -c x $HR_REL"
rm -f "${PIDDIR:?}"/*.pid "${PIDDIR:?}"/*.pgid

# E1: gone before the first read of its owner.
spawn_hr "$TMPROOT" python3 "$E_TE"; E1="$HR_PID"
SNAPSHOT_LINES="$(fix_line "$E1" "$E_TE_ARGS")"
e_orphans
check "E1 control: the app is alive -> counted"                   "$E_OURS" "$E_STATE"
e_end_in proc_checkout "$E1"; e_orphans; e_restore proc_checkout
check "🔴 E1 the app is gone when its owner is asked -> no process" "$E_NONE" "$E_STATE"
check "  premise: the scan did reach that question"               no "$(e_there "$E1")"

# E2: there at the first read of its owner, gone at the next ones.
spawn_hr "$TMPROOT" python3 "$E_TE"; E2="$HR_PID"
SNAPSHOT_LINES="$(fix_line "$E2" "$E_TE_ARGS")"
e_end_in proc_registered_here "$E2"; e_orphans; e_restore proc_registered_here
check "🔴 E2 the app ends while its owner is looked up -> no process" "$E_NONE" "$E_STATE"
check "  premise: the scan did reach that lookup"                 no "$(e_there "$E2")"
SNAPSHOT_LINES=""

# E3: a zombie.
E_ZCODE='import os, sys, time
pid = os.fork()
if pid == 0:
    os._exit(0)
os.waitid(os.P_PID, pid, os.WEXITED | os.WNOWAIT)
open(sys.argv[3], "w").write("%d\n" % pid)
open(sys.argv[1], "w").write("up\n")
time.sleep(float(sys.argv[2]))'
HR_CODE_PLAIN="$HR_CODE"; HR_CODE="$E_ZCODE"
spawn_hr "$TMPROOT" python3 "$HR_FIFODIR/zombie.pid"
HR_CODE="$HR_CODE_PLAIN"
E_Z="$(cat "$HR_FIFODIR/zombie.pid" 2>/dev/null)"
check "E3 premise: the fixture's child is a zombie"               Z   "$(proc_stat_rest "$E_Z" | cut -c1)"
check "  premise: the first stage of the scan lets it through"    yes "$(yn pid_is_app "$E_Z" te)"
check "🔴 E3 a zombie -> no process, here or elsewhere"           "$E_NONE" "$(e_child "" "$E_Z" "$E_TE_ARGS")"
check "🔴 E3 a zombie that cannot be looked inside -> no process" "$E_NONE" "$(e_child "$blind_both" "$E_Z" "$E_TE_ARGS")"
# A process can also end after its directory was read: whose it was is then answered, and it is still
# no process. Nothing in the two answers below says "could not tell".
check "🔴 E3 a zombie whose directory was read as another tree's -> not listed elsewhere" "$E_NONE" \
      "$(e_child "proc_cwd_link() { echo '$HR_OTHER'; }" "$E_Z" "$E_TE_ARGS")"
check "🔴 E3 a zombie whose directory was read as this checkout's -> not counted" "$E_NONE" \
      "$(e_child "proc_cwd_link() { echo '$TMPROOT'; }" "$E_Z" "$E_TE_ARGS")"

# E4: the number went to another program after the first stage of the scan.
spawn_hr "$TMPROOT" python3 NDT-TEST-FIXTURE-STRANGER;  E_S="$HR_PID"
spawn_hr "$HR_OTHER" python3 NDT-TEST-FIXTURE-STRANGER; E_S2="$HR_PID"
check "E4 premise: the other program is alive and is not te"      "yes no" "$(e_there "$E_S") $(yn pid_is_app "$E_S" te)"
check "  premise: and it is this checkout's"                      0 "$(proc_checkout "$E_S" >/dev/null; echo $?)"
check "🔴 E4 the number went to another program of this checkout -> not the app" "$E_NONE" \
      "$(e_child "app_scan_pids() { echo $E_S; }" "$E_S" x)"
check "🔴 E4 to a program that cannot be looked inside -> not the app" "$E_NONE" \
      "$(e_child "$blind_both
app_scan_pids() { echo $E_S; }" "$E_S" x)"
check "🔴 E4 to a program of another tree -> not listed as that tree's app" "$E_NONE" \
      "$(e_child "app_scan_pids() { echo $E_S2; }" "$E_S2" x)"

# E5: the controls. A live app is counted however little of it can be read.
e_stat() {   # <state> <threads> -- /proc/<pid>/stat from the state field on, as proc_stat_rest gives it
    printf "proc_stat_rest() { echo '%s 1 1 1 0 -1 0 0 0 0 0 0 0 0 0 20 0 %s 0 5000 0 0'; }" "$1" "$2"
}
spawn_hr "$TMPROOT" python3 "$E_TE"; E_A="$HR_PID"
check "🔴 E5 control: alive, cwd and fds unreadable -> counted, owner not established" "$E_BLIND" \
      "$(e_child "$blind_both" "$E_A" "$E_TE_ARGS")"
check "🔴 E5 control: alive, and its state cannot be read either -> still counted" "$E_BLIND" \
      "$(e_child "$blind_both
proc_stat_rest() { return 1; }" "$E_A" "$E_TE_ARGS")"
check "🔴 E5 control: its first thread ended, two more run -> still counted" "$E_BLIND" \
      "$(e_child "$blind_both
$(e_stat Z 3)" "$E_A" "$E_TE_ARGS")"
check "  the same reading with one thread is a zombie -> no process" "$E_NONE" \
      "$(e_child "$blind_both
$(e_stat Z 1)" "$E_A" "$E_TE_ARGS")"

# E6: a pid found by the port it listens on (app_survivors). "<survivors> <elsewhere> [<not established>]"
e_port() {   # <extra shell> <shell code that sets P>; the last line only, below any word of bash's on a child it lost
    in_ndt "$1" "$2
app_port_pids() { echo \$P; }
app_survivors te
echo \"\${#APP_SURVIVORS[@]} \${#APP_ELSEWHERE[@]} [\$APP_ATTRIB_BLIND]\"" | tail -1
}
check "🔴 E6 a listener that is gone -> no survivor"              "0 0 []" "$(e_port "" 'true & P=$!; wait $P')"
check "🔴 E6 a listener that ends while its owner is looked up -> no survivor" "0 0 []" \
      "$(e_port 'proc_registered_here() { kill -KILL $P; wait $P 2>/dev/null; return 1; }' \
                "sleep $HR_TTL >/dev/null 2>&1 </dev/null & P=\$!")"
check "🔴 E6 a listener that is a zombie -> no survivor, here or elsewhere" "0 0 []" "$(e_port "" "P=$E_Z")"
check "🔴 E6 control: a live listener without te's signature -> a survivor" "1 0 []" "$(e_port "" "P=$E_S")"
check "🔴 E6 control: and one that cannot be looked inside -> a survivor, and it says so" yes \
      "$(has "1 0 [te pid $E_S: cannot read /proc/$E_S/cwd" "$(e_port "$blind_both" "P=$E_S")")"

# E7: a program run by hand, gone before it is counted: this checkout's own, whose script path has
# already said whose it is, and another tree's, whose owner has to be asked.
spawn_hr "$TMPROOT" python3 "$HR_REL"; E7="$HR_PID"
SNAPSHOT_LINES="$(fix_line "$E7" "$HR_ARGS")"
e_orphans
check "E7 control: the hand-run program is alive -> counted"      "$E_OURS" "$E_STATE"
e_end_in path_under_this_checkout "$E7"; e_orphans; e_restore path_under_this_checkout
check "🔴 E7 this checkout's hand-run program ends while it is looked at -> no process" "$E_NONE" "$E_STATE"
check "  premise: the scan did look at its path"                  no "$(e_there "$E7")"
spawn_hr "$HR_OTHER" python3 "$HR_REL"; E7B="$HR_PID"
SNAPSHOT_LINES="$(fix_line "$E7B" "$HR_ARGS")"
e_end_in proc_checkout "$E7B"; e_orphans; e_restore proc_checkout
check "🔴 E7 another tree's is gone when its owner is asked -> no process" "$E_NONE" "$E_STATE"
check "  premise: the scan did ask for its owner"                 no "$(e_there "$E7B")"
# And one that ends when the answer "another tree's" has already been given.
spawn_hr "$HR_OTHER" python3 "$HR_REL"; E7C="$HR_PID"
SNAPSHOT_LINES="$(fix_line "$E7C" "$HR_ARGS")"
e_end_after proc_checkout "$E7C"; e_orphans; e_restore proc_checkout
check "🔴 E7 another tree's ends after its owner was answered -> not listed elsewhere" "$E_NONE" "$E_STATE"
check "  premise: the scan did get that answer"                   no "$(e_there "$E7C")"
SNAPSHOT_LINES=""

# E8: a program run by hand that is a zombie by then, or whose number went to another process. A
# number that went to another process is a start time that differs between the two readings.
spawn_hr "$TMPROOT" python3 "$HR_REL"; E8="$HR_PID"
check "E8 control: the hand-run program, nothing replaced -> counted" "$E_OURS" "$(e_child "" "$E8" "$HR_ARGS")"
check "🔴 E8 a hand-run program that is a zombie by then -> no process" "$E_NONE" \
      "$(e_child "$(e_stat Z 1)" "$E8" "$HR_ARGS")"
: > "$HR_FIFODIR/ticks"
check "🔴 E8 its number went to another process -> not counted"   "$E_NONE" \
      "$(e_child "proc_start_ticks() { echo x >> '$HR_FIFODIR/ticks'; wc -l < '$HR_FIFODIR/ticks'; }" "$E8" "$HR_ARGS")"
check "  premise: the start time was read twice"                  2 "$(wc -l < "$HR_FIFODIR/ticks" | tr -d ' ')"
# The first reading has to come before the command line: here the number changes hands at the very read
# of the command line, so two readings that both come later agree with each other and see nothing.
e_at_cmdline="mapfile() { builtin mapfile \"\$@\"; : > '$HR_FIFODIR/changed'; }"
rm -f "$HR_FIFODIR/changed"
check "E8 control: the command line is read through the stand-in -> counted" "$E_OURS" \
      "$(e_child "$e_at_cmdline" "$E8" "$HR_ARGS")"
rm -f "$HR_FIFODIR/changed"
check "🔴 E8 its number went to another process as its command line was read -> not counted" "$E_NONE" \
      "$(e_child "$e_at_cmdline
proc_start_ticks() { if [[ -e '$HR_FIFODIR/changed' ]]; then echo 200; else echo 100; fi; }" "$E8" "$HR_ARGS")"

# E9: its controls. (Alive with cwd and fds unreadable is HR7.)
check "🔴 E9 control: a start time that cannot be read -> still counted" "$E_OURS" \
      "$(e_child "proc_start_ticks() { return 1; }" "$E8" "$HR_ARGS")"
check "🔴 E9 control: its first thread ended, two more run -> still counted" "$E_OURS" \
      "$(e_child "$(e_stat Z 3)" "$E8" "$HR_ARGS")"
check "  premise: the live fixtures were alive to the end of the section" "yes yes yes yes" \
      "$(hr_alive "$E_S") $(hr_alive "$E_S2") $(hr_alive "$E_A") $(hr_alive "$E8")"

check "no hand-run fixture survives this section"                  0 "$(reap_hr)"

# [Co-developed with claude code -- Adam] The energy example's README, which tells users to start
# its app by hand, names the row C1 asserts above. Read flattened, because the README wraps.
# Taken from this file's own directory, not from HERE: sourcing ndt replaced HERE with the directory of the ndt under test.
EX_README="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../examples/p4_energy_saving/README.md"
check "the energy example's README exists and is readable" yes "$(yn test -r "$EX_README")"
EX_README_FLAT="$(tr -s ' \n' '  ' < "$EX_README")"
check "the energy example's README says 'ndt status' lists it in a hand-run row" yes \
      "$(has '`ndt status` lists it in a `hand-run` row' "$EX_README_FLAT")"
SNAPSHOT_LINES=""
rm -f "${PIDDIR:?}"/*.pid

# --- 9. this suite does not become the thing it tests ------------------------------
#
# Asserted rather than left to the EXIT trap, because the trap's own failure is silent: the
# first version of it tracked pids in an array assigned inside a command substitution, so it
# reaped nothing and every run leaked three TE-shaped processes onto the machine.
echo "the suite reaps its own fixtures"
check "no fixture survives this run"              0 "$(reap_fixtures)"
check "nor does a stand-in with real arguments"   0 "$(reap_args)"

# [Co-developed with claude code -- Adam] the stub's closing check (lib_probe_stub.sh)
check "🔴 every sudo went to this suite's stub and was an allow-listed read-only probe" "" "$(probe_stub_outside 2>&1 | sort | uniq -c | sed 's/^ *//' | paste -sd';' -)"
echo
if (( FAIL > 0 )); then
    echo "Ran $((PASS + FAIL)) checks, $FAIL failed"
    exit 1
fi
echo "Ran $((PASS + FAIL)) checks, all passed"
