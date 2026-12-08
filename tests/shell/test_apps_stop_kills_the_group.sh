#!/usr/bin/env bash
#
# Does `ndt apps stop` stop the APP, or only the process whose pid it wrote down?
#
# [Co-developed with claude code -- Adam]
#
# What went wrong, measured twice. 2026-09-02: the viz launcher was sent SIGTERM, `ndt apps stop
# viz` printed `ok viz stopped` with rc 0, and the two JVMs under it ran for another 1h54m at 111%
# of a core while app_viz.log grew to 875,463,322 bytes on a filesystem at 85%. 2026-09-03 a second
# round reproduced it deliberately: STOP_RC=0, `pid 1320231 gone`, `SURVIVOR pid 1320234`, `SURVIVOR
# pid 1320294`, and then `ndt apps orphans` -> `ok no untracked app processes`, rc 0. The same
# afternoon it was hit by hand and maven ran for another 43 minutes.
#
# Two mechanisms, and this suite is about both:
#
#   1. app_spawn started the app in NDT'S OWN process group, so there was no group to signal --
#      only the pid of the wrapper. `setsid` is what gives the app a session of its own, and the
#      checks below assert the property (pgid == pid == sid, and different from this shell's),
#      not the presence of the word.
#   2. every witness that could have contradicted the success was pidfile- or argv-shaped, and
#      the survivors are exactly the processes those two cannot see: a JVM's command line
#      carries no `network_traffic_visualizer.sh` (round 3 counted it: 0 occurrences in either
#      JVM). The independent channels -- the process group, and who holds a WRITABLE fd on the
#      app's own log -- are asserted here to find what the old ones structurally could not.
#
# 🔴 Two directions, because "stop harder" has an obvious wrong answer. `kill -TERM -<pgid>` on
# the group ndt itself is in kills ndt, the shell that ran it, and everything else in that
# session. Group 7 asserts the refusal, and it does it in a process of its own (setsid) so that
# a version which signals instead of refusing kills THAT process and this suite still reports
# a failure rather than dying with it.
#
# Safety on a shared machine:
#   * REPO is redirected to a temp dir, so no real .test_run/pids or .test_run/logs entry is
#     read, written or deleted.
#   * app_sig is replaced with a signature no process on this machine carries, so neither the
#     argv scan nor any kill path can reach a real app.
#   * every channel that can signal is bounded by something this suite owns: a process group it
#     created, or a log file inside its own temp dir.
#   * fixtures self-reap after FIXTURE_TTL seconds even if this script is SIGKILLed, and the
#     cleanup signals exact pids and one process group it verified is not its own.
#
# Env:  NDT_UNDER_TEST=<path>          (the mutation gate points this at a copy)
#       NDT_STOP_SUITE_BLOCK=<block>   (only the mutation gate sets it: that block alone; see below)
# Run:  bash tests/shell/test_apps_stop_kills_the_group.sh
set -uo pipefail

export NO_COLOR=1
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NDT="${NDT_UNDER_TEST:-$HERE/../../tools/test_workflow/ndt}"

# [Co-developed with claude code -- Adam]
# THE BLOCKS. Every check is in one of these, and a run is all of them in this order. The mutation gate runs
# the one block that can see its mutation, so that a mutation costs seconds and not the whole suite:
#   NDT_STOP_SUITE_BLOCK=<name>   that block alone; a name that is not here ends the run (exit 2, no summary)
#   NDT_STOP_SUITE_BLOCK=--list   the names, one per line
# A block alone begins with an empty tree, and no block uses what another one left except the stranger of S2
# (s_stranger). A check in no block is a failure, and so is a run that did not go through the blocks it was for.
STOP_BLOCKS=(proc tree children refusals logsize S1 S2 S3 S4-S6 S7 S8 S9 S10 S11 S12 S14 S15 S16 S17 S18 S19 S20 S21 S22 S23 S24 S25 clean)
BLOCKS_WANTED="${STOP_BLOCKS[*]}"
if [[ -n "${NDT_STOP_SUITE_BLOCK+set}" ]]; then
    [[ "$NDT_STOP_SUITE_BLOCK" == --list ]] && { printf '%s\n' "${STOP_BLOCKS[@]}"; exit 0; }
    BLOCKS_WANTED=""
    for b in "${STOP_BLOCKS[@]}"; do [[ "$b" == "$NDT_STOP_SUITE_BLOCK" ]] && BLOCKS_WANTED="$b"; done
    [[ -n "$BLOCKS_WANTED" ]] || { echo "  FAILED   this suite has no block '$NDT_STOP_SUITE_BLOCK' (${STOP_BLOCKS[*]})"; exit 2; }
fi
BLOCK=""; BLOCKS_RUN=()
# block <name> -- begin that block; rc 1 when this run is for another one. block_end ends it.
block() {
    [[ -z "$BLOCK" && " ${STOP_BLOCKS[*]} " == *" $1 "* ]] \
        || { echo "  FAILED   block '$1' is not in STOP_BLOCKS, or block '$BLOCK' was not ended"; exit 2; }
    [[ " $BLOCKS_WANTED " == *" $1 "* ]] || return 1
    BLOCK="$1"; BLOCKS_RUN+=("$1")
}
block_end() { BLOCK=""; }

PASS=0
FAIL=0
check() {
    local what="$1" expected="$2" actual="$3"
    [[ -n "$BLOCK" ]] || { what="in no block: $what"; expected="a check inside a block"; actual="outside every block"; }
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

TMPROOT="$(mktemp -d /tmp/ndt-appsgroup-XXXXXX)"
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
REPO="$TMPROOT"
mkdir -p "$TMPROOT/.test_run/pids" "$TMPROOT/.test_run/logs"
FIXDIR="$TMPROOT/fixture"
mkdir -p "$FIXDIR"
FIXTURE_TTL=120

# 🔴 The fixture's name carries this run's pid, so `app_sig` below is unique to THIS invocation.
# It has to be: app_stop's argv scan is machine-wide by design, so with a fixed name a second
# copy of this suite -- the mutation gate's next mutant, or a developer running it by hand --
# is a process carrying the signature, and the two runs stop each other's fixtures. Measured on
# 2026-09-03: the gate's own baseline went red that way while a hand-run of the suite was in
# flight, and the failures looked exactly like the defect under test ("the pidfile holds a live
# pid" FAILED). A shared name in a machine-wide scan is the same mistake in the instrument that
# the code under test is being fixed for.
FIXSIG="ndt-groupfix-$$-launcher.sh"
FIXWORKER="ndt-groupfix-$$-worker"
FIXSTUBBORN="ndt-groupfix-$$-stubborn"

# A signature no process on this machine carries. Everything below that can signal goes through
# a channel bounded by this suite's own temp dir or its own process group, but the argv scan is
# machine-wide by design, and this is what keeps it away from a real Traffic-Engineering-App.
app_sig() { case "$1" in te) echo "$FIXSIG" ;; esac; }

# The shape that survived: a wrapper carrying the signature, whose children carry none and
# inherit its stdout. Two levels, like network_traffic_visualizer.sh -> maven -> JVM.
cat > "$FIXDIR/$FIXSIG" <<EOF
#!/usr/bin/env bash
here="\$(cd "\$(dirname "\$0")" && pwd)"
"\$here/$FIXWORKER" 0 &
end=\$(( SECONDS + $FIXTURE_TTL ))
while (( SECONDS < end )); do sleep 1; done
EOF
#
# 🔴 The deepest child drops the inherited stdout when NDT_GROUPFIX_CLOSE_STDOUT is set. That is
# not decoration: without it, every descendant holds a writable fd on the log, the log-writer
# channel alone would reach the whole tree, and the process-group signal -- the thing this fix
# adds -- could be deleted with every check still green. A JVM that reopens its own logging is
# this case in the field. With it, the depth-1 worker is reachable by the GROUP and by nothing
# else, so "nothing of the tree survives" is a statement about the group kill.
# 🔴 The depth-0 worker hands off to a fresh child when it is TERMed. Without that, a per-pid
# kill of everything the scan listed is indistinguishable from signalling the group, and the
# mutation that deletes the group signal survives this suite (measured: it did, first run).
# What the group signal covers and a pid list cannot is a process that appears AFTER the list
# was taken -- a supervisor restarting its worker, a maven forking the next JVM. The handoff
# makes that deterministic instead of a race: it happens exactly when the kill arrives.
cat > "$FIXDIR/$FIXWORKER" <<EOF
#!/usr/bin/env bash
d="\${1:-0}"
if (( d < 1 )); then "\$0" 1 & fi
if (( d < 1 )); then trap '( exec sleep 20 ) & exit 0' TERM; fi
if (( d >= 1 )) && [[ -n "\${NDT_GROUPFIX_CLOSE_STDOUT:-}" ]]; then exec >/dev/null 2>&1; fi
end=\$(( SECONDS + $FIXTURE_TTL ))
while (( SECONDS < end )); do printf 'frame depth=%s pid=%s\n' "\$d" "\$\$"; sleep 0.05; done
EOF
export NDT_GROUPFIX_CLOSE_STDOUT=1
chmod +x "$FIXDIR/$FIXSIG" "$FIXDIR/$FIXWORKER"

# --- fixture bookkeeping ----------------------------------------------------------
#
# A FILE, not an array, for the reason tests/shell/test_ndt_app_orphans.sh gives: these are
# registered from inside command substitutions, and an array appended there is appended in a
# subshell the trap never sees. A suite about orphans must not leak any.
FIXTURE_REG="$TMPROOT/fixtures"
: > "$FIXTURE_REG"
GROUP_REG="$TMPROOT/groups"
: > "$GROUP_REG"

