#!/usr/bin/env bash
#
# Mutation gate for the observed path: a flow's `path` follows the links it was sampled on
# (src/ndt_core/collection/ObservedPath.cpp and its wiring), and the walk of the forwarding tables
# behind `computed_path` ends at a powered-off switch or a link known to be down.
#
# [Co-developed with claude code -- Adam]
#
# A test that has never been seen to fail is a decoration. This applies one mutation per rule of
# the decision, of the hop records, of the graph index and of the rows the API serves, rebuilds,
# and records WHICH named test went red -- never merely that something did. The framework is
# tests/shell/mutate_flowkey_families.sh's, copied rather than shared for the reason that file
# gives, including its rule that EVERY BUILD GOES THROUGH tools/build_guard/guarded_build.sh WITH
# JOBS=1.
#
# 48 mutations and 4 comment controls (one per file mutated). Some rules refuse the same inputs as
# another rule: a fork also leaves a sampled link off the chain, and a repeated node is also caught
# by the step bound. Removing the Fork rule (O1) or the Cycle rule (O12) changes which rule refuses,
# not whether anything is accepted, so those two are caught only through the rule the tests assert
# beside the outcome (`Decision::reason`). The hop-record, eviction-stamp, index and ingest
# mutations (H1-H3, I1-I4, G1-G2) are caught on recorded state: the hop records, the eviction
# stamp and the index lookups. Every other mutation is caught by the outcome a user sees; O11
# included, because without the source-host check a chain is accepted.
#
# The walk's mutations (W1-W13, P1) are caught by the walk's own failure (ObservedPathWalk, on a
# hand-made graph) or by the row the running loop serves (ObservedPathLoop). W8 makes every link
# unusable, so the loop test it names goes red at its setup assertion: the walk never gives chain
# A at all. W6 is told apart from the fix only because the host's switch is unknown to the fake
# tables: without the check on the host's link, the walk enters that switch and ends with "no
# flow table" instead of "powered off".
#
# G3 runs the collector's real 1 Hz loop (start() and stop()) for up to 4 s in its test; the four
# loop tests of the walk run it for up to about 8 s each.
#
# ⏱  One mutation and one control are in include/common_types/SFlowType.hpp, which ~46
# translation units include; the rest rebuild one file each. Budget about two and a half hours at
# JOBS=1 (an estimate).
#
# Usage:  tests/shell/mutate_observed_path.sh
#   BUILD_DIR=build       configured build directory (ninja), relative to the worktree root
#   TEST_TIMEOUT=600      seconds allowed per test-binary run
#
# Exit: 0 all mutations caught and every control survived
#       1 at least one mutation survived
#       2 the gate cannot render a verdict (baseline red, anchor drift, hang, failed restore, or
#         a control going red)
set -uo pipefail

# The worktree this script lives in, and no other: see mutate_flowkey_families.sh.
OWN_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)" # tests/shell/ -> the worktree root
cd "$(git rev-parse --show-toplevel)" || exit 2
if [[ "$PWD" != "$OWN_ROOT" ]]; then
    echo "🔴 refusing to run: git says the top level here is" >&2
    echo "     $PWD" >&2
    echo "   but this script belongs to" >&2
    echo "     $OWN_ROOT" >&2
    echo "   Run it from inside its own worktree. A mutation gate must never edit another" >&2
    echo "   checkout's files." >&2
    exit 2
fi

BUILD_DIR="${BUILD_DIR:-build}"
TEST_TIMEOUT="${TEST_TIMEOUT:-600}"
TARGET=test_routing_strategy
BIN="$BUILD_DIR/bin/$TARGET"
GUARD=tools/build_guard/guarded_build.sh

OBS=src/ndt_core/collection/ObservedPath.cpp
COLL=src/ndt_core/collection/FlowLinkUsageCollector.cpp
SFLOW=include/common_types/SFlowType.hpp
PATHS=src/ndt_core/power_management/P4PathVisibility.cpp
FILES=("$OBS" "$COLL" "$SFLOW" "$PATHS")

# --- 0. self-check ------------------------------------------------------------------------------
if ! bash -n "${BASH_SOURCE[0]}"; then
    echo "🔴 this script does not parse" >&2; exit 2
fi
command -v timeout >/dev/null || { echo "🔴 GNU timeout is required" >&2; exit 2; }
[[ -d "$BUILD_DIR" ]] || { echo "🔴 no configured build dir at '$BUILD_DIR'" >&2; exit 2; }
[[ -x "$GUARD" ]] || { echo "🔴 $GUARD is missing: this gate must not build bare" >&2; exit 2; }

# --- 1. anchors ---------------------------------------------------------------------------------
# Declared before anything is touched, and every one must appear EXACTLY once.
declare -a ANCHOR_FILE ANCHOR_TEXT ANCHOR_NAME
add_anchor() { ANCHOR_NAME+=("$1"); ANCHOR_FILE+=("$2"); ANCHOR_TEXT+=("$3"); }

FORK='        if (outs > 1)'
WINDOW='        if (nowSteady - hop.lastMs > kObservedPathWindowMs)'
RULE1='    if (hops.empty() || nowSteady - newest > kFlowActiveWindowMs)'
RULE2='    if (!kept.empty() && heldLinkGone)'
RULE2_DROP='        kept = HeldPath{};'
UNUSED='        if (onChain.count(l) == 0)'
ARRIVING_INSERT='        if (arriving)
        {
            fresh.insert(*arriving);
        }'
