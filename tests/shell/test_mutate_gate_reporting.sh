#!/usr/bin/env bash
#
# What tests/shell/mutate_ndt_up_down_robust.sh prints for each kind of result, driven directly.
#
# [Co-developed with claude code -- Adam]
#
# The gate's own `syntax_ok`, `failed_detail`, `report` and `report_green` and its verdict block are
# lifted out of the gate file by `sed` (the same way tests/shell/test_mutate_gate_dead_mutant.sh
# does) and run against a stub `run_against` that takes milliseconds instead of the real suite. The
# stub plays a list of runs from a plan file, one word per run, counts its calls in a file, and
# notes how many RED lines and first-run detail lines the gate had printed when each call started.
# What is checked:
#
#   * a control red on both runs: one RED line, the detail lines of both runs, a closing line that
#     says red twice, one survivor, exit 1, two runs;
#   * a control red on the first run and green on the second: one RED line, the first run's FAILED
#     and detail lines, a closing line that says red once of two runs, one survivor, exit 1, two runs;
#   * the RED line and the first run's detail are printed before the second run starts;
#   * a green control: the same line as before and one run;
#   * a surviving mutant: its SURVIVED line and the detail lines of its FAILED checks; a caught
#     mutant: its caught line and nothing else; one run each;
#   * a control whose anchor could not be applied and a DEAD mutant are not run again;
#   * a check's detail is cut at 6 lines, and the cut is counted;
#   * the baseline block (lifted the same way, with its `cp` lines pointed at a fixture tree): run
#     once; green, it prints the lines it has always printed; red (including red once and then
#     green), it prints the FAILED checks with their detail, at most 40, and the RED line, exit 2.
#
# Run:  bash tests/shell/test_mutate_gate_reporting.sh
# Env:  GATE_UNDER_TEST=<path>   (point it at another copy of the gate)
# Exit: 0 every check passed, 1 some check failed
set -uo pipefail
export NO_COLOR=1
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GATE="${GATE_UNDER_TEST:-$HERE/mutate_ndt_up_down_robust.sh}"
[[ -r "$GATE" ]] || { echo "  FAILED   no gate at $GATE"; echo "Ran 1 checks, 1 failed"; exit 1; }

PASS=0; FAIL=0
check() {   # <name> <expected> <actual>
    if [[ "$2" == "$3" ]]; then PASS=$((PASS+1)); printf '  ok       %s\n' "$1"
    else FAIL=$((FAIL+1)); printf '  FAILED   %s\n             expected: [%s]\n             actual:   [%s]\n' "$1" "$2" "$3"; fi
}
has()   { /usr/bin/grep -qF -- "$2" <<<"$3" && { PASS=$((PASS+1)); printf '  ok       %s\n' "$1"; } \
          || { FAIL=$((FAIL+1)); printf '  FAILED   %s\n             no match for: [%s]\n' "$1" "$2"; }; }
hasnt() { /usr/bin/grep -qF -- "$2" <<<"$3" && { FAIL=$((FAIL+1)); printf '  FAILED   %s\n             unexpected: [%s]\n' "$1" "$2"; } \
          || { PASS=$((PASS+1)); printf '  ok       %s\n' "$1"; }; }
section() { printf '\n%s\n' "$1"; }
# The number of lines of <text> that match the extended regex <re>.
count_re() { /usr/bin/grep -cE -- "$1" <<<"$2"; }

FIX="$(mktemp -d "${TMPDIR:-/tmp}/gate-reporting-XXXXXX")"
trap 'rm -rf "$FIX"' EXIT INT TERM
STUB="$FIX/stub"; mkdir -p "$STUB"

# --- three mutant dirs: one that parses, one that does not, one whose anchor did not apply ----
mkdir -p "$FIX/live" "$FIX/dead" "$FIX/unapplied"
printf '#!/usr/bin/env bash\nup() { :; }\n' > "$FIX/live/ndt"
printf '#!/usr/bin/env bash\nup() { if [[ -z "$x" ; then :; fi; }\n' > "$FIX/dead/ndt"
printf '#!/usr/bin/env bash\nup() { :; }\n' > "$FIX/unapplied/ndt"
printf 'ANCHOR-NOT-APPLIED unapplied\n' > "$FIX/unapplied/.unapplied"
printf 'AssertionError: anchor not unique (0 hits): the probe anchor\n' > "$FIX/unapplied/.apply.err"

