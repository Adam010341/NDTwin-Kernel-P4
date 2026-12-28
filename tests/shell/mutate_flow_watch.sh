#!/usr/bin/env bash
#
# Mutation gate for the low-rate flow watch (p4_proxy/mininet/flow_watch.py), its two hooks in
# the psample emitter, and the manifest key link telemetry records it under.
#
# [Co-developed with claude code -- Adam]
#
# A test that has never been seen to fail is a decoration. Each mutation below breaks one rule
# of the watch -- a limit, the policer, the order of the preferences, the scaling, a hook, the
# take-back after a partial refusal, the manifest key, the naming of a frame -- and names the ONE
# test case that must go red. A mutation whose named case stays green is a survivor and fails
# this gate.
#
# 🔴 THE MUTANT IS A COPY. Every mutation is applied to a copy of p4_proxy under a temp dir and
# the tests run there; nothing under p4_proxy/ is written, and the sources and test files are
# re-hashed at the end. `setting/` is LINKED (test_link_telemetry reads a shipped model).
#
# One mutation deliberately not here: the guard at the top of `Watch.tick`'s loop that skips a
# flow which gave its place earlier in the same tick. Without it that flow is still skipped,
# because giving up a place starts a new state and a state younger than three whole seconds has
# no rate -- so the mutant is equivalent and would only teach people to ignore survivors.
#
# Usage:  tests/shell/mutate_flow_watch.sh
#         PROXY_PY=/path/to/python tests/shell/mutate_flow_watch.sh
# Assumes: nothing about the cwd.
# Exit:    0 every mutation caught, 1 a mutation survived, 2 refused (no interpreter, or the
#          baseline was red or skipped a test), 3 a source file changed underneath the gate.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
WATCH="$REPO/p4_proxy/mininet/flow_watch.py"
EMITTER="$REPO/p4_proxy/mininet/psample_sflow_emitter.py"
LINKTEL="$REPO/p4_proxy/mininet/link_telemetry.py"
TEST_WATCH="$REPO/p4_proxy/tests/test_flow_watch.py"
TEST_EMITTER="$REPO/p4_proxy/tests/test_psample_sflow_emitter.py"
TEST_LINKTEL="$REPO/p4_proxy/tests/test_link_telemetry.py"

MODULES="tests.test_flow_watch tests.test_psample_sflow_emitter tests.test_link_telemetry"

# The interpreter. A git worktree has no venv of its own (p4_proxy/venv/ is gitignored and lives
# in the main checkout), so the main worktree is consulted before giving up. Override with
# PROXY_PY= .
MAIN_WT="$(git -C "$REPO" worktree list --porcelain 2>/dev/null | awk '/^worktree /{print $2; exit}')"
PY=""
for c in "${PROXY_PY:-}" "$REPO/p4_proxy/venv/bin/python" "$REPO/p4_proxy/venv/bin/python3" \
         "${MAIN_WT:-/nonexistent}/p4_proxy/venv/bin/python"; do
    [[ -n "$c" && -x "$c" ]] || continue
    "$c" -c 'import json, unittest' >/dev/null 2>&1 || continue
    PY="$c"; break
done
[[ -n "$PY" ]] || { echo "REFUSE: found no interpreter. Set PROXY_PY=<path>." >&2; exit 2; }
echo "interpreter: $PY"

BK=$(mktemp -d "${TMPDIR:-/tmp}/ndt-flowwatch-mutate-XXXXXX")
trap 'rm -rf "$BK"' EXIT
ln -s "$REPO/setting" "$BK/setting"

hash_of() { sha256sum "$1" | cut -d' ' -f1; }
BASE_WATCH=$(hash_of "$WATCH")
BASE_EMITTER=$(hash_of "$EMITTER")
BASE_LINKTEL=$(hash_of "$LINKTEL")
BASE_TEST_WATCH=$(hash_of "$TEST_WATCH")
BASE_TEST_EMITTER=$(hash_of "$TEST_EMITTER")
BASE_TEST_LINKTEL=$(hash_of "$TEST_LINKTEL")

SURVIVORS=0
MUTATIONS=0

