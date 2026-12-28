#!/usr/bin/env python3
"""The low-rate flow watch, with a fake `tc` and a clock turned by hand.

[Co-developed with claude code -- Adam]

`flow_watch.py` decides which flows get a rule of their own and what that rule is; nothing here
runs `tc`, sleeps, needs root or touches a network. `FakeTc` records every batch it is handed and
can refuse lines the way `tc -force -batch -` does (an error, then `Command failed -:<n>`); the
time is a number each test passes in.

What is on trial, one class each:
  * naming: the key a frame gets is the key the kernel files it under (identifyFrame, then the
    collector's TCP/UDP/ICMP, not-a-later-fragment test) -- the frames are the C++ tests' frames
    (tests/test_FlowKeyFamilies.cpp), rebuilt here byte for byte;
  * the tc lines, word for word as the trial version ran them on a live fabric;
  * each rule of the design from both sides of its limit;
  * refusals, the time limit, the budget of tc runs a second, and the rate estimate.

unittest rather than pytest because the lane executes each of these files directly.
"""

import os
import socket
import struct
import subprocess
import sys
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
PROXY_DIR = os.path.dirname(HERE)
sys.path.insert(0, os.path.join(PROXY_DIR, "mininet"))

import flow_watch as fw  # noqa: E402


# --- frames, built the way tests/test_FlowKeyFamilies.cpp builds them ------------------------

def be16(value):
    return struct.pack("!H", value)


def ethernet(dst_byte=0x02, src_byte=0x01, ethertype=0x0800):
    return bytes([dst_byte] * 6 + [src_byte] * 6) + be16(ethertype)


def ipv4_frame(src="10.0.0.2", dst="10.0.0.4", protocol=17, sport=47339, dport=5002,
               fragment_word=0, trailing=0, first_byte=0x45):
    """ipv4Frame() of the C++ test: Ethernet, a 20-byte IPv4 header, 8 bytes of L4."""
    frame = ethernet()
    frame += bytes([first_byte, 0]) + be16(28) + be16(1) + be16(fragment_word)
    frame += bytes([64, protocol]) + be16(0)
    frame += socket.inet_aton(src) + socket.inet_aton(dst)
    frame += be16(sport) + be16(dport) + be16(8) + be16(0)
    return frame + b"\x00" * trailing


def with_labels(unlabelled, labels, ethertype=0x8847, last_is_bottom=True):
    out = unlabelled[:12] + be16(ethertype)
    for i, label in enumerate(labels):
        bottom = last_is_bottom and i + 1 == len(labels)
        out += struct.pack("!I", (label << 12) | (0x100 if bottom else 0) | 64)
    return out + unlabelled[14:]


def with_vlan_tag(frame):
    return frame[:12] + be16(0x8100) + be16(100) + frame[12:]


def key(protocol, src, dst, a, b):
    return fw.FlowKey(protocol, struct.unpack("!I", socket.inet_aton(src))[0],
                      struct.unpack("!I", socket.inet_aton(dst))[0], a, b)


UDP = key(17, "10.0.0.2", "10.0.0.4", 47339, 5002)


# --- a fake tc --------------------------------------------------------------------------------

class Completed:
    def __init__(self, returncode, stdout):
        self.returncode, self.stdout = returncode, stdout


class FakeTc:
    """`subprocess.run` for `tc -force -batch -`: records each batch, refuses what it is told."""

    def __init__(self, refuse=None, error="Error: Unknown action \"police\"."):
        self.batches = []
        self.kwargs = []
        self.refuse = refuse            # line -> bool
        self.error = error
        self.timeout = False

    def __call__(self, argv, **kwargs):
        assert argv == ["tc", "-force", "-batch", "-"], argv
        self.kwargs.append(kwargs)
        lines = kwargs["input"].splitlines()
        self.batches.append(lines)
        if self.timeout:
            raise subprocess.TimeoutExpired(argv, kwargs.get("timeout"))
        failed = [n for n, line in enumerate(lines, 1) if self.refuse and self.refuse(line)]
        out = "".join("%s\nCommand failed -:%d\n" % (self.error, n) for n in failed)
        return Completed(1 if failed else 0, out)

    def verbs(self):
        return [batch[0].split()[1] for batch in self.batches]


