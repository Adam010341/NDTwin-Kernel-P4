#!/usr/bin/env bash
#
# L1: kernel unit tests.
#
# Runs the gtest binaries two ways, because either alone can lie:
#
#   ctest            -- gtest_discover_tests registers one ctest case per TEST_F, each
#                       running in its own process with --gtest_filter=Suite.Test. That
#                       isolation means any problem which only occurs when several suites
#                       share a process simply never happens, so ctest reports green.
#   direct execution -- the whole binary in one process, which is where cross-test
#                       interference shows up: static init, singletons, global registries,
#                       state a suite leaves behind.
#
# Measured with the Logger::init double-registration bug present:
#   --gtest_filter=P4RoutingStrategyTest.Install...  exit=0 ran=1  passed=1  skipped=0
#   whole binary                                     exit=1 ran=12 passed=10 skipped=2
#   ctest                                            100% tests passed, 0 failed out of 12
#
# Note the first line: under ctest those tests genuinely run and genuinely pass. ctest is
# not swallowing a failure -- it never creates the condition that fails.
#
# Additionally asserts that the number of tests that actually RAN matches the number
# discovered. A SKIPPED test is not a passing test.
#
# Also runs the P4 proxy's Python tests, since half the P4 path lives there: the sFlow emitter
# and the clone session are Python, and the C++ suite cannot reach them. A skipped Python test
# is treated the same way as a skipped gtest one -- reported, not counted as a pass -- except
# where this run can see for itself that a prerequisite is missing, which is a real environment
# limitation rather than a broken test. There are exactly two such prerequisites and the run
# computes both: an interpreter carrying the P4Runtime protobufs ($PY_P4), and the compiled P4
# artefacts that l0_build_check.sh writes to $P4_BUILD_DIR. Anything else that skips fails,
# whether the whole file skipped or one test in it -- with one stated exception: tools/p4_exercise/tests
# is in this lane too, and a test in it that skips for want of a local P4 tutorial tool (a tutorials
# checkout, p4c-bm2-ss, the p4dev venv) is reported PROVED LESS, not failed, provided its skip reason
# names NDTWIN_TUTORIALS_DIR, NDTWIN_P4C or NDTWIN_P4DEV_VENV; a skip with no such reason fails the file,
# and so does a p4_exercise file in which every test skipped (l1_exercise_verdict). For that file set the
# lane reads the skip reason; it does not probe the machine. One consequence: test_thrift_cli.py skips one
# test when it runs as root (it cannot make a file unreadable to root), and that skip names no tool, so the
# lane is red when run as root, for instance in a default Docker container.
#
# [Co-developed with claude code -- Adam]
# That last clause used to be false for a strict subset of skips. The all-skipped branch below
# did the work described here, but a file where *some* tests skipped printed
# "PASS N ran, M skipped" and exited 0 -- so the same condition that is a hard FAIL on the
# gtest side was a pass on this side, and a test that quietly started skipping itself (an
# ImportError guard that begins triggering is the easy way) cost the run nothing. The subset
# case is the more dangerous one, too: an all-skipped file is at least conspicuous.
#
# Usage:
#   ./l1_unit_tests.sh              # configure if needed, build, run both ways
#   ./l1_unit_tests.sh --no-build   # assume the build is current
#
# NDTWIN_GATE_ANCHORS=strict makes a mutation-gate anchor that no longer resolves fail the lane; by
# default (report) the lane only reports it, and off skips that check (l1_check_gate_anchors).
#
# [Co-developed with claude code -- Adam]

set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=components.env
source "$HERE/components.env"

if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
    R=$'\033[31m'; G=$'\033[32m'; Y=$'\033[33m'; D=$'\033[2m'; N=$'\033[0m'
else
    R=''; G=''; Y=''; D=''; N=''
fi

# --- scoring the kernel-side lane ------------------------------------------------
# [Co-developed with claude code -- Adam]
# Defined up here, above the build, so tests/shell/test_l1_shell_scoring.sh can source this
# file with NDTWIN_L1_LIB_ONLY=1 and drive the scorer on fixtures without configuring cmake or
# touching the lab. A scorer reachable only by running the whole lane is a scorer nobody ever
# watches go red -- which is how the defect below survived: it was wrong for five suites for as
# long as those suites have existed, and the lane it broke is the thing that would have said so.

# shell_summary <log> -- echo "<ran> <failed>" for a tests/shell harness log.
#
# tests/shell does not use unittest, and only some of it ever printed unittest's vocabulary. The
# suites there end in one of three summary lines (counts as of 2026-09-02, 17 suites):
#
#   A   Ran 60 checks, all passed   /   Ran 6 checks, 0 failed        (12 suites)
#   B   12 passed, 0 failed             (optionally indented)         (4 suites)
#   C   ===== 34 check(s): 34 ok, 0 FAILED =====                      (1 suite)
#
# Scoring form A alone is what made L1 red on a green tree on 2026-09-02:
# five suites exited 0 with every check ok and
# were each counted as a problem group, so local_ci.sh reported the project broken.
#
# 🔴 What this must never do is answer "passed" for a log it does not understand. No recognised
# summary echoes "0 0", and 0 is a FAILURE in l1_lane_verdict below -- the same verdict as an
# explicit "Ran 0 checks" or "0 passed, 0 failed". "The suite asserted nothing" and "the suite
# asserted N things and they held" stay different facts and only the second is a pass. That is
# the distinction the whole count exists for: a harness whose cases sit under a guard that
# quietly stops matching runs zero of them and still exits 0, and the count is what catches it.
shell_summary() {
    awk '
        # The k-th run of digits on the line, or -1 if there are fewer than k.
        function numat(s, k,   n, t, i, j) {
            n = split(s, t, /[^0-9]+/)
            i = 0
            for (j = 1; j <= n; j++)
                if (t[j] != "") { i++; if (i == k) return t[j] + 0 }
            return -1
        }
        # A. The failed count is the SECOND number; "all passed" carries no second number.
        /^[[:space:]]*Ran [0-9]+ check/ {
            ran = numat($0, 1)
            failed = ($0 ~ /all passed/) ? 0 : numat($0, 2)
            if (failed < 0) failed = 0
            next
        }
        # B. Anchored at both ends: a check whose NAME quotes this shape is output, not a
        #    summary, and counting it would invent tests that never ran.
        /^[[:space:]]*[0-9]+ passed, [0-9]+ failed[[:space:]]*$/ {
            failed = numat($0, 2); ran = numat($0, 1) + failed
            next
        }
        # C. "===== N check(s): P ok, F FAILED =====".
        /^[[:space:]]*=+ [0-9]+ check\(s\): [0-9]+ ok, [0-9]+ FAILED =+[[:space:]]*$/ {
            ran = numat($0, 1); failed = numat($0, 3)
            next
        }
        # Last summary on the log wins, as `tail -1` did. Absent one, ran stays 0.
        END { printf "%d %d\n", ran + 0, failed + 0 }
    ' "$1"
}

