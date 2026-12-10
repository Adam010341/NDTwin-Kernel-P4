#!/usr/bin/env bash
#
# Tests for G-6: `ndt apps` liveness -- start must prove the app is there, stop must not claim
# to have stopped something that was never running.
#
# [Co-developed with claude code -- Adam]
#
# What went wrong, measured live 2026-09-02:
#
#   * `ndt apps stop` on apps that were NOT running answered rc 0. For nsr/viz/te the words were
#     honest ("te not running") and only the exit code lied; for energy/sim both lied ("ok sim
#     stopped").
#   * on the start side -- `ok sim started (tmux: sim)` was printed by a check that "cannot tell":
#     `<name>-start` is `tmux new-session -d ...; echo`, so its rc says a session was created, not
#     that the program in it survived the second after.
#   * in a teardown, APPS_STOP_ALL_RC=0 for a teardown in which two of five apps had never been
#     started. A driver script reading that code cannot tell it from five-of-five.
#
# So the properties under test are:
#     1. a lab session is not a running program, and a running program is not a lab session --
#        each is checked against the other before a state is named;
#     2. `start` returns non-zero when the app is not there afterwards, whatever the lab said;
#     3. `stop` distinguishes "was running, now stopped" (0) from "there was nothing" (2) from
#        "could not stop it" (1), in the exit code and not only in the prose.
#
# Every check below that asserts NOTHING is running is paired with one that puts a real process
# on the machine and demands it be found, so a suite that silently stopped exercising the scan
# could not stay green.
#
# How the fixtures are safe on a shared machine (same construction as
# tests/shell/test_ndt_app_orphans.sh, which this suite deliberately mirrors):
#
#   * a fixture is `( exec -a "<fake argv0>" sleep N )&` -- the pid really is the process wearing
#     that command line, so /proc is a real witness and nothing about identity is stubbed;
#   * the argv0 is an unmistakable /nonexistent/NDT-TEST-FIXTURE/... path, so a leaked fixture
#     cannot be mistaken for a real app by a human or by `ndt status`;
#   * app_ps_snapshot is replaced everywhere a check could SIGNAL something, so the candidate
#     list is bounded to this test's own fixtures; the verdict on each candidate is still /proc;
#   * `sudo` and `lab_session` are replaced by shell functions, so this suite never reaches the real
#     ndtwin-lab, never asks for root, and cannot disturb a running lab. A lab claim held by another
#     session is the reason that is not negotiable here.
#
# Run:  bash tests/shell/test_ndt_apps_liveness.sh
# Env:  NDT_UNDER_TEST=<path>   (a mutation gate points this at a copy, so the gate never has
#                                to write tools/test_workflow/ndt -- same convention as
#                                tests/shell/test_apps_stop_kills_the_group.sh:49. Unset, this
#                                is the working tree's ndt exactly as before.)
set -uo pipefail

export NO_COLOR=1
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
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

# shellcheck source=/dev/null
source "$NDT" || { echo "  FAILED   could not source $NDT"; echo "Ran 1 checks, 1 failed"; exit 1; }

# [Co-developed with claude code -- Adam] The reaper cleanup_fixtures() uses is shared with
# test_ndt_helper_apps_window.sh, and so are its checks (reap_own_children_selftest, section 8).
# Sourced after ndt, so that a function of ndt's can never shadow one of the lib's. (The line does
# not use HERE, so it does not matter that ndt rebinds it.)
source "${REAP_OWN_CHILDREN_LIB_UNDER_TEST:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib_reap_own_children.sh}" \
    || { echo "  FAILED   no tests/shell/lib_reap_own_children.sh beside this suite"; echo "Ran 1 checks, 1 failed"; exit 1; }
[[ -z "${REAP_OWN_CHILDREN_LIB_UNDER_TEST:-}" ]] \
    || echo "  note     REAP_OWN_CHILDREN_LIB_UNDER_TEST is set: this run uses $REAP_OWN_CHILDREN_LIB_UNDER_TEST, not the lib beside the suite" >&2

TMPROOT="$(mktemp -d /tmp/ndt-apps-liveness-XXXXXX)"
REPO="$TMPROOT"
PIDDIR="$TMPROOT/.test_run/pids"
mkdir -p "$PIDDIR" "$TMPROOT/.test_run/logs"

FIXTURE_TTL=120
FIXTURE_REG="$TMPROOT/fixtures"
: > "$FIXTURE_REG"

reap_fixtures() {
    local pid left=0
    while read -r pid; do
        [[ "$pid" =~ ^[0-9]+$ ]] || continue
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
    # Section 6 spawns through app_spawn itself, so its fixtures are not `sleep` processes and
    # reap_fixtures cannot see them. Guarded by declare -F because the trap is armed here, long
    # before that section defines the reaper.
    declare -F reap_spawned >/dev/null && reap_spawned >/dev/null
    # And whatever app_spawn had started but not yet handed back (see reap_own_children).
    reap_own_children
    [[ -n "${TMPROOT:-}" && "$TMPROOT" == /tmp/ndt-apps-liveness-* ]] && rm -rf "$TMPROOT"
    return 0
}
# [Co-developed with claude code -- Adam] A signal ENDS the run (2026-10-01), as in
# test_ndt_app_orphans.sh. The handler used to clean up and return, so on INT or TERM the suite
# went on running with its fixtures reaped and its temp tree deleted. The EXIT trap does the cleaning on
# the way out; INT and TERM only end the run, 128+signal.
trap cleanup_fixtures EXIT
# [Co-developed with claude code -- Adam] INT kills the shell with INT again rather than exiting
# 130 (2026-10-03), as in test_ndt_app_orphans.sh: the status is still 130, and a script that
# called this one stops too.
trap 'trap - INT; kill -INT $$' INT
trap 'exit 143' TERM

