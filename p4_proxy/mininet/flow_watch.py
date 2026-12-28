#!/usr/bin/env python3
"""Follow a low-rate flow after its first sample: one `tc` rule for exactly that flow.

[Co-developed with claude code -- Adam]

Link telemetry samples one packet in 256 on every switch-side interface. A flow of 50 packets a
second then has a sample on every link of its route in the same second about once in seventeen
minutes, so the kernel's observed path (the chain of links a flow was sampled on within one
second) almost never forms for it, and the flow drops out of the default flow list whenever
three seconds pass without a sample. This module fixes that for the flows it can name: once one
packet of a flow has been sampled, a rule for exactly that flow -- protocol, both addresses, both
ports (ICMP: type and code) -- goes on every sampled interface, in front of the 1-in-256 rule,
and samples that flow's packets into the same psample group at its own rate. The samples travel
the existing way (emitter -> sFlow -> kernel); the kernel scales each sample by the rate it
carries, so the traffic figures stay unbiased.

WHAT THIS MODULE IS. The decisions, and the `tc` lines they lead to. It runs nothing by itself:
`tc` goes through the `run` callable it is handed (default `subprocess.run`) and the time arrives
as an argument, so every rule below is tested offline with a fake `tc` and a hand-driven clock.

THE RULES (each a named constant below):
  * A flow gets about TARGET samples a second from each link whatever its rate: its rule samples
    1 in `every`, the largest power of two with every * TARGET <= packets/s (1 under 2 * TARGET).
    `every` is changed when the rate has moved by a factor of two (`needs_change`).
  * A policer in front of the sample action lets at most GUARD * TARGET * every packets a second
    into the flow's sampler; the excess falls through to the 1-in-256 rule. Each packet is offered
    to exactly one of the two samplers, so a flow that grows suddenly cannot flood the emitter and
    the estimate stays unbiased.
  * Large: from LARGE_SAMPLES samples a second at the base rate (5 x 256 = 1280 packets/s) the
    flow needs no help and its rule is removed; under SMALL_SAMPLES (2 x 256 = 512) the rule
    comes back. Both from the mean of WINDOW_S whole seconds spent in the current state.
  * IDLE_S without a sample: the rule is removed and the flow forgotten (the kernel's own
    FLOW_IDLE_TIMEOUT).
  * At most `capacity` flows (link_telemetry.LINK_FLOW_WATCH). When every place is taken, a new
    flow takes the place of the flow silent longest, if that one has been silent GIVE_WAY_S or
    more; otherwise it is turned away and counted (`watch_full`).
  * `tc` gets BUDGET_S of wall time in each whole second, every run charged with the time it
    took: a run starts only while some is left, and a run for a new flow only while less than
    NEW_FLOW_BUDGET_S has been spent (the rest is kept for removals and changes, which wait for
    the next second otherwise). A write `tc` refuses in part is taken back at once, charged too.
    So a fast `tc` follows many new flows at once, a slow one holds itself back, and a port scan
    of thousands of one-packet flows costs about BUDGET_S a second plus one run and its take-back.
  * A (preference, handle) is given to another flow only after a delete of it left nothing behind:
    every line worked or found nothing to delete (NOTHING_THERE). Until then it is set aside and
    the delete is tried again from `tick`; while handles are set aside there are fewer places.
  * Any run that did not fully work -- refused in whole or in part, out of time, take-backs
    included -- counts towards REFUSALS_TO_STOP in a row; a run that fully worked starts the count
    again, a delete that found nothing left changes nothing. At the limit the watcher says once
    that it stops (a kernel without packet policing, a hung `tc`, an interface that refuses every
    rule) and runs nothing more. Rules already placed stay until the network is taken down.

🔴 EVERY VALUE THAT REACHES `tc` IS THIS MODULE'S OWN FORMATTING OF AN INTEGER. This runs as root
and its rules are built from packet contents. Addresses, ports, ICMP type and code are read with
`struct` into ints and written back with `%d`; the protocol word comes from a three-entry table;
group, trunc and rate are ints out of the root-owned manifest, range-checked; interface names come
from that manifest too and must match IFNAME (letters, digits, `_`, `.`, `-`, at most 15). Nothing
from a packet is ever copied into a command line as text.

NOTHING IS CLEANED UP ON EXIT. The rules live on the clsact qdiscs that link telemetry's teardown
deletes (`link_telemetry.shut_down` stops this process first, then removes every qdisc the
manifest lists; `p4_testbed_topo.reset_for_bring_up` calls the same), and deleting a qdisc
deletes its filters.
"""
from __future__ import annotations

