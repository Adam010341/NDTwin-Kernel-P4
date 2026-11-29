#!/usr/bin/env bash
#
# Mutation gate for the route role that goes through one next-hop table: the binding
# (route_binding._resolve_via_next), the manifest shape (app_package._route_via_next), the join in
# /stats/flow (ryu_flow_stats._render_via_next), the --role-ipv4-route keys (convert.py), and the
# lines conversion, `ndt up p4 --app` and pre-flight print about it (convert.py, one_step.py,
# preflight.py, ndt's help).
#
# [Co-developed with claude code -- Adam]
#
# 🔴 EVERY NEW TEST HAS TO HAVE BEEN SEEN RED. Each mutation names the one test that must go red
# (as Class.method), and every test any mutation reddened is recorded. The new tests are the two
# modules in NEW_MODULES, enumerated by the unittest loader from the unmutated copy; one that no
# mutation reddened FAILS THE GATE by name. This work adds no test to any other module the gate
# runs: those modules are here so that the mutations of the dispatch points show the one-step
# path and NDTwin's own pipeline going red too.
#
# 🔴 THE NEXT IDS ARE NOT PORT NUMBERS. J1 renders a route's next id as its output port, the bug a
# package whose next ids equal its ports cannot show; it must be killed on
# fixtures/two_step_route, where they differ.
#
# 🔴 THE MUTANT IS A COPY. p4_proxy/{proxy_agent,tests,mininet,p4_src}, tools/p4_exercise/ and
# tools/test_workflow/ndt are copied under a temp dir laid out like the repo, and the suites run
# there; nothing in the checkout is written (every source is re-hashed at the end). `setting/` and
# `doc/` are linked. The tools suites run with HOME pointed at an empty directory, as in
# mutate_roles_binding.sh, so test_convert's FixtureProvenance test skips (declared below).
#
# Usage:  tests/shell/mutate_two_step_route.sh
#         PROXY_PY=/path/to/python tests/shell/mutate_two_step_route.sh
# Exit:   0 every mutation caught, every control green, every new test seen red;
#         1 otherwise; 2 refused (no interpreter, or the baseline was red or skipped a test);
#         3 a source changed underneath the gate.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
BINDING="$REPO/p4_proxy/proxy_agent/route_binding.py"
STATS="$REPO/p4_proxy/proxy_agent/ryu_flow_stats.py"
PKG="$REPO/p4_proxy/mininet/app_package.py"
CONVERT="$REPO/tools/p4_exercise/convert.py"
ONESTEP="$REPO/tools/p4_exercise/one_step.py"
PREFLIGHT="$REPO/tools/p4_exercise/preflight.py"
NDT="$REPO/tools/test_workflow/ndt"
SOURCES=("$BINDING" "$STATS" "$PKG" "$CONVERT" "$ONESTEP" "$PREFLIGHT" "$NDT")

PROXY_MODULES="tests.test_route_next_table tests.test_ryu_flow_stats tests.test_flow_stats_route \
tests.test_route_binding tests.test_app_package tests.test_declared_links"
TOOLS_MODULES="test_route_next_table_flag test_convert test_one_step test_preflight"
#: ndt's help text is checked from tests/python (ndt is outside tools/p4_exercise).
HELP_TEST="tests/python/test_ndt_help_route_role.py"
#: The modules this work added: every test in them must be seen red by some mutation.
NEW_MODULES="tests.test_route_next_table test_route_next_table_flag test_ndt_help_route_role"

# The interpreter: a worktree has no venv of its own, so the main worktree is consulted, asked of
# git rather than spelled as somebody's home directory. Override with PROXY_PY= .
MAIN_WT="$(git -C "$REPO" worktree list --porcelain 2>/dev/null | awk '/^worktree /{print $2; exit}')"
PY=""
for c in "${PROXY_PY:-}" "$REPO/p4_proxy/venv/bin/python" "$REPO/p4_proxy/venv/bin/python3" \
         "${MAIN_WT:-/nonexistent}/p4_proxy/venv/bin/python"; do
    [[ -n "$c" && -x "$c" ]] || continue
    "$c" -c 'import fastapi, networkx, grpc; from p4.config.v1 import p4info_pb2' \
        >/dev/null 2>&1 || continue
    PY="$c"; break
done
[[ -n "$PY" ]] || {
    echo "REFUSE: found no interpreter with fastapi/networkx/grpc/p4runtime. Set PROXY_PY=." >&2
    exit 2
}
echo "interpreter: $PY"

BK=$(mktemp -d "${TMPDIR:-/tmp}/ndt-two-step-mutate-XXXXXX")
trap 'rm -rf "$BK"' EXIT
RED_LOG="$BK/ever_red.txt"
: > "$RED_LOG"

declare -A BASE_SHA
for f in "${SOURCES[@]}"; do BASE_SHA["$f"]=$(sha256sum "$f" | cut -d' ' -f1); done

SURVIVORS=0
MUTATIONS=0

lay_out() {   # $1 = a directory to become a repo-shaped copy
    local d="$1"
    mkdir -p "$d/p4_proxy/p4_src" "$d/tools/test_workflow" "$d/home" "$d/tmp"
    cp -r "$REPO/p4_proxy/proxy_agent" "$REPO/p4_proxy/tests" "$REPO/p4_proxy/mininet" \
          "$d/p4_proxy/"
    cp "$REPO/p4_proxy/p4_src/"*.p4 "$d/p4_proxy/p4_src/"
    cp -r "$REPO/p4_proxy/p4_src/build" "$d/p4_proxy/p4_src/" 2>/dev/null
    cp -r "$REPO/tools/p4_exercise" "$d/tools/"
    cp "$NDT" "$d/tools/test_workflow/ndt"
    mkdir -p "$d/tests/python"
    cp "$REPO/$HELP_TEST" "$d/$HELP_TEST"
    ln -s "$REPO/setting" "$d/setting"
    ln -s "$REPO/doc" "$d/doc"
    find "$d" -name __pycache__ -type d -prune -exec rm -rf {} + 2>/dev/null
}

# Both suites, one transcript. PYTHONDONTWRITEBYTECODE so a mutant can never be run from a .pyc of
# its unmutated self. rc is 124 if either run timed out.
run_against() {
    local d="$1" rc1 rc2 rc3
    ( cd "$d/p4_proxy" && HOME="$d/home" TMPDIR="$d/tmp" PYTHONPATH="$d/p4_proxy" \
        PYTHONDONTWRITEBYTECODE=1 timeout 300 "$PY" -m unittest $PROXY_MODULES -v 2>&1 )
    rc1=$?
    ( cd "$d/tools/p4_exercise/tests" && HOME="$d/home" TMPDIR="$d/tmp" PYTHONDONTWRITEBYTECODE=1 \
        timeout 300 env -u NDTWIN_TUTORIALS_DIR -u NDTWIN_P4DEV_VENV \
        "$PY" -m unittest $TOOLS_MODULES -v 2>&1 )
    rc2=$?
    ( cd "$d/tests/python" && HOME="$d/home" TMPDIR="$d/tmp" PYTHONDONTWRITEBYTECODE=1 \
        timeout 300 "$PY" -m unittest test_ndt_help_route_role -v 2>&1 )
    rc3=$?
    if [[ $rc1 -eq 124 || $rc2 -eq 124 || $rc3 -eq 124 ]]; then return 124; fi
    [[ $rc1 -eq 0 && $rc2 -eq 0 && $rc3 -eq 0 ]]
}

