"""
Tests for the P4-table-entry to Ryu flow-stats translation.

[Co-developed with claude code -- Adam]

The C++ side of this contract is checked by tests/test_P4FlowStatsToClassifier.cpp, which feeds
this module's real output into the actual Classifier. These tests cover the translation itself:
the value encodings, and the cases where emitting something would be worse than emitting nothing.
"""

from __future__ import annotations

import json
import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))

from proxy_agent import route_binding  # noqa: E402
from proxy_agent import ryu_flow_stats as rf  # noqa: E402
from proxy_agent.rule_install_times import RuleInstallTimes  # noqa: E402


class FakeClock:
    """A clock a test drives by hand. No sleeping, and the age is never a function of load."""

    def __init__(self, now=1_000.0):
        self.now = now

    def __call__(self):
        return self.now

    def advance(self, seconds):
        self.now += seconds
        return self.now


def an_lpm_route(dst=b"\x0a\x00\x00\x04", prefix=32, port=6, priority=0, default=False):
    return {
        "table": "MyIngress.ipv4_lpm",
        "priority": priority,
        "is_default": default,
        "match": {"hdr.ipv4.dstAddr": {"type": "lpm", "value": dst, "prefix_len": prefix}},
        "action": {"name": "MyIngress.ipv4_forward", "params": {"port": bytes([port])}},
    }


# [Co-developed with claude code -- Adam] `in_port_mask` defaults to the FULL mask of a bit<9> field,
# 0x01ff. It used to be b"\xff", which is only the low eight bits of that field: the renderer
# ignored masks, so the difference was invisible, and it stopped being invisible when a partial
# mask became a row that is left out (see the ternary-mask tests below). The rendered bytes the
# base capture pins are the same for both inputs.
def a_ternary_rule(priority=100, port=9, in_port_mask=b"\x01\xff"):
    return {
        "table": "MyIngress.flow_5tuple",
        "priority": priority,
        "is_default": False,
        "match": {
            "hdr.ipv4.srcAddr": {"type": "ternary", "value": b"\x0a\x00\x00\x01",
                                 "mask": b"\xff\xff\xff\xff"},
            "hdr.ipv4.dstAddr": {"type": "ternary", "value": b"\x0a\x00\x00\x04",
                                 "mask": b"\xff\xff\xff\xff"},
            "hdr.ipv4.protocol": {"type": "ternary", "value": b"\x06", "mask": b"\xff"},
            "standard_metadata.ingress_port": {"type": "ternary", "value": b"\x03",
                                               "mask": in_port_mask},
        },
        "action": {"name": "MyIngress.ipv4_forward", "params": {"port": bytes([port])}},
    }


class EnvelopeTest(unittest.TestCase):
    def test_the_top_level_is_a_map_keyed_by_dpid_as_a_string(self):
        # Ryu answers {"1": [...]}, and the kernel wraps the body as {"dpid":N,"flows":<body>}.
        # The old stub returned a bare [], which made `flows` a list where the documented shape
        # is a map -- flagged by the L2 contract as a type error.
        out = rf.render_flow_stats(1, [an_lpm_route()])
        self.assertEqual(list(out.keys()), ["1"])
        self.assertIsInstance(out["1"], list)

    def test_dpid_ten_is_keyed_as_ten_not_hex(self):
        # Unlike the topology endpoints, this key is decimal -- that is what Ryu emits here.
        self.assertEqual(list(rf.render_flow_stats(10, []).keys()), ["10"])

    def test_no_entries_yields_an_empty_list(self):
        self.assertEqual(rf.render_flow_stats(1, []), {"1": []})
        self.assertEqual(rf.render_flow_stats(1, None), {"1": []})


class MatchTranslationTest(unittest.TestCase):
    def flows(self, entries):
        return rf.render_flow_stats(1, entries)["1"]

    def test_lpm_host_route_has_no_netmask_suffix(self):
        m = self.flows([an_lpm_route(prefix=32)])[0]["match"]
        self.assertEqual(m["nw_dst"], "10.0.0.4")

    def test_lpm_prefix_route_carries_the_suffix(self):
        m = self.flows([an_lpm_route(dst=b"\x0a\x00\x00\x00", prefix=24)])[0]["match"]
        self.assertEqual(m["nw_dst"], "10.0.0.0/24")

    def test_ipv4_rules_always_declare_dl_type(self):
        # The Classifier keys IPv4 rules off dl_type; without it the packed key does not match
        # at lookup time, so the rule is stored and never fires.
        for entry in (an_lpm_route(), a_ternary_rule()):
            self.assertEqual(self.flows([entry])[0]["match"]["dl_type"], 0x0800)

    def test_a_zero_masked_ternary_field_is_dropped(self):
        # A zero mask means "don't care". Emitting the value would narrow a wildcard into a
        # specific match, so the rule would stop matching traffic it should catch.
        m = self.flows([a_ternary_rule(in_port_mask=b"\x00")])[0]["match"]
        self.assertNotIn("in_port", m)

    def test_a_fully_masked_ternary_field_is_kept(self):
        m = self.flows([a_ternary_rule(in_port_mask=b"\x01\xff")])[0]["match"]
        self.assertEqual(m["in_port"], 3)

    def test_five_tuple_fields_use_ryu_names(self):
        m = self.flows([a_ternary_rule()])[0]["match"]
        self.assertEqual(m["nw_src"], "10.0.0.1")
        self.assertEqual(m["nw_dst"], "10.0.0.4")
        self.assertEqual(m["nw_proto"], 6)

    def test_a_mac_match_is_not_rendered_the_kernel_cannot_evaluate_it(self):
        # [Co-developed with claude code -- Adam] This used to assert the opposite: a
        # destination-MAC row rendered as `dl_dst`. The kernel's classifier has no `dl_dst` test
        # and reads an unknown key as matching every packet, so the row would have decided every
        # flow on that switch. See ADestinationMacOnlyRowIsLeftOutTest.
        entry = {
            "table": "MyIngress.l2_forward", "priority": 0, "is_default": False,
            "match": {"hdr.ethernet.dstAddr": {"type": "exact",
                                               "value": b"\x00\x00\x00\x00\x00\x04"}},
            "action": {"name": "MyIngress.forward_l2", "params": {"port": b"\x03"}},
        }
        self.assertEqual(self.flows([entry]), [])

    def test_a_short_address_value_is_left_padded(self):
        # P4Runtime canonical form strips leading zero bytes, so 10.0.0.4 may arrive as 3 bytes
        # or fewer. Reading it without padding would shift every octet.
        m = self.flows([an_lpm_route(dst=b"\x0a\x00\x00\x04")])[0]["match"]
        self.assertEqual(m["nw_dst"], "10.0.0.4")
        short = self.flows([an_lpm_route(dst=b"\x00\x00\x04")])[0]["match"]
        self.assertEqual(short["nw_dst"], "0.0.0.4")

    def test_unknown_p4_fields_are_dropped_rather_than_passed_through(self):
        entry = an_lpm_route()
        entry["match"]["meta.something_new"] = {"type": "exact", "value": b"\x01"}
        m = self.flows([entry])[0]["match"]
        self.assertNotIn("meta.something_new", m)
        self.assertNotIn("something_new", m)