#: Three switches in a row, h1 on s1 port 3, h4 on s3 port 3; s1-s2 on port 1/1, s2-s3 on 2/1.
#: Ingress on every port, egress on the two ports facing a host -- link_telemetry's plan.
MANIFEST = {
    "rate": 256, "trunc": 128, "group": 27, "flow_watch": 64,
    "switches": [
        {"dpid": 1, "ports": {"1": {"ifname": "s1-eth1", "ingress": True, "egress": False},
                              "3": {"ifname": "s1-eth3", "ingress": True, "egress": True}}},
        {"dpid": 2, "ports": {"1": {"ifname": "s2-eth1", "ingress": True, "egress": False},
                              "2": {"ifname": "s2-eth2", "ingress": True, "egress": False}}},
        {"dpid": 3, "ports": {"1": {"ifname": "s3-eth1", "ingress": True, "egress": False},
                              "3": {"ifname": "s3-eth3", "ingress": True, "egress": True}}},
    ],
}
DIRECTIONS = 8          # six ingress, two egress

#: The flow's way in (h1 -> s1 port 3) and way out (s3 port 3 -> h4).
ENTRY = (1, 3, True)
EXIT = (3, 3, False)


class WatchFixture(unittest.TestCase):

    def setUp(self):
        self.tc = FakeTc()
        self.said = []
        self.watch = fw.Watch.from_manifest(MANIFEST, log=self.said.append, run=self.tc)

    def sample(self, now, frame=None, point=ENTRY, rate=256):
        dpid, port, ingress = point
        self.watch.on_sample(frame if frame is not None else ipv4_frame(),
                             dpid, port, ingress, rate, now)

    def flow(self, k=UDP):
        return self.watch.flows.get(k)

    def watched_large_flow(self):
        """A watched UDP flow, then removed as large at t=14.0. Returns nothing; state is set."""
        self.sample(10.5)
        for t in (11.5, 12.5, 13.5):
            self.sample(t, rate=2000)
        self.watch.tick(14.0)
        self.assertFalse(self.flow().watched)


# =============================================================================================
# naming
# =============================================================================================