RESOLVE='        const auto arriving = index.arrivingAt(hop.agentIp, hop.inPort);
        const auto leaving = index.leavingAt(hop.agentIp, hop.outPort);'
OLDEST='    const auto oldest = std::min_element('
ENDS_AT_DESTINATION='    if (!endsAtDestination)'
SOURCE_LINK='    if (!a || fresh.count(*a) == 0)'
NO_REPEAT='        if (!passed.insert(step.to).second)'
SAME_HOP='        if (hop.agentIp == agentIp && hop.inPort == inPort && hop.outPort == outPort)'
FRESH_EVICTION='    if (lastFreshEvictionMs != kNoFreshEviction &&'
AMBIGUOUS='    if (!inserted && it->second != link)'
PORT_ZERO='    if (port == 0)'
HOSTS_ONLY='            if (index.m_nodes[from].isHost)
            {
                for (const uint32_t ip : graph[from].ip)'
LABELS='    return computedPathEmpty ? "none" : "computed";'
HELD_LINK_DOWN='            return !index.contains(key) || index.isKnownDownLink(key);'
KNOWN_DOWN='    return edge.adminDisabled || edge.declaredDown || (edge.isEnabled && !edge.isUp);'
RULE5='    if (!kept.empty())
    {
        out.outcome = PathOutcome::Held;'
EVICTION_STAMP='        info.lastFreshEvictionMs = nowSteady;'
CROSS_KILL='    for (const uint32_t ip : ambiguousHosts)'
INITIAL_OUTCOME='    PathOutcome pathOutcome = PathOutcome::Nothing;'
ANNOTATION_SOURCE='        auto pathIt = row.find("computed_path");'
ROW_PATH='        j["path"] = observed::pathToJson(observed::shownPath(flowInfo));'
ROW_COMPUTED='        j["computed_path"] = observed::pathToJson(flowInfo.flowPath);'
LOOP_CALL='        updateObservedPaths();'
INGEST_NEW='                    stats.packetQueue.push({scaledBytes,
                                            scaledPackets,
                                            utils::getCurrentTimeMillisSteadyClock()});
                    observed::recordHop(info,'
INGEST_EXISTING='                    info.endTime = utils::getCurrentTimeMillisSystemClock();
                    observed::recordHop(info,'
UNUSABLE='    return isKnownDown(edge) || graph[from].adminPoweredOff || graph[to].adminPoweredOff;'
INDEX_UNUSABLE='            link.knownDown = isUnusableForPath(graph, from, to, edge);'
WALK_CHECK='        if (isUnusableForPath(snapshot, from, to, snapshot[edge]))'
WALK_FAIL='            out.ok = false;
            out.failure = deadElement(snapshot, from, to, snapshot[edge]);'
WALK_RECORD='            out.failure = deadElement(snapshot, from, to, snapshot[edge]);'
OTHER_HOST='            if (std::find(ips.begin(), ips.end(), key.dstIP) != ips.end())'
TABLE_OR_RULE='            if (!knowsSwitch(dpid))'
FIRST_AT_PORT='firstEdgeAtPort(const Graph& graph, uint64_t dpid, uint32_t port)
{
    for (auto [it, end] = boost::edges(graph); it != end; ++it)
    {
        const EdgeProperties& edge = graph[*it];
        if (edge.srcDpid == dpid && edge.srcInterface == port)
        {
            return *it;
        }
    }
    return std::nullopt;
}'
PASS_SNAPSHOT='        const Graph snapshot = keys.empty() ? Graph{} : m_topologyAndFlowMonitor->getGraph();'
CONTROL_OBS='// [Co-developed with claude code -- Adam]
// See ObservedPath.hpp for what is decided here and why.'
CONTROL_COLL='// [Co-developed with claude code -- Adam]
// The observed path, once per pass.'
CONTROL_HDR='struct HopRecord
{'
CONTROL_PATHS='void
annotateFlowRows(nlohmann::json& rows, const FlowStatsByDpid& stats)'

add_anchor "fork"                "$OBS"   "$FORK"
add_anchor "window"              "$OBS"   "$WINDOW"
add_anchor "rule1"               "$OBS"   "$RULE1"
add_anchor "rule2"               "$OBS"   "$RULE2"
add_anchor "rule2-drop"          "$OBS"   "$RULE2_DROP"
add_anchor "unused"              "$OBS"   "$UNUSED"
add_anchor "arriving-insert"     "$OBS"   "$ARRIVING_INSERT"
add_anchor "resolve"             "$OBS"   "$RESOLVE"
add_anchor "oldest"              "$OBS"   "$OLDEST"
add_anchor "ends-at-destination" "$OBS"   "$ENDS_AT_DESTINATION"
add_anchor "source-link"         "$OBS"   "$SOURCE_LINK"
add_anchor "no-repeat"           "$OBS"   "$NO_REPEAT"
add_anchor "same-hop"            "$OBS"   "$SAME_HOP"
add_anchor "fresh-eviction"      "$OBS"   "$FRESH_EVICTION"
add_anchor "ambiguous"           "$OBS"   "$AMBIGUOUS"
add_anchor "port-zero"           "$OBS"   "$PORT_ZERO"
add_anchor "hosts-only"          "$OBS"   "$HOSTS_ONLY"
add_anchor "labels"              "$OBS"   "$LABELS"
add_anchor "held-link-down"      "$OBS"   "$HELD_LINK_DOWN"
add_anchor "known-down"          "$OBS"   "$KNOWN_DOWN"
add_anchor "rule5"               "$OBS"   "$RULE5"
add_anchor "eviction-stamp"      "$OBS"   "$EVICTION_STAMP"
add_anchor "cross-kill"          "$OBS"   "$CROSS_KILL"
add_anchor "unusable"            "$OBS"   "$UNUSABLE"
add_anchor "index-unusable"      "$OBS"   "$INDEX_UNUSABLE"
add_anchor "walk-check"          "$OBS"   "$WALK_CHECK"
add_anchor "walk-fail"           "$OBS"   "$WALK_FAIL"
add_anchor "walk-record"         "$OBS"   "$WALK_RECORD"
add_anchor "other-host"          "$OBS"   "$OTHER_HOST"
add_anchor "table-or-rule"       "$OBS"   "$TABLE_OR_RULE"
add_anchor "first-at-port"       "$OBS"   "$FIRST_AT_PORT"
add_anchor "control-obs"         "$OBS"   "$CONTROL_OBS"
add_anchor "row-path"            "$COLL"  "$ROW_PATH"
add_anchor "row-computed"        "$COLL"  "$ROW_COMPUTED"
add_anchor "loop-call"           "$COLL"  "$LOOP_CALL"
add_anchor "pass-snapshot"       "$COLL"  "$PASS_SNAPSHOT"
add_anchor "ingest-new"          "$COLL"  "$INGEST_NEW"
add_anchor "ingest-existing"     "$COLL"  "$INGEST_EXISTING"
add_anchor "control-coll"        "$COLL"  "$CONTROL_COLL"
add_anchor "initial-outcome"     "$SFLOW" "$INITIAL_OUTCOME"
add_anchor "control-hdr"         "$SFLOW" "$CONTROL_HDR"
add_anchor "annotation-source"   "$PATHS" "$ANNOTATION_SOURCE"
add_anchor "control-paths"       "$PATHS" "$CONTROL_PATHS"

# grep -cF splits a multi-line pattern into lines; the exact count comes from python.
count_exact() {
    python3 - "$1" "$2" <<'PYCOUNT'
import sys, pathlib
sys.stdout.write(str(pathlib.Path(sys.argv[1]).read_text().count(sys.argv[2])))
PYCOUNT
}

echo "=== anchor uniqueness (exact substring count must be 1) ==="
anchor_ok=1
for i in "${!ANCHOR_NAME[@]}"; do
    n=$(count_exact "${ANCHOR_FILE[$i]}" "${ANCHOR_TEXT[$i]}")
    first=${ANCHOR_TEXT[$i]%%$'\n'*}
    g=$(/usr/bin/grep -cF -- "$first" "${ANCHOR_FILE[$i]}")
    printf '  %-20s %-52s exact=%s  grep(first line)=%s\n' \
        "${ANCHOR_NAME[$i]}" "${ANCHOR_FILE[$i]}" "$n" "$g"
    [[ "$n" == 1 ]] || { echo "     🔴 exact count must be 1"; anchor_ok=0; }
done
[[ "$anchor_ok" == 1 ]] || { echo "🔴 anchors have drifted; this gate cannot render a verdict" >&2; exit 2; }

# --- 2. snapshot --------------------------------------------------------------------------------
BK=$(mktemp -d)
declare -A SNAP SHA
for f in "${FILES[@]}"; do
    s="$BK/$(echo "$f" | md5sum | cut -c1-12).snap"
    cp -p "$f" "$s"; SNAP["$f"]="$s"; SHA["$f"]=$(sha256sum "$f" | cut -d' ' -f1)
done

# Idempotent, and a restore that changes a file also touches it: see mutate_flowkey_families.sh.
restore() {
    local f
    for f in "${FILES[@]}"; do
        if cmp -s "${SNAP[$f]}" "$f"; then
            continue
        fi
        cp -p "${SNAP[$f]}" "$f"
        touch "$f"
    done
}
trap 'restore; rm -rf "$BK"' EXIT

BIN_SHA_BEFORE="(absent)"
[[ -f "$BIN" ]] && BIN_SHA_BEFORE=$(sha256sum "$BIN" | cut -c1-16)

# --- 3. build + run helpers ---------------------------------------------------------------------
build() {
    JOBS=1 LOCK_WAIT=10800 "$GUARD" cmake --build "$BUILD_DIR" --target "$TARGET" >/dev/null 2>&1
}

# run_tests <gtest_filter>  ->  sets STATUS RC OUT FAILED CRASHED_IN
run_tests() {
    OUT=$(timeout "$TEST_TIMEOUT" "$BIN" --gtest_filter="$1" 2>&1); RC=$?
    FAILED=$(sed -n 's/^\[  FAILED  \] \([A-Za-z_][A-Za-z0-9_]*\.[A-Za-z0-9_]*\).*/\1/p' <<<"$OUT" \
             | sort -u | tr '\n' ' ')
    CRASHED_IN=""
    if (( RC == 124 )); then
        STATUS=hang
    elif (( RC > 128 )); then
        STATUS=crash
        CRASHED_IN=$(sed -n 's/^\[ RUN      \] \(.*\)$/\1/p' <<<"$OUT" | tail -1)
    elif (( RC != 0 )); then
        STATUS=fail
    else
        STATUS=pass
    fi
}

is_red() {
    [[ " $FAILED " == *" $1 "* ]] && return 0
    [[ "$STATUS" == crash && "$CRASHED_IN" == "$1" ]] && return 0
    return 1
}

# The suites this gate reasons about.
SCOPE='ObservedPathDecide.*:ObservedPathHops.*:ObservedPathIndex.*:ObservedPathWalk.*:ObservedPathRows.*:ObservedPathLoop.*:P4PathVisibility.*:FlowKeyFamiliesTest.*'
in_scope() {
    case "$1" in
        ObservedPathDecide.*|ObservedPathHops.*|ObservedPathIndex.*|ObservedPathWalk.*|ObservedPathRows.*|ObservedPathLoop.*|P4PathVisibility.*|FlowKeyFamiliesTest.*) return 0 ;;
        *) return 1 ;;
    esac
}

# --- 4. baseline --------------------------------------------------------------------------------
echo
echo "=== baseline (unmutated working tree) must build and be green ==="
# A binary left by a previous run can never be the baseline: touch, then build.
touch "${FILES[@]}"
if ! build; then
    echo "🔴 THE BASELINE DOES NOT COMPILE. Nothing below means anything." >&2
    JOBS=1 LOCK_WAIT=10800 "$GUARD" cmake --build "$BUILD_DIR" --target "$TARGET" 2>&1 | tail -40 >&2
    exit 2
fi
BASELINE_BIN_SHA=$(sha256sum "$BIN" 2>/dev/null | cut -c1-16)
run_tests '*'
case "$STATUS" in
  pass)  echo "  ok       baseline green ($(/usr/bin/grep -c '^\[       OK \]' <<<"$OUT") cases)" ;;
  crash) echo "🔴 BASELINE DIED OF SIGNAL $((RC-128)) while running: ${CRASHED_IN:-<unknown>}" >&2
         exit 2 ;;
  hang)  echo "🔴 BASELINE HUNG (>${TEST_TIMEOUT}s). Not a red; the gate cannot proceed." >&2
         exit 2 ;;
  *)     scope_red=0
         echo "  baseline is NOT fully green. Failing tests:"
         for t in $FAILED; do
             if in_scope "$t"; then echo "     🔴 IN SCOPE      $t"; scope_red=1
             else echo "     ⚠️  out of scope  $t"; fi
         done
         if [[ "$scope_red" == 1 ]]; then
             echo "🔴 A test this gate depends on is already red before any mutation." >&2
             exit 2
         fi
         echo "  ⚠️  proceeding: every red is outside $SCOPE, so it cannot affect the verdicts"
         echo "     below -- but SOMEONE MUST FIX THE ABOVE."
         ;;