red_ids() {   # the ids of every FAIL/ERROR in a transcript, one per line
    sed -n -E 's/^(FAIL|ERROR): [^ ]+ \(([^)]*)\).*/\2/p' | sort -u
}

report() {   # $1 = mutation name, $2 = mutant dir, $3 = Class.method of the test that must go red
    local out rc reds
    MUTATIONS=$((MUTATIONS+1))
    out=$(run_against "$2"); rc=$?
    if [[ "$rc" -eq 124 ]]; then
        SURVIVORS=$((SURVIVORS+1))
        printf '  🔴 HUNG   %-70s (a suite never finished -- never a catch)\n' "$1"
        rm -rf "$2"; return
    fi
    reds=$(red_ids <<<"$out")
    printf '%s\n' "$reds" >> "$RED_LOG"
    if [[ "$rc" -ne 0 ]] && /usr/bin/grep -qE "\.$3\$" <<<"$reds"; then
        printf '  caught   %-70s (%s went red; %s red in all)\n' "$1" "$3" \
            "$(/usr/bin/grep -c . <<<"$reds")"
    else
        SURVIVORS=$((SURVIVORS+1))
        printf '  SURVIVED %-70s (%s stayed green -- that case proves nothing)\n' "$1" "$3"
        /usr/bin/grep -E '^(FAIL|ERROR|OK|Ran )' <<<"$out" | head -8 | sed 's/^/             /'
    fi
    rm -rf "$2"
}

# The parameters are NAMED so tests/shell/check_gate_anchors.py can read this gate. The anchor
# must occur exactly once, so a mutation cannot quietly land somewhere other than where it says.
mutant() {   # $1 = label, $2 = file to mutate, $3 = the anchor, $4 = its replacement
    local label="$1" file="$2" old="$3" new="$4"
    local d="$BK/$label"; mkdir -p "$d"
    lay_out "$d"
    python3 - "$d/${file#"$REPO/"}" "$old" "$new" <<'PY'
import sys
p, a, b = sys.argv[1], sys.argv[2], sys.argv[3]
s = open(p).read()
assert s.count(a) == 1, "anchor not unique (%d hits): %s" % (s.count(a), a[:70])
open(p, "w").write(s.replace(a, b))
PY
    echo "$d"
}

echo "baseline (must be green before any mutation):"
base="$BK/base"; mkdir -p "$base"; lay_out "$base"
if ! base_out=$(run_against "$base"); then
    /usr/bin/grep -E '^(Ran |OK|FAILED|FAIL:|ERROR:)' <<<"$base_out" | head -20
    echo "  baseline is RED -- fix that first, mutations prove nothing on a red baseline"
    exit 2
fi
/usr/bin/grep -E '^(Ran |OK)' <<<"$base_out" | sed 's/^/  /'
# A test the baseline skipped did not run, so a mutation only it catches would be scored
# SURVIVED: refuse instead (lib_gate_skips.sh). The one declared skip needs a p4lang-tutorials
# checkout under HOME, which is empty here on purpose.
source "$HERE/lib_gate_skips.sh"
gate_baseline_skips \
    'test_convert\.FixtureProvenance\.test_every_fixture_is_still_byte_identical_to_its_tutorials_original' \
    <<<"$base_out" || exit 2

NEW_IDS="$BK/new_ids.txt"
( cd "$base/p4_proxy" && PYTHONPATH="$base/p4_proxy:$base/tools/p4_exercise/tests:$base/tests/python" \
    HOME="$base/home" TMPDIR="$base/tmp" PYTHONDONTWRITEBYTECODE=1 \
    "$PY" - $NEW_MODULES > "$NEW_IDS.raw" <<'PY'
import importlib, sys, unittest
sys.path.insert(0, ".")
loader = unittest.TestLoader()
for name in sys.argv[1:]:
    module = importlib.import_module(name)
    for cls in [getattr(module, n) for n in dir(module)]:
        if (isinstance(cls, type) and issubclass(cls, unittest.TestCase)
                and cls.__module__ == module.__name__):
            for test in loader.getTestCaseNames(cls):
                print(f"ID {name}.{cls.__name__}.{test}")
PY
) || { echo "REFUSE: could not enumerate the new tests"; exit 2; }
sed -n 's/^ID //p' "$NEW_IDS.raw" > "$NEW_IDS"
[[ -s "$NEW_IDS" ]] || { echo "REFUSE: the new modules hold no tests"; exit 2; }
echo "  new tests to be seen red: $(wc -l < "$NEW_IDS")"
rm -rf "$base"
echo

# --- route_binding: resolving the chain -------------------------------------------------------------

