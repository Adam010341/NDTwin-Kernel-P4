#!/usr/bin/env bash
#
# Tests for the unit-test lane's mutation-gate anchor step (l1_check_gate_anchors in
# tools/test_workflow/l1_unit_tests.sh) and the setting that chooses how it counts.
#
# [Co-developed with claude code -- Adam]
#
# The mutation gates in tests/shell are an optional, deeper check. The lane runs the anchor checker
# (tests/shell/check_gate_anchors.py) on every run, but by default it only reports what the checker
# found: a refactor that moves anchored text must not turn the lane, or CI, red for someone who never
# runs the gates. NDTWIN_GATE_ANCHORS chooses:
#   report (also unset or empty)  report; never counts as a lane failure
#   strict                        a non-zero exit of the checker fails the lane
#   off                           the checker is not run
#   anything else                 said to be not understood, then checked strictly
#
# Every case runs the lane's own function over a sandbox tree whose check_gate_anchors.py is a stub:
# the stub's output and exit code are the case, and it leaves a file beside itself when it runs, so
# "the checker was not invoked" is observed rather than assumed.
#
# No fabric, no lab claim, no build: NDTWIN_L1_LIB_ONLY=1 stops l1_unit_tests.sh above its first side
# effect, and every fixture lives in a mktemp sandbox. Needs python3 (standard library only).

set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DRIVER="${L1_DRIVER:-$HERE/../../tools/test_workflow/l1_unit_tests.sh}"

[[ -f "$DRIVER" ]] || { echo "  FAILED   no driver at $DRIVER"; echo "Ran 1 checks, 1 failed"; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "  FAILED   no python3"; echo "Ran 1 checks, 1 failed"; exit 1; }

# shellcheck source=/dev/null
if ! NDTWIN_L1_LIB_ONLY=1 source "$DRIVER" >/dev/null 2>&1 || ! declare -F l1_check_gate_anchors >/dev/null; then
    echo "  FAILED   l1_unit_tests.sh does not expose l1_check_gate_anchors under NDTWIN_L1_LIB_ONLY=1"
    echo "Ran 1 checks, 1 failed"
    exit 1
fi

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
# has <what> <pattern> <text> / hasnt <what> <pattern> <text> -- extended regex, over the whole text.
has() {
    if grep -qE -- "$2" <<<"$3"; then check "$1" yes yes; else check "$1" "a line matching /$2/" "$3"; fi
}
hasnt() {
    if grep -qE -- "$2" <<<"$3"; then check "$1" "no line matching /$2/" "$3"; else check "$1" yes yes; fi
}
# hasf <what> <string> <text> -- a fixed string, for text such as a path that must not be read as a regex.
hasf() {
    if grep -qF -- "$2" <<<"$3"; then check "$1" yes yes; else check "$1" "a line containing '$2'" "$3"; fi
}

T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
REPO="$T/repo"
mkdir -p "$REPO/tests/shell"
STUB="$REPO/tests/shell/check_gate_anchors.py"
MARK="$REPO/tests/shell/stub-ran"
LOG="$T/l1_gate_anchors.log"

# stub <exit code> <stdout text> -- the checker this case sees. It records its arguments in $MARK.
# An exit code of "crash" makes it raise before printing any summary.
stub() {
    local code="$1" text="$2"
    rm -f "$MARK"
    python3 - "$STUB" "$code" "$text" <<'PY'
import sys
path, code, text = sys.argv[1], sys.argv[2], sys.argv[3]
body = ["import os, sys",
        "open(os.path.join(os.path.dirname(os.path.abspath(__file__)), 'stub-ran'), 'w')"
        ".write(' '.join(sys.argv[1:]))"]
if code == "crash":
    body.append("raise RuntimeError('stub checker crashed before its summary')")
else:
    body.append("sys.stdout.write(%r)" % text)
    body.append("sys.exit(%d)" % int(code))
open(path, "w").write("\n".join(body) + "\n")
PY
}