class ActionTranslationTest(unittest.TestCase):
    def flows(self, entries):
        return rf.render_flow_stats(1, entries)["1"]

    def test_forwarding_becomes_a_string_output_action(self):
        # Classifier::parseActionsArrayIntoEffect handles ONLY the string form; the object form
        # is silently ignored, leaving the rule matching but forwarding nowhere.
        self.assertEqual(self.flows([an_lpm_route(port=6)])[0]["actions"], ["OUTPUT:6"])

    def test_send_to_cpu_becomes_output_controller(self):
        entry = an_lpm_route()
        entry["action"] = {"name": "MyIngress.send_to_cpu", "params": {}}
        self.assertEqual(self.flows([entry])[0]["actions"], ["OUTPUT:CONTROLLER"])

    def test_drop_becomes_an_empty_action_list(self):
        # Correct, and what Ryu reports for its own table-miss drop. The kernel handles it --
        # though an unguarded front() on this used to crash it (see test_ClassifierDropRule).
        entry = an_lpm_route()
        entry["action"] = {"name": "MyIngress.drop", "params": {}}
        self.assertEqual(self.flows([entry])[0]["actions"], [])

    def test_an_unknown_action_yields_no_port_rather_than_a_guess(self):
        entry = an_lpm_route()
        entry["action"] = {"name": "MyIngress.some_future_action", "params": {"port": b"\x05"}}
        self.assertEqual(self.flows([entry])[0]["actions"], [])

    def test_a_missing_action_does_not_raise(self):
        entry = an_lpm_route()
        entry["action"] = None
        self.assertEqual(self.flows([entry])[0]["actions"], [])


class RuleSelectionTest(unittest.TestCase):
    def flows(self, entries):
        return rf.render_flow_stats(1, entries)["1"]

    def test_default_actions_are_not_reported(self):
        # A default action has no match fields, so the Classifier would read it as a rule that
        # matches every packet at whatever priority it carries.
        self.assertEqual(self.flows([an_lpm_route(default=True)]), [])

    def test_an_entry_with_no_usable_match_is_not_reported(self):
        entry = an_lpm_route()
        entry["match"] = {}
        self.assertEqual(self.flows([entry]), [])

    def test_a_negative_priority_is_clamped_to_zero(self):
        # The Classifier's lookup starts at bestPriority = -1 with a null best, so a rule at
        # <= -1 can never win a match -- and used to segfault the process through a trace line.
        self.assertEqual(self.flows([an_lpm_route(priority=-1)])[0]["priority"], 0)

    def test_priority_is_otherwise_preserved(self):
        # A flow_5tuple row keeps its rank against the other 5-tuple rows: the shift the writer
        # applied (OpenFlow n -> P4 n + 1) is undone, so P4 101 is read back as the 100 it was
        # installed with, and the ordering between two rules is the one the caller gave them.
        self.assertEqual(self.flows([a_ternary_rule(priority=101)])[0]["priority"], 100)
        self.assertLess(self.flows([a_ternary_rule(priority=11)])[0]["priority"],
                        self.flows([a_ternary_rule(priority=12)])[0]["priority"])

    def test_counter_fields_are_present_so_the_shape_matches_ovs(self):
        # The L4 differential compares shapes against an OVS baseline; missing keys read as
        # differences even when the values are meaningless here.
        flow = self.flows([an_lpm_route()])[0]
        for key in ("byte_count", "packet_count", "duration_sec", "idle_timeout",
                    "hard_timeout", "cookie", "flags", "length", "table_id"):
            self.assertIn(key, flow)


class AFiveTupleRowIsRenderedAtTheOpenFlowPriorityTest(unittest.TestCase):
    """
    The ternary writer stores OpenFlow priority n as P4 priority n + 1 (P4Runtime refuses 0 on a
    ternary table). The read-back undoes that, so the number /stats/flow shows is the number the
    rule was installed with and the one a strict delete wants.

    [Co-developed with claude code -- Adam]
    """

    def flows(self, entries, **kw):
        return rf.render_flow_stats(1, entries, **kw)["1"]

    def test_p4_priority_101_is_shown_as_100(self):
        self.assertEqual(self.flows([a_ternary_rule(priority=101)])[0]["priority"], 100)

    def test_the_lowest_p4_priority_is_shown_as_openflow_zero(self):
        self.assertEqual(self.flows([a_ternary_rule(priority=1)])[0]["priority"], 0)

    def test_a_priority_outside_what_the_writer_can_produce_still_never_goes_negative(self):
        for odd in (0, -5):
            with self.subTest(p4_priority=odd):
                self.assertEqual(self.flows([a_ternary_rule(priority=odd)])[0]["priority"], 0)

    def test_an_lpm_row_is_not_shifted(self):
        # ipv4_lpm has no priority column; whatever it reports is not the writer's n + 1.
        self.assertEqual(self.flows([an_lpm_route(priority=5)])[0]["priority"], 5)

    def test_the_single_entry_translator_applies_the_same_shift(self):
        self.assertEqual(rf.entry_to_ryu(a_ternary_rule(priority=101))["priority"], 100)

    def test_a_5tuple_named_table_on_a_foreign_switch_is_not_shifted(self):
        # NDTwin never writes a foreign pipeline's tables (5-tuple writes are refused there), so
        # a table that happens to share the name was not shifted by anyone.
        self.assertEqual(self.flows([a_ternary_rule(priority=101)], binding=None)[0]["priority"],
                         101)

    def test_the_install_clock_is_still_looked_up_by_the_p4_priority_it_was_recorded_under(self):
        clock = FakeClock()
        times = RuleInstallTimes(monotonic=clock, wall=FakeClock(1_700_000_000.0))
        entry = a_ternary_rule(priority=101)
        times.record(1, entry["table"], entry["priority"], entry["match"], writer="api")
        clock.advance(9)
        flow = self.flows([entry], install_times=times)[0]
        self.assertEqual((flow["priority"], flow["duration_sec"]), (100, 9))


def a_mac_row(mac=b"\x00\x00\x00\x00\x00\x04", port=3):
    return {"table": "MyIngress.l2_forward", "priority": 0, "is_default": False,
            "match": {"hdr.ethernet.dstAddr": {"type": "exact", "value": mac}},
            "action": {"name": "MyIngress.forward_l2", "params": {"port": bytes([port])}}}