# spawn_fixture <argv0> [cwd] -- a process wearing that command line; its pid is left in
# FIXTURE_PID.
#
# [Co-developed with claude code -- Adam]
# 🔴 C10-8 (2026-09-12): the cwd defaults to $TMPROOT, which is this suite's $REPO, and that is
# load-bearing rather than tidy. `ndt` now asks whether a scanned pid belongs to THIS checkout
# before it may be counted or signalled (proc_checkout), and a fixture inherits the cwd of the
# tree this suite was launched from -- which is another checkout as far as $REPO is concerned.
#
# [Co-developed with claude code -- Adam]
# 🔴 CALLED AS A PLAIN COMMAND, NEVER AS X="$(spawn_fixture ...)" (2026-09-28). Inside a command
# substitution the `exit 1` below left only that subshell: measured on 3368412d by
# tests/shell/mutate_fixture_spawn_helpers.sh, this suite then printed 23 FAILED lines under "Ran 51
# checks, 17 failed". The premise is a check THIS shell counts, on success too, and a failure ends
# the run with its summary. The poll waits up to FIXTURE_ARGV_WAIT seconds: a slow exec on a loaded
# machine is not a defect in `ndt`.
FIXTURE_ARGV_WAIT=30
FIXTURE_PID=""
spawn_fixture() {
    # [Co-developed with claude code -- Adam] In this shell or not at all (2026-10-01): see
    # test_ndt_app_orphans.sh's spawn_fixture. A call from a subshell ends the run, loudly.
    [[ $BASHPID == "$$" ]] || { echo "  FAILED   ${FUNCNAME[0]} called outside this suite's own shell (BASHPID $BASHPID, suite $$): ending the run" >&2; kill -TERM "$$"; exit 1; }
    local want="$1" dir="${2:-$TMPROOT}" pid deadline
    local -a argv=()
    FIXTURE_PID=""
    # From a command substitution of its own, so the fixture is never a job of this shell; the
    # redirections keep it off that substitution's pipe, which it would otherwise hold open. The
    # pid is registered inside the substitution, so a signal sent to this shell finds it in the
    # register; a group-wide one (Ctrl-C) still has a window (2026-10-01; test_ndt_app_orphans.sh's
    # spawn_fixture says both).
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

# kill_fixture <pid> -- stop one fixture and wait for /proc to agree it is gone.
kill_fixture() {
    local pid="$1" i
    [[ "$(cat "/proc/$pid/comm" 2>/dev/null)" == sleep ]] || return 0
    kill -KILL "$pid" 2>/dev/null
    for i in 1 2 3 4 5 6 7 8 9 10; do
        [[ -e "/proc/$pid" ]] || return 0
        sleep 0.1
    done
    return 0
}

# --- the lab, replaced ---------------------------------------------------------------
#
# LAB_SESSIONS is the set of tmux sessions the fake lab believes it has. LAB_PANE_PID maps a
# session to the fixture that is "running in its pane", so that `<name>-stop` can behave the way
# tmux does -- killing the session takes the pane's process with it -- while a fixture that the
# lab does not own survives, which is the case the code has to notice.
LAB_SESSIONS=""
LAB_START_RC=0
declare -A LAB_PANE_PID=()
declare -A LAB_START_SPAWNS=()

# The call log is a FILE, not a variable, for the same reason the fixture register is: every
# check below runs app_start/app_stop inside `$( )`, so an assignment made by the stub happens
# in a subshell and the parent sees nothing. An earlier draft asserted on a variable here and
# the assertion was vacuously false -- it would have stayed false however the code behaved.
SUDO_LOG="$TMPROOT/sudo_calls"
: > "$SUDO_LOG"
sudo_calls() { tr '\n' ' ' < "$SUDO_LOG"; }

lab_session() { [[ " $LAB_SESSIONS " == *" $1 "* ]]; }

sudo() {
    local a sub="" seen_lab=0
    for a in "$@"; do
        [[ "$a" == -* ]] && continue
        if (( seen_lab == 0 )); then seen_lab=1; continue; fi   # the $LAB path
        sub="$a"; break
    done
    echo "$sub" >> "$SUDO_LOG"
    case "$sub" in
        *-start)
            (( LAB_START_RC != 0 )) && return "$LAB_START_RC"
            LAB_SESSIONS+=" ${sub%-start}"
            # A start that actually works puts a process on the machine. Modelled explicitly so
            # that "the app came up" and "the lab said ok" are separately controllable -- which
            # is the entire distinction under test.
            local n="${sub%-start}"
            [[ -n "${LAB_START_SPAWNS[$n]:-}" ]] && SNAPSHOT_LINES="${LAB_START_SPAWNS[$n]}" ;;
        *-stop)
            local n="${sub%-stop}"
            LAB_SESSIONS="${LAB_SESSIONS/ $n/}"
            if [[ -n "${LAB_PANE_PID[$n]:-}" ]]; then
                kill_fixture "${LAB_PANE_PID[$n]}"
                unset 'LAB_PANE_PID[$n]'
            fi ;;
    esac
    return 0
}