OUT=""; RC=""
# run_fn <args...> -- call the lane's function; its output in OUT, its return code in RC.
run_fn() {
    OUT="$(l1_check_gate_anchors "$@" 2>&1)"
    RC=$?
}
ran_stub() { [[ -f "$MARK" ]] && echo yes || echo no; }

OK_TEXT=$'grid\n\n166/166 cells ok  (0 not ok, of which 0 were NOT CHECKED AT ALL)\n'
NOTOK_TEXT=$'grid\n--- broken anchors ---\n\n163/166 cells ok  (3 not ok, of which 0 were NOT CHECKED AT ALL)\n'
BLIND_TEXT=$'grid\n\n160/166 cells ok  (6 not ok, of which 2 were NOT CHECKED AT ALL)\n\n--- UNPARSED mutation constructs (NOT checked -- this is not a pass) ---\n  x\n'
BLIND1_TEXT=$'grid\n\n164/166 cells ok  (2 not ok, of which 2 were NOT CHECKED AT ALL)\n'

unset NDTWIN_GATE_ANCHORS

echo "=== report (the default) ==="

stub 0 "$OK_TEXT"
run_fn "$REPO" "$LOG" report
check "report, checker exits 0: returns 0" 0 "$RC"
check "report, checker exits 0: the ok line with the count" "gate anchors ok  (166/166 cells ok)" "$OUT"
check "report, checker exits 0: the checker was given HEAD" "HEAD" "$(cat "$MARK" 2>/dev/null)"

stub 1 "$NOTOK_TEXT"
run_fn "$REPO" "$LOG" report
check "report, 3 cells not ok: returns 0 (the lane does not count it)" 0 "$RC"
check "report, 3 cells not ok: one line" 1 "$(wc -l <<<"$OUT")"
has   "report, 3 cells not ok: names the count" '3 of 166 cells not ok' "$OUT"
has   "report, 3 cells not ok: says the check is optional" 'optional' "$OUT"
has   "report, 3 cells not ok: says it did not fail the lane" 'did not fail the lane' "$OUT"
has   "report, 3 cells not ok: says it matters only to someone who runs the gates" 'only .*runs? the mutation gates' "$OUT"
hasf  "report, 3 cells not ok: names the log" "$LOG" "$OUT"
has   "report, 3 cells not ok: says how to make it strict" 'NDTWIN_GATE_ANCHORS=strict' "$OUT"
hasnt "report, 3 cells not ok: cannot be read as a pass" 'gate anchors ok|PASS' "$OUT"
hasnt "report, 3 cells not ok: cannot be read as a failure" 'FAIL' "$OUT"
has   "report, 3 cells not ok: the checker's output is in the log" '^163/166 cells ok' "$(cat "$LOG")"

stub 2 "$BLIND_TEXT"
run_fn "$REPO" "$LOG" report
check "report, checker exit 2 (could not read a gate): returns 0" 0 "$RC"
has   "report, checker exit 2: says it could not check" 'could not check' "$OUT"
hasf  "report, checker exit 2: the count of cells not ok, and how many of them were not checked" \
      '(exit 2; 6 of 166 cells not ok, 2 of them NOT CHECKED AT ALL)' "$OUT"
has   "report, checker exit 2: says optional and did not fail the lane" 'optional.*did not fail the lane' "$OUT"
has   "report, checker exit 2: says how to make it strict" 'NDTWIN_GATE_ANCHORS=strict' "$OUT"
hasnt "report, checker exit 2: does not read as a count of broken anchors only" 'cells not ok --' "$OUT"
hasnt "report, checker exit 2: cannot be read as a pass or a failure" 'gate anchors ok|PASS|FAIL' "$OUT"

stub 1 "$BLIND1_TEXT"
run_fn "$REPO" "$LOG" report
check "report, exit 1 with cells NOT CHECKED AT ALL: returns 0" 0 "$RC"
has   "report, exit 1 with cells NOT CHECKED AT ALL: says it could not check them" \
      'could not check.*\(exit 1; 2 of 166 cells not ok, 2 of them NOT CHECKED AT ALL\)' "$OUT"