# ppid_of / descendants -- this suite's OWN walk of /proc, independent of the code under test.
# "Did the whole tree go away" must not be answered by the same function that decides what the
# tree is; every pid counted here was reached by following ppid from the launcher.
ppid_of() {
    local line rest
    read -r line 2>/dev/null < "/proc/$1/stat" || return 1
    rest="${line##*) }"
    [[ "$rest" == "$line" ]] && return 1
    rest="${rest#* }"
    echo "${rest%% *}"
}
descendants() {   # <root> -- root and everything under it, one pid per line
    local root="$1" p q pp w i
    local -a wave=("$root") next=() all=("$root")
    for i in 1 2 3 4 5 6; do
        next=()
        for p in /proc/[0-9]*; do
            q="${p#/proc/}"
            pp="$(ppid_of "$q")" || continue
            for w in "${wave[@]}"; do
                [[ "$pp" == "$w" ]] && { next+=("$q"); all+=("$q"); break; }
            done
        done
        (( ${#next[@]} == 0 )) && break
        wave=("${next[@]}")
    done
    printf '%s\n' "${all[@]}"
}
alive_count() {   # how many of the pids on stdin still exist
    local pid n=0
    while read -r pid; do
        [[ -n "$pid" ]] || continue
        [[ -d "/proc/$pid" ]] && n=$((n + 1))
    done
    echo "$n"
}
# worker_of <launcher> -- the fixture's depth-0 worker: the launcher's child running $FIXWORKER 0.
#
# [Co-developed with claude code -- Adam]
# 🔴 BY WHAT IT IS, NOT BY WHERE IT SITS IN A LIST. The checks below that ask "is a child with no
# signature named" need one particular child: one that stays alive until the stop. They used to
# take the second entry of descendants(), and that entry is whichever of the launcher's children
# the /proc glob lists first. A glob sorts names as strings, so pid 100062 comes before 99970: once
# the pid counter crosses a power of ten (or wraps) between the worker's birth and the walk, the
# second entry is the launcher's own `sleep 1`, which has exited a second later -- and the checks
# went red on a runner with nothing wrong in ndt. This asks /proc for the worker by its argv.
worker_of() {
    local launcher="$1" p q c
    for p in /proc/[0-9]*; do
        q="${p#/proc/}"
        [[ "$(ppid_of "$q")" == "$launcher" ]] || continue
        c="$(tr '\0' ' ' 2>/dev/null < "/proc/$q/cmdline")"
        case "$c" in *"/$FIXWORKER 0 "*) echo "$q"; return 0 ;; esac
    done
    return 1
}

cleanup_fixtures() {
    # [Co-developed with claude code -- Adam] First, so a second signal cannot cut the cleaning
    # short (2026-10-03): an INT or TERM arriving in here would run its trap, and the shell would
    # exit with the rest of this undone. The price: a signal that lands while a run that was
    # ending anyway cleans up is ignored, and that run still ends 0 or 1, not 130 or 143.
    trap '' INT TERM
    local pid pg mine
    mine="$(proc_pgid "$$" 2>/dev/null || echo 0)"
    while read -r pg; do
        [[ "$pg" =~ ^[0-9]+$ ]] && (( pg > 1 )) || continue      # -0 is this group, -1 everything this user has
        # Never this suite's own group, whatever a mutated ndt may have written there.
        [[ "$pg" == "$mine" ]] && continue
        kill -KILL "-$pg" 2>/dev/null
    done < "$GROUP_REG"
    while read -r pid; do
        [[ "$pid" =~ ^[0-9]+$ ]] && (( pid > 1 )) || continue
        [[ "$pid" == "$$" || "$pid" == "$PPID" ]] && continue
        kill -KILL "$pid" 2>/dev/null
    done < "$FIXTURE_REG"
    [[ -n "${TMPROOT:-}" && "$TMPROOT" == /tmp/ndt-appsgroup-* ]] && rm -rf "$TMPROOT"
    return 0
}
# [Co-developed with claude code -- Adam] A signal ENDS the run (2026-09-28). The handler used to
# clean up and return, so on INT or TERM the suite went on running with its probe stubs (TMPROOT) deleted,
# and its next sudo went to whatever sudo came next on PATH -- on a machine with a NOPASSWD grant,
# to root. The EXIT trap does the cleaning on the way out; INT and TERM only end the run, with
# the shell's usual 128+signal status.
trap cleanup_fixtures EXIT
# [Co-developed with claude code -- Adam] INT kills the shell with INT again rather than exiting
# 130 (2026-10-03), as in test_ndt_app_orphans.sh: the status is still 130, and a script that
# called this one stops too (tools/test_workflow/l1_unit_tests.sh would otherwise run the next
# suite after a Ctrl-C). Checked by tests/shell/test_fixture_suites_end_on_signal.sh, label
# apps_group.
trap 'trap - INT; kill -INT $$' INT
trap 'exit 143' TERM

# start_app -- start the fake app through the REAL app_spawn; echo the recorded pid.
# Asserts nothing itself; the checks read what it produced.
start_app() {
    app_spawn te "$FIXDIR" "./$FIXSIG" >/dev/null 2>&1
    local pid pg
    pid="$(cat "$(app_pidfile te)" 2>/dev/null)"
    if [[ "$pid" =~ ^[0-9]+$ ]]; then
        echo "$pid" >> "$FIXTURE_REG"
        pg="$(proc_pgid "$pid" 2>/dev/null || true)"
        [[ -n "$pg" ]] && echo "$pg" >> "$GROUP_REG"
        # Give the worker and its child time to exist before anything asks about them.
        sleep 1
        descendants "$pid" >> "$FIXTURE_REG"
    fi
    echo "$pid"
}

MY_PGID="$(proc_pgid "$$")"

# --- 1. the /proc primitives, against an independent instrument -------------------
if block proc; then
echo "reading /proc (cross-checked against ps, which is a different implementation)"

PS_PGID="$(ps -o pgid= -p $$ 2>/dev/null | tr -d ' ')"
PS_SID="$(ps -o sid= -p $$ 2>/dev/null | tr -d ' ')"
check "proc_pgid agrees with ps about this shell"  "$PS_PGID" "$MY_PGID"
check "proc_sid agrees with ps about this shell"   "$PS_SID"  "$(proc_sid "$$")"
check "proc_pgid of a pid that does not exist"     ""         "$(proc_pgid 999999 2>/dev/null)"
check "proc_pgid of a non-numeric pid"             ""         "$(proc_pgid "not-a-pid" 2>/dev/null)"

# A comm with a space AND a ')' in it: /proc/<pid>/stat does not escape it, so a parser that
# splits on the first ')' or on whitespace reads the wrong field and every group check built on
# it silently compares the wrong numbers.
cat > "$FIXDIR/we ird) name" <<EOF
#!/usr/bin/env bash
sleep $FIXTURE_TTL
EOF
chmod +x "$FIXDIR/we ird) name"
"$FIXDIR/we ird) name" >/dev/null 2>&1 &
ODD=$!
echo "$ODD" >> "$FIXTURE_REG"
# [Co-developed with claude code -- Adam] Its `sleep` is the script's child, not this shell's, and
# killing the script leaves it running for FIXTURE_TTL (2026-10-03): every run of this suite left
# one behind, and a signal test that asks "is anything of this run left" found it. Written down
# now, and killed with the script below. Waited for until it is there (10 s at most), not for a
# fixed 0.3 s: on a slow host the script's `sleep` comes later than that, and the leak came back
# without a check going red.
ODD_KID=""
for (( i = 0; i < 200; i++ )); do
    { read -r ODD_KID _ < "/proc/$ODD/task/$ODD/children"; } 2>/dev/null
    [[ -n "$ODD_KID" ]] && break
    sleep 0.05
done
ODD_KID="$(descendants "$ODD" | grep -vx "$ODD")"
check "the odd fixture's child is there to be registered, within 10 s" yes "$([[ -n "$ODD_KID" ]] && echo yes || echo no)"
[[ -n "$ODD_KID" ]] && printf '%s\n' $ODD_KID >> "$FIXTURE_REG"
check "a comm containing ') ' does not fool the parser" \
      "$(ps -o pgid= -p "$ODD" 2>/dev/null | tr -d ' ')" "$(proc_pgid "$ODD")"
# Reaped here, and waited for, so that the "no fixtures leaked" check at the bottom is about
# leaks and not about this one still serving its purpose -- and so bash does not print the job's
# death notice after the summary line, where a log scraper would read it as output of the run.
kill -TERM "$ODD" 2>/dev/null; wait "$ODD" 2>/dev/null
[[ -n "$ODD_KID" ]] && kill -KILL $ODD_KID 2>/dev/null
block_end; fi

# Sections 2 to 6 are about one app, started in 2 and stopped in 6.
if block tree; then
# --- 2. app_spawn gives the app a session of its own ------------------------------
echo "app_spawn (the property, not the word 'setsid')"

APP="$(start_app)"
check "the pidfile holds a live pid"               yes "$(yn test -d "/proc/$APP")"
# The 2026-08-20 regression this file's comment warns about: `setsid CMD & echo $!` recorded the
# pid of a transient shell, stop killed that, and the recorder ran on. The pid must BE the app.
check "the recorded pid is the app itself"         yes "$(yn pid_is_app "$APP" te)"
check "the app is its own process group leader"    "$APP" "$(proc_pgid "$APP")"
check "the app is its own session leader"          "$APP" "$(proc_sid "$APP")"
check "  and that group is NOT this shell's"       no  "$(has "$MY_PGID" "$(proc_pgid "$APP")")"
check "the .pgid file records that group"          "$APP" "$(cat "$(app_pgidfile te)" 2>/dev/null)"

mapfile -t TREE < <(descendants "$APP")
check "the fixture really has descendants"         yes "$( (( ${#TREE[@]} >= 3 )) && echo yes || echo no)"
# The child the "no signature" checks name. See worker_of: TREE's order is not a choice of child.
WORKER="$(worker_of "$APP")"
check "the worker is found, and is in the tree"     yes "$([[ -n "$WORKER" ]] && has " $WORKER " " ${TREE[*]} ")"
KIDGROUPS=""
for p in "${TREE[@]}"; do KIDGROUPS="$KIDGROUPS $(proc_pgid "$p" 2>/dev/null)"; done
check "every descendant is in the app's group"     no  "$(has " $MY_PGID" "$KIDGROUPS")"

# The children are exactly what the old witnesses cannot see. If this check ever goes green for
# the wrong reason -- a fixture whose argv happens to carry the signature -- then every "the new
# channel found it" check below would be satisfied by the old channel too.
SIGHITS=0
for p in "${TREE[@]}"; do
    [[ "$p" == "$APP" ]] && continue
    # One that has ended since the walk is not asked about: the fixture starts short sleeps all the time, and
    # pid_is_app says yes to a pid it cannot read any more.
    pid_is_app "$p" te && [[ -d "/proc/$p" ]] && SIGHITS=$((SIGHITS + 1))
done
check "no descendant carries the app's signature"  0 "$SIGHITS"

# --- 3. the process-group channel -------------------------------------------------
echo "the process group channel"

mapfile -t GRP < <(app_group_pids "$APP")
check "app_group_pids finds the whole group"       yes "$( (( ${#GRP[@]} >= 3 )) && echo yes || echo no)"
check "  including a child with no signature"      yes "$(has " $WORKER " " ${GRP[*]} ")"
check "  and not this shell"                       no  "$(has " $$ " " ${GRP[*]} ")"

# 🔴 The refusal that keeps the mechanism from turning on its owner.
app_group_pids "$MY_PGID" >/dev/null 2>&1
check "app_group_pids REFUSES this shell's group (rc 2)" 2 "$?"
check "  and prints nothing for it"                ""  "$(app_group_pids "$MY_PGID" 2>/dev/null)"
app_group_pids 1 >/dev/null 2>&1
check "app_group_pids refuses pgid 1"              2 "$?"
app_group_pids "" >/dev/null 2>&1
check "app_group_pids refuses an empty pgid"       2 "$?"

# --- 4. the log-fd channel --------------------------------------------------------
echo "the log-writer channel (who holds the log open, not who mentions it)"

mapfile -t WRITERS < <(app_log_writers te)
check "the log's writers are found"                yes "$( (( ${#WRITERS[@]} >= 2 )) && echo yes || echo no)"
check "  including a child with no signature"      yes "$(has " $WORKER " " ${WRITERS[*]} ")"

# A READER of the same file must not be reported: `tail -f` on a log is not the app, and this is
# the difference between "holds the fd" and "holds it for writing".
tail -f "$(app_logfile te)" >/dev/null 2>&1 &
READER=$!
echo "$READER" >> "$FIXTURE_REG"
sleep 0.5
mapfile -t WRITERS2 < <(app_log_writers te)
check "a reader of the log is NOT a writer"        no  "$(has " $READER " " ${WRITERS2[*]} ")"
kill -TERM "$READER" 2>/dev/null; wait "$READER" 2>/dev/null

check "an app with no log of its own has no writers" "" "$(app_log_writers nsr)"

# A channel that names half the machine is broken, not prolific -- and these pids get signalled.
# Both other channels are silenced for this one check, so what is being read is the discard and
# not the group channel's own (correct) answer about the live fixture.
app_log_writers() { seq 2 200; }
app_recorded_pgid() { return 1; }
app_survivors te
check "a channel naming 199 processes is discarded" 0 "${#APP_SURVIVORS[@]}"
check "  and says so instead of reporting clean"    yes "$(has "broken channel" "$APP_SURVIVOR_BLIND")"
unset -f app_log_writers app_recorded_pgid
# shellcheck source=/dev/null
source "$NDT" >/dev/null 2>&1                        # restore the real one
REPO="$TMPROOT"
app_sig() { case "$1" in te) echo "$FIXSIG" ;; esac; }

# --- 5. the verifier, on its own ---------------------------------------------------
#
# Separately from stop, because the verifier is the only thing standing between "the signal was
# sent" and "the app is gone", and every other check here would stay green if it were replaced
# by `return 0`. A gate that cannot see that is a gate that would sign off on the 09-02 message.
echo "the verifier"

app_verify_stopped te >/dev/null 2>&1
check "🔴 the verifier says NO while the app is running" 1 "$?"
VOUT="$(app_verify_stopped te 2>&1)"
check "  and names a pid it can see"               yes "$(has "pid $WORKER " "$VOUT")"

# A stop whose signals do nothing must not print `ok ... stopped`. This is the 2026-09-02
# transcript in miniature: STOP_RC=0 and "ok viz stopped", with the app still running.
app_kill_group() { return 0; }
app_kill_pid() { return 0; }
app_kill_by_existence() { return 0; }
OUT="$(app_stop te 2>&1)"; RC=$?
check "🔴 a stop that killed nothing returns 1"    1 "$RC"
check "  and does not say 'stopped'"               no  "$(has "te stopped" "$OUT")"
check "  and the app is indeed still running"      yes "$(yn pid_is_app "$APP" te)"
unset -f app_kill_group app_kill_pid app_kill_by_existence
# shellcheck source=/dev/null
source "$NDT" >/dev/null 2>&1
REPO="$TMPROOT"
app_sig() { case "$1" in te) echo "$FIXSIG" ;; esac; }

# A child that ignores SIGTERM is stopped anyway, and is not reported gone until it is. What
# makes this checkable at all is that the proof is EXISTENCE: pid_is_app answers "not this app"
# for a process carrying no signature, so a killer that asks it reports success immediately --
# about a process that is still there. That is the false-success shape this whole file is about.
cat > "$FIXDIR/$FIXSTUBBORN" <<EOF
#!/usr/bin/env bash
trap '' TERM
end=\$(( SECONDS + $FIXTURE_TTL ))
while (( SECONDS < end )); do sleep 0.2; done
EOF
chmod +x "$FIXDIR/$FIXSTUBBORN"
setsid "$FIXDIR/$FIXSTUBBORN" >/dev/null 2>&1 &
STUBBORN=$!
echo "$STUBBORN" >> "$FIXTURE_REG"
sleep 0.5
check "the stubborn fixture is alive and ignoring TERM" yes \
      "$(kill -TERM "$STUBBORN" 2>/dev/null; sleep 1; yn test -d "/proc/$STUBBORN")"
app_kill_by_existence "$STUBBORN" te "a fixture that ignores TERM" >/dev/null 2>&1
check "🔴 a TERM-ignoring child is escalated to KILL" 0 "$?"
check "  and it really is gone"                    no  "$(yn test -d "/proc/$STUBBORN")"

# --- 6. stop kills the whole tree -------------------------------------------------
echo "stop"

mapfile -t BEFORE < <(descendants "$APP")
OUT="$(app_stop te 2>&1)"; RC=$?
sleep 1
LEFT="$(printf '%s\n' "${BEFORE[@]}" | alive_count)"
check "stop returns 0"                             0 "$RC"
check "🔴 nothing of the tree survives"            0 "$LEFT"
# Separately from the tree, because they are different claims. The line above is about the pids
# that existed when the stop began; this one is about the GROUP, which also contains whatever
# was born after that list was taken -- the child the depth-0 worker hands off to when it is
# TERMed. A stop that kills a pid list empties the first and not the second.
check "🔴 the app's process group is empty"        0 "$( { app_group_pids "$APP" || true; } | grep -c . )"
check "  and it says what it verified"             yes "$(has "no process group, log writer or listener left" "$OUT")"
check "  the group is named in the transcript"     yes "$(has "process group $APP" "$OUT")"
check "the pidfile is gone"                        no  "$(yn test -e "$(app_pidfile te)")"
check "the .pgid file is gone"                     no  "$(yn test -e "$(app_pgidfile te)")"

# The log stops growing, which is the disk half of the finding.
B1="$(stat -c %s "$(app_logfile te)" 2>/dev/null)"; sleep 1
B2="$(stat -c %s "$(app_logfile te)" 2>/dev/null)"
check "the log stops growing after stop"           "$B1" "$B2"
block_end; fi

# From here on the process list is $SNAP, in every block that follows.
SNAP=""
app_ps_snapshot() { [[ -n "$SNAP" ]] && printf '%s\n' "$SNAP"; return 0; }

# --- 7. the 09-02 state: the launcher is dead, the children are not ---------------
if block children; then
echo "orphaned children (no pidfile, no signature, still running)"

APP2="$(start_app)"
mapfile -t TREE2 < <(descendants "$APP2")
# Asked before the launcher is killed: after that the worker's parent is no longer APP2.
WORKER2="$(worker_of "$APP2")"
kill -TERM "$APP2" 2>/dev/null; sleep 1
rm -f "$(app_pidfile te)"                           # the crash took the pidfile with it
KIDS_ALIVE="$(printf '%s\n' "${TREE2[@]:1}" | alive_count)"
check "the launcher is gone and the children are not" yes "$( (( KIDS_ALIVE >= 1 )) && [[ ! -d "/proc/$APP2" ]] && echo yes || echo no)"