# PYTHONDONTWRITEBYTECODE so a mutant cannot be run from a .pyc of its unmutated self.
run_against() {
    ( cd "$1" && PYTHONPATH="$1" PYTHONDONTWRITEBYTECODE=1 timeout 300 \
        "$PY" -m unittest $MODULES -v 2>&1 )
}

report() {   # $1 = mutation name, $2 = mutant dir, $3 = the test case that must go red
    local out rc
    MUTATIONS=$((MUTATIONS+1))
    out=$(run_against "$2"); rc=$?
    # A suite that did not finish is not a verdict: unittest names its failures at the END.
    if [[ "$rc" -eq 124 ]]; then
        SURVIVORS=$((SURVIVORS+1))
        printf '  HUNG     %-70s (the suite never finished -- never a catch)\n' "$1"
        return
    fi
    if [[ "$rc" -ne 0 ]] && /usr/bin/grep -qE "^(FAIL|ERROR): $3 " <<<"$out"; then
        printf '  caught   %-70s (%s went red)\n' "$1" "$3"
    else
        SURVIVORS=$((SURVIVORS+1))
        printf '  SURVIVED %-70s (%s stayed green -- that case proves nothing)\n' "$1" "$3"
        /usr/bin/grep -E '^(FAIL|ERROR|OK|Ran )' <<<"$out" | sed 's/^/             /'
    fi
}