stub crash ""
run_fn "$REPO" "$LOG" report
check "report, checker crashes with no summary: returns 0" 0 "$RC"
has   "report, checker crashes: says it could not check" 'could not check' "$OUT"
has   "report, checker crashes: says it stopped without a result, with its exit code" 'without a result \(exit 1\)' "$OUT"
hasf  "report, checker crashes: names the log" "$LOG" "$OUT"
has   "report, checker crashes: says the check is optional and did not fail the lane" \
      'optional.*did not fail the lane' "$OUT"
hasf  "report, checker crashes: says how to make it strict" 'NDTWIN_GATE_ANCHORS=strict' "$OUT"
hasnt "report, checker crashes: cannot be read as a pass or a failure" 'gate anchors ok|PASS|FAIL' "$OUT"

echo
echo "=== strict: today's behaviour ==="

stub 1 "$NOTOK_TEXT"
run_fn "$REPO" "$LOG" strict
check "strict, checker exits 1: returns 1 (the lane counts a failure)" 1 "$RC"
check "strict, checker exits 1: the red line" "gate anchors FAILED (see $LOG)" "$(head -1 <<<"$OUT")"
has   "strict, checker exits 1: the summary line under it, indented" '^  163/166 cells ok' "$OUT"
hasnt "strict, checker exits 1: no advisory wording" 'optional' "$OUT"

stub crash ""
run_fn "$REPO" "$LOG" strict
check "strict, checker crashes: returns 1" 1 "$RC"
has   "strict, checker crashes: the red line" '^gate anchors FAILED' "$OUT"

stub 2 "$BLIND_TEXT"
run_fn "$REPO" "$LOG" strict
check "strict, checker exit 2 (could not read a gate): returns 1" 1 "$RC"
check "strict, checker exit 2: the red line" "gate anchors FAILED (see $LOG)" "$(head -1 <<<"$OUT")"
has   "strict, checker exit 2: the count line under it, indented" '^  160/166 cells ok' "$OUT"
hasnt "strict, checker exit 2: no advisory wording" 'optional' "$OUT"

stub 0 "$OK_TEXT"
run_fn "$REPO" "$LOG" strict
check "strict, checker exits 0: returns 0" 0 "$RC"
check "strict, checker exits 0: the ok line" "gate anchors ok  (166/166 cells ok)" "$OUT"

echo
echo "=== off ==="

stub 1 "$NOTOK_TEXT"
run_fn "$REPO" "$LOG" off
check "off: returns 0" 0 "$RC"
check "off: the checker is not invoked" no "$(ran_stub)"
check "off: one line" 1 "$(wc -l <<<"$OUT")"
has   "off: says it was skipped by request" 'skipped.*NDTWIN_GATE_ANCHORS=off' "$OUT"

echo
echo "=== a value the lane does not know ==="

stub 1 "$NOTOK_TEXT"
run_fn "$REPO" "$LOG" lenient
check "unknown value, checker exits 1: returns 1 (checked strictly)" 1 "$RC"
has   "unknown value: says the value is not understood" "NDTWIN_GATE_ANCHORS='lenient' is not understood" "$OUT"
has   "unknown value: says it checks strictly" 'checking strictly' "$OUT"
has   "unknown value, checker exits 1: the red line" '^gate anchors FAILED' "$OUT"
check "unknown value: the checker was invoked" yes "$(ran_stub)"

stub 2 "$BLIND_TEXT"
run_fn "$REPO" "$LOG" lenient
check "unknown value, checker exit 2: returns 1 (checked strictly)" 1 "$RC"
has   "unknown value, checker exit 2: the red line" '^gate anchors FAILED' "$OUT"
has   "unknown value, checker exit 2: the count line under it, indented" '^  160/166 cells ok' "$OUT"