esac

# --- 5. mutations -------------------------------------------------------------------------------
MUTATIONS=0
SURVIVORS=0

# apply <file> <old> <new> -- the body is the python heredoc and nothing else, so that
# check_gate_anchors.py can read this gate (see mutate_flowkey_families.sh).
apply() {
    python3 - "$1" "$2" "$3" <<'PY'
import sys, pathlib
path, old, new = sys.argv[1], sys.argv[2], sys.argv[3]
p = pathlib.Path(path); s = p.read_text()
if s.count(old) != 1:
    sys.stderr.write("anchor count %d, expected 1\n" % s.count(old)); sys.exit(1)
p.write_text(s.replace(old, new, 1))
PY
}

# mutate <label> <file> <old> <new> <expect-test...>
mutate() {
    local label="$1" file="$2" old="$3" new="$4"; shift 4
    local expected=("$@")
    MUTATIONS=$((MUTATIONS + 1))
    printf '\n=== %d. %s ===\n' "$MUTATIONS" "$label"
    printf '  expect red: %s\n' "${expected[*]}"

    if ! apply "$file" "$old" "$new"; then
        echo "  🔴 SURVIVED (anchor could not be applied) -- this proves nothing about the tests"
        SURVIVORS=$((SURVIVORS + 1)); restore; return
    fi
    if ! build; then
        echo "  🔴 SURVIVED (mutant does not compile) -- this proves nothing about the tests"
        SURVIVORS=$((SURVIVORS + 1)); restore; return
    fi

    local filter="" t
    for t in "${expected[@]}"; do filter+="$t:"; done
    run_tests "${filter%:}"

    local missed=() got=()
    for t in "${expected[@]}"; do
        if is_red "$t"; then got+=("$t"); else missed+=("$t"); fi
    done

    if [[ "$STATUS" == hang ]]; then
        echo "  🔴 HUNG (>${TEST_TIMEOUT}s) -- not a red, and not a catch"
        SURVIVORS=$((SURVIVORS + 1))
    elif [[ ${#missed[@]} -eq 0 ]]; then
        if [[ "$STATUS" == crash ]]; then
            printf '  ✅ caught  reason=crash (signal %d, died in %s)\n' "$((RC-128))" "$CRASHED_IN"
        else
            printf '  ✅ caught  reason=assert  red: %s\n' "${got[*]}"
        fi
    else
        printf '  🔴 SURVIVED -- these stayed green: %s\n' "${missed[*]}"
        [[ -n "$FAILED" ]] && printf '     (something else went red: %s -- the gate fires, but not\n     for the reason the design claims)\n' "$FAILED"
        SURVIVORS=$((SURVIVORS + 1))
    fi
    restore
}

# --- the decision (ObservedPath.cpp) ---

mutate "O1 a fork is followed down its first branch" "$OBS" \
"$FORK" \
'        if (false && outs > 1)' \
    ObservedPathDecide.AForkKeepsTheHeldChain

mutate "O2 W is 999 ms" "$OBS" \
"$WINDOW" \
'        if (nowSteady - hop.lastMs >= kObservedPathWindowMs)' \
    ObservedPathDecide.AHopIsFreshForExactlyOneSecond

mutate "O3 W is 1001 ms" "$OBS" \
"$WINDOW" \
'        if (nowSteady - hop.lastMs > kObservedPathWindowMs + 1)' \
    ObservedPathDecide.AHopIsFreshForExactlyOneSecond

mutate "O4 rule 1 skipped: an inactive flow keeps its held chain" "$OBS" \
"$RULE1" \
'    if (false)' \
    ObservedPathDecide.AHeldChainEndsWhenTheFlowIsInactiveOrALinkOfItLeavesTheGraph

mutate "O5 rule 2 skipped: a chain whose link left the graph is still held" "$OBS" \
"$RULE2" \
'    if (false && heldLinkGone)' \
    ObservedPathDecide.AHeldChainEndsWhenTheFlowIsInactiveOrALinkOfItLeavesTheGraph

mutate "O6 rule 2 ends the pass instead of going on to rule 3" "$OBS" \
"$RULE2_DROP" \
'        return Decision{PathOutcome::Nothing, HeldPath{}, Reason::Inactive, true};' \
    ObservedPathDecide.AHeldChainEndsWhenTheFlowIsInactiveOrALinkOfItLeavesTheGraph

mutate "O7 a sampled link off the chain is allowed" "$OBS" \
"$UNUSED" \
'        if (false && onChain.count(l) == 0)' \
    ObservedPathDecide.AFreshLinkOffTheChainIsNotAccepted

mutate "O8 a side that resolves to nothing blocks acceptance" "$OBS" \
"$ARRIVING_INSERT" \
'        if (arriving)
        {
            fresh.insert(*arriving);
        }
        else
        {
            fresh.clear();
            break;
        }' \
    ObservedPathDecide.AHopThatNamesNoLinkIsIgnoredAndAOneSidedHopStillCounts

mutate "O9 the arriving and leaving links are swapped" "$OBS" \
"$RESOLVE" \
'        const auto arriving = index.leavingAt(hop.agentIp, hop.inPort);
        const auto leaving = index.arrivingAt(hop.agentIp, hop.outPort);' \
    ObservedPathDecide.TheChainIsWrittenAsTheWalkWritesTheSameRoute

mutate "O10 a chain that stops at a switch is accepted as far as it goes" "$OBS" \
"$ENDS_AT_DESTINATION" \
'    if (!endsAtDestination && index.node(at).isHost)' \
    ObservedPathDecide.AChainThatStopsAtASwitchIsNotAccepted

mutate "O11 the source host's link need not be sampled" "$OBS" \
"$SOURCE_LINK" \
'    if (!a)' \
    ObservedPathDecide.NoSourceHostLinkMeansNoChain

mutate "O12 a node may repeat" "$OBS" \
"$NO_REPEAT" \
'        if (false && !passed.insert(step.to).second)' \
    ObservedPathDecide.ACycleIsRefusedAndTheCallReturns

mutate "O13 a recent fresh eviction is ignored" "$OBS" \
"$FRESH_EVICTION" \
'    if (false &&' \
    ObservedPathDecide.AFreshRecordEvictedBlocksAcceptanceForOneWindow

mutate "O14 a chain that ends at any host is accepted" "$OBS" \
"$ENDS_AT_DESTINATION" \
'    if (!endsAtDestination && !index.node(at).isHost)' \
    ObservedPathDecide.AChainThatReachesAnotherHostIsNotAccepted

# --- the hop records (ObservedPath.cpp) ---

mutate "H1 a full list replaces its newest record" "$OBS" \
"$OLDEST" \
'    const auto oldest = std::max_element(' \
    ObservedPathHops.AFullListReplacesItsOldestRecord

mutate "H2 every sample appends a record" "$OBS" \
"$SAME_HOP" \
'        if (false)' \
    FlowKeyFamiliesTest.ASecondSampleOfTheSameHopRefreshesItsRecord

# --- the graph index (ObservedPath.cpp) ---

mutate "I1 a key two links share resolves to the first one found" "$OBS" \
"$AMBIGUOUS" \
'    if (false && !inserted && it->second != link)' \
    ObservedPathIndex.AmbiguousKeysPortZeroAndSwitchAddressesResolveToNothing

mutate "I2 port 0 is looked up" "$OBS" \
"$PORT_ZERO" \
'    if (false)' \
    ObservedPathIndex.AmbiguousKeysPortZeroAndSwitchAddressesResolveToNothing

mutate "I3 a switch's addresses key host links too" "$OBS" \
"$HOSTS_ONLY" \
'            if (true)
            {
                for (const uint32_t ip : graph[from].ip)' \
    ObservedPathIndex.AmbiguousKeysPortZeroAndSwitchAddressesResolveToNothing

# --- the rows the API serves ---

mutate "S1 path_source swaps computed and none" "$OBS" \
"$LABELS" \
'    return computedPathEmpty ? "computed" : "none";' \
    ObservedPathRows.ARowWithNoChainSaysWhetherItHasAComputedPath

mutate "S2 a row no pass has decided starts as observed" "$SFLOW" \
"$INITIAL_OUTCOME" \
'    PathOutcome pathOutcome = PathOutcome::Observed;' \
    ObservedPathRows.ARowBeforeItsFirstPassShowsTheComputedPath

mutate "S3 the row's path is always the walk" "$COLL" \
"$ROW_PATH" \
'        j["path"] = observed::pathToJson(flowInfo.flowPath);' \
    ObservedPathRows.TheLinksAFlowWasSampledOnAreItsPathAndTheWalkStaysBeside \
    ObservedPathRows.AFullChainIsThePathWhenThereIsNoWalk

mutate "S4 path_unconfirmed_at is computed on path" "$PATHS" \
"$ANNOTATION_SOURCE" \
'        auto pathIt = row.find("path");' \
    P4PathVisibility.TheMarkDescribesTheComputedPathAndFallsBackToPath

mutate "O15 rule 2 ignores whether a held link is known to be down" "$OBS" \
"$HELD_LINK_DOWN" \
'            return !index.contains(key);' \
    ObservedPathDecide.AHeldChainEndsWhenALinkOfItWentDown

mutate "O17 a link never seen up counts as down" "$OBS" \
"$KNOWN_DOWN" \
'    return edge.adminDisabled || edge.declaredDown || !edge.isUp;' \
    ObservedPathDecide.AHeldChainStaysOverALinkNeverSeenUp

mutate "O18 an operator's disable does not count as down" "$OBS" \
"$KNOWN_DOWN" \
'    return edge.declaredDown || (edge.isEnabled && !edge.isUp);' \
    ObservedPathDecide.AHeldChainEndsWhenAnOperatorDisablesALinkOfIt

mutate "O19 a declared failure does not count as down" "$OBS" \
"$KNOWN_DOWN" \
'    return edge.adminDisabled || (edge.isEnabled && !edge.isUp);' \
    ObservedPathDecide.AHeldChainEndsWhenALinkOfItIsDeclaredDown

mutate "O16 rule 5 skipped: a refused pass drops the held chain" "$OBS" \
"$RULE5" \
'    if (false)
    {
        out.outcome = PathOutcome::Held;' \
    ObservedPathDecide.AForkKeepsTheHeldChain

mutate "H3 evicting a fresh record leaves no stamp" "$OBS" \
"$EVICTION_STAMP" \
'        (void)info.lastFreshEvictionMs;' \
    ObservedPathDecide.AFreshRecordEvictedBlocksAcceptanceForOneWindow

mutate "I4 an address found twice in one direction still names a link in the other" "$OBS" \
"$CROSS_KILL" \
'    for (const uint32_t ip : std::set<uint32_t>{})' \
    ObservedPathIndex.AnAddressFoundTwiceInOneDirectionGivesNoLinkInEither

mutate "S5 the row's computed_path is the shown path" "$COLL" \
"$ROW_COMPUTED" \
'        j["computed_path"] = observed::pathToJson(observed::shownPath(flowInfo));' \
    ObservedPathRows.TheLinksAFlowWasSampledOnAreItsPathAndTheWalkStaysBeside

mutate "G3 the 1 Hz loop never runs the observed-path pass" "$COLL" \
"$LOOP_CALL" \
'        (void)0;' \
    ObservedPathLoop.TheRunningPathLoopDecidesTheObservedPath

# --- the walk of the forwarding tables, and a dead element (ObservedPath.cpp, the collector) ---

mutate "W1 a powered-off switch at either end leaves a link usable" "$OBS" \
"$UNUSABLE" \
'    return isKnownDown(edge);' \
    ObservedPathDecide.AHeldChainEndsWhenASwitchOfItIsPoweredOff \
    ObservedPathLoop.AWalkThroughASwitchPoweredOffWhileRunningEmpties \
    ObservedPathWalk.ASwitchPoweredOffButStillReachableEndsTheWalk

mutate "W2 the walk does not check the link it crossed" "$OBS" \
"$WALK_CHECK" \
'        if (false && isUnusableForPath(snapshot, from, to, snapshot[edge]))' \
    ObservedPathLoop.AWalkThroughASwitchPoweredOffWhileRunningEmpties \
    ObservedPathLoop.AWalkAcrossALinkDeclaredDownWhileRunningEmpties

mutate "W3 an unreachable switch counts as powered off" "$OBS" \
"$UNUSABLE" \
'    return isKnownDown(edge) || !graph[from].isUp || !graph[to].isUp;' \
    ObservedPathLoop.AnUnreachableSwitchNotPoweredOffKeepsTheWalk

mutate "W4 a walk that reaches a dead element is served as far as it got" "$OBS" \
"$WALK_FAIL" \
'            out.failure = deadElement(snapshot, from, to, snapshot[edge]);' \
    ObservedPathLoop.AWalkThroughASwitchPoweredOffWhileRunningEmpties

mutate "W5 a dead element records no kind and no key" "$OBS" \
"$WALK_RECORD" \
'            out.failure = deadElement(snapshot, from, to, snapshot[edge]);
            out.failure = WalkFailure{};' \
    ObservedPathWalk.TheHostsOwnSwitchPoweredOffEndsTheWalkBeforeAnyLookup \
    ObservedPathWalk.ALinkKnownToBeDownEndsTheWalk

mutate "W6 the source host's link is not checked" "$OBS" \
"$WALK_CHECK" \
'        if (hop > 0 && isUnusableForPath(snapshot, from, to, snapshot[edge]))' \
    ObservedPathWalk.TheHostsOwnSwitchPoweredOffEndsTheWalkBeforeAnyLookup

mutate "W7 the graph is copied once, not once per pass" "$COLL" \
"$PASS_SNAPSHOT" \
'        static const Graph snapshot = keys.empty() ? Graph{} : m_topologyAndFlowMonitor->getGraph();' \
    ObservedPathLoop.AWalkThroughASwitchPoweredOffWhileRunningEmpties \
    ObservedPathLoop.AWalkAcrossALinkDeclaredDownWhileRunningEmpties

mutate "W8 every link is unusable" "$OBS" \
"$UNUSABLE" \
'    return true || isKnownDown(edge) || graph[from].adminPoweredOff || graph[to].adminPoweredOff;' \
    ObservedPathLoop.AWalkThroughALiveSwitchIsKept \
    ObservedPathWalk.ALinkNeverSeenUpDoesNotEndTheWalk \
    ObservedPathWalk.OnlyTheDirectionCrossedIsRead

mutate "W9 a link known to be down stays usable" "$OBS" \
"$UNUSABLE" \
'    return (false && isKnownDown(edge)) || graph[from].adminPoweredOff || graph[to].adminPoweredOff;' \
    ObservedPathLoop.AWalkAcrossALinkDeclaredDownWhileRunningEmpties \
    ObservedPathWalk.ALinkKnownToBeDownEndsTheWalk \
    ObservedPathWalk.ALinkStillDownAfterAPowerOnEndsTheWalk

mutate "P1 the held chains' index ignores a powered-off switch" "$OBS" \
"$INDEX_UNUSABLE" \
'            link.knownDown = isKnownDown(edge);' \
    ObservedPathDecide.AHeldChainEndsWhenASwitchOfItIsPoweredOff \
    ObservedPathIndex.ALinkWithAPoweredOffEndReadsKnownDown

mutate "W10 a walk that reaches another host is served as if it reached the destination" "$OBS" \
"$OTHER_HOST" \
'            if (true || std::find(ips.begin(), ips.end(), key.dstIP) != ips.end())' \
    ObservedPathWalk.AWalkThatReachesAnotherHostEndsAtTheLastSwitch

mutate "W11 no flow table and no matching rule are swapped" "$OBS" \
"$TABLE_OR_RULE" \
'            if (knowsSwitch(dpid))' \
    ObservedPathWalk.TheOtherFailuresKeepTheirKeysAndMessages

mutate "W12 the walk takes the last link on a port, not the first" "$OBS" \
"$FIRST_AT_PORT" \
'firstEdgeAtPort(const Graph& graph, uint64_t dpid, uint32_t port)
{
    std::optional<Graph::edge_descriptor> last;
    for (auto [it, end] = boost::edges(graph); it != end; ++it)
    {
        const EdgeProperties& edge = graph[*it];
        if (edge.srcDpid == dpid && edge.srcInterface == port)
        {
            last = *it;
        }
    }
    return last;
}' \
    ObservedPathWalk.TheEdgeTakenIsTheFirstMatchInTheGraphsEdgeOrder

mutate "W13 a link into a host is not checked: the host test serves it first" "$OBS" \
"$WALK_CHECK" \
'        if (snapshot[to].dpid != 0 && isUnusableForPath(snapshot, from, to, snapshot[edge]))' \
    ObservedPathWalk.ALinkKnownToBeDownEndsTheWalk

# --- the ingest (FlowLinkUsageCollector.cpp) ---

mutate "G1 a new flow's first sample records no hop" "$COLL" \
"$INGEST_NEW" \
'                    stats.packetQueue.push({scaledBytes,
                                            scaledPackets,
                                            utils::getCurrentTimeMillisSteadyClock()});
                    if (false) observed::recordHop(info,' \
    FlowKeyFamiliesTest.ASampleRecordsWhereItWasTakenOnItsFlow

mutate "G2 a later sample of a known flow records no hop" "$COLL" \
"$INGEST_EXISTING" \
'                    info.endTime = utils::getCurrentTimeMillisSystemClock();
                    if (false) observed::recordHop(info,' \
    FlowKeyFamiliesTest.ASecondSampleOfTheSameHopRefreshesItsRecord

# --- 6. negative controls -----------------------------------------------------------------------
# One per file. They must SURVIVE; see mutate_flowkey_families.sh for why the controls call
# `apply` directly at the call site.
CONTROL_BAD=0

classify_control() {
    if ! build; then
        echo "  🔴 CONTROL DOES NOT COMPILE -- a comment broke the build; the anchor is wrong"
        CONTROL_BAD=1; restore; return
    fi
    run_tests "$SCOPE"
    case "$STATUS" in
      pass)  echo "  ✅ survived -- a comment changes nothing, so the catches above are about behaviour" ;;
      crash) echo "  🔴 CONTROL DIED OF SIGNAL $((RC-128)) in ${CRASHED_IN:-<unknown>}"; CONTROL_BAD=1 ;;
      hang)  echo "  🔴 CONTROL HUNG"; CONTROL_BAD=1 ;;
      *)     echo "  🔴 CONTROL WENT RED: $FAILED"
             echo "     This gate cannot tell an edit from a behaviour change. Every catch above is void."
             CONTROL_BAD=1 ;;
    esac
    restore
}

printf '\n=== CONTROL (comment in ObservedPath.cpp -- MUST survive) ===\n'
if apply "$OBS" \
"$CONTROL_OBS" \
'// mutation-gate negative control: text with no behaviour
// [Co-developed with claude code -- Adam]
// See ObservedPath.hpp for what is decided here and why.'; then
    classify_control
else
    echo "  🔴 CONTROL anchor could not be applied"; CONTROL_BAD=1; restore
fi

printf '\n=== CONTROL (comment in the collector -- MUST survive) ===\n'
if apply "$COLL" \
"$CONTROL_COLL" \
'// mutation-gate negative control: text with no behaviour
// [Co-developed with claude code -- Adam]
// The observed path, once per pass.'; then
    classify_control
else
    echo "  🔴 CONTROL anchor could not be applied"; CONTROL_BAD=1; restore
fi

printf '\n=== CONTROL (comment in SFlowType.hpp -- MUST survive) ===\n'
if apply "$SFLOW" \
"$CONTROL_HDR" \
'// mutation-gate negative control: text with no behaviour
struct HopRecord
{'; then
    classify_control
else
    echo "  🔴 CONTROL anchor could not be applied"; CONTROL_BAD=1; restore
fi

printf '\n=== CONTROL (comment in P4PathVisibility.cpp -- MUST survive) ===\n'
if apply "$PATHS" \
"$CONTROL_PATHS" \
'// mutation-gate negative control: text with no behaviour
void
annotateFlowRows(nlohmann::json& rows, const FlowStatsByDpid& stats)'; then
    classify_control
else
    echo "  🔴 CONTROL anchor could not be applied"; CONTROL_BAD=1; restore
fi

# --- 7. verdict ---------------------------------------------------------------------------------
# One rebuild after the final restore, checked by its output: the final binary must be the
# baseline binary (see mutate_flowkey_families.sh).
restore
REBUILD_OK=1
if ! build; then
    REBUILD_OK=0
fi
FINAL_BIN_SHA=$(sha256sum "$BIN" 2>/dev/null | cut -c1-16)

printf '\n=== restore ===\n'
ok=1
for f in "${FILES[@]}"; do
    now=$(sha256sum "$f" | cut -d' ' -f1)
    if [[ "$now" != "${SHA[$f]}" ]]; then
        echo "  🔴 NOT RESTORED: $f  (${now:0:16} != ${SHA[$f]:0:16})  DO NOT COMMIT"; ok=0
    elif ! cmp -s "${SNAP[$f]}" "$f"; then
        echo "  🔴 NOT BYTE-IDENTICAL: $f  DO NOT COMMIT"; ok=0
    fi
done
[[ "$ok" == 1 ]] && echo "  every file byte-identical to the pre-run snapshot"
if [[ "$REBUILD_OK" == 1 ]]; then
    echo "  rebuilt from the restored tree"
else
    echo "  🔴 THE RESTORED TREE DOES NOT BUILD -- the binary on disk is whatever the last"
    echo "     mutation left. Do not run another gate against it."
    ok=0
fi
echo "  test binary: $FINAL_BIN_SHA (baseline $BASELINE_BIN_SHA, on disk before this run $BIN_SHA_BEFORE)"
if [[ "$FINAL_BIN_SHA" != "$BASELINE_BIN_SHA" ]]; then
    echo "  🔴 THE FINAL BINARY IS NOT THE BASELINE BINARY. Same sources, different artifact:"
    echo "     either the rebuild above was a no-op and this is some mutant's build, or this"
    echo "     build is not reproducible. Either way nothing may be measured on it."
    ok=0
fi

printf '\n=== verdict ===\n'
printf '  %d mutations, %d survived\n' "$MUTATIONS" "$SURVIVORS"
[[ "$CONTROL_BAD" == 1 ]] && echo "  a control FAILED -- the gate has no discriminating power"

if [[ "$ok" != 1 || "$CONTROL_BAD" == 1 ]]; then exit 2; fi
if (( SURVIVORS > 0 )); then exit 1; fi
exit 0
