#!/usr/bin/env bash
#
# Mutation gate for tests/shell/test_apps_residue.sh and tests/python/test_app_residue_rules.py
# (FIXED-ISSUES G-12), with tests/shell/test_ndt_status_residue_row.sh and, for the P4 clock
# record a stop writes, tests/shell/test_ndt_helper_apps_window.sh. The T mutations are the wait
# `ndt apps stop` makes on P4 before it closes a stopped app's clock record.
# T16 removes the first key check of stop_tail_rewrite. Its case is a record whose tail another stop
# rewrote during the wait: awk would write this stop's tail over it, and only that check sees it (the
# check after awk compares everything but the tail). A record replaced in any other field is caught by
# both checks, so it is no case for T16.
#
# [Co-developed with claude code -- Adam]
#
# Each mutation puts back one piece of G-12 -- an app that took a lock, installed a rule and was
# killed by pid, over which `ndt apps orphans` answered `ok  no untracked app processes` rc 0 --
# or one of the wrong answers "print the residue" invites, and must turn its NAMED case red.
#
# 🔴 Two directions. The mutations marked (widening) stay GREEN where the suites require RED: one
# lists every rule in the table, burying G-12's single pri-96 entry under the fabric's own
# baseline; one reports an unreadable answer as no residue, which is G-12's failure shape moved
# into the tool that exists to fix it. Both look exactly like a working report.
#
# 🔴 A DELETING mutation is included (M9). The decision is "list, do not delete", and a gate
# that only checks the listing would not notice a later edit that started removing flow entries
# from a reporting verb.
#
# 🔴 BOTH SUITES ARE DRIVEN. The python one owns the rule-selection logic (fake kernel answers,
# no fabric); the shell one owns the wiring and the prose. A mutation is reported against
# whichever suite names it, so a mutation that breaks the logic but not the wiring, or the other
# way round, still has to be caught by something.
#
# 🔴 Guards its own baseline: mutations are applied to COPIES in a temp dir and both suites are
# pointed at them with NDT_UNDER_TEST. tools/test_workflow/ndt is never written -- another
# session may be executing it -- and the sha256 line at the bottom says so.
#
# 🔴 A mutant directory carries ports.sh and sudo_surface.sh: ndt sources both from beside
# itself, so a copy without them exits 2 at source time and every case goes red for the wrong
# reason.
#
# 🔴 A mutation that will not apply, a non-unique anchor, or the WRONG case going red counts as
# SURVIVOR -- never as skipped.
#
# Exit: 0 every mutation caught, 1 a mutation survived, 2 refused (baseline red / harness),
#       3 the file under test changed while the gate ran.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
NDT="$REPO/tools/test_workflow/ndt"
SH_TEST="$HERE/test_apps_residue.sh"
PY_TEST="$REPO/tests/python/test_app_residue_rules.py"
ROW_TEST="$HERE/test_ndt_status_residue_row.sh"
WIN_TEST="$HERE/test_ndt_helper_apps_window.sh"
BK=$(mktemp -d "${TMPDIR:-/tmp}/apps-residue-mutate-XXXXXX")
trap 'rm -rf "$BK"' EXIT
BASE_NDT=$(sha256sum "$NDT" | cut -d' ' -f1)

SURVIVORS=0
MUTATIONS=0

run_sh()  { NDT_UNDER_TEST="$1/ndt" timeout 600 bash "$SH_TEST" 2>&1; }
run_py()  { NDT_UNDER_TEST="$1/ndt" timeout 600 python3 "$PY_TEST" 2>&1; }
run_row() { NDT_UNDER_TEST="$1/ndt" timeout 600 bash "$ROW_TEST" 2>&1; }
run_win() { NDT_UNDER_TEST="$1/ndt" timeout 600 bash "$WIN_TEST" 2>&1; }

report() {   # $1 = mutation name, $2 = mutant dir, $3 = case that must fail, $4 = sh|py|row|win
    local out rc pat
    MUTATIONS=$((MUTATIONS+1))
    if   [[ "${4:-sh}" == py  ]]; then out=$(run_py "$2");  rc=$?; pat="$3"
    elif [[ "${4:-sh}" == row ]]; then out=$(run_row "$2"); rc=$?; pat="FAILED   $3"
    elif [[ "${4:-sh}" == win ]]; then out=$(run_win "$2"); rc=$?; pat="FAILED   $3"
    else                               out=$(run_sh "$2");  rc=$?; pat="FAILED   $3"; fi
    if [[ "$rc" -ne 0 ]] && grep -qF "$pat" <<<"$out"; then
        printf '  caught   %-56s (%s went red)\n' "$1" "$3"
    else
        SURVIVORS=$((SURVIVORS+1))
        printf '  SURVIVED %-56s (%s stayed green -- that case proves nothing)\n' "$1" "$3"
        grep -E '^  FAILED|^Ran |^FAIL|^ERROR' <<<"$out" | sed 's/^/             /'
    fi
}

# The parameters are NAMED rather than used positionally so tests/shell/check_gate_anchors.py can
# read this gate: it learns which argument is the anchor and which is the file from this
# function's own `local ... file="$2" old="$3"` line.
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

echo "baseline (all four suites must be green before any mutation):"
base="$BK/base"; mkdir -p "$base"
cp "$NDT" "$base/ndt"; chmod +x "$base/ndt"
cp "$REPO/tools/test_workflow/ports.sh" "$base/ports.sh"
cp "$REPO/tools/test_workflow/sudo_surface.sh" "$base/sudo_surface.sh"
cp "$REPO/tools/test_workflow/components.env" "$base/components.env"
run_sh  "$base" | tail -1
run_py  "$base" | tail -1
run_row "$base" | tail -1
run_win "$base" | tail -1
run_sh  "$base" >/dev/null 2>&1 || { echo "  shell baseline is RED -- mutations prove nothing"; exit 2; }
run_py  "$base" >/dev/null 2>&1 || { echo "  python baseline is RED -- mutations prove nothing"; exit 2; }
run_row "$base" >/dev/null 2>&1 || { echo "  --check-row baseline is RED -- mutations prove nothing"; exit 2; }
run_win "$base" >/dev/null 2>&1 || { echo "  window-record baseline is RED -- mutations prove nothing"; exit 2; }
echo

# --- the wiring: G-12 is a report nobody runs -------------------------------------------------

# The measured case exactly: the app was already dead, so `apps stop` had nothing to stop. A
# residue report wired to the "something was stopped" branch prints nothing here.
m=$(mutant m1 "$NDT" \
    '            residue_report $targets' \
    '            :')
report "M1: 'ndt apps stop' stops reporting residue" "$m" \
       "🔴 and the residue is printed anyway"

m=$(mutant m2 "$NDT" \
    '            residue_report $APP_NAMES' \
    '            :')
report "M2: 'ndt apps orphans' stops reporting residue" "$m" \
       "'apps orphans' prints the residue too"

# --- the rules: what is listed, and what is not -----------------------------------------------

