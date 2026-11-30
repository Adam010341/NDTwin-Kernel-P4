#!/usr/bin/env bash
#
# Mutation gate for tests/test_PowerReportFreshness.cpp: under Mininet, /ndt/get_power_report served the
# status worker's stored round, so every switch read 0 mW for up to 10 s after the kernel started, and a
# power change showed only at the next round. getPowerReport now builds the MININET report at the
# request (fetchPowerReportInternal) and serves the stored round, as before, in every other mode.
#
# [Co-developed with claude code -- Adam]
#
# Each mutant takes one condition back out and names the tests that must ALL go red:
#
#   M1  the mode check removed: TESTBED is answered at the request instead of from its round
#   M2  getPowerReport serves the stored round under MININET too (the code before the fix)
#   M3  the isUp check dropped: a switch that is down gets its synthetic figure
#   M4  the isUp check inverted: a switch that is up reads 0
#   M5  the synthetic figure replaced by 0
#   M6  power_path dropped from the entry
#   M7  the host check removed: a host vertex gets an entry
#
# C1 is the control: a comment-only edit that must stay GREEN. Without it, a harness that reports
# red for any edit at all -- a stale binary, a build that silently failed, a filter that matches
# nothing -- would look like a perfect score.
#
# A mutant whose run dies with no verdict line (a crash) is reported as DIED, separately from a
# caught one, as mutate_exempt_switch_is_not_dialled.sh does: a crash is not an assertion.
#
# Mechanics are those of mutate_f1_mininet_health_metrics.sh; builds take the build guard per
# build, as mutate_first_address_of.sh does, so other sessions get the gaps between compiles.
# Baseline is the WORKING TREE: snapshot before the first mutation, EXIT trap restores on any
# exit, and the run asserts byte-identity at the end.
#
# Assumptions:
#   * ${BUILD_DIR:-build} is an already-configured build directory
#   * the suite is linked into the test_routing_strategy binary, per tests/CMakeLists.txt
#   * builds go through tools/build_guard/guarded_build.sh unless NO_GUARD=1
#
# Usage:
#   bash tests/shell/mutate_power_report_reads_current_state.sh
#   BUILD_DIR=build-debug NO_GUARD=1 bash tests/shell/mutate_power_report_reads_current_state.sh
#
# Exit codes:
#   0  every mutation was caught and the control stayed green
#   1  at least one mutation survived, died with no verdict line (DIED), or could not be applied/built
#   2  the baseline itself is not green -- the compile or the fix is the problem, not a mutation
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
cd "$REPO"

SRC=src/ndt_core/power_management/DeviceConfigurationAndPowerManager.cpp
FILES=("$SRC")

BUILD_DIR="${BUILD_DIR:-build}"
TARGET="${TARGET:-test_routing_strategy}"
BIN="${BIN:-$BUILD_DIR/bin/$TARGET}"
FILTER="${FILTER:-PowerReportFreshnessTest.*}"
GUARD="${GUARD:-$REPO/tools/build_guard/guarded_build.sh}"

BK=$(mktemp -d)
snap() { echo "$BK/$(basename "$1").$(echo "$1" | md5sum | cut -c1-6)"; }
for f in "${FILES[@]}"; do cp "$f" "$(snap "$f")"; done
restore() { local f; for f in "${FILES[@]}"; do cp "$(snap "$f")" "$f"; done; }
trap 'restore; rm -rf "$BK"' EXIT

MUTATIONS=0
SURVIVORS=0
DIED=0
INVALID=0

# --- mechanics ---------------------------------------------------------------------------------

# Exact-string replacement. \Q..\E makes the pattern literal; the replacement is used verbatim.
apply() {   # $1 = file, $2 = exact anchor, $3 = replacement
    ANCHOR="$2" REPL="$3" perl -0777 -i -pe 's/\Q$ENV{ANCHOR}\E/$ENV{REPL}/' "$1"
}

# Checked on a SINGLE line, which is why every multi-line anchor below names a line that is
# unique on its own.
assert_unique() {   # $1 = file, $2 = single-line anchor
    local n
    n=$(grep -c -F -- "$2" "$1")
    if [[ "$n" -ne 1 ]]; then
        printf '  INVALID  anchor matches %s times in %s (want 1): %s\n' "$n" "$1" "$2"
        return 1
    fi
    return 0
}

build() {
    if [[ "${NO_GUARD:-0}" == "1" || ! -x "$GUARD" ]]; then
        cmake --build "$BUILD_DIR" --target "$TARGET" >"$BK/build.log" 2>&1
    else
        LOCK_WAIT="${LOCK_WAIT:-10800}" JOBS=1 "$GUARD" \
            cmake --build "$BUILD_DIR" --target "$TARGET" -j1 >"$BK/build.log" 2>&1
    fi
}

# rc captured directly, never through a pipe: `cmd | tail` reports tail's status.
run_suite() {
    "$BIN" --gtest_filter="$FILTER" >"$BK/run.log" 2>&1
}

# --- baseline ----------------------------------------------------------------------------------

