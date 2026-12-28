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


class Clock:
    """The timer the watcher charges its tc runs to; only FakeTc moves it."""

    def __init__(self):
        self.t = 0.0

    def __call__(self):
        return self.t


KERNEL = "We have an error talking to the kernel"


class FakeTc:
    """`subprocess.run` for `tc -force -batch -`, with the kernel's side kept as state.

    Rules are kept per (interface, direction) and preference, by handle. Each line gets what the
    real tc answered in a private network (iproute2 6.1, Linux 7.0, see brief-fix1): a handle in
    use, the same match under another handle, a delete of something not there, an interface
    without clsact or gone. `refuse(line)` refuses a line outright (a kernel without packet
    policing); `timeout` makes the run time out before it changes anything; each run moves
    `clock` by `cost` seconds.
    """

    def __init__(self, refuse=None, error="Error: Unknown action \"police\".", clock=None,
                 cost=0.005, devices=None):
        self.batches = []
        self.kwargs = []
        self.refuse = refuse            # line -> bool
        self.error = error
        self.timeout = False
        self.clock = clock or Clock()
        self.cost = cost
        self.rules = {}                 # (dev, direction) -> {pref: {handle: match}}
        self.devices = set(devices) if devices is not None else None
        self.no_clsact = set()

    def _answer(self, line):
        words = line.split()
        verb, dev, direction = words[1], words[3], words[4]
        pref, handle = int(words[words.index("pref") + 1]), int(words[words.index("handle") + 1])
        if self.devices is not None and dev not in self.devices:
            return ['Cannot find device "%s"' % dev]
        if dev in self.no_clsact:
            return ["Error: Parent Qdisc doesn't exists.", KERNEL]
        if self.refuse and self.refuse(line):
            return [self.error, KERNEL]
        at = self.rules.setdefault((dev, direction), {})
        if verb == "del":
            if not at.get(pref):
                return ["Error: Cannot find specified filter chain.", KERNEL]
            if handle not in at[pref]:
                return ["Error: Specified filter handle not found.", KERNEL]
            del at[pref][handle]
            return None
        match = line[line.index(" flower ") + 8:line.index(" action ")]
        rules = at.setdefault(pref, {})
        if verb == "add" and handle in rules:
            return ["Error: Filter already exists.", KERNEL]
        if any(m == match for h, m in rules.items() if h != handle):
            return ["RTNETLINK answers: File exists", KERNEL]
        rules[handle] = match
        return None

    def __call__(self, argv, **kwargs):
        assert argv == ["tc", "-force", "-batch", "-"], argv
        self.kwargs.append(kwargs)
        lines = kwargs["input"].splitlines()
        self.batches.append(lines)
        if self.timeout:
            self.clock.t += kwargs.get("timeout") or 0
            raise subprocess.TimeoutExpired(argv, kwargs.get("timeout"))
        self.clock.t += self.cost
        out, failed = [], False
        for number, line in enumerate(lines, 1):
            said = self._answer(line)
            if said:
                failed = True
                out += said + ["Command failed -:%d" % number]
        return Completed(1 if failed else 0, "".join(x + "\n" for x in out))

    def verbs(self):
        return [batch[0].split()[1] for batch in self.batches]

    def handles(self, pref):
        """Every handle at `pref` on any interface."""
        return sorted({h for at in self.rules.values() for h in at.get(pref, {})})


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

    manifest = MANIFEST

    def setUp(self):
        self.clock = Clock()
        self.tc = FakeTc(clock=self.clock)
        self.said = []
        self.watch = fw.Watch.from_manifest(self.manifest, log=self.said.append, run=self.tc,
                                            clock=self.clock)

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

    def test_a_tagged_or_labelled_frame_cannot(self):
        self.assertIsNone(fw.watchable(with_vlan_tag(ipv4_frame())))
        self.assertIsNone(fw.watchable(with_labels(ipv4_frame(), [1000])))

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

    def test_a_tagged_or_labelled_sample_does_not_start_a_watch_and_a_plain_one_does(self):
        self.sample(10.0, frame=with_vlan_tag(ipv4_frame()))
        self.sample(10.1, frame=with_labels(ipv4_frame(), [1000]))
        self.assertEqual(self.tc.batches, [])
        self.assertEqual(fw.flow_of(with_vlan_tag(ipv4_frame())), UDP, "the same flow")
        self.sample(10.2)
        self.assertEqual(self.tc.verbs(), ["add"])
        self.sample(10.3, frame=with_vlan_tag(ipv4_frame()), rate=1)
        self.assertEqual(sum(self.flow().seen[10].values()), 256 + 1, "and it is counted")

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

    def test_a_large_flow_that_has_ended_gets_no_rule_back(self):
        self.watched_large_flow()
        self.feed(100, (15, 16))                    # nothing in second 17: it has ended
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
        self.assertIn("low-rate flows are not followed any more on this machine", self.said[0])
        self.assertIn('Error: Unknown action "police".', self.said[0])
        self.assertIn("the rules already placed stay until the network is taken down", self.said[0])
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

    def test_tc_has_a_time_limit_of_about_a_second(self):
        self.assertLessEqual(fw.TC_TIMEOUT_S, 1.0)
        self.tc.timeout = True
        self.sample(10.0)
        self.assertEqual(self.tc.kwargs[0]["timeout"], fw.TC_TIMEOUT_S)

    def test_a_run_that_ran_out_of_time_is_taken_back_and_its_handle_set_aside(self):
        self.tc.timeout = True
        self.sample(10.0)
        self.assertEqual(self.tc.verbs(), ["add", "del"])
        self.assertEqual(self.watch.counters.watch_refused, 1)
        self.assertEqual(self.watch.failures, [10.0, 10.0], "the add and its take-back")
        self.assertEqual(self.watch.set_aside, {1: (27, UDP)})
        self.assertNotIn(1, self.watch.free)

    def test_a_hung_tc_stops_the_watcher_after_three_runs(self):
        # The add and its take-back time out at 10.0 (2 s of debt, paid back by second 24); the
        # next new flow's add is the third failure within 60 s.
        self.tc.timeout = True
        self.sample(10.0)
        self.sample(11.0, frame=ipv4_frame(sport=2))
        self.assertEqual(len(self.tc.batches), 2, "the debt holds the next run back")
        self.sample(30.0, frame=ipv4_frame(sport=3))
        self.assertTrue(self.watch.stopped)
        self.assertEqual(len(self.tc.batches), 3)
        self.assertIn("tc did not finish within 1 s", self.said[0])
        self.assertIn("3 tc runs within 60 s did not fully work", self.said[0])
        self.sample(50.0, frame=ipv4_frame(sport=4))
        self.watch.tick(51.0)
        self.assertEqual(len(self.tc.batches), 3)

    def test_three_failures_far_apart_with_clean_deletes_between_never_stop_it(self):
        # One refused add every 70 s, each followed by idle deletes that find nothing left.
        for n in range(5):
            t = 10.0 + 70 * n
            self.tc.refuse = lambda line: True
            self.sample(t, frame=ipv4_frame(sport=100 + n))
            self.tc.refuse = None
            self.sample(t + 1, frame=ipv4_frame(sport=200 + n))      # works: OK
            self.tc.no_clsact = set()
            self.watch.tick(t + 30)                                 # its idle delete
        self.assertFalse(self.watch.stopped)
        self.assertEqual(self.watch.counters.watch_refused, 5)

    def test_three_failures_far_apart_without_an_ok_between_never_stop_it(self):
        self.tc.refuse = lambda line: True
        for n in range(4):
            self.sample(10.0 + 61 * n, frame=ipv4_frame(sport=100 + n))
        self.assertFalse(self.watch.stopped)
        self.assertEqual(len(self.watch.failures), 1)

    def test_a_replace_that_times_out_takes_the_rule_off_and_sets_the_handle_aside(self):
        self.sample(10.5)
        for t in (11.5, 12.5, 13.5):
            self.sample(t, rate=160)
        self.tc.timeout = True
        self.watch.tick(14.0)
        self.assertEqual(self.tc.verbs(), ["add", "replace", "del"])
        self.assertFalse(self.flow().watched)
        self.assertEqual(self.watch.set_aside, {1: (27, UDP)})

    def test_one_interface_that_always_refuses_stops_the_watcher_after_three_flows(self):
        # Every add is refused in part and taken back; without counting partial refusals this
        # would cost an add and a take-back for every new flow, for ever.
        self.tc.refuse = lambda line: line.startswith("filter add") and "s3-eth3 egress" in line
        for n in range(10):
            self.sample(10.0 + n * 0.01, frame=ipv4_frame(sport=n))
        self.assertTrue(self.watch.stopped)
        # the third add stops it; its take-back is not run (nothing is run once stopped)
        self.assertEqual(self.tc.verbs(), ["add", "del", "add", "del", "add"])
        self.assertEqual(len(self.said), 1)


