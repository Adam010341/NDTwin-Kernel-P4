#!/usr/bin/env bash
#
# What tests/shell/mutate_ndt_app_package.sh prints for a red baseline and for its controls, driven
# directly.
#
# [Co-developed with claude code -- Adam]
#
# The gate's own `failed_detail`, `check_fires` and `check_control` and its baseline block are lifted
# out of the gate file by `sed` and run against a stub `run_test` and a stub `mutant` that take
# milliseconds. The stub suite plays a list of runs from a plan file, one word per run, counts its
# calls in a file, and notes how many `🔴 CONTROL` lines and first-run detail lines the gate had
# printed when each call started. What is checked:
#
#   * a red baseline: one run, its FAILED lines with their detail, then the `refused:` line, exit 2;
#     at most 40 FAILED checks, and the cut is counted;
#   * a baseline whose run was not started (exit 97): exit 4 and the line it has always printed;
#   * a green baseline: one run and the same lines as before;
#   * a control red on both runs, and red then green: one `🔴 CONTROL` line, printed with run 1's
#     detail before the second run starts, run 2's lines, the closing line, CONTROLS_RED + 1, two runs;
#   * a control whose second run was not started (exit 97): a line that says so;
#   * a green control: the line as before and one run; a control that exits 0 on a run with a
#     different `Ran N checks` count (or none): a `🔴 CONTROL` line that says the run did not finish,
#     CONTROLS_RED + 1, one run; a control whose first run exits 97: a line that says it was not
#     started, CONTROLS_RED + 1, one run; a control whose anchor is not unique and one that does
#     not parse: the lines as before, and no second run;
#   * a check_fires survivor red on other checks: the first 3 FAILED checks with their detail.
#
# Run:  bash tests/shell/test_mutate_gate_app_reporting.sh
# Env:  GATE_UNDER_TEST=<path>   (point it at another copy of the gate)
# Exit: 0 every check passed, 1 some check failed
set -uo pipefail
export NO_COLOR=1
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GATE="${GATE_UNDER_TEST:-$HERE/mutate_ndt_app_package.sh}"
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
count_re() { /usr/bin/grep -cE -- "$1" <<<"$2"; }
# <text> holds <block> as one run of consecutive characters (lines included); grep -F would read a
# two-line needle as two patterns, either of which matches.
has_block() { if [[ "$3" == *"$2"* ]]; then PASS=$((PASS+1)); printf '  ok       %s\n' "$1"
              else FAIL=$((FAIL+1)); printf '  FAILED   %s\n             no block: [%s]\n' "$1" "$2"; fi; }

FIX="$(mktemp -d "${TMPDIR:-/tmp}/gate-app-reporting-XXXXXX")"
trap 'rm -rf "$FIX"' EXIT INT TERM
STUB="$FIX/stub"; mkdir -p "$STUB"
printf '#!/usr/bin/env bash\nup() { :; }\n' > "$FIX/live.ndt"
printf '#!/usr/bin/env bash\nup() { if [[ -z "$x" ; then :; fi; }\n' > "$FIX/dead.ndt"

# --- the gate's own text ------------------------------------------------------------------------
lift() { sed -n "$1" "$GATE"; }
{
    echo 'CAUGHT=0; SURVIVED=0; CONTROLS=0; CONTROLS_RED=0'
    lift '/^failed_detail() {/,/^}/p'
    lift '/^check_fires() {/,/^}/p'
    lift '/^check_control() {/,/^}/p'
} > "$FIX/funcs.sh"
lift '/^echo "baseline (must be green before any mutation):"$/,/^echo$/p' > "$FIX/baseline.sh"