# The argv scan cannot see them, and that is the point: it is what answered "no" on 09-02.
app_probe te
check "the pidfile-and-argv probe says not-running" not-running "$APP_STATE"

OUT="$(apps_orphans 2>&1)"; RC=$?
check "🔴 apps orphans exits 1 (it answered 0 on 09-02)" 1 "$RC"
check "  names the app"                            yes "$(has "te: children with no pidfile" "$OUT")"
check "  names a surviving pid"                    yes "$([[ -n "$WORKER2" ]] && has "pid $WORKER2 " "$OUT")"
check "  and names the channel that found it"      yes "$(has "writing to" "$OUT")"

OUT="$(app_stop te 2>&1)"; RC=$?
sleep 1
check "stop of an orphan returns 0"                0 "$RC"
check "🔴 the orphaned children are gone"          0 "$(printf '%s\n' "${TREE2[@]}" | alive_count)"
check "  and it did not call them 'not running'"   no  "$(has "te not running" "$OUT")"
block_end; fi

# --- 8. 🔴 the other direction: the tool must not be its own target ---------------
if block refusals; then
#
# Each of these runs in a session of its own, started with setsid, and reports back on stdout.
# A version of app_kill_group that signals instead of refusing kills THAT process; the check
# then sees no report and goes red, instead of this suite dying with it.
echo "refusals (a stop that kills its own caller is not a better stop)"

cat > "$TMPROOT/selfgroup.sh" <<'HELPER'
#!/usr/bin/env bash
# $1 = ndt under test, $2 = mode, $3 = a temp root of its own, $4 = the fixture signature
set -uo pipefail
export NO_COLOR=1
# shellcheck source=/dev/null
source "$1" || { echo "SOURCE-FAILED"; exit 1; }
REPO="$3"
mkdir -p "$REPO/.test_run/pids" "$REPO/.test_run/logs"
app_sig() { case "$1" in te) echo "$FIXSIG" ;; esac; }
mine="$(proc_pgid "$$")"
case "$2" in
    refuse-own-group)
        # [Co-developed with claude code -- Adam] This shell writes the app's log and its group is the recorded
        # one, so everything but "this is my own group" says yes.
        exec 9>>"$(app_logfile te)"; printf '%s\n' "$mine" > "$(app_pgidfile te)"
        app_kill_group "$mine" te >/dev/null 2>&1; rc=$?
        echo "SURVIVED rc=$rc pgid=$mine"
        ;;
    uncorroborated-file-group)
        # A group id from the .pgid file that nothing else confirms. It is signalled only with
        # corroboration, because an empty group's id is reused like any other pid -- and the
        # target here is a live group with a process in it.
        setsid bash -c 'sleep 30' >/dev/null 2>&1 &
        victim=$!
        sleep 0.5
        vg="$(proc_pgid "$victim")"
        app_kill_group "$vg" te >/dev/null 2>&1; rc=$?
        sleep 1
        [[ -d "/proc/$victim" ]] && alive=yes || alive=no
        kill -KILL "$victim" 2>/dev/null
        echo "REFUSED rc=$rc victim_alive=$alive"
        ;;
    stop-app-in-my-own-group)
        # An app started by an ndt from before this fix: no session of its own, so its group IS
        # the caller's. Stop must not signal that group -- and must still finish the job through
        # the channel that does not need one.
        fix="$3/fixture"
        ( cd "$fix" && exec nohup "./$4" >>"$REPO/.test_run/logs/app_te.log" 2>&1 ) &
        pid=$!
        echo "$pid" > "$REPO/.test_run/pids/app_te.pid"
        sleep 2
        out="$(app_stop te 2>&1)"; rc=$?
        sleep 1
        # Counted first, then reaped: the count IS the assertion, and a helper that cleaned up
        # before counting would answer 0 for every version of ndt. The pattern carries this
        # run's own temp root, so no other run's fixtures -- and nothing else on the machine --
        # can match it. Never pkill -f: each pid is read from /proc and signalled by number.
        left=0; leftpids=""
        for p in /proc/[0-9]*; do
            q="${p#/proc/}"
            c="$(tr '\0' ' ' 2>/dev/null < "/proc/$q/cmdline")"
            case "$c" in *"$3/fixture/ndt-groupfix-"*) left=$((left + 1)); leftpids="$leftpids $q" ;; esac
        done
        echo "SURVIVED rc=$rc left=$left refused=$(case "$out" in *"refusing to signal it"*) echo yes ;; *) echo no ;; esac)"
        for q in $leftpids; do kill -TERM "$q" 2>/dev/null; done
        sleep 1
        for q in $leftpids; do [[ -d "/proc/$q" ]] && kill -KILL "$q" 2>/dev/null; done
        ;;
esac
HELPER
chmod +x "$TMPROOT/selfgroup.sh"

H1="$(setsid bash "$TMPROOT/selfgroup.sh" "$NDT" refuse-own-group "$TMPROOT/h1" "$FIXSIG" 2>/dev/null)"
check "🔴 app_kill_group refuses its own group -- the caller lives" yes "$(has "SURVIVED" "$H1")"
check "  and says so with rc 2"                    yes "$(has "rc=2" "$H1")"

H2="$(setsid bash "$TMPROOT/selfgroup.sh" "$NDT" uncorroborated-file-group "$TMPROOT/h2" "$FIXSIG" 2>/dev/null)"
check "an uncorroborated .pgid group is refused"   yes "$(has "rc=2" "$H2")"
check "  and its members are still alive"          yes "$(has "victim_alive=yes" "$H2")"

mkdir -p "$TMPROOT/h3"; cp -r "$FIXDIR" "$TMPROOT/h3/fixture"
# 🔴 Without NDT_GROUPFIX_CLOSE_STDOUT: with no group to signal, the log fd is the only
# channel left, and this case may only claim "stopped anyway" for children it can reach.
H3="$(env -u NDT_GROUPFIX_CLOSE_STDOUT setsid bash "$TMPROOT/selfgroup.sh" "$NDT" stop-app-in-my-own-group "$TMPROOT/h3" "$FIXSIG" 2>/dev/null)"
check "🔴 stopping an app that shares the caller's group does not kill the caller" \
      yes "$(has "SURVIVED" "$H3")"
check "  the group signal is refused, with a reason" yes "$(has "refused=yes" "$H3")"
check "  and the app is stopped anyway (log fd)"   yes "$(has "left=0" "$H3")"
block_end; fi

# --- 9. the disk half: the log has a size, a threshold, and a way down ------------
if block logsize; then
echo "log size (875 MB in 1h54m, on a filesystem at 85%)"

APP3="$(start_app)"
sleep 2
SIZE="$(app_log_bytes te)"
check "app_log_bytes reports a size"               yes "$( [[ "$SIZE" =~ ^[0-9]+$ ]] && (( SIZE > 0 )) && echo yes || echo no)"
OUT="$(apps_status 2>&1)"
check "apps status prints the log size"            yes "$(has "log " "$OUT")"

APP_LOG_MAX_BYTES=512
OUT="$(apps_status 2>&1)"
check "  and warns when it is over the cap"        yes "$(has "over 512 B" "$OUT")"

PRE="$(app_log_bytes te)"
OUT="$(apps_trim te 2>&1)"
POST="$(app_log_bytes te)"
check "trim truncates the log"                     yes "$( (( POST < PRE )) && echo yes || echo no)"
check "  keeps the tail"                           yes "$(yn test -s "$(app_logfile te).tail")"
check "  and says what it did"                     yes "$(has "truncated" "$OUT")"
# 🔴 The property that makes truncation work at all: app_spawn opens the log with `>>`, so the
# writer's next line lands at offset 0. Opened with `>` the offset survives the truncate and the
# file jumps straight back to its old size as a sparse file -- `du` drops, `ls -l` does not, and
# the disk is not saved.
sleep 2
AFTER="$(app_log_bytes te)"
check "🔴 the running app resumes at offset 0"     yes "$( (( AFTER < PRE )) && echo yes || echo no)"
check "  and is still running"                     yes "$(yn pid_is_app "$APP3" te)"

APP_LOG_MAX_BYTES=268435456
OUT="$(apps_trim te 2>&1)"
check "trim leaves an under-cap log alone"         yes "$(has "left alone" "$OUT")"

app_stop te >/dev/null 2>&1
block_end; fi

# --- 9b. a stop signals only what it can show to be the app's ---------------------
#
# [Co-developed with claude code -- Adam]
# A pid, a process group's number and a file name are all things another program can have later. A stop
# used to signal every member of the group written in app_<name>.pgid, one pid at a time, after refusing to
# signal the group as a whole; every process writing a file whose name began with the log's; and whatever
# had an app's pid by the time of the signal. Found by reading the code; not seen on a live fabric.
#
# Each case has a stand-in that must SURVIVE, and beside most of them one of the app's own that must not.
# The stand-ins are `sleep`s in sessions of their own, never children of this shell, so one that ends is
# collected at once and /proc shows it. A launcher that has ended was waited for before anything is asked.
# A number that changes hands between two readings is a reading that changes: the function that makes it
# is replaced in a subshell, so nothing here depends on the kernel handing out a number again in time.
echo "a stop signals only what it can show to be the app's"

S_STRANGER="ndt-groupfix-$$-stranger"
S_TE="/nonexistent/$FIXSIG"
S_OUTSIDE="$TMPROOT/scratch/wt-other"; mkdir -p "$S_OUTSIDE"; echo "gitdir: /nowhere" > "$S_OUTSIDE/.git"      # another checkout, nested
S_TTL=900      # the section is longer than a fixture of the others lives
S_LOG="$(app_logfile te)"; S_PIDF="$(app_pidfile te)"; S_PGIDF="$(app_pgidfile te)"
S_PID=""; S_GROUP=""; S_KIDS=()
S_N="$TMPROOT/s.calls"
# s_up <pid> <argv0> -- wait (30 s at most) until that process has its own command line.
s_up() {
    local end=$(( SECONDS + 30 ))
    until [[ "$(tr '\0' ' ' 2>/dev/null < "/proc/$1/cmdline")" == "$2 "* ]]; do
        (( SECONDS < end )) || return 1
        sleep 0.1
    done
}
# s_spawn <argv0> <cwd> <output file> [ignore-term] -- a process leading a group of its own; S_PID.
# s_start is the same without the check.
s_start() {
    S_PID="$( setsid bash -c '[[ -z "$5" ]] || trap "" TERM
                              cd "$2" && exec -a "$1" sleep "$3" >>"$4" 2>&1 </dev/null' \
              _ "$1" "$2" "$S_TTL" "$3" "${4:-}" >/dev/null 2>&1 </dev/null & echo "$!" >> "$FIXTURE_REG"; echo "$!" )"
}
s_spawn() {
    s_start "$@"
    check "premise: stand-in $S_PID runs and leads its own group" "yes $S_PID" \
          "$(yn s_up "$S_PID" "$1") $(ps -o pgid= -p "$S_PID" 2>/dev/null | tr -d ' ')"
}
# [Co-developed with claude code -- Adam] s_stranger -- STR, the stranger S2 starts and counts. S3, S7, S11, S17
# and the last block use the same one. One of them run alone starts its own, and that is no check of the suite:
# a stranger that does not come up ends the run without a summary.
STR=""
s_stranger() {
    [[ -z "$STR" ]] || return 0
    s_start "$S_STRANGER" "$S_OUTSIDE" /dev/null; STR="$S_PID"
    s_up "$STR" "$S_STRANGER" || { echo "  FAILED   the stranger of block $BLOCK did not come up"; exit 1; }
}
# s_leave <argv0> <cwd> <output file>... -- a launcher that starts one process per file and ends; S_GROUP, S_KIDS.
s_leave() {
    local a0="$1" dir="$2" p n=0; shift 2
    : > "$TMPROOT/s.kids"
    S_GROUP="$( setsid bash -c 'cd "$1" || exit 1; a0="$2"; ttl="$3"; kids="$4"; reg="$5"; shift 5
                                for out in "$@"; do
                                    ( exec -a "$a0" sleep "$ttl" >>"$out" 2>&1 </dev/null ) &
                                    echo "$!" >> "$reg"; echo "$!" >> "$kids"
                                done' _ "$dir" "$a0" "$S_TTL" "$TMPROOT/s.kids" "$FIXTURE_REG" "$@" \
                >/dev/null 2>&1 </dev/null & p=$!; wait "$p"; echo "$p" )"
    mapfile -t S_KIDS < "$TMPROOT/s.kids"
    for p in "${S_KIDS[@]}"; do
        s_up "$p" "$a0" && [[ "$(ps -o pgid= -p "$p" | tr -d ' ')" == "$S_GROUP" ]] && n=$((n + 1))
    done
    check "premise: the launcher $S_GROUP is gone and $# of its processes run in its group" "no $#" \
          "$(yn test -d "/proc/$S_GROUP") $n"
}
# A process that has ended and was not collected by its parent counts as ended.
s_alive() { case "$(ps -o stat= -p "$1" 2>/dev/null)" in ""|Z*) echo no ;; *) echo yes ;; esac; }
# s_lives <pid> -- for a process that must not have been signalled: a signal sent a moment ago has ended it by now.
s_lives() { sleep 0.5; s_alive "$1"; }
s_old() { printf '%s\n' "$2" > "$1"; touch -d '1 hour ago' "$1"; }
# The files a fixture writes its pids to go too: a number that an earlier case left there is somebody else's by now.
s_reset() { rm -f "$S_PIDF" "$S_PGIDF" "$TMPROOT/.test_run/logs"/app_te.log* "$TMPROOT/s.kids" "$TMPROOT/s.next"; SNAP=""; : > "$S_N"; }
# Only a number above 1 is signalled: 0 is the group this suite runs in, with whoever started it.
s_end() { local p; for p in "$@"; do [[ "$p" =~ ^[1-9][0-9]*$ ]] && (( p > 1 )) && kill -KILL "$p" 2>/dev/null; done; s_reset; }
# s_stop [shell code] -- app_stop in a subshell where the code has replaced what a case replaces; S_OUT, S_RC.
s_stop() {
    S_OUT="$( eval "${1:-}"; app_stop te 2>&1; echo "RC=$?" )"
    S_RC="$(sed -n 's/^RC=//p' <<<"$S_OUT" | tail -1)"
}
# s_ticks <n> -- code for a start time that reads 100 the first <n> times and 200 after that.
s_ticks() { printf 'proc_start_ticks() { echo x >> "$S_N"; if (( $(wc -l < "$S_N") <= %s )); then echo 100; else echo 200; fi; }' "$1"; }