class ADestinationMacOnlyRowIsLeftOutTest(unittest.TestCase):
    """
    A row keyed only on `hdr.ethernet.dstAddr` has no spelling the kernel can evaluate.

    [Co-developed with claude code -- Adam]
    It used to render as `dl_dst`; the kernel's classifier has no test for that key and treats an
    unknown key as matching every packet, so one such row decided the path of every flow on its
    switch. A row the twin cannot describe is absent, and counted wherever the count is kept.
    """

    def test_the_single_entry_translator_returns_nothing(self):
        self.assertIsNone(rf.entry_to_ryu(a_mac_row()))

    def test_the_row_is_absent_from_the_body_and_the_routes_beside_it_stay(self):
        body = rf.render_flow_stats(1, [an_lpm_route(port=4), a_mac_row()])
        self.assertEqual([f["actions"] for f in body["1"]], [["OUTPUT:4"]])
        self.assertNotIn("dl_dst", json.dumps(body))

    def test_the_field_is_not_in_the_vocabulary(self):
        self.assertNotIn("hdr.ethernet.dstAddr", rf.FIELD_TO_RYU)
        self.assertNotIn("dl_dst", rf.FIELD_TO_RYU.values())

    def test_the_row_is_counted_on_a_bound_foreign_switch(self):
        body, left_out = rf.render_flow_stats_counted(1, [a_mac_row()],
                                                      binding=a_renamed_binding())
        self.assertEqual((body["1"], left_out), ([], 1))

    def test_the_row_is_counted_on_an_unbound_foreign_switch(self):
        body, left_out = rf.render_flow_stats_counted(1, [a_mac_row()], binding=None)
        self.assertEqual((body["1"], left_out), ([], 1))

    def test_the_row_is_absent_on_ndtwins_own_pipeline_too(self):
        body, _left_out = rf.render_flow_stats_counted(1, [a_mac_row()])
        self.assertEqual(body["1"], [])

    def a_mac_and_ip_row(self):
        # A route keyed on the destination MAC AND an address: dropping only the MAC would list
        # a rule for every MAC, i.e. a wider rule than the switch holds.
        row = an_lpm_route(port=4)
        row["match"]["hdr.ethernet.dstAddr"] = {"type": "exact",
                                                "value": b"\x00\x00\x00\x00\x00\x04"}
        return row

    def test_a_mac_key_beside_a_listed_key_takes_the_whole_row_out(self):
        self.assertIsNone(rf.entry_to_ryu(self.a_mac_and_ip_row()))
        body = rf.render_flow_stats(1, [self.a_mac_and_ip_row(), an_lpm_route(port=5)])
        self.assertEqual([f["actions"] for f in body["1"]], [["OUTPUT:5"]])

    def test_that_row_is_counted_once_on_every_pipeline(self):
        for label, binding in (("ndtwin", route_binding.BASELINE), ("unbound", None),
                               ("package", a_renamed_binding())):
            with self.subTest(binding=label):
                row = self.a_mac_and_ip_row()
                if label == "package":
                    row["table"] = "RouteIngress.dest_routes"
                    row["match"] = {"hdr.ip4.dst": row["match"]["hdr.ipv4.dstAddr"],
                                    "hdr.ethernet.dstAddr": row["match"]["hdr.ethernet.dstAddr"]}
                    row["action"] = a_renamed_route()["action"]
                body, left_out = rf.render_flow_stats_counted(1, [row], binding=binding)
                self.assertEqual((body["1"], left_out), ([], 1))

    def test_a_dont_care_mac_key_beside_a_listed_key_is_ignored_as_before(self):
        row = an_lpm_route(port=4)
        row["match"]["hdr.ethernet.dstAddr"] = {"type": "ternary", "value": b"\x00" * 6,
                                                "mask": b"\x00" * 6}
        body, left_out = rf.render_flow_stats_counted(1, [row])
        self.assertEqual(([f["actions"] for f in body["1"]], left_out), ([["OUTPUT:4"]], 0))


class CounterPassthroughTest(unittest.TestCase):
    """
    Direct-counter values must reach the payload.

    Both ingress tables carry a direct_counter (ndtwin_switch.p4:263-264) added specifically so
    /stats/flow/<dpid> could report per-entry byte and packet counts. Until 2026-08-24 the
    renderer hardcoded zeroes, so a rule carrying gigabytes reported the same numbers as one
    that had never matched -- and the endpoint's whole purpose is telling those apart.
    """

    def flows(self, entries):
        return rf.render_flow_stats(1, entries)["1"]

    def test_real_counters_reach_the_payload(self):
        entry = an_lpm_route()
        entry["counters"] = {"bytes": 123456, "packets": 789}
        flow = self.flows([entry])[0]
        self.assertEqual(flow["byte_count"], 123456)
        self.assertEqual(flow["packet_count"], 789)

    def test_absent_counters_still_render_zero_rather_than_missing(self):
        # The L4 differential compares shapes against an OVS baseline, so the keys must exist
        # even when the switch said nothing. This is also the ambiguity worth knowing about:
        # 0 here means "not reported" as well as "idle", and the payload cannot say which.
        entry = an_lpm_route()
        entry.pop("counters", None)
        flow = self.flows([entry])[0]
        self.assertEqual(flow["byte_count"], 0)
        self.assertEqual(flow["packet_count"], 0)

    def test_a_null_counters_field_does_not_raise(self):
        # read_table_entries sets counters=None when the switch returned no counter_data; the
        # renderer runs on the kernel's 1 Hz polling path and must not raise there.
        entry = an_lpm_route()
        entry["counters"] = None
        flow = self.flows([entry])[0]
        self.assertEqual((flow["byte_count"], flow["packet_count"]), (0, 0))


