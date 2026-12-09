#!/usr/bin/env bash
#
# Mutation gate for p4_proxy/tests/test_rule_install_times.py and the duration cases in
# p4_proxy/tests/test_ryu_flow_stats.py.
#
# [Co-developed with claude code -- Adam]
#
# FIXED-ISSUES G-13. A bmv2 table entry has no age, so ryu_flow_stats hardcoded
# `duration_sec: 0, duration_nsec: 0` and every rule on the P4 plane looked equally new --
# measured 2026-09-07 (W16-3): a route installed, read back at +12 s and +32 s, 0/0 both times
# for it and for every rule already on the switch, while its counters moved. The fix is a record
# the proxy keeps at install time, which the flow-stats renderer subtracts from.
#
# 🔴 Two directions, because this defect's failure mode is silence. Every mutation labelled M
# puts one piece of the defect back. Every mutation labelled N is an implementation that records
# MORE or claims MORE -- one that dates a write the switch refused, one that restarts a rule's
# clock every time the link watchdog rewrites it, one that hands an unrecorded rule an age
# anyway. None of those is caught by the M cases, and every one of them ends with a number in
# `duration_sec` that is confidently wrong rather than honestly absent.
#
# 🔴 N2 and N3 are the two halves of "the clock restarts", and BOTH are now mutations. The
# decision of 2026-09-08 is that a P4 rule's duration is counted from the first write
# the switch accepted and never restarts -- for agreement with OVS, where duration is the
# switch's own and OpenFlow counts it from the ADD. An earlier version of this gate required a
# reroute to restart it; that requirement is now itself the thing that must go red.
#
# 🔴 And a third shape, the one specific to this fix: the write side and the read side must
# compute the SAME key. When they do not -- a table name spelled differently, a priority the
# switch reports as 0, raw bytes compared against a read-back bmv2 has canonicalised -- every
# lookup misses and every rule reports 0/0, which is *identical to the defect*. M8, M9 and N5
# are those, and they are the reason the tests drive the real client and then look the entry up
# in the shape read_table_entries returns.
#
# 🔴 Guards its own baseline: every mutation is applied to a COPY of p4_proxy under a temp dir
# and the tests are run there. Nothing under p4_proxy/ is written -- another session may be
# executing those files right now -- and the four source files are re-hashed at the end.
#
# Exit: 0 every mutation caught, 1 a mutation survived, 2 refused (no interpreter, or the baseline
#       was red or skipped a test), 3 a source file changed underneath the gate.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
TIMES="$REPO/p4_proxy/proxy_agent/rule_install_times.py"
STATS="$REPO/p4_proxy/proxy_agent/ryu_flow_stats.py"
CLIENT="$REPO/p4_proxy/proxy_agent/p4_client.py"
ROUTES="$REPO/p4_proxy/proxy_agent/api_routes.py"
TOPO="$REPO/p4_proxy/proxy_agent/topology_manager.py"
TEST_TIMES="$REPO/p4_proxy/tests/test_rule_install_times.py"
TEST_STATS="$REPO/p4_proxy/tests/test_ryu_flow_stats.py"
TEST_WRITES="$REPO/p4_proxy/tests/test_p4_client_writes.py"
TEST_STATE="$REPO/p4_proxy/tests/test_switch_state.py"
# [Co-developed with claude code -- Adam] The rule clock: who wrote each rule and when it was last
# written (GET /p4/rule_clock). Its write sites are in these two as well.
MAINPY="$REPO/p4_proxy/proxy_agent/main.py"
JOURNAL="$REPO/p4_proxy/proxy_agent/rule_journal.py"
TEST_CLOCK="$REPO/p4_proxy/tests/test_rule_clock.py"
# One class of test_switch_state rather than the module: the rest of that file drives the
# background prober through real threads and costs about six seconds a run, which this gate pays
# once per mutation. Naming the class is more precise, not less -- the whole module still runs in
# the suite. [Co-developed with claude code -- Adam]
MODULES="tests.test_rule_install_times tests.test_ryu_flow_stats tests.test_p4_client_writes \
tests.test_switch_state.TheRuleClockOnTheLivenessPayloadTest tests.test_rule_clock"

# The interpreter. A git worktree has no venv of its own (p4_proxy/venv/ is gitignored and lives
# in the main checkout), so the main worktree is consulted before giving up -- asked of git
# rather than spelled as somebody's home directory, which would make this gate runnable on one
# machine. Override with PROXY_PY= .
MAIN_WT="$(git -C "$REPO" worktree list --porcelain 2>/dev/null | awk '/^worktree /{print $2; exit}')"
PY=""
for c in "${PROXY_PY:-}" "$REPO/p4_proxy/venv/bin/python" "$REPO/p4_proxy/venv/bin/python3" \
         "${MAIN_WT:-/nonexistent}/p4_proxy/venv/bin/python"; do
    [[ -n "$c" && -x "$c" ]] || continue
    "$c" -c 'import fastapi, networkx, grpc' >/dev/null 2>&1 || continue
    PY="$c"; break
done
[[ -n "$PY" ]] || {
    echo "REFUSE: found no interpreter with fastapi/networkx/grpc. Set PROXY_PY=<path>." >&2
    echo "        A gate that cannot run its tests has not checked anything, so it does not" >&2
    echo "        get to exit 0." >&2
    exit 2
}
echo "interpreter: $PY"

BK=$(mktemp -d "${TMPDIR:-/tmp}/ndt-installtime-mutate-XXXXXX")
trap 'rm -rf "$BK"' EXIT
# [Co-developed with claude code -- Adam]
# The topology models are an INPUT, never a subject: `proxy_agent.main` (imported by
# test_switch_state) loads one at import time, from `<repo root>/setting`, and a mutant tree
# under $BK has no such directory. Without this link the baseline is RED on a clean checkout --
# measured at 5b2d36ef (2026-10-04) -- and the gate refuses to run, so it was not gating
# anything. Linked rather than copied for the reason mutate_table_entry.sh gives.
ln -s "$REPO/setting" "$BK/setting"
BASE_TIMES=$(sha256sum "$TIMES" | cut -d' ' -f1)
BASE_STATS=$(sha256sum "$STATS" | cut -d' ' -f1)
BASE_CLIENT=$(sha256sum "$CLIENT" | cut -d' ' -f1)
BASE_ROUTES=$(sha256sum "$ROUTES" | cut -d' ' -f1)
BASE_TOPO=$(sha256sum "$TOPO" | cut -d' ' -f1)
BASE_TEST_TIMES=$(sha256sum "$TEST_TIMES" | cut -d' ' -f1)
BASE_TEST_STATS=$(sha256sum "$TEST_STATS" | cut -d' ' -f1)
BASE_TEST_WRITES=$(sha256sum "$TEST_WRITES" | cut -d' ' -f1)
BASE_TEST_STATE=$(sha256sum "$TEST_STATE" | cut -d' ' -f1)
BASE_MAINPY=$(sha256sum "$MAINPY" | cut -d' ' -f1)
BASE_JOURNAL=$(sha256sum "$JOURNAL" | cut -d' ' -f1)
BASE_TEST_CLOCK=$(sha256sum "$TEST_CLOCK" | cut -d' ' -f1)