# S1: the control. A recorded group with a writer of the log in it is the app's, all of it.
if block S1; then
s_reset
s_leave "$S_STRANGER" / "$S_LOG" /dev/null
printf '%s\n' "$S_GROUP" > "$S_PGIDF"
S_ORPH="$(apps_orphans 2>&1)"
check "S1 control: apps orphans says how to stop them"          yes "$(has "stop it with:  ndt apps stop te" "$S_ORPH")"
check "  and that nothing is in doubt"                          no  "$(has "does not signal them" "$S_ORPH")"
s_stop
check "S1 control: the group a log writer is in is stopped"     "no no" "$(s_alive "${S_KIDS[0]}") $(s_alive "${S_KIDS[1]}")"
check "  and the stop ends 0"                                   0 "$S_RC"
block_end; fi

# S2: the recorded number is a stranger's group now. Shown by the start time, or by the stale pidfile.
if block S2; then
s_reset
s_spawn "$S_STRANGER" "$S_OUTSIDE" /dev/null; STR="$S_PID"
s_old "$S_PGIDF" "$STR"
s_stop
check "🔴 S2 a stranger has the recorded group's number: not signalled" yes "$(s_lives "$STR")"
check "  🔴 it is no failure: nothing was running (rc 2)"        2 "$S_RC"
check "  it is said"                                            yes "$(has "process group $STR was not signalled: process $STR started" "$S_OUT")"
check "  and the record is removed"                             no  "$(yn test -e "$S_PGIDF")"
printf '%s\n' "$STR" > "$S_PGIDF"; s_old "$S_PIDF" "$STR"
s_stop
check "🔴 S2 the same, told by a stale pidfile: not signalled"   yes "$(s_lives "$STR")"
check "  🔴 and no failure either"                               2 "$S_RC"
block_end; fi

# S3: ours, writing to the log, beside a stranger with the old group's number.
if block S3; then
s_stranger
s_reset
s_spawn "$S_STRANGER" / "$S_LOG"; OUR="$S_PID"
s_old "$S_PGIDF" "$STR"
s_stop
check "S3 a log writer outside the recorded group is stopped"   no  "$(s_alive "$OUR")"
check "🔴 S3 and does not vouch for a stranger's group"          yes "$(s_lives "$STR")"
check "  the stop ends 0"                                       0 "$S_RC"
block_end; fi

# S4: a recorded group nobody writes the log from, its leader gone: whose it is cannot be told.
# S5 and S6 are about the same group, so the three are one block.
if block S4-S6; then
s_reset
s_leave "$S_STRANGER" / /dev/null; Q="${S_KIDS[0]}"
printf '%s\n' "$S_GROUP" > "$S_PGIDF"
S_ORPH="$(apps_orphans 2>&1)"; RC=$?
check "S4 apps orphans still counts it and names it"            "1 yes" "$RC $(has "pid $Q  (process group $S_GROUP)" "$S_ORPH")"
check "🔴 S4 and says that a stop will not signal it"            yes "$(has "nothing shows that process group $S_GROUP is te's: 'ndt apps stop te' names its processes and what to do, and does not signal them" "$S_ORPH")"
check "  🔴 and does not offer the stop as the remedy"           no  "$(has "stop it with:  ndt apps stop te" "$S_ORPH")"
s_stop
check "🔴 S4 a group nothing ties to the app: not signalled"     yes "$(s_lives "$Q")"
check "  🔴 the stop ends 1"                                     1 "$S_RC"
check "  🔴 it says what was not stopped"                        yes "$(has "what may be left of te is still running and was NOT stopped:" "$S_OUT")"
check "  with the pid and the group"                            yes "$(has "pid $Q  (process group $S_GROUP)" "$S_OUT")"
check "  and the file the group is recorded in"                 yes "$(has "process group $S_GROUP is recorded for te in $S_PGIDF," "$S_OUT")"
check "  and how to look"                                       yes "$(has "ps -fp $Q" "$S_OUT")"
check "  and what to remove"                                    yes "$(has "remove its record:  $(printf 'rm %q' "$S_PGIDF")" "$S_OUT")"
check "  nothing says that te was stopped"                      no  "$(has "te stopped" "$S_OUT")"
check "  and the record is kept"                                yes "$(yn test -e "$S_PGIDF")"
mkdir -p "$TMPROOT/a dir"; cp "$S_PGIDF" "$TMPROOT/a dir/app_te.pgid"
s_stop 'app_pgidfile() { echo "$REPO/a dir/app_$1.pgid"; }'
check "🔴 S4 a path with a space can be pasted"                  yes "$(has "rm $TMPROOT/a\\ dir/app_te.pgid" "$S_OUT")"

# S5: the same beside a log writer that is not in that group: ours is stopped, the group is named.
s_spawn "$S_STRANGER" / "$S_LOG"; OUR="$S_PID"
s_stop
check "S5 the log writer beside it is stopped"                  no  "$(s_alive "$OUR")"
check "🔴 S5 a writer vouches only for a group it is in"         yes "$(s_lives "$Q")"
check "  🔴 and the stop ends 1 over what is left"               1 "$S_RC"

# S6: the group was the app's at the look and is not shown to be at the signal.
s_stop 'eval "real_$(declare -f app_group_shown)"
app_group_shown() { [[ -e "$S_N.shown" ]] || { : > "$S_N.shown"; return 0; }; real_app_group_shown "$@"; }'
check "🔴 S6 the group is asked again at the signal: not signalled" yes "$(s_lives "$Q")"
check "  and the stop ends 1"                                   1 "$S_RC"
s_end "$Q"
block_end; fi

# S7: an app that runs without its pidfile, and an old group number that a stranger has now.
if block S7; then
s_stranger
s_spawn "$S_TE" "$TMPROOT" /dev/null; OUR="$S_PID"
SNAP="$OUR $S_TE"; s_old "$S_PGIDF" "$STR"
s_stop
check "S7 the untracked app is stopped"                         no  "$(s_alive "$OUR")"
check "🔴 S7 the stranger with the old number is not"            yes "$(s_lives "$STR")"
check "  the stop ends 0"                                       0 "$S_RC"
block_end; fi

# S8: another checkout's instance of the same app has a number this checkout wrote down.
if block S8; then
s_reset
s_spawn "$S_TE" "$S_OUTSIDE" /dev/null; THEIRS="$S_PID"
SNAP="$THEIRS $S_TE"; s_old "$S_PIDF" "$THEIRS"
s_stop
check "🔴 S8 another checkout's te has our pidfile's number: not signalled" yes "$(s_lives "$THEIRS")"
check "  and nothing of ours was running (rc 2)"                2 "$S_RC"
s_reset; SNAP="$THEIRS $S_TE"; s_old "$S_PGIDF" "$THEIRS"
s_stop
check "🔴 S8 it has our group's number: not signalled"           yes "$(s_lives "$THEIRS")"
s_end "$THEIRS"
s_leave "$S_TE" "$S_OUTSIDE" /dev/null; THEIRS="${S_KIDS[0]}"
SNAP="$THEIRS $S_TE"; printf '%s\n' "$S_GROUP" > "$S_PGIDF"
s_stop
check "🔴 S8 it is in a group with our number, the leader gone: not signalled" yes "$(s_lives "$THEIRS")"
s_end "$THEIRS"
block_end; fi

# S9: an app started without a session of its own, in the group of whatever started it.
if block S9; then
STARTER="$( setsid bash -c '( cd "$1"; exec -a "$2" sleep "$4" >>"$5" 2>&1 </dev/null & echo "$!" | tee -a "$7" > "$6" )
                                   exec -a "$3" sleep "$4"' \
                   _ "$TMPROOT" "$S_TE" "$S_STRANGER" "$S_TTL" "$S_LOG" "$TMPROOT/s.kids" "$FIXTURE_REG" \
                   >/dev/null 2>&1 </dev/null & echo "$!" >> "$FIXTURE_REG"; echo "$!" )"
check "premise: the starter runs"                               yes "$(yn s_up "$STARTER" "$S_STRANGER")"
OUR="$(cat "$TMPROOT/s.kids")"
check "premise: the app runs in the starter's group"            "yes $STARTER" "$(yn s_up "$OUR" "$S_TE") $(ps -o pgid= -p "$OUR" | tr -d ' ')"
printf '%s\n' "$OUR" > "$S_PIDF"; SNAP="$OUR $S_TE"
s_stop
check "S9 the app is stopped"                                   no  "$(s_alive "$OUR")"
check "🔴 S9 the program that started it is not"                 yes "$(s_lives "$STARTER")"
check "  it is said"                                            yes "$(has "runs in it and does not lead it" "$S_OUT")"
check "  🔴 with the pid of the other program in it"             yes "$(has "other programs are in it (pid $STARTER)" "$S_OUT")"
check "  🔴 and the stop ends 0"                                 0 "$S_RC"
s_end "$STARTER"
block_end; fi

# S10: files whose names only begin with the log's, and the log's own earlier generations.
if block S10; then
s_spawn "$S_STRANGER" "$S_OUTSIDE" "$S_LOG.gz"; GZ="$S_PID"
s_spawn "$S_STRANGER" "$S_OUTSIDE" "$S_LOG.prev.txt"; TXT="$S_PID"
s_stop
check "🔴 S10 a program writing app_te.log.gz is not signalled"  "yes yes" "$(s_lives "$GZ") $(s_alive "$TXT")"
check "  and nothing was running (rc 2)"                        2 "$S_RC"
s_spawn "$S_STRANGER" / "$S_LOG.prev"; OUR="$S_PID"
s_spawn "$S_STRANGER" / "$S_LOG.prev2"; OUR2="$S_PID"
s_spawn "$S_STRANGER" / "$S_LOG"; OUR3="$S_PID"; rm -f "$S_LOG"
s_stop
check "🔴 S10 control: an earlier run's process, writing the renamed log, is stopped" "no no" "$(s_alive "$OUR") $(s_alive "$OUR2")"
check "  and one whose log was deleted"                         no  "$(s_alive "$OUR3")"
check "  the stop ends 0, and the other two still run"          "0 yes yes" "$S_RC $(s_alive "$GZ") $(s_alive "$TXT")"
s_end "$GZ" "$TXT"
block_end; fi

# S11: the number went to another process between the look and the signal.
if block S11; then
s_stranger
s_stop "app_probe() { APP_STATE=pidfile-lost-but-alive; APP_LIVE_PIDS=($STR); }"
check "🔴 S11 a pid that was the app at the look is a stranger's now: not signalled" yes "$(s_lives "$STR")"
s_stop "app_log_writers() { [[ -n \"\${2:-}\" ]] || echo $STR; }"
check "🔴 S11 a pid that wrote to the log at the look and does not now: not signalled" yes "$(s_lives "$STR")"
check "  🔴 it is named and the stop ends 1"                     "yes 1" "$(has "pid $STR was NOT stopped" "$S_OUT") $S_RC"
s_reset
s_spawn "$S_TE" "$TMPROOT" "$S_LOG"; OUR="$S_PID"
app_kill_pid "$OUR" te 1 >/dev/null 2>&1
check "🔴 S11 the start time differs before TERM: not signalled" yes "$(s_lives "$OUR")"
app_kill_by_existence "$OUR" te "a test" 1 >/dev/null 2>&1
check "🔴 S11 the same for a pid found by the log"               yes "$(s_lives "$OUR")"
printf '%s\n' "$OUR" > "$S_PGIDF"
: > "$S_N"; ( eval "$(s_ticks 1)"; app_kill_group "$OUR" te ) >/dev/null 2>&1
check "🔴 S11 the same for a group"                              yes "$(s_lives "$OUR")"
s_end "$OUR"
# And between TERM and KILL. The stand-in ignores TERM, so it is there when KILL is due; the start time
# changes at the last reading before it (one at the start, one before TERM, ten in the wait).
s_spawn "$S_TE" "$TMPROOT" "$S_LOG" ignore-term; OUR="$S_PID"
printf '%s\n' "$OUR" > "$S_PGIDF"
: > "$S_N"; ( sleep() { :; }; eval "$(s_ticks 12)"; app_kill_pid "$OUR" te ) >/dev/null 2>&1
check "🔴 S11 the start time differs before KILL: not killed"    yes "$(s_lives "$OUR")"
: > "$S_N"; ( sleep() { :; }; eval "$(s_ticks 12)"; app_kill_by_existence "$OUR" te "a test" ) >/dev/null 2>&1
check "🔴 S11 before KILL, the same for a pid found by the log"  yes "$(s_lives "$OUR")"
: > "$S_N"; ( sleep() { :; }; eval "$(s_ticks 12)"; app_kill_group "$OUR" te ) >/dev/null 2>&1
check "🔴 S11 before KILL, the same for a group"                 yes "$(s_lives "$OUR")"
s_stop
check "S11 control: with its own start time it is killed"       "no 0" "$(s_alive "$OUR") $S_RC"
block_end; fi

# S12: the app by its command line, and nothing else of it can be read.
if block S12; then
s_reset
s_spawn "$S_TE" "$TMPROOT" /dev/null; OUR="$S_PID"; SNAP="$OUR $S_TE"
s_stop 'proc_cwd_link() { return 1; }; proc_fd_links() { return 2; }'
check "🔴 S12 an app that cannot be looked inside is not signalled" yes "$(s_lives "$OUR")"
check "  🔴 it is named, with the reason"                        yes "$(has "pid $OUR was NOT stopped: cannot read /proc/$OUR/cwd" "$S_OUT")"
check "  🔴 it says whose it may be, and what 'ndt down' does meanwhile" yes "$(has "if it is another user's, it is theirs to stop, and 'ndt down' ends 1 while it runs" "$S_OUT")"
check "  🔴 and the stop ends 1"                                 1 "$S_RC"
s_stop
check "S12 control: the same app, readable, is stopped"         "no 0" "$(s_alive "$OUR") $S_RC"
block_end; fi