echo "baseline (unmutated) must build and be green:"
build; rc=$?
if [[ "$rc" -ne 0 ]]; then
    echo "  REFUSE: baseline build failed (rc=$rc). Last 40 lines:"
    tail -40 "$BK/build.log" | sed 's/^/    /'
    exit 2
fi
if [[ ! -x "$BIN" ]]; then
    echo "  REFUSE: $BIN is missing or not executable after a successful build."
    exit 2
fi
run_suite; rc=$?
if [[ "$rc" -ne 0 ]]; then
    echo "  REFUSE: baseline is not green (rc=$rc). Failing tests:"
    grep -F '[  FAILED  ]' "$BK/run.log" | sed 's/^/    /'
    exit 2
fi
if ! grep -qE '^\[  PASSED  \] [1-9]' "$BK/run.log"; then
    echo "  REFUSE: the filter '$FILTER' ran no tests. A gate over zero tests proves nothing."
    tail -20 "$BK/run.log" | sed 's/^/    /'
    exit 2
fi
BIN_SHA_BEFORE=$(sha256sum "$BIN" | cut -d' ' -f1)
printf '  ok       baseline green (%s)\n' "$(grep -E '^\[  PASSED  \]' "$BK/run.log" | tail -1)"
echo

# --- reporting ---------------------------------------------------------------------------------

# $1 = name, $2 = the tests that MUST all go red (space-separated), $3 = file, $4 = anchor,
# $5 = replacement, $6 = the single line whose uniqueness is asserted (defaults to $4)
mutate_must_die() {
    local name="$1" must_fail="$2" file="$3" anchor="$4" repl="$5" uniq="${6:-$4}"
    local rc t missing=""

    MUTATIONS=$((MUTATIONS + 1))

    if ! assert_unique "$file" "$uniq"; then
        INVALID=$((INVALID + 1)); restore; return
    fi

    apply "$file" "$anchor" "$repl"
    if cmp -s "$(snap "$file")" "$file"; then
        printf '  INVALID  %-46s (anchor did not apply; file unchanged)\n' "$name"
        INVALID=$((INVALID + 1)); restore; return
    fi

    build; rc=$?
    if [[ "$rc" -ne 0 ]]; then
        printf '  INVALID  %-46s (mutant does not compile, rc=%s)\n' "$name" "$rc"
        tail -12 "$BK/build.log" | sed 's/^/             /'
        INVALID=$((INVALID + 1)); restore; return
    fi

    run_suite; rc=$?
    if [[ "$rc" -ne 0 ]] && ! grep -qF '[  FAILED  ]' "$BK/run.log"; then
        printf '  DIED     %-46s (process died with no verdict line; not counted as caught)\n' "$name"
        tail -6 "$BK/run.log" | sed 's/^/             /'
        DIED=$((DIED + 1)); restore; return
    fi
    for t in $must_fail; do
        grep -qF "[  FAILED  ] $T.$t" "$BK/run.log" || missing="$missing $t"
    done
    if [[ "$rc" -ne 0 && -z "$missing" ]]; then
        printf '  caught   %-46s (red: %s)\n' "$name" "$must_fail"
        for t in $must_fail; do
            grep -A8 -F "[ RUN      ] $T.$t" "$BK/run.log" | grep -E 'Failure|Which is|Expected|Actual|error:' \
                | head -4 | sed "s/^/             | $t: /"
        done
    else
        printf '  SURVIVED %-46s (stayed green:%s -- those tests prove nothing here)\n' "$name" "$missing"
        grep -F '[  FAILED  ]' "$BK/run.log" | sed 's/^/             also red: /'
        SURVIVORS=$((SURVIVORS + 1))
    fi
    restore
}

# The control. Same machinery, opposite expectation.
mutate_must_live() {
    local name="$1" file="$2" anchor="$3" repl="$4"
    local rc

    MUTATIONS=$((MUTATIONS + 1))

    if ! assert_unique "$file" "$anchor"; then
        INVALID=$((INVALID + 1)); restore; return
    fi

    apply "$file" "$anchor" "$repl"
    if cmp -s "$(snap "$file")" "$file"; then
        printf '  INVALID  %-46s (anchor did not apply; file unchanged)\n' "$name"
        INVALID=$((INVALID + 1)); restore; return
    fi

    build; rc=$?
    if [[ "$rc" -ne 0 ]]; then
        printf '  INVALID  %-46s (control does not compile, rc=%s)\n' "$name" "$rc"
        tail -12 "$BK/build.log" | sed 's/^/             /'
        INVALID=$((INVALID + 1)); restore; return
    fi

    run_suite; rc=$?
    if [[ "$rc" -eq 0 ]]; then
        printf '  ok       %-46s (control stayed green, as it must)\n' "$name"
    else
        printf '  SURVIVED %-46s (control went RED -- the harness reports red for any edit)\n' "$name"
        grep -F '[  FAILED  ]' "$BK/run.log" | sed 's/^/             /'
        SURVIVORS=$((SURVIVORS + 1))
    fi
    restore
}