# --- the machine ---------------------------------------------------------------------
# app_ps_snapshot is left ALONE until group 1 has used the real one: a scan that is stubbed from
# the first line can only ever prove that the stub works.
SNAPSHOT_LINES=""
fix_line() { printf '%s %s' "$1" "$2"; }

SIM_ARGV="/nonexistent/NDT-TEST-FIXTURE/simulation_platform_manager"
ENERGY_ARGV="/nonexistent/NDT-TEST-FIXTURE/energy_saving_app"
TE_ARGV="python3 /nonexistent/NDT-TEST-FIXTURE/Traffic-engineering-App.py"

# --- 1. identity: the two lab apps now have one --------------------------------------
#
# Paired with a real-ps read so that "the scan found nothing" can never pass by accident.
echo "identity (energy and sim are recognisable at all)"

spawn_fixture "$SIM_ARGV"; SIMFIX="$FIXTURE_PID"
spawn_fixture "$ENERGY_ARGV"; ENFIX="$FIXTURE_PID"

check "sim has a signature"                       yes "$(yn pid_is_app "$SIMFIX" sim)"
check "energy has a signature"                    yes "$(yn pid_is_app "$ENFIX" energy)"
check "sim is not energy"                         no  "$(yn pid_is_app "$SIMFIX" energy)"
check "real ps finds the live sim fixture"        yes "$(has "$SIMFIX" $'\n'"$(app_scan_pids sim)"$'\n')"
check "real ps does not report this shell"        no  "$(has "$$" $'\n'"$(app_scan_pids sim)"$'\n')"

# From here on the candidate list is bounded to this suite's own fixtures. The verdict on each
# candidate is still the real /proc.
app_ps_snapshot() { printf '%s\n' "$SNAPSHOT_LINES"; }

# --- 2. two witnesses, and each catches what the other misses -------------------------
echo "state (a session is not a program; a program is not a session)"

SNAPSHOT_LINES="$(fix_line "$SIMFIX" "$SIM_ARGV")"
LAB_SESSIONS="sim"
app_probe sim
check "session up + process alive  -> running"    running "$APP_STATE"
check "  and it names the pid"                    yes "$(has "$SIMFIX" " ${APP_LIVE_PIDS[*]} ")"

# The C26 shape: tmux made a session, the program died inside it.
SNAPSHOT_LINES=""
LAB_SESSIONS="sim"
app_probe sim
check "session up + NO process     -> not-running" not-running "$APP_STATE"
check "  and the reason is recorded"              1 "$APP_SESSION_WITHOUT_PROCESS"

# Started by hand, outside the lab socket: the hazard is that energy powers switches down.
SNAPSHOT_LINES="$(fix_line "$ENFIX" "$ENERGY_ARGV")"
LAB_SESSIONS=""
app_probe energy
check "no session + process alive  -> orphan"     pidfile-lost-but-alive "$APP_STATE"

SNAPSHOT_LINES=""
LAB_SESSIONS=""
app_probe energy
check "no session + no process     -> not-running" not-running "$APP_STATE"
check "  with no false reason attached"           0 "$APP_SESSION_WITHOUT_PROCESS"

# --- 3. start must prove it, not report the request ----------------------------------
echo "start (the rc of 'tmux new-session; echo' is not evidence)"

# The lab accepts the request and creates a session; nothing ever appears in it. This is exactly
# what C26 recorded as 'ok sim started'.
SNAPSHOT_LINES=""
LAB_SESSIONS=""
LAB_START_RC=0
out="$(app_start sim 2>&1)"; rc=$?
check "start of an app that never came up -> rc 1" 1 "$rc"
check "  does NOT say ok ... started"             no  "$(has "sim started" "$out")"
check "  says it did not start"                   yes "$(has "sim did not start" "$out")"
check "  names the empty session as the reason"   yes "$(has "nothing running in it" "$out")"
check "  and points at the app's own output"      yes "$(has "sim-out" "$out")"

# The happy path still has to work: the lab starts it AND a process appears.
SNAPSHOT_LINES=""
LAB_SESSIONS=""
LAB_START_SPAWNS[sim]="$(fix_line "$SIMFIX" "$SIM_ARGV")"
: > "$SUDO_LOG"
out="$(app_start sim 2>&1)"; rc=$?
check "start of an app that does come up -> rc 0" 0 "$rc"
check "  says it started"                         yes "$(has "sim started" "$out")"
check "  names the pid it verified"               yes "$(has "$SIMFIX" "$out")"
check "  and it asked the lab to start it"        yes "$(has "sim-start" " $(sudo_calls) ")"
unset 'LAB_START_SPAWNS[sim]'
SNAPSHOT_LINES=""

# A refusal from the lab is still a refusal.
SNAPSHOT_LINES=""
LAB_SESSIONS=""
LAB_START_RC=3
out="$(app_start energy 2>&1)"; rc=$?
check "lab refuses the request -> rc 1"           1 "$rc"
check "  and the rc is reported"                  yes "$(has "rc 3" "$out")"
LAB_START_RC=0

# --- 4. stop must not claim to have stopped nothing ----------------------------------
echo "stop (the D1 shape: rc 0 for apps that were never started)"

SNAPSHOT_LINES=""
LAB_SESSIONS=""
out="$(app_stop sim 2>&1)"; rc=$?
check "stop of a never-started lab app -> rc 2"   2 "$rc"
check "  does NOT say ok sim stopped"             no  "$(has "sim stopped" "$out")"
check "  says it is not running"                  yes "$(has "sim not running" "$out")"