# l1_lane_verdict <rc> <ran> <failed> <skipped> [<excuse> [<hosted>]] -- one token for what the
# lane should print.
#
# The order is the one this lane has always used, and each step is load-bearing:
#   FAIL-RC        the harness itself said no.
#   DECLARED-SKIP  it skipped, <excuse> -- from l1_skip_excuse, never from the file's own words --
#                  names a need the file declared and this machine lacks, <hosted> is 1 (a hosted
#                  CI runner, l1_hosted_runner), and no check failed. Not a pass and not a failure:
#                  counted apart and listed at the end. After FAIL-RC, so an excuse can never cover
#                  a harness that said no; and a failed count vetoes it here, not only the text
#                  grep in l1_skip_excuse, so a suite that spells its red lines differently is
#                  still caught.
#   FAIL-SKIP      before NO-TESTS-RAN, because a shell suite that skips exits before printing
#                  a summary; scored the other way round the real reason is lost.
#   NO-TESTS-RAN   nothing was collected, or nothing this lane can read. Never a pass.
#   FAIL-CHECKS    exit 0 over a summary line that says checks failed. Cannot turn a red run
#                  green; it only refuses to believe a green exit code over its own numbers.
#   PASS
l1_lane_verdict() {
    local rc="$1" ran="$2" failed="$3" skipped="$4" excuse="${5:-}" hosted="${6:-0}"
    if   [[ "$rc"      -ne 0 ]]; then echo FAIL-RC
    elif [[ "$skipped" -gt 0 && -n "$excuse" && "$hosted" == 1 && "$failed" -eq 0 ]]; then echo DECLARED-SKIP
    elif [[ "$skipped" -gt 0 ]]; then echo FAIL-SKIP
    elif [[ "$ran"     -eq 0 ]]; then echo NO-TESTS-RAN
    elif [[ "$failed"  -gt 0 ]]; then echo FAIL-CHECKS
    else                              echo PASS
    fi
}

# l1_failure_detail <log> <kind> -- the lines the lane prints under a FAIL-RC suite.
# [Co-developed with claude code -- Adam]
#
# Every suite's first eight lines that look like a failure, as before. For a SHELL suite each of them
# is followed by the lines directly after it that begin with 13 spaces: that is how `check`, `has`,
# `hasnt` and the knob cells of test_ndt_app_package.sh indent what a failed check saw (expected,
# actual, the value read, the output of the command under test). Without them a failure that is only
# in a CI log names the cell and nothing about why. The block is capped at 120 lines per suite, and
# a cut prints one line saying how many lines were left out. A Python suite (unittest's output) keeps
# exactly the lines it printed before. The caller indents every line it prints.
l1_failure_detail() {
    local log="$1" kind="$2"
    if [[ "$kind" != sh ]]; then
        grep -E "^(FAIL|ERROR):|AssertionError|FAILED " "$log" | head -8
        return 0
    fi
    awk -v cap=120 -v maxhits=8 -v indent='             ' '
        function emit(l) { if (shown < cap) { print l; shown++ } else left++ }
        substr($0, 1, 13) == indent && cont { emit($0); next }
        /^(FAIL|ERROR):|AssertionError|FAILED / && hits < maxhits { hits++; cont = 1; emit($0); next }
        { cont = 0 }
        END { if (left > 0) printf "... %d more line(s) of failure detail left out (cap %d)\n", left, cap }
    ' "$log"
}

# l1_exercise_verdict <unittest -v log> <rc> -- echo "<VERDICT> <ran> <skipped> <tool_skipped>" for one
# tools/p4_exercise/tests file.
# [Co-developed with claude code -- Adam]
#
# Unlike the p4_proxy files, whose partial skips are excused by two things this run computes about the
# machine, a p4_exercise skip is excused by what its REASON says: the tests there skip only when a local
# P4 tutorial tool is missing, and each such skip names the variable that points at the tool
# (NDTWIN_TUTORIALS_DIR, NDTWIN_P4C or NDTWIN_P4DEV_VENV). The lane does not probe those tools; it reads the
# reason unittest printed. So a skip whose reason names none of them is a failure, which is what stops a
# test that starts skipping for some other reason from being excused for ever.
#
#   FAIL-RC           the file exited non-zero.
#   FAIL-ALL-SKIPPED  something skipped and nothing passed: a skip-only file (including a setUpClass or
#                     setUpModule SkipTest, which unittest reports as "Ran 0 tests / OK (skipped=1)") asserted nothing.
#   FAIL-NO-TESTS     nothing was collected and nothing skipped. For these files that is a failure, not a note.
#   FAIL-UNRELATED    more skips than skips that name a tool.
#   PROVED-LESS       every skip names a tool; the rest ran and passed.
#   PASS
#
# Counts, all from the log: skipped is the larger of the number of "... skipped" lines (the reason is on the
# same line, in single quotes, or in double quotes when it holds an apostrophe; a test with a docstring prints
# the docstring and then "... skipped" on the next line) and unittest's "(skipped=N)"; tool_skipped is the
# number of those lines whose reason names one of the three variables; a pass is a "... ok" line or an
# "ok" line on its own (a test that logged before it finished), or "expected failure".
l1_exercise_verdict() {
    local log="$1" rc="$2" ran skipped summary tool_skipped passed
    ran=$(grep -oE '^Ran [0-9]+ test' "$log" | tail -1 | grep -oE '[0-9]+')
    skipped=$(grep -cE '\.\.\. skipped' "$log")
    summary=$(grep -oE '\(skipped=[0-9]+' "$log" | tail -1 | grep -oE '[0-9]+')
    tool_skipped=$(grep -cE "\.\.\. skipped ['\"].*(NDTWIN_TUTORIALS_DIR|NDTWIN_P4C|NDTWIN_P4DEV_VENV)" "$log")
    passed=$(grep -cE '(\.\.\. |^)(ok|expected failure)$' "$log")
    ran=${ran:-0}
    [[ -n "$summary" && "$summary" -gt "$skipped" ]] && skipped="$summary"
    local v
    if   [[ "$rc" -ne 0 ]];                                  then v=FAIL-RC
    elif [[ "$skipped" -gt 0 && "$passed" -eq 0 ]];          then v=FAIL-ALL-SKIPPED
    elif [[ "$ran" -eq 0 ]];                                 then v=FAIL-NO-TESTS
    elif [[ "$skipped" -gt "$tool_skipped" ]];               then v=FAIL-UNRELATED
    elif [[ "$skipped" -gt 0 ]];                             then v=PROVED-LESS
    else                                                          v=PASS
    fi
    echo "$v $ran $skipped $tool_skipped"
}

# --- declared skips (tests/python and tests/shell) --------------------------------
# [Co-developed with claude code -- Adam]
# 2026-09-28. Until now any skip in these two directories was FAIL-SKIP: right on the lab, where
# every prerequisite exists, and wrong on a hosted runner, which has no Ryu env and no plotting
# interpreter -- three files were red on CI for exactly that (CI run 36319541715). The p4_proxy
# section above already tells "the environment lacks X" from "the file chose not to run" by
# computing X itself; this is the same move for the kernel side.
#
# A file declares what it needs on a comment line of its own:
#
#     # NDTWIN_L1_NEEDS: ryu
#
# and the LANE decides, by probing this machine (the L1_NEED_MET assignments in the run part
# below), whether that need is met. A skip is excused only when the file declared a need, this
# machine lacks it, AND this machine is a hosted CI runner (CI or GITHUB_ACTIONS set to true). So:
#   * anywhere else -- the lab -- a declared need that is missing is still FAIL-SKIP, and the line
#     names the need. What is excused is a KIND of machine, not a machine's state: a lab that loses
#     ryu-env, or whose PY_PLOT breaks, reads red, not "L1 passed";
#   * a word the lane has no probe for excuses nothing (a typo reads as the FAIL-SKIP it is);
#   * a Python file is excused only when ALL of its tests skipped: a file that ran some of them had
#     what it needed, and a partial skip is some other skip;
#   * a shell suite that printed a FAILED check before it skipped is not excused: such a suite
#     exits 0 at its SKIP line, and the skip must not carry a red check out with it;
#   * an excused file is DECLARED-SKIP: its own line, its own count, listed again at the end, and
#     never counted as a pass.
# The lane still does not tie a skip's REASON to the need (it reads no skip message); the lab,
# where the excuse never applies, is what catches a file that skips for some other reason.