import re
import struct
import subprocess
import time
from typing import NamedTuple, Optional

#: Samples a second wanted from each link of a watched flow.
TARGET = 10
#: The policer lets at most GUARD * TARGET * every packets a second into a flow's sampler.
GUARD = 4
#: From this many samples a second at the base rate a flow is large and loses its rule ...
LARGE_SAMPLES = 5
#: ... and under this many it gets one again.
SMALL_SAMPLES = 2
#: Whole seconds a decision is made over, all spent in the flow's current state.
WINDOW_S = 3
#: Without a sample for this long a flow is forgotten. The kernel's FLOW_IDLE_TIMEOUT.
IDLE_S = 15.0
#: A watched flow silent this long gives its place to a new flow when every place is taken.
GIVE_WAY_S = 3.0
#: Wall time `tc` may use in one whole second, all runs together ...
BUDGET_S = 0.150
#: ... of which a run for a new flow may start only while less than this has been spent.
NEW_FLOW_BUDGET_S = 0.100
#: Flows remembered without a rule (large ones), at most this many times `capacity`.
UNWATCHED_FACTOR = 4
#: `tc` gets this long per run.
TC_TIMEOUT_S = 1.0
#: Runs that did not fully work, in a row, before nothing more is tried.
REFUSALS_TO_STOP = 3
#: What `tc` says when a delete found nothing to delete (iproute2 6.1, Linux 7.0): the rule, its
#: preference or the interface's clsact qdisc is not there, or the interface itself is gone.
NOTHING_THERE = ("Filter with specified priority/protocol not found",
                 "Specified filter handle not found",
                 "Cannot find specified filter chain",
                 "Parent Qdisc doesn't exists",
                 'Cannot find device "')

#: One mask per flower preference, so ports and ICMP type/code each have their own. Both must
#: be consulted before link telemetry's 1-in-256 rule, which is added without a preference and
#: so gets BASE_RULE_PREF, the number the kernel gives the first filter added that way.
PREF_PORTS = 27
PREF_ICMP = 28
BASE_RULE_PREF = 49152

PROTO_ICMP, PROTO_TCP, PROTO_UDP = 1, 6, 17
_PROTO_WORD = {PROTO_ICMP: "icmp", PROTO_TCP: "tcp", PROTO_UDP: "udp"}

#: What an interface name from the manifest must look like before it is put on a command line.
IFNAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,14}")

_ETH_IPV4, _ETH_IPV6, _ETH_VLAN = 0x0800, 0x86DD, 0x8100
_ETH_MPLS = (0x8847, 0x8848)
_MAX_MPLS_LABELS = 8


class FlowKey(NamedTuple):
    """The kernel's IPv4 flow key: protocol, addresses as 32-bit ints, ports (ICMP type, code)."""

    protocol: int
    src: int
    dst: int
    a: int
    b: int


def dotted(address: int) -> str:
    """`a.b.c.d` of a 32-bit int, written digit by digit."""
    address = _int_in(address, 0, 0xFFFFFFFF)
    return "%d.%d.%d.%d" % ((address >> 24) & 255, (address >> 16) & 255,
                            (address >> 8) & 255, address & 255)


def _int_in(value, low, high):
    """`value` if it is an int (not a bool) in [low, high]; ValueError otherwise."""
    if isinstance(value, bool) or not isinstance(value, int) or not low <= value <= high:
        raise ValueError("%r is not an integer in [%d, %d]" % (value, low, high))
    return value


# ---------------------------------------------------------------------------------------------
# naming the flow of a sampled frame: identifyFrame (include/common_types/SFlowType.hpp), then
# the collector's isClassifiableIpv4 (FlowLinkUsageCollector.cpp)
# ---------------------------------------------------------------------------------------------

def _fits(offset, need, length):
    return offset <= length and need <= length - offset