# (An editor that has the app's script open is in tests/shell/test_ndt_app_orphans.sh, sections 1 and 5b.)

# S14: the machine's clock was set forward after the app started: every file looks older than the app.
if block S14; then
s_reset
s_spawn "$S_TE" / "$S_LOG"; OUR="$S_PID"; SNAP="$OUR $S_TE"
s_old "$S_PIDF" "$OUR"; s_old "$S_PGIDF" "$OUR"
app_probe te
check "🔴 S14 its own app, writing its log, is still the tracked one" running "$APP_STATE"
s_stop
check "  🔴 and its stop is an ordinary one"                     "no 0 yes" "$(s_alive "$OUR") $S_RC $(has "te stopped (was: running)" "$S_OUT")"
# The same for a group whose leader is not the app by its name: the log ties it, and a quiet member goes too.
s_reset
S_PID="$( setsid bash -c '( exec -a "$1" sleep "$2" >/dev/null 2>&1 </dev/null ) & echo "$!" | tee -a "$5" > "$4"
                          exec -a "$1" sleep "$2" >>"$3" 2>&1 </dev/null' \
          _ "$S_STRANGER" "$S_TTL" "$S_LOG" "$TMPROOT/s.kids" "$FIXTURE_REG" >/dev/null 2>&1 </dev/null \
          & echo "$!" >> "$FIXTURE_REG"; echo "$!" )"
OUR="$S_PID"
check "premise: the leader runs"                                yes "$(yn s_up "$OUR" "$S_STRANGER")"
Q="$(cat "$TMPROOT/s.kids")"
check "premise: and its quiet child, in its group"              "yes $OUR" "$(yn s_up "$Q" "$S_STRANGER") $(ps -o pgid= -p "$Q" | tr -d ' ')"
s_old "$S_PGIDF" "$OUR"
s_stop
check "🔴 S14 the log is asked before the times: the whole group is stopped" "no no 0" "$(s_alive "$OUR") $(s_alive "$Q") $S_RC"
block_end; fi

# S15: an app in a group it does not lead, with a child that does not write the log (an ndt from before apps
# had sessions of their own started them like that).
if block S15; then
cat > "$TMPROOT/s_family.sh" <<'FAMILY'
#!/usr/bin/env bash
# $1 the app's argv0, $2 the others', $3 ttl, $4 the log, $5 prefix of the pid files, $6 register, $7 stay or go
# The app is started below a shell that ends, so it is nobody's child here and is collected when it ends.
( (   ( exec -a "$2" sleep "$3" >/dev/null 2>&1 </dev/null ) &
      echo "$!" | tee -a "$6" > "$5.quiet"
      exec -a "$1" sleep "$3" >>"$4" 2>&1 </dev/null ) &
  echo "$!" | tee -a "$6" > "$5.app" )
[[ "$7" == stay ]] && exec -a "$2" sleep "$3" >/dev/null 2>&1 </dev/null
exit 0
FAMILY
s_family() {   # <stay|go> -- STARTER, OUR and Q
    local end=$(( SECONDS + 30 ))
    s_reset; rm -f "$TMPROOT/s.fam.quiet" "$TMPROOT/s.fam.app"
    STARTER="$( setsid bash "$TMPROOT/s_family.sh" "$S_TE" "$S_STRANGER" "$S_TTL" "$S_LOG" "$TMPROOT/s.fam" "$FIXTURE_REG" "$1" \
                >/dev/null 2>&1 </dev/null & p=$!; echo "$p" >> "$FIXTURE_REG"; [[ "$1" == stay ]] || wait "$p"; echo "$p" )"
    until [[ -s "$TMPROOT/s.fam.quiet" && -s "$TMPROOT/s.fam.app" ]]; do (( SECONDS < end )) || break; sleep 0.1; done
    OUR="$(cat "$TMPROOT/s.fam.app")"; Q="$(cat "$TMPROOT/s.fam.quiet")"
    check "premise: the app and its quiet child run in group $STARTER ($1)" "yes yes $STARTER $STARTER $OUR" \
          "$(yn s_up "$OUR" "$S_TE") $(yn s_up "$Q" "$S_STRANGER") $(ps -o pgid= -p "$OUR" | tr -d ' ') $(ps -o pgid= -p "$Q" | tr -d ' ') $(ps -o ppid= -p "$Q" | tr -d ' ')"
    printf '%s\n' "$OUR" > "$S_PIDF"; SNAP="$OUR $S_TE"
}
s_family go
s_stop
check "🔴 S15 nobody else is in the group: the app and its quiet child are stopped" "no no 0" "$(s_alive "$OUR") $(s_alive "$Q") $S_RC"
s_family stay
S_ORPH="$(apps_orphans 2>&1)"
check "S15 with the starter in it: apps orphans says a stop will not signal the child" yes \
      "$(has "'ndt apps stop te' names the ones started by te in a group it does not lead, and does not signal them" "$S_ORPH")"
check "  🔴 and does not offer the stop as its remedy"           no  "$(has "stop it with:  ndt apps stop te" "$S_ORPH")"
s_stop
check "🔴 S15 the app is stopped, the starter and the child are not signalled" "no yes yes" "$(s_alive "$OUR") $(s_lives "$STARTER") $(s_alive "$Q")"
check "  🔴 the child is named"                                  yes "$(has "pid $Q was NOT stopped: te started it" "$S_OUT")"
check "  the starter is not"                                    no  "$(has "pid $STARTER was NOT" "$S_OUT")"
check "  🔴 and the stop does not say ok over it"                "1 no" "$S_RC $(has "te stopped" "$S_OUT")"
s_end "$STARTER" "$Q"
block_end; fi

# S16: a job of somebody's shell has the recorded number. ndt writes a group down only when it has a session
# of its own, and a shell's job has not.
if block S16; then
S_PID="$( setsid bash -c 'set -m; ( exec -a "$1" sleep "$2" >/dev/null 2>&1 </dev/null ) & echo "$!" | tee -a "$4" > "$3"
                          exec -a "$1" sleep "$2"' _ "$S_STRANGER" "$S_TTL" "$TMPROOT/s.kids" "$FIXTURE_REG" \
          >/dev/null 2>&1 </dev/null & echo "$!" >> "$FIXTURE_REG"; echo "$!" )"
check "premise: the shell runs"                                 yes "$(yn s_up "$S_PID" "$S_STRANGER")"
JOB="$(cat "$TMPROOT/s.kids")"
check "premise: its job leads a group and no session"           "yes $JOB $S_PID" "$(yn s_up "$JOB" "$S_STRANGER") $(ps -o pgid= -o sid= -p "$JOB" | xargs)"
printf '%s\n' "$JOB" > "$S_PGIDF"
s_stop
check "🔴 S16 a shell's job with the recorded number: not signalled" yes "$(s_lives "$JOB")"
check "  🔴 and no failure: it is in another session"            "2 yes" "$S_RC $(has "it is in session $S_PID" "$S_OUT")"
s_end "$JOB" "$S_PID"
block_end; fi

# S17: the question about one pid is about that pid. (It is printed once for each of its files on the log.)
if block S17; then
s_stranger
s_spawn "$S_STRANGER" / "$S_LOG"; OUR="$S_PID"
s_spawn "$S_STRANGER" / "$S_LOG"; OUR2="$S_PID"
check "🔴 S17 who writes the log, asked of one pid: that one"    "$OUR" "$(app_log_writers te "$OUR" | sort -u)"
check "🔴 S17 and nobody, asked of one that does not"            ""     "$(app_log_writers te "$STR")"
s_end "$OUR" "$OUR2"
block_end; fi

# S18: each tie by itself.
if block S18; then
s_spawn "$S_TE" / /dev/null; OUR="$S_PID"; printf '%s\n' "$OUR" > "$S_PIDF"
s_stop 'app_kill_group() { return 2; }'      # its group would be enough, so it is taken away
check "🔴 S18 an app only its pidfile ties to this checkout is stopped" "no 0" "$(s_alive "$OUR") $S_RC"
s_spawn "$S_TE" / "$S_LOG"; OUR="$S_PID"; SNAP="$OUR $S_TE"
s_stop 'proc_cwd_link() { return 1; }; proc_fd_links() { return 2; }'
check "🔴 S18 an app only its log ties to this checkout is stopped" "no 0" "$(s_alive "$OUR") $S_RC"
block_end; fi

# S19: a start time that cannot be read: nothing is sent, and nothing claims that something was.
if block S19; then
s_reset
s_spawn "$S_TE" "$TMPROOT" /dev/null; OUR="$S_PID"
S_OUT="$( proc_start_ticks() { return 1; }; app_kill_pid "$OUR" te 2>&1; echo "RC=$?" )"
check "🔴 S19 no start time: not signalled"                      yes "$(s_lives "$OUR")"
check "  🔴 and it says so"                                      "yes no yes" "$(has "was NOT signalled" "$S_OUT") $(has "STILL RUNNING" "$S_OUT") $(has "RC=1" "$S_OUT")"
S_OUT="$( proc_start_ticks() { return 1; }; app_kill_by_existence "$OUR" te "a test" 2>&1; echo "RC=$?" )"
check "🔴 S19 the same for a pid found by the log"               "yes yes no yes" "$(s_lives "$OUR") $(has "was NOT signalled" "$S_OUT") $(has "STILL RUNNING" "$S_OUT") $(has "RC=1" "$S_OUT")"
s_end "$OUR"
block_end; fi

# S20: 'ndt down --deep' stops whoever holds a port of the table, and the same holds for a number there.
if block S20; then
s_deep() {   # <code that defines ndt_port_listener_pids> [more code] -- what it printed is in S_OUT
    S_OUT="$( eval 'ndt_port_rows() { echo "9000|tcp|apps|a test|a test"; }; ndt_port_open() { return 0; }'; eval "$1"; eval "${2:-}"; deep_sweep 2>&1 )"
}
s_spawn "$S_STRANGER" "$S_OUTSIDE" /dev/null; H="$S_PID"
rm -f "$S_N.held"
s_deep "ndt_port_listener_pids() { [[ -e '$S_N.held' ]] || { : > '$S_N.held'; echo $H; }; }"
check "🔴 S20 it does not hold the port any more: not signalled" yes "$(s_lives "$H")"
: > "$S_N"; s_deep "ndt_port_listener_pids() { echo $H; }" "$(s_ticks 1)"
check "🔴 S20 the number changed hands before TERM: not signalled" yes "$(s_lives "$H")"
check "  🔴 and it is not called killed or removed"              "no no" "$(has "killing" "$S_OUT") $(has "removed" "$S_OUT")"
s_deep "ndt_port_listener_pids() { echo $H; }" 'proc_start_ticks() { return 1; }'
check "🔴 S20 no start time: not signalled"                      yes "$(s_lives "$H")"
check "  🔴 and it says so, not that it was killed or that nothing is left" "yes no no no" \
      "$(has "pid $H holds :9000 and was NOT signalled" "$S_OUT") $(has "killing" "$S_OUT") $(has "removed" "$S_OUT") $(has "nothing left" "$S_OUT")"
s_deep "ndt_port_listener_pids() { echo $H; }"
check "S20 control: the holder of the port is stopped"          no  "$(s_alive "$H")"
check "  and that is said and counted"                          "yes yes" "$(has "(pid $H) holding :9000" "$S_OUT") $(has "deep sweep removed 1 stray listener(s)" "$S_OUT")"
s_spawn "$S_STRANGER" "$S_OUTSIDE" /dev/null ignore-term; H="$S_PID"
: > "$S_N"; s_deep "ndt_port_listener_pids() { echo $H; }" "$(s_ticks 13); sleep() { :; }"
check "🔴 S20 the number changed hands before KILL: not killed"  yes "$(s_lives "$H")"
s_end "$H"
block_end; fi

# --- 9c. a group is empty when the system says so, not when a list has nobody of it ------------
#
# [Co-developed with claude code -- Adam]
# The members of a group are found by making a list of all pids and reading each one's stat. A process that is
# started after the list was made is not on it, and the process that started it may have ended by the time it is
# read. A stop then said `process group N: empty`, did not send the KILL that was due, and ended 1 with the new
# process STILL RUNNING. It showed up now and then on a busy machine, in section 6 of this suite.
#
# Nothing here waits for that to happen. app_proc_pids, which makes the list, is replaced: it hands over a list
# made earlier ($S_N.list) as often as $S_N.old says, and a new one after that. The processes, the groups, the
# signals and the system's answer about the group are real, except where a case says otherwise.
echo "a group is empty when the system says so"

s_list_now() { app_proc_pids > "$S_N.list"; }                                    # the earlier list: who runs now
s_arm() { : > "$S_N.asked"; : > "$S_N.sent"; echo "$1" > "$S_N.old"; }           # the next <n> lists are the earlier one
s_sent() { paste -sd';' "$S_N.sent"; }
s_after_term() { :; }                                                            # what a case does when TERM was sent
s_at_kill() { builtin kill "$@"; }                                               # and in the place of a KILL
S_LISTS='eval "real_$(declare -f app_proc_pids)"
app_proc_pids() {
    local n; n="$(cat "$S_N.old")"; echo x >> "$S_N.asked"
    if (( n > 0 )); then echo "$(( n - 1 ))" > "$S_N.old"; cat "$S_N.list"; else real_app_proc_pids; fi
}
'
S_KILLS='kill() {
    echo "$*" >> "$S_N.sent"
    if [[ "$1" == -KILL ]]; then s_at_kill "$@"; return; fi
    builtin kill "$@"
    if [[ "$1" == -TERM ]]; then s_after_term; fi
}
'
# The waits of a stop are short here. The second after a KILL stays: a process that was killed has to be collected.
S_QUICK='sleep() { if [[ "$1" == 1 ]]; then command sleep 1; else command sleep 0.05; fi; }
'