SURVIVORS=0
MUTATIONS=0

# The tests import proxy_agent the way the proxy is launched, so the mutant needs the package,
# the tests beside it, and mininet/ (imported for host_count_override and grpc_ports.py).
# PYTHONDONTWRITEBYTECODE so a mutant cannot be run from a .pyc of its unmutated self.
run_against() {
    ( cd "$1" && PYTHONPATH="$1" PYTHONDONTWRITEBYTECODE=1 timeout 300 \
        "$PY" -m unittest $MODULES -v 2>&1 )
}

report() {   # $1 = mutation name, $2 = mutant dir, $3 = the test case that must go red
    local out rc
    MUTATIONS=$((MUTATIONS+1))
    out=$(run_against "$2"); rc=$?
    if [[ "$rc" -ne 0 ]] && grep -qE "^(FAIL|ERROR): $3 " <<<"$out"; then
        printf '  caught   %-64s (%s went red)\n' "$1" "$3"
    else
        SURVIVORS=$((SURVIVORS+1))
        printf '  SURVIVED %-64s (%s stayed green -- that case proves nothing)\n' "$1" "$3"
        grep -E '^(FAIL|ERROR|OK|Ran )' <<<"$out" | sed 's/^/             /'
    fi
}

# A mutant is a whole copy of p4_proxy's importable tree: the record, the renderer, the client
# and the route are four links in one chain, and a mutation to any of them has to be exercised
# through the real import rather than through a stub of the other three. The anchor must be
# unique, so a mutation cannot quietly land somewhere other than where it is described.
#
# The parameters are NAMED rather than used positionally so tests/shell/check_gate_anchors.py can
# read this gate: it learns which argument is the anchor and which is the file from a function's
# own `local ... file="$2" old="$3"` line, and a gate it cannot read is a gate it is not checking.
mutant() {   # $1 = label, $2 = file to mutate, $3 = the anchor, $4 = its replacement
    local label="$1" file="$2" old="$3" new="$4"
    local d="$BK/$label"; mkdir -p "$d"
    cp -r "$REPO/p4_proxy/proxy_agent" "$REPO/p4_proxy/tests" "$REPO/p4_proxy/mininet" "$d/"
    # [Co-developed with claude code -- Adam] The compiled program too, as the sibling gates copy it:
    # test_p4_client_writes reads it, and without it that test skips in every run of this gate.
    mkdir -p "$d/p4_src"; cp -r "$REPO/p4_proxy/p4_src/build" "$d/p4_src/" 2>/dev/null
    find "$d" -name __pycache__ -type d -prune -exec rm -rf {} + 2>/dev/null
    python3 - "$d/${file#"$REPO/p4_proxy/"}" "$old" "$new" <<'PY'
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
cp -r "$REPO/p4_proxy/proxy_agent" "$REPO/p4_proxy/tests" "$REPO/p4_proxy/mininet" "$base/"
mkdir -p "$base/p4_src"; cp -r "$REPO/p4_proxy/p4_src/build" "$base/p4_src/" 2>/dev/null
find "$base" -name __pycache__ -type d -prune -exec rm -rf {} + 2>/dev/null
base_out=$(run_against "$base"); base_rc=$?
grep -E '^(Ran |OK|FAILED)' <<<"$base_out"
[[ "$base_rc" -eq 0 ]] || { echo "  baseline is RED -- fix that first, mutations prove nothing on a red baseline"; exit 2; }
# [Co-developed with claude code -- Adam] A test the baseline skipped did not run, so a mutation only it
# catches would be scored SURVIVED: refuse instead (lib_gate_skips.sh).
source "$HERE/lib_gate_skips.sh"
gate_baseline_skips <<<"$base_out" || exit 2
echo

# --- the defect itself: no clock on the P4 plane ---------------------------------------------

m=$(mutant m1 "$CLIENT" \
    '            self.rule_install_times.record(
                self.device_id, self.IPV4_LPM_TABLE, self.LPM_ENTRY_PRIORITY,
                self._lpm_match(dst_ip, prefix_len), writer=writer)
            print(f"[{self.device_id}] Added route: {dst_ip}/{prefix_len} -> port {port}, mac {next_hop_mac}")' \
    '            print(f"[{self.device_id}] Added route: {dst_ip}/{prefix_len} -> port {port}, mac {next_hop_mac}")')
report "M1: an accepted route install is not recorded at all" "$m" \
       "test_an_accepted_route_install_is_dated"

m=$(mutant m2 "$STATS" \
    '        "duration_sec": duration_sec,
        "duration_nsec": duration_nsec,' \
    '        "duration_sec": 0,
        "duration_nsec": 0,')
report "M2: the renderer emits 0/0 again, record or no record (the line as it stood)" "$m" \
       "test_a_rule_this_proxy_installed_reports_how_long_ago"

m=$(mutant m3 "$TIMES" \
    '        if installed_at is None:
            return None
        return max(0.0, self._monotonic() - installed_at)' \
    '        if installed_at is None:
            return max(0.0, self._monotonic())
        return max(0.0, self._monotonic() - installed_at)')
report "M3: a rule nobody recorded is given an age anyway (widening)" "$m" \
       "test_a_rule_with_no_record_stays_zero_which_is_what_unknown_looks_like"

m=$(mutant m4 "$TIMES" \
    '    return (str(dpid), str(table), int(priority or 0), normalise_match(match))' \
    '    return (str(dpid), str(table), int(priority or 0))')
report "M4: the key drops the match, so one table is one rule" "$m" \
       "test_two_rules_in_one_table_at_one_priority_do_not_share_an_age"

m=$(mutant m5 "$ROUTES" \
    '        body, unrendered = ryu_flow_stats.render_flow_stats_counted(
            dpid, client.read_table_entries(), install_times=client.rule_install_times,
            binding=binding)' \
    '        body, unrendered = ryu_flow_stats.render_flow_stats_counted(
            dpid, client.read_table_entries(),
            binding=binding)')
report "M5: the endpoint stops passing the record (again)" "$m" \
       "test_a_rule_the_client_installed_comes_back_with_its_age"

m=$(mutant m6 "$CLIENT" \
    '            self._forget_route(dst_ip, prefix_len)
            print(f"[{self.device_id}] Deleted route: {dst_ip}/{prefix_len}")' \
    '            print(f"[{self.device_id}] Deleted route: {dst_ip}/{prefix_len}")')
report "M6: a deleted route keeps its stamp, to be inherited by the next rule" "$m" \
       "test_an_accepted_delete_takes_the_date_away"

m=$(mutant m7 "$CLIENT" \
    '            self.rule_install_times.record(
                self.device_id, self.FIVE_TUPLE_TABLE, priority, self._five_tuple_match(keys),
                writer=writer)
            print(f"[{self.device_id}] Added 5-tuple rule prio={priority} "' \
    '            print(f"[{self.device_id}] Added 5-tuple rule prio={priority} "')
report "M7: the 5-tuple branch does not record (nothing else knows)" "$m" \
       "test_an_accepted_five_tuple_install_is_dated"

# --- 🔴 the two sides drifting apart: the failure that looks exactly like the defect ---------

m=$(mutant m8 "$CLIENT" \
    '    LPM_ENTRY_PRIORITY = 0' \
    '    LPM_ENTRY_PRIORITY = 1')
report "M8: the write side records a priority the switch never reports" "$m" \
       "test_an_accepted_route_install_is_dated"

m=$(mutant m9 "$CLIENT" \
    '    IPV4_LPM_TABLE = "MyIngress.ipv4_lpm"' \
    '    IPV4_LPM_TABLE = "ipv4_lpm"')
report "M9: the write side spells the table name its own way" "$m" \
       "test_an_address_with_a_leading_zero_octet_is_found_after_bmv2_canonicalises_it"

m=$(mutant m10 "$CLIENT" \
    '                self.device_id, self.FIVE_TUPLE_TABLE, priority, self._five_tuple_match(keys),
                writer=writer)
            print(f"[{self.device_id}] Added 5-tuple rule prio={priority} "' \
    '                self.device_id, self.FIVE_TUPLE_TABLE, 0, self._five_tuple_match(keys),
                writer=writer)
            print(f"[{self.device_id}] Added 5-tuple rule prio={priority} "')
report "M10: the 5-tuple record drops the priority the entry is identified by" "$m" \
       "test_an_accepted_five_tuple_install_is_dated"

# [Co-developed with claude code -- Adam]
# The ternary writer builds optional entries and reads them back. A match type the key does not
# model falls into its "unknown" branch, which keys it by a repr of the field's dict -- stable
# only while the write side and the read side build that dict identically, and blind to bmv2
# stripping the value's leading zero bytes. M10b removes the explicit optional branch.
m=$(mutant m10b "$TIMES" \
    '    if kind == "optional":' \
    '    if False:')
report "M10b: an optional field falls into the unknown branch, keyed by a repr instead of its value" "$m" \
       "test_an_optional_field_is_modelled_and_keyed_by_its_value_without_leading_zeros"

# --- 🔴 the other direction: record MORE, claim MORE, in seven shapes -------------------------
# Each of these passes every mutation above. Without them this gate would sign off on a record
# that is diligently kept and reports numbers nobody should believe.

m=$(mutant n1 "$CLIENT" \
    '            self.stub.Write(req, timeout=RPC_TIMEOUT_S)
            self.rule_install_times.record(
                self.device_id, self.IPV4_LPM_TABLE, self.LPM_ENTRY_PRIORITY,
                self._lpm_match(dst_ip, prefix_len), writer=writer)
            print(f"[{self.device_id}] Added route:' \
    '            self.rule_install_times.record(
                self.device_id, self.IPV4_LPM_TABLE, self.LPM_ENTRY_PRIORITY,
                self._lpm_match(dst_ip, prefix_len), writer=writer)
            self.stub.Write(req, timeout=RPC_TIMEOUT_S)
            print(f"[{self.device_id}] Added route:')
report "N1 (control): the stamp is written before the switch has accepted anything" "$m" \
       "test_a_refused_route_install_is_not_dated"

m=$(mutant n2 "$TIMES" \
    '            if key not in self._at:
                self._at[key] = self._monotonic()
            else:
                self._content_at[key] = self._monotonic()' \
    '            if key in self._at:
                self._content_at[key] = self._monotonic()
            self._at[key] = self._monotonic()')
report "N2 (control): a second write of the same entry restarts the clock" "$m" \
       "test_an_idempotent_rewrite_does_not_restart_the_clock"

# The 2026-09-08 decision is that duration never restarts, against this gate's earlier N3, which
# required a reroute to restart it. The mutation is therefore inverted: a modify that forgets
# first is the implementation that was ruled out, and it must now go red. It is at the client layer
# because that is the only layer where a reroute is still a distinguishable call -- record()
# takes no action argument any more, so the record itself cannot tell one write from another.
m=$(mutant n3 "$CLIENT" \
    '            self.rule_install_times.record(
                self.device_id, self.IPV4_LPM_TABLE, self.LPM_ENTRY_PRIORITY,
                self._lpm_match(dst_ip, prefix_len), writer=writer)
            print(f"[{self.device_id}] Modified route:' \
    '            self._forget_route(dst_ip, prefix_len)
            self.rule_install_times.record(
                self.device_id, self.IPV4_LPM_TABLE, self.LPM_ENTRY_PRIORITY,
                self._lpm_match(dst_ip, prefix_len), writer=writer)
            print(f"[{self.device_id}] Modified route:')
report "N3 (control): a reroute restarts the clock (the design that was ruled out)" "$m" \
       "test_an_app_rerouting_a_destination_does_not_make_the_rule_look_new"

m=$(mutant n4 "$CLIENT" \
    '        self.rule_install_times.clear()' \
    '        pass')
report "N4 (control): the pipeline wipe leaves stamps for rules it destroyed" "$m" \
       "test_the_pipeline_push_forgets_every_rule_it_destroyed"

m=$(mutant n5 "$TIMES" \
    '              if not is_dont_care(spec)]' \
    '              if True]')
report "N5 (control): the key keeps wildcards the renderer drops (the two sides drift)" "$m" \
       "test_a_zero_masked_ternary_field_is_not_part_of_the_entry"

m=$(mutant n6 "$STATS" \
    '    age = max(0.0, float(age_seconds))' \
    '    age = float(age_seconds)')
report "N6 (control): a negative age reaches an unsigned field" "$m" \
       "test_a_negative_age_can_never_reach_the_payload"

m=$(mutant n7 "$TIMES" \
    '        return max(0.0, self._monotonic() - installed_at)' \
    '        return self._monotonic() - installed_at')
report "N7 (control): the record itself can report a negative age" "$m" \
       "test_a_clock_that_went_backwards_reports_zero_rather_than_a_negative_age"

m=$(mutant n8 "$STATS" \
    '        "duration_nsec": duration_nsec,' \
    '        "duration_nsec": 0,')
report "N8 (control): the sub-second remainder is thrown away" "$m" \
       "test_the_sub_second_remainder_goes_into_duration_nsec"

m=$(mutant n9 "$TIMES" \
    '    return (str(dpid), str(table), int(priority or 0), normalise_match(match))' \
    '    return ("", str(table), int(priority or 0), normalise_match(match))')
report "N9 (control): the key forgets which switch, so ten switches share one table" "$m" \
       "test_a_different_switch_is_a_different_entry"

# --- 🔴 the denominator: is 0/0 an old rule, or one this proxy never wrote? -------------------
#
# Everything above makes the record correct. It does not make the record READABLE: `duration 0/0`
# on the wire is the same eleven characters whether the rule predates this proxy or was installed
# a moment ago, and an operator holding only /stats/flow/<dpid> cannot tell. GET /p4/switch_state
# answers it with `rules_timed` out of `rules_total`, and every mutation below is a way of
# serving that pair while saying less than it appears to say -- the field missing, the numerator
# taken from the denominator, an uncounted switch reported as an empty one, the reach of the
# record taken from the wrong end of it. None of them is caught by anything above.

m=$(mutant m11 "$TOPO" \
    '                    "rules_timed": rules_timed,
                    "rules_total": rules_total,
                    "rules_total_age_s": rules_total_age_s,' \
    '')
report "M11: the liveness payload does not carry the counts at all" "$m" \
       "test_the_count_is_of_records_not_of_the_rows_on_the_switch"

m=$(mutant m12 "$TOPO" \
    '                    rules_timed = len(install_times)' \
    '                    rules_timed = rules_total')
report "M12: rules_timed is taken from the row count, so every table looks fully dated" "$m" \
       "test_the_count_is_of_records_not_of_the_rows_on_the_switch"

m=$(mutant m13 "$CLIENT" \
    '        self._last_table_read = (len(entries), time.monotonic())
        return entries' \
    '        return entries')
report "M13: reading the table does not count its rows, so there is no denominator" "$m" \
       "test_a_table_read_records_how_many_rows_it_returned"

m=$(mutant n10 "$TOPO" \
    '                rules_total, rules_total_age_s = None, None' \
    '                rules_total, rules_total_age_s = 0, 0.0')
report "N10 (control): a switch nobody has read is reported as a switch with no rules" "$m" \
       "test_a_switch_whose_tables_nobody_has_read_reports_no_total_rather_than_zero"

m=$(mutant n11 "$TIMES" \
    '            oldest = min(self._at.values(), default=None)' \
    '            oldest = max(self._at.values(), default=None)')
report "N11 (control): the reach of the record is read off its newest stamp" "$m" \
       "test_the_oldest_stamp_is_reported_not_the_newest"

m=$(mutant n12 "$CLIENT" \
    '        # "nobody has counted since the wipe", until the next read counts.
        self._last_table_read = None' \
    '        # "nobody has counted since the wipe", until the next read counts.
        pass')
report "N12 (control): the pipeline wipe keeps the row count of the table it destroyed" "$m" \
       "test_the_pipeline_push_also_drops_the_row_count_that_record_is_reported_against"

m=$(mutant n13 "$CLIENT" \
    '        return rows, max(0.0, time.monotonic() - at)' \
    '        return rows, 0.0')
report "N13 (control): the row count is served with no age, so a stale one reads as fresh" "$m" \
       "test_the_age_of_the_count_advances_with_the_clock"

# --- the rule clock: who wrote the content, and when it was last written --------------------------
# [Co-developed with claude code -- Adam]
#
# `duration_sec` counts from an entry's first write and never restarts (N2, N3 above). On NDTwin's
# P4 pipeline an app's route for a host is a MODIFY of the bring-up entry, so the record also keeps
# when the entry was last written and who wrote it, and GET /p4/rule_clock serves both. S1-S11 swap
# the writer at each write site (an app's write read as the control plane's, or the reverse), F1-F3
# make a fallback forget the caller's writer, C1-C2 lose the rewrite the feature exists for, U1-U3
# are the unknown outcome in both directions, W1-W2 the in-flight count, B1-B5 the route.

m=$(mutant s1 "$TOPO" \
    'bool(client.insert_5tuple_drop(keys, prio, writer=WRITER_API)))' \
    'bool(client.insert_5tuple_drop(keys, prio, writer=WRITER_CONTROL_PLANE)))')
report "S1: route_flow's drop rule is written as the control plane's" "$m" \
       "test_route_flow_drop_rule_is_an_api_write"

m=$(mutant s2 "$TOPO" \
    'bool(client.insert_5tuple_rule(keys, prio, next_hop_mac, out_port,
                                               writer=WRITER_API)))' \
    'bool(client.insert_5tuple_rule(keys, prio, next_hop_mac, out_port,
                                               writer=WRITER_CONTROL_PLANE)))')
report "S2: route_flow's 5-tuple rule is written as the control plane's" "$m" \
       "test_route_flow_five_tuple_rule_is_an_api_write"

m=$(mutant s3 "$TOPO" \
    'lambda: client.insert_ipv4_route(address, prefix_len, next_hop_mac, out_port,
                                                 writer=WRITER_API),' \
    'lambda: client.insert_ipv4_route(address, prefix_len, next_hop_mac, out_port,
                                                 writer=WRITER_CONTROL_PLANE),')
report "S3: route_flow's destination route is written as the control plane's" "$m" \
       "test_route_flow_destination_route_is_an_api_write"

m=$(mutant s4 "$TOPO" \
    '                                                     restore_port,
                                                     writer=WRITER_CONTROL_PLANE),' \
    '                                                     restore_port,
                                                     writer=WRITER_API),')
report "S4: the route a delete hands back is written as an app's" "$m" \
       "test_the_route_a_delete_hands_back_is_a_control_plane_write"

m=$(mutant s5 "$TOPO" \
    'bool(client.modify_5tuple_rule(keys, prio, next_hop_mac, out_port,
                                               writer=WRITER_API)))' \
    'bool(client.modify_5tuple_rule(keys, prio, next_hop_mac, out_port,
                                               writer=WRITER_CONTROL_PLANE)))')
report "S5: modify_flow's 5-tuple rule is written as the control plane's" "$m" \
       "test_modify_flow_five_tuple_rule_is_an_api_write"

m=$(mutant s6 "$TOPO" \
    'lambda: client.modify_ipv4_route(address, prefix_len, next_hop_mac, out_port,
                                                 writer=WRITER_API),' \
    'lambda: client.modify_ipv4_route(address, prefix_len, next_hop_mac, out_port,
                                                 writer=WRITER_CONTROL_PLANE),')
report "S6: modify_flow's destination route is written as the control plane's" "$m" \
       "test_modify_flow_destination_route_is_an_api_write"

m=$(mutant s7 "$TOPO" \
    'lambda: client.insert_ipv4_route(ipv4_dst, 32, next_hop_mac, out_port,
                                                         writer=WRITER_CONTROL_PLANE),' \
    'lambda: client.insert_ipv4_route(ipv4_dst, 32, next_hop_mac, out_port,
                                                         writer=WRITER_API),')
report "S7: the bring-up refill is written as an app's" "$m" \
       "test_the_bring_up_refill_is_a_control_plane_write"

m=$(mutant s8 "$MAINPY" \
    '                client.write_table_entry(spec, op, writer=WRITER_PACKAGE)' \
    '                client.write_table_entry(spec, op, writer="api")')
report "S8: a package's own entries are written as an app's" "$m" \
       "test_a_packages_own_entries_are_package_writes"

m=$(mutant s9 "$MAINPY" \
    '        return client.write_table_entry(spec, op, writer=WRITER_PACKAGE)' \
    '        return client.write_table_entry(spec, op, writer="api")')
report "S9: the table-entry replay is written as an app's" "$m" \
       "test_the_table_entry_replay_writes_as_package"

m=$(mutant s10 "$JOURNAL" \
    '                written = client.write_table_entry(spec, op, writer=WRITER_API)' \
    '                written = client.write_table_entry(spec, op, writer="control_plane")')
report "S10: a journaled POST /p4/table_entry is written as the control plane's" "$m" \
       "test_a_journaled_post_is_an_api_write"

m=$(mutant s11 "$ROUTES" \
    'functools.partial(client.write_table_entry, spec, op, writer=WRITER_API))' \
    'functools.partial(client.write_table_entry, spec, op, writer="control_plane"))')
report "S11: an unjournaled POST /p4/table_entry is written as the control plane's" "$m" \
       "test_an_unjournaled_post_is_an_api_write"

m=$(mutant f1 "$CLIENT" \
    'if self.modify_ipv4_route(dst_ip, prefix_len, next_hop_mac, port, writer=writer):' \
    'if self.modify_ipv4_route(dst_ip, prefix_len, next_hop_mac, port, writer="api"):')
report "F1: the route INSERT->MODIFY fallback does not carry the caller's writer" "$m" \
       "test_the_route_fallback_carries_the_writer"

m=$(mutant f2 "$CLIENT" \
    'if self.modify_5tuple_rule(keys, priority, next_hop_mac, port, writer=writer):' \
    'if self.modify_5tuple_rule(keys, priority, next_hop_mac, port, writer="api"):')
report "F2: the 5-tuple fallback does not carry the caller's writer" "$m" \
       "test_the_five_tuple_fallback_carries_the_writer"

m=$(mutant f3 "$CLIENT" \
    'if self.modify_5tuple_drop(keys, priority, writer=writer):' \
    'if self.modify_5tuple_drop(keys, priority, writer="api"):')
report "F3: the 5-tuple drop fallback does not carry the caller's writer" "$m" \
       "test_the_five_tuple_drop_fallback_carries_the_writer"

m=$(mutant c1 "$TIMES" \
    '            else:
                self._content_at[key] = self._monotonic()' \
    '            else:
                pass')
report "C1: an app's rewrite of a bring-up entry leaves no content time" "$m" \
       "test_the_age_stays_and_the_content_is_the_apps"

m=$(mutant c2 "$TIMES" \
    '            self._writer[key] = writer
        return key' \
    '            self._writer.setdefault(key, writer)
        return key')
report "C2: an app's rewrite of a bring-up entry keeps the first writer" "$m" \
       "test_the_age_stays_and_the_content_is_the_apps"

m=$(mutant u1 "$TIMES" \
    '            self._content_at[key] = at
            self._writer[key] = None' \
    '            self._content_at[key] = at')
report "U1: a write that may have landed keeps the writer the entry had" "$m" \
       "test_a_refill_modify_that_timed_out_leaves_the_writer_null"

m=$(mutant u2 "$CLIENT" \
    '                if detail.Unpack(error) and error.canonical_code != 0:
                    return False' \
    '                if detail.Unpack(error) and error.canonical_code != 0:
                    return True')
report "U2 (control): a write the switch answered is treated as one that may have landed" "$m" \
       "test_a_write_the_switch_answered_changes_nothing"

m=$(mutant u3 "$CLIENT" \
    '            if op != "delete" and write_outcome_unknown(exc):' \
    '            if False:')
report "U3: a table-entry write that timed out keeps the writer the entry had" "$m" \
       "test_a_table_entry_write_that_timed_out_leaves_the_writer_null_and_raises"

m=$(mutant w1 "$ROUTES" \
    '@router.post("/stats/flowentry/add")
@_counts_as_api_write' \
    '@router.post("/stats/flowentry/add")')
report "W1: /stats/flowentry/add is not counted in api_writes_in_flight" "$m" \
       "test_each_write_handler_counts_until_it_returns"

m=$(mutant w2 "$ROUTES" \
    '        try:
            return await handler(*args, **kwargs)
        finally:
            api_writes_in_flight.down()' \
    '        result = await handler(*args, **kwargs)
        api_writes_in_flight.down()
        return result')
report "W2: a write handler that raised stays counted" "$m" \
       "test_each_write_handler_counts_until_it_returns"

m=$(mutant b1 "$ROUTES" \
    '        reader = loop.run_in_executor(_table_read_executor(dpid), _rule_clock_switch,
                                      dpid, client)' \
    '        reader = loop.create_future()
        reader.set_result(_rule_clock_switch(dpid, client))')
report "B1: the rule clock reads the switches on the event loop" "$m" \
       "test_the_reads_run_off_the_event_loop"

m=$(mutant b2 "$ROUTES" \
    '    dpids = sorted(set(clients) | known,' \
    '    dpids = sorted(set(clients),')
report "B2: a switch with no client is left out instead of answered" "$m" \
       "test_a_switch_with_no_client_is_answered_as_not_connected"

m=$(mutant b3 "$ROUTES" \
    '        if entry.get("is_default"):
            continue
        clock = times.clock_of(' \
    '        clock = times.clock_of(')
report "B3: a table's default row is listed as an entry" "$m" \
       "test_the_body_has_the_shape_the_reader_parses"

m=$(mutant b4 "$ROUTES" \
    '        out["read_error"] = f"reading tables from switch {dpid} failed: {reason}"
        return out' \
    '        out["read_ok"] = True
        return out')
report "B4: a switch whose read failed is reported as read" "$m" \
       "test_a_switch_whose_read_failed_says_so_and_the_others_still_answer"

m=$(mutant b5 "$ROUTES" \
    '    if topology is None:
        raise HTTPException(status_code=503, detail="proxy has no topology yet")
    clients = dict(topology.switches)' \
    '    clients = dict(topology.switches)')
report "B5: no topology is not a 503" "$m" \
       "test_no_topology_is_a_503"

# [Co-developed with claude code -- Adam] The rule clock's read takes the switch's read slot, as
# GET /p4/table_entry does (A1-A2); each place a write notes an unknown outcome (O1-O5); a push
# forgets the content time and the writer with the first stamp (E1-E2).

m=$(mutant a1 "$ROUTES" \
    '            await asyncio.wait_for(read_slots.acquire(), timeout=TABLE_READ_WAIT_S)
        except asyncio.TimeoutError:
            return _rule_clock_busy(dpid, client)' \
    '            pass
        except asyncio.TimeoutError:
            return _rule_clock_busy(dpid, client)')
report "A1: the rule clock reads a switch without taking a read slot" "$m" \
       "test_a_busy_switch_is_answered_busy_and_the_others_still_answer"

m=$(mutant a2 "$ROUTES" \
    '        reader.add_done_callback(lambda _finished: read_slots.release())
        return await asyncio.shield(reader)' \
    '        return await asyncio.shield(reader)')
report "A2: the rule clock never gives its read slot back" "$m" \
       "test_a_read_gives_its_slot_back"

m=$(mutant o1 "$CLIENT" \
    '            self._note_unknown_route(e, dst_ip, prefix_len, attempted_at)
            # [Co-developed with claude code -- Adam]
            #
            # This used to' \
    '            # [Co-developed with claude code -- Adam]
            #
            # This used to')
report "O1: a route insert that timed out keeps the writer the entry had" "$m" \
       "test_a_route_insert_that_timed_out_leaves_the_writer_null"

m=$(mutant o2 "$CLIENT" \
    '            self._note_unknown_route(e, dst_ip, prefix_len, attempted_at)
            print(f"[{self.device_id}] Failed to modify route:' \
    '            print(f"[{self.device_id}] Failed to modify route:')
report "O2: a route modify that timed out keeps the writer the entry had" "$m" \
       "test_a_route_modify_that_timed_out_leaves_the_writer_null"

m=$(mutant o3 "$CLIENT" \
    '            self._note_unknown_5tuple(e, keys, priority, attempted_at)
            # Same disambiguation' \
    '            # Same disambiguation')
report "O3: a 5-tuple insert that timed out keeps the writer the entry had" "$m" \
       "test_a_five_tuple_insert_that_timed_out_leaves_the_writer_null"

m=$(mutant o4 "$CLIENT" \
    '            self._note_unknown_5tuple(e, keys, priority, attempted_at)
            print(f"[{self.device_id}] Failed to modify 5-tuple rule:' \
    '            print(f"[{self.device_id}] Failed to modify 5-tuple rule:')
report "O4: a 5-tuple modify that timed out keeps the writer the entry had" "$m" \
       "test_a_five_tuple_modify_that_timed_out_leaves_the_writer_null"

m=$(mutant o5 "$CLIENT" \
    '            self._note_unknown_5tuple(e, keys, priority, attempted_at)
            raise' \
    '            raise')
report "O5: a drop rule write that timed out keeps the writer the entry had" "$m" \
       "test_a_drop_rule_write_that_timed_out_leaves_the_writer_null"

m=$(mutant e1 "$TIMES" \
    '            self._at.clear()
            self._content_at.clear()
            self._writer.clear()' \
    '            self._at.clear()
            self._writer.clear()')
report "E1: a push keeps the content times of the rules it destroyed" "$m" \
       "test_a_push_then_a_rewrite_starts_the_entry_afresh"

m=$(mutant e2 "$TIMES" \
    '            self._at.clear()
            self._content_at.clear()
            self._writer.clear()' \
    '            self._at.clear()
            self._content_at.clear()')
report "E2: a push keeps the writers of the rules it destroyed" "$m" \
       "test_a_push_then_a_rewrite_starts_the_entry_afresh"

# [Co-developed with claude code -- Adam] A rule's date ends with the rule. A delete answered with
# an error is settled by reading the entry back (DL1-DL14); a pipeline push that raised drops the
# dates of every client of the switch unless the switch refused it (PV1-PV6); the rule clock
# reports the record's completeness (RC1-RC2); the route writes look their client up under the
# slot lock (SL1-SL4).

m=$(mutant dl1 "$CLIENT" \
    '        if there and (status_name(exc) in DELETE_MAY_STILL_LAND or status_name(exc) is None):
            times.unsettled(self.device_id, table, priority, match, default)
        elif there:
            times.settled(self.device_id, table, priority, match, default)
        else:
            times.forget(self.device_id, table, priority, match, default)
        return there' \
    '        times.forget(self.device_id, table, priority, match, default)
        return there')
report "DL1: a refused delete forgets the date whatever the read-back says" "$m" \
       "test_a_refused_delete_keeps_the_date_because_the_rule_is_still_there"

m=$(mutant dl2 "$CLIENT" \
    '        except Exception:
            times.unsettled(self.device_id, table, priority, match, default)
            raise' \
    '        except Exception:
            raise')
report "DL2: a delete whose read-back failed leaves the record complete" "$m" \
       "test_a_route_delete_whose_read_back_failed_keeps_the_date_and_is_incomplete"

m=$(mutant dl3 "$CLIENT" \
    '        if status_name(exc) == "NOT_FOUND":
            times.forget(self.device_id, table, priority, match, default)
            return False
        try:
            there = bool(present())' \
    '        try:
            there = bool(present())')
report "DL3: a delete answered NOT_FOUND is read back instead of forgotten" "$m" \
       "test_a_five_tuple_delete_answered_not_found_forgets_without_reading"

m=$(mutant dl4 "$CLIENT" \
    '        elif there:
            times.settled(self.device_id, table, priority, match, default)' \
    '        elif there:
            pass')
report "DL4: a read-back that finds the entry does not end the doubt about it" "$m" \
       "test_a_later_read_back_of_the_route_ends_the_doubt"

m=$(mutant dl5 "$TIMES" \
    '            self._unsettled.discard(key)
            return self._at.pop(key, None) is not None' \
    '            return self._at.pop(key, None) is not None')
report "DL5: a delete that removes the entry does not end the doubt about it" "$m" \
       "test_a_later_delete_of_the_route_ends_the_doubt"

m=$(mutant dl6 "$TIMES" \
    '            self._writer.clear()
            self._unsettled.clear()
            self._voided = None' \
    '            self._writer.clear()
            self._voided = None')
report "DL6: a push that lands does not end the doubts about deletes" "$m" \
       "test_a_push_that_lands_ends_the_doubt"

m=$(mutant dl7 "$CLIENT" \
    '            try:
                there = self._settle_refused_delete(
                    e, lambda: self._ipv4_route_present(dst_ip, prefix_len),' \
    '            try:
                if e.code() != grpc.StatusCode.UNKNOWN:
                    raise grpc.RpcError()
                there = self._settle_refused_delete(
                    e, lambda: self._ipv4_route_present(dst_ip, prefix_len),')
report "DL7: a route delete is read back only when it was answered UNKNOWN (as before)" "$m" \
       "test_a_refused_delete_of_a_rule_that_is_gone_forgets_the_date"

m=$(mutant dl8 "$CLIENT" \
    '            match = self._five_tuple_match(keys)
            try:
                self._settle_refused_delete(
                    e, lambda: self._entry_present(self.FIVE_TUPLE_TABLE, priority, match),
                    self.FIVE_TUPLE_TABLE, priority, match)
            except Exception:  # noqa: BLE001 -- the doubt is recorded; the answer is False
                pass
            return False' \
    '            return False')
report "DL8: a refused 5-tuple delete keeps the date on any error (as before)" "$m" \
       "test_a_refused_five_tuple_delete_that_reads_back_gone_forgets_the_date"

m=$(mutant dl9 "$CLIENT" \
    '            if op == "delete" and status_name(exc) is not None and not entry.is_default_action:
                try:' \
    '            if False:
                try:')
report "DL9: a refused table-entry delete keeps the date on any error (as before)" "$m" \
       "test_a_refused_table_entry_delete_that_reads_back_gone_forgets_the_date"

m=$(mutant pv1 "$CLIENT" \
    '            why = push_void_reason(exc)
            if why is not None:
                self.rule_install_times.void(why)
            raise' \
    '            raise')
report "PV1: a push that raised keeps the dates from before it (as before)" "$m" \
       "test_a_push_that_raised_drops_the_dates_until_a_push_lands"

m=$(mutant pv2 "$TIMES" \
    '    if name in PUSH_REFUSED_STATUSES:
        return None
    return (' \
    '    return (')
report "PV2: a push the switch refused untouched drops the dates too" "$m" \
       "test_a_push_the_switch_refused_untouched_keeps_the_dates"

m=$(mutant pv3 "$TOPO" \
    '                    why = push_void_reason(e)
                    if why is not None and old is not None:
                        old.rule_install_times.void(why)
                return failed' \
    '                return failed')
report "PV3: the client a failed readopt keeps goes on serving its dates" "$m" \
       "test_a_failed_readopt_stops_the_old_client_serving_its_dates"

m=$(mutant pv4 "$TOPO" \
    '                    if why is not None and old is not None:' \
    '                    if old is not None:')
report "PV4: a failed readopt drops the old client's dates whatever the push's status" "$m" \
       "test_a_readopt_whose_push_the_switch_refused_untouched_keeps_the_old_dates"

m=$(mutant pv5 "$TIMES" \
    '            for held in (self._at, self._content_at, self._writer, self._unsettled):
                held.clear()
            self._voided = str(why)' \
    '            self._voided = str(why)')
report "PV5: a push that raised marks the record incomplete but keeps serving the dates" "$m" \
       "test_a_push_that_raised_drops_the_dates_until_a_push_lands"

m=$(mutant pv6 "$TIMES" \
    '            self._unsettled.clear()
            self._voided = None' \
    '            self._unsettled.clear()')
report "PV6: a push that lands does not end the record's incompleteness after a raised push" "$m" \
       "test_a_push_that_raised_drops_the_dates_until_a_push_lands"

m=$(mutant rc1 "$ROUTES" \
    '    why = client.rule_install_times.incomplete_why()
    out["complete"], out["complete_why"] = why is None, why
    try:' \
    '    out["complete"], out["complete_why"] = True, None
    try:')
report "RC1: the rule clock reports a read switch complete whatever its record says" "$m" \
       "test_a_failed_readopt_stops_the_old_client_serving_its_dates"

m=$(mutant rc2 "$ROUTES" \
    '                         f"switch); nothing was read")
    why = client.rule_install_times.incomplete_why()
    out["complete"], out["complete_why"] = why is None, why' \
    '                         f"switch); nothing was read")
    out["complete"], out["complete_why"] = True, None')
report "RC2: the rule clock reports a busy switch complete whatever its record says" "$m" \
       "test_a_busy_switch_still_says_whether_its_record_is_whole"

m=$(mutant sl1 "$TOPO" \
    '            client = self.switches[dpid]
            success = self._write_slot(
                dpid, ipv4_dst, client,
                lambda: client.insert_ipv4_route(address, prefix_len, next_hop_mac, out_port,' \
    '            success = self._write_slot(
                dpid, ipv4_dst, client,
                lambda: client.insert_ipv4_route(address, prefix_len, next_hop_mac, out_port,')
report "SL1: route_flow writes through the client it looked up before the slot lock" "$m" \
       "test_route_flow_writes_through_the_client_it_finds_under_the_lock"

m=$(mutant sl2 "$TOPO" \
    '            client = self.switches[dpid]
            restore_port = (' \
    '            restore_port = (')
report "SL2: unroute_flow writes through the client it looked up before the slot lock" "$m" \
       "test_unroute_flow_writes_through_the_client_it_finds_under_the_lock"

m=$(mutant sl3 "$TOPO" \
    '            client = self.switches[dpid]
            if named is not None:' \
    '            if named is not None:')
report "SL3: modify_flow writes through the client it looked up before the slot lock" "$m" \
       "test_modify_flow_writes_through_the_client_it_finds_under_the_lock"

m=$(mutant sl4 "$TOPO" \
    '                with self.slot_priorities().lock(src, ipv4_dst):
                    # Under the slot lock, as in route_flow: a readopt may swap the client
                    # while this waits. [Co-developed with claude code -- Adam]
                    client = self.switches[src]' \
    '                client = self.switches[src]
                with self.slot_priorities().lock(src, ipv4_dst):')
report "SL4: the refill writes through the client it looked up before the slot lock" "$m" \
       "test_the_refill_writes_through_the_client_it_finds_under_the_lock"

m=$(mutant dl10 "$CLIENT" \
    '        if there and (status_name(exc) in DELETE_MAY_STILL_LAND or status_name(exc) is None):' \
    '        if False:')
report "DL10: a delete that timed out and reads back there ends the doubt about the entry" "$m" \
       "test_a_delete_that_timed_out_and_reads_back_there_keeps_the_date_in_doubt"

m=$(mutant dl11 "$CLIENT" \
    'if op == "delete" and status_name(exc) is not None and not entry.is_default_action:' \
    'if op == "delete" and status_name(exc) is not None:')
report "DL11: a refused delete of a default entry is read back, and the read forgets its date" "$m" \
       "test_a_refused_delete_of_a_default_entry_is_not_read_back_and_keeps_its_date"

m=$(mutant dl12 "$CLIENT" \
    '            except Exception:  # noqa: BLE001 -- as before for UNKNOWN; the others never read
                if e.code() == grpc.StatusCode.UNKNOWN:
                    raise
                there = None' \
    '            except Exception:  # noqa: BLE001 -- as before for UNKNOWN; the others never read
                raise')
report "DL12: a route delete answered INTERNAL raises what its read-back raised" "$m" \
       "test_a_route_delete_whose_read_back_raises_answers_as_before"

m=$(mutant dl13 "$CLIENT" \
    '            except Exception:  # noqa: BLE001 -- as before for UNKNOWN; the others never read
                if e.code() == grpc.StatusCode.UNKNOWN:
                    raise
                there = None' \
    '            except Exception:  # noqa: BLE001 -- as before for UNKNOWN; the others never read
                there = None')
report "DL13: a route delete answered UNKNOWN swallows what its read-back raised" "$m" \
       "test_a_route_delete_whose_read_back_raises_answers_as_before"

m=$(mutant dl14 "$CLIENT" \
    'if op == "delete" and status_name(exc) is not None and not entry.is_default_action:' \
    'if op == "delete" and not entry.is_default_action:')
report "DL14: a table-entry delete that raised with no status is read back" "$m" \
       "test_a_table_entry_delete_that_raised_with_no_status_reads_nothing"

echo
[[ "$(sha256sum "$TIMES" | cut -d' ' -f1)" == "$BASE_TIMES" ]] || { echo "🔴 baseline CHANGED -- rule_install_times.py was written during the gate"; exit 3; }
[[ "$(sha256sum "$STATS" | cut -d' ' -f1)" == "$BASE_STATS" ]] || { echo "🔴 baseline CHANGED -- ryu_flow_stats.py was written during the gate"; exit 3; }
[[ "$(sha256sum "$CLIENT" | cut -d' ' -f1)" == "$BASE_CLIENT" ]] || { echo "🔴 baseline CHANGED -- p4_client.py was written during the gate"; exit 3; }
[[ "$(sha256sum "$ROUTES" | cut -d' ' -f1)" == "$BASE_ROUTES" ]] || { echo "🔴 baseline CHANGED -- api_routes.py was written during the gate"; exit 3; }
[[ "$(sha256sum "$TOPO" | cut -d' ' -f1)" == "$BASE_TOPO" ]] || { echo "🔴 baseline CHANGED -- topology_manager.py was written during the gate"; exit 3; }
[[ "$(sha256sum "$TEST_TIMES" | cut -d' ' -f1)" == "$BASE_TEST_TIMES" ]] || { echo "🔴 baseline CHANGED -- test_rule_install_times.py was written during the gate"; exit 3; }
[[ "$(sha256sum "$TEST_STATS" | cut -d' ' -f1)" == "$BASE_TEST_STATS" ]] || { echo "🔴 baseline CHANGED -- test_ryu_flow_stats.py was written during the gate"; exit 3; }
[[ "$(sha256sum "$TEST_WRITES" | cut -d' ' -f1)" == "$BASE_TEST_WRITES" ]] || { echo "🔴 baseline CHANGED -- test_p4_client_writes.py was written during the gate"; exit 3; }
[[ "$(sha256sum "$TEST_STATE" | cut -d' ' -f1)" == "$BASE_TEST_STATE" ]] || { echo "🔴 baseline CHANGED -- test_switch_state.py was written during the gate"; exit 3; }
[[ "$(sha256sum "$MAINPY" | cut -d' ' -f1)" == "$BASE_MAINPY" ]] || { echo "🔴 baseline CHANGED -- main.py was written during the gate"; exit 3; }
[[ "$(sha256sum "$JOURNAL" | cut -d' ' -f1)" == "$BASE_JOURNAL" ]] || { echo "🔴 baseline CHANGED -- rule_journal.py was written during the gate"; exit 3; }
[[ "$(sha256sum "$TEST_CLOCK" | cut -d' ' -f1)" == "$BASE_TEST_CLOCK" ]] || { echo "🔴 baseline CHANGED -- test_rule_clock.py was written during the gate"; exit 3; }
echo "baseline byte-identical: yes (7 sources, 5 test files)"
if [[ "$SURVIVORS" -eq 0 ]]; then
    echo "mutation gate: $MUTATIONS mutations, 0 survived"; exit 0
else
    echo "mutation gate: $MUTATIONS mutations, $SURVIVORS survived"; exit 1
fi