class NamingFollowsTheKernelTest(unittest.TestCase):
    """Each frame from tests/test_FlowKeyFamilies.cpp, and the key the kernel gives it."""

    def test_frames_without_labels_keep_their_keys(self):
        self.assertEqual(fw.flow_of(ipv4_frame()), UDP)
        tcp = bytearray(ipv4_frame(protocol=6, sport=40000, dport=5201, trailing=12))
        tcp[14 + 20 + 13] = 0x10
        self.assertEqual(fw.flow_of(bytes(tcp)), key(6, "10.0.0.2", "10.0.0.4", 40000, 5201))

    def test_one_vlan_tag_is_stripped(self):
        frame = with_vlan_tag(ipv4_frame("10.0.0.7", "10.0.0.8", 17, 4444, 5555))
        self.assertEqual(fw.flow_of(frame), key(17, "10.0.0.7", "10.0.0.8", 4444, 5555))

    def test_ipv4_options_move_the_ports_and_the_parser_follows_them(self):
        frame = ethernet() + bytes([0x46, 0]) + be16(32) + be16(1) + be16(0)
        frame += bytes([64, 6]) + be16(0) + socket.inet_aton("10.0.0.5")
        frame += socket.inet_aton("10.0.0.6") + bytes([1, 1, 1, 0])
        frame += be16(6001) + be16(40999) + b"\x00" * 16
        self.assertEqual(fw.flow_of(frame), key(6, "10.0.0.5", "10.0.0.6", 6001, 40999))

    def test_an_ihl_below_five_is_no_flow(self):
        self.assertIsNone(fw.flow_of(ipv4_frame(first_byte=0x44)))

    def test_the_version_nibble_is_not_read_once_the_ethertype_says_ipv4(self):
        # identifyFrame reads ihl and nothing else of the first byte; neither does this.
        self.assertEqual(fw.flow_of(ipv4_frame(first_byte=0x65)), UDP)

    def test_a_later_fragment_is_no_flow(self):
        self.assertIsNone(fw.flow_of(ipv4_frame("10.0.0.1", "10.0.0.4", 17, 1111, 2222,
                                                fragment_word=100)))

    def test_another_protocol_is_no_flow(self):
        self.assertIsNone(fw.flow_of(ipv4_frame(protocol=89, sport=0, dport=0)))
        self.assertIsNone(fw.flow_of(ipv4_frame(protocol=2, sport=0, dport=0)))

    def test_icmp_carries_its_type_and_its_code_masked_to_four_bits(self):
        frame = ipv4_frame("10.0.0.7", "10.0.0.8", 1, 0x0301, 0, trailing=20)
        self.assertEqual(fw.flow_of(frame), key(1, "10.0.0.7", "10.0.0.8", 3, 1))
        masked = ipv4_frame("10.0.0.7", "10.0.0.8", 1, 0x0311, 0)
        self.assertEqual(fw.flow_of(masked), key(1, "10.0.0.7", "10.0.0.8", 3, 1))

    def test_ipv6_arp_and_an_exercises_own_ethertype_are_no_flow(self):
        ipv6 = ethernet(ethertype=0x86DD) + bytes([0x60, 0, 0, 0]) + be16(8) + bytes([17, 64])
        ipv6 += b"\x20\x01" + b"\x00" * 14 + b"\x20\x01" + b"\x00" * 13 + b"\x02"
        ipv6 += be16(5201) + be16(33334) + be16(8) + be16(0)
        self.assertIsNone(fw.flow_of(ipv6))
        self.assertIsNone(fw.flow_of(ethernet(ethertype=0x0806) + b"\x00" * 28))
        self.assertIsNone(fw.flow_of(ethernet(ethertype=0x1234) + b"\x00" * 18))

    def test_labels_give_the_key_of_the_same_packet_without_them(self):
        plain = ipv4_frame()
        self.assertEqual(fw.flow_of(with_labels(plain, [1000])), UDP)
        tcp = ipv4_frame(protocol=6, sport=40000, dport=5201, trailing=12)
        self.assertEqual(fw.flow_of(with_labels(tcp, [16, 1000])),
                         key(6, "10.0.0.2", "10.0.0.4", 40000, 5201))
        self.assertEqual(fw.flow_of(with_labels(plain, [1000], ethertype=0x8848)), UDP)
        self.assertEqual(fw.flow_of(with_vlan_tag(with_labels(plain, [1000]))), UDP)

    def test_a_label_stack_is_walked_to_its_bound_and_no_further(self):
        plain = ipv4_frame()
        eight = [16, 17, 18, 19, 20, 21, 22, 23]
        self.assertEqual(fw.flow_of(with_labels(plain, eight)), UDP)
        self.assertIsNone(fw.flow_of(with_labels(plain, eight + [24])))
        self.assertIsNone(fw.flow_of(with_labels(plain, eight, last_is_bottom=False)))

    def test_a_stack_cut_by_the_capture_is_no_flow(self):
        two = with_labels(ipv4_frame(), [16, 1000])
        self.assertIsNone(fw.flow_of(two[:14 + 4 + 2]))
        self.assertIsNone(fw.flow_of(with_labels(ipv4_frame(), [1000])[:14 + 4 + 10]))
        for n in (15, 16, 17, 19, 20):
            self.assertIsNone(fw.flow_of(two[:n]))

    def test_a_payload_that_only_starts_like_ipv4_is_no_flow(self):
        labelled = bytearray(with_labels(ipv4_frame(trailing=20), [1000]))
        nibble_zero = bytearray(labelled)
        nibble_zero[18] = 0x05
        self.assertIsNone(fw.flow_of(bytes(nibble_zero)))
        short_header = bytearray(labelled)
        short_header[18] = 0x42
        self.assertIsNone(fw.flow_of(bytes(short_header)))
        short_total = bytearray(labelled)
        short_total[20:22] = be16(8)
        self.assertIsNone(fw.flow_of(bytes(short_total)))

    def test_options_the_capture_cut_leave_no_flow(self):
        frame = bytearray(ipv4_frame())
        frame[14] = 0x46
        self.assertIsNone(fw.flow_of(bytes(frame[:14 + 22])))
        self.assertIsNone(fw.flow_of(with_labels(bytes(frame), [1000])[:14 + 4 + 22]))


class WhatCanStartAWatchTest(unittest.TestCase):

    def test_an_ordinary_frame_can(self):
        self.assertEqual(fw.watchable(ipv4_frame()), UDP)

    def test_ports_the_capture_cut_off_cannot(self):
        # The kernel files it under ports 0; no rule can match exactly that.
        cut = ipv4_frame()[:14 + 20 + 2]
        self.assertEqual(fw.flow_of(cut), key(17, "10.0.0.2", "10.0.0.4", 0, 0))
        self.assertIsNone(fw.watchable(cut))

    def test_an_icmp_code_above_fifteen_cannot(self):
        self.assertEqual(fw.watchable(ipv4_frame(protocol=1, sport=0x030F, dport=0)),
                         key(1, "10.0.0.2", "10.0.0.4", 3, 15))
        self.assertIsNone(fw.watchable(ipv4_frame(protocol=1, sport=0x0310, dport=0)))

    def test_a_first_fragment_cannot(self):
        first = ipv4_frame(fragment_word=0x2000)
        self.assertEqual(fw.flow_of(first), UDP)
        self.assertIsNone(fw.watchable(first))


# =============================================================================================
# the tc lines
# =============================================================================================