# --- the gate's own functions and verdict block -------------------------------------------------
lift() { sed -n "$1" "$GATE"; }
{
    echo 'SURVIVORS=0; MUTATIONS=0; DEAD=0'
    lift '/^syntax_ok() {/,/^}/p'
    lift '/^failed_detail() {/,/^}/p'
    lift '/^report() {/,/^}/p'
    lift '/^report_green() {/,/^}/p'
} > "$FIX/funcs.sh"
lift '/^NOW_NDT=/,/^\[\[ "\$SURVIVORS" -eq 0 \]\]$/p' > "$FIX/verdict.sh"
lift '/^echo "baseline (must be green before any mutation):"$/,/^echo$/p' > "$FIX/baseline.sh"
mkdir -p "$FIX/repo/tools/test_workflow" "$FIX/bk"
: > "$FIX/repo/tools/test_workflow/ports.sh"; : > "$FIX/repo/tools/test_workflow/sudo_surface.sh"
: > "$FIX/repo/tools/test_workflow/components.env"

# The stub suite. Run n plays word n of $STUB/plan:
#   red    the named case and a second cell fail, each with detail lines naming the run
#   other  a different cell fails, the named case holds
#   green  every cell holds
#   long   the named case fails with 12 detail lines; a second cell fails with 2 detail lines, an
#          ok line, and then a line that belongs to no check
#   many   45 cells fail, each with one detail line
cat > "$FIX/env.sh" <<'ENVSH'
run_against() {
    local n word
    n=$(( $(cat "$STUB/count") + 1 )); echo "$n" > "$STUB/count"
    printf '%s/%s\n' "$(/usr/bin/grep -c '^  RED ' "$STUB/out.txt")" \
        "$(/usr/bin/grep -c 'actual: \[run-1\]' "$STUB/out.txt")" >> "$STUB/seen"
    word="$(sed -n "${n}p" "$STUB/plan")"
    case "$word" in
    red)
        printf '  ok       a cell that held\n'
        printf '  FAILED   the named case\n             expected: [0]  actual: [run-%s]\n' "$n"
        printf '  ok       another cell that held\n'
        printf '  FAILED   a second cell\n             no match for %s\n' "'needle'"
        printf 'what the second cell saw, line two (run-%s)\n' "$n"
        printf '\n3 passed, 2 failed\n'
        return 1 ;;
    other)
        printf '  ok       the named case\n'
        printf '  FAILED   some other cell\n             expected: [a]  actual: [b, run-%s]\n' "$n"
        printf '\n4 passed, 1 failed\n'
        return 1 ;;
    green)
        printf '  ok       a cell that held\n  ok       the named case\n\n5 passed, 0 failed\n'
        return 0 ;;
    long)
        printf '  FAILED   the named case\n'
        for i in 1 2 3 4 5 6 7 8 9 10 11 12; do printf '             detail line %s\n' "$i"; done
        printf '  FAILED   a short cell\n             short detail 1\n             short detail 2\n'
        printf '  ok       the next cell\n'
        printf 'a line after the ok line that belongs to no check\n'
        printf '\n3 passed, 2 failed\n'
        return 1 ;;
    many)
        for i in $(seq 1 45); do printf '  FAILED   cell %s\n             expected: [0]  actual: [%s]\n' "$i" "$i"; done
        printf '\n0 passed, 45 failed\n'
        return 1 ;;
    *)
        printf 'stub: no plan for run %s\n' "$n"
        return 99 ;;
    esac
}
NDT=/dev/null; NTGCFG=/dev/null; TOPOMOD=/dev/null
BASE_NDT=$(sha256sum /dev/null | cut -d' ' -f1); BASE_CFG=$BASE_NDT; BASE_TOPOMOD=$BASE_NDT
ENVSH