class MoreBranchesTest(WatchFixture):

    def test_a_change_refused_in_full_keeps_the_old_rule(self):
        self.sample(10.5)
        for t in (11.5, 12.5, 13.5):
            self.sample(t, rate=160)
        self.tc.refuse = lambda line: line.startswith("filter replace")
        self.watch.tick(14.0)
        self.assertEqual(self.tc.verbs(), ["add", "replace"])
        self.assertTrue(self.flow().watched)
        self.assertEqual(self.flow().every, 1)
        self.assertEqual(self.watch.counters.watch_refused, 1)

    def test_no_tc_at_all_stops_the_watcher_after_three_tries(self):
        def missing(argv, **kwargs):
            raise FileNotFoundError(2, "No such file or directory", "tc")
        self.watch.run = missing
        for n in range(4):
            self.sample(10.0 + n, frame=ipv4_frame(sport=n))
        self.assertTrue(self.watch.stopped)
        self.assertEqual(self.watch.tc_runs, 3)
        self.assertIn("No such file or directory", self.said[0])

    def test_flows_without_a_rule_are_remembered_up_to_four_times_the_places(self):
        for n in range(4 * 64 + 10):
            k = fw.FlowKey(17, 1, 2, n, 9)
            flow = self.watch.flows[k] = fw._Flow(k, 10.0 + n * 0.001)
        self.watch.tick(11.0)
        self.assertEqual(len(self.watch.flows), 4 * 64)
        self.assertNotIn(fw.FlowKey(17, 1, 2, 0, 9), self.watch.flows, "the longest silent go")