# s_handover -- OUR: the app, leading its group and writing the log, that starts another process when it is told to
# end and ends itself. The new process does not write the log. The file has the app's name, for a case with a pidfile.
mkdir -p "$TMPROOT/handover"
cat > "$TMPROOT/handover/$FIXSIG" <<'HANDOVER'
#!/usr/bin/env bash
# $1 the argv0 of the process it starts when it is told to end, $2 seconds to live, $3 where that one's pid goes,
# $4 the register, $5 a fifo
trap '( exec -a "$1" sleep "$2" >/dev/null 2>&1 </dev/null ) & echo "$!" >> "$4"; echo "$!" > "$3"; exit 0' TERM
while (( SECONDS < $2 )); do read -r -t 1 _ <> "$5"; done
HANDOVER
mkfifo "$TMPROOT/handover/fifo"
s_handover() {
    local end=$(( SECONDS + 30 )) up=yes
    s_reset
    OUR="$( setsid bash "$TMPROOT/handover/$FIXSIG" "$S_STRANGER" "$S_TTL" "$TMPROOT/s.next" "$FIXTURE_REG" "$TMPROOT/handover/fifo" \
            >>"$S_LOG" 2>&1 </dev/null & echo "$!" >> "$FIXTURE_REG"; echo "$!" )"
    # Its trap is set by its first command, and it waits on the fifo after that. It opens the fifo again every second,
    # so having seen it once is the answer.
    until [[ "$(ls -l "/proc/$OUR/fd" 2>/dev/null)" == *handover/fifo* ]]; do
        (( SECONDS < end )) || { up=no; break; }
        sleep 0.1
    done
    check "premise: the app runs, leads its group and has its trap" "$OUR yes" "$(ps -o pgid= -p "$OUR" 2>/dev/null | tr -d ' ') $up"
    : > "$S_N.then"
}
# s_handed_over <n> -- TERM was sent: once the app has ended and the one it started runs, the next <n> lists are the
# one from before that. What it waited for is in $S_N.then.
s_handed_over() {
    local end=$(( SECONDS + 30 )) next=""
    [[ ! -s "$S_N.then" ]] || return 0
    until [[ -n "$next" && ! -d "/proc/$OUR" ]]; do
        (( SECONDS < end )) || break
        command sleep 0.05
        next="$(cat "$TMPROOT/s.next" 2>/dev/null)"
    done
    s_up "${next:-none}" "$S_STRANGER"
    echo "$(s_alive "$OUR") $(s_alive "${next:-none}")" > "$S_N.then"
    echo "$1" > "$S_N.old"
}
s_next() { NEXT="$(cat "$TMPROOT/s.next" 2>/dev/null)"; NEXT="${NEXT:-none}"; }      # never an empty word or 0: it is signalled at the end

# S21: one list that was made too early.
if block S21; then
s_handover
printf '%s\n' "$OUR" > "$S_PGIDF"
s_list_now; s_arm 0
s_after_term() { s_handed_over 1; }
s_stop "$S_LISTS$S_KILLS$S_QUICK"
s_next
check "premise: an old list was read when the app had ended and a new process of its group ran" "no yes 0" \
      "$(cat "$S_N.then") $(cat "$S_N.old")"
check "🔴 S21 a process started while the app was told to end is stopped" no "$(s_alive "$NEXT")"
check "  🔴 by the KILL that its group gets after the wait"      "-TERM -$OUR;-KILL -$OUR" "$(s_sent)"
check "  🔴 and that stop ends 0"                                "0 no" "$S_RC $(has "STILL RUNNING" "$S_OUT")"
s_end "$NEXT" "$OUR"
s_after_term() { :; }

# The other answers that were taken from such a list: the last look of a stop, the pidfile, and a stop that
# finds nothing but the group.
s_list_now
s_spawn "$S_STRANGER" / /dev/null; Q="$S_PID"
printf '%s\n' "$Q" > "$S_PGIDF"; s_arm 1
( eval "$S_LISTS$S_QUICK"; app_verify_stopped te ) >/dev/null 2>&1
check "🔴 S21 the last look of a stop does not say that nothing is left" 1 "$?"
S_DEAD="$(bash -c 'echo "$$"')"
printf '%s\n' "$S_DEAD" > "$S_PIDF"; s_arm 1
check "🔴 S21 a pidfile is not stale while its group has that process" group \
      "$( eval "$S_LISTS"; pidfile_judge "$S_PIDF"; echo "$PF_STATE" )"
rm -f "$S_PIDF"; s_arm 1
s_stop "$S_LISTS$S_QUICK"
check "🔴 S21 the record of that group is not thrown away, and the stop ends 1" "1 yes" "$S_RC $(yn test -e "$S_PGIDF")"
check "  🔴 the process is named"                                yes "$(has "pid $Q  (process group $Q)" "$S_OUT")"
check "  and not signalled: nothing shows that it is the app's" yes "$(s_lives "$Q")"
s_end "$Q"
block_end; fi

# S22: no list ever shows it, and the system says that somebody is there.
if block S22; then
s_reset; s_list_now
s_spawn "$S_STRANGER" / /dev/null; Q="$S_PID"
s_arm 9999
check "🔴 S22 no list shows who is in the group: rc 3 and no pid, not 'empty'" "3 " \
      "$( eval "$S_LISTS"; out="$(app_group_pids "$Q")"; echo "$? $out" )"
check "  🔴 after five lists, and not for ever"                  5 "$(grep -c . "$S_N.asked")"
# Nobody in it may be signalled, as in another user's group. The answer of `kill` is a stand-in: the suite has no
# second user. Its form is the one bash gives for a group of root's.
s_arm 9999
check "🔴 S22 the same when nobody in it may be signalled"       "3 " \
      "$( eval "$S_LISTS"
          builtin() { [[ "$1 $2" == "kill -0" ]] || { command builtin "$@"; return; }
                      echo "ndt: line 1: kill: ($4) - Operation not permitted" >&2; return 1; }
          out="$(app_group_pids "$Q")"; echo "$? $out" )"

printf '%s\n' "$Q" > "$S_PGIDF"; s_arm 9999
S_ORPH="$( eval "$S_LISTS"; apps_orphans 2>&1; echo "RC=$?" )"
check "🔴 S22 apps orphans does not say that nothing is there"   "yes yes" \
      "$(has "RC=2" "$S_ORPH") $(has "a process is in te's recorded group ($Q), and /proc does not show which" "$S_ORPH")"
s_arm 9999
s_stop "$S_LISTS$S_QUICK"
check "🔴 S22 a stop that finds nothing else ends 1 and keeps the record" "1 yes" "$S_RC $(yn test -e "$S_PGIDF")"
check "  🔴 it says that the group is not empty"                 yes "$(has "process group $Q, recorded for te, is NOT empty" "$S_OUT")"
check "  🔴 and how to look at it"                               yes "$(has "ps -eo pgid,pid,user,args | awk 'NR == 1 || \$1 == $Q'" "$S_OUT")"
check "  nothing is signalled"                                  yes "$(s_lives "$Q")"
printf '%s\n' "$Q" > "$S_PGIDF"; printf '%s\n' "$(bash -c 'echo "$$"')" > "$S_PIDF"; s_arm 9999
check "🔴 S22 the pidfile is not stale"                          "group yes" \
      "$( eval "$S_LISTS"; pidfile_judge "$S_PIDF"; echo "$PF_STATE $(has "its process group $Q is not empty" "$PF_WHY")" )"
rm -f "$S_PIDF"; s_arm 9999
( eval "$S_LISTS$S_QUICK"; app_verify_stopped te ) >/dev/null 2>&1
check "🔴 S22 the last look of a stop does not say that nothing is left, or only that it could not look" 1 "$?"
s_arm 5
check "  🔴 it looks again before it answers"                    yes \
      "$(has "pid $Q  (process group $Q)" "$( eval "$S_LISTS$S_QUICK"; app_verify_stopped te 2>&1 )")"

# The same for `ndt down`, for an app that has ended: alone, and beside a process that can be stopped.
s_down() {
    S_OUT="$( eval "$S_LISTS$S_QUICK"; app_left_behind te; a=$?; down_left_behind te 2>&1; echo "RC=$a $?" )"
    S_RC="$(sed -n 's/^RC=//p' <<<"$S_OUT" | tail -1)"
}
s_arm 9999; s_down
check "🔴 S22 ndt down: it is something left running, and a failure" "0 1 yes" \
      "$S_RC $(has "process group $Q, recorded for te, is NOT empty" "$S_OUT")"
# After a stop that could not see into it: `ndt down` sends the user to the next stop, and that one finds a recorded
# group and names it. So `ndt down` counts it and prints nothing more.
s_arm 9999
check "🔴 S22 ndt down: a recorded group that a stop could not see into is counted, and the next stop names it" "0 " \
      "$( eval "$S_LISTS$S_QUICK"; APP_STOP_GROUP="te $Q"; out="$(down_still_there te 2>&1)"; echo "$? $out" )"
s_spawn "$S_STRANGER" / "$S_LOG"; OUR="$S_PID"
printf '%s\n' "$Q" > "$S_PGIDF"; s_arm 9999; s_down
check "🔴 S22 ndt down: the log writer beside it is stopped, and it does not say that this was all" "no 0 1 no" \
      "$(s_alive "$OUR") $S_RC $(has "stopped what te left running" "$S_OUT")"
check "  and the one in the group is not signalled"             yes "$(s_lives "$Q")"
s_end "$Q" "$OUR"

# Seen before TERM and not after it. The stand-in ignores TERM, and it writes the log.
s_list_now
s_spawn "$S_TE" "$TMPROOT" "$S_LOG" ignore-term; OUR="$S_PID"
printf '%s\n' "$OUR" > "$S_PGIDF"; s_arm 9999
check "🔴 S22 nobody is seen in the group at the first look: not empty, and nothing is sent" "3 " \
      "$( eval "$S_LISTS$S_KILLS$S_QUICK"; app_kill_group "$OUR" te >/dev/null 2>&1; echo "$? $(s_sent)" )"
s_arm 0
s_after_term() { echo 9999 > "$S_N.old"; }
check "🔴 S22 nobody is seen in the group after TERM: not empty" 3 \
      "$( eval "$S_LISTS$S_KILLS$S_QUICK"; app_kill_group "$OUR" te >/dev/null 2>&1; echo "$?" )"
check "  and no KILL follows from that"                         "-TERM -$OUR yes" "$(s_sent) $(s_lives "$OUR")"
# The same after KILL, which this stand-in is spared: it stands for a process that a KILL did not end.
s_after_term() { :; }
s_at_kill() { echo 9999 > "$S_N.old"; }
s_arm 0
check "🔴 S22 nobody is seen in the group after KILL: not empty" 3 \
      "$( eval "$S_LISTS$S_KILLS$S_QUICK"; app_kill_group "$OUR" te >/dev/null 2>&1; echo "$?" )"
s_at_kill() { builtin kill "$@"; }
# In a whole stop it is then found by the log and ended by its pid, and the system says that the group is empty.
s_after_term() { echo 9999 > "$S_N.old"; }
s_arm 0
s_stop "$S_LISTS$S_KILLS$S_QUICK"
check "🔴 S22 a stop does not call such a group empty"           "no yes" \
      "$(has "process group $OUR: empty" "$S_OUT") $(has "process group $OUR: not empty, and /proc does not show who is in it; asked again once any pids below are stopped" "$S_OUT")"
check "  and ends 0 when the process was ended another way"     "0 no" "$S_RC $(s_alive "$OUR")"
s_after_term() { :; }
s_end "$OUR"

# No file records the group: the pidfile leads to it, and once the app has ended nothing does. The stop and `ndt down`
# remember it. (An app that was started without a session of its own has no .pgid, or the file was removed.)
s_handover
printf '%s\n' "$OUR" > "$S_PIDF"; s_list_now; s_arm 0
s_after_term() { s_handed_over 9999; }
S_OUT="$( eval "$S_LISTS$S_KILLS$S_QUICK"; app_stop te 2>&1; echo "RC=$?"
          down_still_there te > "$S_N.down" 2>&1; echo "DOWN=$?" )"
s_next
check "premise: the app had ended and a new process of its group ran" "no yes" "$(cat "$S_N.then")"
check "🔴 S22 no file records the group: the stop does not say that the app was stopped" "yes no" "$(has "RC=1" "$S_OUT") $(has "te stopped" "$S_OUT")"
check "  🔴 it says that the group is not empty and that no file records it" yes \
      "$(has "process group $OUR, which te ran in, is NOT empty, and no file records it" "$S_OUT")"
check "  🔴 ndt down counts it, and names the group"             "yes yes" \
      "$(has "DOWN=0" "$S_OUT") $(has "process group $OUR, which te ran in, is NOT empty" "$(cat "$S_N.down")")"
check "  no KILL was sent and no record was made"               "-TERM -$OUR yes no" "$(s_sent) $(s_alive "$NEXT") $(yn test -e "$S_PGIDF")"
s_after_term() { :; }
s_end "$NEXT" "$OUR"
block_end; fi

# S23: the controls. What was empty is empty, at once, and nobody is signalled who was not before.
if block S23; then
s_reset; s_list_now      # (s_reset has removed s.kids: the number read from it below is this block's own)
S_GROUP="$( setsid bash -c 'exit 0' >/dev/null 2>&1 </dev/null & p=$!; wait "$p"; echo "$p" )"
s_arm 0
check "S23 control: a group that has ended is empty after one list" "0  1" \
      "$( eval "$S_LISTS"; out="$(app_group_pids "$S_GROUP")"; echo "$? $out $(grep -c . "$S_N.asked")" )"
s_arm 0
check "  and a stop of it neither waits nor signals"            "0  1" \
      "$( eval "$S_LISTS$S_KILLS"; sleep() { echo "slept $1" >> "$S_N.sent"; }
          app_kill_group "$S_GROUP" te >/dev/null 2>&1; echo "$? $(s_sent) $(grep -c . "$S_N.asked")" )"
check "S23 control: a number no process can have is an empty group" "0 " \
      "$( out="$(app_group_pids 99999999999)"; echo "$? $out" )"

# A group with nobody in it but a process that has ended and was not collected: its parent never asks for it. The
# list has it and the system counts it, so it is not empty, as before, and it is when the parent has ended too.
PARENT="$( bash -c 'setsid sleep 1 & echo "$!" > "$1"; exec -a "$2" sleep "$3"' _ "$TMPROOT/s.kids" "$S_STRANGER" "$S_TTL" \
           >/dev/null 2>&1 </dev/null & echo "$!" >> "$FIXTURE_REG"; echo "$!" )"
