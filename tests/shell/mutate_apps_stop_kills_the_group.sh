#!/usr/bin/env bash
#
# Mutation gate for tests/shell/test_apps_stop_kills_the_group.sh, and for what `ndt down` does about
# apps it cannot stop and what an ended app left running (D1-D23: sections 4 to 11 of
# tests/shell/test_ndt_down_stops_only_ours.sh, through the same channels).
#
# [Co-developed with claude code -- Adam]
#
# Each mutation puts back one piece of G-11 -- the `ndt apps stop` that stopped the
# wrapper, reported `ok viz stopped` with rc 0, and left two JVMs running for 1h54m -- and must
# turn its named case red. A mutation nobody catches means that case proves nothing.
#
# 🔴 Two directions, because "stop harder" has a wrong answer that looks like a fix. The signal
# this change adds is `kill -TERM -<pgid>`, and the group `ndt` itself is in contains `ndt`, the
# shell that ran it, and everything else in that session. The mutations labelled (control) are
# the over-reaching implementations -- signal your own group, refuse every group, never believe
# a stop worked -- and each must turn a control case red. A gate with only the first kind would
# sign off on a tool that kills its own caller, or on one that can never report a clean stop.
#
# 🔴 Guards its own baseline: mutations are applied to COPIES in a temp dir and the test is
# pointed at them with NDT_UNDER_TEST. tools/test_workflow/ndt is never written -- another
# session may be executing it right now -- and the two sha256 lines at the bottom say so.
#
# 🔴 A mutant directory carries ports.sh and sudo_surface.sh too. ndt sources both from beside
# itself, so a copy without them exits 2 at source time and every case in the suite goes red for
# a reason that has nothing to do with the mutation -- which is how three gates went red during
# the 09-03 merge.
#
# [Co-developed with claude code -- Adam]
# 🔴 A mutation runs against ONE BLOCK of the suite, the one its named case is in (NDT_STOP_SUITE_BLOCK; the
# suite's head has the list). The whole suite takes minutes, and no mutation needs more than its block. What
# makes that safe is measured before the first mutation, on the unmutated file: the whole suite is green, each
# block alone is green too, the blocks' checks add up to the suite's, and a block that does not exist is an
# error. Without the second a block that cannot run without another one would be red for every mutation.
# 🔴 And a run that did not get to its end has caught nothing: it has to end with 1 and with the block's own
# number of checks. TEST_TIMEOUT (seconds, default 1800) is for a run that hangs, not a limit to be near.
# 🔴 A baseline that is red is printed whole. A suite that is red once in many runs cannot be asked again, and the
# names of the red checks alone do not say why.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
NDT="$REPO/tools/test_workflow/ndt"
TEST="$HERE/test_apps_stop_kills_the_group.sh"
TEST_DOWN="$HERE/test_ndt_down_stops_only_ours.sh"
BK=$(mktemp -d "${TMPDIR:-/tmp}/ndt-appsgroup-mutate-XXXXXX")
trap 'rm -rf "$BK"' EXIT
BASE_NDT=$(sha256sum "$NDT" | cut -d' ' -f1)

SURVIVORS=0
MUTATIONS=0

TEST_TIMEOUT="${TEST_TIMEOUT:-1800}"
unset NDT_STOP_SUITE_BLOCK
run_against() {   # $1 = mutant dir, $2 = block (none: the whole suite)
    NDT_UNDER_TEST="$1/ndt" timeout "$TEST_TIMEOUT" env ${2:+"NDT_STOP_SUITE_BLOCK=$2"} bash "$TEST" 2>&1
}
run_down_against() { NDT_UNDER_TEST="$1/ndt" timeout "$TEST_TIMEOUT" bash "$TEST_DOWN" 2>&1; }
ran_of() { grep -oE '^Ran [0-9]+ checks' <<<"$1" | tail -1 | grep -oE '[0-9]+'; }   # $1 = a run's output
declare -A BLOCK_RAN=()     # block -> its number of checks on the unmutated file
# [Co-developed with claude code -- Adam]
red_baseline() {   # $1 = what is wrong -- everything the last baseline run printed, then that, and the end of the gate
    echo "  --- what that run printed (rc $BASE_RC):"
    sed 's/^/  | /' <<<"$BASE_OUT"
    echo "  --- end of that run"
    echo "  $1"
    exit 2
}

report() {   # $1 = mutation name, $2 = mutant dir, $3 = the block that sees it, $4 = case that must fail
    local out rc ran
    MUTATIONS=$((MUTATIONS+1))
    out=$(run_against "$2" "$3"); rc=$?; ran="$(ran_of "$out")"
    if [[ "$rc" -eq 1 && -n "$ran" && "$ran" == "${BLOCK_RAN[$3]:-}" ]] && grep -qF "FAILED   $4" <<<"$out"; then
        printf '  caught   %-58s (%s: %s went red)\n' "$1" "$3" "$4"
    else
        SURVIVORS=$((SURVIVORS+1))
        printf '  SURVIVED %-58s (%s stayed green, or block %s did not end: rc %s, %s checks of %s)\n' \
               "$1" "$4" "$3" "$rc" "${ran:-no}" "${BLOCK_RAN[$3]:-a block that does not exist}"
        grep -E '^  FAILED|^Ran ' <<<"$out" | sed 's/^/             /'
    fi
}

# report_down <mutation name> <mutant dir> <case that must fail> -- the same, for a mutation that
# tests/shell/test_ndt_down_stops_only_ours.sh must catch. A run that did not reach its end is a
# survivor here too: it must end with 1 and print the same "Ran N checks" as the baseline. That suite is run
# whole: it has no blocks, because one run of it is short. [Co-developed with claude code -- Adam]
report_down() {
    local out rc ran
    MUTATIONS=$((MUTATIONS+1))
    out=$(run_down_against "$2"); rc=$?; ran="$(ran_of "$out")"
    if [[ "$rc" -eq 1 && -n "$ran" && "$ran" == "$BASE_DOWN_RAN" ]] && grep -qF "FAILED   $3" <<<"$out"; then
        printf '  caught   %-58s (%s went red)\n' "$1" "$3"
    else
        SURVIVORS=$((SURVIVORS+1))
        printf '  SURVIVED %-58s (%s stayed green, or the run did not end: rc %s, %s checks of %s)\n' \
               "$1" "$3" "$rc" "${ran:-no}" "$BASE_DOWN_RAN"
        grep -E '^  FAILED|^Ran ' <<<"$out" | sed 's/^/             /'
    fi
}