NAME="M-probe: the mutation under test"
# harness <plan words> <report fn> <mutant dir> <third argument>
# Sets OUT (everything the gate printed), RC (its exit), RUNS (stub calls), SEEN (when each call
# started: <RED lines>/<lines holding run 1's `actual: [run-1]`> printed so far, space-separated).
harness() {
    printf '%s\n' $1 > "$STUB/plan"
    echo 0 > "$STUB/count"; : > "$STUB/seen"; : > "$STUB/out.txt"
    {
        cat "$FIX/env.sh" "$FIX/funcs.sh"
        printf '%s "%s" "%s" "%s"\n' "$2" "$NAME" "$3" "$4"
        cat "$FIX/verdict.sh"
    } > "$FIX/run.sh"
    STUB="$STUB" bash "$FIX/run.sh" > "$STUB/out.txt" 2>&1; RC=$?
    OUT="$(cat "$STUB/out.txt")"
    RUNS="$(cat "$STUB/count")"
    SEEN="$(tr '\n' ' ' < "$STUB/seen" | sed 's/ $//')"
}
# The result line the gate prints, padded the way its printf pads it.
line() { printf '  %-8s %-58s (%s)' "$1" "$NAME" "$2"; }

check "  the gate's four functions were lifted" "4" \
      "$(/usr/bin/grep -cE '^(syntax_ok|failed_detail|report|report_green)\(\) \{' "$FIX/funcs.sh")"
check "  and its verdict block" "1" "$(/usr/bin/grep -c '^echo "mutation gate: ' "$FIX/verdict.sh")"

# ==============================================================================================
section "1. a control red on both runs"
# ==============================================================================================
harness "red red" report_green "$FIX/live" "renames a local"
check "🔴 the suite was run twice"                       "2" "$RUNS"
check "🔴 one RED result line"                           "1" "$(count_re '^  RED ' "$OUT")"
has   "🔴 it is the first run's result"                  "$(line RED 'red on its first run, exit 1; the suite is run once more')" "$OUT"
check "🔴 the RED line and run 1's detail were printed before the second run started" "0/0 1/1" "$SEEN"
has   "🔴 the closing line says red twice"               "             red twice: both suite runs failed" "$OUT"
hasnt "  the words about reading text are gone"          "the suite reading text" "$OUT"
has   "🔴 the first run's detail line is kept"           "                          expected: [0]  actual: [run-1]" "$OUT"
has   "🔴 and the second run's"                          "                          expected: [0]  actual: [run-2]" "$OUT"
has   "  a detail line that is not indented is kept"     "             what the second cell saw, line two (run-2)" "$OUT"
has   "  each run is headed with its exit code"          "             run 2 of 2: exit 1" "$OUT"
has   "  the summary line stays"                         "             3 passed, 2 failed" "$OUT"
hasnt "  a cell that held is not listed"                 "another cell that held" "$OUT"
has   "🔴 one survivor"                                  "mutation gate: 1 mutations, 1 survived, 0 dead" "$OUT"
check "🔴 the gate exits non-zero"                       "1" "$RC"

# ==============================================================================================
section "2. a control red on the first run and green on the second"
# ==============================================================================================
harness "red green" report_green "$FIX/live" "renames a local"
check "🔴 the suite was run twice"                       "2" "$RUNS"
check "🔴 one RED result line"                           "1" "$(count_re '^  RED ' "$OUT")"
has   "🔴 it is the first run's result"                  "$(line RED 'red on its first run, exit 1; the suite is run once more')" "$OUT"
check "🔴 the RED line and run 1's detail were printed before the second run started" "0/0 1/1" "$SEEN"
has   "🔴 the closing line says red once of two runs"    "             red once of two runs: the second was green; still a survivor" "$OUT"
check "  no green result line"                           "0" "$(count_re '^  green ' "$OUT")"
has   "🔴 the first run's FAILED line is kept"           "               FAILED   the named case" "$OUT"
has   "🔴 and its detail line"                           "                          expected: [0]  actual: [run-1]" "$OUT"
has   "  the green run is shown as green"                "             run 2 of 2: exit 0" "$OUT"
has   "  with its summary line"                          "             5 passed, 0 failed" "$OUT"
has   "🔴 one survivor"                                  "mutation gate: 1 mutations, 1 survived, 0 dead" "$OUT"
check "🔴 the gate exits non-zero"                       "1" "$RC"