# nsr/viz/te: the words were already honest here, the exit code was not.
rm -f "$PIDDIR"/app_*.pid
SNAPSHOT_LINES=""
out="$(app_stop te 2>&1)"; rc=$?
check "stop of a never-started pidfile app -> rc 2" 2 "$rc"
check "  still says not running"                  yes "$(has "te not running" "$out")"

# Really running, really stopped: rc 0 is reserved for this.
spawn_fixture "$TE_ARGV"; TEFIX="$FIXTURE_PID"
SNAPSHOT_LINES="$(fix_line "$TEFIX" "$TE_ARGV")"
echo "$TEFIX" > "$PIDDIR/app_te.pid"
out="$(app_stop te 2>&1)"; rc=$?
check "stop of a running app -> rc 0"             0 "$rc"
check "  says it stopped it"                      yes "$(has "te stopped" "$out")"

# An empty session left behind is cleared, and saying so is the point: the next start would
# otherwise be refused by ndtwin-lab with "session already running".
SNAPSHOT_LINES=""
LAB_SESSIONS="energy"
: > "$SUDO_LOG"
out="$(app_stop energy 2>&1)"; rc=$?
check "stop with an empty session -> rc 2"        2 "$rc"
check "  says the session was still there"        yes "$(has "still there with nothing in it" "$out")"
check "  and clears it"                           yes "$(has "energy-stop" " $(sudo_calls) ")"

# A lab app the lab cannot reach: `energy-stop` kills a SESSION, and this one is not in a
# session. Reporting success here is the failure this whole area exists to stop.
spawn_fixture "$ENERGY_ARGV"; ENFIX2="$FIXTURE_PID"
SNAPSHOT_LINES="$(fix_line "$ENFIX2" "$ENERGY_ARGV")"
LAB_SESSIONS=""
out="$(app_stop energy 2>&1)"; rc=$?
check "stop that did not stop it -> rc 1"         1 "$rc"
check "  does NOT claim success"                  no  "$(has "energy stopped (was" "$out")"
check "  says it is still running"                yes "$(has "STILL RUNNING" "$out")"
check "  names the pid to kill"                   yes "$(has "$ENFIX2" "$out")"
kill_fixture "$ENFIX2"

# The lab's own stop does work when the lab owns the pane.
spawn_fixture "$SIM_ARGV"; SIMFIX2="$FIXTURE_PID"
SNAPSHOT_LINES="$(fix_line "$SIMFIX2" "$SIM_ARGV")"
LAB_SESSIONS="sim"
LAB_PANE_PID[sim]="$SIMFIX2"
out="$(app_stop sim 2>&1)"; rc=$?
SNAPSHOT_LINES=""
check "lab stop of a lab-owned app -> rc 0"       0 "$rc"
check "  says it stopped it"                      yes "$(has "sim stopped (was" "$out")"

# --- 5. the aggregate a teardown script reads ----------------------------------------
# [Co-developed with claude code -- Adam]
# `ndt apps stop` ends in a residue report, and that report asks the kernel (:8000), the plane
# (ps, sudo ovs-vsctl), the flow table, the locks, and on P4 the proxy's rule clock (:8081) and
# this host's monotonic clock. None of that is this section's subject, and none of it may reach a
# port of whatever lab runs on this machine: the kernel's and the proxy's ports read closed here
# (other ports keep the real probe), the plane is none, and `curl` is a guard -- every call is
# logged to curl_guard.log, answers nothing, and a check at the end fails on any line there.
eval "residue_seam_port_open() $(declare -f port_open | tail -n +2)"
port_open() { case "$1" in 8000|8080|8081) return 1 ;; *) residue_seam_port_open "$@" ;; esac; }
live_dataplane_kind() { echo none; }
http_get_flow_entries() { :; }
lock_probe() { echo "unknown not asked in this suite"; }
mono_boot_read() { echo "5000.400000 boot-a"; }
proxy_rule_clock() { printf '\n000'; }
proxy_switch_state() { :; }
curl() { echo "curl $*" >> "$TMPROOT/curl_guard.log"; return 7; }
# [Co-developed with claude code -- Adam] On P4, `ndt apps stop` reads the kernel's dispatcher status
# and pauses between two reads; neither may happen in this section, so both are logged to the guard.
dispatch_status_read() { echo "dispatch_status_read" >> "$TMPROOT/curl_guard.log"; printf '\n000'; }
stop_wait_pause() { echo "stop_wait_pause $*" >> "$TMPROOT/curl_guard.log"; }
echo "apps stop all (what D1 recorded as APPS_STOP_ALL_RC=0)"

rm -f "$PIDDIR"/app_*.pid
SNAPSHOT_LINES=""
LAB_SESSIONS=""
out="$(cmd_apps stop all 2>&1)"; rc=$?
check "nothing was running -> rc 2"               2 "$rc"
check "  and it says nothing was stopped"         yes "$(has "nothing to stop" "$out")"

spawn_fixture "$TE_ARGV"; TEFIX2="$FIXTURE_PID"
SNAPSHOT_LINES="$(fix_line "$TEFIX2" "$TE_ARGV")"
echo "$TEFIX2" > "$PIDDIR/app_te.pid"
out="$(cmd_apps stop all 2>&1)"; rc=$?
SNAPSHOT_LINES=""
check "one of five was running -> rc 0"           0 "$rc"
check "  and the mix is stated"                   yes "$(has "were already not running" "$out")"