class TheTcLinesTest(unittest.TestCase):
    """Transcribed from the trial version that ran on a live fabric, not read back from code."""

    PORTS = [("s1-eth1", "ingress"), ("s1-eth3", "egress")]

    def test_udp(self):
        self.assertEqual(fw.rule_lines("add", self.PORTS, UDP, 1, 1, 27, 128), [
            "filter add dev s1-eth1 ingress protocol ip pref 27 handle 1 flower ip_proto udp "
            "src_ip 10.0.0.2 dst_ip 10.0.0.4 src_port 47339 dst_port 5002 action police "
            "pkts_rate 40 pkts_burst 20 conform-exceed continue/pipe action sample rate 1 "
            "group 27 trunc 128",
            "filter add dev s1-eth3 egress protocol ip pref 27 handle 1 flower ip_proto udp "
            "src_ip 10.0.0.2 dst_ip 10.0.0.4 src_port 47339 dst_port 5002 action police "
            "pkts_rate 40 pkts_burst 20 conform-exceed continue/pipe action sample rate 1 "
            "group 27 trunc 128"])

    def test_tcp(self):
        tcp = key(6, "10.0.0.1", "10.0.0.3", 40000, 5201)
        self.assertEqual(fw.rule_lines("replace", self.PORTS, tcp, 7, 4, 27, 128), [
            "filter replace dev s1-eth1 ingress protocol ip pref 27 handle 7 flower ip_proto tcp "
            "src_ip 10.0.0.1 dst_ip 10.0.0.3 src_port 40000 dst_port 5201 action police "
            "pkts_rate 160 pkts_burst 80 conform-exceed continue/pipe action sample rate 4 "
            "group 27 trunc 128",
            "filter replace dev s1-eth3 egress protocol ip pref 27 handle 7 flower ip_proto tcp "
            "src_ip 10.0.0.1 dst_ip 10.0.0.3 src_port 40000 dst_port 5201 action police "
            "pkts_rate 160 pkts_burst 80 conform-exceed continue/pipe action sample rate 4 "
            "group 27 trunc 128"])

    def test_icmp_has_its_own_preference_and_matches_type_and_code(self):
        ping = key(1, "10.0.0.1", "10.0.0.4", 8, 0)
        self.assertEqual(fw.rule_lines("add", self.PORTS, ping, 2, 1, 27, 128), [
            "filter add dev s1-eth1 ingress protocol ip pref 28 handle 2 flower ip_proto icmp "
            "src_ip 10.0.0.1 dst_ip 10.0.0.4 type 8 code 0 action police pkts_rate 40 "
            "pkts_burst 20 conform-exceed continue/pipe action sample rate 1 group 27 trunc 128",
            "filter add dev s1-eth3 egress protocol ip pref 28 handle 2 flower ip_proto icmp "
            "src_ip 10.0.0.1 dst_ip 10.0.0.4 type 8 code 0 action police pkts_rate 40 "
            "pkts_burst 20 conform-exceed continue/pipe action sample rate 1 group 27 trunc 128"])

    def test_delete(self):
        self.assertEqual(fw.delete_lines(self.PORTS, 28, 2), [
            "filter del dev s1-eth1 ingress protocol ip pref 28 handle 2 flower",
            "filter del dev s1-eth3 egress protocol ip pref 28 handle 2 flower"])

    def test_both_preferences_come_before_the_1_in_256_rule(self):
        # link_telemetry adds its matchall without a preference; the kernel gives the first such
        # filter 49152. A flow rule consulted after it would never see a packet it samples.
        self.assertLess(fw.PREF_PORTS, fw.BASE_RULE_PREF)
        self.assertLess(fw.PREF_ICMP, fw.BASE_RULE_PREF)
        self.assertNotEqual(fw.PREF_PORTS, fw.PREF_ICMP)

    def test_the_policer_scales_with_every_and_lets_the_excess_fall_through(self):
        line = fw.rule_lines("add", self.PORTS, UDP, 1, 8, 27, 128)[0]
        self.assertIn("action police pkts_rate 320 pkts_burst 160 conform-exceed continue/pipe "
                      "action sample rate 8 ", line)
        self.assertLess(line.index("action police"), line.index("action sample"))

    def test_one_line_per_sampled_direction_of_every_port_in_the_manifest(self):
        tc = FakeTc()
        watch = fw.Watch.from_manifest(MANIFEST, run=tc)
        watch.on_sample(ipv4_frame(), 1, 3, True, 256, 10.0)
        self.assertEqual(len(tc.batches), 1)
        self.assertEqual([line.split()[3:5] for line in tc.batches[0]], [
            ["s1-eth1", "ingress"], ["s1-eth3", "ingress"], ["s1-eth3", "egress"],
            ["s2-eth1", "ingress"], ["s2-eth2", "ingress"],
            ["s3-eth1", "ingress"], ["s3-eth3", "ingress"], ["s3-eth3", "egress"]])

    def test_an_interface_name_that_is_not_a_plain_name_is_refused(self):
        bad = {"rate": 256, "trunc": 128, "group": 27, "flow_watch": 64, "switches": [
            {"dpid": 1, "ports": {"1": {"ifname": "s1-eth1 ingress matchall action drop",
                                        "ingress": True, "egress": False}}}]}
        with self.assertRaises(ValueError):
            fw.Watch.from_manifest(bad, run=FakeTc())

    def test_a_value_that_is_not_an_integer_never_reaches_a_line(self):
        with self.assertRaises(ValueError):
            fw.rule_lines("add", self.PORTS, UDP, 1, 1, "27; reboot", 128)
        with self.assertRaises(ValueError):
            fw.rule_lines("add", self.PORTS, fw.FlowKey(17, 1, 2, "53", 53), 1, 1, 27, 128)

    def test_a_manifest_without_the_key_follows_nothing(self):
        without = {k: v for k, v in MANIFEST.items() if k != "flow_watch"}
        self.assertIsNone(fw.Watch.from_manifest(without, run=FakeTc()))
        self.assertIsNone(fw.Watch.from_manifest(dict(MANIFEST, flow_watch=0), run=FakeTc()))