m=$(mutant b_dispatch "$BINDING" \
    '    if "next" in role:
        return _resolve_via_next(role, p4info, max_port, where)' \
    '    if False:
        return _resolve_via_next(role, p4info, max_port, where)')
report "B1: resolve never takes the next-hop shape" "$m" \
       "ResolvingAChainTest.test_the_chain_resolves_to_its_route_and_next_table_names"

m=$(mutant b_dispatch_all "$BINDING" \
    '    if "next" in role:
        return _resolve_via_next(role, p4info, max_port, where)' \
    '    if True:
        return _resolve_via_next(role, p4info, max_port, where)')
report "B1b: resolve takes the next-hop shape for a one-step role too" "$m" \
       "ResolvingTheRenamedFixtureTest.test_the_renamed_role_resolves_to_the_renamed_names"

m=$(mutant b_owner_default "$BINDING" \
    '    chain = dict(chain, owner=chain.get("owner", DEFAULT_OWNER))' \
    '    chain = dict(chain)')
report "B2: a chain that names no owner is not given the default one" "$m" \
       "ResolvingAChainTest.test_an_owner_left_out_is_package"

m=$(mutant b_absent "$BINDING" \
    '    if absent:
        raise RouteBindingError(f"{where}: missing {absent}")' \
    '    if False:
        raise RouteBindingError(f"{where}: missing {absent}")')
report "B3: a chain missing a key is not refused by name" "$m" \
       "AChainIsRefusedTest.test_a_role_missing_a_key_is_refused_naming_it"

m=$(mutant b_params "$BINDING" \
    '    if not isinstance(hop_params, dict) or sorted(hop_params) != sorted(NEXT_PARAM_KEYS):' \
    '    if not isinstance(hop_params, dict):')
report "B4: a MAC parameter beside the next id is accepted" "$m" \
       "AChainIsRefusedTest.test_a_mac_parameter_beside_a_next_id_is_refused"

m=$(mutant b_next_object "$BINDING" \
    '    if not isinstance(hop, dict):
        raise RouteBindingError(f"{where}.next: must be an object, got {type(hop).__name__}")' \
    '    if False:
        raise RouteBindingError(f"{where}.next: must be an object, got {type(hop).__name__}")')
report "B5: a next block that is not an object is not refused as such" "$m" \
       "AChainIsRefusedTest.test_a_next_block_that_is_not_an_object"

m=$(mutant b_reserved "$BINDING" \
    '    reserved = sorted(set(hop) - set(NEXT_KEYS))' \
    '    reserved = []')
report "B5b: a key beyond the three inside the next block is not refused as reserved" "$m" \
       "AChainIsRefusedTest.test_a_key_inside_the_next_block_beyond_the_three_is_reserved"

m=$(mutant b_next_keys "$BINDING" \
    '    if sorted(hop) != sorted(NEXT_KEYS):' \
    '    if False:')
report "B5c: a next block missing a key is accepted" "$m" \
       "AChainIsRefusedTest.test_a_next_block_missing_a_key"

m=$(mutant b_route_profile "$BINDING" \
    '    if int(routes.implementation_id) != 0:' \
    '    if False:')
report "B36: a route table behind an action profile is accepted" "$m" \
       "AChainIsRefusedTest.test_a_route_table_behind_an_action_profile_is_refused_with_why"

m=$(mutant b_owner_word "$BINDING" \
    '    if chain["owner"] not in OWNERS:' \
    '    if False:')
report "B6: an owner outside the two words is not named as such" "$m" \
       "AChainIsRefusedTest.test_an_owner_outside_the_two_words"

m=$(mutant b_read_only "$BINDING" \
    '    if chain["owner"] != OWNER_PACKAGE:' \
    '    if False:')
report "B7: owner ndtwin is accepted for a chain" "$m" \
       "AChainIsRefusedTest.test_owner_ndtwin_is_refused_the_chain_is_read_only"

m=$(mutant b_routes_missing "$BINDING" \
    '    if routes is None:' \
    '    if False:')
report "B33: a route table the pipeline lacks is not refused by name" "$m" \
       "AChainIsRefusedTest.test_a_route_table_the_pipeline_does_not_have"

m=$(mutant b_dst_missing "$BINDING" \
    '    if dst is None:' \
    '    if False:')
report "B8: a route match field the table lacks is not refused" "$m" \
       "AChainIsRefusedTest.test_a_route_match_field_the_table_does_not_have"

m=$(mutant b_lpm "$BINDING" \
    '        if _match_type_name(dst) != ROUTE_MATCH_TYPE:' \
    '        if False:')
report "B9: a route match that is not LPM is accepted" "$m" \
       "AChainIsRefusedTest.test_a_route_match_that_is_not_lpm"

m=$(mutant b_32 "$BINDING" \
    '        if int(dst.bitwidth) != ROUTE_MATCH_BITWIDTH:' \
    '        if False:')
report "B10: a route match that is not 32 bits is accepted" "$m" \
       "AChainIsRefusedTest.test_a_route_match_that_is_not_32_bits"

m=$(mutant b_route_keys "$BINDING" \
    '        if len(routes.match_fields) > 1:' \
    '        if False:')
report "B11: a route table with a second key is accepted" "$m" \
       "AChainIsRefusedTest.test_a_route_table_with_a_second_key"

m=$(mutant b_setter_missing "$BINDING" \
    '    if setter is None:' \
    '    if False:')
report "B12: a route action the pipeline lacks is not refused by name" "$m" \
       "AChainIsRefusedTest.test_a_route_action_the_pipeline_does_not_have"

m=$(mutant b_setter_refs "$BINDING" \
    '        if setter.preamble.id not in {ref.id for ref in routes.action_refs}:' \
    '        if False:')
report "B13: a route action the route table does not list is accepted" "$m" \
       "AChainIsRefusedTest.test_a_route_action_the_route_table_does_not_list"

m=$(mutant b_nid_missing "$BINDING" \
    '        if nid is None:
            faults.append(' \
    '        if False:
            faults.append(')
report "B14: a next-id parameter the action lacks is not refused by name" "$m" \
       "AChainIsRefusedTest.test_a_next_id_parameter_the_route_action_does_not_take"

m=$(mutant b_nid_width "$BINDING" \
    '        elif int(nid.bitwidth) <= 0:' \
    '        elif False:')
report "B15: a next id with no width is accepted" "$m" \
       "AChainIsRefusedTest.test_a_next_id_with_no_width_is_refused"

m=$(mutant b_besides "$BINDING" \
    '        if besides:' \
    '        if False:')
report "B16: a route action with a second parameter is accepted" "$m" \
       "AChainIsRefusedTest.test_a_route_action_with_a_second_parameter"

m=$(mutant b_hops_missing "$BINDING" \
    '    if hops is None:' \
    '    if False:')
report "B17: a next table the pipeline lacks is not refused by name" "$m" \
       "AChainIsRefusedTest.test_a_next_table_the_pipeline_does_not_have"

m=$(mutant b_selector "$BINDING" \
    '    elif int(hops.implementation_id) != 0:' \
    '    elif False:')
report "B18: an action-selector next table is accepted" "$m" \
       "AChainIsRefusedTest.test_an_action_selector_next_table_is_refused_with_why"

m=$(mutant b_key_missing "$BINDING" \
    '        if key is None:' \
    '        if False:')
report "B19: a next key the next table lacks is not refused by name" "$m" \
       "AChainIsRefusedTest.test_a_next_match_field_the_next_table_does_not_have"

m=$(mutant b_exact "$BINDING" \
    '            if _match_type_name(key) != NEXT_MATCH_TYPE:' \
    '            if False:')
report "B20: a next key that is not EXACT is accepted" "$m" \
       "AChainIsRefusedTest.test_a_next_key_that_is_not_exact"

m=$(mutant b_width "$BINDING" \
    '            if nid is not None and int(key.bitwidth) != int(nid.bitwidth):' \
    '            if False:')
report "B21: a next key of another width than the next id is accepted" "$m" \
       "AChainIsRefusedTest.test_a_next_key_wider_than_the_next_id"

m=$(mutant b_hop_keys "$BINDING" \
    '            if len(hops.match_fields) > 1:' \
    '            if False:')
report "B22: a next table with a second key is accepted" "$m" \
       "AChainIsRefusedTest.test_a_next_table_with_a_second_key"

m=$(mutant b_defaultonly "$BINDING" \
    '            if candidate is None or _is_default_only(ref):' \
    '            if candidate is None:')
report "B23: a default-only next action is listed as not followed" "$m" \
       "ResolvingAChainTest.test_the_followed_actions_are_the_next_tables_actions_that_set_the_port"

m=$(mutant b_unknown_ref "$BINDING" \
    '            if candidate is None or _is_default_only(ref):' \
    '            if _is_default_only(ref):')
report "B34: an action ref the p4info does not describe stops the binding" "$m" \
       "ResolvingAChainTest.test_an_action_ref_the_p4info_does_not_describe_is_skipped"

m=$(mutant b_nid_cleared "$BINDING" \
    '                f"this p4info, so its value cannot be compared")
            nid = None' \
    '                f"this p4info, so its value cannot be compared")')
report "B35: a next id with no width is also compared by width" "$m" \
       "AChainIsRefusedTest.test_a_next_id_with_no_width_is_refused"

m=$(mutant b_unfollowed "$BINDING" \
    '                unfollowed.add(candidate.preamble.name)
                continue' \
    '                continue')
report "B24: a next action without the port parameter is not recorded" "$m" \
       "ResolvingAChainTest.test_the_followed_actions_are_the_next_tables_actions_that_set_the_port"

m=$(mutant b_port_width "$BINDING" \
    '            if int(out.bitwidth) <= 0:' \
    '            if False:')
report "B25: a port parameter with no width is accepted" "$m" \
       "AChainIsRefusedTest.test_a_port_with_no_width_is_refused"

m=$(mutant b_max_port "$BINDING" \
    '            elif max_port is not None and int(out.bitwidth) < bits_for_port(max_port):' \
    '            elif False:')
report "B26: a port too narrow for the topology is accepted" "$m" \
       "AChainIsRefusedTest.test_a_port_too_narrow_for_the_topology"

m=$(mutant b_max_port_edge "$BINDING" \
    '            elif max_port is not None and int(out.bitwidth) < bits_for_port(max_port):' \
    '            elif max_port is not None and int(out.bitwidth) <= bits_for_port(max_port):')
report "B27: a port exactly wide enough is refused" "$m" \
       "ResolvingAChainTest.test_a_port_that_fits_the_topology_is_not_refused"

m=$(mutant b_no_followed "$BINDING" \
    '        if not followed:' \
    '        if False:')
report "B28: a next table with no action that sets the port is not refused by name" "$m" \
       "AChainIsRefusedTest.test_a_next_table_with_no_action_that_sets_the_port"

m=$(mutant b_min_width "$BINDING" \
    'source=SOURCE_PACKAGE, port_bitwidth=min(widths),' \
    'source=SOURCE_PACKAGE, port_bitwidth=max(widths),')
report "B29: the binding keeps the widest followed port, not the narrowest" "$m" \
       "ResolvingAChainTest.test_the_narrowest_followed_port_width_is_the_bindings"

m=$(mutant b_port_param "$BINDING" \
    '                        next_port_param=hop["port"], next_actions=frozenset(followed),' \
    '                        next_port_param="port", next_actions=frozenset(followed),')
report "B30: the binding names a port parameter the role did not" "$m" \
       "ResolvingAChainTest.test_the_chain_resolves_to_its_route_and_next_table_names"

m=$(mutant b_next_width_prop "$BINDING" \
    '        return int(self.port_bitwidth) if self.next_table is not None else 0' \
    '        return int(self.port_bitwidth)')
report "B31: a one-step binding claims a next port width" "$m" \
       "ResolvingAChainTest.test_a_one_step_binding_has_no_next_port_width"

m=$(mutant b_describe "$BINDING" \
    '    followed = ", ".join(sorted(_short(n) for n in binding.next_actions))' \
    '    followed = ", ".join(sorted(binding.next_actions))')
report "B32: pre-flight's text names the followed actions by full name" "$m" \
       "ResolvingAChainTest.test_the_text_pre_flight_prints_names_both_tables_and_the_followed_actions"

# --- ryu_flow_stats: the join -----------------------------------------------------------------------

m=$(mutant j_dispatch "$STATS" \
    '    if binding is not None and binding.next_table is not None:' \
    '    if False:')
report "J0: a chain binding is rendered as a one-step one" "$m" \
       "TheJoinRendersThePortTheNextRowSetsTest.test_each_s1_route_leaves_by_the_port_its_next_row_sets_not_by_its_next_id"

m=$(mutant j9_inverted "$STATS" \
    '    if binding is not None and binding.next_table is not None:' \
    '    if binding is not None and binding.next_table is None:')
report "J9: the dispatch is inverted (one-step bindings take the join)" "$m" \
       "AOneStepBindingIsNotJoinedTest.test_a_one_step_package_binding_still_renders_its_route_action"

m=$(mutant j9_baseline "$STATS" \
    '    if binding is not None and binding.next_table is not None:' \
    '    if binding is not route_binding.BASELINE:')
report "J9b: every package binding takes the join, NDTwin's own pipeline does not" "$m" \
       "ARenamedBindingIsReadBackThroughItsOwnNamesTest.test_the_renamed_route_renders_as_its_destination_and_output_port"

m=$(mutant j1_next_id_as_port "$STATS" \
    '            listed = {"name": hop_action["name"], "params": {binding.next_port_param: port}}' \
    '            listed = {"name": hop_action["name"], "params": {binding.next_port_param: next_id}}')
report "J1: a route's next id is rendered as its output port" "$m" \
       "TheJoinRendersThePortTheNextRowSetsTest.test_each_s1_route_leaves_by_the_port_its_next_row_sets_not_by_its_next_id"

m=$(mutant j2_raw_bytes "$STATS" \
    '            nexts[_int(spec["value"])] = entry' \
    '            nexts[spec["value"]] = entry')
report "J2: the next table is keyed on raw bytes (route side still an integer)" "$m" \
       "TheJoinRendersThePortTheNextRowSetsTest.test_a_padded_next_id_joins_its_canonical_next_key"

m=$(mutant j2_both_raw "$STATS" \
    '            nexts[_int(spec["value"])] = entry
    flows, unrendered = [], 0' \
    '            nexts[spec["value"]] = entry
    _int = bytes
    flows, unrendered = [], 0')
report "J2b: both sides of the join compare raw bytes" "$m" \
       "TheJoinRendersThePortTheNextRowSetsTest.test_a_padded_next_id_joins_its_canonical_next_key"

m=$(mutant j_value_guard "$STATS" \
    '        if "value" in spec:
            nexts[_int(spec["value"])] = entry' \
    '        if True:
            nexts[_int(spec.get("value", b""))] = entry')
report "J11: a next row without its key is read as next id 0" "$m" \
       "WhatTheJoinCannotFollowIsLeftOutAndCountedTest.test_a_next_row_without_its_key_names_no_next_id"

m=$(mutant j3_dangling_drop "$STATS" \
    '        elif hop is None or hop_action.get("name") not in binding.next_actions or port is None:' \
    '        elif hop is None:
            flows.append(entry_to_ryu(dict(route, action={"name": "drop"}),
                                      field_to_ryu=field_to_ryu))
            continue
        elif hop_action.get("name") not in binding.next_actions or port is None:')
report "J3: a route with no next row is rendered as a drop" "$m" \
       "WhatTheJoinCannotFollowIsLeftOutAndCountedTest.test_a_route_whose_next_id_has_no_next_row_is_absent"

m=$(mutant j4_dangling_uncounted "$STATS" \
    '        elif hop is None or hop_action.get("name") not in binding.next_actions or port is None:' \
    '        elif hop is None:
            continue
        elif hop_action.get("name") not in binding.next_actions or port is None:')
report "J4: a route with no next row is left out but not counted" "$m" \
       "WhatTheJoinCannotFollowIsLeftOutAndCountedTest.test_a_route_whose_next_id_has_no_next_row_is_counted"

m=$(mutant j5_any_next_action "$STATS" \
    '        elif hop is None or hop_action.get("name") not in binding.next_actions or port is None:' \
    '        elif hop is None or port is None:')
report "J5: a next row is followed whatever its action" "$m" \
       "WhatTheJoinCannotFollowIsLeftOutAndCountedTest.test_a_next_row_whose_action_is_not_a_followed_one_is_not_followed"

m=$(mutant j5_port_zero "$STATS" \
    '        elif hop is None or hop_action.get("name") not in binding.next_actions or port is None:' \
    '        elif hop is None or hop_action.get("name") not in binding.next_actions:')
report "J5b: a followed next row without its port value is read as port 0" "$m" \
       "WhatTheJoinCannotFollowIsLeftOutAndCountedTest.test_a_next_row_whose_followed_action_lacks_the_port_value_is_not_read_as_port_zero"

m=$(mutant j_any_route_action "$STATS" \
    '        if action.get("name") == binding.action and next_id is not None:' \
    '        if next_id is not None:')
report "J12: a route row is joined whatever its action" "$m" \
       "WhatTheJoinCannotFollowIsLeftOutAndCountedTest.test_a_route_row_whose_action_is_not_the_declared_one_is_absent_and_counted"

m=$(mutant j_noaction_route "$STATS" \
    '        if action.get("name") == binding.action and next_id is not None:' \
    '        if action.get("name") in (binding.action, "NoAction") and next_id is not None:')
report "J12b: a route row with NoAction is joined as if it set the next id" "$m" \
       "WhatTheJoinCannotFollowIsLeftOutAndCountedTest.test_a_route_row_that_sets_no_next_id_is_not_read_as_a_drop"

m=$(mutant j_drop_route "$STATS" \
    '        if action.get("name") == binding.action and next_id is not None:' \
    '        if action.get("name") in (binding.action, "HopIngress.discard") and next_id is not None:')
report "J12c: a route row with another action is joined as if it set the next id" "$m" \
       "WhatTheJoinCannotFollowIsLeftOutAndCountedTest.test_a_route_row_with_an_action_neither_bound_nor_a_drop_is_counted"

m=$(mutant j_next_id_zero "$STATS" \
    '        if action.get("name") == binding.action and next_id is not None:' \
    '        if action.get("name") == binding.action:')
report "J13: a route row with no next-id value is read as next id 0" "$m" \
       "WhatTheJoinCannotFollowIsLeftOutAndCountedTest.test_a_route_row_with_no_next_id_value_is_not_read_as_next_id_zero"

m=$(mutant j7_next_rows_counted "$STATS" \
    '        if route.get("is_default") or route.get("table") == binding.next_table:' \
    '        if route.get("is_default"):')
report "J7: the next table's rows are counted" "$m" \
       "WhatTheJoinCannotFollowIsLeftOutAndCountedTest.test_the_next_tables_rows_are_never_counted"

m=$(mutant j_default_counted "$STATS" \
    '        if route.get("is_default") or route.get("table") == binding.next_table:' \
    '        if route.get("table") == binding.next_table:')
report "J14: a default row is counted" "$m" \
       "WhatTheJoinCannotFollowIsLeftOutAndCountedTest.test_a_default_row_is_never_counted"

m=$(mutant j8_other_uncounted "$STATS" \
    '        if route.get("table") != binding.table:
            unrendered += 1
            continue
        action = route.get("action") or {}' \
    '        if route.get("table") != binding.table:
            continue
        action = route.get("action") or {}')
report "J8: another table's rows are left out but not counted" "$m" \
       "WhatTheJoinCannotFollowIsLeftOutAndCountedTest.test_a_row_of_another_table_is_counted"

m=$(mutant j10_next_age "$STATS" \
    '               install_times.age_seconds(dpid, route.get("table"), route.get("priority"),
                                         route.get("match")))' \
    '               install_times.age_seconds(dpid, hop.get("table"), hop.get("priority"),
                                         hop.get("match")))')
report "J10: the install age is the next row's" "$m" \
       "TheJoinRendersThePortTheNextRowSetsTest.test_the_install_age_is_the_route_rows"

m=$(mutant j_counters "$STATS" \
    '        joined = dict(route, action=listed, priority=int(dst.get("prefix_len") or 0))' \
    '        joined = dict(hop or route, match=route["match"], action=listed,
                      priority=int(dst.get("prefix_len") or 0))')
report "J15: the listed row carries the next row's counters and priority" "$m" \
       "TheJoinRendersThePortTheNextRowSetsTest.test_the_counters_are_the_route_rows_not_the_next_rows"

m=$(mutant j_priority "$STATS" \
    '        joined = dict(route, action=listed, priority=int(dst.get("prefix_len") or 0))' \
    '        joined = dict(route, action=listed)')
report "J20: a listed route keeps P4 priority 0 instead of its prefix length" "$m" \
       "TheJoinRendersThePortTheNextRowSetsTest.test_a_host_route_is_listed_above_its_covering_prefix"

m=$(mutant j_age_priority "$STATS" \
    '               install_times.age_seconds(dpid, route.get("table"), route.get("priority"),' \
    '               install_times.age_seconds(dpid, route.get("table"), 32,')
report "J21: the install age is looked up under the listed priority, not the row's own" "$m" \
       "TheJoinRendersThePortTheNextRowSetsTest.test_the_install_age_is_looked_up_under_the_route_rows_own_priority"

m=$(mutant j_dst_guard "$STATS" \
    '        dst = (route.get("match") or {}).get(binding.match_field) or {}' \
    '        dst = route["match"][binding.match_field]')
report "J22: a route row without its match field stops the render" "$m" \
       "WhatTheJoinCannotFollowIsLeftOutAndCountedTest.test_a_route_row_whose_match_cannot_be_said_is_counted"

m=$(mutant j_drop_listed "$STATS" \
    '        if (action.get("name") or "").rsplit(".", 1)[-1] == "drop":' \
    '        if False:')
report "J23: a route row with a drop action is counted, not listed as a drop" "$m" \
       "WhatTheJoinCannotFollowIsLeftOutAndCountedTest.test_a_route_row_with_a_drop_action_is_listed_as_a_drop"

m=$(mutant j_noaction_as_drop "$STATS" \
    '        if (action.get("name") or "").rsplit(".", 1)[-1] == "drop":' \
    '        if (action.get("name") or "").rsplit(".", 1)[-1] in DROP_ACTION_NAMES:')
report "J24: a route row with NoAction is listed as a drop" "$m" \
       "WhatTheJoinCannotFollowIsLeftOutAndCountedTest.test_a_route_row_that_sets_no_next_id_is_not_read_as_a_drop"

m=$(mutant j_any_table_next "$STATS" \
    '        if entry.get("table") != binding.next_table:
            continue
        # A default row has no match, so it names no next id.' \
    '        if False:
            continue
        # A default row has no match, so it names no next id.')
report "J25: rows of another table on the same key fill the next-id map" "$m" \
       "WhatTheJoinCannotFollowIsLeftOutAndCountedTest.test_a_row_of_another_table_on_the_same_key_is_ignored_and_counted"

m=$(mutant j_vocabulary "$STATS" \
    '    if binding.next_table is not None:
        # [Co-developed with claude code -- Adam] A route through a next-hop table: its route' \
    '    if False:
        # [Co-developed with claude code -- Adam] A route through a next-hop table: its route')
report "J26: the one-step vocabulary takes a chain's route action" "$m" \
       "AOneStepBindingIsNotJoinedTest.test_a_chain_bindings_vocabulary_does_not_take_its_route_action"

m=$(mutant j_hop_action_guard "$STATS" \
    '        hop_action = (hop or {}).get("action") or {}' \
    '        hop_action = (hop or {}).get("action")')
report "J27: a route with no next row stops the render" "$m" \
       "WhatTheJoinCannotFollowIsLeftOutAndCountedTest.test_a_route_whose_next_id_has_no_next_row_is_counted"

m=$(mutant j_unsaid_match "$STATS" \
    '        if converted is None:
            unrendered += 1
            continue
        flows.append(converted)' \
    '        if converted is None:
            continue
        flows.append(converted)')
report "J16: a route row whose match cannot be said is left out but not counted" "$m" \
       "WhatTheJoinCannotFollowIsLeftOutAndCountedTest.test_a_route_row_whose_match_cannot_be_said_is_counted"

m=$(mutant j_match_field "$STATS" \
    '    field_to_ryu[binding.match_field] = "nw_dst"
    forwarding_actions = {name: binding.next_port_param for name in binding.next_actions}' \
    '    forwarding_actions = {name: binding.next_port_param for name in binding.next_actions}')
report "J17: the route match field is not read back as nw_dst" "$m" \
       "TheJoinRendersThePortTheNextRowSetsTest.test_the_listed_row_is_the_route_rows_match_at_its_prefix_length"

m=$(mutant j_shared_vocabulary "$STATS" \
    '    field_to_ryu = dict(FIELD_TO_RYU)
    field_to_ryu[binding.match_field] = "nw_dst"' \
    '    field_to_ryu = FIELD_TO_RYU
    field_to_ryu[binding.match_field] = "nw_dst"')
report "J19: the join writes the route field into the shared vocabulary" "$m" \
       "TheJoinRendersThePortTheNextRowSetsTest.test_the_join_leaves_the_shared_vocabulary_as_it_was"

m=$(mutant j_shared_forwarding "$STATS" \
    '    forwarding_actions = {name: binding.next_port_param for name in binding.next_actions}
    nexts = {}' \
    '    forwarding_actions = FORWARDING_ACTIONS
    forwarding_actions.update({name: binding.next_port_param for name in binding.next_actions})
    nexts = {}')
report "J29: the join writes the followed actions into the shared forwarding actions" "$m" \
       "TheJoinRendersThePortTheNextRowSetsTest.test_the_join_leaves_the_shared_forwarding_actions_as_they_were"

m=$(mutant j_no_action "$STATS" \
    '        action = route.get("action") or {}' \
    '        action = route.get("action")')
report "J28: a route row read back with no action stops the render" "$m" \
       "WhatTheJoinCannotFollowIsLeftOutAndCountedTest.test_rows_the_join_cannot_read_are_counted_and_never_raise"

m=$(mutant j_forwarding "$STATS" \
    '    forwarding_actions = {name: binding.next_port_param for name in binding.next_actions}' \
    '    forwarding_actions = {}')
report "J18: the followed actions are not known to forward" "$m" \
       "TheJoinRendersThePortTheNextRowSetsTest.test_two_routes_that_share_a_next_id_are_both_listed"

# --- app_package: the manifest shape ----------------------------------------------------------------

m=$(mutant p_dispatch "$PKG" \
    '    if "next" in route:
        return Roles(ipv4_route=_route_via_next(route, rw))' \
    '    if False:
        return Roles(ipv4_route=_route_via_next(route, rw))')
report "P0: the loader never takes the next-hop shape" "$m" \
       "TheTwoStepShapeTest.test_the_chain_loads_and_round_trips_to_what_package_json_says"

m=$(mutant p_owner_default "$PKG" \
    '    route = dict(route, owner=route.get("owner", ROLE_DEFAULT_OWNER))' \
    '    route = dict(route)')
report "P16: a chain that names no owner is not given the default one" "$m" \
       "TheTwoStepShapeTest.test_an_owner_left_out_is_package"

m=$(mutant p_manifest "$PKG" \
    '        if self.next_table is not None:' \
    '        if False:')
report "P1: as_manifest spells a chain as a one-step role" "$m" \
       "TheProxyBindsAChainFromThePackageTest.test_every_switch_is_bound_to_the_chain"

m=$(mutant p_manifest_all "$PKG" \
    '        if self.next_table is not None:' \
    '        if True:')
report "P1b: as_manifest spells a one-step role as a chain" "$m" \
       "TheTwoStepShapeTest.test_the_one_step_shape_carries_no_next_fields"

m=$(mutant p_keys "$PKG" \
    '    extra = sorted(set(route) - set(keys))' \
    '    extra = []')
report "P2: an unknown key beside the next block is accepted" "$m" \
       "TheTwoStepShapeTest.test_an_unknown_key_beside_the_next_block_is_refused_naming_it"

m=$(mutant p_params_object "$PKG" \
    '    params, nxt = route["params"], route["next"]
    if not isinstance(params, dict):' \
    '    params, nxt = route["params"], route["next"]
    if False:')
report "P3: params that are not an object are not refused as such" "$m" \
       "TheTwoStepShapeTest.test_params_that_are_not_an_object_are_refused"

m=$(mutant p_params_missing "$PKG" \
    '    missing = [k for k in ROLE_NEXT_PARAM_KEYS if k not in params]' \
    '    missing = []')
report "P4: params without the next id are not refused by name" "$m" \
       "TheTwoStepShapeTest.test_params_without_the_next_id_are_refused_naming_it"

m=$(mutant p_params_extra "$PKG" \
    '    extra = sorted(set(params) - set(ROLE_NEXT_PARAM_KEYS))' \
    '    extra = []')
report "P5: a MAC parameter beside the next block is accepted" "$m" \
       "TheTwoStepShapeTest.test_a_mac_parameter_beside_a_next_block_is_refused"

m=$(mutant p_next_object "$PKG" \
    '    if not isinstance(nxt, dict):' \
    '    if False:')
report "P6: a next block that is not an object is not refused as such" "$m" \
       "TheTwoStepShapeTest.test_a_next_block_that_is_not_an_object"

m=$(mutant p_reserved "$PKG" \
    '    reserved = sorted(set(nxt) - set(ROLE_NEXT_KEYS))' \
    '    reserved = []')
report "P7: a key beyond the three inside the next block is not refused as reserved" "$m" \
       "TheTwoStepShapeTest.test_every_other_key_inside_the_next_block_is_reserved_by_name"

m=$(mutant p_one_step_extra "$PKG" \
    '    extra = sorted(set(params) - set(ROLE_PARAM_KEYS))' \
    '    extra = []')
report "P17: a one-step role with a next-id parameter is not refused naming it" "$m" \
       "TheTwoStepShapeTest.test_a_one_step_role_with_a_next_id_parameter_and_no_next_block_is_refused"

m=$(mutant p_one_step_missing "$PKG" \
    '    missing = [k for k in ROLE_PARAM_KEYS if k not in params]' \
    '    missing = []')
report "P18: a one-step role missing its port is not refused naming it" "$m" \
       "TheTwoStepShapeTest.test_a_one_step_role_missing_its_port_is_refused"

m=$(mutant p_next_missing "$PKG" \
    '    missing = [k for k in ROLE_NEXT_KEYS if k not in nxt]' \
    '    missing = []')
report "P8: a next block missing a key is not refused by name" "$m" \
       "TheTwoStepShapeTest.test_a_next_block_missing_a_key_is_refused_naming_it"

m=$(mutant p_strings "$PKG" \
    '    for key, value in values.items():
        if not isinstance(value, str) or not value:
            spelled = (key if key in ROLE_KEYS else "params.next_id" if key == "next_id"' \
    '    for key, value in values.items():
        if False:
            spelled = (key if key in ROLE_KEYS else "params.next_id" if key == "next_id"')
report "P10: an empty name in the chain is accepted" "$m" \
       "TheTwoStepShapeTest.test_an_empty_name_in_the_next_block"

m=$(mutant p_spelled_next "$PKG" \
    '                       else f"next.{key[len('"'"'next_'"'"'):]}")' \
    '                       else key)')
report "P11: an empty next-block name is reported under the wrong key" "$m" \
       "TheTwoStepShapeTest.test_an_empty_name_in_the_next_block"

m=$(mutant p_spelled_nid "$PKG" \
    'spelled = (key if key in ROLE_KEYS else "params.next_id" if key == "next_id"' \
    'spelled = (key if key in ROLE_KEYS else "next_id" if key == "next_id"')
report "P12: an empty next-id name is reported under the wrong key" "$m" \
       "TheTwoStepShapeTest.test_an_empty_next_id_name"

m=$(mutant p_owner_word "$PKG" \
    '    if owner not in ROLE_OWNERS:' \
    '    if False:')
report "P13: an owner outside the two words is not named as such" "$m" \
       "TheTwoStepShapeTest.test_an_owner_outside_the_two_words_is_refused"

m=$(mutant p_read_only "$PKG" \
    '    if owner != ROLE_DEFAULT_OWNER:' \
    '    if False:')
report "P14: owner ndtwin is loaded for a chain" "$m" \
       "TheTwoStepShapeTest.test_owner_ndtwin_is_refused_the_chain_is_read_only"

m=$(mutant p_keys_tuple "$PKG" \
    'ROLE_NEXT_KEYS = ("table", "match_field", "port")' \
    'ROLE_NEXT_KEYS = ("table", "match_field", "port", "ports")')
report "P15: the loader's next keys drift from the binding's" "$m" \
       "TheTwoStepShapeTest.test_the_loader_and_the_resolver_agree_on_the_chain_keys"

# --- convert.py: the flag ---------------------------------------------------------------------------

m=$(mutant c_dispatch "$CONVERT" \
    '    if any(k in values for k in ROLE_FLAG_NEXT_KEYS):' \
    '    if False:')
report "C0: the flag never writes the next-hop shape" "$m" \
       "TheNextTableFlagTest.test_the_flag_writes_the_chain_shape"

m=$(mutant c_keys "$CONVERT" \
    '        if key not in ROLE_FLAG_KEYS + ROLE_FLAG_NEXT_KEYS:' \
    '        if key not in ROLE_FLAG_KEYS:')
report "C1: the next keys are refused as unknown" "$m" \
       "TheNextTableFlagTest.test_owner_package_written_out_is_the_same_role"

m=$(mutant c_mac "$CONVERT" \
    '    if "dst_mac" in values:' \
    '    if False:')
report "C2: dst_mac= beside the next keys is accepted" "$m" \
       "TheNextTableFlagTest.test_a_mac_parameter_beside_the_next_keys_is_refused"

m=$(mutant c_owner_flag "$CONVERT" \
    '    chosen = values.get("owner", owner or DEFAULT_ROLE_OWNER)' \
    '    chosen = values.get("owner", DEFAULT_ROLE_OWNER)')
report "C3: --table-owner ndtwin is ignored for a chain" "$m" \
       "TheNextTableFlagTest.test_table_owner_ndtwin_is_refused_too"

m=$(mutant c_owner_word "$CONVERT" \
    '    if chosen not in ROLE_OWNERS:' \
    '    if False:')
report "C4: an owner outside the two words is not named as such" "$m" \
       "TheNextTableFlagTest.test_an_owner_outside_the_two_words_is_refused"

m=$(mutant c_read_only "$CONVERT" \
    '    if chosen != "package":' \
    '    if False:')
report "C5: owner=ndtwin is written for a chain" "$m" \
       "TheNextTableFlagTest.test_owner_ndtwin_is_refused_the_chain_is_read_only"

m=$(mutant c_absent "$CONVERT" \
    '    if absent:
        raise ConversionError(' \
    '    if False:
        raise ConversionError(')
report "C6: a missing next key is not refused by name" "$m" \
       "TheNextTableFlagTest.test_a_missing_next_key_is_named"

m=$(mutant c_absent_port "$CONVERT" \
    '    needed = ("table", "match_field", "action") + ROLE_FLAG_NEXT_KEYS + ("port",)' \
    '    needed = ("table", "match_field", "action") + ROLE_FLAG_NEXT_KEYS')
report "C7: a chain without port= is not refused by name" "$m" \
       "TheNextTableFlagTest.test_a_missing_port_is_named_in_the_chain_shape_too"

m=$(mutant c_mapping "$CONVERT" \
    '            "next": {"table": values["next_table"], "match_field": values["next_match_field"],' \
    '            "next": {"table": values["next_table"], "match_field": values["match_field"],')
report "F1: next_match_field= is written as the route's match field" "$m" \
       "TheNextTableFlagTest.test_the_flag_writes_the_chain_shape"

m=$(mutant c_describe "$CONVERT" \
    '    if "next" not in role:
        return _describe_candidate(role)' \
    '    if True:
        return _describe_candidate(role)')
report "F2: the conversion line prints the one-step form" "$m" \
       "TheNextTableFlagTest.test_the_conversion_line_names_both_tables"

m=$(mutant c_describe_all "$CONVERT" \
    '    if "next" not in role:
        return _describe_candidate(role)' \
    '    if False:
        return _describe_candidate(role)')
report "F2b: the conversion line of a one-step role changes" "$m" \
       "TheNextTableFlagTest.test_the_conversion_line_of_a_one_step_role_is_the_one_it_was"

m=$(mutant c_roles_line "$CONVERT" \
    '    if "next" in chain:' \
    '    if False:')
report "F4: convert's roles line is the one-step one for a chain" "$m" \
       "ConvertingWithTheNextTableFlagTest.test_the_roles_line_names_the_next_table_keys"

m=$(mutant c_pin_unknown "$CONVERT" \
    '            raise ConversionError(f"--role-ipv4-route: unknown key {key!r}; the keys are "
                                  f"{list(ROLE_FLAG_KEYS)}")' \
    '            raise ConversionError(f"--role-ipv4-route: unknown key {key!r}; the keys are "
                                  f"{list(ROLE_FLAG_KEYS + ROLE_FLAG_NEXT_KEYS)}")')
report "C9: the one-step unknown-key text lists the next keys too" "$m" \
       "TheOneStepFlagSaysWhatItSaidTest.test_an_unknown_key_is_refused_with_the_one_step_keys"

m=$(mutant c_pin_missing "$CONVERT" \
    '    missing = [k for k in ROLE_FLAG_KEYS if k not in values]' \
    '    missing = [k for k in ROLE_FLAG_KEYS + ROLE_FLAG_NEXT_KEYS if k not in values]')
report "C10: the one-step missing-key text names the next keys too" "$m" \
       "TheOneStepFlagSaysWhatItSaidTest.test_a_missing_one_step_key_is_named_as_before"

m=$(mutant c_twice "$CONVERT" \
    '        if key in values:' \
    '        if key in values and key not in ROLE_FLAG_NEXT_KEYS:')
report "C8: a next key given twice is taken" "$m" \
       "TheNextTableFlagTest.test_a_next_key_given_twice"

m=$(mutant c_unknown_next_key "$CONVERT" \
    '            if spelled & set(ROLE_FLAG_NEXT_KEYS) or key.startswith("next"):' \
    '            if key.startswith("next"):')
report "C11: an unknown key beside a next-hop key is not told the next-hop keys" "$m" \
       "TheUnknownKeyTextTest.test_an_unknown_key_beside_a_next_key_is_told_the_next_keys_too"

m=$(mutant c_unknown_next_prefix "$CONVERT" \
    '            if spelled & set(ROLE_FLAG_NEXT_KEYS) or key.startswith("next"):' \
    '            if spelled & set(ROLE_FLAG_NEXT_KEYS):')
report "C12: a mistyped next-hop key is not told the next-hop keys" "$m" \
       "TheUnknownKeyTextTest.test_a_mistyped_next_key_alone_is_told_the_next_keys_too"

m=$(mutant c_unknown_next_order "$CONVERT" \
    '    spelled = {part.split("=", 1)[0].strip() for part in text.split(",")}' \
    '    spelled = set(values)')
report "C13: only the keys before the unknown one count as a next-hop key" "$m" \
       "TheUnknownKeyTextTest.test_a_next_key_after_the_unknown_one_counts_too"

# --- one_step.py, preflight.py, ndt -----------------------------------------------------------------

m=$(mutant o_line "$ONESTEP" \
    '                     f"{convert.describe_role(route)}, owner {route['"'"'owner'"'"']}")' \
    '                     f"{route['"'"'table'"'"']}, owner {route['"'"'owner'"'"']}")')
report "F2c: ndt up's route role line does not name the chain" "$m" \
       "OneStepWithTheNextTableFlagTest.test_the_route_role_line_names_both_tables_and_the_owner"

m=$(mutant o_line_one_step "$CONVERT" \
    '    if "next" not in role:
        return _describe_candidate(role)' \
    '    if "next" not in role:
        return _describe_candidate(role).replace(", ", ",")')
report "F2d: ndt up's one-step route role line changes" "$m" \
       "TheOneStepFlagSaysWhatItSaidTest.test_the_one_step_conversion_line_is_the_one_it_was"

m=$(mutant f_rows "$PREFLIGHT" \
    '    elif bound[0][1].next_table is not None:' \
    '    elif False:')
report "F3: pre-flight's resolves row is the one-step one for a chain" "$m" \
       "PreflightOnAChainPackageTest.test_the_resolves_row_names_the_chain_and_the_followed_actions"

m=$(mutant f_unfollowed "$PREFLIGHT" \
    '    if first.next_unfollowed:' \
    '    if False:')
report "F5: pre-flight does not name the next actions it does not follow" "$m" \
       "PreflightOnAChainPackageTest.test_the_actions_it_does_not_follow_are_named"

m=$(mutant f_plural "$PREFLIGHT" \
    '    one = len(names) == 1' \
    '    one = True')
report "F6: several actions not followed are worded as one" "$m" \
       "PreflightOnAChainPackageTest.test_several_actions_it_does_not_follow_are_named_together"

m=$(mutant n_help "$NDT" \
    '--role-ipv4-route [owner=,]table=,match_field=,action=,(dst_mac=|next_id=,next_table=,next_match_field=),port=' \
    '--role-ipv4-route [owner=,]table=,match_field=,action=,dst_mac=,port=')
report "F7: ndt's help does not list the next keys" "$m" \
       "TheNdtHelpNamesTheNextKeysTest.test_the_up_help_lists_the_next_table_keys"

m=$(mutant n_help_read_only "$NDT" \
    '                                     parameter); read-only, owner package' \
    '                                     parameter)')
report "F8: ndt's help does not say the next-hop shape is read-only" "$m" \
       "TheNdtHelpNamesTheNextKeysTest.test_the_up_help_says_the_next_table_shape_is_read_only"

m=$(mutant n_help_no_role "$NDT" \
    '                  own names or you name a route through a next-hop table as above.' \
    '                  own names.')
report "F9: ndt's help does not say a next-hop route can be named when there is no role" "$m" \
       "TheNdtHelpNamesTheNextKeysTest.test_the_no_role_sentence_points_at_the_next_table_flag"

# --- negative controls: edits no suite specifies, which must stay GREEN -------------------------

control() {  # $1 = label, $2 = mutant dir
    local out rc
    out=$(run_against "$2"); rc=$?
    if [[ "$rc" -eq 0 ]]; then
        printf '  green    %-70s (the suites stay green)\n' "$1"
    else
        SURVIVORS=$((SURVIVORS+1))
        printf '  🔴 RED   %-70s -- these suites are change detectors, not a specification\n' "$1"
        /usr/bin/grep -E '^(FAIL|ERROR):' <<<"$out" | head -4 | sed 's/^/             /'
    fi
    rm -rf "$2"
}

m=$(mutant c1 "$STATS" \
    'def _render_via_next(dpid, entries, install_times, binding):' \
    '# MUTANT: a comment, and nothing else.
def _render_via_next(dpid, entries, install_times, binding):')
control "N1 (control): a comment-only edit beside the join" "$m"

m=$(mutant c2 "$BINDING" \
    'def _resolve_via_next(chain, p4info, max_port, where):' \
    '# MUTANT: a comment, and nothing else.
def _resolve_via_next(chain, p4info, max_port, where):')
control "N2 (control): a comment-only edit beside the chain's binding" "$m"

# --- every new test, seen red -----------------------------------------------------------------------

echo
never=$(sort -u "$RED_LOG" | comm -23 <(sort -u "$NEW_IDS") -)
total=$(wc -l < "$NEW_IDS")
if [[ -n "$never" ]]; then
    SURVIVORS=$((SURVIVORS+1))
    echo "🔴 NEVER SEEN RED: $(/usr/bin/grep -c . <<<"$never") of $total new test(s) -- no mutation reddened them:"
    sed 's/^/     /' <<<"$never"
else
    echo "every new test seen red: $total of $total"
fi

echo
for f in "${SOURCES[@]}"; do
    [[ "$(sha256sum "$f" | cut -d' ' -f1)" == "${BASE_SHA[$f]}" ]] \
        || { echo "🔴 baseline CHANGED -- ${f#"$REPO/"} was written during the gate"; exit 3; }
done
echo "baseline byte-identical: yes (${#SOURCES[@]} sources)"
if [[ "$SURVIVORS" -eq 0 ]]; then
    echo "mutation gate: $MUTATIONS mutations, 0 survived"; exit 0
else
    echo "mutation gate: $MUTATIONS mutations, $SURVIVORS survived"; exit 1
fi

# [Co-developed with claude code -- Adam]