class TheHandleIsReusedOnlyWhenNothingIsLeftTest(WatchFixture):
    """A handle goes back to the free list only after a delete that left nothing behind."""

    manifest = dict(MANIFEST, flow_watch=2)

    def watch_udp_then_let_it_go_idle(self, delete_times_out):
        """UDP gets handle 1 at 10.0; at 25.0 it is idle and its delete runs. A run that timed out
        costs 1 s, which the budget pays back by second 32: the tests go on from 33."""
        self.sample(10.0)
        self.tc.timeout = delete_times_out
        self.watch.tick(25.0)
        self.tc.timeout = False

    def test_a_clean_delete_frees_the_handle_for_the_same_preference(self):
        self.watch_udp_then_let_it_go_idle(delete_times_out=False)
        self.assertEqual(self.watch.set_aside, {})
        self.sample(26.0, frame=ipv4_frame(sport=7))
        self.assertTrue(self.watch.flows[fw.watchable(ipv4_frame(sport=7))].slot in (1, 2))
        self.assertEqual(self.watch.counters.watch_refused, 0)

    def test_a_delete_that_timed_out_keeps_the_handle_from_the_other_preference(self):
        self.watch_udp_then_let_it_go_idle(delete_times_out=True)
        self.assertEqual(self.watch.set_aside, {1: (27, UDP)})
        self.assertEqual(self.tc.handles(27), [1], "the stale rule is still in tc")
        ping = ipv4_frame(protocol=1, sport=0x0800, dport=0)
        self.sample(33.0, frame=ping)
        self.assertEqual(self.watch.flows[fw.watchable(ping)].slot, 2)
        self.assertEqual(self.tc.handles(28), [2])

    def test_the_old_flow_coming_back_takes_its_own_handle_back_with_replace(self):
        # The review's trace: without this the flow took handle 2, tc answered `File exists` on
        # every line (its old rule was still under handle 1), and three of those stopped it.
        self.watch_udp_then_let_it_go_idle(delete_times_out=True)
        ping = ipv4_frame(protocol=1, sport=0x0800, dport=0)
        self.sample(33.0, frame=ping)                       # takes handle 2
        self.sample(33.1)                                   # the UDP flow again
        self.assertEqual(self.tc.verbs()[-1], "replace")
        self.assertEqual(self.watch.flows[UDP].slot, 1)
        self.assertEqual(self.watch.set_aside, {})
        self.assertEqual(self.tc.handles(27), [1])
        self.assertEqual(self.watch.counters.watch_full, 0, "it needed no free place")
        self.assertEqual(self.watch.counters.watch_refused, 1, "only the delete that timed out")

    def test_with_every_place_free_it_still_takes_its_own_handle(self):
        self.manifest = MANIFEST
        self.setUp()
        self.watch_udp_then_let_it_go_idle(delete_times_out=True)
        self.sample(33.0)
        self.sample(33.1)
        self.assertEqual(self.tc.verbs()[-1], "replace")
        self.assertEqual(self.watch.flows[UDP].slot, 1)
        self.assertNotIn("add", self.tc.verbs()[2:])

    def test_a_replace_on_its_own_handle_that_fails_leaves_it_set_aside(self):
        self.watch_udp_then_let_it_go_idle(delete_times_out=True)
        self.tc.refuse = lambda line: line.startswith("filter replace dev s2-eth1")
        self.sample(33.0)
        self.assertEqual(self.tc.verbs()[-1], "replace")
        self.assertNotIn(UDP, self.watch.flows)
        self.assertEqual(self.watch.set_aside, {1: (27, UDP)})

    def test_a_victim_whose_delete_left_something_keeps_its_handle_and_turns_the_new_flow_away(self):
        self.sample(10.0)                                   # handle 1
        self.sample(10.1, frame=ipv4_frame(sport=8))        # handle 2
        self.tc.timeout = True
        self.sample(14.0, frame=ipv4_frame(sport=9))        # takes the place of the UDP flow
        self.assertEqual(self.watch.set_aside, {1: (27, UDP)})
        self.assertNotIn(fw.watchable(ipv4_frame(sport=9)), self.watch.flows)
        self.assertEqual(self.watch.counters.watch_full, 1)

    def test_a_delete_refused_for_a_real_reason_is_set_aside_and_tried_again(self):
        self.sample(10.0)
        self.tc.refuse = lambda line: line.startswith("filter del dev s2-eth1")
        self.watch.tick(25.0)
        self.assertEqual(self.watch.set_aside, {1: (27, UDP)})
        self.assertEqual(self.watch.counters.watch_refused, 1)
        self.watch.tick(26.0)
        self.assertEqual(self.watch.set_aside, {1: (27, UDP)}, "still refused, still set aside")
        self.tc.refuse = None
        self.watch.tick(27.0)
        self.assertEqual(self.watch.set_aside, {})
        self.assertIn(1, self.watch.free)

    def test_a_take_back_where_the_rule_never_was_is_clean(self):
        self.tc.refuse = lambda line: line.startswith("filter add") and "s1-eth1 " in line
        self.sample(10.0)
        self.assertEqual(self.tc.verbs(), ["add", "del"])
        self.assertEqual(self.watch.set_aside, {})
        self.assertIn(1, self.watch.free)
        self.assertEqual(self.tc.handles(27), [])

    def test_set_aside_handles_shrink_the_places(self):
        self.watch_udp_then_let_it_go_idle(delete_times_out=True)
        self.sample(33.0, frame=ipv4_frame(sport=8))        # handle 2
        self.sample(33.1, frame=ipv4_frame(sport=9))
        self.assertEqual(self.watch.counters.watch_full, 1)
        self.assertEqual(self.watch.watched_count(), 1)

    def test_the_retry_waits_for_the_budget(self):
        self.watch_udp_then_let_it_go_idle(delete_times_out=True)
        runs = len(self.tc.batches)
        self.watch.tick(26.5)
        self.assertEqual(len(self.tc.batches), runs, "the timed-out run is not paid back yet")
        self.assertEqual(self.watch.set_aside, {1: (27, UDP)})
        self.watch.tick(32.0)
        self.assertEqual(self.watch.set_aside, {})