# The stub suite. Run n plays word n of $STUB/plan:
#   red    the named check fails with check's two detail lines naming the run; 3 checks, 1 failed
#   green  every check holds; 3 checks, 0 failed
#   r97    the run was not started (run_test's refusal)
#   many   45 checks fail, each with one detail line
#   five   5 checks fail, the named one not among them; 7 checks, 5 failed
#   short  exit 0, but the run ended early: 2 checks
#   noran  exit 0 and no `Ran N checks` line
cat > "$FIX/env.sh" <<'ENVSH'
run_test() {
    local n word i
    n=$(( $(cat "$STUB/count") + 1 )); echo "$n" > "$STUB/count"
    printf '%s/%s\n' "$(/usr/bin/grep -c '^  🔴 CONTROL ' "$STUB/out.txt")" \
        "$(/usr/bin/grep -c 'actual:   \[run-1\]' "$STUB/out.txt")" >> "$STUB/seen"
    word="$(sed -n "${n}p" "$STUB/plan")"
    case "$word" in
    red)
        printf '  ok       a check that held\n'
        printf '  FAILED   the named check\n             expected: [0]\n             actual:   [run-%s]\n' "$n"
        printf '  ok       another check that held\n'
        printf '\nRan 3 checks, 1 failed\n'
        return 1 ;;
    green)
        printf '  ok       a check that held\n  ok       the named check\n\nRan 3 checks, 0 failed\n'
        return 0 ;;
    r97)
        printf 'refused: sudo resolves to [function ], not the shim -- this run was not started\n'
        return 97 ;;
    many)
        for i in $(seq 1 45); do printf '  FAILED   check %s\n             no match for: [x%s]\n' "$i" "$i"; done
        printf '\nRan 45 checks, 45 failed\n'
        return 1 ;;
    short)
        printf '  ok       a check that held\n\nRan 2 checks, 0 failed\n'
        return 0 ;;
    noran)
        printf '  ok       a check that held\n'
        return 0 ;;
    five)
        printf '  ok       the named check\n'
        for i in 1 2 3 4 5; do printf '  FAILED   other check %s\n             unexpected: [y%s]\n' "$i" "$i"; done
        printf '\nRan 7 checks, 5 failed\n'
        return 1 ;;
    *)
        printf 'stub: no plan for run %s\n' "$n"
        return 99 ;;
    esac
}
mutant() {
    case "$1" in
        anchor) echo "ANCHOR:0" ;;
        dead)   echo "$FIX/dead.ndt" ;;
        *)      echo "$FIX/live.ndt" ;;
    esac
}
NDT="$FIX/live.ndt"
ENVSH

LABEL="C-probe: the control under test"
# run_plan <plan words> <script body>: OUT, RC, RUNS, SEEN (per call: <CONTROL lines>/<run-1 detail lines>)
run_plan() {
    printf '%s\n' $1 > "$STUB/plan"
    echo 0 > "$STUB/count"; : > "$STUB/seen"; : > "$STUB/out.txt"
    { cat "$FIX/env.sh" "$FIX/funcs.sh"; printf '%s\n' "$2"; } > "$FIX/run.sh"
    STUB="$STUB" FIX="$FIX" bash "$FIX/run.sh" > "$STUB/out.txt" 2>&1; RC=$?
    OUT="$(cat "$STUB/out.txt")"
    RUNS="$(cat "$STUB/count")"
    SEEN="$(tr '\n' ' ' < "$STUB/seen" | sed 's/ $//')"
}
baseline() { run_plan "$1" "$(cat "$FIX/baseline.sh"; echo 'echo AFTER-BASELINE')"; }
control()  { run_plan "$1" "BASE_RAN='Ran 3 checks'; check_control \"$LABEL\" $2; echo \"COUNTS controls=\$CONTROLS red=\$CONTROLS_RED\""; }
cline()    { printf '  🔴 CONTROL %-53s (%s)' "$LABEL" "$1"; }

check "  the gate's three functions were lifted" "3" \
      "$(/usr/bin/grep -cE '^(failed_detail|check_fires|check_control)\(\) \{' "$FIX/funcs.sh")"
check "  and its baseline block" "1" "$(/usr/bin/grep -c '^BASE_OUT=' "$FIX/baseline.sh")"

# ==============================================================================================
section "1. a red baseline"
# ==============================================================================================
baseline "red"
check "  the baseline is run once"                       "1" "$RUNS"
check "🔴 the gate refuses with exit 2"                  "2" "$RC"
has   "🔴 the FAILED line"                               "               FAILED   the named check" "$OUT"
has_block "🔴 and both of check's detail lines"          "                          expected: [0]
                          actual:   [run-1]" "$OUT"
check "🔴 the refusal is the last line, after the detail" \
      "refused: baseline is not green -- mutations would prove nothing" "$(tail -1 <<<"$OUT")"
hasnt "  the mutations do not start"                     "AFTER-BASELINE" "$OUT"

baseline "many"
check "🔴 40 FAILED checks of 45 are printed"            "40" "$(count_re '^               FAILED   check ' "$OUT")"
has   "🔴 and the cut is counted"                        "               ... 5 more failed check(s) left out (cap 40)" "$OUT"
check "  still exit 2"                                   "2" "$RC"

baseline "r97"
check "  a baseline that was not started: exit 4"        "4" "$RC"
check "  with the lines it has always printed" \
      "baseline (must be green before any mutation):
  refused: sudo resolves to [function ], not the shim -- this run was not started
refused: the baseline run could have reached the real sudo -- nothing was run" "$OUT"

baseline "green"
check "  a green baseline is run once"                   "1" "$RUNS"
check "  and prints what it always printed" \
      "baseline (must be green before any mutation):
  Ran 3 checks, 0 failed

AFTER-BASELINE" "$OUT"