class DurationComesFromTheProxysOwnRecordTest(unittest.TestCase):
    """
    `duration_sec`/`duration_nsec` must be the rule's age, or 0/0 meaning "unknown".

    FIXED-ISSUES G-13. bmv2 has no per-entry age, so these two fields were hardcoded zeroes and
    every rule on the P4 plane looked equally new. Measured 2026-09-07: one route
    installed, read back at +12 s and +32 s, `duration_sec: 0, duration_nsec: 0` both times --
    including for every rule that was already on the switch -- while `packet_count` moved. `ndt`
    could therefore not tell a rule an app left behind from a bring-up route, and marked the
    whole table UNKNOWN.

    The install record is the switch-independent half of the fix; these cases are the renderer's
    half. The two are joined by `rule_install_times.entry_key`, which is why the leading-zero and
    don't-care cases below are here rather than only in the key's own suite: they are the shapes
    in which the join silently comes apart, and when it does every rule reports 0/0 again --
    indistinguishable from the defect.
    """

    def setUp(self):
        self.clock = FakeClock()
        self.times = RuleInstallTimes(monotonic=self.clock, wall=FakeClock(1_700_000_000.0))

    def flows(self, entries):
        return rf.render_flow_stats(1, entries, install_times=self.times)["1"]

    def record(self, entry, dpid=1):
        self.times.record(dpid, entry["table"], entry["priority"], entry["match"], writer="api")

    def test_a_rule_this_proxy_installed_reports_how_long_ago(self):
        entry = an_lpm_route()
        self.record(entry)
        self.clock.advance(32)

        flow = self.flows([entry])[0]

        self.assertEqual(flow["duration_sec"], 32)

    def test_a_rule_with_no_record_stays_zero_which_is_what_unknown_looks_like(self):
        # The rule was on the switch before this proxy generation, or another controller wrote
        # it. 0/0 is what `ndt` already reads as "age unknown"; substituting the proxy's own
        # start time, or the poll time, would turn "I do not know" into a confident wrong number
        # that a residue scan cannot tell from a real one.
        flow = self.flows([an_lpm_route()])[0]

        self.assertEqual((flow["duration_sec"], flow["duration_nsec"]), (0, 0))

    def test_with_no_record_at_all_every_rule_reports_zero(self):
        # The pure-function default, and exactly what this endpoint did before G-13. It exists
        # so the translation stays testable without a registry; api_routes passes the real one.
        flow = rf.render_flow_stats(1, [an_lpm_route()])["1"][0]

        self.assertEqual((flow["duration_sec"], flow["duration_nsec"]), (0, 0))

    def test_the_sub_second_remainder_goes_into_duration_nsec(self):
        entry = an_lpm_route()
        self.record(entry)
        self.clock.advance(2.25)

        flow = self.flows([entry])[0]

        self.assertEqual((flow["duration_sec"], flow["duration_nsec"]), (2, 250_000_000))

    def test_a_rule_installed_this_instant_is_indistinguishable_from_an_undated_one(self):
        # Worth stating rather than hiding: an age of exactly zero renders 0/0, the same pair as
        # "no record". The payload shape has no third value, and inventing one nanosecond to
        # separate them would be a lie about the clock. A reader that must tell them apart has
        # to ask the proxy, not this endpoint.
        entry = an_lpm_route()
        self.record(entry)

        flow = self.flows([entry])[0]

        self.assertEqual((flow["duration_sec"], flow["duration_nsec"]), (0, 0))

    def test_a_negative_age_can_never_reach_the_payload(self):
        # duration_sec is unsigned on the wire, so a negative number here does not arrive as a
        # small negative -- it arrives as roughly 4.29 billion seconds of uptime.
        flow = rf.entry_to_ryu(an_lpm_route(), age_seconds=-3.0)

        self.assertEqual((flow["duration_sec"], flow["duration_nsec"]), (0, 0))

    def test_two_rules_in_one_table_at_one_priority_do_not_share_an_age(self):
        # The key that carried the stamp has to include the match. Without it every ipv4_lpm
        # entry on the switch collapses onto one record, and installing a single route would
        # date every route on that switch -- the residue scan would then attribute the entire
        # table to whichever app wrote last.
        installed = an_lpm_route(dst=b"\x0a\x00\x00\x04")
        untouched = an_lpm_route(dst=b"\x0a\x00\x00\x07")
        self.record(installed)
        self.clock.advance(12)

        rendered = {f["match"]["nw_dst"]: f for f in self.flows([installed, untouched])}

        self.assertEqual(rendered["10.0.0.4"]["duration_sec"], 12)
        self.assertEqual((rendered["10.0.0.7"]["duration_sec"],
                          rendered["10.0.0.7"]["duration_nsec"]), (0, 0))

    def test_bmv2_stripping_leading_zero_bytes_does_not_lose_the_rule_its_age(self):
        # P4Runtime canonical form strips leading zero bytes, so a value written as four bytes
        # can be read back as three. A key that compared raw bytes would miss on every such
        # entry and report 0/0 -- and 0/0 is precisely the defect, so nothing would look wrong.
        # `_ipv4_route_present` already had to learn this about the same field.
        written = an_lpm_route(dst=b"\x00\x00\x00\x04")
        self.record(written)
        self.clock.advance(7)

        read_back = an_lpm_route(dst=b"\x04")

        self.assertEqual(self.flows([read_back])[0]["duration_sec"], 7)

    def test_a_field_the_switch_echoes_as_dont_care_does_not_lose_the_rule_its_age(self):
        # A ternary field masked to zero matches everything, which is the same as not being in
        # the entry -- the renderer already drops it. If the key kept it, an entry read back
        # with a wildcard field the write never mentioned would key differently from the write.
        written = a_ternary_rule(priority=100)
        self.record(written)
        self.clock.advance(5)

        read_back = a_ternary_rule(priority=100)
        read_back["match"]["meta.l4_dst_port"] = {"type": "ternary", "value": b"\x00\x00",
                                                  "mask": b"\x00\x00"}

        self.assertEqual(self.flows([read_back])[0]["duration_sec"], 5)

    def test_a_rule_on_another_switch_does_not_borrow_this_ones_age(self):
        entry = an_lpm_route()
        self.record(entry, dpid=2)
        self.clock.advance(20)

        flow = self.flows([entry])[0]

        self.assertEqual((flow["duration_sec"], flow["duration_nsec"]), (0, 0))


# --- NDTwin's own pipeline, rendered, frozen in bytes ---------------------------
#
# [Co-developed with claude code -- Adam]
#
# 🔴 CAPTURED AT THE BASE. The roles work makes this renderer read its names out of a binding
# and stop listing actions it does not recognise -- and the NDTwin pipeline's /stats/flow body
# must not move by one byte, except for the two deliberate changes noted at the constant below. A table of every kind of row ndtwin_switch.p4 can
# hold (both route tables, the l2 table, the four actions it declares plus one it does not, a
# default row, a row with no usable match, a row with no action), rendered and serialised with
# sorted keys, is what "does not move" is compared against. The string below was produced by
# `ndtwin_pipeline_render()` against trunk 6291db35's proxy_agent/ in the commit that adds it,
# which changes no production file.