# A mutant is a whole directory: ndt sources ports.sh and sudo_surface.sh from beside itself, so
# they travel with it, unmutated. The anchor must be unique, so a mutation cannot quietly land
# somewhere other than where it is described.
#
# The parameters are NAMED rather than used positionally so tests/shell/check_gate_anchors.py can
# read this gate: it learns which argument is the anchor and which is the file from a function's
# own `local ... file="$2" old="$3"` line, and a gate it cannot read is a gate it is not checking
# (it has happened: two gates written the same night extracted zero anchors and nobody knew).
mutant() {   # $1 = label, $2 = file to mutate, $3 = the anchor, $4 = its replacement
    local label="$1" file="$2" old="$3" new="$4"
    local d="$BK/$label"; mkdir -p "$d"
    cp "$NDT" "$d/ndt"; chmod +x "$d/ndt"
    cp "$REPO/tools/test_workflow/ports.sh" "$d/ports.sh"
    cp "$REPO/tools/test_workflow/sudo_surface.sh" "$d/sudo_surface.sh"
    cp "$REPO/tools/test_workflow/components.env" "$d/components.env"
    python3 - "$d/$(basename "$file")" "$old" "$new" <<'PY'
import sys
p, a, b = sys.argv[1], sys.argv[2], sys.argv[3]
s = open(p).read()
assert s.count(a) == 1, "anchor not unique (%d hits): %s" % (s.count(a), a[:70])
open(p, "w").write(s.replace(a, b))
PY
    echo "$d"
}

echo "baseline (must be green before any mutation):"
base="$BK/base"; mkdir -p "$base"
cp "$NDT" "$base/ndt"; chmod +x "$base/ndt"
cp "$REPO/tools/test_workflow/ports.sh" "$base/ports.sh"
cp "$REPO/tools/test_workflow/sudo_surface.sh" "$base/sudo_surface.sh"
cp "$REPO/tools/test_workflow/components.env" "$base/components.env"
BASE_OUT="$(run_against "$base")"; BASE_RC=$?; BASE_RAN="$(ran_of "$BASE_OUT")"
tail -1 <<<"$BASE_OUT"
[[ "$BASE_RC" -eq 0 && -n "$BASE_RAN" ]] \
    || red_baseline "baseline is RED (rc $BASE_RC) -- fix that first, mutations prove nothing on a red baseline"
# [Co-developed with claude code -- Adam] Each block alone, and the sum. See the head of this file.
BLOCKS="$(NDT_STOP_SUITE_BLOCK=--list bash "$TEST")" && [[ -n "$BLOCKS" ]] || { echo "  the suite does not list its blocks"; exit 2; }
SUM=0
for b in $BLOCKS; do
    t=$SECONDS; BASE_OUT="$(run_against "$base" "$b")"; BASE_RC=$?; n="$(ran_of "$BASE_OUT")"
    [[ "$BASE_RC" -eq 0 && "${n:-0}" -gt 0 ]] \
        || red_baseline "block $b alone is not green (rc $BASE_RC, ${n:-no} checks) -- every mutation would look caught there"
    BLOCK_RAN[$b]="$n"; SUM=$((SUM + n))
    printf '  block %-9s alone: %s checks, green, %s s\n' "$b" "$n" "$((SECONDS - t))"
done
[[ "$SUM" -eq "$BASE_RAN" ]] || { echo "  the blocks have $SUM checks and the suite has $BASE_RAN -- a check is in no block, or in two"; exit 2; }
BASE_OUT="$(run_against "$base" no-such-block)"; BASE_RC=$?
[[ "$BASE_RC" -eq 2 && -z "$(ran_of "$BASE_OUT")" ]] || red_baseline "a block that does not exist ended with rc $BASE_RC -- a mistyped one would be a run of nothing"
t=$SECONDS; BASE_OUT="$(run_down_against "$base")"; BASE_RC=$?; BASE_DOWN_RAN="$(ran_of "$BASE_OUT")"
[[ "$BASE_RC" -eq 0 && -n "$BASE_DOWN_RAN" ]] \
    || red_baseline "the baseline of test_ndt_down_stops_only_ours.sh is RED (rc $BASE_RC) -- fix that first"
echo "  test_ndt_down_stops_only_ours.sh: $BASE_DOWN_RAN checks, green, $((SECONDS - t)) s"
echo

# --- the defect itself: a wrapper is not the app ------------------------------------------------

m=$(mutant m1 "$NDT" \
    '    ( cd "$dir" && exec setsid nohup "$@" >>"$log" 2>&1 ) &' \
    '    ( cd "$dir" && exec nohup "$@" >>"$log" 2>&1 ) &')
report "M1: app_spawn leaves the app in ndt's own process group" "$m" \
       tree "the app is its own process group leader"

m=$(mutant m2 "$NDT" \
    '                app_kill_group "$pgid" "$name"; grc=$?' \
    '                grc=0')
# Named on the GROUP and not on the tree: what the mutant cannot reach is the child the fixture
# hands off to when the worker is TERMed -- born after the survivor scan made its list, and in the
# group. That is the difference between a group signal and a pid list.
report "M2: stop signals the leader and not the group" "$m" \
       tree "🔴 the app's process group is empty"