# L1_NEED_MET[<need>] -- 1 met, 0 missing. Filled by the lane's probes; a need with no entry is
# one the lane cannot probe, and excuses nothing.
declare -gA L1_NEED_MET=()

# l1_declared_needs <file> -- the needs the file declares, one per line, sorted, no duplicates.
# Only a real comment on a line of its own counts. In a .py file that is read by Python's own
# tokenizer, so a declaration inside a docstring or a string is not one; in a shell file, a line
# inside a heredoc body is not one either (the fixture a suite writes is not the suite). A .py file
# the tokenizer cannot read declares nothing, which excuses nothing.
l1_declared_needs() {
    case "$1" in
    *.py)
        python3 - "$1" 2>/dev/null <<'PY'
import io, re, sys, tokenize
pat = re.compile(r"#\s*NDTWIN_L1_NEEDS:\s*(.*)$")
src = open(sys.argv[1], encoding="utf-8", errors="replace").read()
lines = src.splitlines()
try:
    for tok in tokenize.generate_tokens(io.StringIO(src).readline):
        if tok.type != tokenize.COMMENT:
            continue
        row, col = tok.start
        if lines[row - 1][:col].strip():
            continue                            # after code on the same line: not a line of its own
        m = pat.match(tok.string)
        if m:
            print(m.group(1))
except (tokenize.TokenError, SyntaxError):
    pass
PY
        ;;
    *)
        awk '
            BEGIN { q = "\047"; opener = "<<-?[[:space:]]*[\"" q "]?[A-Za-z_][A-Za-z0-9_]*[\"" q "]?" }
            # inside a heredoc body: skip to its terminator (<<- lets the terminator be tab-indented)
            hd != "" { t = $0; if (strip) sub(/^\t+/, "", t); if (t == hd) hd = ""; next }
            /^[[:space:]]*#[[:space:]]*NDTWIN_L1_NEEDS:/ {
                d = $0; sub(/^[[:space:]]*#[[:space:]]*NDTWIN_L1_NEEDS:[[:space:]]*/, "", d); print d; next
            }
            /^[[:space:]]*#/ { next }
            # a line that opens a heredoc -- <<WORD, <<-WORD, quoted WORD -- but not <<< and not $(( a << 2 ))
            match($0, opener) && (RSTART == 1 || substr($0, RSTART - 1, 1) != "<") {
                tok = substr($0, RSTART, RLENGTH); strip = (substr(tok, 3, 1) == "-")
                sub(/^<<-?[[:space:]]*/, "", tok); gsub("[\"" q "]", "", tok); hd = tok
            }
        ' "$1"
        ;;
    esac | tr ', \t' '\n\n\n' | sed '/^$/d' | sort -u
}

# l1_hosted_runner -- echo 1 on a hosted CI runner (CI or GITHUB_ACTIONS is "true"), 0 otherwise.
# GitHub Actions sets both. The only machine a declared skip may excuse.
l1_hosted_runner() {
    [[ "${CI:-}" == true || "${GITHUB_ACTIONS:-}" == true ]] && echo 1 || echo 0
}

# l1_skip_excuse <file> <log> <py|sh> <ran> <skipped> -- echo the declared needs this machine
# lacks, space-joined; echo nothing when the skip has no excuse (see the rules above).
l1_skip_excuse() {
    local file="$1" log="$2" kind="$3" ran="${4:-0}" skipped="${5:-0}" need missing=()
    if [[ "$kind" == py && "$skipped" -ne "$ran" ]]; then return 0; fi
    if [[ "$kind" == sh ]] && grep -qE '^[[:space:]]*(FAILED|FAIL )' "$log"; then return 0; fi
    while IFS= read -r need; do
        case "${L1_NEED_MET[$need]-unprobed}" in
            0)        missing+=("$need") ;;
            unprobed) return 0 ;;
        esac
    done < <(l1_declared_needs "$file")
    (( ${#missing[@]} )) && echo "${missing[*]}"
    return 0
}

# l1_probe_py_plot <repo> -- echo 1 when the interpreter the E round's round.env names as PY_PLOT
# (its default, or the environment's) is on this machine, 0 otherwise. That is the exact question
# tests/shell/test_gate_exit_code_not_tee.sh asks before it skips, asked of the same file, so the
# two cannot drift. round.env is sourced in a subshell whose `mkdir` does nothing: the probe must
# not create the directories that file makes.
l1_probe_py_plot() {
    ( mkdir() { :; }
      # shellcheck source=/dev/null
      . "$1/doc/audit/2026-08-31_sampling-ceiling-after-merge/round.env" >/dev/null 2>&1
      [[ -x "${PY_PLOT:-}" || -f "${PY_PLOT:-}" ]] ) && echo 1 || echo 0
}

# l1_check_test_tmpdirs <repo> <log> -- run that repo's temp-path scanner and report it.
# Echoes the lane's line(s); returns 0 when the tree is clean, 1 otherwise.
#
# [Co-developed with claude code -- Adam]
# 2026-09-08. tests/shell/check_test_tmpdirs.py asks whether any test CREATES a
# temp path whose name is the same string in every process. ctest gives every test its own
# process, so a constant path -- or a counter that restarts at 0 in each of them -- is a race
# that is green at -j1, red at -j2 only sometimes, and red in a DIFFERENT test each time, which
# is how it gets filed as "just re-run it". Measured 2026-09-06; c3d99d00 fixed six
# fixtures by hand and this is what stops the seventh. It reads files and builds nothing, so it
# belongs beside the anchor check rather than behind the build.
#
# 🔴 THREE outcomes, not two, and that is the whole reason this is a function rather than three
# lines inline. rc 2 means the scanner could not READ some file -- a string that never closed, a
# heredoc with no terminator -- and a file nobody could read is not a file with nothing in it.
# Three parser bugs while that tool was being written each made whole REAL files scan green and
# print exactly what a clean tree prints. So rc 2 is red, like rc 1, but it must not say the same
# thing: one means "a test names a path it shares", the other means "this gate went blind".
# FIXED-ISSUES L-3 is the same lesson from check_gate_anchors.py's side.
#
# Takes the repo as an argument so the scanner and the tree it scans move together: that is what
# lets this function be driven over a sandbox tree, which is the only way anyone sees its two red
# branches without breaking the real one.
l1_check_test_tmpdirs() {
    local repo="$1" log="$2" rc
    python3 "$repo/tests/shell/check_test_tmpdirs.py" --repo "$repo" >"$log" 2>&1
    rc=$?
    case "$rc" in
    0)  echo "${G}test temp paths ok${N}  ${D}($(tail -1 "$log"))${N}"
        return 0
        ;;
    1)  echo "${R}test temp paths FAILED${N} — a test creates a temp path that is the same in" \
             "every process (see $log)"
        grep -E '^[^ ].*:[0-9]+: ' "$log" | head -10 | sed 's/^/  /'
        return 1
        ;;
    *)  echo "${R}test temp paths NOT CHECKED${N} — the scanner could not READ some of the" \
             "tests (exit $rc). This is the gate going blind, ${R}not${N} a clean tree" \
             "(see $log)"
        grep -E 'NOT CHECKED|COULD NOT BE READ' "$log" | head -5 | sed 's/^/  /'
        return 1
        ;;
    esac
}