def ndtwin_pipeline_rows():
    """Every row shape ndtwin_switch.p4's tables can return, as read_table_entries reports it."""
    route_24 = an_lpm_route(dst=b"\x0a\x00\x01\x00", prefix=24, port=2)
    to_cpu = an_lpm_route(dst=b"\x0a\x00\x00\x09", port=1)
    to_cpu["action"] = {"name": "MyIngress.send_to_cpu", "params": {}}
    dropped = an_lpm_route(dst=b"\x0a\x00\x00\x08", port=1)
    dropped["action"] = {"name": "MyIngress.drop", "params": {}}
    no_action = an_lpm_route(dst=b"\x0a\x00\x00\x07", port=1)
    no_action["action"] = {"name": "NoAction", "params": {}}
    future = an_lpm_route(dst=b"\x0a\x00\x00\x06", port=1)
    future["action"] = {"name": "MyIngress.some_future_action", "params": {"port": b"\x05"}}
    missing = an_lpm_route(dst=b"\x0a\x00\x00\x05", port=1)
    missing["action"] = None
    l2 = {"table": "MyIngress.l2_forward", "priority": 0, "is_default": False,
          "match": {"hdr.ethernet.dstAddr": {"type": "exact",
                                             "value": b"\x00\x00\x00\x00\x00\x04"}},
          "action": {"name": "MyIngress.forward_l2", "params": {"port": b"\x03"}},
          "counters": {"bytes": 1500, "packets": 3}}
    unusable = {"table": "MyIngress.l2_forward", "priority": 0, "is_default": False,
                "match": {"meta.nothing_ryu_knows": {"type": "exact", "value": b"\x01"}},
                "action": {"name": "MyIngress.forward_l2", "params": {"port": b"\x03"}}}
    return [an_lpm_route(), route_24, a_ternary_rule(priority=101, port=4),
            a_ternary_rule(priority=-5, in_port_mask=b"\x00"), l2, to_cpu, dropped, no_action,
            future, missing, an_lpm_route(default=True), unusable]


def ndtwin_pipeline_render():
    import json
    return json.dumps(rf.render_flow_stats(1, ndtwin_pipeline_rows()), sort_keys=True)


#: Produced by ndtwin_pipeline_render() at 6291db35's proxy_agent/ (see the block above), with two
#: deliberate edits since: the 5-tuple row reads priority 100 (was the raw P4 value 101), and the
#: l2_forward row keyed on hdr.ethernet.dstAddr (`dl_dst`) is gone -- the kernel cannot evaluate
#: that key and would treat the row as matching everything. [Co-developed with claude code -- Adam]
BASELINE_NDTWIN_RENDER = (
    '{"1": [{"actions": ["OUTPUT:6"], "byte_count": 0, "cookie": 0, "duration_nsec": 0, "duration'
    '_sec": 0, "flags": 0, "hard_timeout": 0, "idle_timeout": 0, "length": 0, "match": {"dl_type"'
    ': 2048, "nw_dst": "10.0.0.4"}, "packet_count": 0, "priority": 0, "table_id": 0}, {"actions":'
    ' ["OUTPUT:2"], "byte_count": 0, "cookie": 0, "duration_nsec": 0, "duration_sec": 0, "flags":'
    ' 0, "hard_timeout": 0, "idle_timeout": 0, "length": 0, "match": {"dl_type": 2048, "nw_dst": '
    '"10.0.1.0/24"}, "packet_count": 0, "priority": 0, "table_id": 0}, {"actions": ["OUTPUT:4"], '
    '"byte_count": 0, "cookie": 0, "duration_nsec": 0, "duration_sec": 0, "flags": 0, "hard_timeo'
    'ut": 0, "idle_timeout": 0, "length": 0, "match": {"dl_type": 2048, "in_port": 3, "nw_dst": "'
    '10.0.0.4", "nw_proto": 6, "nw_src": "10.0.0.1"}, "packet_count": 0, "priority": 100, "table_'
    'id": 0}, {"actions": ["OUTPUT:9"], "byte_count": 0, "cookie": 0, "duration_nsec": 0, "durati'
    'on_sec": 0, "flags": 0, "hard_timeout": 0, "idle_timeout": 0, "length": 0, "match": {"dl_typ'
    'e": 2048, "nw_dst": "10.0.0.4", "nw_proto": 6, "nw_src": "10.0.0.1"}, "packet_count": 0, "pr'
    'iority": 0, "table_id": 0}, {"actions": ["OUTPUT:CONTROLLER"], "byte_count": 0, "cookie": 0,'
    ' "duration_nsec": 0, "duration_sec": 0, "flags": 0, "hard_timeout": 0, "idle_timeout": 0, "l'
    'ength": 0, "match": {"dl_type": 2048, "nw_dst": "10.0.0.9"}, "packet_count": 0, "priority": '
    '0, "table_id": 0}, {"actions": [], "byte_count": 0, "cookie": 0, "duration_nsec": 0, "durati'
    'on_sec": 0, "flags": 0, "hard_timeout": 0, "idle_timeout": 0, "length": 0, "match": {"dl_typ'
    'e": 2048, "nw_dst": "10.0.0.8"}, "packet_count": 0, "priority": 0, "table_id": 0}, {"actions'
    '": [], "byte_count": 0, "cookie": 0, "duration_nsec": 0, "duration_sec": 0, "flags": 0, "har'
    'd_timeout": 0, "idle_timeout": 0, "length": 0, "match": {"dl_type": 2048, "nw_dst": "10.0.0.'
    '7"}, "packet_count": 0, "priority": 0, "table_id": 0}, {"actions": [], "byte_count": 0, "coo'
    'kie": 0, "duration_nsec": 0, "duration_sec": 0, "flags": 0, "hard_timeout": 0, "idle_timeout'
    '": 0, "length": 0, "match": {"dl_type": 2048, "nw_dst": "10.0.0.6"}, "packet_count": 0, "pri'
    'ority": 0, "table_id": 0}, {"actions": [], "byte_count": 0, "cookie": 0, "duration_nsec": 0,'
    ' "duration_sec": 0, "flags": 0, "hard_timeout": 0, "idle_timeout": 0, "length": 0, "match": '
    '{"dl_type": 2048, "nw_dst": "10.0.0.5"}, "packet_count": 0, "priority": 0, "table_id": 0}]}'
)


class TheNdtwinPipelinesFlowStatsAreByteIdenticalToTheBaseTest(unittest.TestCase):
    """NDTwin's own /stats/flow body does not move, but for the two deliberate changes noted at
    BASELINE_NDTWIN_RENDER (a 5-tuple row's priority, and the destination-MAC row)."""

    def test_the_render_is_the_one_the_base_produced(self):
        self.assertTrue(BASELINE_NDTWIN_RENDER, "the base capture is missing")
        self.assertEqual(ndtwin_pipeline_render(), BASELINE_NDTWIN_RENDER)


# --- a foreign pipeline: the binding's vocabulary, and unknown actions left out -----------------
#
# [Co-developed with claude code -- Adam] fixtures/renamed_route's rows,
# as read_table_entries reports them: its route table and action under THEIR names, plus the
# second table whose action (tag_proto) nothing here knows.