class TheRealTcLinesClassifyTest(unittest.TestCase):
    """What the real tc printed (brief-fix1's table), read line by line."""

    def test_each_failed_line_gets_the_text_printed_before_it(self):
        out = ("Error: Parent Qdisc doesn't exists.\n" + KERNEL + "\nCommand failed -:2\n"
               'Cannot find device "zz"\nCommand failed -:4\n')
        self.assertEqual(fw.failed_lines(out, 4), {
            2: "Error: Parent Qdisc doesn't exists. " + KERNEL,
            4: 'Cannot find device "zz"'})

    def test_a_delete_that_found_nothing_is_clean(self):
        for said in ("Error: Filter with specified priority/protocol not found.",
                     "Error: Specified filter handle not found.",
                     "Error: Cannot find specified filter chain.",
                     "Error: Parent Qdisc doesn't exists.", 'Cannot find device "zz"'):
            out = said + "\n" + KERNEL + "\nCommand failed -:1\n"
            self.assertEqual(fw.classify(1, out, ["a", "b"], deleting=True)[0], fw.CLEAN, said)
            self.assertEqual(fw.classify(1, out, ["a", "b"])[0], fw.PARTIAL, said)

    def test_a_delete_refused_for_another_reason_is_not_clean(self):
        out = ("Error: Specified filter handle not found.\n" + KERNEL + "\nCommand failed -:1\n"
               "Error: Operation not permitted.\n" + KERNEL + "\nCommand failed -:2\n")
        self.assertEqual(fw.classify(1, out, ["a", "b"], deleting=True)[0], fw.REFUSED)
        self.assertEqual(fw.classify(1, "", ["a"], deleting=True)[0], fw.UNSURE)