# l1_check_gate_anchors <repo> <log> [<mode>] -- run that repo's mutation-gate anchor checker and
# report it. Echoes the lane's line(s); returns 1 only when the lane should count a failure.
#
# [Co-developed with claude code -- Adam]
# The mutation gates in tests/shell are an optional, deeper check: only someone who runs them needs
# every anchor to resolve. So by default a broken anchor is reported and does not fail the lane, and a
# refactor that only moved anchored text does not turn the lane or CI red. <mode> defaults to
# $NDTWIN_GATE_ANCHORS:
#   report    (also unset or empty) run the checker and print its result. Cells not ok, or a checker
#             that could not check (exit 2, cells NOT CHECKED AT ALL, or no summary line at all), get
#             one line that says so, says the check is optional, and returns 0.
#   strict    a non-zero exit of the checker fails the lane. Only this lane reads the setting: run the
#             lane with it (or run tests/shell/check_gate_anchors.py HEAD yourself) before relying on a
#             gate's result.
#   off       the checker is not run; one line says so.
#   any other value is said to be not understood and checked strictly: an unknown setting must not
#             quietly weaken a check someone asked for.
l1_check_gate_anchors() {
    local repo="$1" log="$2" mode="${3-${NDTWIN_GATE_ANCHORS:-}}" rc summary total notok blind
    local re='^([0-9]+)/([0-9]+) cells ok +\(([0-9]+) not ok, of which ([0-9]+) were NOT CHECKED AT ALL\)'
    local advice="-- an optional check, and it did not fail the lane; it matters only to someone who runs"
    advice+=" the mutation gates (tests/shell/mutate_*.sh). See $log; NDTWIN_GATE_ANCHORS=strict makes it"
    advice+=" fail the lane."
    case "${mode:-report}" in
    report|strict|off) mode="${mode:-report}" ;;
    *)  echo "${Y}NDTWIN_GATE_ANCHORS='$mode' is not understood${N} (report, strict or off); checking strictly"
        mode=strict ;;
    esac
    if [[ "$mode" == off ]]; then
        echo "${D}gate anchors skipped by request (NDTWIN_GATE_ANCHORS=off)${N}"
        return 0
    fi
    python3 "$repo/tests/shell/check_gate_anchors.py" HEAD >"$log" 2>&1
    rc=$?
    if [[ $rc -eq 0 ]]; then
        echo "${G}gate anchors ok${N}  ${D}($(grep -oE '^[0-9]+/[0-9]+ cells ok' "$log" | head -1))${N}"
        return 0
    fi
    if [[ "$mode" == strict ]]; then
        echo "${R}gate anchors FAILED${N} (see $log)"
        grep -E "^[0-9]+/[0-9]+ cells ok|NOT CHECKED AT ALL" "$log" | head -5 | sed 's/^/  /'
        return 1
    fi
    summary="$(grep -E '^[0-9]+/[0-9]+ cells ok' "$log" | tail -1)"
    if [[ "$summary" =~ $re ]]; then
        total="${BASH_REMATCH[2]}"; notok="${BASH_REMATCH[3]}"; blind="${BASH_REMATCH[4]}"
        if [[ $rc -eq 1 && $blind -eq 0 ]]; then
            echo "${Y}gate anchors: $notok of $total cells not ok${N} $advice"
        else
            echo "${Y}gate anchors not checked${N}: the anchor checker could not check every gate" \
                 "(exit $rc; $notok of $total cells not ok, $blind of them NOT CHECKED AT ALL) $advice"
        fi
    else
        echo "${Y}gate anchors not checked${N}: the anchor checker could not check, it stopped" \
             "without a result (exit $rc) $advice"
    fi
    return 0
}

# Everything below this line runs the lane. The suite that tests the scoring functions above
# stops here; nothing before it builds, writes or connects to anything.
[[ -n "${NDTWIN_L1_LIB_ONLY:-}" ]] && return 0

DO_BUILD=1
[[ "${1:-}" == "--no-build" ]] && DO_BUILD=0

BUILD_DIR="$KERNEL_DIR/build"
mkdir -p "$LOG_DIR"
FAILURES=0

step() { echo; echo "${D}--- $* ---${N}"; }

# --- 0. gate anchors (read-only, no build, runs even under --no-build) ----------
# [Co-developed with claude code -- Adam]
# 2026-09-04. tests/shell/check_gate_anchors.py: can every mutation gate still find the text it
# mutates? It never builds and never runs a gate, so it belongs ahead of the build below, not
# behind it -- a mutation gate whose anchor has silently drifted keeps exiting 0 (the gtest suite
# it protects is still green; the gate itself is what stopped mutating anything), and nothing
# else in this lane would ever say so. Checked against HEAD: this tool reads git revisions, not
# the working tree, so an uncommitted gate edit is not caught here -- known, and stated so
# nothing mistakes silence for having checked it.
# [Co-developed with claude code -- Adam] Advisory by default: a broken anchor is reported and does
# not fail the lane unless NDTWIN_GATE_ANCHORS=strict (see l1_check_gate_anchors above).
step "gate anchors (read-only, no build)"
GATE_ANCHORS_LOG="$LOG_DIR/l1_gate_anchors.log"
mkdir -p "$LOG_DIR"
l1_check_gate_anchors "$KERNEL_DIR" "$GATE_ANCHORS_LOG" || FAILURES=$((FAILURES + 1))

# --- 0b. test temp paths (read-only, no build, runs even under --no-build) ------
# [Co-developed with claude code -- Adam]
# Reasoning, and why exit 2 is its own kind of red, in l1_check_test_tmpdirs above.
# Same placement argument as the anchor check: nothing here builds, so a defect that makes the
# whole suite untrustworthy at -j2 is reported before the lane spends twenty minutes compiling.
step "test temp paths (read-only, no build)"
TMPDIRS_LOG="$LOG_DIR/l1_test_tmpdirs.log"
l1_check_test_tmpdirs "$KERNEL_DIR" "$TMPDIRS_LOG" || FAILURES=$((FAILURES + 1))