def a_renamed_binding(owner="ndtwin"):
    from proxy_agent import route_binding

    return route_binding.RouteBinding(
        table="RouteIngress.dest_routes", match_field="hdr.ip4.dst",
        action="RouteIngress.send_via", dst_mac_param="next_mac", port_param="out_port",
        owner=owner, source=route_binding.SOURCE_PACKAGE, port_bitwidth=8)


def a_renamed_route(dst=b"\x0a\x00\x03\x03", port=3):
    return {"table": "RouteIngress.dest_routes", "priority": 0, "is_default": False,
            "match": {"hdr.ip4.dst": {"type": "lpm", "value": dst, "prefix_len": 32}},
            "action": {"name": "RouteIngress.send_via",
                       "params": {"out_port": bytes([port]), "next_mac": b"\x08" + bytes(5)}}}


def a_tag_row():
    # fixtures/renamed_route/pod-topo/s1-runtime.json's last row, as read_table_entries reports
    # it: proto_tags matches on the program's OWN field name, hdr.ip4.proto (p4info :41), not
    # ndtwin_switch's hdr.ipv4.protocol, which would be a row the fixture never
    # produces. [Co-developed with claude code -- Adam]
    return {"table": "RouteIngress.proto_tags", "priority": 0, "is_default": False,
            "match": {"hdr.ip4.proto": {"type": "exact", "value": b"\x11"}},
            "action": {"name": "RouteIngress.tag_proto", "params": {"tag": b"\x04"}}}


RENAMED_S1_RUNTIME = os.path.join(os.path.dirname(os.path.abspath(__file__)), "fixtures",
                                  "renamed_route", "pod-topo", "s1-runtime.json")