# =============================================================================================
# the rules, each from both sides of its limit
# =============================================================================================

class TheNumbersTest(unittest.TestCase):

    def test_every_is_the_largest_power_of_two_with_every_times_target_at_most_the_rate(self):
        self.assertEqual(fw.every_for(0), 1)
        self.assertEqual(fw.every_for(19.99), 1)
        self.assertEqual(fw.every_for(20), 2)
        self.assertEqual(fw.every_for(39.99), 2)
        self.assertEqual(fw.every_for(40), 4)
        self.assertEqual(fw.every_for(1279), 64)

    def test_every_changes_when_the_rate_has_moved_by_a_factor_of_two(self):
        self.assertFalse(fw.needs_change(4, 79.99))
        self.assertTrue(fw.needs_change(4, 80))
        self.assertFalse(fw.needs_change(4, 20.01))
        self.assertTrue(fw.needs_change(4, 20))
        self.assertFalse(fw.needs_change(1, 0), "1 in 1 is as fine as it gets")

    def test_large_and_small_come_from_the_base_rate(self):
        watch = fw.Watch.from_manifest(dict(MANIFEST, rate=100), run=FakeTc())
        self.assertEqual((watch.large_pps, watch.small_pps), (500, 200))
        watch = fw.Watch.from_manifest(MANIFEST, run=FakeTc())
        self.assertEqual((watch.large_pps, watch.small_pps), (1280, 512))


class StartOnTheFirstSampleTest(WatchFixture):

    def test_the_first_sample_puts_the_rule_on_at_one_in_one(self):
        self.sample(10.0)
        self.assertEqual(self.tc.verbs(), ["add"])
        self.assertEqual(len(self.tc.batches[0]), DIRECTIONS)
        self.assertIn("action sample rate 1 group 27 trunc 128", self.tc.batches[0][0])
        self.assertTrue(self.flow().watched)
        self.assertEqual(self.watch.counters.watch_added, 1)
        self.assertEqual(self.watch.counters.flows_watched, 1)

    def test_further_samples_of_a_watched_flow_run_nothing(self):
        for t in (10.0, 10.1, 10.2, 11.0):
            self.sample(t, rate=1)
        self.assertEqual(len(self.tc.batches), 1)

    def test_a_frame_that_names_no_flow_runs_nothing(self):
        self.sample(10.0, frame=ethernet(ethertype=0x0806) + b"\x00" * 28)
        self.sample(10.0, frame=ipv4_frame(fragment_word=0x2000))
        self.assertEqual(self.tc.batches, [])
        self.assertEqual(self.watch.flows, {})


class TheThreeWholeSecondsTest(WatchFixture):

    def test_no_decision_before_three_whole_seconds_in_the_state(self):
        self.sample(10.5)
        for t in (11.5, 12.5, 13.5):
            self.sample(t, rate=5000)
        self.watch.tick(13.999)
        self.assertEqual(self.tc.verbs(), ["add"])
        self.assertIsNone(self.watch.rate(self.flow(), 13.999))
        self.watch.next_tick = None
        self.watch.tick(14.0)
        self.assertEqual(self.tc.verbs(), ["add", "del"])