class BudgetTest(WatchFixture):

    def test_a_port_scan_costs_a_bounded_amount_of_tc_time_a_second(self):
        # 10000 one-packet flows, 500 a second for twenty seconds, ticking all the while: the
        # places fill, silent flows give theirs up, idle ones are removed, all inside the budget.
        per_second = {}
        for n in range(10000):
            now = 100.0 + n / 500.0
            before = self.clock.t
            self.sample(now, frame=ipv4_frame(sport=n % 65536, dport=n // 65536 + 1))
            self.watch.tick(now)
            per_second[int(now)] = per_second.get(int(now), 0) + self.clock.t - before
        self.assertLessEqual(max(per_second.values()), fw.BUDGET_S + self.tc.cost + 1e-9)
        self.assertGreater(self.watch.counters.watch_removed, 0, "places were given up")
        self.assertGreater(self.watch.counters.watch_throttled + self.watch.counters.watch_full,
                           9000)
        self.assertLessEqual(len(self.watch.flows), 64 + fw.UNWATCHED_FACTOR * 64)

    def test_a_fast_tc_follows_many_new_flows_at_once(self):
        # 48 pings starting together, 3 ms a run: all within the first second's budget for new
        # flows -- 34 runs fit under 100 ms -- and the rest in the next.
        self.tc.cost = 0.003
        for n in range(48):
            self.sample(10.0 + n * 0.001, frame=ipv4_frame(protocol=1, sport=0x0800, dport=0,
                                                         src="10.0.1.%d" % n))
        self.assertEqual(self.watch.counters.watch_added, 34)
        for n in range(48):
            self.sample(11.0 + n * 0.001, frame=ipv4_frame(protocol=1, sport=0x0800, dport=0,
                                                         src="10.0.1.%d" % n))
        self.assertEqual(self.watch.counters.watch_added, 48)

    def test_new_flows_leave_the_rest_of_the_second_for_upkeep(self):
        for n in range(30):
            self.sample(10.0 + n * 0.01, frame=ipv4_frame(sport=n))
        self.assertEqual(self.watch.counters.watch_added, 20)
        self.assertEqual(self.watch.counters.watch_throttled, 10)
        self.assertLess(self.watch.spent, fw.BUDGET_S, "removals and changes still have time")

    def test_a_slow_tc_holds_itself_back(self):
        # A run of 0.4 s is paid back in three seconds.
        self.tc.cost = 0.4
        for n in range(10):
            self.sample(10.0 + n * 0.01, frame=ipv4_frame(sport=n))
        self.assertEqual(len(self.tc.batches), 1)
        self.sample(11.0, frame=ipv4_frame(sport=97))
        self.sample(12.0, frame=ipv4_frame(sport=98))
        self.assertEqual(len(self.tc.batches), 1)
        self.sample(13.0, frame=ipv4_frame(sport=99))
        self.assertEqual(len(self.tc.batches), 2)

    def test_a_slow_but_working_tc_takes_no_more_than_its_share_over_a_minute(self):
        # 0.9 s a run, new flows all the time: about BUDGET_S of each second, not 90 %.
        self.tc.cost = 0.9
        for n in range(600):
            now = 10.0 + n * 0.1
            self.sample(now, frame=ipv4_frame(sport=n))
            self.watch.tick(now)
        self.assertLessEqual(self.clock.t / 60.0, fw.BUDGET_S + 0.9 / 60.0)
        self.assertGreaterEqual(len(self.tc.batches), 9)

    def test_upkeep_gets_its_turn_while_new_flows_keep_coming(self):
        # A large flow's removal (upkeep) waits behind nothing: when the debt is paid it comes
        # below the upkeep limit a second before new flows may run again.
        self.sample(10.5)
        for t in (11.5, 12.5, 13.5):
            self.sample(t, rate=5000)
        self.tc.cost = 0.3
        for n in range(200):
            now = 13.6 + n * 0.02
            self.sample(now, frame=ipv4_frame(sport=n))
            self.watch.tick(now)
        self.assertFalse(self.flow().watched, "the large flow lost its rule")
        self.assertIn("del", self.tc.verbs())

    def test_take_backs_are_charged_too(self):
        self.tc.refuse = lambda line: line.startswith("filter add") and "s1-eth1 " in line
        self.sample(10.0)
        self.assertAlmostEqual(self.watch.spent, 2 * self.tc.cost)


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


# =============================================================================================
# the state machine, walked at random against a tc that fails at random
# =============================================================================================

class ModelTc(FakeTc):
    """FakeTc that, while `faulty`, at random refuses some lines, refuses all, does part of the
    work and then runs out of time, does all of it and then runs out of time, or is slow. Every
    `File exists` / `Filter already exists` it answers on its own is recorded: those mean a key
    or a handle was written twice (I4)."""

    DUPLICATE = ("RTNETLINK answers: File exists", "Error: Filter already exists.")

    def __init__(self, rng, clock):
        super().__init__(clock=clock)
        self.rng = rng
        self.faulty = True
        self.duplicates = []

    def __call__(self, argv, **kwargs):
        lines = kwargs["input"].splitlines()
        self.batches.append(lines)
        rng, mode = self.rng, "ok"
        if self.faulty:
            r = rng.random()
            mode = ("some" if r < 0.06 else "all" if r < 0.09 else "part-late" if r < 0.13
                    else "all-late" if r < 0.16 else "slow" if r < 0.21 else "ok")
        done = rng.randrange(len(lines)) if mode == "part-late" else len(lines)
        out, failed = [], False
        for number, line in enumerate(lines[:done], 1):
            if mode == "all" or (mode == "some" and rng.random() < 0.3):
                said = ["Error: Operation not permitted.", KERNEL]
            else:
                said = self._answer(line)
                if said and said[0] in self.DUPLICATE:
                    self.duplicates.append(line)
            if said:
                failed = True
                out += said + ["Command failed -:%d" % number]
        if mode in ("part-late", "all-late"):
            self.clock.t += kwargs["timeout"]
            raise subprocess.TimeoutExpired(argv, kwargs["timeout"])
        self.clock.t += 0.4 if mode == "slow" else 0.002 + rng.random() * 0.004
        return Completed(1 if failed else 0, "".join(x + "\n" for x in out))


def aside_pref(value):
    return value[0] if isinstance(value, tuple) else value


def check_invariants(watch, tc, started, now):
    """I1-I4 and I6 of flow_watch's docstring, against the watcher and the fake tc's rules."""
    everything = set(range(1, watch.capacity + 1))
    free, aside = list(watch.free), set(watch.set_aside)
    held = {f.slot: f for f in watch.flows.values() if f.watched}
    assert len(free) == len(set(free)), "I1: a handle twice on the free list"
    assert not (set(free) & aside) and not (set(free) & set(held)) and not (aside & set(held)), \
        "I1: a handle in two places"
    assert set(free) | aside | set(held) == everything, "I1: a handle lost"
    handles_of = {}
    for at in tc.rules.values():
        for pref, rules in at.items():
            for handle, match in rules.items():
                handles_of.setdefault(match, set()).add((pref, handle))
                owner = held.get(handle)
                if owner is not None and owner.pref == pref:
                    assert fw._match(owner.key) == match, "I3: a held handle carries another key"
                    continue
                assert handle in watch.set_aside and aside_pref(watch.set_aside[handle]) == pref, \
                    "I3: a rule under a handle neither held nor set aside (%d, %d)" % (pref, handle)
    for match, where in handles_of.items():
        assert len(where) <= 1, "I2: one key under handles %s" % sorted(where)
    assert not tc.duplicates, "I4: tc answered %r" % tc.duplicates[0]
    assert tc.clock.t <= fw.BUDGET_S * (int(now) - int(started) + 1) + 2 * fw.TC_TIMEOUT_S + 0.5, \
        "I6: %.2f s of tc in %.0f s" % (tc.clock.t, now - started)


class TheStateMachineHoldsItsInvariantsTest(unittest.TestCase):
    """Random walks over fixed seeds: flows of random rates start, stop, come back, grow and
    shrink; tc fails at random; the invariants are checked after every step, and once tc works
    again every handle set aside must come back within a bounded number of ticks (I5)."""

    STEPS, RECOVERY_TICKS = 200, 40

    def walk(self, seed, capacity):
        import random
        rng = random.Random(seed)
        clock = Clock()
        tc = ModelTc(rng, clock)
        watch = fw.Watch.from_manifest(dict(MANIFEST, flow_watch=capacity), run=tc, clock=clock)
        frames = [ipv4_frame(sport=1000 + i) for i in range(6)]
        frames += [ipv4_frame(protocol=1, sport=0x0800, dport=0),
                   ipv4_frame(protocol=6, sport=40000, dport=5201)]
        weight = {i: rng.choice((1, 4, 64, 256, 2000)) for i in range(len(frames))}
        sending = set(range(len(frames)))
        points = (ENTRY, EXIT, (2, 1, True), (3, 1, True))
        started = now = 10.0
        for step in range(self.STEPS):
            now += rng.choice((0.05, 0.2, 0.5, 1.0, 1.0, 3.0, 16.0))
            r = rng.random()
            if r < 0.05:
                sending ^= {rng.randrange(len(frames))}
            elif r < 0.10:
                weight[rng.randrange(len(frames))] = rng.choice((1, 4, 64, 256, 2000))
            elif r < 0.75 and sending:
                i = rng.choice(sorted(sending))
                for _ in range(rng.randrange(1, 4)):
                    watch.on_sample(frames[i], *rng.choice(points), weight[i], now)
            else:
                watch.tick(now)
            check_invariants(watch, tc, started, now)
        tc.faulty = False
        for k in range(self.RECOVERY_TICKS):
            now += 1.0
            watch.tick(now)
            check_invariants(watch, tc, started, now)
        if not watch.stopped:
            assert not watch.set_aside, "I5: set aside after %d ticks: %s" % (
                self.RECOVERY_TICKS, watch.set_aside)
            assert len(watch.free) == watch.capacity, "I5: places not all back"
        return watch

    def run_walks(self, capacity, keep_going, walks):
        from unittest import mock
        stopped = 0
        with mock.patch.object(fw, "REFUSALS_TO_STOP", 10 ** 6 if keep_going else fw.REFUSALS_TO_STOP):
            for seed in range(walks):
                try:
                    stopped += self.walk(seed, capacity).stopped
                except AssertionError as exc:
                    self.fail("seed %d (capacity %d, keep_going %s): %s"
                              % (seed, capacity, keep_going, exc))
        return stopped

    def test_with_few_places_and_tc_never_given_up(self):
        self.run_walks(capacity=3, keep_going=True, walks=200)

    def test_with_many_places_and_tc_never_given_up(self):
        self.run_walks(capacity=64, keep_going=True, walks=100)

    def test_with_the_real_stop_rule(self):
        self.run_walks(capacity=3, keep_going=False, walks=200)


# =============================================================================================
# the real tc, in a private network of this test's own
# =============================================================================================

#: Runs inside `unshare -Urn`: a user and network namespace of its own, with root only there, two
#: dummy interfaces and their clsact qdiscs; nothing outside it is touched, and it goes when the
#: process ends. Prints what `tc filter show` read back after each step, as JSON.
INSIDE = r"""
import json, socket, subprocess, sys
sys.path.insert(0, sys.argv[1])
import flow_watch as fw

def sh(*argv):
    return subprocess.run(argv, capture_output=True, text=True).stdout

def frame(protocol, a, b, src="10.0.0.2", dst="10.0.0.4"):
    l4 = bytes([a, b, 0, 0]) if protocol == 1 else a.to_bytes(2, "big") + b.to_bytes(2, "big")
    return (b"\x02" * 6 + b"\x01" * 6 + b"\x08\x00" + bytes([0x45, 0, 0, 28, 0, 1, 0, 0, 64,
            protocol, 0, 0]) + socket.inet_aton(src) + socket.inet_aton(dst) + l4 + b"\x00" * 4)

def show():
    return {dev + " " + d: sh("tc", "filter", "show", "dev", dev, d)
            for dev, d in (("d0", "ingress"), ("d0", "egress"), ("d1", "ingress"))}

for dev in ("d0", "d1"):
    sh("ip", "link", "add", dev, "type", "dummy")
    sh("tc", "qdisc", "add", "dev", dev, "clsact")
said = []
watch = fw.Watch([("d0", "ingress"), ("d0", "egress"), ("d1", "ingress")], {(1, 1)}, 27, 128,
                 256, 4, log=said.append)
out = {}
udp, tcp, icmp = frame(17, 47339, 5002), frame(6, 40000, 5201), frame(1, 8, 0)
watch.on_sample(udp, 1, 1, True, 256, 10.0)
watch.on_sample(tcp, 1, 1, True, 256, 11.0)
watch.on_sample(icmp, 1, 1, True, 256, 12.0)
out["added"] = show()
for t in (12.5, 13.5, 14.5):
    watch.on_sample(udp, 1, 1, True, 160, t)
watch.tick(15.0)
out["changed"] = show()
watch.next_tick = None
watch.on_sample(tcp, 1, 1, True, 1, 25.0)
watch.on_sample(icmp, 1, 1, True, 1, 25.0)
watch.tick(30.0)                     # the UDP flow is idle: removed
out["udp_removed"] = show()
watch.next_tick = None
watch.tick(45.0)                     # all idle
out["all_removed"] = show()
sh("tc", "qdisc", "del", "dev", "d1", "clsact")
watch.on_sample(frame(17, 1111, 2222), 1, 1, True, 256, 46.0)
out["taken_back"] = show()
c = watch.counters
out["counters"] = [c.watch_added, c.watch_changed, c.watch_removed, c.watch_refused]
out["set_aside"], out["free"] = watch.set_aside, sorted(watch.free)
out["stopped"], out["said"] = watch.stopped, said
print(json.dumps(out))
"""

_PROBE = ("ip link add d0 type dummy && tc qdisc add dev d0 clsact && tc filter add dev d0 "
          "ingress protocol ip pref 27 handle 1 flower ip_proto udp action police pkts_rate 40 "
          "pkts_burst 20 conform-exceed continue/pipe action sample rate 1 group 27 trunc 128")


class TheRealTcInAPrivateNetworkTest(unittest.TestCase):
    """Add, change, remove and take-back of a UDP, a TCP and an ICMP rule with the real `tc`,
    read back with `tc filter show`. Skipped, with the reason, where this machine does not let an
    ordinary user make a private network (`unshare -Urn`) or its kernel lacks flower, police or
    sample."""

    result = None

    @classmethod
    def setUpClass(cls):
        import shutil
        for tool in ("unshare", "tc", "ip"):
            if shutil.which(tool) is None:
                raise unittest.SkipTest("no %s on PATH: the private-network check cannot run" % tool)
        probe = subprocess.run(["unshare", "-Urn", "sh", "-c", _PROBE], capture_output=True,
                               text=True, timeout=60)
        if probe.returncode != 0:
            raise unittest.SkipTest("this machine refuses a private network with a flow rule "
                                    "(`unshare -Urn`, flower, police, sample): %s"
                                    % (probe.stderr.strip().splitlines() or ["rc %d"
                                                                             % probe.returncode])[0])
        run = subprocess.run(["unshare", "-Urn", sys.executable, "-c", INSIDE,
                              os.path.join(PROXY_DIR, "mininet")],
                             capture_output=True, text=True, timeout=120,
                             env=dict(os.environ, PYTHONDONTWRITEBYTECODE="1"))
        if run.returncode != 0:
            raise AssertionError("the run in the private network failed: " + run.stderr[-2000:])
        import json
        cls.result = json.loads(run.stdout)

    def test_the_three_rules_are_in_tc_on_every_sampled_direction(self):
        added = self.result["added"]
        for where in ("d0 ingress", "d0 egress", "d1 ingress"):
            for word in ("ip_proto udp", "ip_proto tcp", "ip_proto icmp"):
                self.assertIn(word, added[where], where)
        shown = added["d0 ingress"]
        self.assertIn("handle 0x1", shown)
        self.assertIn("dst_port 5002", shown)
        self.assertIn("ip_proto tcp", shown)
        self.assertIn("dst_port 5201", shown)
        self.assertIn("pref 28", shown)
        self.assertIn("icmp_type 8", shown)
        self.assertIn("pkts_rate 40 pkts_burst 20 action continue/pipe", shown)
        self.assertIn("sample rate 1/1 group 27 trunc_size 128", shown)

    def test_the_change_is_in_tc(self):
        for where, shown in self.result["changed"].items():
            self.assertIn("pkts_rate 640 pkts_burst 320 action continue/pipe", shown, where)
            self.assertIn("sample rate 1/16 group 27", shown, where)

    def test_the_removals_leave_nothing(self):
        for where, shown in self.result["udp_removed"].items():
            self.assertNotIn("ip_proto udp", shown, where)
            self.assertIn("ip_proto tcp", shown, where)
        for shown in self.result["all_removed"].values():
            self.assertNotIn("handle", shown)

    def test_a_take_back_after_a_partial_add_leaves_nothing_and_frees_the_handle(self):
        for where in ("d0 ingress", "d0 egress"):
            self.assertNotIn("handle", self.result["taken_back"][where], where)
        self.assertEqual(self.result["set_aside"], {})
        self.assertEqual(self.result["free"], [1, 2, 3, 4])
        self.assertEqual(self.result["counters"], [3, 1, 3, 1])
        self.assertFalse(self.result["stopped"])
        self.assertEqual(self.result["said"], [])


if __name__ == "__main__":
    unittest.main()