s_up "$PARENT" "$S_STRANGER"; Z="$(cat "$TMPROOT/s.kids" 2>/dev/null)"; Z="${Z:-none}"
S_END=$(( SECONDS + 30 ))
until [[ "$(ps -o stat= -p "$Z" 2>/dev/null)" == Z* ]]; do (( SECONDS < S_END )) || break; sleep 0.1; done
check "premise: $Z has ended, was not collected and leads a group" "Z $Z" \
      "$(ps -o stat= -p "$Z" 2>/dev/null | cut -c1) $(ps -o pgid= -p "$Z" 2>/dev/null | tr -d ' ')"
check "S23 control: an uncollected process is in its group"     "0 $Z" "$( out="$(app_group_pids "$Z")"; echo "$? $out" )"
s_arm 0
check "  a stop of that group sends TERM and KILL, and says that it is still there" "1 -TERM -$Z;-KILL -$Z" \
      "$( eval "$S_KILLS$S_QUICK"; app_group_shown() { return 0; }
          app_kill_group "$Z" te >/dev/null 2>&1; echo "$? $(s_sent)" )"
kill -KILL "$PARENT" 2>/dev/null
S_END=$(( SECONDS + 30 )); while [[ -d "/proc/$Z" ]]; do (( SECONDS < S_END )) || break; sleep 0.1; done
check "  and once it is collected the group is empty"           "0 " "$( out="$(app_group_pids "$Z")"; echo "$? $out" )"

# A group a stop refuses is refused when its process is found on the second list as well.
s_list_now
s_spawn "$S_STRANGER" "$S_OUTSIDE" /dev/null; Q="$S_PID"
s_arm 1
S_OUT="$( eval "$S_LISTS$S_KILLS$S_QUICK"; app_kill_group "$Q" te >/dev/null 2>&1; echo "$? $(s_sent)" )"
check "S23 control: a group that is not the app's is not signalled" "yes no" "$(s_lives "$Q") $(has "-" "$S_OUT")"
# A stop could not see into a group, and by now that group has ended ($S_GROUP, from above): the recorded one is asked.
printf '%s\n' "$Q" > "$S_PGIDF"
check "S23 control: a remembered group that has ended does not hide the recorded one" "$Q $Q process group $Q" \
      "$( APP_STOP_GROUP="te $S_GROUP"; app_survivors te; echo "$APP_GROUP ${APP_SURVIVORS[*]-}" )"
s_end "$Q"

# The group ended after TERM and its number went to another one before the second list. (The start time is replaced:
# it changes after TERM. The process is the same one, and it ignores TERM.)
s_list_now
s_spawn "$S_TE" "$TMPROOT" "$S_LOG" ignore-term; OUR="$S_PID"
printf '%s\n' "$OUR" > "$S_PGIDF"; s_arm 0; : > "$S_N"
s_after_term() { echo 1 > "$S_N.old"; }
S_OUT="$( eval "$S_LISTS$S_KILLS$S_QUICK$(s_ticks 2)"; app_kill_group "$OUR" te >/dev/null 2>&1; echo "$? $(s_sent)" )"
check "S23 control: the number went to another group before the second list: not killed" "0 -TERM -$OUR yes" "$S_OUT $(s_lives "$OUR")"
s_after_term() { :; }
s_end "$OUR"
block_end; fi

# S24: members of the group were seen, and survived TERM and KILL. The app has ended and no file records the group.
#
# [Co-developed with claude code -- Adam]
# The stop ends 1 and names them. `ndt down` asked nobody about that group afterwards: the pidfile no longer leads to
# it, and there is no .pgid. So it did not count an app whose processes were still running. The KILL is the stand-in
# here: it is recorded and not sent, as for a process a KILL does not end (another user's, or one that cannot be woken).
# The lists, the group, TERM and the system's answer about the group are real.
if block S24; then
s_handover
printf '%s\n' "$OUR" > "$S_PIDF"; s_arm 0
s_after_term() { s_handed_over 0; }
s_at_kill() { :; }
S_OUT="$( eval "$S_LISTS$S_KILLS$S_QUICK"; app_stop te 2>&1; echo "RC=$?"
          down_still_there te > "$S_N.down" 2>&1; echo "DOWN=$?"; echo "SENT=$(s_sent)" )"
s_next
check "premise: the app had ended and a new process of its group ran" "no yes" "$(cat "$S_N.then")"
check "premise: the stop saw it after TERM and KILL, and ends 1" "yes yes" \
      "$(has "process group $OUR still has members after TERM and KILL:" "$S_OUT") $(has "RC=1" "$S_OUT")"
check "🔴 S24 ndt down counts a group whose members survived TERM and KILL, when no file records it" yes "$(has "DOWN=0" "$S_OUT")"
check "  🔴 ndt down names that group, and says that no file records it" yes \
      "$(has "process group $OUR, which te ran in, is NOT empty, and no file records it" "$(cat "$S_N.down")")"
check "  nothing is signalled that was not before, and no record is made" "-TERM -$OUR;-KILL -$OUR yes no" \
      "$(sed -n 's/^SENT=//p' <<<"$S_OUT") $(s_alive "$NEXT") $(yn test -e "$S_PGIDF")"
s_end "$NEXT" "$OUR"

# The control: the group has ended by the time `ndt down` asks. The new process is ended by its own pid, which is read
# from the file the app wrote it to and is a number above 1 or nothing.
s_handover
printf '%s\n' "$OUR" > "$S_PIDF"; s_arm 0
S_OUT="$( eval "$S_LISTS$S_KILLS$S_QUICK"; app_stop te >/dev/null 2>&1; echo "RC=$?"
          n="$(cat "$TMPROOT/s.next" 2>/dev/null)"; end=$(( SECONDS + 30 ))
          if [[ "$n" =~ ^[1-9][0-9]*$ ]] && (( n > 1 )); then
              builtin kill -KILL "$n" 2>/dev/null
              until [[ "$(s_alive "$n")" == no ]]; do (( SECONDS < end )) || break; command sleep 0.1; done
              echo "ENDED=$(s_alive "$n")"
          fi
          down_still_there te > "$S_N.down" 2>&1; echo "DOWN=$?" )"
s_next
check "premise: the stop ended 1, and then the process it left had ended" "yes yes" "$(has "RC=1" "$S_OUT") $(has "ENDED=no" "$S_OUT")"
check "S24 control: a group that has ended by then is not counted, and not named" "yes no" "$(has "DOWN=1" "$S_OUT") $(yn test -s "$S_N.down")"
s_after_term() { :; }
s_at_kill() { builtin kill "$@"; }
s_end "$NEXT" "$OUR"
block_end; fi

# S25: a process found by the app's log, in no group the stop asks, that no longer writes to the log when the stop
# comes to it. The stop names it as NOT stopped and ends 1.
#
# [Co-developed with claude code -- Adam]
# `ndt down` asked nobody about it afterwards: the log was what found it. So it did not count an app whose process was
# still running, and over an app that had already ended it said that it had stopped it. Now `ndt down` names it and
# counts it. Here the log is moved aside, as a rotation names it (app_te.log.1), right after TERM was sent to the app's
# group: by the time the stop comes to the process it does not write to the log. Nothing waits for that to happen. The
# processes, the groups, TERM, the lists and the log are real; `kill` is recorded and sent.
if block S25; then
s_after_term() { mv -f "$S_LOG" "$S_LOG.1" 2>/dev/null; }
# s_gone <pid> -- yes once /proc has no entry for it, not even one that was not collected; no after 30 s.
s_gone() {
    local end=$(( SECONDS + 30 ))
    while [[ -d "/proc/$1" ]]; do (( SECONDS < end )) || break; command sleep 0.1; done
    yn test ! -d "/proc/$1"
}
# s_only <group> <recorded kills> -- how many of them were not TERM or KILL to that group.
s_only() { tr ';' '\n' <<<"$2" | grep -vxF -e "-TERM -$1" -e "-KILL -$1" | grep -c .; }
# s_kill_named -- the code that ends <pid> by its own number (above 1 only) and waits until it is gone.
s_kill_named() { printf '[[ "%s" =~ ^[1-9][0-9]*$ ]] && (( %s > 1 )) && builtin kill -KILL "%s" 2>/dev/null; echo "GONE=$(s_gone "%s")"' "$1" "$1" "$1" "$1"; }
s_moved_said() { has "te: pid $1 was NOT stopped: it was found because it was writing to $S_LOG, and it no longer is" "$2"; }
s_named_said() { has "pid $1, which ndt found as te's, is still running and was NOT stopped: once te has ended, 'ndt apps stop te' will not find it unless it writes to te's log" "$2"; }

# The app runs, leading its group, and beside it a process that writes to its log in a group of its own.
s_reset; s_arm 0
s_spawn "$S_STRANGER" / "$S_LOG"; W="$S_PID"
s_spawn "$S_TE" "$TMPROOT" "$S_LOG"; OUR="$S_PID"
printf '%s\n' "$OUR" > "$S_PIDF"
S_OUT="$( eval "$S_KILLS$S_QUICK"; app_stop te 2>&1; echo "RC=$?"; echo "OURGONE=$(s_gone "$OUR")"
          down_still_there te > "$S_N.down" 2>&1; echo "DOWN=$?"; echo "SENT=$(s_sent)" )"
check "premise: the stop named the writer as NOT stopped because it no longer writes to the log, and ends 1" "yes yes" \
      "$(s_moved_said "$W" "$S_OUT") $(has "RC=1" "$S_OUT")"
check "premise: the app had ended when ndt down asked, and the writer runs" "yes yes" "$(has "OURGONE=yes" "$S_OUT") $(s_alive "$W")"
check "🔴 S25 ndt down counts a process the stop named and did not stop, when it no longer writes to the app's log" yes \
      "$(has "DOWN=0" "$S_OUT")"
check "  🔴 ndt down names it, and says what to do" "yes yes yes" \
      "$(s_named_said "$W" "$(cat "$S_N.down")") $(has "look at it:  ps -fp $W" "$(cat "$S_N.down")") $(has "if it is te's, stop it:  kill $W" "$(cat "$S_N.down")")"
check "  nothing is signalled that was not before, with the app found running" "0 yes" "$(s_only "$OUR" "$(sed -n 's/^SENT=//p' <<<"$S_OUT")") $(s_alive "$W")"
s_end "$W" "$OUR"

# Something else is still found as well: a writer of the log's earlier generation (app_te.log.prev, which the move does
# not touch) that ignores TERM, and whose KILL is recorded and not sent, as for a process a KILL does not end. ndt down
# counts the app for that one, and names the other too.
s_arm 0; s_at_kill() { :; }
s_spawn "$S_STRANGER" / "$S_LOG"; W="$S_PID"
s_spawn "$S_STRANGER" / "$S_LOG.prev" ignore-term; W2="$S_PID"
s_spawn "$S_TE" "$TMPROOT" "$S_LOG"; OUR="$S_PID"
printf '%s\n' "$OUR" > "$S_PIDF"
S_OUT="$( eval "$S_KILLS$S_QUICK"; app_stop te 2>&1; echo "RC=$?"; echo "OURGONE=$(s_gone "$OUR")"
          down_still_there te > "$S_N.down" 2>&1; echo "DOWN=$?" )"
check "premise: the stop named the writer, the other writer survived TERM and KILL, the app had ended" "yes yes yes yes" \
      "$(s_moved_said "$W" "$S_OUT") $(has "te: pid $W2 is STILL RUNNING after TERM and KILL" "$S_OUT") $(has "OURGONE=yes" "$S_OUT") $(s_alive "$W2")"
check "🔴 S25 ndt down names the process the stop did not stop also when something else is still found" "yes yes" \
      "$(has "DOWN=0" "$S_OUT") $(s_named_said "$W" "$(cat "$S_N.down")")"
s_at_kill() { builtin kill "$@"; }
s_end "$W" "$W2" "$OUR"

# [Co-developed with claude code -- Adam]
# The app itself is still running after the stop: it ignores TERM, and its KILL is recorded and not sent (the stand-in
# above). ndt down counts the app for that, and names the writer too. s_alive reads ps's state, so a process that has
# ended and was not collected counts as not running: the premise cannot pass on one.
s_r1() {   # <code run in the subshell between the stop and `ndt down`>
    s_arm 0; s_at_kill() { :; }
    s_spawn "$S_STRANGER" / "$S_LOG"; W="$S_PID"
    s_spawn "$S_TE" "$TMPROOT" "$S_LOG" ignore-term; OUR="$S_PID"
    printf '%s\n' "$OUR" > "$S_PIDF"
    S_OUT="$( eval "$S_KILLS$S_QUICK"; app_stop te 2>&1; echo "RC=$?"; eval "$1"
              down_still_there te > "$S_N.down" 2>&1; echo "DOWN=$?" )"
    s_at_kill() { builtin kill "$@"; }
}
s_r1 :
check "premise: the stop named the writer, the app survived TERM and KILL and still runs" "yes yes yes yes" \
      "$(s_moved_said "$W" "$S_OUT") $(has "te (pid $OUR) is STILL RUNNING after TERM and KILL" "$S_OUT") $(has "RC=1" "$S_OUT") $(s_alive "$OUR")"
check "🔴 S25 ndt down names the process the stop did not stop also when the app itself still runs" "yes yes" \
      "$(has "DOWN=0" "$S_OUT") $(s_named_said "$W" "$(cat "$S_N.down")")"
s_end "$W" "$OUR"
# The control: the writer has ended by then (gone from /proc, not only a zombie); the app still runs.
s_r1 'eval "$(s_kill_named "$W")"'
check "premise: the stop named the writer, then the writer had ended and the app still ran" "yes yes yes" \
      "$(s_moved_said "$W" "$S_OUT") $(has "GONE=yes" "$S_OUT") $(s_alive "$OUR")"
check "S25 control: with the app still running, a named process that has ended is not named" "yes no" \
      "$(has "DOWN=0" "$S_OUT") $(yn test -s "$S_N.down")"
s_end "$W" "$OUR"

# Several are named in one sentence, with how to look at them. (The text alone: no process is asked.)
check "🔴 S25 several pids are named in one sentence, with how to look at them" "yes yes yes" \
      "$( o="$(app_stop_left_say te "11 22" 2>&1)"
          echo "$(has "pids 11 22, which ndt found as te's, are still running and were NOT stopped: once te has ended, 'ndt apps stop te' will not find them unless they write to te's log" "$o") $(has "look at them:  ps -fp 11,22" "$o") $(has "stop the ones that are te's:  kill <pid>" "$o")" )"