# ==============================================================================================
section "3. a green control"
# ==============================================================================================
harness "green" report_green "$FIX/live" "renames a local"
check "  the suite was run once"                         "1" "$RUNS"
check "  its line is the one the gate has always printed" "$(line green 'renames a local')" \
      "$(/usr/bin/grep -E '^  [a-zA-Z]' <<<"$OUT")"
has   "  no survivor"                                    "mutation gate: 1 mutations, 0 survived, 0 dead" "$OUT"
check "  the gate exits 0"                               "0" "$RC"

# ==============================================================================================
section "4. mutants: survived and caught"
# ==============================================================================================
harness "other" report "$FIX/live" "the named case"
check "  a surviving mutant is run once"                 "1" "$RUNS"
has   "  its SURVIVED line"                              "$(line SURVIVED 'the named case stayed green -- that case proves nothing')" "$OUT"
has   "  the FAILED line of the cell that did go red"    "               FAILED   some other cell" "$OUT"
has   "🔴 and its detail line"                           "                          expected: [a]  actual: [b, run-1]" "$OUT"
has   "  and the summary line"                           "             4 passed, 1 failed" "$OUT"
check "  the gate exits non-zero"                        "1" "$RC"

harness "green" report "$FIX/live" "the named case"
check "  a mutant the suite stays green on: SURVIVED and the summary, as before" \
      "$(line SURVIVED 'the named case stayed green -- that case proves nothing')
             5 passed, 0 failed" \
      "$(/usr/bin/grep -E '^  [a-zA-Z]|passed, ' <<<"$OUT")"

harness "red" report "$FIX/live" "the named case"
check "  a caught mutant is run once"                    "1" "$RUNS"
check "  and prints its caught line and nothing under it" "$(line caught 'the named case went red')" \
      "$(/usr/bin/grep -vE '^(mutation gate:|baseline byte-identical:|$)' <<<"$OUT")"
check "  the gate exits 0"                               "0" "$RC"

# ==============================================================================================
section "5. not run again: an unapplied anchor and a DEAD mutant"
# ==============================================================================================
harness "red red" report_green "$FIX/unapplied" "renames a local"
check "🔴 a control whose anchor did not apply is run once" "1" "$RUNS"
has   "  its line"                                       "$(line RED 'anchor could not be applied, so this red is about nothing')" "$OUT"
has   "  the applier's error"                            "             AssertionError: anchor not unique" "$OUT"
has   "🔴 and the run's detail line"                     "                          expected: [0]  actual: [run-1]" "$OUT"
hasnt "  no second run"                                  "run 2 of 2" "$OUT"
check "  one survivor, exit non-zero"                    "1" "$RC"

harness "red red" report_green "$FIX/dead" "renames a local"
check "🔴 a DEAD mutant is not run at all"               "0" "$RUNS"
has   "  it is DEAD"                                     "🔴 DEAD" "$OUT"
check "  and the gate refuses"                           "2" "$RC"

# ==============================================================================================
section "6. a check's detail is cut at 6 lines"
# ==============================================================================================
harness "long" report "$FIX/live" "some cell that is not there"
has   "  the sixth detail line is shown"                 "                          detail line 6" "$OUT"
hasnt "  the seventh is not"                             "detail line 7" "$OUT"
has   "  and the cut is counted"                         "               ... 6 more line(s) of this check left out" "$OUT"
has   "  a check under the cap is shown whole"           "                          short detail 2" "$OUT"
hasnt "  the next ok line ends the check"                "a line after the ok line" "$OUT"