m=$(mutant m3 "$NDT" \
    '    if (( ${#APP_SURVIVORS[@]} > 0 )); then
        err "$name is STILL RUNNING after stop' \
    '    if false; then
        err "$name is STILL RUNNING after stop')
report "M3: the verifier reports clean whatever it found" "$m" \
       tree "🔴 the verifier says NO while the app is running"

m=$(mutant m4 "$NDT" \
    '        (( (flags & 3) != 0 )) || continue' \
    '        :')
report "M4: any fd on the log counts, not only a writable one" "$m" \
       tree "a reader of the log is NOT a writer"

# 2026-09-07: re-anchored. apps_orphans now SUBTRACTS the pids app_probe already
# accounted for before it reports anything, so the list this guard measures is `unnamed`, not
# the raw channel output. Same guard, same meaning, same mutation.
m=$(mutant m5 "$NDT" \
    '        (( ${#unnamed[@]} == 0 )) && continue' \
    '        continue')
report "M5: apps orphans stops consulting the new channels" "$m" \
       children "🔴 apps orphans exits 1 (it answered 0 on 09-02)"

m=$(mutant m6 "$NDT" \
    '>>"$log" 2>&1 ) &' \
    '>"$log" 2>&1 ) &')
report "M6: the log is opened without O_APPEND again" "$m" \
       logsize "🔴 the running app resumes at offset 0"

m=$(mutant m7 "$NDT" \
    '    for i in 1 2 3 4 5 6 7 8 9 10; do
        proc_gone "$pid" "$t0" && return 0
        sleep 0.5
    done' \
    '    for i in 1 2 3 4 5 6 7 8 9 10; do
        pid_is_app "$pid" "$name" || return 0
        sleep 0.5
    done')
report "M7: 'gone' is asked of pid_is_app, which cannot see a JVM" "$m" \
       tree "  and it really is gone"

m=$(mutant m8 "$NDT" \
    '    (( n <= APP_SURVIVOR_MAX )) && return 0' \
    '    return 0')
report "M8: a channel that names the whole machine is believed" "$m" \
       tree "a channel naming 199 processes is discarded"

# --- 🔴 the other direction: the tool must not be its own target ---------------------------------
# Every one of these passes the eight mutations above. They are caught only by the controls, and
# without them this gate would sign off on an `ndt` that kills the shell that ran it.

m=$(mutant n1 "$NDT" \
    '    if [[ -n "$mine" && "$pgid" == "$mine" ]]; then' \
    '    if false; then')
# [Co-developed with claude code -- Adam] app_kill_group also reads the group's members before it signals,
# and app_group_pids refuses this shell's own group, so without this test alone the caller still lives. What
# is lost is the reason, and that is the case this mutation is named on. N6 takes both away.
report "N1 (control): ndt's own group is refused without a word" "$m" \
       refusals "  the group signal is refused, with a reason"

m=$(mutant n6 "$NDT" \
    '    if [[ -n "$mine" && "$pgid" == "$mine" ]]; then
        err "$name is in THIS shell'"'"'s process group ($pgid) -- refusing to signal it"
        err "   that means it was started without a session of its own, so '"'"'stop'"'"' can only"
        err "   reach the pids it can name. Restart it with this version of ndt to get a group."
        return 2
    fi
    left="$(app_group_pids "$pgid")" || return $?' \
    '    left=any')
report "N6 (control): the group signal is sent to ndt's own group" "$m" \
       refusals "🔴 app_kill_group refuses its own group -- the caller lives"

m=$(mutant n2 "$NDT" \
    '    [[ -f "$f" && ! -L "$f" && "$(cat "$f" 2>/dev/null)" == "$pgid" ]] || return 2' \
    '    [[ -f "$f" && ! -L "$f" && "$(cat "$f" 2>/dev/null)" == "$pgid" ]] || return 0')
report "N2 (control): a group that is written down nowhere is the app's" "$m" \
       refusals "an uncorroborated .pgid group is refused"

# 🔴 The first draft of this one mutated the loop's `&& break` to `:`, and it SURVIVED --
# correctly, because that mutation changes nothing except how long the verifier waits: the
# decision below the loop re-reads APP_SURVIVORS and is still right. A mutation that alters no
# observable behaviour is a badly chosen mutation, not a hole in the suite, and the honest fix
# is to mutate the DECISION. Same anchor as M3, opposite direction: M3 makes it always say
# clean, this makes it never say clean.
m=$(mutant n4 "$NDT" \
    '    if (( ${#APP_SURVIVORS[@]} > 0 )); then
        err "$name is STILL RUNNING after stop' \
    '    if true; then
        err "$name is STILL RUNNING after stop')
report "N4 (control): the verifier never says clean, so no stop ever succeeds" "$m" \
       tree "stop returns 0"

# 2026-09-07: re-anchored with M5, and for the same reason.
m=$(mutant n5 "$NDT" \
    '        (( ${#unnamed[@]} == 0 )) && continue
        found=$(( found + 1 ))' \
    '        found=$(( found + 1 ))')
report "N5 (control): every app is reported as an orphan, always" "$m" \
       clean "a clean machine has no orphans (rc 0)"

# --- a stop signals only what it can show to be the app's (section 9b of the suite) --------------
# [Co-developed with claude code -- Adam]
# One mutation per guard. The stand-in each one lets be signalled, or the answer it changes, is named.

m=$(mutant p1 "$NDT" \
    '        APP_GROUP_WHY="process $pgid started ${late}s after the number was written down"
        return 1
    fi
    return 2' \
    '        APP_GROUP_WHY="process $pgid started ${late}s after the number was written down"
        return 1
    fi
    return 0')
report "P1: a recorded group that nothing ties to the app is signalled" "$m" \
       S4-S6 "🔴 S4 a group nothing ties to the app: not signalled"

m=$(mutant p2 "$NDT" \
    '        [[ -n "$w" && "$(proc_pgid "$w")" == "$pgid" ]] && return 0' \
    '        [[ -n "$w" ]] && return 0')
report "P2: any writer of the log vouches for the recorded group" "$m" \
       S4-S6 "🔴 S5 a writer vouches only for a group it is in"

m=$(mutant p3 "$NDT" \
    '        [[ -n "$w" && "$(proc_pgid "$w")" == "$pgid" ]] && return 0' \
    '        :')
report "P3 (control): a writer vouches for no group, so a viz is half stopped" "$m" \
       S1 "S1 control: the group a log writer is in is stopped"

m=$(mutant p4 "$NDT" \
    '    if late="$(pidfile_outlived_by "$f" "$pgid")"; then' \
    '    if false; then')
report "P4 (control): a number that is shown to be a stranger's is a failed stop" "$m" \
       S2 "  🔴 it is no failure: nothing was running (rc 2)"

m=$(mutant p5 "$NDT" \
    '    if [[ "$PF_STATE" == stale ]]; then APP_GROUP_WHY="$PF_WHY"; return 1; fi' \
    '    :')
report "P5 (control): a stale pidfile does not clear the group" "$m" \
       S2 "  🔴 and no failure either"

m=$(mutant p6 "$NDT" \
    '        if [[ "$(proc_pgid "$lead")" == "$pgid" ]]; then' \
    '        if false; then')
report "P6 (control): an app in its starter's group cannot be stopped cleanly" "$m" \
       S9 "  🔴 and the stop ends 0"

m=$(mutant p7 "$NDT" \
    '        [[ "$lead" == "$pgid" ]] && return 0' \
    '        return 0')
report "P7: the group an app runs in is signalled though it does not lead it" "$m" \
       S9 "🔴 S9 the program that started it is not"

m=$(mutant p8 "$NDT" \
    '    if ! app_group_shown "$name" "$pgid"; then' \
    '    if false; then')
report "P8: the group is not asked again at the signal" "$m" \
       S4-S6 "🔴 S6 the group is asked again at the signal: not signalled"

m=$(mutant p9 "$NDT" \
    '    group_reused_since "$pgid" "$t0" && return 0
    kill -TERM' \
    '    kill -TERM')
report "P9: a group whose number changed hands is sent TERM" "$m" \
       S11 "🔴 S11 the same for a group"

m=$(mutant p10 "$NDT" \
    '    group_reused_since "$pgid" "$t0" && return 0
    kill -KILL' \
    '    kill -KILL')
report "P10: a group whose number changed hands is sent KILL" "$m" \
       S11 "🔴 S11 before KILL, the same for a group"

m=$(mutant p11 "$NDT" \
    '                if [[ "$APP_GROUP_STATE" == unshown && "${e#* }" == "process group "* ]]; then' \
    '                if false; then')
report "P11: members of a group in doubt are called the app's" "$m" \
       S4-S6 "  🔴 it says what was not stopped"

m=$(mutant p12 "$NDT" \
    '                    if (( ${#extra[@]} == 0 && ${#doubt[@]} > 0 )); then' \
    '                    if false; then')
report "P12: an app with only a group in doubt left is 'not running'" "$m" \
       S4-S6 "  🔴 the stop ends 1"

m=$(mutant p13 "$NDT" \
    '            a="${f##*/app_}"; app_group_shown "${a%.pgid}" "$v" || continue' \
    '            :')
report "P13: a process is ours because its group has a recorded number" "$m" \
       S8 "🔴 S8 it is in a group with our number, the leader gone: not signalled"

m=$(mutant p14 "$NDT" \
    '            pidfile_outlived_by "$f" "$pid" >/dev/null && continue' \
    '            :')
report "P14: a process is ours because its pid is a number written down earlier" "$m" \
       S8 "🔴 S8 it has our group's number: not signalled"

m=$(mutant p15 "$NDT" \
    '        *) [[ -n "$(app_log_writers "$1" "$pid")" ]] || ! pidfile_outlived_by "$p" "$pid" >/dev/null || return 4 ;;' \
    '        *) ;;')
report "P15: the pidfile names an instance that started after it was written" "$m" \
       S8 "🔴 S8 another checkout's te has our pidfile's number: not signalled"

m=$(mutant p16 "$NDT" \
    '            "$log"|"$log.prev"|"$log.prev2") ;;' \
    '            "$log"*) ;;')
report "P16: every file whose name begins with the log's is the log" "$m" \
       S10 "🔴 S10 a program writing app_te.log.gz is not signalled"

m=$(mutant p17 "$NDT" \
    '            "$log"|"$log.prev"|"$log.prev2") ;;' \
    '            "$log") ;;')
report "P17 (control): a process from before the last start is lost" "$m" \
       S10 "🔴 S10 control: an earlier run's process, writing the renamed log, is stopped"

m=$(mutant p18 "$NDT" \
    '                app_pid_tied "$name" "$pid"' \
    '                true')
report "P18: a pid is signalled because it was the app at the look" "$m" \
       S11 "🔴 S11 a pid that was the app at the look is a stranger's now: not signalled"

m=$(mutant p19 "$NDT" \
    '    proc_running "$2" || return 1
    return "$rc"' \
    '    proc_running "$2" || return 1
    return 0')
report "P19: an app that cannot be looked inside is signalled" "$m" \
       S12 "🔴 S12 an app that cannot be looked inside is not signalled"

m=$(mutant p20 "$NDT" \
    '                if [[ -n "$(app_log_writers "$name" "$pid")" ]]; then' \
    '                if true; then')
report "P20: a pid is signalled because it wrote to the log at the look" "$m" \
       S11 "🔴 S11 a pid that wrote to the log at the look and does not now: not signalled"

m=$(mutant p21 "$NDT" \
    '    if ! proc_same "$pid" "$t0"; then
        proc_gone "$pid" "$t0" && return 0
        err "$name (pid $pid) was NOT signalled' \
    '    if false; then
        proc_gone "$pid" "$t0" && return 0
        err "$name (pid $pid) was NOT signalled')
report "P21: TERM goes to the number, whoever has it" "$m" \
       S11 "🔴 S11 the start time differs before TERM: not signalled"

m=$(mutant p22 "$NDT" \
    '    if ! proc_same "$pid" "$t0"; then
        proc_gone "$pid" "$t0" && return 0
        err "$name: pid $pid was NOT signalled' \
    '    if false; then
        proc_gone "$pid" "$t0" && return 0
        err "$name: pid $pid was NOT signalled')
report "P22: the same for a pid found by the log" "$m" \
       S11 "🔴 S11 the same for a pid found by the log"

m=$(mutant p23 "$NDT" \
    '    proc_same "$pid" "$t0" && kill -KILL "$pid" 2>/dev/null; sleep 1
    proc_gone "$pid" "$t0" && return 0
    pid_is_app' \
    '    kill -KILL "$pid" 2>/dev/null; sleep 1
    proc_gone "$pid" "$t0" && return 0
    pid_is_app')
report "P23: KILL goes to the number, whoever has it by then" "$m" \
       S11 "🔴 S11 the start time differs before KILL: not killed"

m=$(mutant p24 "$NDT" \
    '    proc_same "$pid" "$t0" && kill -KILL "$pid" 2>/dev/null; sleep 1
    proc_gone "$pid" "$t0" && return 0
    err "$name: pid $pid is STILL' \
    '    kill -KILL "$pid" 2>/dev/null; sleep 1
    proc_gone "$pid" "$t0" && return 0
    err "$name: pid $pid is STILL')
report "P24: the same for a pid found by the log" "$m" \
       S11 "🔴 S11 before KILL, the same for a pid found by the log"

m=$(mutant p25 "$NDT" \
    '; printf -v q '"'"'%q'"'"' "$f"' \
    '; q="$f"')
report "P25: the path in the suggested rm is not quoted" "$m" \
       S4-S6 "🔴 S4 a path with a space can be pasted"

m=$(mutant p26 "$NDT" \
    '            [[ "$APP_GROUP_STATE" == unshown && "${e#* }" == "process group "* ]] && indoubt=$(( indoubt + 1 ))' \
    '            :')
report "P26: apps orphans offers a stop that will not signal them" "$m" \
       S4-S6 "  🔴 and does not offer the stop as the remedy"

m=$(mutant p27 "$NDT" \
    '        (( indoubt > 0 )) && err "    nothing shows that process group' \
    '        true || err "    nothing shows that process group')
report "P27: apps orphans does not say that a stop will not signal them" "$m" \
       S4-S6 "🔴 S4 and says that a stop will not signal it"

m=$(mutant p28 "$NDT" \
    '        *) [[ -n "$(app_log_writers "$1" "$pid")" ]] || ! pidfile_outlived_by "$p" "$pid" >/dev/null || return 4 ;;' \
    '        *) ! pidfile_outlived_by "$p" "$pid" >/dev/null || return 4 ;;')
report "P28 (control): a clock that was set forward makes every app untracked" "$m" \
       S14 "🔴 S14 its own app, writing its log, is still the tracked one"

m=$(mutant p29 "$NDT" \
    '    while read -r w; do
        [[ -n "$w" && "$(proc_pgid "$w")" == "$pgid" ]] && return 0' \
    '    pidfile_outlived_by "$f" "$pgid" >/dev/null && return 1
    while read -r w; do
        [[ -n "$w" && "$(proc_pgid "$w")" == "$pgid" ]] && return 0')
report "P29 (control): the times are asked before the log" "$m" \
       S14 "🔴 S14 the log is asked before the times: the whole group is stopped"

m=$(mutant p30 "$NDT" \
    '            app_group_family "$lead" "$pgid" && return 0' \
    '            :')
report "P30 (control): a quiet child of an app without a session is lost" "$m" \
       S15 "🔴 S15 nobody else is in the group: the app and its quiet child are stopped"

m=$(mutant p31 "$NDT" \
    '    (( ${#APP_GROUP_OTHERS[@]} == 0 ))' \
    '    true')
report "P31: whoever is in the app's group is taken for its family" "$m" \
       S15 "🔴 S15 the app is stopped, the starter and the child are not signalled"

m=$(mutant p32 "$NDT" \
    '                app_survivor_add "$pid" "started by $name in a group it does not lead"' \
    '                :')
report "P32: the stop says ok over a child it left" "$m" \
       S15 "  🔴 and the stop does not say ok over it"

m=$(mutant p33 "$NDT" \
    '    if sid="$(proc_sid "${w:-0}")" && [[ "$sid" != "$pgid" ]]; then' \
    '    if false; then')
report "P33 (control): a shell's job with the recorded number is a failed stop" "$m" \
       S16 "  🔴 and no failure: it is in another session"

m=$(mutant p34 "$NDT" \
    'find /proc/${only:-[0-9]*}/fd' \
    'find /proc/[0-9]*/fd')
report "P34: the question about one pid is answered for all" "$m" \
       S17 "🔴 S17 and nobody, asked of one that does not"

m=$(mutant p35 "$NDT" \
    '            PROC_CHECKOUT_WHY="this checkout'"'"'s ${f##*/} names it"
            return 0' \
    '            continue')
report "P35 (control): the pidfile ties nothing" "$m" \
       S18 "🔴 S18 an app only its pidfile ties to this checkout is stopped"

m=$(mutant p36 "$NDT" \
    '    [[ -n "$(app_log_writers "$1" "$2")" ]] && return 0' \
    '    :')
report "P36 (control): the log ties nothing" "$m" \
       S18 "🔴 S18 an app only its log ties to this checkout is stopped"

# (Which program is the app at all, pid_is_app, is M42-M45 of mutate_ndt_hand_run.sh.)

m=$(mutant p39 "$NDT" \
    '                info "  pid $pid does not hold :$port any more -- not signalled"
                continue' \
    '                :')
report "P39: --deep signals a process that does not hold the port any more" "$m" \
       S20 "🔴 S20 it does not hold the port any more: not signalled"

m=$(mutant p40 "$NDT" \
    '            if ! proc_same "$pid" "$t0"; then
                if proc_gone "$pid" "$t0"; then' \
    '            if false; then
                if proc_gone "$pid" "$t0"; then')
report "P40: --deep sends TERM to the number, whoever has it" "$m" \
       S20 "🔴 S20 the number changed hands before TERM: not signalled"

m=$(mutant p41 "$NDT" \
    '{ proc_same "$pid" "$t0" && kill -KILL "$pid" 2>/dev/null; sleep 1; }' \
    '{ kill -KILL "$pid" 2>/dev/null; sleep 1; }')
report "P41: --deep sends KILL to the number, whoever has it by then" "$m" \
       S20 "🔴 S20 the number changed hands before KILL: not killed"

m=$(mutant p42 "$NDT" \
    '            [[ "${e#* }" == "started by "* ]] && apart=$(( apart + 1 ))' \
    '            :')
report "P42: apps orphans offers a stop that will not signal the child" "$m" \
       S15 "  🔴 and does not offer the stop as its remedy"

# --- a group is empty when the system says so (section 9c of the suite) --------------------------
# [Co-developed with claude code -- Adam]

m=$(mutant g1 "$NDT" \
    '        group_has_members "$want" || return 0' \
    '        return 0')
report "G1: a group is empty when one list has nobody of it" "$m" \
       S21 "🔴 S21 a process started while the app was told to end is stopped"

m=$(mutant g2 "$NDT" \
    '    [[ "$said" != *") - No such process" ]]' \
    '    return 1')
report "G2: a group in which nobody may be signalled is empty" "$m" \
       S22 "🔴 S22 the same when nobody in it may be signalled"

m=$(mutant g3 "$NDT" \
    '    [[ "$said" != *") - No such process" ]]' \
    '    return 0')
report "G3 (control): no group is ever empty" "$m" \
       S23 "S23 control: a group that has ended is empty after one list"

m=$(mutant g4 "$NDT" \
    '    [[ "$1" =~ ^[1-9][0-9]{0,8}$ ]] || return 1' \
    '    :')
report "G4 (control): a number no process can have is a group with members" "$m" \
       S23 "S23 control: a number no process can have is an empty group"

m=$(mutant g5 "$NDT" \
    '        group_has_members "$want" || return 0
    done
    return 3' \
    '        group_has_members "$want" || return 0
    done
    return 0')
report "G5: a group is empty when five lists have nobody of it" "$m" \
       S22 "🔴 S22 no list shows who is in the group: rc 3 and no pid, not 'empty'"

m=$(mutant g6 "$NDT" \
    '        (( look == 0 )) && [[ -z "$left" ]] && return 0
        group_reused_since' \
    '        [[ -z "$left" ]] && return 0
        group_reused_since')
report "G6: nobody is seen after TERM, so the group is empty" "$m" \
       S22 "🔴 S22 nobody is seen in the group after TERM: not empty"

m=$(mutant g7 "$NDT" \
    '    if (( look == 3 )); then group_has_members "$pgid" || return 0; return 3; fi' \
    '    :')
report "G7: a group in which nobody was seen is sent KILL" "$m" \
       S22 "  and no KILL follows from that"

m=$(mutant g8 "$NDT" \
    '    (( look == 0 )) && [[ -z "$left" ]] && return 0
    group_reused_since' \
    '    [[ -z "$left" ]] && return 0
    group_reused_since')
report "G8: nobody is seen after KILL, so the group is empty" "$m" \
       S22 "🔴 S22 nobody is seen in the group after KILL: not empty"

m=$(mutant g9 "$NDT" \
    '            APP_GROUP_STATE=unlisted' \
    '            :')
report "G9: a process in the group that cannot be named is only a search that could not be made" "$m" \
       S22 "🔴 S22 a stop that finds nothing else ends 1 and keeps the record"

m=$(mutant g10 "$NDT" \
    '                    if (( ${#extra[@]} == 0 )) && [[ "$APP_GROUP_STATE" == unlisted ]]; then' \
    '                    if false; then')
report "G10: a stop throws away the record of a group that is not empty" "$m" \
       S22 "🔴 S22 a stop that finds nothing else ends 1 and keeps the record"

m=$(mutant g11 "$NDT" \
    '    if [[ "$APP_GROUP_STATE" == unlisted ]]; then app_group_unlisted_say "$name" "$APP_GROUP"; return 1; fi' \
    '    :')
report "G11: the last look of a stop passes a group that is not empty" "$m" \
       S22 "🔴 S22 the last look of a stop does not say that nothing is left, or only that it could not look"

m=$(mutant g12 "$NDT" \
    '        (( ${#APP_SURVIVORS[@]} == 0 )) && [[ "$APP_GROUP_STATE" != unlisted ]] && break' \
    '        (( ${#APP_SURVIVORS[@]} == 0 )) && break')
report "G12: the last look of a stop does not look again" "$m" \
       S22 "  🔴 it looks again before it answers"

m=$(mutant g13 "$NDT" \
    '                       info "  process group $pgid: not empty, and /proc does not show who is in it; asked again once any pids below are stopped" ;;' \
    '                       info "  process group $pgid: empty" ;;')
report "G13: the stop says that such a group is empty" "$m" \
       S22 "🔴 S22 a stop does not call such a group empty"

m=$(mutant g14 "$NDT" \
    '        if (( grc == 3 )); then' \
    '        if false; then')
report "G14: whether the pidfile of such a group is stale cannot be judged" "$m" \
       S22 "🔴 S22 the pidfile is not stale"

m=$(mutant g15 "$NDT" \
    '    [[ "$APP_GROUP_STATE" == unlisted ]] && return 0' \
    '    :')
report "G15: ndt down takes such a group for a search that could not be made" "$m" \
       S22 "🔴 S22 ndt down: it is something left running, and a failure"

m=$(mutant g16 "$NDT" \
    '    if (( ${#APP_LEFT[@]} + ${#APP_LEFT_DOUBT[@]} == 0 )) && [[ "$APP_GROUP_STATE" != unlisted ]]; then' \
    '    if (( ${#APP_LEFT[@]} + ${#APP_LEFT_DOUBT[@]} == 0 )); then')
report "G16: ndt down only warns about such a group" "$m" \
       S22 "🔴 S22 ndt down: it is something left running, and a failure"

m=$(mutant g17 "$NDT" \
    '        elif [[ "$APP_GROUP_STATE" == unlisted ]]; then
            :      # said below' \
    '        elif false; then
            :      # said below')
report "G17: ndt down says that it stopped what was left, with somebody in the group" "$m" \
       S22 "🔴 S22 ndt down: the log writer beside it is stopped, and it does not say that this was all"

m=$(mutant g18 "$NDT" \
    '    if [[ "$APP_GROUP_STATE" == unlisted ]]; then app_group_unlisted_say "$name" "$APP_GROUP"; rc=1; fi' \
    '    :')
report "G18: such a group does not fail ndt down" "$m" \
       S22 "🔴 S22 ndt down: it is something left running, and a failure"

m=$(mutant g19 "$NDT" \
    '                    3) APP_STOP_GROUP="$name $pgid"' \
    '                    3) :')
report "G19: a group that no file records is forgotten when the app has ended" "$m" \
       S22 "🔴 S22 no file records the group: the stop does not say that the app was stopped"

m=$(mutant g20 "$NDT" \
    '        [[ "$APP_STOP_GROUP" == "$1 $APP_GROUP" ]] && ! app_group_recorded "$1" "$APP_GROUP" && app_group_unlisted_say "$1" "$APP_GROUP"' \
    '        :')
report "G20: ndt down sends the user to a stop that will not find the group" "$m" \
       S22 "  🔴 ndt down counts it, and names the group"

m=$(mutant g21 "$NDT" \
    '            APP_SURVIVOR_BLIND="${APP_SURVIVOR_BLIND:+$APP_SURVIVOR_BLIND; }process group: a process is in $out ($pgid), and /proc does not show which"' \
    '            :')
report "G21: apps orphans says nothing about such a group" "$m" \
       S22 "🔴 S22 apps orphans does not say that nothing is there"

m=$(mutant g22 "$NDT" \
    '    left="$(app_group_pids "$pgid")" || return $?
    [[ -z "$left" ]]' \
    '    left="$(app_group_pids "$pgid")" || return 2
    [[ -z "$left" ]]')
report "G22: nobody is seen at the first look, so the group is refused" "$m" \
       S22 "🔴 S22 nobody is seen in the group at the first look: not empty, and nothing is sent"

m=$(mutant g23 "$NDT" \
    '    if [[ "$APP_STOP_GROUP" == "$name "* ]] && group_has_members "${APP_STOP_GROUP#* }"; then' \
    '    if [[ "$APP_STOP_GROUP" == "$name "* ]]; then')
report "G23 (control): a remembered group that has ended is asked, and the recorded one is not" "$m" \
       S23 "S23 control: a remembered group that has ended does not hide the recorded one"

m=$(mutant g24 "$NDT" \
    ' && ! app_group_recorded "$1" "$APP_GROUP" && app_group_unlisted_say "$1" "$APP_GROUP"' \
    ' && app_group_unlisted_say "$1" "$APP_GROUP"')
report "G24 (control): ndt down names a group that the next stop will name" "$m" \
       S22 "🔴 S22 ndt down: a recorded group that a stop could not see into is counted, and the next stop names it"

# --- a group whose members survived TERM and KILL (S24 of the suite) ----------------------------
# [Co-developed with claude code -- Adam]

m=$(mutant h1 "$NDT" \
    '                    1) APP_STOP_GROUP="$name $pgid"' \
    '                    1) :')
report "H1: a group whose members survived TERM and KILL is forgotten when the app has ended" "$m" \
       S24 "🔴 S24 ndt down counts a group whose members survived TERM and KILL, when no file records it"

m=$(mutant h2 "$NDT" \
    '    elif app_left_behind "$1"; then' \
    '    elif [[ "$APP_STOP_GROUP" == "$1 "* ]]; then
        rc=0
    elif app_left_behind "$1"; then')
report "H2 (control): ndt down counts a remembered group that has ended" "$m" \
       S24 "S24 control: a group that has ended by then is not counted, and not named"

# --- a process the stop named and did not stop, found by a log it no longer writes to (S25) -----
# [Co-developed with claude code -- Adam]

m=$(mutant h3 "$NDT" \
    '                    APP_STOP_LEFT+=("$pid"); rc=1
                fi' \
    '                    rc=1
                fi')
report "H3: a process found by the log that no longer writes to it is forgotten" "$m" \
       S25 "🔴 S25 ndt down counts a process the stop named and did not stop, when it no longer writes to the app's log"

m=$(mutant h4 "$NDT" \
    '        named="$(app_stop_left_running)" || named=""' \
    '        named=""')
report "H4: ndt down over an app that has ended does not ask what the stop named" "$m" \
       S25 "🔴 S25 ndt down over an app that has ended counts what the stop named and did not stop"

m=$(mutant h5 "$NDT" \
    '        proc_running "$p" && out="${out:+$out }$p"' \
    '        out="${out:+$out }$p"')
report "H5 (control): ndt down over an app that has ended counts a named process that has ended" "$m" \
       S25 "S25 control: what the stop named and has ended by then is not counted over an app that has ended"

m=$(mutant h6 "$NDT" \
    '    named="$(app_stop_left_running)" || return "$rc"' \
    '    named="${APP_STOP_LEFT[*]-}"; [[ -n "$named" ]] || return "$rc"')
report "H6 (control): ndt down counts a named process that has ended" "$m" \
       S25 "S25 control: a process the stop named that has ended by then is not counted"

m=$(mutant h7 "$NDT" \
    '    app_stop_left_say "$1" "$named"' \
    '    :')
report "H7: ndt down over an app it found running counts the process and does not name it" "$m" \
       S25 "  🔴 ndt down names it, and says what to do"

m=$(mutant h8 "$NDT" \
    '    named="$(app_stop_left_running)" || return "$rc"' \
    '    (( rc == 1 )) || return 0
    named="$(app_stop_left_running)" || return "$rc"')
report "H8: ndt down over an app it found running names the process only when nothing else is found" "$m" \
       S25 "🔴 S25 ndt down names the process the stop did not stop also when something else is still found"

m=$(mutant h9 "$NDT" \
    '        [[ -z "$named" ]] || { app_stop_left_say "$name" "$named"; rc=1; }' \
    '        [[ -z "$named" ]] || (( ${#APP_LEFT[@]} > 0 )) || { app_stop_left_say "$name" "$named"; rc=1; }')
report "H9: ndt down over an app that has ended names the process only when nothing else is found" "$m" \
       S25 "🔴 S25 ndt down over an app that has ended names the process the stop did not stop also when something else is still found"

# [Co-developed with claude code -- Adam] Every other line of the change that decides something has its mutant here.
m=$(mutant h10 "$NDT" \
    '    if [[ "$APP_STATE" != not-running ]]; then
        rc=0
    elif' \
    '    if [[ "$APP_STATE" != not-running ]]; then
        return 0
    elif')
report "H10: ndt down over an app that still runs does not name the process" "$m" \
       S25 "🔴 S25 ndt down names the process the stop did not stop also when the app itself still runs"

m=$(mutant h11 "$NDT" \
    '        app_left_behind "$name"
        named="$(app_stop_left_running)" || named=""' \
    '        named="$(app_stop_left_running)" || named=""
        app_left_behind "$name"')
report "H11: the list is read before the second look, and a process that ended during it is named" "$m" \
       S25 "S25 control: what the stop named and has ended by the second look is not named over an app that has ended"

m=$(mutant h12 "$NDT" \
    '        elif [[ -n "$named" ]]; then
            :      # named below
' \
    '')
report "H12: ndt down says that it stopped what was left, beside the process it names" "$m" \
       S25 "  🔴 and does not say that it stopped it, it names it"

m=$(mutant h13 "$NDT" \
    '        [[ -z "$named" ]] || { app_stop_left_say "$name" "$named"; rc=1; }' \
    '        [[ -z "$named" ]] || { app_stop_left_say "$name" "$named"; }')
report "H13: ndt down over an app that has ended names the process and does not count it" "$m" \
       S25 "🔴 S25 ndt down over an app that has ended counts what the stop named and did not stop"

m=$(mutant h14 "$NDT" \
    '        [[ -z "$named" ]] || { app_stop_left_say "$name" "$named"; rc=1; }' \
    '        [[ -z "$named" ]] || { rc=1; }')
report "H14: ndt down over an app that has ended counts the process and does not name it" "$m" \
       S25 "  🔴 and does not say that it stopped it, it names it"

m=$(mutant h15 "$NDT" \
    '    if (( ${#p[@]} == 1 )); then' \
    '    if (( ${#p[@]} >= 1 )); then')
report "H15: several pids are named with the words for one" "$m" \
       S25 "🔴 S25 several pids are named in one sentence, with how to look at them"

m=$(mutant h16 "$NDT" \
    '    if (( ${#p[@]} == 1 )); then' \
    '    if (( ${#p[@]} == 0 )); then')
report "H16: one pid is named with the words for several" "$m" \
       S25 "  🔴 ndt down names it, and says what to do"

m=$(mutant h17 "$NDT" \
    '    local list="${2// /,}"' \
    '    local list="$2"')
report "H17: several pids are given to ps as separate words" "$m" \
       S25 "🔴 S25 several pids are named in one sentence, with how to look at them"

m=$(mutant h18 "$NDT" \
    '    [[ -n "$out" ]] && echo "$out"' \
    '    echo "$out"')
report "H18 (control): the list of running pids answers yes when it is empty" "$m" \
       S25 "S25 control: a process the stop named that has ended by then is not counted"

m=$(mutant h19 "$NDT" \
    '        rc=0
    fi
    named="$(app_stop_left_running)" || return "$rc"' \
    '        return 0
    fi
    named="$(app_stop_left_running)" || return "$rc"')
report "H19: ndt down over an app it found running names the process only when nothing else is left" "$m" \
       S25 "🔴 S25 ndt down names the process the stop did not stop also when something else is still found"

m=$(mutant h20 "$NDT" \
    '    app_stop_left_say "$1" "$named"
    return 0' \
    '    app_stop_left_say "$1" "$named"
    return "$rc"')
report "H20: ndt down over an app it found running names the process and does not count it" "$m" \
       S25 "🔴 S25 ndt down counts a process the stop named and did not stop, when it no longer writes to the app's log"

m=$(mutant h21 "$NDT" \
    '    local named rc=1' \
    '    local named rc=0')
report "H21 (control): ndt down counts an app the stop failed over when nothing of it is left" "$m" \
       S25 "S25 control: a process the stop named that has ended by then is not counted"

# --- the stop waits for a writer that no longer writes, as for one the app started (S25) --------
# [Co-developed with claude code -- Adam]

m=$(mutant w1 "$NDT" \
    '                        for epid in 1 2 3 4 5 6 7 8 9 10; do proc_gone "$pid" "$t0" && break; sleep 0.5; done
                        proc_gone "$pid" "$t0" && continue
                        [[ -z "$(app_log_writers' \
    '                        proc_gone "$pid" "$t0" && continue
                        [[ -z "$(app_log_writers')
report "W1: the stop does not wait for a writer that no longer writes" "$m" \
       S25 "🔴 S25 a writer that no longer writes and ends while the stop waits for it is not named, and the stop ends 0"

m=$(mutant w2 "$NDT" \
    '                        proc_gone "$pid" "$t0" && continue
                        [[ -z "$(app_log_writers' \
    '                        [[ -z "$(app_log_writers')
report "W2: one that ended during the wait is named all the same" "$m" \
       S25 "🔴 S25 a writer that no longer writes and ends while the stop waits for it is not named, and the stop ends 0"

m=$(mutant w3 "$NDT" \
    '                        [[ -z "$(app_log_writers "$name" "$pid")" ]] || { app_kill_by_existence "$pid" "$name" "${e#* }" "$t0" || rc=1; continue; }' \
    '                        :')
report "W3: after the wait, whether it writes to the log is not asked again" "$m" \
       S25 "🔴 S25 a writer that writes to the log again by the end of the wait is stopped as one, and the stop ends 0"

m=$(mutant w4 "$NDT" \
    '                        proc_gone "$pid" "$t0" && continue
                        [[ -z "$(app_log_writers' \
    '                        continue
                        [[ -z "$(app_log_writers')
report "W4 (control): a writer that no longer writes is never named, ended or not" "$m" \
       S25 "🔴 S25 ndt down counts a process the stop named and did not stop, when it no longer writes to the app's log"

m=$(mutant w5 "$NDT" \
    '                    if [[ "${e#* }" == "writing to "* ]]; then' \
    '                    if true; then')
report "W5: a survivor found by another channel than the log is waited for too" "$m" \
       S25 "S25 control: a survivor found by the app's port is named at once, and is not waited for"

m=$(mutant w6 "$NDT" \
    '                        [[ -z "$(app_log_writers "$name" "$pid")" ]] ||' \
    '                        false ||')
report "W6 (control): after the wait, a process that does not write to the log is signalled as if it did" "$m" \
       S25 "  nothing is signalled that was not before, with the app found running"

# --- what `ndt down` does about processes an app left running after it ended --------------------
# [Co-developed with claude code -- Adam]
# What may be signalled at all is app_stop's, and P1 to P42 above are its guards.

m=$(mutant d1 "$NDT" \
    '            app_left_behind "$a"; left=$?' \
    '            left=1')
report_down "D1: ndt down passes an app that is not running" "$m" \
       "🔴 the child that writes to the log is gone"

m=$(mutant d2 "$NDT" \
    '        app_stop "$name" >/dev/null 2>&1' \
    '        true')
report_down "D2: what is left is named and not stopped" "$m" \
       "🔴 the child only the process group names is gone"

m=$(mutant d3 "$NDT" \
    '        if [[ "$APP_GROUP_STATE" == unshown && "${e#* }" == "process group "* ]]; then
            APP_LEFT_DOUBT' \
    '        if false; then
            APP_LEFT_DOUBT')
report_down "D3: a group in doubt is called the app's" "$m" \
       "🔴 it is named as not stopped"

m=$(mutant d4 "$NDT" \
    '            APP_LEFT_DOUBT+=("$e")' \
    '            :')
report_down "D4: a group in doubt is passed silently" "$m" \
       "🔴 the one that cannot be looked inside is named"

m=$(mutant d5 "$NDT" \
    '                down_rc=1; left_apps="${left_apps:+$left_apps, }$a"' \
    '                left_apps="${left_apps:+$left_apps, }$a"')
report_down "D5: what was not stopped does not reach the exit status" "$m" \
       "🔴 the teardown ends 1 over it"

m=$(mutant d6 "$NDT" \
    '        app_group_doubt "$name" "${APP_LEFT_DOUBT[@]}"
        rc=1' \
    '        app_group_doubt "$name" "${APP_LEFT_DOUBT[@]}"')
report_down "D6: a group in doubt is named and the teardown is clean" "$m" \
       "🔴 and the teardown ends 1 over what is left"

m=$(mutant d7 "$NDT" \
    '        if ! proc_running "${e%% *}"; then continue; fi' \
    '        :')
report_down "D7 (control): a process that has ended is counted" "$m" \
       "🔴 one that has ended by then changes no byte"

m=$(mutant d8 "$NDT" \
    '    case "$name" in nsr|viz|te) ;; *) return 1 ;; esac' \
    '    :')
report_down "D8 (control): energy and sim are asked too" "$m" \
       "🔴 sim is not asked: no byte changes"

m=$(mutant d9 "$NDT" \
    '    (( ${#APP_SURVIVORS[@]} == 0 )) && [[ -n "$APP_SURVIVOR_BLIND" ]] && return 2' \
    '    :')
report_down "D9: a search that could not be made reads as nothing left" "$m" \
       "🔴 a search that could not be made is said"

m=$(mutant d10 "$NDT" \
    '        if (( ${#APP_LEFT[@]} > 0 )); then
            err "could NOT stop what' \
    '        if false; then
            err "could NOT stop what')
report_down "D10: a stop that failed is not a failed teardown" "$m" \
       "🔴 a stop that failed: the teardown ends 1"

# (What is judged after the stop, and not by the list from before it, is D19 and D20.)
m=$(mutant d12 "$NDT" \
    '                not_verified "what $a left running"' \
    '                :')
report_down "D12: the claim note is not told" "$m" \
       "  🔴 the claim note is told what was not verified"

m=$(mutant d13 "$NDT" \
    '    [[ -n "$left_apps" ]] && err "not clean: an app or what it left running (named under [0/3]) is still running: $left_apps"' \
    '    :')
report_down "D13: the last word after 'verify clean' is clean" "$m" \
       "  🔴 and after 'verify clean' it says not clean"

m=$(mutant d14 "$NDT" \
    '            (( left == 1 )) && continue' \
    '            :')
# Named on the step and not on the comparison before it: the teardown that comparison is made with does not ask
# what was left, but it runs the mutated line too, so both print the step and are equal.
report_down "D14 (control): an app that left nothing is reported" "$m" \
       "  and the apps step is not shown"

m=$(mutant d15 "$NDT" \
    '                   left_apps="${left_apps:+$left_apps, }$a"; down_rc=1' \
    '                   left_apps="${left_apps:+$left_apps, }$a"')
report_down "D15: an app that could not be stopped does not reach the exit status" "$m" \
       "🔴 an app that could not be stopped: the teardown ends 1"

m=$(mutant d16 "$NDT" \
    '               if down_still_there "$a"; then' \
    '               if true; then')
report_down "D16 (control): a stop that answered 1 over an app that is gone is a failure" "$m" \
       "🔴 the stop answered 1 and nothing is left: not a failure"

m=$(mutant d17 "$NDT" \
    '    elif app_left_behind "$1"; then' \
    '    elif false; then')
report_down "D17: a group in doubt beside a stopped app is a clean teardown" "$m" \
       "🔴 a group in doubt beside a stopped app: the teardown ends 1"

m=$(mutant d18 "$NDT" \
    '                   not_verified "stopping $a"' \
    '                   :')
report_down "D18: the claim note is not told about the app" "$m" \
       "  🔴 the claim note is told about the app"

m=$(mutant d19 "$NDT" \
    '        app_left_behind "$name"
        named="$(app_stop_left_running)" || named=""
        if (( ${#APP_LEFT[@]} > 0 )); then' \
    '        local e; local -a was=("${APP_LEFT[@]}"); APP_LEFT=()
        for e in "${was[@]}"; do proc_running "${e%% *}" && APP_LEFT+=("$e"); done
        named="$(app_stop_left_running)" || named=""
        if (( ${#APP_LEFT[@]} > 0 )); then')
report_down "D19: a process that was started at the stop is not seen" "$m" \
       "🔴 a successor started at the stop: the teardown ends 1"

m=$(mutant d20 "$NDT" \
    '        app_left_behind "$name"
        named="$(app_stop_left_running)" || named=""
        if (( ${#APP_LEFT[@]} > 0 )); then' \
    '        local -a was=(${APP_LEFT_DOUBT[@]+"${APP_LEFT_DOUBT[@]}"}); app_left_behind "$name"; APP_LEFT_DOUBT=(${was[@]+"${was[@]}"})
        named="$(app_stop_left_running)" || named=""
        if (( ${#APP_LEFT[@]} > 0 )); then')
report_down "D20 (control): a group in doubt that has ended is a failure" "$m" \
       "  🔴 and is not a failure"

m=$(mutant d21 "$NDT" \
    '    named="$(app_stop_left_running)" || return "$rc"' \
    '    return "$rc"')
report_down "D21: a child the stop could only name is a clean teardown" "$m" \
       "🔴 a child the stop could only name: the teardown ends 1"

m=$(mutant d22 "$NDT" \
    '    if [[ "$APP_STATE" != not-running ]]; then
        rc=0
    elif app_left_behind "$1"; then' \
    '    if app_left_behind "$1"; then')
report_down "D22: an app that is still running is not asked for again" "$m" \
       "🔴 an app that could not be stopped: the teardown ends 1"

m=$(mutant d23 "$NDT" \
    '                       err "   if it is another user'"'"'s, it is theirs to stop, and '"'"'ndt down'"'"' ends 1 while it runs"' \
    '                       :')
report "D23: the stop does not say whose the app may be" "$m" \
       S12 "  🔴 it says whose it may be, and what 'ndt down' does meanwhile"

echo
[[ "$(sha256sum "$NDT" | cut -d' ' -f1)" == "$BASE_NDT" ]] || { echo "🔴 baseline CHANGED -- ndt was written during the gate"; exit 3; }
echo "baseline byte-identical: yes (tools/test_workflow/ndt)"
if [[ "$SURVIVORS" -eq 0 ]]; then
    echo "mutation gate: $MUTATIONS mutations, 0 survived"; exit 0
else
    echo "mutation gate: $MUTATIONS mutations, $SURVIVORS survived"; exit 1
fi