# (widening) Every rule in the table is listed. On a 128-host fabric that is thousands of lines
# and G-12's single pri-96 entry is in there somewhere. It satisfies every "is the residue
# listed" case in both suites.
m=$(mutant m3 "$NDT" \
    '                if now - dur < started:
                    continue' \
    '                if False:
                    continue')
report "M3 (widening): every rule in the table is listed" "$m" \
       "test_the_baseline_fabric_is_excluded" py

# The opposite widening: nothing is ever listed. Every "the baseline is excluded" case passes.
m=$(mutant m4 "$NDT" \
    '                inside.append((dpid, pri, head + "  installed %s ago" % _age(dur)))' \
    '                pass')
report "M4 (widening): no rule is ever listed" "$m" \
       "test_a_rule_installed_inside_the_window_is_listed" py

# 🔴 G-12's own shape, moved into the tool that exists to fix it: a rule whose age cannot be read
# is dropped, so the report is shorter, cleaner, and has silently stopped looking.
m=$(mutant m5 "$NDT" \
    '                    unknown.append(head + "  age=UNKNOWN (no usable duration_sec -- it can be"
                                          " placed neither inside nor outside the window)")
                    continue' \
    '                    continue')
report "M5: a rule that cannot be dated is silently dropped" "$m" \
       "test_a_rule_with_no_duration_is_listed_as_unknown_not_dropped" py

# Only the first switch is walked. On the measured fabric the residue was on s2.
m=$(mutant m6 "$NDT" \
    '    for sw in entries or []:' \
    '    for sw in (entries or [])[:1]:')
report "M6: only the first switch is looked at" "$m" \
       "test_every_switch_is_walked_not_just_the_first" py

# --- the locks --------------------------------------------------------------------------------

m=$(mutant m7 "$NDT" \
    '        423) echo "held $(json_field "$body" held_by_lease) $(json_field "$body" retry_after_s)" ;;' \
    '        423) echo "free" ;;')
# Named against 5H, not 5A: groups 5A-5G stub lock_probe out, so this mutation is invisible to
# them. It survived until 5H was written, which is what the gate is for.
report "M7: a 423 is read as a free lock" "$m" \
       "🔴 a 423 is a HELD lock, with the lease it named"

# 🔴 "Could not look" reported as "nothing there" -- the conflation this repository keeps
# finding, here on the only channel that can see a lock at all.
m=$(mutant m8 "$NDT" \
    '        *)   echo "unknown http ${code:-none}" ;;' \
    '        *)   echo "free" ;;')
report "M8: an unanswerable probe is reported as free" "$m" \
       "🔴 any other code is NOT CHECKED, never free"

# --- the decision: list, do not delete --------------------------------------------------------

# 🔴 The rule is to list the app's rules and not delete them automatically. This is the edit that
# would quietly undo it, and it would look like an improvement in a diff.
m=$(mutant m9 "$NDT" \
    '    info "  NOT deleted, and nothing here deletes them."' \
    '    curl -s -X POST http://localhost:8000/ndt/delete_flow_entry >/dev/null 2>&1
    info "  NOT deleted, and nothing here deletes them."')
report "M9: the report starts deleting what it finds" "$m" \
       "test_nothing_in_the_residue_path_deletes_anything" py

# --- the window ------------------------------------------------------------------------------

# No pidfile means no window; defaulting to one attributes the entire flow table to an app that
# may never have written a line of it.
#
# 🔴 RE-ANCHORED 2026-09-12. The anchor was `app_started_at`'s closing `return 1`
# followed by `http_get_flow_entries() {`, and RESIDUE-1's fix put a new function between those
# two -- so the anchor stopped applying, the mutant carried an UNMODIFIED ndt, and this gate
# printed `SURVIVED M10 ... that case proves nothing`. `check_gate_anchors.py HEAD` said
# `MISSING:1` for this file in the same round, which is how it was found rather than believed.
# The anchor is now app_started_at's own last two lines: same function, same statement, and it
# does not depend on what follows the closing brace. [Co-developed with claude code -- Adam]
# 2026-09-28: the line now reads the caller's `now` first (one clock per residue report).
m=$(mutant m10 "$NDT" \
    '    [[ -n "$best" ]] && { echo "$(( ${now:-$(date +%s)} - best ))"; return 0; }
    return 1
}' \
    '    [[ -n "$best" ]] && { echo "$(( ${now:-$(date +%s)} - best ))"; return 0; }
    echo 0
}')
report "M10: an app with no record gets a window of all time" "$m" \
       "🔴 and refuses to read that as 'left nothing'"

# A kernel that is not answering reported as a clean network -- the sentence 5F exists for.
m=$(mutant m11 "$NDT" \
    '        warn "the kernel is not up (:8000 closed) -- rules and locks CANNOT be checked."
        warn "this is not '\''the lab is clean'\''. it is '\''nobody asked'\''. (FIXED-ISSUES G-12)"' \
    '        ok "nothing to report"')
report "M11: a kernel that is down is reported as nothing to report" "$m" \
       "it says rules and locks cannot be checked"

# 🔴 The plumbing bug this code was actually written with, kept as a mutation because it produced
# a perfectly clean-looking report: `python3 - <<'\''PY'\''` puts the SCRIPT on stdin, so reading
# the flow table from sys.stdin reads the end of its own source and answers "unreadable".
m=$(mutant m12 "$NDT" \
    '    python3 - "$1" "$2" "${3:-unknown}" "${4:-}" "${5:-}" "${6:-}" 3<&0 4<<<"${RESIDUE_P4_CLOCK:-}" <<'\''PY'\''' \
    '    python3 - "$1" "$2" "${3:-unknown}" "${4:-}" "${5:-}" "${6:-}" 4<<<"${RESIDUE_P4_CLOCK:-}" <<'\''PY'\''')
report "M12: the flow table is read from the heredoc, not the pipe" "$m" \
       "🔴 the rule installed during the app's window"

# 🔴 And the defect the shell suite caught on 2026-09-06: rebinding the function's own positional
# parameters from inside the lock loop, so the first HELD lock replaced the app list.
m=$(mutant m13 "$NDT" \
    '                read -r _ lease retry <<<"$lock"' \
    '                set -- $lock; lease="${2:-}"; retry="${3:-}"')
report "M13: the lock loop rebinds the app list" "$m" \
       "  and the rule it left"

# --- the new exit code introduced on 09-06 -----------------------------------------
#
# 🔴 The recommendation had been to leave `orphans`' rc meaning "processes" so the gates that
# read it kept working. The exit code was made distinct instead, and these are the edits that
# would quietly put the old behaviour back -- each of them looks like a tidy-up in a diff.

m=$(mutant m14 "$NDT" \
    '            residue_verdict; local rrc=$?' \
    '            local rrc=0')
report "M14: 'apps orphans' stops taking its code from the residue" "$m" \
       "🔴 a held lock and a rule in the window -> rc 4, not 0"

# (widening) Everything is residue, so the verb is red on every P4 fabric and on every machine
# where an app was never started. It satisfies every "goes red" case and destroys the gate.
m=$(mutant m15 "$NDT" \
    '    (( RESIDUE_UNDATABLE > 0 || RESIDUE_BLIND > 0 )) && return 5' \
    '    (( RESIDUE_UNDATABLE > 0 || RESIDUE_BLIND > 0 )) && return 4')
report "M15 (widening): 'could not check' is reported as residue" "$m" \
       "🔴 undatable is rc 5 (NOT CHECKED), never rc 4 (residue)"

# The opposite widening: nothing is ever a blind spot, so a machine whose window records are
# gone reports a clean network it never looked at -- G-12's own shape.
m=$(mutant m16 "$NDT" \
    '                warn "      not absent. rules it installed cannot be found by this tool."
                RESIDUE_BLIND=$(( RESIDUE_BLIND + 1 ))' \
    '                warn "      not absent. rules it installed cannot be found by this tool."')
report "M16: a lost window is not counted against the code" "$m" \
       "🔴 and that is rc 5 -- not checked, not clean"

# ...and the other direction: an app that was never started counts as a blind spot, so the verb
# answers 5 on every clean machine. A gate that can never pass is ignored within a day.
m=$(mutant m17 "$NDT" \
    '                info "      (its log is empty or absent too -- no sign it ever ran here)"' \
    '                info "      (its log is empty or absent too -- no sign it ever ran here)"
                RESIDUE_BLIND=$(( RESIDUE_BLIND + 1 ))')
report "M17 (widening): never-started apps count as unchecked" "$m" \
       "🔴 a clean network -> rc 0 (the codes are not always red)"

# --- W16-2: the same question asked by `ndt status --check` ------------------------------------

m=$(mutant m18 "$NDT" \
    '    if [[ -n "$check" ]]; then
        status_residue_row
        (( ${#STATUS_RESIDUE_PROBLEMS[@]} > 0 )) && problems+=("${STATUS_RESIDUE_PROBLEMS[@]}")
    fi' \
    '    :')
report "M18: '--check' stops looking at the network" "$m" \
       "🔴 --check prints a rules-in-window row" row

# The residue is printed but not counted -- exactly the state G-12 was measured in, where every
# verb printed something and rc was 0.
# [Co-developed with claude code -- Adam]
# The finding goes into an array nothing reads, so the file still parses. The replacement was
# `: (`, a syntax error: sourcing stopped there and dropped every function defined below it,
# so the case only went red while cmd_status happened to call none of them.
m=$(mutant m19 "$NDT" \
    '           STATUS_RESIDUE_PROBLEMS+=("rules-in-window:' \
    '           M19_PRINTED_NOT_COUNTED+=("rules-in-window:')
report "M19: --check prints residue and still exits 0" "$m" \
       "🔴 and --check exits 1 (it exited 0 over this on 09-05)" row

# (widening) --check is red on every "could not check", a question alone included: red on any
# machine where an app once ran and its pidfile is gone. [Co-developed with claude code -- Adam]
# Since 2026-12-07 a rule that could not be dated IS a problem (M20b-M20d); a question alone is not.
m=$(mutant m20 "$NDT" \
    '           printf '\''  %-14s %s\n'\'' "" "the locks WERE checked: $RESIDUE_LOCKS held.  details:  ndt apps orphans" ;;' \
    '           STATUS_RESIDUE_PROBLEMS+=("the rules-in-window could not be checked") ;;')
report "M20 (widening): --check goes red on 'could not check'" "$m" \
       "  9.2 OVS, a LOST window: rc 0, as before" row

# [Co-developed with claude code -- Adam]
# The decision of 2026-12-07 undone: a rule that could not be dated is not a problem, so --check
# answers rc 0 over a rule that may be an app's.
m=$(mutant m20b "$NDT" \
    '    (( RESIDUE_UNDATABLE > 0 )) &&
        STATUS_RESIDUE_PROBLEMS+=("rules-in-window: $RESIDUE_UNDATABLE rule(s) could not be dated' \
    '    (( 0 )) &&
        STATUS_RESIDUE_PROBLEMS+=("rules-in-window: $RESIDUE_UNDATABLE rule(s) could not be dated')
report "M20b: a rule that could not be dated is not a problem" "$m" \
       "🔴 a P4 rule that could not be dated is a problem: rc 1" row

# Only P4's undatable rules are a problem: an OVS row with no usable duration reads rc 0 again.
m=$(mutant m20c "$NDT" \
    '    (( RESIDUE_UNDATABLE > 0 )) &&
        STATUS_RESIDUE_PROBLEMS+=("rules-in-window: $RESIDUE_UNDATABLE rule(s) could not be dated' \
    '    [[ "$RESIDUE_PLANE" == p4 ]] && (( RESIDUE_UNDATABLE > 0 )) &&
        STATUS_RESIDUE_PROBLEMS+=("rules-in-window: $RESIDUE_UNDATABLE rule(s) could not be dated')
report "M20c: only a P4 rule that could not be dated is a problem" "$m" \
       "🔴 9.10 OVS, a rule with no duration_sec: rc 1, a problem as on P4" row

# (widening) The same problem raised for a question alone, with no undatable rule behind it.
m=$(mutant m20d "$NDT" \
    '    (( RESIDUE_UNDATABLE > 0 )) &&
        STATUS_RESIDUE_PROBLEMS+=("rules-in-window: $RESIDUE_UNDATABLE rule(s) could not be dated' \
    '    (( RESIDUE_UNDATABLE > 0 || RESIDUE_BLIND > 0 )) &&
        STATUS_RESIDUE_PROBLEMS+=("rules-in-window: $RESIDUE_UNDATABLE rule(s) could not be dated')
report "M20d (widening): the undated problem fires on a question alone" "$m" \
       "🔴 9.2 OVS, a LOST window: a question alone is not a problem" row

# (widening) The scan moves into plain `ndt status`: a flow-table GET and three acquire POSTs on
# a page sessions read dozens of times an hour, and three lock probes each one of which is a
# write to the kernel.
m=$(mutant m21 "$NDT" \
    '    if [[ -n "$check" ]]; then
        status_residue_row' \
    '    if true; then
        status_residue_row')
report "M21 (widening): plain 'ndt status' pays for the scan" "$m" \
       "🔴 and the flow table is not fetched at all" row

# --- W16-3: the plane with no clock ------------------------------------------------------------
#
# 🔴 Measured 2026-09-07 (DECISIONS 09-07 01:0x). Every P4 flow entry answers duration 0/0.
# Read as an age that is "installed just now", which places the WHOLE TABLE inside every window.

# [Co-developed with claude code -- Adam]
# Since the proxy's rule clock: on P4 duration_sec counts from a rule's FIRST write, and the
# report must not read it as an age at all. Here the P4 plane goes through the duration-based
# selector again, and every route an app rewrote in place falls out of its window.
m=$(mutant m22 "$NDT" \
    '    if plane == "p4":
        blind, rule_lines = p4_rule_lines(entries, p4win, p4ctx,' \
    '    if False:
        blind, rule_lines = p4_rule_lines(entries, p4win, p4ctx,')
report "M22: on P4 duration_sec is read as an age again" "$m" \
       "🔴 a route rewritten in place inside the window is listed"

# Only the data-driven half: a table that says 0/0 through a path that never named the plane.
m=$(mutant m23 "$NDT" \
    '    dur, nsec = f.get("duration_sec"), f.get("duration_nsec")' \
    '    return False
    dur, nsec = f.get("duration_sec"), f.get("duration_nsec")')
report "M23: 0/0 is believed when the plane is not named" "$m" \
       "test_duration_zero_and_nsec_zero_is_unknown_not_zero_seconds_ago" py

# (widening) duration_nsec is ignored, so a genuine sub-second install becomes UNKNOWN too and
# every OVS table with one fresh rule in it is reported as unwindowable.
m=$(mutant m24 "$NDT" \
    '    return not (isinstance(nsec, int) and not isinstance(nsec, bool) and nsec > 0)' \
    '    return True')
report "M24 (widening): a real just-installed rule is called undatable" "$m" \
       "test_a_genuinely_sub_second_rule_is_still_dated" py

# The plane is read but never handed over -- the "the fix is in the file and nothing calls it"
# shape. Every python case stays green; only the shipped tool is blind.
m=$(mutant m25 "$NDT" \
    '        done < <(printf '\''%s'\'' "$entries" | residue_rule_lines "$started" "$now" "$plane" "$wend" "$p4w" "$p4ctx")' \
    '        done < <(printf '\''%s'\'' "$entries" | residue_rule_lines "$started" "$now")')
report "M25: the plane never reaches the selector" "$m" \
       "🔴 but with age UNKNOWN, not an age"

# The blindness is not announced: the reader sees a list of UNKNOWN rules and no reason.
m=$(mutant m26 "$NDT" \
    '    print("CANNOTWINDOW " + blind)' \
    '    pass')
report "M26: the table's blindness is never announced" "$m" \
       "🔴 no rule clock: it says the table cannot be windowed"

# --- H2: what of the STACK is up (measured 2026-09-11) -----------------------------------------

# M20 restores H2: `apps orphans` says nothing about the kernel, the fabric or the proxy, so a
# reader of its report calls a half-up stack clean -- which is what happened three times on
# 09-11 (a kernel serving a graph of a fabric that was gone; a fabric with no kernel).
m=$(mutant m27 "$NDT" \
    '            say "stack"
            stack_report' \
    '            :')
report "M27: 'apps orphans' says nothing about the stack (H2)" "$m" \
       "🔴 the stack line is printed"

# M21: the halves are read and never compared, so the line is facts with no verdict word -- and
# the reader that parses `verdict=` gets nothing.
m=$(mutant m28 "$NDT" \
    '    if [[ "$kernel" == up && "$dp" == none ]]; then verdict=HALF' \
    '    if false; then verdict=HALF')
report "M28: a control plane with no data plane is not HALF" "$m" \
       "🔴 and the verdict word a reader can parse"

# M22: the other half of the disagreement -- a fabric with no kernel.
m=$(mutant m29 "$NDT" \
    '    elif [[ "$kernel" == down && "$dp" != none ]]; then verdict=HALF' \
    '    elif false; then verdict=HALF')
report "M29: a data plane with no kernel is not HALF" "$m" \
       "🔴 a fabric with no kernel is HALF too"

# M23 (widening): everything that is up is HALF. Every cell above passes; the CONTROL is what
# catches it, and without that control this line would make every mid-round check a failure.
m=$(mutant m30 "$NDT" \
    '    elif [[ "$kernel" == up ]]; then verdict=whole-up' \
    '    elif [[ "$kernel" == up ]]; then verdict=HALF')
report "M30 (widening): a healthy fabric is called HALF" "$m" \
       "🔴 a healthy P4 fabric is whole-up, not HALF"

# --- G-55: an EMPTY table and a window that excluded everything are two readings ---------------
#
# [Co-developed with claude code -- Adam]
# Until 2026-09-12 both printed `no flow entry arrived during that window` and
# nothing else -- two byte-identical reports over a plane with sixty rules on it and a plane with
# none (measured 2026-09-12 15:00:47). The four mutations below are the two directions that sentence
# can fail in, plus the counter it rests on: never said, always said, a counter that reads 0 for
# every table, and a counter that answers 0 rather than UNREADABLE to a table it could not parse
# -- the last of which would put the sentence on a report where the truth is "I could not look".

m=$(mutant m31 "$NDT" \
    '        if [[ "$RESIDUE_TABLE_ROWS" == 0 ]]; then' \
    '        if false; then')
report "M31: an empty flow table is never named as empty" "$m" \
       "🔴 an empty table is named as empty"

# (widening) Said on every report. Every cell that requires the sentence passes; the report then
# carries a sentence that is false of most of the runs it appears in, and the CONTROL is what
# catches it.
m=$(mutant m32 "$NDT" \
    '        if [[ "$RESIDUE_TABLE_ROWS" == 0 ]]; then' \
    '        if true; then')
report "M32 (widening): every table is called empty" "$m" \
       "🔴 but a table WITH rules is not called empty"

m=$(mutant m33 "$NDT" \
    '            n += len(rows or [])' \
    '            n += 0')
# 🔴 The check's name carries its own two leading spaces (it is a continuation line in the
# suite's output), and `report` greps for `FAILED   <name>`. Without them this gate reported
# M33 SURVIVED in its first run while the named check had gone red -- the matcher missed, not
# the mutation (seen in the gate's run of 2026-09-12).
report "M33: the row counter counts nothing, so every table reads 0" "$m" \
       "  a table with one row is 1"

# 🔴 The fail-closed side of the counter. `0` and "I could not read it" are different answers and
# only one of them may produce the sentence: a table this tool cannot parse is already reported
# as `was not valid JSON`, and adding "and it was empty" to that would be a check that could not
# look wearing the face of one that looked.
m=$(mutant m34 "$NDT" \
    'except Exception:
    print("UNREADABLE"); sys.exit(0)
print(n)' \
    'except Exception:
    print(0); sys.exit(0)
print(n)')
report "M34: a table that will not parse is counted as 0 rows" "$m" \
       "🔴 and a table that will not parse is UNREADABLE, never 0"

m=$(mutant m35 "$NDT" \
    '    if (( RESIDUE_EMPTY_TABLE > 0 )); then' \
    '    if false; then')
report "M35: 'ndt status --check' stops saying the table was empty" "$m" \
       "🔴 --check's row says the table was empty too"

# --- a rule that could not be dated is counted once, not once per window -------------------
# [Co-developed with claude code -- Adam]
# On P4 every window lists the whole table as undatable, so a count added up per window prints
# the table's size times the number of apps that had run.
m=$(mutant m36 "$NDT" \
    '            RESIDUE_UNDATABLE=${#undated_seen[@]}' \
    '            RESIDUE_UNDATABLE=$(( RESIDUE_UNDATABLE + n_unk ))')
report "M36: undatable rules are counted once per window again" "$m" \
       "🔴 two windows over the same 5 rows: the tally says 5, not 10"

# (narrowing) Rows that print identically in one reading collapse into one rule.
m=$(mutant m37 "$NDT" \
    '                w_undated+=("${w_occ[$line]} $line") ;;' \
    '                w_undated+=("$line") ;;')
report "M37: identical rows of one table are counted as one" "$m" \
       "  one window over two identical rows and one other: 3"

# Only the last window's rules are counted, which agrees with the union whenever every window
# lists the same rows.
m=$(mutant m38 "$NDT" \
    '        n_rules=0; n_unk=0; w_undated=(); w_occ=()' \
    '        n_rules=0; n_unk=0; w_undated=(); w_occ=(); undated_seen=()')
report "M38: only the last window's undatable rules are counted" "$m" \
       "🔴 windows listing {A,B} and {B,C} count 3, not 4"

m=$(mutant m39 "$NDT" \
    '            RESIDUE_UNDATABLE=${#undated_seen[@]}' \
    '            RESIDUE_UNDATABLE=$(( RESIDUE_UNDATABLE + n_unk ))')
report "M39: --check's row counts undatable rules once per window" "$m" \
       "🔴 two windows over the same 2 rows: still 2 (OVS)" row

# --- a dated rule is counted once, not once per window that covers it ----------------------
# [Co-developed with claude code -- Adam]
# Two apps whose windows overlap list the same dated rule under both, so a count added up per
# window prints twice as many rules as the table holds.
m=$(mutant m40 "$NDT" \
    '            RESIDUE_RULES=${#dated_seen[@]}' \
    '            RESIDUE_RULES=$(( RESIDUE_RULES + n_rules - n_unk ))')
report "M40: dated rules are counted once per window again" "$m" \
       "🔴 two windows over one dated rule: the tally says 1, not 2"

# (narrowing) Dated rows that print identically in one reading collapse into one rule.
m=$(mutant m41 "$NDT" \
    '                w_dated+=("${w_occ[$line]} $line") ;;' \
    '                w_dated+=("$line") ;;')
report "M41: identical dated rows of one table are counted as one" "$m" \
       "  two windows over two identical dated rows and one other: 3"

# Only the last window's dated rules are counted, which agrees with the union whenever every
# window lists the same rows.
m=$(mutant m42 "$NDT" \
    '        w_dated=()' \
    '        w_dated=(); dated_seen=()')
report "M42: only the last window's dated rules are counted" "$m" \
       "🔴 windows listing dated {A,B} and {B,C} count 3, not 4"

m=$(mutant m43 "$NDT" \
    '            RESIDUE_RULES=${#dated_seen[@]}' \
    '            RESIDUE_RULES=$(( RESIDUE_RULES + n_rules - n_unk ))')
report "M43: --check's row counts dated rules once per window" "$m" \
       "🔴 two windows over the same dated rule: still 1" row

# --- a flow table that could not be read is one question per report, said once ------------
# [Co-developed with claude code -- Adam]
# It used to be counted once per app window: 0 with no window (rc 0, and --check said `none ...
# (asked, not assumed)`), 2 with two. Valid JSON of the wrong shape got past the parse and printed
# a traceback over a window that then read as empty.
m=$(mutant m44 "$NDT" \
    '            warn "      the flow table could not be read (see above) -- no rule is checked against this window"
            continue' \
    '            warn "      the flow table could not be read (see above) -- no rule is checked against this window"
            RESIDUE_BLIND=$(( RESIDUE_BLIND + 1 ))
            continue')
report "M44: an unreadable table is counted once per window again" "$m" \
       "🔴 an unreadable table under two windows: 1 question, not 2"

m=$(mutant m45 "$NDT" \
    '            RESIDUE_BLIND=$(( RESIDUE_BLIND + 1 ))
            table_unread=1
        fi' \
    '            table_unread=1
        fi')
report "M45: an unreadable table with no window is not counted" "$m" \
       "🔴 an unreadable table with no app window still counts 1 question"

# Only a parse error is unreadable to the per-window reader; JSON of another shape fails in the
# walk, outside the except, as it did before.
m=$(mutant m46 "$NDT" \
    'except Exception:
    print("UNREADABLE"); sys.exit(0)
if blind:' \
    'except json.JSONDecodeError:
    print("UNREADABLE"); sys.exit(0)
if blind:')
report "M46: wrong-shape JSON is not unreadable in the per-window reader" "$m" \
       "🔴 residue_rule_lines: [1] is UNREADABLE, as flow_table_rows says"

m=$(mutant m47 "$NDT" \
    '            warn "the flow table on :8000 was not valid JSON, or not in a flow table'\''s shape -- rules NOT checked (not '\''none found'\'')."' \
    '            :')
report "M47: the unreadable table is not said at the top" "$m" \
       "🔴 the unreadable table is said once, at the top"

# (widening) flow_table_rows reads a table whose rows are not objects, so the two readers
# disagree about what "unreadable" is.
m=$(mutant m48 "$NDT" \
    '            if not all(isinstance(f, dict) for f in rows or []):' \
    '            if False:')
report "M48: flow_table_rows reads rows that are not objects" "$m" \
       "🔴 flow_table_rows: a row that is not an object is UNREADABLE"

m=$(mutant m49 "$NDT" \
    '            warn "      the flow table could not be read (see above) -- no rule is checked against this window"
            continue' \
    '            warn "      the flow table could not be read (see above) -- no rule is checked against this window"
            RESIDUE_BLIND=$(( RESIDUE_BLIND + 1 ))
            continue')
report "M49: --check's row counts an unreadable table once per window" "$m" \
       "🔴 two windows over an unreadable table: the row says 1 question, once per report" row

m=$(mutant m50 "$NDT" \
    '            RESIDUE_BLIND=$(( RESIDUE_BLIND + 1 ))
            table_unread=1
        fi' \
    '            table_unread=1
        fi')
report "M50: --check's row reads an unread table with no window as 'none'" "$m" \
       "🔴 a table that is not JSON, 0 window(s): never 'asked, not assumed'" row

# --- the per-window bookkeeping the two counts rest on ---------------------------------------
# [Co-developed with claude code -- Adam]
# A rule is its line numbered among identical lines of the same window. Without the reset, the
# second window numbers its identical rows after the first window's, so one rule becomes two.
m=$(mutant m51 "$NDT" \
    '        n_rules=0; n_unk=0; w_undated=(); w_occ=()' \
    '        n_rules=0; n_unk=0; w_undated=()')
report "M51: identical rows keep their numbers across windows" "$m" \
       "  and two windows over the same three rows: still 3"

# Only the first window that lists a dated rule is counted.
m=$(mutant m52 "$NDT" \
    '            for line in ${w_dated[@]+"${w_dated[@]}"}; do dated_seen[$line]=1; done' \
    '            (( ${#dated_seen[@]} )) || for line in ${w_dated[@]+"${w_dated[@]}"}; do dated_seen[$line]=1; done')
report "M52: dated rules are counted from the first window only" "$m" \
       "🔴 windows listing dated {A,B} and {B,C} count 3, not 4"

# Only the first window that lists an undatable rule is counted.
m=$(mutant m53 "$NDT" \
    '            for line in ${w_undated[@]+"${w_undated[@]}"}; do undated_seen[$line]=1; done' \
    '            (( ${#undated_seen[@]} )) || for line in ${w_undated[@]+"${w_undated[@]}"}; do undated_seen[$line]=1; done')
report "M53: undatable rules are counted from the first window only" "$m" \
       "🔴 windows listing {A,B} and {B,C} count 3, not 4"

# A window under a table already called unreadable asks the per-window reader anyway, and the
# fallback counts the same table again.
m=$(mutant m54 "$NDT" \
    '            warn "      the flow table could not be read (see above) -- no rule is checked against this window"
            continue' \
    '            warn "      the flow table could not be read (see above) -- no rule is checked against this window"')
report "M54: the fallback counts a table already counted as unread" "$m" \
       "🔴 a reader that answers UNREADABLE over a read table, two windows: 1 question"

# The top says the table is unreadable but does not mark it, so the first window asks the
# per-window reader about it and prints the unreadable line instead of the short one.
m=$(mutant m55 "$NDT" \
    '            RESIDUE_BLIND=$(( RESIDUE_BLIND + 1 ))
            table_unread=1
        fi' \
    '            RESIDUE_BLIND=$(( RESIDUE_BLIND + 1 ))
        fi')
report "M55: the top branch does not mark the table unread" "$m" \
       "  each window says it was not checked, without counting it"

# --- the NOT CHECKED row says what ndt cannot do on P4 and the state of the locks only when true ---
# [Co-developed with claude code -- Adam]
# The row gave the P4 explanation and said "the locks WERE checked" under every NOT CHECKED. It now
# prints the P4 explanation only on P4, and says how many lock probes got no answer.
m=$(mutant m56 "$NDT" \
    '           if [[ "$RESIDUE_PLANE" == p4 ]] && (( RESIDUE_UNDATABLE > 0 )); then' \
    '           if [[ "$RESIDUE_PLANE" != p4 ]] && (( RESIDUE_UNDATABLE > 0 )); then')
report "M56: the row prints the P4 lines on every plane but P4" "$m" \
       "🔴 9.10 OVS, a rule with no duration_sec: the P4 lines are not printed" row

# The plane test is gone: the P4 explanation is printed on every plane.
m=$(mutant m57 "$NDT" \
    '           if [[ "$RESIDUE_PLANE" == p4 ]] && (( RESIDUE_UNDATABLE > 0 )); then' \
    '           if true; then')
report "M57: the row prints the P4 lines on every plane" "$m" \
       "🔴 9.1 OVS, unreadable table: the P4 lines are not printed" row

# The plane is read and never recorded, so P4 gets the line meant for the other planes.
m=$(mutant m58 "$NDT" \
    '    RESIDUE_PLANE="$plane"' \
    '    :')
report "M58: the plane the report read is never recorded" "$m" \
       "🔴 9.3 P4: the first P4 line" row

# A lock probe with no answer is counted as blind but not as unread, so the row says the locks
# were checked when none answered.
m=$(mutant m59 "$NDT" \
    '                      RESIDUE_LOCKS_UNREAD=$(( RESIDUE_LOCKS_UNREAD + 1 ))' \
    '                      :')
report "M59: an unanswered lock probe is never counted as unread" "$m" \
       "🔴 9.4 OVS, locks unanswered: 3 of 3 NOT checked" row

# The kernel port closes between the row's check and the report's own: no lock was probed, and
# the row must not say the locks were checked.
m=$(mutant m60 "$NDT" \
    'RESIDUE_LOCKS_UNREAD=3' \
    ':')
report "M60: a report that returned before any lock probe says none was unread" "$m" \
       "🔴 9.7 closed mid-report: 3 of 3 NOT checked" row

# The guard is gone: a row with unanswered lock probes prints both lock lines.
m=$(mutant m61 "$NDT" \
    '(( RESIDUE_LOCKS_UNREAD == 0 )) &&
           printf' \
    'printf')
report "M61: the row says the locks were checked even when some were not" "$m" \
       "🔴 9.4 OVS, locks unanswered: never 'WERE checked'" row

# The P4 lines are printed whenever the plane is P4, also when no rule could not be dated and the report was
# blind for another reason.
m=$(mutant m62 "$NDT" \
    ' && (( RESIDUE_UNDATABLE > 0 )); then' \
    '; then')
report "M62: the row prints the P4 lines when no rule could not be dated" "$m" \
       "🔴 9.8 P4, unreadable table: the P4 lines are not printed" row

# [Co-developed with claude code -- Adam]
# A pid that was gone when its owner was asked is claimed again, so the report says an app is
# running whose start time could not be read, and 'apps orphans' exits 5. Both questions asked
# after the owner go: either one alone answers for a scanned pid that no longer exists.
m=$(mutant m63 "$NDT" \
    '    proc_running "$pid" || return 1
    [[ "$by" != argv ]] || pid_is_app "$pid" "$name" || return 1' \
    '    :')
report "M63: an app that ended during the scan is reported as running" "$m" \
       "🔴 a te that ended during the scan is not reported as running"

# (widening) A live app nobody can look inside is dropped from the scan, so the report that should
# say its start time could not be read says there is no live process.
m=$(mutant m64 "$NDT" \
    '    if (( rc == 2 )); then
        # Counted, and the reason travels with it: this is the branch where a check could not' \
    '    if (( rc == 2 )); then
        return 1
        # Counted, and the reason travels with it: this is the branch where a check could not')
report "M64 (widening): a live app nobody can look inside is dropped" "$m" \
       "🔴 control: a live te that cannot be looked inside or dated is reported as running"

# --- the red row says, below its two lines, what it could not read ----------------------------------
# [Co-developed with claude code -- Adam]
# The red row (a dated rule or a held lock) adds up to three lines, each only when true: what could
# not be dated or answered, a flow table that was not read, and how many lock probes got no answer.
# Not mutated: the line that marks the table unread when the report returned before asking. That
# report is never red, so no cell can see it.

# The lock line is never printed.
m=$(mutant n1 "$NDT" \
    '(( RESIDUE_LOCKS_UNREAD > 0 )) && printf' \
    'false && printf')
report "N1: the red row never says how many locks could not be checked" "$m" \
       "🔴 9.15 OVS, one held, one unanswered: 1 of 3 NOT checked" row

# (widening) The lock line is printed whenever the row is red, with 0 of 3.
m=$(mutant n2 "$NDT" \
    '(( RESIDUE_LOCKS_UNREAD > 0 )) && printf' \
    'true && printf')
report "N2 (widening): the red row says locks could not be checked when all answered" "$m" \
       "🔴 9.12 P4, one lock held: the row does not print 'could NOT be checked'" row

# The line about what could not be dated or answered is never printed.
m=$(mutant n3 "$NDT" \
    '(( RESIDUE_UNDATABLE > 0 || RESIDUE_BLIND > 0 )) && printf' \
    'false && printf')
report "N3: the red row never says what it could not date or answer" "$m" \
       "🔴 9.13 P4: the red row says what it could not date" row

# (widening) The same line is printed whenever the row is red, with 0 and 0.
m=$(mutant n4 "$NDT" \
    '(( RESIDUE_UNDATABLE > 0 || RESIDUE_BLIND > 0 )) && printf' \
    'true && printf')
report "N4 (widening): the red row says something was not checked when nothing was missed" "$m" \
       "🔴 9.12 P4, one lock held: the row does not print 'also NOT CHECKED'" row

# The question count leaves out the lock probes that got no answer, which the yellow row and the
# tally of `ndt apps orphans` count.
m=$(mutant n5 "$NDT" \
    'also NOT CHECKED: $RESIDUE_UNDATABLE rule(s) could not be dated, $RESIDUE_BLIND question(s)' \
    'also NOT CHECKED: $RESIDUE_UNDATABLE rule(s) could not be dated, $(( RESIDUE_BLIND - RESIDUE_LOCKS_UNREAD )) question(s)')
report "N5: the red row's question count leaves out the lock probes" "$m" \
       "🔴 9.14 OVS, a rule found, locks unanswered: 3 questions" row

# The unread-table line is never printed.
m=$(mutant n6 "$NDT" \
    '(( RESIDUE_TABLE_UNREAD > 0 )) && printf' \
    'false && printf')
report "N6: the red row never says the flow table was not read" "$m" \
       "🔴 9.16 OVS, not JSON, a lock held: the table was not read" row

# (widening) The unread-table line is printed whenever the row is red.
m=$(mutant n7 "$NDT" \
    '(( RESIDUE_TABLE_UNREAD > 0 )) && printf' \
    'true && printf')
report "N7 (widening): the red row says the flow table was not read over a table it read" "$m" \
       "🔴 9.14 OVS, a rule found, locks unanswered: the table was read" row

# The fact the unread-table line rests on is never recorded.
m=$(mutant n8 "$NDT" \
    '[[ -z "$entries" || -n "$table_unread" ]] && RESIDUE_TABLE_UNREAD=1' \
    ':')
report "N8: a table that was not read is never recorded as unread" "$m" \
       "🔴 9.16 OVS, not JSON, a lock held: the table was not read" row

# Only a table that came but was not a flow table is recorded: no table at all is not.
m=$(mutant n9 "$NDT" \
    '[[ -z "$entries" || -n "$table_unread" ]] && RESIDUE_TABLE_UNREAD=1' \
    '[[ -n "$table_unread" ]] && RESIDUE_TABLE_UNREAD=1')
report "N9: a kernel that gave no table is not recorded as unread" "$m" \
       "🔴 9.16 OVS, no table, a lock held: the table was not read" row

# Only a missing table is recorded: a table that was not a flow table is not.
m=$(mutant n10 "$NDT" \
    '[[ -z "$entries" || -n "$table_unread" ]] && RESIDUE_TABLE_UNREAD=1' \
    '[[ -z "$entries" ]] && RESIDUE_TABLE_UNREAD=1')
report "N10: a table that is not a flow table is not recorded as unread" "$m" \
       "🔴 9.16 OVS, not JSON, a lock held: the table was not read" row

# --- P4: rules dated from the proxy's rule clock ------------------------------------------------
# [Co-developed with claude code -- Adam]
# Each mutation drops one cause, one rule or one order of p4_rule_lines and the report around it,
# or widens the report the other way, and must turn its named case red. P = the pure rules
# (python), S = the report, W = an app's start read clock first and then etimes, minus 1 s, at each
# of the three places it is read, C = the clock record a stop writes (the window-record suite).
# rule 2: no answer is not its own cause
m=$(mutant p1 "$NDT" \
    '    if code in ("", "-", "000"):' \
    '    if False:')
report 'P1: rule 2: no answer is not its own cause' "$m" \
       'test_rule2_no_answer' py

# rule 2: only a 503 is no rule clock
m=$(mutant p2 "$NDT" \
    '    if code != "200":' \
    '    if code == "503":')
report 'P2: rule 2: only a 503 is no rule clock' "$m" \
       'test_rule2_http_500_with_a_body_that_looks_whole' py

# rule 2: a body that is not JSON is read as empty
m=$(mutant p3 "$NDT" \
    '    except ValueError:
        return None, None, "the proxy'\''s rule clock did not answer JSON"' \
    '    except ValueError:
        body = {}')
report 'P3: rule 2: a body that is not JSON is read as empty' "$m" \
       'test_rule2_not_json' py

# rule 2: JSON that is not an object is walked
m=$(mutant p4 "$NDT" \
    '    if not isinstance(body, dict):' \
    '    if False:')
report 'P4: rule 2: JSON that is not an object is walked' "$m" \
       'test_rule2_json_that_is_not_an_object' py

# rule 2: any version is read
m=$(mutant p5 "$NDT" \
    '    if not (_p4_int(body.get("v")) and body.get("v") == 1):' \
    '    if False:')
report 'P5: rule 2: any version is read' "$m" \
       'test_rule2_version_other_than_1' py

# rule 2: the body is not checked before it is used
m=$(mutant p6 "$NDT" \
    '        switches = p4_walk_clock(body)' \
    '        switches = {_p4_dpid(k): s for k, s in body["switches"].items()}')
report 'P6: rule 2: the body is not checked before it is used' "$m" \
       'test_rule2_a_body_ndt_cannot_walk' py

# rule 3: ndt's unreadable boot id is not its own cause
m=$(mutant p7 "$NDT" \
    '    if not boot or boot == "-":' \
    '    if False:')
report 'P7: rule 3: ndt'\''s unreadable boot id is not its own cause' "$m" \
       'test_rule3_ndt_boot_id_unreadable' py

# rule 3: the proxy's null boot id is not its own cause
m=$(mutant p8 "$NDT" \
    '    if not isinstance(host, str) or not host:' \
    '    if False:')
report 'P8: rule 3: the proxy'\''s null boot id is not its own cause' "$m" \
       'test_rule3_proxy_host_boot_id_null' py

# rule 3: another boot's times are compared
m=$(mutant p9 "$NDT" \
    '    if host != boot:' \
    '    if False:')
report 'P9: rule 3: another boot'\''s times are compared' "$m" \
       'test_rule3_proxy_host_boot_id_differs' py

# rule 3: ndt's unreadable clock is not its own cause
m=$(mutant p10 "$NDT" \
    '    if m0 is None or m1 is None:' \
    '    if False:')
report 'P10: rule 3: ndt'\''s unreadable clock is not its own cause' "$m" \
       'test_rule3_ndt_clock_unreadable' py

# rule 3: a proxy clock behind ndt's is accepted
m=$(mutant p11 "$NDT" \
    '    if not (m0 - 1 <= mono <= m1 + 1):' \
    '    if not (mono <= m1 + 1):')
report 'P11: rule 3: a proxy clock behind ndt'\''s is accepted' "$m" \
       'test_rule3_proxy_clock_before_ndt_read_it' py

# rule 3: a proxy clock ahead of ndt's is accepted
m=$(mutant p12 "$NDT" \
    '    if not (m0 - 1 <= mono <= m1 + 1):' \
    '    if not (m0 - 1 <= mono):')
report 'P12: rule 3: a proxy clock ahead of ndt'\''s is accepted' "$m" \
       'test_rule3_proxy_clock_after_ndt_read_it' py

# rule 4: a switch absent from the rule clock is answered
m=$(mutant p13 "$NDT" \
    '            out[d] = "is absent from the proxy'\''s rule clock"' \
    '            continue')
report 'P13: rule 4: a switch absent from the rule clock is answered' "$m" \
       'test_rule4_absent_from_the_rule_clock' py

# rule 4: a switch the proxy could not read is answered
m=$(mutant p14 "$NDT" \
    '        elif s["read_ok"] is not True:' \
    '        elif False:')
report 'P14: rule 4: a switch the proxy could not read is answered' "$m" \
       'test_rule4_switch_busy' py

# rule 4: a package pipeline is answered
m=$(mutant p15 "$NDT" \
    '        elif s["pipeline_ndtwin"] is not True:' \
    '        elif False:')
report 'P15: rule 4: a package pipeline is answered' "$m" \
       'test_rule4_pipeline_not_ndtwin' py

# rule 4: an incomplete record is answered
m=$(mutant p16 "$NDT" \
    '        elif s["complete"] is not True:' \
    '        elif False:')
report 'P16: rule 4: an incomplete record is answered' "$m" \
       'test_rule4_record_incomplete' py

# rule 4: entries the proxy cannot show are ignored
m=$(mutant p17 "$NDT" \
    '        elif s["unrendered_entries"] > 0:' \
    '        elif False:')
report 'P17: rule 4: entries the proxy cannot show are ignored' "$m" \
       'test_rule4_unrendered_entries' py

# rule 4: replayed entries are ignored
m=$(mutant p18 "$NDT" \
    '        elif (s["replay_restored"] or 0) > 0:' \
    '        elif False:')
report 'P18: rule 4: replayed entries are ignored' "$m" \
       'test_rule4_replay_restored' py

# rule 4: a switch only the rule clock has is skipped
m=$(mutant p19 "$NDT" \
    '    for d in sorted(switches):
        if d in unanswered:' \
    '    for d in sorted(d for d in switches if d in krows):
        if d in unanswered:')
report 'P19: rule 4: a switch only the rule clock has is skipped' "$m" \
       'test_rule4_a_switch_only_the_rule_clock_has_is_evaluated' py

# rule 6: another boot's window is compared by number
m=$(mutant p20 "$NDT" \
    '    if win["boot"] != boot:                                        # 6: never compared' \
    '    if False:')
report 'P20: rule 6: another boot'\''s window is compared by number' "$m" \
       'test_rule6_other_boot_is_never_compared' py

# 7a: the twin's own routes are listed
m=$(mutant p21 "$NDT" \
    '    if writer == "control_plane":                                  # 7a: the twin'\''s own route' \
    '    if False:')
report 'P21: 7a: the twin'\''s own routes are listed' "$m" \
       'test_7a_control_plane_is_never_listed' py

# 7b: an entry with no stamp is excluded
m=$(mutant p22 "$NDT" \
    '        return ("unknown", "the proxy holds no write time for this entry")' \
    '        return None')
report 'P22: 7b: an entry with no stamp is excluded' "$m" \
       'test_7b_no_stamp_is_unknown' py

# 7b: an unknown outcome is read as an api write
m=$(mutant p23 "$NDT" \
    '    if writer is None:
        return ("unknown", "the outcome of the last write to this entry is unknown")' \
    '    if writer is None:
        writer = "api"')
report 'P23: 7b: an unknown outcome is read as an api write' "$m" \
       'test_7b_writer_null_is_unknown' py

# 7b: a package's write is read as an api write
m=$(mutant p24 "$NDT" \
    '    if writer == "package":
        return ("unknown", "written by an app package, whose writes ndt does not date")' \
    '    if writer == "package":
        writer = "api"')
report 'P24: 7b: a package'\''s write is read as an api write' "$m" \
       'test_7b_package_is_unknown' py

# 7c: a rewritten entry falls through to its first write
m=$(mutant p25 "$NDT" \
    '    if content is not None:                                        # 7c: never at first_at' \
    '    if content is not None and False:')
report 'P25: 7c: a rewritten entry falls through to its first write' "$m" \
       'test_7c_never_dated_at_first_at' py

# 7c: a rewritten entry is also listed under its first writer's window
m=$(mutant p26 "$NDT" \
    '            return ("unknown", P4_TAIL_WHY)
        return None
    if s <= first <= e:' \
    '            return ("unknown", P4_TAIL_WHY)
        return ("unknown", "x") if s <= first <= e else None
    if s <= first <= e:')
report 'P26: 7c: a rewritten entry is also listed under its first writer'\''s window' "$m" \
       'test_7c_not_under_the_first_writers_window' py

# 7d: a write inside the window is not dated
m=$(mutant p27 "$NDT" \
    '    if s <= first <= e:                                            # 7d' \
    '    if False:')
report 'P27: 7d: a write inside the window is not dated' "$m" \
       'test_7d_a_write_inside_the_window_is_dated' py

# 7e: a rewrite after a pending tail is excluded
m=$(mutant p28 "$NDT" \
    '        if content > e and not closed:                             # 7e' \
    '        if False:')
report 'P28: 7e: a rewrite after a pending tail is excluded' "$m" \
       'test_7e_a_rewrite_after_a_pending_tail_is_unknown' py

# 7e: a write after a pending tail is excluded
m=$(mutant p29 "$NDT" \
    '    if first > e and not closed:                                   # 7e' \
    '    if False:')
report 'P29: 7e: a write after a pending tail is excluded' "$m" \
       'test_7e_a_write_after_a_pending_tail_is_unknown' py

# a closed tail is not honoured
m=$(mutant p30 "$NDT" \
    '"closed": w[3] == "closed"' \
    '"closed": False')
report 'P30: a closed tail is not honoured' "$m" \
       'test_7e_a_closed_tail_excludes_a_later_rewrite' py

# rule 8: the table is not part of a rule's identity
m=$(mutant p31 "$NDT" \
    '    return _p4_key("entry", d, en["table"], en.get("priority"), en["match"])' \
    '    return _p4_key("entry", d, en.get("priority"), en["match"])')
report 'P31: rule 8: the table is not part of a rule'\''s identity' "$m" \
       'test_rule8_equal_shown_in_different_tables_are_two_rules' py

# rule 9: a kernel row the proxy did not read is not printed
m=$(mutant p32 "$NDT" \
    '                if (f.get("priority"), json.dumps(f.get("match", {}), sort_keys=True)) not in shown:' \
    '                if False:')
report 'P32: rule 9: a kernel row the proxy did not read is not printed' "$m" \
       'test_rule9_a_kernel_row_the_proxy_did_not_read_is_a_note' py

# rule 9: the kernel's staleness marker is not printed
m=$(mutant p33 "$NDT" \
    '        elif sw.get("stale_since") is not None:' \
    '        elif False:')
report 'P33: rule 9: the kernel'\''s staleness marker is not printed' "$m" \
       'test_rule9_the_kernels_staleness_markers_are_printed' py

# rule 9 (widening): a printed note is counted as a question
m=$(mutant s1 "$NDT" \
    '                    NOTE\ *)     info "  P4: ${line#NOTE }" ;;' \
    '                    NOTE\ *)     info "  P4: ${line#NOTE }"; RESIDUE_BLIND=$(( RESIDUE_BLIND + 1 )) ;;')
report 'S1: rule 9 (widening): a printed note is counted as a question' "$m" \
       '  rule 9: and not counted'

# (widening) the P4 questions are counted with no app window
m=$(mutant s2 "$NDT" \
    '        p4pre="$(printf '\''%s'\'' "$entries" | residue_rule_lines 0 "$now" p4 "" PREMISE "$p4ctx")"' \
    '        p4pre="$(printf '\''%s'\'' "$entries" | residue_rule_lines 0 "$now" p4 "" PREMISE "$p4ctx")"
        [[ "$p4pre" == *QUESTION* ]] && RESIDUE_BLIND=$(( RESIDUE_BLIND + 1 ))')
report 'S2: (widening) the P4 questions are counted with no app window' "$m" \
       '🔴 no window and no rule clock: rc 0, nothing asked'

# rules 2-4: a question is printed and not counted
m=$(mutant s3 "$NDT" \
    '                    QUESTION\ *) warn "  P4: ${line#QUESTION }. NOT CHECKED"
                                 RESIDUE_BLIND=$(( RESIDUE_BLIND + 1 )) ;;' \
    '                    QUESTION\ *) warn "  P4: ${line#QUESTION }. NOT CHECKED" ;;')
report 'S3: rules 2-4: a question is printed and not counted' "$m" \
       '  rule 4: the tally'

# rule 5: a sealed window is compared
m=$(mutant s4 "$NDT" \
    '                p4nc="it ended by itself or was stopped outside ndt, so its end is a file time"' \
    '                :')
report 'S4: rule 5: a sealed window is compared' "$m" \
       '🔴 an app that ended by itself (a sealed edge): NOT CHECKED on P4'

# rule 5: a NOT CHECKED window is not counted
m=$(mutant s5 "$NDT" \
    '                warn "      proxy dates rules by, so no rule is attributed to it. (one question)"
                RESIDUE_BLIND=$(( RESIDUE_BLIND + 1 ))' \
    '                warn "      proxy dates rules by, so no rule is attributed to it. (one question)"')
report 'S5: rule 5: a NOT CHECKED window is not counted' "$m" \
       '  a record with no clock record (an older ndt): one question'

# a clock record of another stop is used
m=$(mutant s6 "$NDT" \
    '    if [[ "$ws" != "$2" || "$we" != "$3" ]]; then' \
    '    if false; then')
report 'S6: a clock record of another stop is used' "$m" \
       '🔴 a clock record of another stop: NOT CHECKED on P4'

# rule 5: a start read from a file time is used
m=$(mutant s7 "$NDT" \
    '    if [[ "$src" != etimes ]]; then' \
    '    if false; then')
report 'S7: rule 5: a start read from a file time is used' "$m" \
       '🔴 a start read from a file time: NOT CHECKED on P4'

# rule 5: a record with no boot id is used
m=$(mutant s8 "$NDT" \
    '    if [[ -z "$boot" || "$boot" == - ]]; then' \
    '    if false; then')
report 'S8: rule 5: a record with no boot id is used' "$m" \
       '🔴 a record whose boot could not be read: NOT CHECKED on P4'

# rule 8: a rule dated in one window is also counted undatable
m=$(mutant s9 "$NDT" \
    '            [[ -n "${p4_dated[$key]:-}" ]] || RESIDUE_UNDATABLE=$(( RESIDUE_UNDATABLE + 1 ))' \
    '            RESIDUE_UNDATABLE=$(( RESIDUE_UNDATABLE + 1 ))')
report 'S9: rule 8: a rule dated in one window is also counted undatable' "$m" \
       '🔴 P4, dated in one window and UNKNOWN in another: 1 dated, 0 undatable'

# rule 8: an undatable rule is counted once per window
m=$(mutant s10 "$NDT" \
    '                    *age=UNKNOWN*) n_unk=$(( n_unk + 1 )); p4_unk[$key]=1 ;;' \
    '                    *age=UNKNOWN*) n_unk=$(( n_unk + 1 )); p4_unk[$key$n_rules$a]=1 ;;')
report 'S10: rule 8: an undatable rule is counted once per window' "$m" \
       '🔴 P4, two windows over one rewritten route: the tally says 1, not 2'

# rule 8: --check's row counts an undatable rule once per window
m=$(mutant s10r "$NDT" \
    '                    *age=UNKNOWN*) n_unk=$(( n_unk + 1 )); p4_unk[$key]=1 ;;' \
    '                    *age=UNKNOWN*) n_unk=$(( n_unk + 1 )); p4_unk[$key$n_rules$a]=1 ;;')
report 'S10R: rule 8: --check'\''s row counts an undatable rule once per window' "$m" \
       '🔴 two windows over the same 2 rows: still 2' row

# rule 1: OVS reads the rule clock
m=$(mutant s11 "$NDT" \
    '    if [[ "$plane" == p4 && -n "$entries" ]]; then' \
    '    if [[ -n "$entries" ]]; then')
report 'S11: rule 1: OVS reads the rule clock' "$m" \
       '🔴 rule 1: OVS does not read the rule clock'

# rules 2-3: CANNOT WINDOW does not say what the list is
m=$(mutant s12 "$NDT" \
    '                    warn "      this is the kernel'\''s whole flow table, not a rules-in-window list."' \
    '                    :')
report 'S12: rules 2-3: CANNOT WINDOW does not say what the list is' "$m" \
       '  and what the list below it is'

# report: the clock is read after the etimes
m=$(mutant w1 "$NDT" \
    'dmono[$a]="$(mono_start_of "$p4m1" "${dmono[$a]}")"' \
    'dmono[$a]="$(mono_start_of "$(mono_boot_read | cut -d'\'' '\'' -f1)" "${dmono[$a]}")"')
report 'W1: report: the clock is read after the etimes' "$m" \
       '🔴 report: a rule 0.5 s before (clock - etimes) is inside the live window'

# ndt apps stop: the clock is read after the etimes
m=$(mutant w2 "$NDT" \
    'awe="$(mono_start_of "$awm" "$awe")"' \
    'awe="$(mono_start_of "$(mono_boot_read | cut -d'\'' '\'' -f1)" "$awe")"')
report 'W2: ndt apps stop: the clock is read after the etimes' "$m" \
       '🔴 stop: a rule 0.5 s before (clock - etimes) is inside the window it dated'

# app_stop: the clock is read after the etimes
m=$(mutant w3 "$NDT" \
    'wms="$(mono_start_of "$wmono" "$wet")"' \
    'wms="$(mono_start_of "$(mono_boot_read | cut -d'\'' '\'' -f1)" "$wet")"')
report 'W3: app_stop: the clock is read after the etimes' "$m" \
       '🔴 app_stop: a rule 0.5 s before (clock - etimes) is inside its recorded window'

# the 1 s for the truncated etimes is gone (report)
m=$(mutant w4a "$NDT" \
    'BEGIN { printf "%.6f\n", m - e - 1 }' \
    'BEGIN { printf "%.6f\n", m - e }')
report 'W4A: the 1 s for the truncated etimes is gone (report)' "$m" \
       '🔴 report: a rule 0.5 s before (clock - etimes) is inside the live window'

# the 1 s for the truncated etimes is gone (stop)
m=$(mutant w4b "$NDT" \
    'BEGIN { printf "%.6f\n", m - e - 1 }' \
    'BEGIN { printf "%.6f\n", m - e }')
report 'W4B: the 1 s for the truncated etimes is gone (stop)' "$m" \
       '🔴 stop: a rule 0.5 s before (clock - etimes) is inside the window it dated'

# the 1 s for the truncated etimes is gone (app_stop)
m=$(mutant w4c "$NDT" \
    'BEGIN { printf "%.6f\n", m - e - 1 }' \
    'BEGIN { printf "%.6f\n", m - e }')
report 'W4C: the 1 s for the truncated etimes is gone (app_stop)' "$m" \
       '🔴 app_stop: a rule 0.5 s before (clock - etimes) is inside its recorded window'

# app_stop: the window's end is the clock read before the stop
m=$(mutant w5 "$NDT" \
    '            app_wait_stopped "$name" || return 1
            wseen="$(mono_boot_read)"; wseen="${wseen%% *}"   # [Co-developed with claude code -- Adam] verified gone' \
    '            app_wait_stopped "$name" || return 1
            wseen="$wmono"')
report 'W5: app_stop: the window'\''s end is the clock read before the stop' "$m" \
       '🔴 app_stop: the window'\''s end is read once the stop is verified'

# app_start leaves the clock record
m=$(mutant c1 "$NDT" \
    '    rm -f "$(app_windowclockfile "$name")"   # [Co-developed with claude code -- Adam] and its clock record' \
    '    :')
report 'C1: app_start leaves the clock record' "$m" \
       '🔴 and the clock record beside it (P4)' win

# the helper-app branch writes no clock record
m=$(mutant c2 "$NDT" \
    '            app_window_clock_record "$name" "$wstart" "$wms" "$wsrc" "$wboot" "$wseen" || true' \
    '            :')
report 'C2: the helper-app branch writes no clock record' "$m" \
       '🔴 the verified stop (helper app) left a clock record, tail pending' win

# the nsr|viz|te branch writes no clock record
m=$(mutant c3 "$NDT" \
    '                (( vrc == 0 || vrc == 2 )) && { app_window_clock_record "$name" "$wstart" "$wms" "$wsrc" "$wboot" "$wseen" || true; }' \
    '                :')
report 'C3: the nsr|viz|te branch writes no clock record' "$m" \
       '🔴 nsr'\''s verified stop (0) leaves a clock record, tail pending' win

# a stop records its tail as drained, which nothing waited for
m=$(mutant c4 "$NDT" \
    'mono_end=%s\ntail=pending\nboot_id=%s\n' \
    'mono_end=%s\ntail=closed\nboot_id=%s\n')
report 'C4: a stop records its tail as drained, which nothing waited for' "$m" \
       '🔴 the verified stop (helper app) left a clock record, tail pending' win

# the helper-app branch writes the record before the stop is verified
m=$(mutant c5 "$NDT" \
    '            app_wait_stopped "$name" || return 1' \
    '            app_window_record "$name" "$wstart"; app_window_clock_record "$name" "$wstart" "$wms" "$wsrc" "$wboot" "$wseen"
            app_wait_stopped "$name" || return 1')
report 'C5: the helper-app branch writes the record before the stop is verified' "$m" \
       '🔴 an rc-1 stop (sim) writes no clock record' win

# the nsr|viz|te branch writes the records on a stop it could not verify
m=$(mutant c6 "$NDT" \
    '                (( vrc == 0 || vrc == 2 )) && { app_window_record "$name" "$wstart" || true; }
                (( vrc == 0 || vrc == 2 )) && { app_window_clock_record' \
    '                true && { app_window_record "$name" "$wstart" || true; }
                true && { app_window_clock_record')
report 'C6: the nsr|viz|te branch writes the records on a stop it could not verify' "$m" \
       '🔴 an rc-1 stop (nsr) writes no clock record' win

# registry_clear_stale writes a clock record
m=$(mutant c7 "$NDT" \
    '            if ! app_window_record "$name" "$start" "$end"; then' \
    '            if ! { app_window_record "$name" "$start" "$end" && { app_window_clock_record "$name" "$start" "" other - ""; true; }; }; then')
report 'C7: registry_clear_stale writes a clock record' "$m" \
       '🔴 registry_clear_stale writes no clock record' win


# [Co-developed with claude code -- Adam]
# A rule-clock stamp that is not a usable time is rule 2; a premise that printed nothing is a question.
# rule 2: a stamp that is NaN is used
m=$(mutant p34 "$NDT" \
    '    if not math.isfinite(v):
        return False' \
    '    if False:
        return False')
report 'P34: rule 2: a stamp that is NaN is used' "$m" \
       'test_rule2_first_at_nan' py

# rule 2: a negative stamp is used
m=$(mutant p35 "$NDT" \
    '    if v < 0:
        return False' \
    '    if False:
        return False')
report 'P35: rule 2: a negative stamp is used' "$m" \
       'test_rule2_first_at_negative' py

# rule 2: an entry that does not say content_at is read as never rewritten
m=$(mutant p36 "$NDT" \
    '            if not all(key in en for key in ("first_at", "content_at", "writer")):' \
    '            if False:')
report 'P36: rule 2: an entry that does not say content_at is read as never rewritten' "$m" \
       'test_rule2_entry_without_content_at' py

# rule 2: a stamp later than the proxy's own clock reading is used
m=$(mutant p37 "$NDT" \
    '                if en[t] is not None and en[t] > mono:' \
    '                if False:')
report 'P37: rule 2: a stamp later than the proxy'\''s own clock reading is used' "$m" \
       'test_rule2_first_at_later_than_mono_now' py

# a premise that printed nothing is not counted
m=$(mutant s13 "$NDT" \
    '            [[ "$p4pre" == *END ]] || {
                warn "  P4: ndt could not evaluate the proxy'\''s rule clock -- no P4 rule is dated. NOT CHECKED"
                RESIDUE_BLIND=$(( RESIDUE_BLIND + 1 ))
            }' \
    '            :')
report 'S13: a premise that printed nothing is not counted' "$m" \
       '🔴 a premise that printed nothing: one question'


# [Co-developed with claude code -- Adam]
# On P4, `ndt apps stop` waits for the stopped apps' last writes and records what it saw
# (stop_tail_close): each mutation below breaks one rule of that wait, in test_apps_residue.sh 5V.
# wait: mono_end is the clock read before the rule clock answered
m=$(mutant t1 "$NDT" \
    '        [[ "$m1" =~ ^[0-9]+(\.[0-9]+)?$ ]] && STOP_TAIL_END="$m1"' \
    '        [[ "$m1" =~ ^[0-9]+(\.[0-9]+)?$ ]] && STOP_TAIL_END="$m0"')
report 'T1: wait: mono_end is the clock read before the rule clock answered' "$m" \
       '🔴 all idle: mono_end is ndt'\''s clock read after the rule clock answered'

# wait: the proxy's writes in progress are not checked
m=$(mutant t2 "$NDT" \
    '        if [[ "$p" == "ok 0" ]]; then' \
    '        if [[ "$p" == ok\ * ]]; then')
report 'T2: wait: the proxy'\''s writes in progress are not checked' "$m" \
       '🔴 in flight 1 every time: open'

# wait: out of attempts reads as closed
m=$(mutant t3 "$NDT" \
    '            STOP_TAIL_WHY="${busy:-ndt had not yet seen the kernel and the proxy both idle within ${STOP_WAIT_BUDGET} s}"; break
        fi' \
    '            STOP_TAIL=closed; break
        fi')
report 'T3: wait: out of attempts reads as closed' "$m" \
       '🔴 dispatched moving on every pair: open'

# wait: no gap between the two status reads (D = 0)
m=$(mutant t4 "$NDT" \
    '        stop_wait_pause "$STOP_WAIT_GAP"' \
    '        stop_wait_pause 0')
report 'T4: wait: no gap between the two status reads (D = 0)' "$m" \
       '🔴 dispatched moving: three pauses of 10 s'

# wait: an attempt starts that cannot finish inside the budget
m=$(mutant t5 "$NDT" \
    '        if (( attempt >= STOP_WAIT_BUDGET / STOP_WAIT_GAP || left < STOP_WAIT_GAP + DISPATCH_STATUS_MAX_TIME + 1 )); then' \
    '        if (( attempt >= STOP_WAIT_BUDGET / STOP_WAIT_GAP )); then')
report 'T5: wait: an attempt starts that cannot finish inside the budget' "$m" \
       '🔴 an attempt that cannot finish inside the budget is not started'

# wait: the rule clock read gets its full 15 s whatever is left
m=$(mutant t6 "$NDT" \
    '        r="$(proxy_rule_clock "$lim")"' \
    '        r="$(proxy_rule_clock)"')
report 'T6: wait: the rule clock read gets its full 15 s whatever is left' "$m" \
       '🔴 the rule clock gets what is left of the budget, at most 15 s'

# wait: a rule clock with no in-flight count reads as 0
m=$(mutant t7 "$NDT" \
    'n = b.get("api_writes_in_flight")' \
    'n = b.get("api_writes_in_flight", 0)')
report 'T7: wait: a rule clock with no in-flight count reads as 0' "$m" \
       '🔴 in flight absent: open'

# wait: the rule clock's boot is not checked
m=$(mutant t8 "$NDT" \
    'if b.get("host_boot_id") != boot:' \
    'if False:')
report 'T8: wait: the rule clock'\''s boot is not checked' "$m" \
       '🔴 rule clock from another boot: open'

# wait: the kernel's pid is not checked after the first read
m=$(mutant t9 "$NDT" \
    '        pid="$(kernel_pid_now)" && [[ "$pid" == "$pid0" ]] \
            || { STOP_TAIL_WHY="the kernel'\''s process changed or ended during the wait"; break; }' \
    '        :')
report 'T9: wait: the kernel'\''s pid is not checked after the first read' "$m" \
       '🔴 equal counts across a changed kernel pid: open'

# wait: an app this stop did not stop has its record rewritten
m=$(mutant t10 "$NDT" \
    '                    2) n_noop=$(( n_noop + 1 )) ;;' \
    '                    2) n_noop=$(( n_noop + 1 )); wtail+=( "$a" 0 0 ) ;;')
report 'T10: wait: an app this stop did not stop has its record rewritten' "$m" \
       '🔴 an app that was not running keeps its old pending record'

# wait: a record older than this stop is rewritten
m=$(mutant t11 "$NDT" \
    '        awk -v s="$seen" -v p="$pre" '\''BEGIN { exit !(s >= p) }'\'' || continue' \
    '        :')
report 'T11: wait: a record older than this stop is rewritten' "$m" \
       '🔴 an older pending record of an app whose stop wrote none is left as it is'

# wait: the records are rewritten before the evidence is in
m=$(mutant t12 "$NDT" \
    '    stop_tail_wait "$boot"' \
    '    for name in "${cand[@]}"; do stop_tail_rewrite "$name" "${ckey[$name]}" "" closed; done
    stop_tail_wait "$boot"')
report 'T12: wait: the records are rewritten before the evidence is in' "$m" \
       '🔴 TERM during the pause: every record stays pending'

# wait: it runs on every plane
m=$(mutant t13 "$NDT" \
    '    [[ "$(live_dataplane_kind)" == p4 ]] || return 0' \
    '    :')
report 'T13: wait: it runs on every plane' "$m" \
       '🔴 ovs: no wait (no read, no pause, no line)'

# wait: it does not run before the stop's own report
m=$(mutant t14 "$NDT" \
    '            (( n_stopped > 0 )) && stop_tail_close "${wtail[@]}"
            # G-12. Printed for EVERY outcome of the loop above, including the "nothing' \
    '            # G-12. Printed for EVERY outcome of the loop above, including the "nothing')
report 'T14: wait: it does not run before the stop'\''s own report' "$m" \
       '🔴 a write stamped during the wait is listed in the stop'\''s own report'

# wait: a stop whose channel was blind is closed
m=$(mutant t15 "$NDT" \
    '        t="$STOP_TAIL"; [[ "${cblind[$name]}" == 1 ]] && t=open' \
    '        t="$STOP_TAIL"')
report 'T15: wait: a stop whose channel was blind is closed' "$m" \
       '🔴 a blind stop: its tail is open'

# wait: a record whose tail another stop rewrote during the wait is rewritten again
m=$(mutant t16 "$NDT" \
    '    [[ -f "$f" && ! -L "$f" ]] && [[ "$(stop_tail_key "$f")" == "$2" ]] || return 1' \
    '    [[ -f "$f" && ! -L "$f" ]] || return 1')
report 'T16: wait: a record whose tail another stop rewrote during the wait is rewritten again' "$m" \
       '🔴 a record whose tail was rewritten during the wait is left byte for byte'

# wait: the rule clock is read before the second status read
m=$(mutant t17 "$NDT" \
    '        pa="$(mono_boot_read)"; pa="${pa%% *}"' \
    '        r="$(proxy_rule_clock 1)"
        pa="$(mono_boot_read)"; pa="${pa%% *}"')
report 'T17: wait: the rule clock is read before the second status read' "$m" \
       '🔴 idle: the second status read comes before the rule clock'

# wait: a stopped dispatcher is not named as the reason
m=$(mutant t18 "$NDT" \
    'if b.get("dispatcher_running") is False:' \
    'if False:')
report 'T18: wait: a stopped dispatcher is not named as the reason' "$m" \
       '  dispatcher stopped: it says so'

# [Co-developed with claude code -- Adam] The measured gap, the record checked after it is written, a limit
# below 1 s, the kernel's start time, and a closed window's end.
# wait: the time the pause took is not measured
m=$(mutant t19 "$NDT" \
    '        awk -v a="$pa" -v b="$pb" -v g="$STOP_WAIT_GAP" '\''BEGIN { exit !(b - a >= g) }'\'' \
            || { STOP_TAIL_WHY="the pause between two reads was cut short"; break; }' \
    '        :')
report 'T19: wait: the time the pause took is not measured' "$m" \
       '🔴 a pause cut short (FX_PAUSE_ADV=4): open, and no rule clock read in the wait'

# wait: a pause that failed is not noticed
m=$(mutant t20 "$NDT" \
    '        stop_wait_pause "$STOP_WAIT_GAP" || { STOP_TAIL_WHY="the pause between two reads was cut short"; break; }' \
    '        stop_wait_pause "$STOP_WAIT_GAP"')
report 'T20: wait: a pause that failed is not noticed' "$m" \
       '🔴 a pause cut short (FX_PAUSE_RC=1): open, and no rule clock read in the wait'

# wait: what awk wrote is not checked against the record chosen
m=$(mutant t21 "$NDT" \
    '        && [[ "$(stop_tail_key "$tmp")" == "$4 ${2#* }" ]] \
' \
    '')
report 'T21: wait: what awk wrote is not checked against the record chosen' "$m" \
       '🔴 a record replaced between the key check and the rewrite is left byte for byte'

# proxy_rule_clock hands curl a limit below 1 s (no limit at all)
m=$(mutant t22 "$NDT" \
    '    [[ "$lim" =~ ^[0-9]+$ ]] && (( 10#$lim >= 1 )) || { printf '\''\n000'\''; return 0; }' \
    '    :')
report 'T22: proxy_rule_clock hands curl a limit below 1 s (no limit at all)' "$m" \
       '🔴 a rule-clock limit below 1 s or not whole is no answer'

# wait: the kernel is compared by its pid only
m=$(mutant t23 "$NDT" \
    '        pid="$(kernel_pid_now)" && [[ "$pid" == "$pid0" ]] \' \
    '        pid="$(kernel_pid_now)" && [[ "${pid%% *}" == "${pid0%% *}" ]] \')
report 'T23: wait: the kernel is compared by its pid only' "$m" \
       '🔴 the same kernel pid with another start time: open'

# wait: a window is closed without its end
m=$(mutant t24 "$NDT" \
    '            [[ "$m1" =~ ^[0-9]+(\.[0-9]+)?$ && "$STOP_TAIL_END" == "$m1" ]] \
                || { STOP_TAIL_WHY="ndt could not read its own clock"; break; }
' \
    '')
report 'T24: wait: a window is closed without its end' "$m" \
       '🔴 an end that is not ndt'\''s clock reading: open'

# wait: a clock reading around the pause that is not a number is used (read as 0)
m=$(mutant t25 "$NDT" \
    '        if ! [[ "$pa" =~ ^[0-9]+(\.[0-9]+)?$ && "$pb" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
            STOP_TAIL_WHY="ndt could not read its own clock"; break
        fi
' \
    '')
report 'T25: wait: a clock reading around the pause that is not a number is used (read as 0)' "$m" \
       '🔴 a clock reading before the pause that is not a number: open, no rule clock read in the wait'

# Not mutated: the reset of RESIDUE_LOCKS_UNREAD (and RESIDUE_PLANE) at the top of residue_report.
# The suite runs one report per shell, so no cell can see a value left over from an earlier report.

echo
NOW_NDT=$(sha256sum "$NDT" | cut -d' ' -f1)
if [[ "$NOW_NDT" != "$BASE_NDT" ]]; then
    echo "🔴 baseline CHANGED during the gate -- tools/test_workflow/ndt was written"
    echo "   before: $BASE_NDT"
    echo "   after:  $NOW_NDT"
    exit 3
fi
echo "baseline byte-identical: yes  tools/test_workflow/ndt  sha256 $BASE_NDT"
echo "mutation gate: $MUTATIONS mutations, $SURVIVORS survived"
[[ "$SURVIVORS" -eq 0 ]]