stub 0 "$OK_TEXT"
run_fn "$REPO" "$LOG" STRICT
check "unknown value (wrong case), checker exits 0: returns 0" 0 "$RC"
has   "unknown value (wrong case): still says it is not understood" "'STRICT' is not understood" "$OUT"

echo
echo "=== the setting is read from the environment ==="

stub 1 "$NOTOK_TEXT"
run_fn "$REPO" "$LOG"
check "unset NDTWIN_GATE_ANCHORS, checker exits 1: returns 0 (report)" 0 "$RC"
has   "unset NDTWIN_GATE_ANCHORS: the advisory line" '3 of 166 cells not ok.*optional' "$OUT"

stub 1 "$NOTOK_TEXT"
run_fn "$REPO" "$LOG" ""
check "an empty setting, checker exits 1: returns 0 (report)" 0 "$RC"

stub 1 "$NOTOK_TEXT"
OUT="$(NDTWIN_GATE_ANCHORS= l1_check_gate_anchors "$REPO" "$LOG" 2>&1)"; RC=$?
check "NDTWIN_GATE_ANCHORS set but empty in the environment, checker exits 1: returns 0 (report)" 0 "$RC"
has   "NDTWIN_GATE_ANCHORS set but empty: the advisory line" '3 of 166 cells not ok.*optional' "$OUT"

stub 1 "$NOTOK_TEXT"
OUT="$(NDTWIN_GATE_ANCHORS=off l1_check_gate_anchors "$REPO" "$LOG" strict 2>&1)"; RC=$?
check "argument strict over environment off: the checker is invoked" yes "$(ran_stub)"
check "argument strict over environment off, checker exits 1: returns 1" 1 "$RC"

stub 1 "$NOTOK_TEXT"
OUT="$(NDTWIN_GATE_ANCHORS=strict l1_check_gate_anchors "$REPO" "$LOG" 2>&1)"; RC=$?
check "NDTWIN_GATE_ANCHORS=strict in the environment: returns 1" 1 "$RC"

stub 1 "$NOTOK_TEXT"
OUT="$(NDTWIN_GATE_ANCHORS=off l1_check_gate_anchors "$REPO" "$LOG" 2>&1)"; RC=$?
check "NDTWIN_GATE_ANCHORS=off in the environment: the checker is not invoked" no "$(ran_stub)"

echo
echo "=== the lane's wiring ==="

# The step calls the function, counts a failure only on its return code, and nothing else in the lane
# runs the checker on its own.
check "the lane runs check_gate_anchors.py in one place only" 1 \
    "$(grep -cE 'check_gate_anchors\.py" HEAD' "$DRIVER")"
check "the lane's step calls l1_check_gate_anchors and counts only its return code" 1 \
    "$(grep -cxE '[[:space:]]*l1_check_gate_anchors "\$KERNEL_DIR" "\$GATE_ANCHORS_LOG" \|\| FAILURES=\$\(\(FAILURES \+ 1\)\)' "$DRIVER")"

# The advisory and skipped lines are lane output, not a suite summary: the lane's own scorer must not
# read them as a count of tests, and its failure-detail grep must not pick them up.
stub 1 "$NOTOK_TEXT"
run_fn "$REPO" "$LOG" report
printf '%s\n' "$OUT" >"$T/advisory.log"
check "the advisory line scores as no summary in shell_summary" "0 0" "$(shell_summary "$T/advisory.log")"
check "the advisory line is no failure detail" "" "$(l1_failure_detail "$T/advisory.log" sh)"
run_fn "$REPO" "$LOG" off
printf '%s\n' "$OUT" >"$T/skipped.log"
check "the skipped line scores as no summary in shell_summary" "0 0" "$(shell_summary "$T/skipped.log")"
check "the skipped line is not a SKIP: line" 0 "$(grep -cE '^[[:space:]]*SKIP:' "$T/skipped.log")"

echo
echo "Ran $((PASS + FAIL)) checks, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