class LargeAndSmallTest(WatchFixture):

    def feed(self, rate, seconds):
        for t in seconds:
            self.sample(t + 0.5, rate=rate)

    def test_just_under_large_keeps_its_rule(self):
        self.sample(10.5)
        self.feed(1279, (11, 12, 13))
        self.watch.tick(14.0)
        self.assertTrue(self.flow().watched)

    def test_large_loses_its_rule(self):
        self.sample(10.5)
        self.feed(1280, (11, 12, 13))
        self.watch.tick(14.0)
        self.assertFalse(self.flow().watched)
        self.assertEqual(self.tc.verbs()[-1], "del")
        self.assertEqual(self.watch.counters.watch_removed, 1)
        self.assertEqual(self.watch.counters.flows_watched, 0)

    def test_back_at_small_gets_its_rule_again(self):
        self.watched_large_flow()
        self.feed(511, (15, 16, 17))
        self.watch.tick(18.0)
        self.assertTrue(self.flow().watched)
        self.assertEqual(self.tc.verbs(), ["add", "del", "add"])
        self.assertIn("action sample rate 32 ", self.tc.batches[-1][0])

    def test_at_small_it_stays_without_one(self):
        self.watched_large_flow()
        self.feed(512, (15, 16, 17))
        self.watch.tick(18.0)
        self.assertFalse(self.flow().watched)
        self.assertEqual(self.tc.verbs(), ["add", "del"])

    def test_a_late_sample_of_the_removed_rule_does_not_bring_it_back(self):
        self.watched_large_flow()
        self.sample(14.01, rate=1)
        self.sample(14.02, rate=1)
        self.assertEqual(self.tc.verbs(), ["add", "del"])
        self.assertFalse(self.flow().watched)


class EveryTest(WatchFixture):

    def test_a_rate_inside_the_band_keeps_the_rule(self):
        self.sample(10.5)
        for t in (11.5, 12.5, 13.5):
            self.sample(t, rate=19)
        self.watch.tick(14.0)
        self.assertEqual(self.tc.verbs(), ["add"])

    def test_twice_the_band_replaces_it_with_the_policer_scaled(self):
        self.sample(10.5)
        for t in (11.5, 12.5, 13.5):
            self.sample(t, rate=160)
        self.watch.tick(14.0)
        self.assertEqual(self.tc.verbs(), ["add", "replace"])
        self.assertEqual(len(self.tc.batches[-1]), DIRECTIONS)
        self.assertIn("action police pkts_rate 640 pkts_burst 320 conform-exceed continue/pipe "
                      "action sample rate 16 ", self.tc.batches[-1][0])
        self.assertEqual(self.flow().every, 16)
        self.assertEqual(self.watch.counters.watch_changed, 1)

    def test_after_a_change_the_next_decision_waits_three_whole_seconds(self):
        self.test_twice_the_band_replaces_it_with_the_policer_scaled()
        for t in (14.5, 15.5, 16.5, 17.5):
            self.sample(t, rate=1000)
        self.watch.tick(17.9)
        self.assertEqual(self.tc.verbs(), ["add", "replace"])
        self.watch.next_tick = None
        self.watch.tick(18.0)
        self.assertEqual(self.tc.verbs(), ["add", "replace", "replace"])


class IdleTest(WatchFixture):

    def test_just_under_fifteen_seconds_silent_keeps_it(self):
        self.sample(20.0)
        self.watch.tick(34.99)
        self.assertEqual(self.tc.verbs(), ["add"])
        self.assertIn(UDP, self.watch.flows)

    def test_fifteen_seconds_silent_removes_the_rule_and_forgets_the_flow(self):
        self.sample(20.0)
        self.watch.tick(35.0)
        self.assertEqual(self.tc.verbs(), ["add", "del"])
        self.assertEqual(self.watch.flows, {})
        self.assertEqual(self.watch.counters.flows_watched, 0)

    def test_a_flow_without_a_rule_is_forgotten_without_running_tc(self):
        self.watched_large_flow()
        self.watch.next_tick = None
        self.watch.tick(13.5 + 15.0)
        self.assertEqual(self.tc.verbs(), ["add", "del"])
        self.assertEqual(self.watch.flows, {})