def _ip_behind_labels(frame, offset):
    """(ethertype, offset of the IP header) behind an MPLS label stack, or None.

    identifyFrame's ipBehindMplsStack: at most eight entries, every read checked, a bottom of
    stack required; then twenty bytes, and IPv4 only with a header length of at least five words
    and a total length at least that, IPv6 only with its forty bytes.
    """
    length = len(frame)
    at, bottom = offset, False
    for _entry in range(_MAX_MPLS_LABELS):
        if not _fits(at, 4, length):
            return None
        bottom = bool(frame[at + 2] & 0x01)
        at += 4
        if bottom:
            break
    if not bottom or not _fits(at, 20, length):
        return None
    version = frame[at] >> 4
    if version == 4:
        header = (frame[at] & 0x0F) * 4
        if header < 20 or struct.unpack_from("!H", frame, at + 2)[0] < header:
            return None
        return _ETH_IPV4, at
    if version == 6 and _fits(at, 40, length):
        return _ETH_IPV6, at
    return None


class _Parsed(NamedTuple):
    key: FlowKey
    ends_captured: bool
    raw_code: int
    more_fragments: bool
    encapsulated: bool


def _parse(frame) -> Optional[_Parsed]:
    frame = bytes(frame or b"")
    length = len(frame)
    if length < 14:
        return None
    ethertype = struct.unpack_from("!H", frame, 12)[0]
    offset = 14
    encapsulated = False
    # One VLAN tag, stripped, when its four bytes are there.
    if ethertype == _ETH_VLAN and _fits(offset, 4, length):
        ethertype = struct.unpack_from("!H", frame, offset + 2)[0]
        offset += 4
        encapsulated = True
    # A label stack after the tag; when what is behind it is not recognisably IP, the frame keeps
    # the L2 identity, which is not a flow.
    if ethertype in _ETH_MPLS:
        behind = _ip_behind_labels(frame, offset)
        if behind is not None:
            ethertype, offset = behind
            encapsulated = True
    # IPv6 and L2 identities are filed apart from the flow table; only IPv4 rows are flows.
    if ethertype != _ETH_IPV4 or not _fits(offset, 20, length):
        return None
    # As identifyFrame, the version nibble is not read once the ethertype says IPv4.
    ihl = frame[offset] & 0x0F
    if ihl < 5 or not _fits(offset, ihl * 4, length):
        return None
    fragment_word = struct.unpack_from("!H", frame, offset + 6)[0]
    if fragment_word & 0x1FFF:
        return None                     # a later fragment carries no ports and is not a flow
    protocol = frame[offset + 9]
    if protocol not in _PROTO_WORD:
        return None                     # the flow table holds TCP, UDP and ICMP only
    src, dst = struct.unpack_from("!II", frame, offset + 12)
    l4 = offset + ihl * 4
    a = b = raw_code = 0
    if protocol == PROTO_ICMP:
        captured = _fits(l4, 2, length)
        if captured:
            # The code masked to four bits: the kernel's IPv4 key does that, and so must ours.
            a, raw_code = frame[l4], frame[l4 + 1]
            b = raw_code & 0x0F
    else:
        captured = _fits(l4, 4, length)
        if captured:
            a, b = struct.unpack_from("!HH", frame, l4)
    return _Parsed(FlowKey(protocol, src, dst, a, b), captured, raw_code,
                   bool(fragment_word & 0x2000), encapsulated)


def flow_of(frame) -> Optional[FlowKey]:
    """The key the kernel files this sampled frame's flow under, or None when it files no flow."""
    parsed = _parse(frame)
    return parsed.key if parsed else None


def watchable(frame) -> Optional[FlowKey]:
    """The flow key, when a rule can match exactly the packets the kernel files under it.

    Four frames name a flow but cannot start a watch: one whose ports (ICMP type and code) the
    capture cut off, since the kernel then files it under ports 0; an ICMP code above 15, which
    the kernel masks to four bits; a first fragment, whose ports the rule's classifier does not
    read; and one carrying a VLAN tag or an MPLS label, which the rule (`protocol ip`) does not
    match. Later plain packets of the same flow start it.
    """
    parsed = _parse(frame)
    if (parsed is None or not parsed.ends_captured or parsed.more_fragments
            or parsed.encapsulated):
        return None
    if parsed.key.protocol == PROTO_ICMP and parsed.raw_code > 15:
        return None
    return parsed.key


# ---------------------------------------------------------------------------------------------
# the numbers
# ---------------------------------------------------------------------------------------------

def every_for(pps: float) -> int:
    """The largest power of two with every * TARGET <= pps; 1 under 2 * TARGET."""
    every = 1
    while every * 2 * TARGET <= pps:
        every *= 2
    return every