# ==============================================================================================
section "7. the baseline"
# ==============================================================================================
# base_harness <plan words>: the gate's baseline block, then a marker the block must not reach when red.
base_harness() {
    printf '%s\n' $1 > "$STUB/plan"
    echo 0 > "$STUB/count"; : > "$STUB/seen"; : > "$STUB/out.txt"
    {
        cat "$FIX/env.sh" "$FIX/funcs.sh"
        printf 'REPO=%q; BK=%q\n' "$FIX/repo" "$FIX/bk"
        cat "$FIX/baseline.sh"
        echo 'echo AFTER-BASELINE'
    } > "$FIX/run.sh"
    STUB="$STUB" bash "$FIX/run.sh" > "$STUB/out.txt" 2>&1; RC=$?
    OUT="$(cat "$STUB/out.txt")"
    RUNS="$(cat "$STUB/count")"
}
REDLINE="  baseline is RED -- fix that first, mutations prove nothing on a red baseline"
check "  the baseline block was lifted" "1" "$(/usr/bin/grep -c 'baseline is RED' "$FIX/baseline.sh")"

# Two green runs in the plan, so a gate that runs its baseline twice prints its green lines too.
base_harness "green green"
check "  a green baseline is run once"                   "1" "$RUNS"
check "  and prints the lines it has always printed" \
      "baseline (must be green before any mutation):
5 passed, 0 failed

AFTER-BASELINE" "$OUT"
check "  the mutations go on"                            "0" "$RC"

base_harness "red"
check "🔴 a red baseline is run once"                    "1" "$RUNS"
check "  the gate refuses with exit 2"                   "2" "$RC"
check "  its summary line is printed as before"          "$(printf 'baseline (must be green before any mutation):\n3 passed, 2 failed')" \
      "$(head -2 <<<"$OUT")"
has   "🔴 the FAILED line"                               "               FAILED   the named case" "$OUT"
has   "🔴 with its detail"                               "                          expected: [0]  actual: [run-1]" "$OUT"
check "  the RED line is the last line"                  "$REDLINE" "$(tail -1 <<<"$OUT")"
hasnt "  the mutations do not start"                     "AFTER-BASELINE" "$OUT"

base_harness "red green"
check "🔴 a baseline red once is not run again"          "1" "$RUNS"
check "🔴 and it refuses"                                "2" "$RC"
has   "  with the RED line"                              "$REDLINE" "$OUT"

base_harness "many"
check "🔴 40 FAILED checks of 45 are printed"            "40" "$(count_re '^               FAILED   cell ' "$OUT")"
hasnt "  not the 41st"                                   "FAILED   cell 41" "$OUT"
has   "🔴 and the cut is counted"                        "               ... 5 more failed check(s) left out (cap 40)" "$OUT"
check "  still exit 2"                                   "2" "$RC"

# ==============================================================================================
section "8. a capped list ends only at the summary line"
# ==============================================================================================
# A check whose name contains `passed, ` is not the summary line: its `ok` line closes nothing and
# prints nothing, and the "left out" line is printed once, directly before the real summary.
cap_input() {
    local i
    for i in 1 2 3; do printf '  FAILED   check %s\n             detail %s\n' "$i" "$i"; done
    printf '  ok       🔴 the plane is passed, not looked up\n'
    for i in 4 5; do printf '  FAILED   check %s\n             detail %s\n' "$i" "$i"; done
    printf '\n7 passed, 5 failed\n'
}
OUT="$(cap_input | bash -c 'source "$1"; failed_detail 2' _ "$FIX/funcs.sh")"
check "🔴 the whole capped output" \
"               FAILED   check 1
                          detail 1
               FAILED   check 2
                          detail 2
               ... 3 more failed check(s) left out (cap 2)
             7 passed, 5 failed" "$OUT"
hasnt "🔴 an ok line with a comma after the word passed is not printed" "the plane is passed" "$OUT"
check "🔴 the left-out line is printed once"             "1" "$(count_re 'failed check\(s\) left out' "$OUT")"
check "🔴 it counts all three dropped checks"            "1" "$(count_re '\.\.\. 3 more failed check\(s\) left out \(cap 2\)$' "$OUT")"
check "  the line before the summary is the left-out line" \
      "               ... 3 more failed check(s) left out (cap 2)" "$(tail -2 <<<"$OUT" | head -1)"
check "  the summary line is last"                       "             7 passed, 5 failed" "$(tail -1 <<<"$OUT")"

printf '\n'
echo "Ran $((PASS+FAIL)) checks, $FAIL failed"
(( FAIL == 0 ))