if [[ $DO_BUILD -eq 1 ]]; then
    step "building"
    if ! cmake -S "$KERNEL_DIR" -B "$BUILD_DIR" -DCMAKE_BUILD_TYPE=Debug \
            >"$LOG_DIR/l1_configure.log" 2>&1; then
        echo "${R}cmake configure failed${N} (see $LOG_DIR/l1_configure.log)"
        tail -20 "$LOG_DIR/l1_configure.log" | sed 's/^/  /'
        exit 1
    fi
    if ! cmake --build "$BUILD_DIR" -j"$(nproc)" >"$LOG_DIR/l1_build.log" 2>&1; then
        echo "${R}build failed${N} (see $LOG_DIR/l1_build.log)"
        tail -30 "$LOG_DIR/l1_build.log" | sed 's/^/  /'
        exit 1
    fi
    # -Werror means warnings are already errors, but surface any that slipped through
    # as informational (e.g. from a dependency built without our flags).
    if grep -qE "warning:" "$LOG_DIR/l1_build.log"; then
        echo "${Y}note: build log contains warnings${N} (see $LOG_DIR/l1_build.log)"
    fi
    echo "${G}build ok${N}"
fi

mapfile -t TEST_BINS < <(find "$BUILD_DIR/bin" -maxdepth 1 -type f -name 'test_*' \
                              -executable 2>/dev/null | sort)