# --- 6. W7: the launcher's stdin, for an app that reads it before it does anything ----
#
# [Co-developed with claude code -- Adam]
# Measured 2026-09-04: `ndt apps start te` returned 1 inside the second, and
# .test_run/logs/app_te.log ended in `EOFError: EOF when reading a line` from
# Traffic-engineering-App.py:599 -- an input() at startup, reading the fd 0 that `ndt` handed
# down, which in any non-interactive context is already at EOF. The app's repo is read-only for
# us and it has no non-interactive path of its own, so app_spawn grew an optional APP_STDIN.
#
# Three things a "working" version of that feed can still get wrong, one check each:
#   * the feed does not actually reach the program (it went to the subshell, or to nothing);
#   * it reaches apps that never asked for one -- nsr and viz inherit fd 0 today, and handing
#     them an empty herestring would give them an immediate EOF they do not have now;
#   * it costs the app its identity or its session. A `bash -c`/`script -c` wrapper buries
#     `Traffic-engineering-App.py` inside one argv element, and pid_is_app compares argv
#     ELEMENTS -- `apps status` would then print not-running for a process that is there. That
#     is the mutation this section exists to make red.
echo "app_spawn stdin (W7: te died of EOFError one second in)"

SPAWN_DIR="$TMPROOT/NDT-TEST-FIXTURE-te"
mkdir -p "$SPAWN_DIR"
MARKER="$TMPROOT/te_fixture_answers"
export MARKER
# Named for the real app deliberately: app_sig te is `Traffic-engineering-App.py`, and a fixture
# under any other name could not tell a herestring apart from a wrapper. It touches nothing but
# its own marker file.
#
# 🔴 Started by BARE FILENAME from its own directory, exactly as the te branch starts the real
# one, and NOT by absolute path -- measured 2026-09-04: with an absolute path the wrapper
# mutation SURVIVES this suite. pid_is_app accepts an element that ends in "/" + the signature,
# and a wrapper's `-c` string ending in .../Traffic-engineering-App.py satisfies that glob. The
# real launcher passes a bare filename, so the real wrapper's string ends in "python
# Traffic-engineering-App.py" -- a space, not a slash, and no match. A fixture that does not
# copy the launcher's own argv shape cannot see the bug the launcher would have.
#
# The extra NDT-TEST-FIXTURE argument is how a leaked one stays readable as a fixture in ps
# without disturbing that: pid_is_app compares elements, and this is a different element.
cat > "$SPAWN_DIR/Traffic-engineering-App.py" <<'FIXTURE'
#!/usr/bin/env bash
# NDT-TEST-FIXTURE -- not the real Traffic-engineering-App.py. Same shape: two reads at
# startup, then a loop that never looks at stdin again. `sleep` is a child rather than an exec
# so that argv keeps carrying the signature the launcher is judged on.
#
# EOF and an empty line are recorded as DIFFERENT answers, and that distinction is the whole
# point of the control below: input() raises EOFError on one and returns "" on the other, and a
# launcher that fed every app an empty herestring would look identical to the old behaviour if
# this only checked the value.
if read -r mode;     then m="${mode:-EMPTY}";     else m=EOF; fi
if read -r interval; then i="${interval:-EMPTY}"; else i=EOF; fi
printf '%s/%s\n' "$m" "$i" > "$MARKER"
sleep "${FIXTURE_TTL:-120}"
FIXTURE
chmod +x "$SPAWN_DIR/Traffic-engineering-App.py"

# Both spawns are given a caller stdin with known contents, and BOTH are expected to ignore it.
# That is not a redundant setup, it is the measurement: `( ... ) &` is an asynchronous command,
# so with job control off bash redirects it from /dev/null whatever the caller's fd 0 is (checked
# 2026-09-04 with readlink /proc/self/fd/0 in this exact shape). The old launcher therefore fed
# te /dev/null however `ndt` was started -- there was no terminal in which a human could have
# answered that prompt -- and the feed has to come from inside the async command or not at all.
INHERITED="$TMPROOT/inherited_stdin"
printf 'INHERITED\nSTDIN\n' > "$INHERITED"

SPAWNED=""
SPAWN_PID=""
spawn_app_fixture() {   # $1 = the APP_STDIN feed, or "" for none. Sets SPAWN_PID.
    local feed="$1"
    : > "$MARKER"
    rm -f "$PIDDIR/app_te.pid" "$PIDDIR/app_te.pgid"
    if [[ -n "$feed" ]]; then
        APP_STDIN="$feed" app_spawn te "$SPAWN_DIR" bash Traffic-engineering-App.py NDT-TEST-FIXTURE \
            >/dev/null 2>&1 <"$INHERITED"
    else
        app_spawn te "$SPAWN_DIR" bash Traffic-engineering-App.py NDT-TEST-FIXTURE \
            >/dev/null 2>&1 <"$INHERITED"
    fi
    SPAWN_PID="$(cat "$PIDDIR/app_te.pid" 2>/dev/null)"
    SPAWNED="$SPAWNED $SPAWN_PID"
    # Off the jobs table, so that reaping it at the end does not print bash's own "Killed" line
    # into the middle of a gate's output. It changes nothing about the process or how it is
    # reaped -- reap_spawned works from the pid, not from a jobspec.
    disown "$SPAWN_PID" 2>/dev/null || true
}
answers() { cat "$MARKER" 2>/dev/null; }
# By the GROUP where there is one -- the fixture's `sleep` is its child, and a stop that cannot
# reach a child is the failure the pgid machinery exists for. Never by name: no pkill, no pgrep.
reap_spawned() {
    local pid left=0
    for pid in $SPAWNED; do
        [[ "$pid" =~ ^[0-9]+$ ]] || continue
        kill -KILL "-$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null
    done
    sleep 0.3
    for pid in $SPAWNED; do
        [[ "$pid" =~ ^[0-9]+$ ]] || continue
        [[ -e "/proc/$pid" ]] && left=$((left + 1))
    done
    echo "$left"
}