# ==============================================================================================
section "2. a control red on both runs"
# ==============================================================================================
control "red red" live
check "🔴 the suite was run twice"                       "2" "$RUNS"
check "🔴 one CONTROL result line"                       "1" "$(count_re '^  🔴 CONTROL ' "$OUT")"
has   "🔴 it is the first run's result"                  "$(cline 'went RED on its first run, exit 1; the suite is run once more')" "$OUT"
check "🔴 it and run 1's detail were printed before the second run started" "0/0 1/1" "$SEEN"
has   "  run 1's detail"                                 "                          actual:   [run-1]" "$OUT"
has   "  run 2's detail"                                 "                          actual:   [run-2]" "$OUT"
has   "  each run is headed with its exit code"          "             run 2 of 2: exit 1" "$OUT"
has   "🔴 the closing line says red twice"               "             red twice: both suite runs failed" "$OUT"
hasnt "  the words about any edit are gone"              "reddens for any edit" "$OUT"
has   "🔴 CONTROLS_RED counts it once"                   "COUNTS controls=1 red=1" "$OUT"

# ==============================================================================================
section "3. a control red on the first run and green on the second"
# ==============================================================================================
control "red green" live
check "🔴 the suite was run twice"                       "2" "$RUNS"
check "🔴 one CONTROL result line"                       "1" "$(count_re '^  🔴 CONTROL ' "$OUT")"
has   "🔴 it is the first run's result"                  "$(cline 'went RED on its first run, exit 1; the suite is run once more')" "$OUT"
check "🔴 it and run 1's detail were printed before the second run started" "0/0 1/1" "$SEEN"
has   "  the green run's summary"                        "             Ran 3 checks, 0 failed" "$OUT"
has   "🔴 the closing line says red once of two runs"    "             red once of two runs: the second was green; still a red control" "$OUT"
has   "🔴 CONTROLS_RED counts it once"                   "COUNTS controls=1 red=1" "$OUT"

control "red r97" live
check "  a second run that was not started"              "2" "$RUNS"
has   "  says so"                                        "             the second run was not started: sudo did not resolve to the shim" "$OUT"
hasnt "  and is not called red"                          "red twice" "$OUT"

# ==============================================================================================
section "4. not run again"
# ==============================================================================================
control "green" live
check "  a green control is run once"                    "1" "$RUNS"
check "  with the line it has always printed" \
      "$(printf '  control  %-56s (stayed green, as it must)' "$LABEL")
COUNTS controls=1 red=0" "$OUT"

control "r97 r97" live
check "🔴 a control whose first run exits 97 is run once" "1" "$RUNS"
check "🔴 its one CONTROL line says the run was not started" \
      "$(cline 'its run was not started: sudo did not resolve to the shim')" "$(/usr/bin/grep '^  🔴 CONTROL ' <<<"$OUT")"
hasnt "🔴 the old words about any edit are not printed"   "reddens for any edit" "$OUT"
has   "  and counted red once"                           "COUNTS controls=1 red=1" "$OUT"

control "short" live
check "🔴 a control that exits 0 on a short run is run once" "1" "$RUNS"
check "🔴 it is a red CONTROL line, not green" \
      "$(cline 'the run did not finish: "Ran 2 checks" vs baseline "Ran 3 checks"')" "$(/usr/bin/grep '^  🔴 CONTROL ' <<<"$OUT")"
hasnt "🔴 it does not say it stayed green"                "stayed green" "$OUT"
has   "🔴 and counted red once"                           "COUNTS controls=1 red=1" "$OUT"

control "noran" live
check "  a control that exits 0 with no count is run once" "1" "$RUNS"
check "🔴 its line shows the missing count" \
      "$(cline 'the run did not finish: "" vs baseline "Ran 3 checks"')" "$(/usr/bin/grep '^  🔴 CONTROL ' <<<"$OUT")"
has   "🔴 counted red once"                               "COUNTS controls=1 red=1" "$OUT"

control "red red" anchor
check "🔴 an anchor that is not unique: not run"         "0" "$RUNS"
has   "  its line"                                       "$(cline 'anchor occurrences: 0, expected 1')" "$OUT"

control "red red" dead
check "🔴 a control that does not parse: not run"        "0" "$RUNS"
has   "  its line"                                       "$(cline 'the control does not PARSE -- it is not behaviour-preserving')" "$OUT"

# ==============================================================================================
section "5. a check_fires survivor red on other checks"
# ==============================================================================================
run_plan "five" "BASE_RAN='Ran 7 checks'; check_fires \"M-probe: the mutation under test\" m1 \"the named check\""
check "  run once"                                       "1" "$RUNS"
has   "  its SURVIVED line"                              "(red, but NOT on every named check)" "$OUT"
check "  the first 3 FAILED checks"                      "3" "$(count_re '^               FAILED   other check ' "$OUT")"
has   "🔴 each with its detail"                          "                          unexpected: [y3]" "$OUT"
hasnt "  not the fourth"                                 "other check 4" "$OUT"

printf '\n'
echo "Ran $((PASS+FAIL)) checks, $FAIL failed"
(( FAIL == 0 ))