def _canonical(value):
    """An integer as P4Runtime's canonical bytestring (big-endian, no leading zeros)."""
    return value.to_bytes(max(1, (value.bit_length() + 7) // 8), "big")


def rows_as_read_back(runtime_json):
    """A runtime file's table_entries in read_table_entries' shape -- the rows that switch would
    hold after the package's entries went on. The unrendered count
    is tested on the fixture's REAL rows, not on a hand-made one. [Co-developed with claude
    code -- Adam]"""
    import socket

    with open(runtime_json) as fh:
        entries = json.load(fh)["table_entries"]
    rows = []
    for entry in entries:
        match = {}
        for field, value in (entry.get("match") or {}).items():
            if isinstance(value, list):
                match[field] = {"type": "lpm", "value": socket.inet_aton(value[0]),
                                "prefix_len": value[1]}
            else:
                match[field] = {"type": "exact", "value": _canonical(value)}
        params = {name: (bytes.fromhex(value.replace(":", "")) if isinstance(value, str)
                         else _canonical(value))
                  for name, value in (entry.get("action_params") or {}).items()}
        rows.append({"table": entry["table"], "priority": 0,
                     "is_default": bool(entry.get("default_action")), "match": match,
                     "action": {"name": entry["action_name"], "params": params}})
    return rows


class ARenamedBindingIsReadBackThroughItsOwnNamesTest(unittest.TestCase):
    """The reverse lookup is the binding's, so a renamed route renders as a route."""

    def test_the_renamed_route_renders_as_its_destination_and_output_port(self):
        flows = rf.render_flow_stats(1, [a_renamed_route(port=3)],
                                     binding=a_renamed_binding())["1"]
        self.assertEqual(len(flows), 1)
        self.assertEqual(flows[0]["match"], {"nw_dst": "10.0.3.3", "dl_type": 0x0800})
        self.assertEqual(flows[0]["actions"], ["OUTPUT:3"])

    def test_owner_package_is_rendered_too_ndtwin_reads_what_it_does_not_write(self):
        flows = rf.render_flow_stats(1, [a_renamed_route(port=2)],
                                     binding=a_renamed_binding(owner="package"))["1"]
        self.assertEqual(flows[0]["actions"], ["OUTPUT:2"])


class OnAForeignPipelineAnUnknownActionIsLeftOutAndCountedTest(unittest.TestCase):
    """Not rendered as a drop -- not listed, and counted for switch_state."""

    def test_an_unknown_action_on_a_bound_foreign_switch_is_not_listed(self):
        body, left_out = rf.render_flow_stats_counted(
            1, [a_renamed_route(), a_tag_row()], binding=a_renamed_binding())
        self.assertEqual([f["actions"] for f in body["1"]], [["OUTPUT:3"]])
        self.assertEqual(left_out, 1)

    def test_an_unknown_action_on_an_unbound_foreign_switch_is_not_listed_either(self):
        future = an_lpm_route()
        future["action"] = {"name": "MyIngress.set_ecmp_select", "params": {"base": b"\x01"}}
        body, left_out = rf.render_flow_stats_counted(1, [an_lpm_route(port=4), future],
                                                      binding=None)
        self.assertEqual([f["actions"] for f in body["1"]], [["OUTPUT:4"]])
        self.assertEqual(left_out, 1)

    def test_an_unbound_foreign_switch_keeps_the_vocabulary_it_had_before_roles(self):
        # A package without roles keeps its /stats/flow body: the author's ipv4_forward rows
        # still render as routes (and the live negative control has them to compare).
        body, left_out = rf.render_flow_stats_counted(1, [an_lpm_route(port=4)], binding=None)
        self.assertEqual(body, rf.render_flow_stats(1, [an_lpm_route(port=4)]))
        self.assertEqual(left_out, 0)

    def test_a_known_drop_is_still_a_drop_and_is_not_counted(self):
        dropped = a_renamed_route()
        dropped["action"] = {"name": "MyIngress.drop", "params": {}}
        body, left_out = rf.render_flow_stats_counted(1, [dropped], binding=a_renamed_binding())
        self.assertEqual(body["1"][0]["actions"], [])
        self.assertEqual(left_out, 0)

    def test_the_renamed_fixtures_own_rows_list_its_four_routes_and_count_its_tag_row(self):
        # `unrendered_entries` is every non-default row a foreign
        # switch holds that /stats/flow does not list. The fixture's s1 holds a default, four
        # routes and one proto_tags row whose action nothing here knows.
        rows = rows_as_read_back(RENAMED_S1_RUNTIME)
        self.assertEqual(len(rows), 6, "the fixture changed under this test")
        body, left_out = rf.render_flow_stats_counted(1, rows, binding=a_renamed_binding())
        self.assertEqual(sorted(f["actions"][0] for f in body["1"]),
                         ["OUTPUT:1", "OUTPUT:2", "OUTPUT:3", "OUTPUT:4"])
        self.assertEqual(left_out, 1)

    def test_a_default_row_is_never_counted(self):
        default = a_tag_row()
        default["is_default"] = True
        _body, left_out = rf.render_flow_stats_counted(1, [default],
                                                       binding=a_renamed_binding())
        self.assertEqual(left_out, 0)

    def test_a_row_with_no_usable_match_is_counted_whatever_its_action(self):
        # A route the renderer knows the action of, on a match field it cannot translate: not
        # listed (it would read as match-everything), so counted. Counting only rows
        # whose match it could translate would leave the fixture's own tag row uncounted.
        unusable = a_renamed_route()
        unusable["match"] = {"meta.nothing_ryu_knows": {"type": "exact", "value": b"\x01"}}
        body, left_out = rf.render_flow_stats_counted(1, [unusable, a_tag_row()],
                                                      binding=a_renamed_binding())
        self.assertEqual(body["1"], [])
        self.assertEqual(left_out, 2)

    def test_on_an_unbound_foreign_switch_the_same_rows_are_counted(self):
        body, left_out = rf.render_flow_stats_counted(1, [a_tag_row()], binding=None)
        self.assertEqual((body["1"], left_out), ([], 1))

    def test_ndtwins_own_pipeline_does_not_count_a_row_with_no_usable_match(self):
        body, left_out = rf.render_flow_stats_counted(1, ndtwin_pipeline_rows())
        self.assertEqual(left_out, 0)
        self.assertEqual(json.dumps(body, sort_keys=True), BASELINE_NDTWIN_RENDER)


def an_acl_permit_row(src=b"\x0a\x00\x00\x01", priority=10):
    """A second table of a package's pipeline (`apply { routes.apply(); acl.apply(); }`): a
    ternary source-address match whose action is NoAction, i.e. "permit, go on"."""
    return {"table": "RouteIngress.acl", "priority": priority, "is_default": False,
            "match": {"hdr.ipv4.srcAddr": {"type": "ternary", "value": src,
                                           "mask": b"\xff\xff\xff\xff"}},
            "action": {"name": "NoAction", "params": {}}}


class OnAPackageBindingOnlyTheBoundTableIsRenderedTest(unittest.TestCase):
    """
    The kernel's classifier merges every row of /stats/flow into ONE table and lets the highest
    priority win. A package's other tables (an ACL, a tag table) are not the route table, so
    rendering their rows beside the routes made them compete with them: a NoAction permit row at
    priority 10 rendered as a drop and beat the routes, and the flow read "no rule matches".
    Only the bound table is rendered; every other row is absent and counted.

    [Co-developed with claude code -- Adam]
    """

    def test_a_noaction_row_of_another_table_is_absent_and_counted(self):
        body, left_out = rf.render_flow_stats_counted(
            1, [a_renamed_route(), an_acl_permit_row()], binding=a_renamed_binding())
        self.assertEqual([f["actions"] for f in body["1"]], [["OUTPUT:3"]])
        self.assertEqual(left_out, 1)

    def test_each_row_of_the_other_tables_adds_one_to_the_count(self):
        rows = [a_renamed_route(), an_acl_permit_row(), an_acl_permit_row(src=b"\x0a\x00\x00\x02"),
                a_tag_row()]
        body, left_out = rf.render_flow_stats_counted(1, rows, binding=a_renamed_binding())
        self.assertEqual(len(body["1"]), 1)
        self.assertEqual(left_out, 3)

    def test_a_forwarding_row_of_another_table_is_absent_too(self):
        # Not only drops: a row whose action the renderer DOES know, in a table that is not the
        # route table, would be read as a second route.
        other = a_renamed_route(dst=b"\x0a\x00\x09\x09")
        other["table"] = "RouteIngress.second_routes"
        body, left_out = rf.render_flow_stats_counted(1, [a_renamed_route(), other],
                                                      binding=a_renamed_binding())
        self.assertEqual([f["match"]["nw_dst"] for f in body["1"]], ["10.0.3.3"])
        self.assertEqual(left_out, 1)

    def test_a_default_row_of_another_table_is_still_not_counted(self):
        default = an_acl_permit_row()
        default["is_default"] = True
        body, left_out = rf.render_flow_stats_counted(1, [a_renamed_route(), default],
                                                      binding=a_renamed_binding())
        self.assertEqual((len(body["1"]), left_out), (1, 0))

    def test_the_bound_tables_own_noaction_row_is_still_a_drop(self):
        permit = a_renamed_route()
        permit["action"] = {"name": "NoAction", "params": {}}
        body, left_out = rf.render_flow_stats_counted(1, [permit], binding=a_renamed_binding())
        self.assertEqual((body["1"][0]["actions"], left_out), ([], 0))

    def test_owner_package_binding_is_held_to_its_table_too(self):
        body, left_out = rf.render_flow_stats_counted(
            1, [a_renamed_route(), an_acl_permit_row()], binding=a_renamed_binding(owner="package"))
        self.assertEqual((len(body["1"]), left_out), (1, 1))

    def test_a_switch_with_no_binding_has_no_table_to_be_held_to(self):
        # Rendered in NDTwin's vocabulary as before roles existed: nothing names a route table.
        body, left_out = rf.render_flow_stats_counted(1, [an_lpm_route(port=4), an_acl_permit_row()],
                                                      binding=None)
        self.assertEqual(left_out, 0)
        self.assertEqual(len(body["1"]), 2)

    def test_ndtwins_own_pipeline_still_renders_every_table(self):
        # The baseline binding is not narrowed: its route table, its 5-tuple table and its l2
        # table are all NDTwin's. (The byte-for-byte capture above pins the whole body.)
        body, left_out = rf.render_flow_stats_counted(
            1, [an_lpm_route(port=4), a_ternary_rule(priority=101, port=5)],
            binding=route_binding.BASELINE)
        self.assertEqual([f["actions"] for f in body["1"]], [["OUTPUT:4"], ["OUTPUT:5"]])
        self.assertEqual(left_out, 0)


class AMatchRyuCannotSayIsLeftOutAndCountedOnEveryPipelineTest(unittest.TestCase):
    """
    The ternary writer's rule: "a rule the twin cannot describe is absent and counted, never
    described wrongly" applies to the new match kinds as well.

    [Co-developed with claude code -- Adam]
    A ternary field whose mask is a run of leading ones on an address renders as value/prefix; a
    full mask is an exact value; any other mask, and any range, has no Ryu spelling. Before this
    the renderer printed a ternary field's VALUE and dropped its mask (a /16 pattern became one
    address) and printed a range as 0, on NDTwin's own pipeline too. The generic writer cannot
    put such rows into NDTwin's tables (the owner check answers 409), but another writer could,
    and what is left out must not depend on who wrote it; tests/test_switch_state.py
    TheCountOnNdtwinsOwnPipelineTest runs the same rows through both endpoints.
    """

    def row(self, **fields):
        return {"table": "MyIngress.flow_5tuple", "priority": 7, "is_default": False,
                "match": fields,
                "action": {"name": "MyIngress.ipv4_forward", "params": {"port": b"\x02"}}}

    def ternary(self, value, mask):
        return {"type": "ternary", "value": value, "mask": mask}

    def counted(self, *rows, binding=route_binding.BASELINE):
        body, left_out = rf.render_flow_stats_counted(1, list(rows), binding=binding)
        return body["1"], left_out

    def test_a_cidr_shaped_mask_renders_as_a_prefix_like_lpm(self):
        flows, left_out = self.counted(self.row(**{
            "hdr.ipv4.dstAddr": self.ternary(b"\x0a\x01\x00\x00", b"\xff\xff\x00\x00")}))
        self.assertEqual(flows[0]["match"]["nw_dst"], "10.1.0.0/16")
        self.assertEqual(left_out, 0)

    def test_a_cidr_mask_on_the_source_address_and_a_slash_one_mask(self):
        flows, _ = self.counted(self.row(**{
            "hdr.ipv4.srcAddr": self.ternary(b"\x80\x00\x00\x00", b"\x80\x00\x00\x00")}))
        self.assertEqual(flows[0]["match"]["nw_src"], "128.0.0.0/1")

    def test_a_full_mask_is_still_an_exact_value_whatever_its_width_on_the_wire(self):
        # A full mask read back may be wider than its field (0xffff on a bit<9> field). bmv2's
        # P4Runtime server refuses to take one, so bmv2 does not report one; another target or
        # the Thrift CLI might. The renderer masks with the field's width either way.
        flows, left_out = self.counted(self.row(**{
            "standard_metadata.ingress_port": self.ternary(b"\x03", b"\xff\xff"),
            "meta.l4_dst_port": self.ternary(b"\x00\x50", b"\xff\xff")}))
        self.assertEqual((flows[0]["match"]["in_port"], flows[0]["match"]["tp_dst"]), (3, 80))
        self.assertEqual(left_out, 0)

    def test_a_non_cidr_mask_on_an_address_is_absent_and_counted(self):
        flows, left_out = self.counted(self.row(**{
            "hdr.ipv4.dstAddr": self.ternary(b"\x0a\x00\x01\x00", b"\xff\x00\xff\x00")}))
        self.assertEqual((flows, left_out), ([], 1))

    def test_a_low_bits_mask_is_not_mistaken_for_a_full_one_once_leading_zeros_are_stripped(self):
        # bmv2 reads 0x00ff back as the single byte ff. On a 16-bit port that is a partial
        # mask; on an 8-bit protocol it is the whole field.
        flows, left_out = self.counted(
            self.row(**{"meta.l4_dst_port": self.ternary(b"\x50", b"\xff")}),
            self.row(**{"hdr.ipv4.protocol": self.ternary(b"\x06", b"\xff")}))
        self.assertEqual([f["match"].get("nw_proto") for f in flows], [6])
        self.assertEqual(left_out, 1)

    def test_a_partial_mask_on_a_port_field_is_absent_and_counted(self):
        flows, left_out = self.counted(self.row(**{
            "meta.l4_dst_port": self.ternary(b"\x04\x00", b"\xfc\x00")}))
        self.assertEqual((flows, left_out), ([], 1))

    def test_a_partial_in_port_mask_is_absent_and_counted(self):
        # 0xff is the low EIGHT bits of the nine.
        flows, left_out = self.counted(self.row(**{
            "standard_metadata.ingress_port": self.ternary(b"\x03", b"\xff")}))
        self.assertEqual((flows, left_out), ([], 1))

    def test_a_range_field_is_absent_and_counted_not_rendered_as_zero(self):
        flows, left_out = self.counted(self.row(**{
            "meta.l4_dst_port": {"type": "range", "low": b"\x04\x00", "high": b"\x0b\xb8"}}))
        self.assertEqual((flows, left_out), ([], 1))

    def test_one_untranslatable_field_takes_the_whole_row_out_not_just_itself(self):
        # Listing the nw_dst alone would widen the rule to every port.
        flows, left_out = self.counted(self.row(**{
            "hdr.ipv4.dstAddr": self.ternary(b"\x0a\x00\x00\x04", b"\xff\xff\xff\xff"),
            "meta.l4_dst_port": {"type": "range", "low": b"\x04\x00", "high": b"\x0b\xb8"}}))
        self.assertEqual((flows, left_out), ([], 1))

    def test_a_range_on_a_field_the_renderer_does_not_translate_is_dropped_as_before(self):
        flows, left_out = self.counted(self.row(**{
            "hdr.ipv4.dstAddr": self.ternary(b"\x0a\x00\x00\x04", b"\xff\xff\xff\xff"),
            "meta.nothing_ryu_knows": {"type": "range", "low": b"\x01", "high": b"\x05"}}))
        self.assertEqual(flows[0]["match"]["nw_dst"], "10.0.0.4")
        self.assertEqual(left_out, 0)

    def test_a_default_row_is_not_counted_whatever_it_holds(self):
        row = self.row(**{"meta.l4_dst_port": {"type": "range", "low": b"\x01",
                                                "high": b"\x05"}})
        row["is_default"] = True
        self.assertEqual(self.counted(row), ([], 0))

    def test_on_a_foreign_switch_a_row_with_an_unknown_action_and_a_range_is_counted_once(self):
        row = self.row(**{"meta.l4_dst_port": {"type": "range", "low": b"\x01",
                                                "high": b"\x05"}})
        row["action"] = {"name": "MyIngress.set_ecmp_select", "params": {}}
        self.assertEqual(self.counted(row, binding=None), ([], 1))

    def test_the_single_entry_translator_also_refuses_the_row(self):
        # entry_to_ryu is public; a caller that skips the count must still not get a row with
        # the field missing or flattened. Each row also holds a field that DOES translate, so
        # listing it without the other one would be a usable-looking, wrong rule.
        exact = self.ternary(b"\x0a\x00\x00\x04", b"\xff\xff\xff\xff")
        self.assertIsNone(rf.entry_to_ryu(self.row(**{
            "hdr.ipv4.dstAddr": exact,
            "meta.l4_dst_port": {"type": "range", "low": b"\x04\x00", "high": b"\x0b\xb8"}})))
        self.assertIsNone(rf.entry_to_ryu(self.row(**{
            "hdr.ipv4.srcAddr": exact,
            "hdr.ipv4.dstAddr": self.ternary(b"\x0a\x00\x01\x00", b"\xff\x00\xff\x00")})))

    def test_a_partial_mask_row_is_absent_from_the_http_shaped_body_too(self):
        body = rf.render_flow_stats(1, [self.row(**{
            "hdr.ipv4.dstAddr": self.ternary(b"\x0a\x00\x01\x00", b"\xff\x00\xff\x00")})])
        self.assertEqual(body, {"1": []})


if __name__ == "__main__":
    unittest.main(verbosity=2)