spawn_app_fixture $'2\n5\n'
FED_PID="$SPAWN_PID"
check "app_spawn feeds APP_STDIN to the program"  "2/5" "$(answers)"
check "a fed app is still its own session leader" yes \
      "$(yn test "$(proc_pgid "$FED_PID")" = "$FED_PID" -a "$(proc_sid "$FED_PID")" = "$FED_PID")"
check "  and its group was recorded for stop"     "$FED_PID" "$(cat "$(app_pgidfile te)" 2>/dev/null)"
check "pid_is_app still matches a fed app"        yes "$(yn pid_is_app "$FED_PID" te)"

# The control. EOF/EOF is the UNCHANGED behaviour -- what every app got before this fix and what
# nsr and viz must keep getting. An unconditional herestring would read EMPTY/EOF here, which is
# why the fixture distinguishes a failed read from an empty line.
spawn_app_fixture ""
check "app_spawn without APP_STDIN behaves as before" "EOF/EOF" "$(answers)"

# Which mode the launcher asks for is part of the fix, not a detail: mode 1 starts the app's
# enter_listener thread (Traffic-engineering-App.py:623-625), whose input() takes the EOF after
# this feed, so the app would come up looking healthy with its Enter trigger dead. 5 is the
# app's own default interval (:603), so the launcher is not quietly changing its behaviour.
check "the te branch requests mode 2"             yes \
      "$(has "APP_STDIN=\$'2\\n5\\n' app_spawn te" "$(grep -F 'app_spawn te ' "$NDT")")"

# --- 7. `ndt apps <name>...`: a start that failed shows in the exit status ------------
#
# [Co-developed with claude code -- Adam]
# The command answers 0 only when app_start answered 0 for every named app; every name is still
# tried, in order, and with more than one name one closing line says which did not start.
# Driven through cmd_apps and the real app_start; only app_spawn (the launcher) is replaced,
# so each app's outcome is set per name and every launch is written to a file (the calls run
# inside `$( )`, so a variable set by the stub would never reach this shell). After section 6,
# which needs the real app_spawn.
echo "apps <name>... (one failed start is not hidden by the next one)"

APPS_FIX="$TMPROOT/NDT-TEST-FIXTURE-apps"
mkdir -p "$APPS_FIX"
: > "$APPS_FIX/network_state_recorder.py"
: > "$APPS_FIX/Traffic-engineering-App.py"
printf '#!/bin/sh\nexit 0\n' > "$APPS_FIX/network_traffic_visualizer.sh"
chmod +x "$APPS_FIX/network_traffic_visualizer.sh"
# components.env assigns these with `:=`, so the values set here are the ones app_start reads.
NSR_DIR="$APPS_FIX"; TE_APP_DIR="$APPS_FIX"; VISUALIZER_DIR="$APPS_FIX"
SPAWN_LOG="$TMPROOT/spawn_calls"
declare -A SPAWN_RC=()
app_spawn() {
    echo "$1" >> "$SPAWN_LOG"
    if (( ${SPAWN_RC[$1]:-0} == 0 )); then ok "$1 started (fixture)"; return 0; fi
    err "$1 exited immediately (fixture)"; return 1
}
spawned() { tr '\n' ' ' < "$SPAWN_LOG" | sed 's/ $//'; }
closing() { printf '%s\n' "$1" | grep -o '[0-9]* of [0-9]* app(s) did not start:.*'; }
apps_run() {   # apps_run <name>... -- sets out and rc from `cmd_apps <name>...`
    rm -f "$PIDDIR"/app_*.pid
    SNAPSHOT_LINES=""; LAB_SESSIONS=""
    : > "$SPAWN_LOG"
    out="$(export DISPLAY=:0; cmd_apps "$@" 2>&1)"; rc=$?
}

SPAWN_RC=([nsr]=1)
apps_run nsr te
check "apps nsr te, nsr does not start -> rc 1"   1 "$rc"
check "  te is still started after it"            "nsr te" "$(spawned)"
check "  the closing line names nsr only"         "1 of 2 app(s) did not start: nsr" "$(closing "$out")"

SPAWN_RC=([te]=1)
apps_run nsr te
check "apps nsr te, te does not start -> rc 1"    1 "$rc"
check "  both were tried"                         "nsr te" "$(spawned)"
check "  the closing line names te only"          "1 of 2 app(s) did not start: te" "$(closing "$out")"

SPAWN_RC=()
apps_run nsr te
check "apps nsr te, both start -> rc 0"           0 "$rc"
check "  both were started"                       "nsr te" "$(spawned)"
check "  and there is no closing line"            "" "$(closing "$out")"

SPAWN_RC=([nsr]=1)
apps_run nsr
check "apps nsr, nsr does not start -> rc 1"      1 "$rc"
check "  one name, no closing line"               "" "$(closing "$out")"
check "  its own failure line is there"           yes "$(has "nsr exited immediately" "$out")"