class CapacityTest(WatchFixture):

    def fill(self, start=100.0):
        """64 flows, six new ones a second (the budget of tc runs lets no more in), then every
        one of them sampled again from T on, flow n at T + n ms. Returns T."""
        for n in range(64):
            self.sample(start + n // 6 + 0.01 * (n % 6), frame=ipv4_frame(sport=1000 + n))
        self.assertEqual(self.watch.counters.flows_watched, 64)
        then = start + 64 // 6 + 1
        for n in range(64):
            self.sample(then + 0.001 * n, frame=ipv4_frame(sport=1000 + n), rate=1)
        return then

    def test_sixty_four_flows_are_watched(self):
        self.fill()
        self.assertEqual(self.tc.verbs(), ["add"] * 64)
        self.assertEqual(self.watch.free, [])

    def test_the_sixty_fifth_is_turned_away_while_every_flow_spoke_within_three_seconds(self):
        then = self.fill()
        self.sample(then + 2.99, frame=ipv4_frame(sport=9999))
        self.assertEqual(len(self.tc.batches), 64)
        self.assertEqual(self.watch.counters.watch_full, 1)
        self.assertNotIn(fw.watchable(ipv4_frame(sport=9999)), self.watch.flows)

    def test_the_sixty_fifth_takes_the_place_of_the_flow_silent_three_seconds(self):
        then = self.fill()
        oldest = min(self.watch.flows.values(), key=lambda f: f.last)
        self.assertEqual(oldest.last, then)
        self.sample(then + 3.0, frame=ipv4_frame(sport=9999))
        self.assertEqual(self.tc.verbs()[-2:], ["del", "add"])
        self.assertNotIn(oldest.key, self.watch.flows)
        self.assertIn(fw.watchable(ipv4_frame(sport=9999)), self.watch.flows)
        self.assertEqual(self.watch.counters.flows_watched, 64)
        self.assertEqual(self.watch.counters.watch_full, 0)


class RefusalTest(WatchFixture):

    def test_a_write_refused_in_part_is_taken_back_and_counted(self):
        self.tc.refuse = lambda line: line.startswith("filter add") and "s3-eth3 egress" in line
        self.sample(10.0)
        self.assertEqual(self.tc.verbs(), ["add", "del"])
        self.assertEqual(self.tc.batches[1], fw.delete_lines(self.watch.interfaces, 27, 1))
        self.assertEqual(self.watch.counters.watch_refused, 1)
        self.assertEqual(self.watch.counters.flows_watched, 0)
        self.assertEqual(self.watch.flows, {})
        self.assertIn(1, self.watch.free)
        self.assertFalse(self.watch.stopped)

    def test_a_change_refused_in_part_takes_the_flows_rule_off(self):
        self.sample(10.5)
        for t in (11.5, 12.5, 13.5):
            self.sample(t, rate=160)
        self.tc.refuse = lambda line: line.startswith("filter replace dev s2-eth1")
        self.watch.tick(14.0)
        self.assertEqual(self.tc.verbs(), ["add", "replace", "del"])
        self.assertFalse(self.flow().watched)
        self.assertEqual(self.watch.counters.watch_refused, 1)

    def test_three_writes_refused_in_full_in_a_row_stop_the_watch_and_say_so_once(self):
        self.tc.refuse = lambda line: True
        for n in range(3):
            self.sample(10.0 + n, frame=ipv4_frame(sport=2000 + n))
        self.assertTrue(self.watch.stopped)
        self.assertEqual(len(self.said), 1)
        self.assertIn("low-rate flows are not followed on this machine", self.said[0])
        self.assertIn('Error: Unknown action "police".', self.said[0])
        self.assertEqual(len(self.said[0].splitlines()), 1)
        self.sample(20.0, frame=ipv4_frame(sport=3000))
        self.watch.tick(21.0)
        self.assertEqual(len(self.tc.batches), 3, "nothing more is tried")
        self.assertEqual(len(self.said), 1)

    def test_two_in_a_row_then_one_that_works_starts_the_count_again(self):
        self.tc.refuse = lambda line: True
        self.sample(10.0, frame=ipv4_frame(sport=2000))
        self.sample(10.1, frame=ipv4_frame(sport=2001))
        self.tc.refuse = None
        self.sample(10.2, frame=ipv4_frame(sport=2002))
        self.tc.refuse = lambda line: True
        self.sample(11.0, frame=ipv4_frame(sport=2003))
        self.sample(11.1, frame=ipv4_frame(sport=2004))
        self.assertFalse(self.watch.stopped)
        self.assertEqual(self.said, [])

    def test_tc_has_a_time_limit_and_one_that_ran_out_is_taken_back(self):
        self.tc.timeout = True
        self.sample(10.0)
        self.assertEqual(self.tc.kwargs[0]["timeout"], fw.TC_TIMEOUT_S)
        self.assertEqual(self.tc.verbs(), ["add", "del"])
        self.assertEqual(self.watch.counters.watch_refused, 1)
        self.assertEqual(self.watch.refusals_in_a_row, 1)


class BudgetTest(WatchFixture):

    def test_a_port_scan_costs_a_bounded_number_of_tc_runs_a_second(self):
        # 10000 one-packet flows, 500 a second for twenty seconds, ticking all the while: the
        # places fill, silent flows give theirs up, idle ones are removed, all inside the budget.
        per_second = {}
        for n in range(10000):
            now = 100.0 + n / 500.0
            before = self.watch.tc_runs
            self.sample(now, frame=ipv4_frame(sport=n % 65536, dport=n // 65536 + 1))
            self.watch.tick(now)
            per_second[int(now)] = per_second.get(int(now), 0) + self.watch.tc_runs - before
        self.assertLessEqual(max(per_second.values()), fw.WRITES_PER_S + 1)
        self.assertLessEqual(self.watch.counters.watch_added,
                             20 * (fw.WRITES_PER_S - fw.UPKEEP_WRITES))
        self.assertGreater(self.watch.counters.watch_removed, 0, "places were given up")
        self.assertGreater(self.watch.counters.watch_throttled + self.watch.counters.watch_full,
                           9000)
        self.assertLessEqual(len(self.watch.flows), 64 + fw.UNWATCHED_FACTOR * 64)

    def test_new_flows_leave_the_upkeep_share_of_each_second(self):
        for n in range(20):
            self.sample(10.0 + n * 0.01, frame=ipv4_frame(sport=n))
        self.assertEqual(self.watch.counters.watch_added, fw.WRITES_PER_S - fw.UPKEEP_WRITES)
        self.assertEqual(self.watch.counters.watch_throttled, 20 - (fw.WRITES_PER_S - fw.UPKEEP_WRITES))
        self.sample(11.0, frame=ipv4_frame(sport=99))
        self.assertEqual(self.watch.counters.watch_added, fw.WRITES_PER_S - fw.UPKEEP_WRITES + 1)

    def test_writes_refused_in_part_stay_within_the_budget_plus_one(self):
        self.tc.refuse = lambda line: "s3-eth3 egress" in line and line.startswith("filter add")
        for n in range(50):
            self.sample(10.0 + n * 0.01, frame=ipv4_frame(sport=n))
        self.assertLessEqual(len(self.tc.batches), fw.WRITES_PER_S + 1)


class IdleFabricTest(WatchFixture):

    def test_ticks_with_no_sample_run_nothing(self):
        for n in range(100):
            self.watch.tick(10.0 + n * 0.5)
        self.assertEqual(self.tc.batches, [])
        self.assertEqual(self.watch.counters.flows_watched, 0)
        self.assertFalse(self.watch.stopped)

    def test_the_tick_runs_about_once_a_second(self):
        self.sample(10.0)
        for t in (10.2, 10.4):
            self.watch.tick(t)
        self.assertEqual(self.watch.next_tick, 11.2)


class TheRateTest(WatchFixture):

    def test_a_change_of_route_inside_the_fabric_does_not_move_it(self):
        # About 100 packets a second, counted with the noise sampling has: 300 in three seconds
        # at the way in, 306 at the way out. In second 12 the route moves from s2 to a new link
        # into s3: the old link carries the first 60, the new one the other 40. The rate is the
        # mean of the way in and the way out, 101 -- neither the busiest point (102, biased up
        # by the noise) nor anything the two half-used links would pull down.
        self.sample(10.5, rate=1)
        flow = self.flow()
        for second, out in ((11, 100), (12, 106), (13, 100)):
            self.sample(second + 0.5, point=ENTRY, rate=100)
            self.sample(second + 0.5, point=EXIT, rate=out)
        self.sample(11.5, point=(2, 1, True), rate=100)
        self.sample(12.2, point=(2, 1, True), rate=60)
        self.sample(12.7, point=(3, 2, True), rate=40)
        self.sample(13.5, point=(3, 2, True), rate=100)
        self.assertEqual(self.watch.rate(flow, 14.0), 101)

    def test_the_first_partial_second_does_not_count(self):
        self.sample(10.7, rate=256)
        for second in (11, 12, 13):
            for i in range(50):
                self.sample(second + i / 50.0, rate=1)
        self.assertEqual(self.watch.rate(self.flow(), 14.0), 50)

    def test_a_second_with_no_sample_counts_as_zero(self):
        self.sample(10.5, rate=1)
        for t in (11.1, 11.2, 11.3, 13.1, 13.2, 13.3):
            self.sample(t, rate=1)
        self.assertEqual(self.watch.rate(self.flow(), 14.0), 2)

    def test_a_flow_never_seen_on_a_host_port_takes_its_busiest_point(self):
        self.sample(10.5, point=(2, 1, True), rate=1)
        for second in (11, 12, 13):
            self.sample(second + 0.5, point=(2, 1, True), rate=30)
            self.sample(second + 0.6, point=(3, 1, True), rate=10)
        self.assertEqual(self.watch.rate(self.flow(), 14.0), 30)

    def test_samples_at_different_rates_add_up_without_bias(self):
        # A flow under a rule of every=1 whose policer lets 40 packets a second through: those
        # are sampled 1 in 1, and four samples at a rate of 240 stand for the other 960.
        self.sample(10.5, rate=1)
        for second in (11, 12, 13):
            for i in range(40):
                self.sample(second + i / 40.0, rate=1)
            for i in range(4):
                self.sample(second + 0.1 + i / 4.0, rate=240)
        self.assertEqual(self.watch.rate(self.flow(), 14.0), 1000)


if __name__ == "__main__":
    unittest.main()