# Named parameters so tests/shell/check_gate_anchors.py can read which argument is the anchor
# and which the file.
mutant() {   # $1 = label, $2 = file to mutate, $3 = the anchor, $4 = its replacement
    local label="$1" file="$2" old="$3" new="$4"
    local d="$BK/$label"; mkdir -p "$d"
    cp -r "$REPO/p4_proxy/proxy_agent" "$REPO/p4_proxy/tests" "$REPO/p4_proxy/mininet" "$d/"
    mkdir -p "$d/p4_src"
    cp -r "$REPO/p4_proxy/p4_src/build" "$d/p4_src/" 2>/dev/null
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
/usr/bin/grep -E '^(Ran |OK|FAILED)' <<<"$base_out"
[[ "$base_rc" -eq 0 ]] || { echo "  baseline is RED -- fix that first"; exit 2; }
source "$HERE/lib_gate_skips.sh"
gate_baseline_skips <<<"$base_out" || exit 2
echo

# --- the limits --------------------------------------------------------------------------------

m=$(mutant m_fw1 "$WATCH" \
    '        self.free = list(range(self.capacity, 0, -1))' \
    '        self.free = list(range(self.capacity + 1, 0, -1))  # MUTANT: one place too many')
report "M-FW1: a 65th flow is given a place" "$m" \
       "test_the_sixty_fifth_is_turned_away_while_every_flow_spoke_within_three_seconds"

m=$(mutant m_fw2 "$WATCH" \
    '        return victim if now - victim.last >= GIVE_WAY_S else None' \
    '        return victim if now - victim.last > GIVE_WAY_S else None  # MUTANT')
report "M-FW2: a flow silent exactly three seconds keeps its place" "$m" \
       "test_the_sixty_fifth_takes_the_place_of_the_flow_silent_three_seconds"

m=$(mutant m_fw3 "$WATCH" \
    '            if idle or (flow.watched and pps is not None and pps >= self.large_pps):' \
    '            if idle or (flow.watched and pps is not None and pps > self.large_pps):  # MUTANT')
report "M-FW3: a flow at exactly the large rate keeps its rule" "$m" \
       "test_large_loses_its_rule"

m=$(mutant m_fw4 "$WATCH" \
    '            elif not flow.watched and pps < self.small_pps and flow.seen.get(int(now) - 1):' \
    '            elif not flow.watched and pps <= self.small_pps and flow.seen.get(int(now) - 1):  # MUTANT')
report "M-FW4: a flow at exactly the small rate gets its rule back" "$m" \
       "test_at_small_it_stays_without_one"

m=$(mutant m_fw5 "$WATCH" \
    '        self.large_pps = LARGE_SAMPLES * self.base_rate' \
    '        self.large_pps = 1280  # MUTANT: a packet rate, not derived from the base rate')
report "M-FW5: large is written as a packet rate" "$m" \
       "test_large_and_small_come_from_the_base_rate"

m=$(mutant m_fw6 "$WATCH" \
    '        if end - (int(flow.since) + 1) < WINDOW_S:' \
    '        if end - int(flow.since) < WINDOW_S:  # MUTANT: the partial second counts as whole')
report "M-FW6: a decision is taken before three whole seconds in the state" "$m" \
       "test_no_decision_before_three_whole_seconds_in_the_state"

m=$(mutant m_fw7 "$WATCH" \
    '            idle = now - flow.last >= IDLE_S' \
    '            idle = now - flow.last > IDLE_S  # MUTANT')
report "M-FW7: a flow silent exactly fifteen seconds keeps its rule" "$m" \
       "test_fifteen_seconds_silent_removes_the_rule_and_forgets_the_flow"

m=$(mutant m_fw8 "$WATCH" \
    'NEW_FLOW_BUDGET_S = 0.100' \
    'NEW_FLOW_BUDGET_S = 0.150  # MUTANT: new flows may spend the whole second')
report "M-FW8: new flows leave nothing for removals and changes" "$m" \
       "test_new_flows_leave_the_rest_of_the_second_for_upkeep"

m=$(mutant m_fw9 "$WATCH" \
    '            if len(self.failures) >= REFUSALS_TO_STOP:' \
    '            if False:  # MUTANT: a tc that refuses everything is asked for ever')
report "M-FW9: three total refusals in a row do not stop the watch" "$m" \
       "test_three_writes_refused_in_full_in_a_row_stop_the_watch_and_say_so_once"

# --- the policer, the preferences, the scaling ---------------------------------------------------

m=$(mutant m_fw10 "$WATCH" \
    'conform-exceed continue/pipe' \
    'conform-exceed drop/pipe')
report "M-FW10: the excess is dropped instead of falling through to the 1-in-256 rule" "$m" \
       "test_udp"

m=$(mutant m_fw11 "$WATCH" \
    '    return GUARD * TARGET * every' \
    '    return GUARD * TARGET  # MUTANT: the policer does not scale with every')
report "M-FW11: the policer does not scale with every" "$m" \
       "test_the_policer_scales_with_every_and_lets_the_excess_fall_through"

m=$(mutant m_fw12 "$WATCH" \
    'PREF_ICMP = 28' \
    'PREF_ICMP = 49153  # MUTANT: behind the 1-in-256 rule')
report "M-FW12: the ICMP rule is consulted after the 1-in-256 rule" "$m" \
       "test_both_preferences_come_before_the_1_in_256_rule"

m=$(mutant m_fw13 "$WATCH" \
    '    while every * 2 * TARGET <= pps:' \
    '    while every * 2 * TARGET < pps:  # MUTANT')
report "M-FW13: every is one step too fine at the edge of its band" "$m" \
       "test_every_is_the_largest_power_of_two_with_every_times_target_at_most_the_rate"

m=$(mutant m_fw14 "$WATCH" \
    '    return wanted >= 2 * every or (every > 1 and wanted <= every / 2)' \
    '    return wanted > 2 * every or (every > 1 and wanted <= every / 2)  # MUTANT')
report "M-FW14: every is not changed when the rate has exactly doubled" "$m" \
       "test_every_changes_when_the_rate_has_moved_by_a_factor_of_two"

# --- the take-back, the late sample, the rate --------------------------------------------------

m=$(mutant m_fw15 "$WATCH" \
    '            clean = outcome in (REFUSED, STOPPED) or self._delete(flow.pref, handle)' \
    '            clean = True  # MUTANT: what tc did add stays, and its handle is reused')
report "M-FW15: a write refused in part is not taken back" "$m" \
       "test_a_write_refused_in_part_is_taken_back_and_counted"

m=$(mutant m_fw16 "$WATCH" \
    '        flow = self.flows.get(parsed.key)
        if flow is None:' \
    '        flow = self.flows.get(parsed.key)
        if flow is not None and not flow.watched:  # MUTANT: a known flow with no rule is new
            del self.flows[parsed.key]
            flow = None
        if flow is None:')
report "M-FW16: a late sample brings a large flow's rule straight back" "$m" \
       "test_a_late_sample_of_the_removed_rule_does_not_bring_it_back"

m=$(mutant m_fw17 "$WATCH" \
    '        if flow.edges:' \
    '        if False:  # MUTANT: always the busiest point')
report "M-FW17: the rate is the busiest point, not the way in and the way out" "$m" \
       "test_a_change_of_route_inside_the_fabric_does_not_move_it"

m=$(mutant m_fw18 "$WATCH" \
    '            return sum(per_point.get(p, 0) for p in flow.edges) / (len(flow.edges) * WINDOW_S)' \
    '            return sum(per_point.get(p, 0) for p in flow.edges) / (len(flow.edges) * max(1, len([s for s in range(end - WINDOW_S, end) if flow.seen.get(s)])))  # MUTANT')
report "M-FW18: a second with no sample is left out of the mean" "$m" \
       "test_a_second_with_no_sample_counts_as_zero"

# --- naming a frame ----------------------------------------------------------------------------

m=$(mutant m_fw19 "$WATCH" \
    '            b = raw_code & 0x0F' \
    '            b = raw_code  # MUTANT: the whole code, which the kernel masks')
report "M-FW19: the ICMP code is not masked as the kernel masks it" "$m" \
       "test_icmp_carries_its_type_and_its_code_masked_to_four_bits"

m=$(mutant m_fw20 "$WATCH" \
    '    if fragment_word & 0x1FFF:' \
    '    if False:  # MUTANT: a later fragment is named a flow')
report "M-FW20: a later fragment is named a flow" "$m" \
       "test_a_later_fragment_is_no_flow"

m=$(mutant m_fw21 "$WATCH" \
    '    for _entry in range(_MAX_MPLS_LABELS):' \
    '    for _entry in range(_MAX_MPLS_LABELS + 1):  # MUTANT')
report "M-FW21: a ninth label is walked" "$m" \
       "test_a_label_stack_is_walked_to_its_bound_and_no_further"

m=$(mutant m_fw22 "$WATCH" \
    '            if not isinstance(dev, str) or not IFNAME.fullmatch(dev):' \
    '            if not isinstance(dev, str):  # MUTANT: any text goes on the command line')
report "M-FW22: an interface name is put on a tc line unchecked" "$m" \
       "test_an_interface_name_that_is_not_a_plain_name_is_refused"

# --- the emitter's hooks -----------------------------------------------------------------------

m=$(mutant m_fw23 "$EMITTER" \
    '                    watch = _watch_call(watch, lambda w: w.on_sample(' \
    '                    watch = watch if True else _watch_call(watch, lambda w: w.on_sample(')
report "M-FW23: the watcher is never shown a sample" "$m" \
       "test_every_sample_naming_a_known_interface_is_shown_after_it_was_sent_on"

m=$(mutant m_fw24 "$EMITTER" \
    '            watch = _watch_call(watch, lambda w: w.tick(at), stats, report)' \
    '            pass  # MUTANT: the watcher never ticks')
report "M-FW24: the watcher never ticks" "$m" \
       "test_the_watcher_ticks_when_no_sample_arrives"

m=$(mutant m_fw25 "$EMITTER" \
    '        call(watch)
        return watch
    except Exception as exc:' \
    '        call(watch)
        return watch
    except ZeroDivisionError as exc:  # MUTANT: an error in the watcher ends the loop')
report "M-FW25: an error in the watcher stops the samples" "$m" \
       "test_a_watcher_that_raises_never_stops_the_samples"

# --- handles, the time budget, stopping (fix round 1) ----------------------------------------

m=$(mutant m_fw28 "$WATCH" \
    '        if clean:
            self.free.append(handle)
        else:
            self.set_aside[handle] = (pref, key)' \
    '        self.free.append(handle)  # MUTANT: freed whatever the delete left behind')
report "M-FW28: a handle is reused after a delete that may have left its rule" "$m" \
       "test_a_delete_that_timed_out_keeps_the_handle_from_the_other_preference"

m=$(mutant m_fw29 "$WATCH" \
    '        self.upkeep_waiting = False
        self._retry_set_aside()' \
    '        self.upkeep_waiting = False  # MUTANT: a handle set aside is never tried again')
report "M-FW29: a handle set aside is never tried again" "$m" \
       "test_the_retry_waits_for_the_budget"

m=$(mutant m_fw30 "$WATCH" \
    '        self.spent += max(0.0, self.clock() - started)' \
    '        pass  # MUTANT: tc time is not charged')
report "M-FW30: the time tc takes is not charged to the budget" "$m" \
       "test_a_slow_tc_holds_itself_back"

m=$(mutant m_fw31 "$WATCH" \
    '        elif outcome != CLEAN:' \
    '        elif outcome == REFUSED:  # MUTANT: only a full refusal counts')
report "M-FW31: partial refusals do not count towards stopping" "$m" \
       "test_one_interface_that_always_refuses_stops_the_watcher_after_three_flows"

m=$(mutant m_fw32 "$WATCH" \
    '        if self.stopped:
            return STOPPED' \
    '        if False:  # MUTANT: a stopped watcher still runs tc
            return STOPPED')
report "M-FW32: a stopped watcher still runs tc" "$m" \
       "test_one_interface_that_always_refuses_stops_the_watcher_after_three_flows"

m=$(mutant m_fw33 "$WATCH" \
    '            elif not flow.watched and pps < self.small_pps and flow.seen.get(int(now) - 1):' \
    '            elif not flow.watched and pps < self.small_pps:  # MUTANT: an ended flow gets its rule back')
report "M-FW33: a large flow that has ended gets its rule back" "$m" \
       "test_a_large_flow_that_has_ended_gets_no_rule_back"

m=$(mutant m_fw34 "$WATCH" \
    '            or parsed.encapsulated):' \
    '            or False):  # MUTANT: a tagged frame starts a watch')
report "M-FW34: a tagged or labelled frame starts a watch" "$m" \
       "test_a_tagged_or_labelled_sample_does_not_start_a_watch_and_a_plain_one_does"

m=$(mutant m_fw35 "$WATCH" \
    '    if deleting and all(any(m in said for m in NOTHING_THERE) for said in failed.values()):' \
    '    if False:  # MUTANT: nothing to delete is a failure')
report "M-FW35: a delete that found nothing to delete is read as a failure" "$m" \
       "test_a_take_back_where_the_rule_never_was_is_clean"

m=$(mutant m_fw36 "$WATCH" \
    'TC_TIMEOUT_S = 1.0' \
    'TC_TIMEOUT_S = 5.0  # MUTANT')
report "M-FW36: tc gets five seconds a run" "$m" \
       "test_tc_has_a_time_limit_of_about_a_second"

# --- a handle belongs to its key; the budget's debt; the stop window (fix round 2) ----------

m=$(mutant m_fw37 "$WATCH" \
    '        handle = self._aside_for(flow.key)' \
    '        handle = None  # MUTANT: a returning flow takes a free handle with add')
report "M-FW37: a flow with a handle set aside takes a free one with add" "$m" \
       "test_the_old_flow_coming_back_takes_its_own_handle_back_with_replace"

m=$(mutant m_fw38 "$WATCH" \
    '        else:
            self.set_aside[handle] = (pref, key)' \
    '        else:
            self.set_aside[handle] = (pref, None)  # MUTANT: the key is not remembered')
report "M-FW38: a handle set aside does not remember its key" "$m" \
       "test_with_every_place_free_it_still_takes_its_own_handle"

m=$(mutant m_fw39 "$WATCH" \
    '                self.spent = max(0.0, self.spent - BUDGET_S * (second - self.budget_second))' \
    '                self.spent = 0.0  # MUTANT: the debt is forgiven at each new second')
report "M-FW39: the budget's debt is forgiven at each new second" "$m" \
       "test_a_slow_but_working_tc_takes_no_more_than_its_share_over_a_minute"

m=$(mutant m_fw40 "$WATCH" \
    '            self.failures = [t for t in self.failures if self.now - t < STOP_WINDOW_S]' \
    '            self.failures = list(self.failures)  # MUTANT: no 60 s window')
report "M-FW40: failures far apart stop the watcher" "$m" \
       "test_three_failures_far_apart_without_an_ok_between_never_stop_it"

m=$(mutant m_fw41 "$WATCH" \
    '        if outcome not in (REFUSED, STOPPED):' \
    '        if outcome == PARTIAL:  # MUTANT: a replace that timed out is left half done')
report "M-FW41: a replace that timed out is not taken off" "$m" \
       "test_a_replace_that_times_out_takes_the_rule_off_and_sets_the_handle_aside"

m=$(mutant m_fw42 "$WATCH" \
    '        if self.upkeep_waiting or not self._may_run(NEW_FLOW_BUDGET_S):' \
    '        if not self._may_run(NEW_FLOW_BUDGET_S):  # MUTANT: new flows never wait for upkeep')
report "M-FW42: new flows keep upkeep waiting for ever" "$m" \
       "test_upkeep_gets_its_turn_while_new_flows_keep_coming"

# --- the manifest key --------------------------------------------------------------------------

m=$(mutant m_fw26 "$LINKTEL" \
    '        "flow_watch": plan.flow_watch,' \
    '        # MUTANT: the number is not recorded')
report "M-FW26: the manifest does not record how many flows to follow" "$m" \
       "test_it_records_how_many_low_rate_flows_the_emitter_follows"

m=$(mutant m_fw27 "$WATCH" \
    '        capacity = document.get("flow_watch") or 0' \
    '        capacity = document.get("flow_watch") or 64  # MUTANT: no key means on')
report "M-FW27: a manifest without the key turns the watch on" "$m" \
       "test_a_manifest_without_the_key_follows_nothing"

# --- negative controls -------------------------------------------------------------------------
#
# Edits that change no behaviour these suites specify; each must leave the whole run GREEN.

control() {  # $1 = label, $2 = mutant dir, $3 = what must stay green
    local out rc
    out=$(run_against "$2"); rc=$?
    if [[ "$rc" -eq 0 ]]; then
        printf '  green    %-70s (%s)\n' "$1" "$3"
    else
        SURVIVORS=$((SURVIVORS+1))
        printf '  RED      %-70s -- these suites are change detectors, not a specification\n' "$1"
        /usr/bin/grep -E '^(FAIL|ERROR):' <<<"$out" | head -4 | sed 's/^/             /'
    fi
}

m=$(mutant n1 "$WATCH" \
    'def rule_lines(verb, interfaces, key, slot, every, group, trunc):' \
    '# MUTANT: a comment, and nothing else.
def rule_lines(verb, interfaces, key, slot, every, group, trunc):')
control "N1 (control): a comment-only edit where the rule lines are composed" "$m" \
        "the whole suite stays green"

m=$(mutant n2 "$EMITTER" \
    '            watch = _watch_call(watch, lambda w: w.tick(at), stats, report)' \
    '            # MUTANT: a comment, and nothing else.
            watch = _watch_call(watch, lambda w: w.tick(at), stats, report)')
control "N2 (control): a comment-only edit where the watcher ticks" "$m" \
        "the whole suite stays green"

echo
for pair in "WATCH:$BASE_WATCH" "EMITTER:$BASE_EMITTER" "LINKTEL:$BASE_LINKTEL" \
            "TEST_WATCH:$BASE_TEST_WATCH" "TEST_EMITTER:$BASE_TEST_EMITTER" \
            "TEST_LINKTEL:$BASE_TEST_LINKTEL"; do
    name="${pair%%:*}"; want="${pair#*:}"
    [[ "$(hash_of "${!name}")" == "$want" ]] || { echo "baseline CHANGED -- ${!name} was written during the gate"; exit 3; }
done
echo "baseline byte-identical: yes (3 sources, 3 test files)"
if [[ "$SURVIVORS" -eq 0 ]]; then
    echo "mutation gate: $MUTATIONS mutations, 0 survived"; exit 0
else
    echo "mutation gate: $MUTATIONS mutations, $SURVIVORS survived"; exit 1
fi