SPAWN_RC=()
apps_run nosuchapp te
check "apps nosuchapp te -> rc 1"                 1 "$rc"
check "  te is still started"                     "te" "$(spawned)"
check "  the closing line names the unknown name" "1 of 2 app(s) did not start: nosuchapp" "$(closing "$out")"

SPAWN_RC=([viz]=1)
apps_run viz
check "apps viz, the launcher fails -> rc 1"      1 "$rc"
check "  no maven hint after a failed start"      no "$(has "maven" "$out")"

SPAWN_RC=()
apps_run viz
check "apps viz, it starts -> rc 0"               0 "$rc"
check "  the maven hint is printed"               yes "$(has "first run builds with maven" "$out")"
SPAWN_RC=()

# --- 7b. the picker (a bare `ndt apps` on a terminal) answers like `ndt apps <names>` ---
#
# [Co-developed with claude code -- Adam]
# The picker is offered only when apps_on_terminal answers yes. That function is checked for real
# first -- yes on a pseudo-terminal made with python3's pty module, no off one -- and is then
# replaced here, so the rest of this section types its reply on stdin through the real cmd_apps
# and the real app_start, with app_spawn replaced as in section 7. A cell marked 🔴 is one the
# picker got wrong before it shared the named form's loop; the others are controls.
echo "the picker (what was selected answers as 'ndt apps <names>' does)"

# on_pty <ndt> -- in a child bash whose stdin and stdout are a pty, source <ndt> and ask
# apps_on_terminal; prints ON-A-TERMINAL or NOT-ON-A-TERMINAL (or nothing, if the child never ran).
on_pty() {
    python3 - "$1" <<'PY'
import os, pty, select, signal, sys, time
pid, fd = pty.fork()
if pid == 0:
    os.execvp("bash", ["bash", "--norc", "--noprofile", "-c",
                       'source "$1" >/dev/null 2>&1; '
                       'if apps_on_terminal; then echo ON-A-TERMINAL; else echo NOT-ON-A-TERMINAL; fi',
                       "on_pty", sys.argv[1]])
buf, deadline = b"", time.time() + 60
while time.time() < deadline:
    ready, _, _ = select.select([fd], [], [], 0.5)
    if not ready:
        continue
    try:
        chunk = os.read(fd, 4096)
    except OSError:
        break
    if not chunk:
        break
    buf += chunk
if time.time() >= deadline:
    os.kill(pid, signal.SIGKILL)
os.waitpid(pid, 0)
for word in (b"NOT-ON-A-TERMINAL", b"ON-A-TERMINAL"):
    if word in buf:
        print(word.decode())
        break
PY
}
check "the terminal check answers yes on a pty"   ON-A-TERMINAL "$(on_pty "$NDT")"
check "  and no with stdin and stdout not a terminal" no "$(yn apps_on_terminal </dev/null)"

port_open() { return 1; }   # the kernel is not up; no socket is opened by this section
PICKER_CWD="$TMPROOT"
picker_run() {   # picker_run <reply>|--eof -- sets out and rc from a bare `cmd_apps` given that reply
    rm -f "$PIDDIR"/app_*.pid
    SNAPSHOT_LINES=""; LAB_SESSIONS=""
    : > "$SPAWN_LOG"
    if [[ "$1" == --eof ]]; then
        out="$(cd "$PICKER_CWD" && export DISPLAY=:0 && cmd_apps 2>&1 </dev/null)"; rc=$?
    else
        out="$(cd "$PICKER_CWD" && export DISPLAY=:0 && cmd_apps 2>&1 <<<"$1")"; rc=$?
    fi
}
nlines() { printf '%s\n' "$2" | grep -cF -- "$1"; }

# Not on a terminal: the status table and nothing else, whatever is waiting on stdin.
SPAWN_RC=()
picker_run "nsr te"
check "not on a terminal -> rc 0"                 0 "$rc"
check "  the picker is not offered"               no "$(has "which to start?" "$out")"
check "  and nothing is started"                  "" "$(spawned)"

apps_on_terminal() { return 0; }

SPAWN_RC=([nsr]=1)
picker_run "nsr te"
check "🔴 picker nsr te, nsr does not start -> rc 1" 1 "$rc"
check "  picker: te is still started after it"    "nsr te" "$(spawned)"
check "🔴 picker: the closing line names nsr only"   "1 of 2 app(s) did not start: nsr" "$(closing "$out")"
check "  picker: the kernel-not-up warning is printed" yes "$(has "the kernel is not up" "$out")"

SPAWN_RC=()
picker_run "nsr te"
check "picker nsr te, both start -> rc 0"         0 "$rc"
check "  picker: both were started"               "nsr te" "$(spawned)"
check "  picker: and there is no closing line"    "" "$(closing "$out")"

SPAWN_RC=([nsr]=1)
picker_run "nsr"
check "picker nsr, nsr does not start -> rc 1"    1 "$rc"
check "  picker: one selection, no closing line"  "" "$(closing "$out")"
check "  picker: its own failure line is there"   yes "$(has "nsr exited immediately" "$out")"

SPAWN_RC=()
picker_run "9 te"
check "🔴 picker 9 te, 9 names no app -> rc 1"       1 "$rc"
check "  picker: te is still started after 9"     "te" "$(spawned)"
check "🔴 picker: one err line quotes the token 9"   1 "$(nlines "'9'" "$out")"
check "🔴 picker: the closing line names 9"          "1 of 2 app(s) did not start: 9" "$(closing "$out")"