# [Co-developed with claude code -- Adam]
# A writer that has closed the log because it is ending: it ends while the stop waits for it. proc_gone is wrapped and
# counts the stop's looks at W in a file; W is ended by its own number at the THIRD look, so a stop that looks once or
# twice and does not wait still finds it running. Nothing waits for it to happen.
# s_looks <n> <code> -- the code for that wrapper: <code> is run once, at the <n>th look at W.
s_looks() { printf 'eval "real_$(declare -f proc_gone)"
proc_gone() { if [[ "$1" == "$W" ]]; then echo x >> "$S_N.looks"; (( $(grep -c . "$S_N.looks") == %s )) && { %s; }; fi; real_proc_gone "$@"; }
' "$1" "$2"; }
s_arm 0; : > "$S_N.looks"; rm -f "$S_N.wait"
s_spawn "$S_STRANGER" / "$S_LOG"; W="$S_PID"
s_spawn "$S_TE" "$TMPROOT" "$S_LOG"; OUR="$S_PID"
printf '%s\n' "$OUR" > "$S_PIDF"
S_OUT="$( eval "$S_KILLS$S_QUICK$(s_looks 3 'eval "$(s_kill_named "$W")" > "$S_N.wait"')"
          app_stop te 2>&1; echo "RC=$?"; echo "SENT=$(s_sent)" )"
check "premise: the app's group was sent TERM, and the log was moved then" "yes yes" \
      "$(has "-TERM -$OUR" "$(sed -n 's/^SENT=//p' <<<"$S_OUT")") $(yn test -e "$S_LOG.1")"
check "🔴 S25 a writer that no longer writes and ends while the stop waits for it is not named, and the stop ends 0" "no 0 yes" \
      "$(has "pid $W was NOT stopped" "$S_OUT") $(sed -n 's/^RC=//p' <<<"$S_OUT") $(has "GONE=yes" "$(cat "$S_N.wait" 2>/dev/null)")"
check "  and nothing else is signalled" 0 "$(s_only "$OUR" "$(sed -n 's/^SENT=//p' <<<"$S_OUT")")"
s_end "$W" "$OUR"

# One that writes to the log again by the end of the wait: the log is moved back at the third look. It is a writer of
# the log then, and is stopped as one. Each move at a TERM is written down with the TERM it followed.
s_arm 0; : > "$S_N.looks"; rm -f "$S_N.wait"; : > "$S_N.moved"
s_spawn "$S_STRANGER" / "$S_LOG"; W="$S_PID"
s_spawn "$S_TE" "$TMPROOT" "$S_LOG"; OUR="$S_PID"
printf '%s\n' "$OUR" > "$S_PIDF"
S_OUT="$( eval "$S_KILLS$S_QUICK$(s_looks 3 'mv -f "$S_LOG.1" "$S_LOG" && echo BACK=yes > "$S_N.wait"')"
          s_after_term() { [[ -e "$S_LOG" ]] && mv -f "$S_LOG" "$S_LOG.1" && echo "MOVED at $(tail -1 "$S_N.sent")" >> "$S_N.moved"; return 0; }
          app_stop te 2>&1; echo "RC=$?"; echo "SENT=$(s_sent)" )"
check "premise: the app's group was sent TERM, and the log was moved then" "yes yes" \
      "$(has "-TERM -$OUR" "$(sed -n 's/^SENT=//p' <<<"$S_OUT")") $(yn grep -qxF -- "MOVED at -TERM -$OUR" "$S_N.moved")"
check "🔴 S25 a writer that writes to the log again by the end of the wait is stopped as one, and the stop ends 0" "yes no no 0" \
      "$(has "BACK=yes" "$(cat "$S_N.wait" 2>/dev/null)") $(has "pid $W was NOT stopped" "$S_OUT") $(s_alive "$W") $(sed -n 's/^RC=//p' <<<"$S_OUT")"
# TERM, and KILL after it when the system has not collected the writer within the stop's short wait; nothing else.
S_ELSE="$(tr ';' '\n' <<<"$(sed -n 's/^SENT=//p' <<<"$S_OUT")" | grep -vxF -e "-TERM -$OUR" -e "-KILL -$OUR" | paste -sd';')"
check "  🔴 and it is signalled as a writer of the log, and nothing else is" yes \
      "$(case "$S_ELSE" in "-TERM $W"|"-TERM $W;-KILL $W") echo yes ;; *) echo "no: ${S_ELSE:-nothing}" ;; esac)"
s_end "$W" "$OUR"

# [Co-developed with claude code -- Adam]
# A survivor found by another channel, the app's port, is not waited for. Only sim has a port, and sim is not stopped
# through this loop, so the port is a stand-in here: app_port and the list of listeners are replaced in the subshell, as
# s_deep replaces the list. W listens on nothing, runs in this checkout and does not write to the log. It is named at
# once, as before, and the stop never asks whether it has gone: its looks are counted, and none is expected.
s_arm 0; : > "$S_N.looks"
s_spawn "$S_STRANGER" "$TMPROOT" /dev/null; W="$S_PID"
s_spawn "$S_TE" "$TMPROOT" "$S_LOG"; OUR="$S_PID"
printf '%s\n' "$OUR" > "$S_PIDF"
S_OUT="$( eval "$S_KILLS$S_QUICK$(s_looks 0 :)"
          app_port() { [[ "$1" == te ]] && echo 9000; }; ndt_port_listener_pids() { echo "$W"; }
          app_stop te 2>&1; echo "RC=$?" )"
check "premise: the survivor still runs after the stop" yes "$(s_alive "$W")"
check "S25 control: a survivor found by the app's port is named at once, and is not waited for" "yes 1 0" \
      "$(has "te: pid $W was NOT stopped: it was found because it was listening on :9000, and it no longer is" "$S_OUT") $(sed -n 's/^RC=//p' <<<"$S_OUT") $(grep -c . "$S_N.looks")"
s_end "$W" "$OUR"

# The control: that process has ended by the time `ndt down` asks.
s_arm 0
s_spawn "$S_STRANGER" / "$S_LOG"; W="$S_PID"
s_spawn "$S_TE" "$TMPROOT" "$S_LOG"; OUR="$S_PID"
printf '%s\n' "$OUR" > "$S_PIDF"
S_OUT="$( eval "$S_KILLS$S_QUICK"; app_stop te 2>&1; echo "RC=$?"; echo "OURGONE=$(s_gone "$OUR")"; eval "$(s_kill_named "$W")"
          down_still_there te > "$S_N.down" 2>&1; echo "DOWN=$?" )"
check "premise: the stop named the writer and ended 1, and then the writer and the app had ended" "yes yes yes yes" \
      "$(s_moved_said "$W" "$S_OUT") $(has "RC=1" "$S_OUT") $(has "GONE=yes" "$S_OUT") $(has "OURGONE=yes" "$S_OUT")"
check "S25 control: a process the stop named that has ended by then is not counted" "yes no" \
      "$(has "DOWN=1" "$S_OUT") $(yn test -s "$S_N.down")"
s_end "$W" "$OUR"

# The same over an app that had already ended: what it left is a process in its recorded group that writes to the log,
# and beside it the process in a group of its own. The stop's output, which `ndt down` does not show, is kept.
s_after_stop() { :; }
S_STOPPED='eval "real_$(declare -f app_stop)"
app_stop() { local r; real_app_stop "$@" > "$S_N.stop" 2>&1; r=$?; echo "STOPRC=$r" >> "$S_N.stop"; s_after_stop; return "$r"; }
'
s_left() {   # the recorded group, its writer K, and the other writer W
    s_reset; s_arm 0
    s_leave "$S_STRANGER" / "$S_LOG"; K="${S_KIDS[0]:-none}"
    printf '%s\n' "$S_GROUP" > "$S_PGIDF"
    s_spawn "$S_STRANGER" / "$S_LOG"; W="$S_PID"
}
s_left
S_OUT="$( eval "$S_KILLS$S_QUICK$S_STOPPED"; app_left_behind te; a=$?; down_left_behind te 2>&1; echo "RC=$a $?"
          echo "SENT=$(s_sent)" )"
S_RC="$(sed -n 's/^RC=//p' <<<"$S_OUT" | tail -1)"
check "premise: the stop named the other writer as NOT stopped because it no longer writes to the log, and ended 1" "yes yes" \
      "$(s_moved_said "$W" "$(cat "$S_N.stop")") $(has "STOPRC=1" "$(cat "$S_N.stop")")"
check "🔴 S25 ndt down over an app that has ended counts what the stop named and did not stop" "0 1" "$S_RC"
check "  🔴 and does not say that it stopped it, it names it" "no yes" \
      "$(has "stopped what te left running" "$S_OUT") $(s_named_said "$W" "$S_OUT")"
check "  nothing is signalled that was not before, over an app that has ended" "0 no yes" \
      "$(s_only "$S_GROUP" "$(sed -n 's/^SENT=//p' <<<"$S_OUT")") $(s_alive "$K") $(s_alive "$W")"
s_end "$W" "$K"

# Something else is still found as well, over an app that had already ended: the writer of app_te.log.prev as above.
s_left
s_spawn "$S_STRANGER" / "$S_LOG.prev" ignore-term; W2="$S_PID"
s_at_kill() { :; }
S_OUT="$( eval "$S_KILLS$S_QUICK$S_STOPPED"; app_left_behind te; a=$?; down_left_behind te 2>&1; echo "RC=$a $?" )"
S_RC="$(sed -n 's/^RC=//p' <<<"$S_OUT" | tail -1)"
check "premise: the stop named the other writer, the writer of the earlier log survived TERM and KILL, the stop ended 1" "yes yes yes" \
      "$(s_moved_said "$W" "$(cat "$S_N.stop")") $(has "te: pid $W2 is STILL RUNNING after TERM and KILL" "$(cat "$S_N.stop")") $(has "STOPRC=1" "$(cat "$S_N.stop")")"
check "🔴 S25 ndt down over an app that has ended names the process the stop did not stop also when something else is still found" "0 1 yes yes" \
      "$S_RC $(has "could NOT stop what te left running (pid $W2 now)" "$S_OUT") $(s_named_said "$W" "$S_OUT")"
s_at_kill() { builtin kill "$@"; }
s_end "$W" "$W2" "$K"

# The control: that process has ended by the time `ndt down` looks again.
s_left
s_after_stop() { eval "$(s_kill_named "$W")" >> "$S_N.stop"; }
S_OUT="$( eval "$S_KILLS$S_QUICK$S_STOPPED"; app_left_behind te; a=$?; down_left_behind te 2>&1; echo "RC=$a $?" )"
S_RC="$(sed -n 's/^RC=//p' <<<"$S_OUT" | tail -1)"
check "premise: the stop named the other writer and ended 1, and then the writer had ended" "yes yes yes" \
      "$(s_moved_said "$W" "$(cat "$S_N.stop")") $(has "STOPRC=1" "$(cat "$S_N.stop")") $(has "GONE=yes" "$(cat "$S_N.stop")")"
check "S25 control: what the stop named and has ended by then is not counted over an app that has ended" "0 0 no" \
      "$S_RC $(s_named_said "$W" "$S_OUT")"
s_after_stop() { :; }
s_end "$W" "$K"

# The control for the order: the process ends during the second look (app_left_behind is wrapped and counts its calls;
# the second is the one down_left_behind makes after the stop). It is not named, and does not fail ndt down.
s_left; : > "$S_N.alb"
S_OUT="$( eval "$S_KILLS$S_QUICK$S_STOPPED"' eval "real_$(declare -f app_left_behind)"
          app_left_behind() { echo x >> "$S_N.alb"; (( $(grep -c . "$S_N.alb") != 2 )) || eval "$(s_kill_named "$W")" >> "$S_N.stop"; real_app_left_behind "$@"; }'
          app_left_behind te; a=$?; down_left_behind te 2>&1; echo "RC=$a $?" )"
S_RC="$(sed -n 's/^RC=//p' <<<"$S_OUT" | tail -1)"
check "premise: the stop named the other writer and ended 1, and it had ended during the second look" "yes yes yes" \
      "$(s_moved_said "$W" "$(cat "$S_N.stop")") $(has "STOPRC=1" "$(cat "$S_N.stop")") $(has "GONE=yes" "$(cat "$S_N.stop")")"
check "S25 control: what the stop named and has ended by the second look is not named over an app that has ended" "0 0 no" \
      "$S_RC $(s_named_said "$W" "$S_OUT")"
s_after_term() { :; }
s_end "$W" "$K"
block_end; fi

if block clean; then
s_stranger
check "premise: the stranger was alive to the end of the section" yes "$(s_alive "$STR")"
s_end "$STR"
sleep 0.5

# --- 10. and the same verb on a clean machine -------------------------------------
#
# The other direction for group 7: a pre-run gate that answers "orphan" for every app is as
# useless as one that answers "clean" for every app, and it stops every measurement instead of
# none. Asked here after everything above has been stopped.
echo "the same question, with nothing running"

OUT="$(apps_orphans 2>&1)"; RC=$?
check "a clean machine has no orphans (rc 0)"      0 "$RC"
check "  and it says so"                           yes "$(has "no untracked app processes" "$OUT")"

# --- done -------------------------------------------------------------------------
LEAKED="$(printf '%s\n' "$(cat "$FIXTURE_REG")" | alive_count)"
check "this suite leaked no fixtures"              0 "$LEAKED"

# [Co-developed with claude code -- Adam] the stub's closing check (lib_probe_stub.sh)
check "🔴 every sudo went to this suite's stub and was an allow-listed read-only probe" "" "$(probe_stub_outside 2>&1 | sort | uniq -c | sed 's/^ *//' | paste -sd';' -)"
block_end; fi

[[ "${BLOCKS_RUN[*]}" == "$BLOCKS_WANTED" ]] \
    || { echo "  FAILED   this run was for the blocks '$BLOCKS_WANTED' and went through '${BLOCKS_RUN[*]}'"; exit 2; }
echo "Ran $((PASS + FAIL)) checks, $FAIL failed"
[[ "$FAIL" -eq 0 ]] || exit 1
exit 0