if [[ ${#TEST_BINS[@]} -eq 0 ]]; then
    echo "${R}no test binaries found in $BUILD_DIR/bin${N}"
    exit 1
fi

# --- 1. ctest -------------------------------------------------------------------
step "ctest"
CTEST_LOG="$LOG_DIR/l1_ctest.log"
if ctest --test-dir "$BUILD_DIR" --output-on-failure >"$CTEST_LOG" 2>&1; then
    echo "${G}ctest passed${N}  ${D}($(grep -oE '[0-9]+% tests passed[^.]*' "$CTEST_LOG" | head -1))${N}"
else
    echo "${R}ctest FAILED${N} (see $CTEST_LOG)"
    grep -E "Failed|\*\*\*" "$CTEST_LOG" | head -20 | sed 's/^/  /'
    FAILURES=$((FAILURES + 1))
fi

# --- 2. direct execution, per binary --------------------------------------------
step "direct execution (catches suite-level failures ctest hides)"
for bin in "${TEST_BINS[@]}"; do
    name="$(basename "$bin")"
    log="$LOG_DIR/l1_direct_${name}.log"
    printf '  %-30s ' "$name"

    "$bin" >"$log" 2>&1
    rc=$?

    # gtest prints "[==========] N tests from M test suites ran." and, when anything was
    # skipped, "[  SKIPPED ] N tests".
    ran=$(grep -oE '\[==========\] [0-9]+ test' "$log" | tail -1 | grep -oE '[0-9]+' | head -1)
    passed=$(grep -oE '\[  PASSED  \] [0-9]+ test' "$log" | tail -1 | grep -oE '[0-9]+' | head -1)
    skipped=$(grep -oE '\[  SKIPPED \] [0-9]+ test' "$log" | tail -1 | grep -oE '[0-9]+' | head -1)
    ran=${ran:-0}; passed=${passed:-0}; skipped=${skipped:-0}

    if [[ $rc -ne 0 ]]; then
        echo "${R}FAIL${N} (exit $rc, ran=$ran passed=$passed skipped=$skipped)"
        grep -E "FAILED|Failure|error:|C\+\+ exception" "$log" | head -12 | sed 's/^/      /'
        FAILURES=$((FAILURES + 1))
    elif [[ $skipped -gt 0 ]]; then
        # The trap this script exists for: exit 0 with tests that never executed.
        echo "${R}FAIL${N} ${skipped} test(s) SKIPPED — a skipped test is not a passing test"
        grep -E "SKIPPED|C\+\+ exception|SetUpTestSuite" "$log" | head -12 | sed 's/^/      /'
        FAILURES=$((FAILURES + 1))
    elif [[ $ran -eq 0 ]]; then
        echo "${R}FAIL${N} no tests ran"
        FAILURES=$((FAILURES + 1))
    else
        echo "${G}PASS${N}  ${D}${passed}/${ran} ran and passed${N}"
    fi
done

# --- 3. P4 proxy Python tests ----------------------------------------------------
# The emitter's tests need no gRPC, so they run under any python3. The clone-session tests
# need the P4Runtime protobufs, so they prefer an interpreter that has them.
step "P4 proxy Python tests"
PROXY_DIR="$KERNEL_DIR/p4_proxy"
if [[ ! -d "$PROXY_DIR/tests" ]]; then
    echo "  ${D}no p4_proxy/tests directory; skipping${N}"
else
    # Pick an interpreter with the P4Runtime protobufs, falling back to plain python3. Tests
    # that need them skip themselves, so the fallback still runs the emitter suite -- unless
    # python3 HAS p4runtime but fails the probe, which since protobuf 5 means the install skipped
    # p4_proxy/regen_p4runtime_pb2.py: then the files that import the proxy fail at import
    # instead (21 of 41 on 2026-09-26, and one more whose proxy subprocess did), and the note
    # below says so. [Co-developed with claude code -- Adam]
    PY_P4=""
    for candidate in "$P4_PROXY_PY" "${NDTWIN_P4DEV_VENV:-$HOME/p4dev-python-venv}/bin/python3" python3; do
        if [[ -n "$candidate" ]] && command -v "$candidate" >/dev/null 2>&1 \
                && "$candidate" -c "import p4.v1.p4runtime_pb2" >/dev/null 2>&1; then
            PY_P4="$candidate"; break
        fi
    done
    PY_PLAIN="$(command -v python3)"
    [[ -z "$PY_P4" ]] && echo "  ${Y}note: no interpreter with P4Runtime protobufs; " \
        "gRPC-dependent tests will skip themselves -- or FAIL at import, if python3 has" \
        "p4runtime installed without p4_proxy/regen_p4runtime_pb2.py${N}"

    # [Co-developed with claude code -- Adam]
    # The second prerequisite a skip is allowed to blame. l0_build_check.sh p4 writes this file;
    # without it the tests that compare the proxy's metadata-id constants against the generated
    # p4info have nothing to compare with and skip. Checked here rather than trusted from a list
    # of reasons: this is the same path l0 writes to, declared once in components.env, so it
    # cannot drift the way a hand-kept catalogue of acceptable skip messages would.
    P4INFO_FILE="$P4_BUILD_DIR/ndtwin_switch.p4info.txt"
    HAVE_P4INFO=0
    [[ -f "$P4INFO_FILE" ]] && HAVE_P4INFO=1
    [[ $HAVE_P4INFO -eq 0 ]] && echo "  ${Y}note: no compiled p4info at $P4INFO_FILE;" \
        "run l0_build_check.sh p4 -- tests that pin the metadata ids will skip themselves${N}"

    # [Co-developed with claude code -- Adam]
    # tools/p4_exercise/tests rides in this lane: same interpreter, same one-file-per-process run,
    # same verdicts, except one. Four of its files hold a test that skips when a local P4 tutorial
    # tool is missing: a p4lang-tutorials checkout ($NDTWIN_TUTORIALS_DIR, default ~/tutorials; in
    # test_convert.py and test_run_external_controller.py), p4c-bm2-ss ($NDTWIN_P4C, default the one
    # on PATH; test_telemetry_include.py) and the p4dev venv with runtime_CLI.py
    # ($NDTWIN_P4DEV_VENV, default ~/p4dev-python-venv; test_thrift_cli.py). The "a compiled p4info
    # is present, so no skip has an excuse" rule below is about the proxy's own tests and says
    # nothing about those tools, so a partial skip in these files is PROVED LESS whatever the
    # p4info says -- but only while every skip names its tool: l1_exercise_verdict, above, excuses a
    # skip when its reason (the `... skipped '<reason>'` text under -v) contains NDTWIN_TUTORIALS_DIR,
    # NDTWIN_P4C or NDTWIN_P4DEV_VENV, and fails the file when it has more skips than that, when
    # nothing in it passed, or when nothing ran. This reads the reason; it does not check the machine.
    # Run as root, test_thrift_cli.py skips one test for want of a file root cannot be denied, that
    # skip names no tool, and the lane is then red: do not run it as root (a default Docker container is).
    shopt -s nullglob
    for testfile in "$PROXY_DIR"/tests/test_*.py "$KERNEL_DIR"/tools/p4_exercise/tests/test_*.py; do
        is_exercise=0; tool_skipped=0
        [[ "$testfile" == "$KERNEL_DIR"/tools/p4_exercise/tests/* ]] && is_exercise=1
        name="$(basename "$testfile")"
        log="$LOG_DIR/l1_python_${name%.py}.log"
        printf '  %-30s ' "$name"

        # Use the P4-capable interpreter when there is one; it is a superset.
        interp="${PY_P4:-$PY_PLAIN}"
        (cd "$PROXY_DIR" && PYTHONPATH=. "$interp" "$testfile" -v) >"$log" 2>&1
        rc=$?

        ran=$(grep -oE '^Ran [0-9]+ test' "$log" | tail -1 | grep -oE '[0-9]+')
        ran=${ran:-0}
        skipped=$(grep -cE "^test_.* \.\.\. skipped" "$log")

        if [[ $is_exercise -eq 1 ]]; then
            # Its own verdict, from the log alone (l1_exercise_verdict); the chain below is the
            # p4_proxy files'.
            read -r verdict ran skipped tool_skipped <<<"$(l1_exercise_verdict "$log" "$rc")"
            case "$verdict" in
            FAIL-RC)
                echo "${R}FAIL${N} (exit $rc, ran=$ran)"
                grep -E "^(FAIL|ERROR):|AssertionError|SkipTest" "$log" | head -12 | sed 's/^/      /'
                FAILURES=$((FAILURES + 1)) ;;
            FAIL-ALL-SKIPPED)
                echo "${R}FAIL${N} ${skipped} skip(s) and no test passed — the file asserted nothing"
                grep -E "\.\.\. skipped" "$log" | head -3 | sed 's/^/      /'
                FAILURES=$((FAILURES + 1)) ;;
            FAIL-NO-TESTS)
                echo "${R}FAIL${N} no test ran (see $log)"
                FAILURES=$((FAILURES + 1)) ;;
            FAIL-UNRELATED)
                echo "${R}FAIL${N} $((skipped - tool_skipped)) of ${skipped} skip(s) had no tool reason" \
                     "(none of NDTWIN_TUTORIALS_DIR, NDTWIN_P4C, NDTWIN_P4DEV_VENV named) — a" \
                     "skipped test is not a passing test"
                grep -E "\.\.\. skipped" "$log" | grep -vE "NDTWIN_TUTORIALS_DIR|NDTWIN_P4C|NDTWIN_P4DEV_VENV" \
                    | head -6 | sed 's/^/      /'
                FAILURES=$((FAILURES + 1)) ;;
            PROVED-LESS)
                echo "${Y}PROVED LESS${N} ${D}${ran} ran, ${skipped} skipped (needs local P4" \
                     "tutorial tools; see the file's log)${N}" ;;
            *)  echo "${G}PASS${N}  ${D}${ran} ran and passed${N}" ;;
            esac
            continue
        fi

        if [[ $rc -ne 0 ]]; then
            echo "${R}FAIL${N} (exit $rc, ran=$ran)"
            grep -E "^(FAIL|ERROR):|AssertionError|SkipTest" "$log" | head -12 | sed 's/^/      /'
            FAILURES=$((FAILURES + 1))
        elif [[ $ran -eq 0 ]]; then
            # Nothing was collected at all.
            echo "${Y}NO TESTS RAN${N} ${D}(missing dependency? see $log)${N}"
            grep -E "SkipTest|ModuleNotFound" "$log" | head -3 | sed 's/^/      /'
        elif [[ $skipped -gt 0 && $skipped -eq $ran ]]; then
            # [Co-developed with claude code -- Adam]
            # Every test in the file skipped, so the file asserted nothing. The `ran -eq 0` branch
            # above cannot catch this: unittest counts skipped tests *inside* "Ran N", unlike
            # gtest, so such a file prints "Ran 55 tests / OK" and used to be reported green.
            #
            # Three different situations reach here and they do not deserve the same verdict:
            #
            #  1. the file is an opt-in live test that says so. test_p4_client.py needs a real bmv2
            #     on :30051 and skips deliberately -- that is the design, not a defect, so it must
            #     not fail the run. It has to *declare* itself, though, because "everything
            #     skipped" is indistinguishable from a broken file otherwise.
            #  2. no interpreter on this machine has the P4Runtime protobufs, so the skip is the
            #     environment's fault rather than the file's. Reported, not failed.
            #  3. neither of those: the file could have run and chose not to. That is the bug this
            #     branch exists for.
            if grep -q 'NDTWIN_L1_OPT_IN' "$testfile"; then
                echo "${Y}SKIPPED${N} ${D}all ${ran} skipped; file declares it needs a live" \
                     "switch (NDTWIN_L1_OPT_IN)${N}"
            elif [[ -z "$PY_P4" ]]; then
                echo "${Y}PROVED NOTHING${N} ${D}all ${ran} skipped (no interpreter with the" \
                     "P4Runtime protobufs)${N}"
            else
                echo "${R}FAIL${N} all ${ran} test(s) skipped, and the file does not declare" \
                     "itself opt-in — it asserted nothing"
                grep -E "\.\.\. skipped" "$log" | head -3 | sed 's/^/      /'
                FAILURES=$((FAILURES + 1))
            fi
        elif [[ $skipped -gt 0 ]]; then
            # [Co-developed with claude code -- Adam]
            # A strict subset skipped. This printed "PASS N ran, M skipped" and exited 0, which
            # is what made the header's parity claim false: the same condition on the gtest side
            # is a hard FAIL, and a test that starts skipping itself is exactly the erosion both
            # checks exist to catch. It also cannot rely on the opt-in escape hatch above --
            # NDTWIN_L1_OPT_IN says "this whole file needs a live switch", which a file that ran
            # most of its tests plainly did not.
            #
            # For these p4_proxy files the two environment excuses are the ones this run computed for
            # itself, so the verdict never depends on parsing a skip message. On a machine with both
            # prerequisites there is no excuse left, and today the reference checkout has zero
            # partially-skipped files -- so this costs nothing until something regresses. (The
            # p4_exercise files never reach this chain: l1_exercise_verdict scores them, and it does
            # read the skip reason.)
            if [[ -z "$PY_P4" ]]; then
                echo "${Y}PROVED LESS${N} ${D}${ran} ran, ${skipped} skipped (no interpreter" \
                     "with the P4Runtime protobufs)${N}"
            elif [[ $HAVE_P4INFO -eq 0 ]]; then
                echo "${Y}PROVED LESS${N} ${D}${ran} ran, ${skipped} skipped (no compiled" \
                     "p4info; run l0_build_check.sh p4)${N}"
            else
                echo "${R}FAIL${N} ${skipped} of ${ran} test(s) skipped with both prerequisites" \
                     "present — a skipped test is not a passing test"
                grep -E "^test_.* \.\.\. skipped" "$log" | head -6 | sed 's/^/      /'
                FAILURES=$((FAILURES + 1))
            fi
        else
            echo "${G}PASS${N}  ${D}${ran} ran and passed${N}"
        fi
    done
    shopt -u nullglob

    # [Co-developed with claude code -- Adam]
    # The proxy's table-entry journal lives in p4_proxy/.run/table_entry_journal, and a proxy on
    # this machine replays it at its next start. A test that imports `main` without
    # tests/journal_isolation.py -- or starts the proxy as a subprocess without it -- writes
    # there. The loop above runs one file per process and cannot see the first kind of leak, so
    # this runs the directory once in one process and once more file by file, and fails if the
    # directory changed. It runs the proxy suite twice more: 1:31 wall on a 14-core machine
    # (2075 tests in one process, then 50 files one by one).
    printf '  %-30s ' "no stray table-entry journal"
    log="$LOG_DIR/l1_python_no_stray_table_journal.log"
    if [[ -z "$PY_P4" ]]; then
        echo "${Y}SKIP${N} ${D}(no interpreter with the P4Runtime protobufs)${N}"
    else
        PROXY_PY="$PY_P4" bash "$KERNEL_DIR/tests/shell/check_no_stray_table_journal.sh" >"$log" 2>&1
        rc=$?
        if [[ $rc -eq 0 ]]; then
            echo "${G}PASS${N}  ${D}$(grep -E '^ok:' "$log" | head -1)${N}"
        else
            echo "${R}FAIL${N} (exit $rc)"
            grep -E "STRAY|REFUSE|failed|FAIL:|ERROR:" "$log" | head -8 | sed 's/^/      /'
            FAILURES=$((FAILURES + 1))
        fi
    fi
fi

# --- 3b. kernel-side Python and shell tests --------------------------------------
# [Co-developed with claude code -- Adam]
# Separate from p4_proxy/tests because these cover the OVS/Ryu side and the test tooling itself.
# Most run under a plain python3, but the walk suites (test_walk_instrumentation,
# test_find_host_by_ip) build real networkx graphs -- under a bare python3 they read as
# FAIL ran=0, which is how test_walk_instrumentation was red in this lane from the day it was
# added. So the lane picks an interpreter that carries networkx when one exists, same move as
# the P4 section above; plain python3 remains the fallback and runs everything else.
#
# [Co-developed with claude code -- Adam]
# 2026-08-25: the ryu env goes FIRST, and the probe now asks for ryu as well as networkx. Two
# reasons, one old and one new. The old one: on this machine neither $P4_PROXY_PY nor plain
# python3 carries networkx, so the walk suites had been skipping -- and this lane calls a skip a
# failure -- meaning the fix above never actually took effect here. The new one: the ring round's
# suites (test_topology_worker_coalescing, test_topology_read_timeouts) drive the real Ryu
# greenlet primitives, so networkx alone is not enough to run them.
#
# Ordered probe, not "first that exists": a candidate carrying both wins over one carrying
# neither, and the bare python3 fallback still runs everything that needs no imports.
step "kernel-side Python and shell tests"
PY_KERNEL="$(command -v python3)"
for candidate in "$RYU_PY" "$HOME/miniconda3/envs/ryu-env/bin/python" "$P4_PROXY_PY" python3; do
    if [[ -n "$candidate" ]] && command -v "$candidate" >/dev/null 2>&1 \
            && "$candidate" -c "import networkx, ryu" >/dev/null 2>&1; then
        PY_KERNEL="$candidate"; break
    fi
done
if ! "$PY_KERNEL" -c "import networkx, ryu" >/dev/null 2>&1; then
    # Say which one, because "N skip(s)" below names the symptom and not the cause.
    echo "  ${Y}note${N} ${D}no interpreter with networkx+ryu found; suites needing them will" \
         "skip -- excused only on a hosted CI runner, and only where they declare it" \
         "(NDTWIN_L1_NEEDS: ryu). Set RYU_PY to override.${N}"
fi
# [Co-developed with claude code -- Adam] The needs a file here may declare (NDTWIN_L1_NEEDS), each
# probed on THIS machine. A need not assigned below has no probe and excuses nothing.
L1_NEED_MET[ryu]=0
"$PY_KERNEL" -c "import networkx, ryu" >/dev/null 2>&1 && L1_NEED_MET[ryu]=1
L1_NEED_MET[py-plot]="$(l1_probe_py_plot "$KERNEL_DIR")"
# [Co-developed with claude code -- Adam] bmv2-stock: the stock simple_switch the heartbeat drop check
# runs for real (tests/shell/test_heartbeat_drop_check.py); a hosted runner has none.
L1_NEED_MET[bmv2-stock]=0
[[ -x "${NDT_HB_CHECK_BMV2:-/usr/local/bin/simple_switch}" ]] && L1_NEED_MET[bmv2-stock]=1
# [Co-developed with claude code -- Adam] kernel-ports: TCP :8000 and UDP :6343 are free, which
# tests/shell/test_kernel_stops_on_term.sh needs to start a real kernel; a running lab holds both.
# With no ss the ports cannot be read and count as free: the suite then fails to start the kernel
# and says so, rather than being excused.
L1_NEED_MET[kernel-ports]=1
if command -v ss >/dev/null 2>&1 \
    && [[ -n "$(ss -ltnH 'sport = :8000' 2>/dev/null)$(ss -lunH 'sport = :6343' 2>/dev/null)" ]]; then
    L1_NEED_MET[kernel-ports]=0
fi
# ...and whether this machine is one a declared skip may excuse at all (a hosted CI runner).
L1_HOSTED="$(l1_hosted_runner)"
DECLARED_SKIPS=()
shopt -s nullglob
# [Co-developed with claude code -- Adam] tests/shell/test_*.py too: suites written in Python that
# print the shell suites' "Ran N checks, F failed" (the heartbeat drop check's). Scored as shell
# suites, not by unittest's vocabulary.
KERNEL_TESTS=("$KERNEL_DIR"/tests/python/test_*.py "$KERNEL_DIR"/tests/shell/test_*.sh "$KERNEL_DIR"/tests/shell/test_*.py)
shopt -u nullglob
if [[ ${#KERNEL_TESTS[@]} -eq 0 ]]; then
    echo "  ${D}none found${N}"
else
    for testfile in "${KERNEL_TESTS[@]}"; do
        name="$(basename "$testfile")"
        log="$LOG_DIR/l1_kernel_${name%.*}.log"
        printf '  %-30s ' "$name"
        # py: a unittest file (tests/python); sh: a shell-style suite -- every tests/shell/*.sh, and
        # a tests/shell/*.py that prints the same summary and SKIP: lines.
        kind=sh
        [[ "$testfile" == *.py && "$testfile" != */tests/shell/* ]] && kind=py
        if [[ "$testfile" == */tests/shell/*.py ]]; then
            (cd "$KERNEL_DIR" && python3 "$testfile") >"$log" 2>&1
        elif [[ "$kind" == py ]]; then
            # -v so a skip prints "test_x ... skipped 'reason'". Without it unittest prints a bare
            # "s" and the skip count only appears in the summary, which is how the skip check below
            # was dead for these files from the day it was written.
            (cd "$KERNEL_DIR" && "$PY_KERNEL" "$testfile" -v) >"$log" 2>&1
        else
            (cd "$KERNEL_DIR" && bash "$testfile") >"$log" 2>&1
        fi
        rc=$?
        # How many checks ran, and how many of them were red. Zero ran means nothing was
        # collected, which proves nothing and must not read as a pass.
        # [Co-developed with claude code -- Adam]
        # Per file type, because the two harnesses report differently and applying unittest's
        # vocabulary to a shell script silently measures nothing. The previous version had one
        # code path for both.
        #
        # 2026-09-02: the count itself was still unittest's for both types -- a bare
        # `grep '^Ran [0-9]+'` -- and tests/shell has three summary forms of which only one
        # starts with "Ran". The five suites that print the other two were scored ran=0 and
        # counted as failures while every check in them was ok, so this lane
        # and local_ci.sh were red on a green tree. Shell logs now go through shell_summary,
        # which knows all three forms and still answers 0 for a log it cannot read.
        ran=0; failed=0
        if [[ "$kind" == py ]]; then
            # unittest's own line, which is correct here and stays. It counts skipped tests
            # inside "Ran N", so N > 0 does not mean anything was asserted -- hence the skip
            # check below -- and a file whose cases sit under a __main__ guard collects nothing
            # and prints "Ran 0 tests", the shape this lane must keep calling a failure.
            ran=$(grep -oE '^Ran [0-9]+' "$log" | tail -1 | grep -oE '[0-9]+')
            ran=${ran:-0}
            # Both spellings: the "... skipped" lines that -v produces, and the summary count, which
            # appears either way. Belt and braces, because relying on -v alone is what broke before.
            skipped=$(grep -cE "\.\.\. skipped" "$log")
            summary_skipped=$(grep -oE '\(skipped=[0-9]+' "$log" | tail -1 | grep -oE '[0-9]+')
            [[ -n "$summary_skipped" && "${summary_skipped:-0}" -gt "${skipped:-0}" ]] \
                && skipped="$summary_skipped"
            skip_evidence='\.\.\. skipped|\(skipped='
        else
            # Shell tests do not use unittest. This repo's convention is a "SKIP:" line, and such a
            # script exits 0 *before* printing its "Ran N checks" summary -- which used to surface as
            # a confusing "NO TESTS RAN" rather than as a skip.
            read -r ran failed <<<"$(shell_summary "$log")"
            skipped=$(grep -cE "^[[:space:]]*SKIP:" "$log")
            skip_evidence='^[[:space:]]*SKIP:'
        fi
        # [Co-developed with claude code -- Adam] which of its declared needs this machine lacks
        # (empty: no excuse). Computed by the lane, see l1_skip_excuse above.
        excuse="$(l1_skip_excuse "$testfile" "$log" "$kind" "${ran:-0}" "${skipped:-0}")"
        case "$(l1_lane_verdict "$rc" "${ran:-0}" "${failed:-0}" "${skipped:-0}" "$excuse" "$L1_HOSTED")" in
        FAIL-RC)
            echo "${R}FAIL${N} (exit $rc, ran=$ran)"
            l1_failure_detail "$log" "$kind" | sed 's/^/      /'
            FAILURES=$((FAILURES + 1))
            ;;
        DECLARED-SKIP)
            # Not a pass and not a failure: this machine lacks what the file said it needs, and
            # the lane checked that itself. Listed again at the end so it is not lost in the scroll.
            echo "${Y}DECLARED SKIP${N} ${skipped} skip(s); needs ${excuse}, which this machine" \
                 "lacks -- proved nothing here"
            grep -E "$skip_evidence" "$log" | head -3 | sed 's/^/      /'
            DECLARED_SKIPS+=("$name (needs $excuse)")
            ;;
        FAIL-SKIP)
            # Checked before the ran-eq-0 branch: a shell test that skips exits before printing a
            # summary, so it would otherwise be reported as "no tests ran" and the real reason lost.
            if [[ -n "$excuse" ]]; then
                # A declared need IS missing, but this is not a hosted CI runner (or a check
                # failed): the lab must have what its tests need, so name it.
                echo "${R}FAIL${N} ${skipped} skip(s) — needs ${excuse}, which this machine" \
                     "lacks; only a hosted CI runner may skip for that, and never over a failed check"
            else
                echo "${R}FAIL${N} ${skipped} skip(s) — and no need it declares (NDTWIN_L1_NEEDS) is" \
                     "missing here, so nothing excuses it"
            fi
            grep -E "$skip_evidence" "$log" | head -5 | sed 's/^/      /'
            FAILURES=$((FAILURES + 1))
            ;;
        NO-TESTS-RAN)
            echo "${Y}NO TESTS RAN${N} ${D}(see $log)${N}"
            FAILURES=$((FAILURES + 1))
            ;;
        FAIL-CHECKS)
            # Exit 0 with a summary line that names failures. The harness contradicted itself;
            # believe the numbers, not the status.
            echo "${R}FAIL${N} ${failed} of ${ran} check(s) failed, but the suite exited 0"
            grep -E "^[[:space:]]*(FAILED|FAIL )" "$log" | head -8 | sed 's/^/      /'
            FAILURES=$((FAILURES + 1))
            ;;
        *)
            echo "${G}PASS${N} ${D}${ran} ran and passed${N}"
            ;;
        esac
    done
fi

# --- 4. cross-check: ctest case count vs discovered tests ------------------------
step "cross-check ctest coverage"
ctest_cases=$(ctest --test-dir "$BUILD_DIR" -N 2>/dev/null | grep -cE '^\s+Test\s+#')
direct_total=0
for bin in "${TEST_BINS[@]}"; do
    n=$("$bin" --gtest_list_tests 2>/dev/null | grep -cE '^\s+\S')
    direct_total=$((direct_total + n))
done
printf '  ctest cases=%s   gtest tests=%s  ' "$ctest_cases" "$direct_total"
if [[ "$ctest_cases" -eq "$direct_total" ]]; then
    echo "${G}consistent${N}"
else
    echo "${Y}mismatch — a test may not be registered with ctest${N}"
fi

echo
echo "======================================================================"
# [Co-developed with claude code -- Adam] Declared skips are reported whatever the verdict, and
# never folded into the pass line: a file excused here asserted nothing on this machine.
if (( ${#DECLARED_SKIPS[@]} )); then
    echo "${Y}${#DECLARED_SKIPS[@]} file(s) skipped for a need this machine lacks -- not counted" \
         "as passes:${N}"
    printf '  %s\n' "${DECLARED_SKIPS[@]}"
fi
if [[ $FAILURES -gt 0 ]]; then
    echo "${R}L1 FAILED ($FAILURES problem group(s))${N}   logs: $LOG_DIR"
    exit 1
fi
echo "${G}L1 passed: ${#TEST_BINS[@]} test binary/binaries, clean under ctest and direct execution.${N}"