picker_run "0"
check "picker 0 -> rc 1"                          1 "$rc"
check "🔴 picker: one err line quotes the token 0"   1 "$(nlines "'0'" "$out")"
check "  picker: and nothing is started"          "" "$(spawned)"

# The numbers are positions in $APP_NAMES (energy sim nsr viz te), taken in the order typed.
picker_run "5 3"
check "picker 5 3 -> rc 0"                        0 "$rc"
check "  picker: 5 is te and 3 is nsr, in that order" "te nsr" "$(spawned)"

# A reply is a list of words, not a pattern: `*` in a directory holding a file named te is the
# name `*`, which names no app, as `ndt apps '*'` would have it.
PICKER_CWD="$TMPROOT/NDT-TEST-FIXTURE-glob"
mkdir -p "$PICKER_CWD"
: > "$PICKER_CWD/te"
picker_run "*"
check "🔴 picker *: nothing is started"              "" "$(spawned)"
check "🔴 picker *: rc 1"                           1 "$rc"
check "🔴 picker *: said to be no app"               yes "$(has "unknown app: *" "$out")"
PICKER_CWD="$TMPROOT"

picker_run ""
check "picker, empty reply -> rc 0"               0 "$rc"
check "  picker: says nothing was selected"       yes "$(has "nothing selected" "$out")"
check "  picker: and starts nothing"              "" "$(spawned)"

picker_run --eof
check "picker, end of file at the prompt -> rc 0" 0 "$rc"
check "  picker: and starts nothing"              "" "$(spawned)"

# Under a live bring-up of this checkout: refused before anything is started. The marker names a
# fixture, a live process that is not this shell, with its real start time.
spawn_fixture "$TE_ARGV"; UPFIX="$FIXTURE_PID"
printf 'pid=%s\nat=2026-12-04T00:00:00+0000\nby=NDT-TEST-FIXTURE\nstart=%s\npgid=%s\nverb=up\nargv=ndt up\nphase=[2/3]\n' \
    "$UPFIX" "$(proc_start_ticks "$UPFIX")" "$UPFIX" > "$(run_marker up)"
picker_run "nsr te"
check "picker under a live bring-up -> rc 1"      1 "$rc"
check "  picker: it says why"                     yes "$(has "refusing to start an app: an 'ndt up'" "$out")"
check "  picker: and starts nothing"              "" "$(spawned)"
rm -f "$(run_marker up)"
kill_fixture "$UPFIX"
SPAWN_RC=()

# [Co-developed with claude code -- Adam]
# A number is a place in the list only when it is short enough to be one. This one is not, and
# naming it fails the way `9` does while the app after it is still started. The sudo call log
# says whether energy (place 1) was started: it has an `energy-start` in it if it was.
SPAWN_RC=()
: > "$SUDO_LOG"
picker_run "18446744073709551617 te"
check "picker 18446744073709551617 te, too long to be a place -> rc 1" 1 "$rc"
check "  picker: one err line quotes the long number"   1 "$(nlines "'18446744073709551617'" "$out")"
check "  picker: te is still started after it"         "te" "$(spawned)"
check "  picker: energy is not started"                no "$(has "energy-start" "$(sudo_calls)")"
check "  picker: the closing line names the long number" "1 of 2 app(s) did not start: 18446744073709551617" "$(closing "$out")"

# The named form takes names only: a number given to it names no app, whatever place it holds.
SPAWN_RC=()
apps_run 3
check "apps 3 (a number, not a name) -> rc 1"     1 "$rc"
check "  the number is said to be no app"         yes "$(has "unknown app: 3" "$out")"
check "  and nothing is started (nsr is place 3)" "" "$(spawned)"

# A reply of blanks and tabs holds no word.
SPAWN_RC=()
picker_run $'\t \t'
check "picker, a reply of blanks and tabs -> rc 0" 0 "$rc"
check "  picker: says nothing was selected (blanks)" yes "$(has "nothing selected" "$out")"
check "  picker: and starts nothing (blanks)"     "" "$(spawned)"

# Leading zeros do not change a place: 05 is 5, and 00 is no place.
SPAWN_RC=()
picker_run "05"
check "picker 05 -> rc 0"                         0 "$rc"
check "  picker: 05 starts te (place 5)"          "te" "$(spawned)"
picker_run "00"
check "picker 00 -> rc 1"                         1 "$rc"
check "  picker: one err line quotes the token 00" 1 "$(nlines "'00'" "$out")"
check "  picker: and 00 starts nothing"           "" "$(spawned)"
SPAWN_RC=()

# --- 8. this suite does not become the thing it tests --------------------------------
# [Co-developed with claude code -- Adam] The reaper cleanup_fixtures() ends with is put to eighteen
# checks (it and kill_group_if_leader) first, in a shell of its own (lib_reap_own_children.sh): until 2026-10-03 this suite
# carried a copy that nothing here ever held to anything.
echo "the reaper that kills what this shell forked and did not write down"
reap_own_children_selftest
echo "the suite reaps its own fixtures"
check "no case reached a port (curl guard log is empty)" "" "$(cat "$TMPROOT/curl_guard.log" 2>/dev/null)"
check "no fixture survives this run"              0 "$(reap_fixtures)"
check "no spawned app survives this run"          0 "$(reap_spawned)"

echo
if (( FAIL > 0 )); then
    echo "Ran $((PASS + FAIL)) checks, $FAIL failed"
    exit 1
fi
echo "Ran $((PASS + FAIL)) checks, all passed"