T=PowerReportFreshnessTest

# --- mutants -----------------------------------------------------------------------------------

echo "mutants (each must turn every test it names red):"

mutate_must_die "M1 TESTBED answered at the request" \
    "TestbedServesTheStoredRoundAsItIs" "$SRC" \
'    if (m_mode == utils::DeploymentMode::MININET)
    {
        return fetchPowerReportInternal();' \
'    if (true)
    {
        return fetchPowerReportInternal();' \
'        return fetchPowerReportInternal();'

mutate_must_die "M2 MININET served from the stored round" \
    "ARequestBeforeTheFirstStatusRoundReportsEveryUpSwitch ASwitchThatComesUpAfterARoundIsNotZeroAtTheNextRequest ASwitchPoweredOffAfterARoundReadsZeroAtOnce ASwitchMissingFromTheStoredRoundStillGetsItsEntry" "$SRC" \
'    if (m_mode == utils::DeploymentMode::MININET)
    {
        return fetchPowerReportInternal();' \
'    if (false)
    {
        return fetchPowerReportInternal();' \
'        return fetchPowerReportInternal();'

mutate_must_die "M3 isUp check dropped" \
    "ASwitchPoweredOffAfterARoundReadsZeroAtOnce ASwitchMissingFromTheStoredRoundStillGetsItsEntry" "$SRC" \
'        else if (!props.isUp)' \
'        else if (false)'

mutate_must_die "M4 isUp check inverted" \
    "ARequestBeforeTheFirstStatusRoundReportsEveryUpSwitch ASwitchThatComesUpAfterARoundIsNotZeroAtTheNextRequest" "$SRC" \
'        else if (!props.isUp)' \
'        else if (props.isUp)'

mutate_must_die "M5 synthetic figure replaced by 0" \
    "ARequestBeforeTheFirstStatusRoundReportsEveryUpSwitch ASwitchThatComesUpAfterARoundIsNotZeroAtTheNextRequest" "$SRC" \
'            power_mW = syntheticPowerMilliwattsFor(dpid);' \
'            power_mW = 0;'

mutate_must_die "M6 power_path dropped" \
    "EveryEntryCarriesTheSwitchsPowerPath" "$SRC" \
'        return json{{"dpid", p.dpid}, {"power_consumed", milliwatts}, {"power_path", p.powerPath}};' \
'        return json{{"dpid", p.dpid}, {"power_consumed", milliwatts}};'

mutate_must_die "M7 host check removed" \
    "AHostVertexGetsNoEntry" "$SRC" \
'        if (props.vertexType != VertexType::SWITCH)' \
'        if (false)'

echo
echo "control (must stay green):"

mutate_must_live "C1 comment-only edit" "$SRC" \
'    // Every other mode keeps the stored round as it was stored: TESTBED reads each figure from' \
'    // Every other mode keeps its stored round as stored: TESTBED reads each figure from'

# --- restore -----------------------------------------------------------------------------------

echo
restore
ok=1
for f in "${FILES[@]}"; do
    if ! cmp -s "$(snap "$f")" "$f"; then
        echo "  🔴 $f differs from the pre-run snapshot"
        ok=0
    fi
done
if [[ "$ok" == 1 ]]; then
    echo "baseline restored: the source file is byte-identical to the pre-run snapshot"
fi

# Rebuild from the restored source so the build directory agrees with the tree.
echo "rebuilding from the restored source:"
build; rc=$?
if [[ "$rc" -ne 0 ]]; then
    echo "  🔴 rebuild after restore failed (rc=$rc)"
    tail -20 "$BK/build.log" | sed 's/^/    /'
    ok=0
else
    run_suite; rc=$?
    if [[ "$rc" -eq 0 ]]; then
        echo "  ok       green again from the restored source"
    else
        echo "  🔴 NOT green after restore (rc=$rc):"
        grep -F '[  FAILED  ]' "$BK/run.log" | sed 's/^/    /'
        ok=0
    fi
    BIN_SHA_AFTER=$(sha256sum "$BIN" | cut -d' ' -f1)
    if [[ "$BIN_SHA_AFTER" == "$BIN_SHA_BEFORE" ]]; then
        echo "  ok       test binary sha256 unchanged ($BIN_SHA_AFTER)"
    else
        echo "  note     test binary sha256 differs from the baseline build" \
             "($BIN_SHA_BEFORE -> $BIN_SHA_AFTER); a non-reproducible build, or the tree moved"
    fi
fi

echo
printf '%d mutations, %d survived, %d died\n' "$MUTATIONS" "$SURVIVORS" "$DIED"
if [[ "$DIED" -gt 0 ]]; then
    printf '%d died with no verdict line -- neither caught nor survived; a human must look\n' "$DIED"
fi
if [[ "$INVALID" -gt 0 ]]; then
    printf '%d could not be applied or built -- neither caught nor survived; a human must look\n' \
        "$INVALID"
fi

[[ "$SURVIVORS" -eq 0 && "$DIED" -eq 0 && "$INVALID" -eq 0 && "$ok" == 1 ]]