def needs_change(every: int, pps: float) -> bool:
    """Whether a rule sampling 1 in `every` is to be changed for a flow of `pps` packets/s.

    `every` covers rates from every * TARGET up to twice that; it changes when the rate reaches
    the next band up, or falls to half of its own band's bottom.
    """
    wanted = pps / TARGET
    return wanted >= 2 * every or (every > 1 and wanted <= every / 2)


def police_rate(every: int) -> int:
    """Packets a second the policer lets into a flow's sampler."""
    return GUARD * TARGET * every


def police_burst(every: int) -> int:
    return max(10, police_rate(every) // 2)


def _match(key: FlowKey) -> str:
    protocol = _int_in(key.protocol, 0, 255)
    word = _PROTO_WORD[protocol]
    if protocol == PROTO_ICMP:
        ends = "type %d code %d" % (_int_in(key.a, 0, 255), _int_in(key.b, 0, 15))
    else:
        ends = "src_port %d dst_port %d" % (_int_in(key.a, 0, 65535), _int_in(key.b, 0, 65535))
    return "ip_proto %s src_ip %s dst_ip %s %s" % (word, dotted(key.src), dotted(key.dst), ends)


def pref_of(key: FlowKey) -> int:
    return PREF_ICMP if key.protocol == PROTO_ICMP else PREF_PORTS


def rule_lines(verb, interfaces, key, slot, every, group, trunc):
    """One `tc -batch` line per sampled direction: the flow's rule, `add` or `replace`."""
    if verb not in ("add", "replace"):
        raise ValueError("verb %r" % (verb,))
    slot = _int_in(slot, 1, 0xFFFF)
    every = _int_in(every, 1, 1 << 30)
    tail = ("flower %s action police pkts_rate %d pkts_burst %d conform-exceed continue/pipe "
            "action sample rate %d group %d trunc %d"
            % (_match(key), police_rate(every), police_burst(every), every,
               _int_in(group, 0, 0xFFFFFFFF), _int_in(trunc, 1, 0xFFFF)))
    return ["filter %s dev %s %s protocol ip pref %d handle %d %s"
            % (verb, dev, direction, pref_of(key), slot, tail)
            for dev, direction in interfaces]


def delete_lines(interfaces, pref, slot):
    """One `tc -batch` line per sampled direction: the flow's rule, deleted."""
    return ["filter del dev %s %s protocol ip pref %d handle %d flower"
            % (dev, direction, _int_in(pref, 1, 0xFFFF), _int_in(slot, 1, 0xFFFF))
            for dev, direction in interfaces]


# ---------------------------------------------------------------------------------------------
# running tc
# ---------------------------------------------------------------------------------------------

#: What one run of `tc -force -batch -` came to. CLEAN is a delete whose failed lines all found
#: nothing to delete; STOPPED is a run not made because the watcher has stopped.
OK, CLEAN, PARTIAL, REFUSED, UNSURE, STOPPED = "ok", "clean", "partial", "refused", "unsure", "stopped"

_FAILED_LINE = re.compile(r"^Command failed -:(\d+)\s*$")


def _printable(line) -> str:
    return "".join(ch for ch in line.strip() if " " <= ch <= "~")[:200]


def _first_line(text) -> str:
    for line in (text or "").splitlines():
        line = _printable(line)
        if line:
            return line
    return ""


def failed_lines(output, count):
    """{line number: what tc printed for it}. With `-force` tc carries on past a failed line,
    prints the error, then `Command failed -:<n>`; the text since the previous such line is
    line n's error."""
    failed, said = {}, []
    for line in (output or "").splitlines():
        match = _FAILED_LINE.match(line.strip())
        if match:
            number = int(match.group(1))
            if 1 <= number <= count:
                failed[number] = " ".join(x for x in (_printable(t) for t in said) if x)
            said = []
        else:
            said.append(line)
    return failed


def classify(returncode, output, lines, deleting=False):
    """(outcome, tc's first line). All lines failing is REFUSED, some PARTIAL; a failure with no
    `Command failed` line (tc could not start the batch at all) is UNSURE. For a delete, failed
    lines that all found nothing to delete make it CLEAN: it left nothing behind."""
    if returncode == 0:
        return OK, ""
    first = _first_line(output)
    failed = failed_lines(output, len(lines))
    if not failed:
        return UNSURE, first
    if deleting and all(any(m in said for m in NOTHING_THERE) for said in failed.values()):
        return CLEAN, first
    return (REFUSED if len(failed) >= len(lines) else PARTIAL), first


# ---------------------------------------------------------------------------------------------
# the watcher
# ---------------------------------------------------------------------------------------------

class _Counters:
    """Where the counts go when no Stats object is handed in."""

    def __init__(self):
        self.flows_watched = self.watch_added = self.watch_changed = 0
        self.watch_removed = self.watch_refused = self.watch_full = self.watch_throttled = 0


class _Flow:
    __slots__ = ("key", "slot", "pref", "every", "since", "last", "seen", "edges")

    def __init__(self, key, now):
        self.key = key
        self.slot = None        # its rule's handle; None while it has no rule
        self.pref = pref_of(key)
        self.every = 1
        self.since = now        # when its current state (rule, its rate, or no rule) began
        self.last = now         # its last sample
        self.seen = {}          # whole second -> {point: packets the samples stand for}
        self.edges = set()      # points on ports facing a host: where every packet passes

    @property
    def watched(self):
        return self.slot is not None


class Watch:
    """Decides which flows have a rule and what it is; runs `tc` through `run`."""

    def __init__(self, interfaces, host_ports, group, trunc, base_rate, capacity,
                 counters=None, log=None, run=None, timeout=TC_TIMEOUT_S, clock=None):
        self.interfaces = []
        for dev, direction in interfaces:
            if not isinstance(dev, str) or not IFNAME.fullmatch(dev):
                raise ValueError("interface name %r cannot be put on a tc command line" % (dev,))
            if direction not in ("ingress", "egress"):
                raise ValueError("direction %r" % (direction,))
            self.interfaces.append((dev, direction))
        if not self.interfaces:
            raise ValueError("no sampled interface to put a rule on")
        self.host_ports = {(int(d), int(p)) for d, p in host_ports}
        self.group = _int_in(group, 0, 0xFFFFFFFF)
        self.trunc = _int_in(trunc, 1, 0xFFFF)
        self.base_rate = _int_in(base_rate, 1, 1 << 30)
        self.capacity = _int_in(capacity, 1, 0xFFFF)
        self.large_pps = LARGE_SAMPLES * self.base_rate
        self.small_pps = SMALL_SAMPLES * self.base_rate
        self.counters = counters if counters is not None else _Counters()
        self.log = log or (lambda _line: None)
        self.run = run or subprocess.run
        self.clock = clock or time.monotonic
        self.timeout = timeout
        self.flows = {}
        self.free = list(range(self.capacity, 0, -1))
        self.set_aside = {}     # handle -> preference: its delete may have left a rule behind
        self.next_tick = None
        self.budget_second = None
        self.spent = 0.0
        self.refusals_in_a_row = 0
        self.stopped = False
        self.tc_runs = 0

    @classmethod
    def from_manifest(cls, document, counters=None, log=None, run=None, clock=None):
        """The watcher a link-telemetry manifest asks for, or None when it asks for none.

        A manifest without `flow_watch`, or with 0, turns it off.
        """
        capacity = document.get("flow_watch") or 0
        if capacity == 0:
            return None
        interfaces, host_ports = [], set()
        for switch in document.get("switches") or []:
            dpid = int(switch["dpid"])
            for port_text, port in sorted((switch.get("ports") or {}).items(),
                                          key=lambda item: int(item[0])):
                for direction in ("ingress", "egress"):
                    if port.get(direction):
                        interfaces.append((port.get("ifname"), direction))
                if port.get("egress"):
                    # link_telemetry samples egress on a port facing a host, and only there.
                    host_ports.add((dpid, int(port_text)))
        return cls(interfaces, host_ports, document.get("group"), document.get("trunc"),
                   document.get("rate"), capacity, counters=counters, log=log, run=run,
                   clock=clock)

    # --- counts --------------------------------------------------------------------------------

    def _count(self, name, by=1):
        setattr(self.counters, name, getattr(self.counters, name, 0) + by)

    def watched_count(self):
        return sum(1 for f in self.flows.values() if f.watched)

    def _gauge(self):
        self.counters.flows_watched = self.watched_count()

    # --- tc ------------------------------------------------------------------------------------

    def _roll(self, now):
        second = int(now)
        if second != self.budget_second:
            self.budget_second = second
            self.spent = 0.0

    def _may_run(self, limit=BUDGET_S):
        return not self.stopped and self.spent < limit

    def _tc(self, lines, deleting=False):
        """One run of `tc -force -batch -`, charged to this second's budget. Returns its outcome;
        everything but OK and CLEAN counts towards stopping."""
        if self.stopped:
            return STOPPED
        self.tc_runs += 1
        started = self.clock()
        try:
            result = self.run(["tc", "-force", "-batch", "-"], input="\n".join(lines) + "\n",
                              text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                              timeout=self.timeout, check=False)
            outcome, first = classify(getattr(result, "returncode", 0),
                                      getattr(result, "stdout", "") or "", lines, deleting)
        except subprocess.TimeoutExpired:
            outcome, first = UNSURE, "tc did not finish within %g s" % self.timeout
        except OSError as exc:
            outcome, first = REFUSED, _first_line(str(exc))
        self.spent += max(0.0, self.clock() - started)
        if outcome == OK:
            self.refusals_in_a_row = 0
        elif outcome != CLEAN:
            self.refusals_in_a_row += 1
            if self.refusals_in_a_row >= REFUSALS_TO_STOP:
                self.stopped = True
                self.log("low-rate flows are not followed any more on this machine: %d tc runs "
                         "in a row did not fully work (tc said: %s); the rules already placed "
                         "stay until the network is taken down"
                         % (REFUSALS_TO_STOP, first or "nothing"))
        return outcome

    def _delete(self, pref, slot):
        """Delete one handle everywhere. True when nothing of it is left behind."""
        return self._tc(delete_lines(self.interfaces, pref, slot), deleting=True) in (OK, CLEAN)

    def _put_back(self, pref, slot, clean):
        """A handle goes back to the free list only after a delete that left nothing behind."""
        if clean:
            self.free.append(slot)
        else:
            self.set_aside[slot] = pref

    def _add(self, flow, every, now):
        slot = self.free.pop()
        outcome = self._tc(rule_lines("add", self.interfaces, flow.key, slot, every,
                                      self.group, self.trunc))
        if outcome == OK:
            flow.slot, flow.every, flow.since = slot, every, now
            self._count("watch_added")
            self._gauge()
            return True
        self._count("watch_refused")
        # Taken back unless every line was refused (then nothing was added).
        clean = outcome == REFUSED or self._delete(flow.pref, slot)
        self._put_back(flow.pref, slot, clean)
        return False

    def _change(self, flow, every, now):
        outcome = self._tc(rule_lines("replace", self.interfaces, flow.key, flow.slot, every,
                                      self.group, self.trunc))
        flow.since = now
        if outcome == OK:
            flow.every = every
            self._count("watch_changed")
            return
        self._count("watch_refused")
        if outcome != REFUSED:
            # Some interfaces have the new rule and some the old: neither is the flow's rule.
            self._release(flow, self._delete(flow.pref, flow.slot))

    def _remove(self, flow, now):
        clean = self._delete(flow.pref, flow.slot)
        self._count("watch_removed" if clean else "watch_refused")
        self._release(flow, clean)
        flow.since = now

    def _release(self, flow, clean):
        self._put_back(flow.pref, flow.slot, clean)
        flow.slot = None
        self._gauge()

    def _retry_set_aside(self):
        for slot, pref in list(self.set_aside.items()):
            if not self._may_run():
                return
            if self._delete(pref, slot):
                del self.set_aside[slot]
                self.free.append(slot)

    # --- places --------------------------------------------------------------------------------

    def _victim(self, now):
        """The watched flow silent longest, if silent GIVE_WAY_S or more; else None."""
        watched = [f for f in self.flows.values() if f.watched]
        if not watched:
            return None
        victim = min(watched, key=lambda f: f.last)
        return victim if now - victim.last >= GIVE_WAY_S else None

    def _make_room(self, now, limit):
        """True when a free handle can be had now, giving a silent flow's place up if needed."""
        if self.free:
            return True
        victim = self._victim(now)
        if victim is None:
            self._count("watch_full")
            return False
        if not self._may_run(limit):
            self._count("watch_throttled")
            return False
        self._remove(victim, now)
        del self.flows[victim.key]
        return bool(self.free)

    def _start(self, key, now):
        """A flow seen for the first time: a rule for it, or it is not tracked at all."""
        if not self._may_run(NEW_FLOW_BUDGET_S):
            if self.free or self._victim(now) is not None:
                self._count("watch_throttled")
            else:
                self._count("watch_full")
            return None
        if not self._make_room(now, NEW_FLOW_BUDGET_S):
            return None
        if not self._may_run(NEW_FLOW_BUDGET_S):
            self._count("watch_throttled")
            return None
        flow = self.flows[key] = _Flow(key, now)
        if not self._add(flow, 1, now):
            del self.flows[key]
            return None
        return flow

    # --- the two entry points ------------------------------------------------------------------

    def on_sample(self, frame, dpid, port, ingress, rate, now):
        """One sample, after the emitter has sent it on. Starts a watch for a new flow."""
        if self.stopped:
            return
        rate = int(rate or 0)
        if rate <= 0:
            return
        parsed = _parse(frame)
        if parsed is None:
            return
        self._roll(now)
        flow = self.flows.get(parsed.key)
        if flow is None:
            # A flow this watcher knows is never given a rule from here, only from `tick`: a
            # late sample of a rule just removed for a large flow must not bring it straight back.
            if watchable(frame) is None:
                return
            flow = self._start(parsed.key, now)
            if flow is None:
                return
        point = (int(dpid), int(port), bool(ingress))
        bucket = flow.seen.setdefault(int(now), {})
        bucket[point] = bucket.get(point, 0) + rate
        if (int(dpid), int(port)) in self.host_ports:
            flow.edges.add(point)
        flow.last = max(flow.last, now)

    def rate(self, flow, now):
        """Packets a second, from the last WINDOW_S whole seconds spent in the current state;
        None until there are that many.

        Each sample counts for the rate it was taken at, so samples of the flow's rule, of the
        1-in-256 rule and of a rule just replaced add up without bias. The rate is the mean over
        the points on ports facing a host the flow has been seen at -- its way in and its way out,
        which every packet passes whatever route it takes, so a change of route inside the
        fabric does not move it. A flow never seen on such a port takes its busiest point. A
        second with no sample counts as zero; the partial second the state began in does not
        count, which keeps out the sample that started the watch.
        """
        end = int(now)
        if end - (int(flow.since) + 1) < WINDOW_S:
            return None
        per_point = {}
        for second in range(end - WINDOW_S, end):
            for point, packets in flow.seen.get(second, {}).items():
                per_point[point] = per_point.get(point, 0) + packets
        if flow.edges:
            return sum(per_point.get(p, 0) for p in flow.edges) / (len(flow.edges) * WINDOW_S)
        return max(per_point.values(), default=0) / WINDOW_S

    def tick(self, now):
        """About once a second, also when no sample arrives: handles set aside, idle, large,
        small, `every`."""
        if self.stopped:
            return
        if self.next_tick is not None and now < self.next_tick:
            return
        self.next_tick = now + 1.0
        self._roll(now)
        self._retry_set_aside()
        oldest_kept = int(now) - WINDOW_S
        for flow in list(self.flows.values()):
            if self.stopped:
                return
            if self.flows.get(flow.key) is not flow:
                continue                # gave its place to another flow earlier in this tick
            for second in [s for s in flow.seen if s < oldest_kept]:
                del flow.seen[second]
            if now - flow.last >= IDLE_S:
                if flow.watched:
                    if not self._may_run():
                        continue
                    self._remove(flow, now)
                del self.flows[flow.key]
                continue
            pps = self.rate(flow, now)
            if pps is None or not self._may_run():
                continue
            if flow.watched and pps >= self.large_pps:
                self._remove(flow, now)
            elif not flow.watched and pps < self.small_pps:
                # Only a flow still sending: a large flow that has ended gets no rule back.
                if not flow.seen.get(int(now) - 1):
                    continue
                if not self._make_room(now, BUDGET_S) or not self._may_run():
                    flow.since = now
                    continue
                if not self._add(flow, every_for(pps), now):
                    flow.since = now
            elif flow.watched and needs_change(flow.every, pps):
                self._change(flow, every_for(pps), now)
        self._forget_surplus()

    def _forget_surplus(self):
        unwatched = [f for f in self.flows.values() if not f.watched]
        surplus = len(unwatched) - UNWATCHED_FACTOR * self.capacity
        if surplus > 0:
            for flow in sorted(unwatched, key=lambda f: f.last)[:surplus]:
                del self.flows[flow.key]
