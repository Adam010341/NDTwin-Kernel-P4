#!/usr/bin/env python3
"""What `ndt check` says about each host-facing interface.

[Co-developed with claude code -- Adam]

`ndt check` compares the twin with /proc/net/dev on inter-switch links only. For a host-facing
interface that moved more than 1 MB during the window it prints one line, with the twin's figure
for that edge. That figure is what a ~1 s drain of 1-in-N samples produced for that second alone:
at a few hundred packets a second it is 0 in some seconds and a whole number of samples in the
others. So the line has to say what the twin reported over the whole window, and may say "reports
zero" only when enough packets crossed that sampling should have shown some.

The cases here run the Python program `ndt check` embeds, whole, against a made-up kernel graph
that changes from poll to poll, a made-up /proc/net/dev and a simulated clock. Nothing is opened
on the network and no time passes. The shell side (which sampling rate the program is given, and
when there is none) is driven by sourcing `ndt` with its probes replaced.

Env:  NDT_UNDER_TEST=<path to ndt>   (a mutation gate points this at a copy)
Run:  python3 tests/python/test_ndt_check_host_links.py -v
"""
import contextlib
import io
import json
import math
import os
import re
import subprocess
import sys
import time
import unittest
import urllib.request
from unittest import mock

REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
NDT = os.environ.get("NDT_UNDER_TEST") or os.path.join(REPO, "tools", "test_workflow", "ndt")

FRAME = 1242                  # bytes; one sample of it at 1/256 over 1 s is 2,543,616 bit/s
T_START = 1000.0              # the simulated clock's first reading


def ndt_text():
    with open(NDT, encoding="utf-8") as fh:
        return fh.read()


def check_program():
    """The Python program `ndt check` runs, as source text."""
    text = ndt_text()
    m = re.search(r"(?m)^cmd_check\(\)\s*\{", text)
    if not m:
        raise AssertionError("no cmd_check in %s" % NDT)
    start = m.end()
    nxt = re.search(r"(?m)^[A-Za-z_][A-Za-z0-9_]*\(\)\s*\{", text[start:])
    stop = start + nxt.start() if nxt else len(text)
    body = text[start:stop]
    here = re.search(r"<<\s*'PY'\n", body)
    end = re.search(r"(?m)^PY$", body[here.end():]) if here else None
    if not here or not end:
        raise AssertionError("cmd_check has no python heredoc")
    return body[here.end():here.end() + end.start()]


# --- the fabric the program sees -------------------------------------------------------------

class Fabric:
    """Two switches, one link between them each way, three host-facing ports.

    `traffic` maps an interface to (tx bytes per second, tx packets per second); `twin` maps an
    edge's interface to a function of seconds-since-start giving its link_bandwidth_usage_bps.
    """

    LINKS = [  # (src_dpid, src_if, dst_dpid, dst_if)
        (1, 1, 2, 1), (2, 1, 1, 1),
        (1, 3, 0, 0), (2, 3, 0, 0), (1, 4, 0, 0),
        (0, 0, 1, 3), (0, 0, 2, 3), (0, 0, 1, 4),
    ]

    def __init__(self, traffic, twin, drop=(), appear=None, answers=None):
        self.traffic = traffic
        self.twin = twin
        self.drop = set(drop)         # sending interfaces whose edge the graph does not have
        self.appear = appear or {}    # interface -> seconds after which its edge is in the graph
        self.answers = answers        # how many graph reads succeed; None for all of them
        self.reads = 0
        self.clock = T_START

    def graph(self):
        rel = self.clock - T_START
        edges = []
        for sd, si, dd, di in self.LINKS:
            name = "s%d-eth%d" % (sd, si)
            if name in self.drop or rel < self.appear.get(name, -1.0):
                continue
            edges.append({"src_dpid": sd, "src_interface": si, "dst_dpid": dd,
                          "dst_interface": di,
                          "link_bandwidth_usage_bps": self.twin.get(name, lambda t: 0)(rel)})
        return {"nodes": [{"dpid": 1, "vertex_type": 0}, {"dpid": 2, "vertex_type": 0},
                          {"dpid": 0, "vertex_type": 1}],
                "edges": edges}

    def proc_net_dev(self):
        rel = self.clock - T_START
        lines = ["Inter-|   Receive                                                |  Transmit",
                 " face |bytes    packets errs drop fifo frame compressed multicast|bytes    "
                 "packets errs drop fifo colls carrier compressed",
                 "    lo:     5 1 0 0 0 0 0 0      5 1 0 0 0 0 0 0"]
        for name in ("s1-eth1", "s2-eth1", "s1-eth3", "s2-eth3", "s1-eth4"):
            bps, pps = self.traffic.get(name, (0, 0))
            # The receive side is constant, so reading the wrong column moves nothing.
            lines.append("%s: 7 3 0 0 0 0 0 0 %d %d 0 0 0 0 0 0"
                         % (name, int(bps * rel), int(pps * rel)))
        return "\n".join(lines) + "\n"


def run_check(fabric, rate_arg, secs="8"):
    """Run `ndt check`'s program on `fabric`; returns (stdout, exit code)."""
    program = check_program()

    def fake_time():
        return fabric.clock

    def fake_sleep(seconds):
        fabric.clock += max(0.0, seconds)

    def fake_urlopen(url, timeout=None):
        if url != "http://localhost:8000/ndt/get_graph_data":
            raise AssertionError("ndt check asked for %r" % url)
        fabric.reads += 1
        if fabric.answers is not None and fabric.reads > fabric.answers:
            raise OSError("connection refused")
        return io.BytesIO(json.dumps(fabric.graph()).encode())

    def fake_open(path, *args, **kwargs):
        if path != "/proc/net/dev":
            raise AssertionError("ndt check opened %r" % path)
        return io.StringIO(fabric.proc_net_dev())

    out = io.StringIO()
    rc = 0
    namespace = {"__name__": "__ndt_check__", "open": fake_open}
    with mock.patch.object(time, "time", fake_time), \
            mock.patch.object(time, "sleep", fake_sleep), \
            mock.patch.object(urllib.request, "urlopen", fake_urlopen), \
            mock.patch.object(sys, "argv", ["-", secs, rate_arg]), \
            contextlib.redirect_stdout(out):
        try:
            exec(compile(program, NDT, "exec"), namespace)
        except SystemExit as exc:
            rc = exc.code if isinstance(exc.code, int) else 1
    return out.getvalue(), rc


def iface_lines(output, name):
    """The line `ndt check` prints for one host-facing interface, and the lines under it that
    belong to it (indented further, before the next interface or the next block)."""
    lines = output.splitlines()
    for i, line in enumerate(lines):
        if line.startswith("      %s " % name):
            block = [line]
            for nxt in lines[i + 1:]:
                if nxt.startswith(" " * 19) and nxt.strip().startswith("<-"):
                    block.append(nxt)
                else:
                    break
            return "\n".join(block)
    return None


MBIT = 1e6 / 8                # bytes per second in one Mbit/s

# Inter-switch: 40 Mbit/s each way on the wire, the twin 36 Mbit/s: ratio 0.90.
INTER = {"s1-eth1": (40 * MBIT, 40 * MBIT / FRAME), "s2-eth1": (40 * MBIT, 40 * MBIT / FRAME)}
INTER_TWIN = {"s1-eth1": lambda t: 36e6, "s2-eth1": lambda t: 36e6}
ONE_SAMPLE_AT_256 = FRAME * 256 * 8          # bit/s for one second carrying one sample


def fabric_256():
    """The everyday case at 1/256.

    s1-eth3: 160 packets/s (5 samples expected over 8 s). The twin's edge reads 0 at the first
             poll and at the last, and one sample during one second of the window.
    s2-eth3: 1600 packets/s (50 samples expected); the twin reads 0 throughout.
    s1-eth4: 0.5 MB in the window, under the 1 MB floor.
    """
    traffic = dict(INTER)
    traffic["s1-eth3"] = (160 * FRAME, 160)
    traffic["s2-eth3"] = (1600 * FRAME, 1600)
    traffic["s1-eth4"] = (62500, 50)
    twin = dict(INTER_TWIN)
    twin["s1-eth3"] = lambda t: ONE_SAMPLE_AT_256 if 3.0 <= t < 4.0 else 0
    return Fabric(traffic, twin)


class HostLinesSayWhatTheWindowShowed(unittest.TestCase):

    def test_a_zero_first_read_with_a_sample_later_is_averaged_and_not_flagged(self):
        out, _rc = run_check(fabric_256(), "256")
        block = iface_lines(out, "s1-eth3")
        self.assertIsNotNone(block, out)
        # One sample in one second of an eight-second window: 2,543,616 / 8 = 317,952 bit/s.
        self.assertIn("twin 318 kbit/s over the window", block, out)
        self.assertNotIn("reports zero", block, out)
        self.assertNotIn("<-", block, out)

    def test_the_line_says_what_the_interface_moved_beside_it(self):
        out, _rc = run_check(fabric_256(), "256")
        block = iface_lines(out, "s1-eth3")
        self.assertIsNotNone(block, out)
        self.assertIn("moved 1.6 MB (1.6 Mbit/s, 1280 packets)", block, out)

    def test_zero_with_fifty_samples_expected_reports_zero(self):
        out, _rc = run_check(fabric_256(), "256")
        block = iface_lines(out, "s2-eth3")
        self.assertIsNotNone(block, out)
        self.assertIn("twin 0.0 Mbit/s over the window", block, out)
        self.assertIn("<- twin models it but reports zero: 50.0 samples expected at 1/256", block,
                      out)

    def test_zero_with_two_samples_expected_says_too_few_packets(self):
        traffic = dict(INTER)
        traffic["s2-eth3"] = (256 * FRAME, 256)      # 2048 packets: 2.0 samples at 1/1024
        out, _rc = run_check(Fabric(traffic, dict(INTER_TWIN)), "1024")
        block = iface_lines(out, "s2-eth3")
        self.assertIsNotNone(block, out)
        self.assertIn("<- too few packets for 1/1024 sampling to show in this window "
                      "(2.0 samples expected, 5 needed)", block, out)
        self.assertNotIn("reports zero", block, out)

    def test_exactly_five_samples_expected_is_enough(self):
        traffic = dict(INTER)
        traffic["s2-eth3"] = (160 * FRAME, 160)      # 1280 packets: 5.0 samples at 1/256
        out, _rc = run_check(Fabric(traffic, dict(INTER_TWIN)), "256")
        block = iface_lines(out, "s2-eth3")
        self.assertIsNotNone(block, out)
        self.assertIn("reports zero: 5.0 samples expected at 1/256", block, out)

    def test_just_under_five_expected_never_prints_five(self):
        traffic = dict(INTER)
        traffic["s2-eth3"] = (158.75 * FRAME, 158.75)  # 1270 packets: 4.96 samples at 1/256
        out, _rc = run_check(Fabric(traffic, dict(INTER_TWIN)), "256")
        block = iface_lines(out, "s2-eth3")
        self.assertIsNotNone(block, out)
        self.assertIn("<- too few packets for 1/256 sampling to show in this window "
                      "(4.9 samples expected, 5 needed)", block, out)
        self.assertNotIn("5.0 samples", block, out)

    def test_an_interface_with_no_twin_edge_says_so(self):
        traffic = dict(INTER)
        traffic["s1-eth4"] = (160 * FRAME, 160)      # 1.6 MB, and no edge leaves s1-eth4
        out, _rc = run_check(Fabric(traffic, dict(INTER_TWIN), drop=["s1-eth4"]), "256")
        block = iface_lines(out, "s1-eth4")
        self.assertEqual(block, "      s1-eth4      moved 1.6 MB (1.6 Mbit/s, 1280 packets), "
                                "no twin edge for it", out)

    def test_lines_are_ordered_by_bytes_sent_largest_first(self):
        out, _rc = run_check(fabric_256(), "256")
        self.assertLess(out.index("      s2-eth3 "), out.index("      s1-eth3 "), out)

    def test_no_read_in_the_window_says_the_twin_was_not_read(self):
        fabric = fabric_256()
        fabric.answers = 1                            # the read before the window, then nothing
        out, _rc = run_check(fabric, "256")
        block = iface_lines(out, "s2-eth3")
        self.assertIsNotNone(block, out)
        self.assertEqual(block, "      s2-eth3      moved 15.9 MB (15.9 Mbit/s, 12800 packets), "
                                "twin not read during the window", out)
        self.assertNotIn("reports zero", out)
        self.assertNotIn("too few packets", out)

    def test_a_packet_counter_that_went_backwards_is_not_judged(self):
        traffic = dict(INTER)
        traffic["s2-eth3"] = (1600 * FRAME, -10)      # bytes up, packet counter down
        out, _rc = run_check(Fabric(traffic, dict(INTER_TWIN)), "256")
        block = iface_lines(out, "s2-eth3")
        self.assertIsNotNone(block, out)
        self.assertEqual(block, "      s2-eth3      moved 15.9 MB (15.9 Mbit/s, packet counter "
                                "went backwards), twin 0.0 Mbit/s over the window\n" + " " * 19 +
                         "<- twin reads zero; not judged, the interface's packet counter went "
                         "backwards", out)

    def test_a_figure_only_at_the_last_poll_is_counted(self):
        traffic = dict(INTER)
        traffic["s2-eth3"] = (160 * FRAME, 160)
        twin = dict(INTER_TWIN)
        twin["s2-eth3"] = lambda t: ONE_SAMPLE_AT_256 if t >= 7.75 else 0
        out, _rc = run_check(Fabric(traffic, twin), "256")
        block = iface_lines(out, "s2-eth3")
        self.assertIsNotNone(block, out)
        # One sample for the last quarter second of eight: 2,543,616 x 0.25 / 8 = 79,488 bit/s.
        self.assertIn("twin 79 kbit/s over the window", block, out)

    def test_an_edge_that_appears_mid_window_is_counted(self):
        traffic = dict(INTER)
        traffic["s2-eth3"] = (160 * FRAME, 160)
        twin = dict(INTER_TWIN)
        twin["s2-eth3"] = lambda t: ONE_SAMPLE_AT_256
        out, _rc = run_check(Fabric(traffic, twin, appear={"s2-eth3": 2.0}), "256")
        block = iface_lines(out, "s2-eth3")
        self.assertIsNotNone(block, out)
        # In the graph for the last 6 s of 8: 2,543,616 x 6 / 8 = 1,907,712 bit/s.
        self.assertIn("twin 1.9 Mbit/s over the window", block, out)

    def test_with_no_known_rate_a_zero_is_not_judged(self):
        why = "the app package runs its own pipeline on some switches"
        out, _rc = run_check(fabric_256(), why)
        block = iface_lines(out, "s2-eth3")
        self.assertIsNotNone(block, out)
        self.assertIn("<- twin reads zero; not judged, the sample rate is not known: " + why,
                      block, out)
        self.assertNotIn("reports zero", block, out)
        self.assertNotIn("too few packets", block, out)

    def test_an_interface_under_1_MB_prints_nothing(self):
        out, _rc = run_check(fabric_256(), "256")
        self.assertNotIn("s1-eth4", out)


class TheRatioAndExitCodeDoNotMove(unittest.TestCase):
    """The same inputs give the same ratio block and the same exit code as before the host lines
    changed; host-facing interfaces stay out of the ratio."""

    def test_ok_ratio_lines_and_rc(self):
        out, rc = run_check(fabric_256(), "256")
        for line in ["  window               8.0s over 2 inter-switch links",
                     "  excluded             3 host-facing iface(s) (comparison is inter-switch "
                     "only)",
                     "  twin  (integrated)   72.0 Mbit/s",
                     "  /proc/net/dev        80.0 Mbit/s",
                     "  ratio                0.90   ok",
                     "  ratio=0.900           (twin 72.0 / ground truth 80.0 Mbit/s)"]:
            self.assertIn(line + "\n", out, out)
        self.assertEqual(rc, 0, out)

    def test_double_counting_ratio_lines_and_rc(self):
        fabric = fabric_256()
        fabric.twin.update({"s1-eth1": lambda t: 100e6, "s2-eth1": lambda t: 100e6})
        out, rc = run_check(fabric, "256")
        self.assertIn("  ratio                2.50   DOUBLE-COUNTING -- twin is 2.50x ground "
                      "truth\n", out, out)
        self.assertEqual(rc, 4, out)


# --- the shell side: which rate the program is given ------------------------------------------

def bash(code):
    """Source `ndt` and run `code`; returns stdout (stderr folded in)."""
    script = "source %s >/dev/null 2>&1\n%s\n" % (shlex_quote(NDT), code)
    return subprocess.run(["bash", "-c", script], capture_output=True, text=True,
                          timeout=120).stdout


def shlex_quote(s):
    return "'" + s.replace("'", "'\"'\"'") + "'"


class TheRateTheHostLinesUse(unittest.TestCase):
    """check_host_rate <rate> <plane> <pipeline-kind> <telemetry per switch> <stale>: a number
    only when every switch samples its host-facing ports at the rate `ndt check` prints."""

    def host_rate(self, *args):
        return bash("check_host_rate " + " ".join(shlex_quote(a) for a in args)).strip()

    def test_ovs_at_its_sflow_rate(self):
        self.assertEqual(self.host_rate("64", "ovs", "none", "ALL cooperative", "no"), "64")

    def test_ovs_ignores_the_p4_only_arguments(self):
        self.assertEqual(self.host_rate("64", "ovs", "foreign:3", "ALL link", "yes"), "64")

    def test_p4_cooperative_on_ndtwins_pipeline(self):
        self.assertEqual(self.host_rate("256", "p4", "none", "ALL cooperative", "no"), "256")
        self.assertEqual(self.host_rate("256", "p4", "ndtwin", "ALL cooperative", "no"), "256")

    def test_a_package_pipeline_has_no_rate(self):
        got = self.host_rate("256", "p4", "foreign:3", "ALL cooperative", "no")
        self.assertEqual(got, "the app package runs its own pipeline on some switches")

    def test_an_unreadable_package_has_no_rate(self):
        got = self.host_rate("256", "p4", "unreadable", "ALL unresolved", "no")
        self.assertEqual(got, "the app package could not be read")

    def test_link_telemetry_has_no_rate(self):
        got = self.host_rate("256", "p4", "none", "ALL link", "no")
        self.assertEqual(got, "not every switch uses cooperative telemetry")

    def test_a_fabric_older_than_the_build_has_no_rate(self):
        got = self.host_rate("256", "p4", "none", "ALL cooperative", "yes")
        self.assertEqual(got, "the running switches predate the built pipeline")

    def test_no_fabric_has_no_rate(self):
        got = self.host_rate("256", "none", "none", "ALL cooperative", "no")
        self.assertEqual(got, "no running fabric was identified")

    def test_a_token_that_is_not_a_rate_is_not_one(self):
        got = self.host_rate("OVS-NOSFLOW", "ovs", "none", "ALL cooperative", "no")
        self.assertTrue(got.startswith("the sampling rate is NO sFlow record"), got)
        got = self.host_rate("DISABLED:lo=1", "p4", "none", "ALL cooperative", "no")
        self.assertTrue(got.startswith("the sampling rate is SAMPLING DISABLED"), got)


CHECK_STUBS = r"""
port_open() { [[ "$1" == 8000 ]]; }
in_flight() { :; }
measuring_declared() { :; }
live_dataplane_kind() { echo "${FX_PLANE}"; }
sample_rate() { echo 256; }
app_pipeline_kind() { echo "${FX_PIPE}"; }
telemetry_source_word() { echo auto; }
telemetry_resolved_rows() { echo "${FX_TELEM:-ALL cooperative}"; }
stale_pipeline() { [[ "${FX_STALE:-no}" == yes ]]; }
python3() { cat >/dev/null; printf 'PROGRAM-ARGS[%s]\n' "$*"; return 0; }
cmd_check
"""


class CmdCheckHandsTheRateToTheProgram(unittest.TestCase):

    def run_cmd_check(self, plane, pipe, telem="ALL cooperative", stale="no"):
        return bash("FX_PLANE=%s FX_PIPE=%s FX_TELEM=%s FX_STALE=%s\n%s"
                    % (plane, pipe, shlex_quote(telem), stale, CHECK_STUBS))

    def test_the_rate_in_force_is_the_programs_second_argument(self):
        out = self.run_cmd_check("p4", "none")
        self.assertIn("PROGRAM-ARGS[- 8 256]", out)

    def test_a_package_pipeline_reaches_the_program_as_a_reason(self):
        out = self.run_cmd_check("p4", "foreign:3")
        self.assertIn("PROGRAM-ARGS[- 8 the app package runs its own pipeline on some switches]",
                      out)

    def test_link_telemetry_reaches_the_program_as_a_reason(self):
        out = self.run_cmd_check("p4", "none", telem="ALL link")
        self.assertIn("PROGRAM-ARGS[- 8 not every switch uses cooperative telemetry]", out)

    def test_a_fabric_older_than_the_build_reaches_the_program_as_a_reason(self):
        out = self.run_cmd_check("p4", "none", stale="yes")
        self.assertIn("PROGRAM-ARGS[- 8 the running switches predate the built pipeline]", out)

    def test_the_rate_line_under_the_ratio_is_unchanged(self):
        out = self.run_cmd_check("p4", "none")
        self.assertIn("  sample rate          1/256\n", out)


# --- the documents: each sentence beside the code that makes it true ---------------------------

USER_GUIDE = os.path.join(REPO, "doc", "2026-11-05_user-guide.md")
API_DOC = os.path.join(REPO, "doc", "2026-01-02_ndt_api.md")
COLLECTOR_CPP = os.path.join(REPO, "src", "ndt_core", "collection", "FlowLinkUsageCollector.cpp")
MONITOR_CPP = os.path.join(REPO, "src", "ndt_core", "collection", "TopologyAndFlowMonitor.cpp")


def read(path):
    with open(path, encoding="utf-8") as fh:
        return fh.read()


def flat(text):
    """Whitespace collapsed and bold markers dropped, so re-wrapping is no change."""
    return " ".join(text.replace("**", "").split())


def squeeze(text):
    return re.sub(r"\s+", "", text)


def section(text, heading):
    """The markdown section whose heading contains `heading`, up to the next heading of the same
    or a higher level."""
    lines = text.splitlines()
    hits = [i for i, line in enumerate(lines) if re.match(r"#{1,6} ", line) and heading in line]
    if len(hits) != 1:
        raise AssertionError("%d headings contain %r, not 1" % (len(hits), heading))
    level = len(lines[hits[0]]) - len(lines[hits[0]].lstrip("#"))
    end = len(lines)
    for j in range(hits[0] + 1, len(lines)):
        m = re.match(r"(#{1,6}) ", lines[j])
        if m and len(m.group(1)) <= level:
            end = j
            break
    return flat("\n".join(lines[hits[0]:end]))


def function_body(src, qualified):
    """The brace-matched body of a C++ function definition (comments are not masked; the bodies
    read here have no braces inside comments or strings)."""
    m = re.search(r"\n%s\s*\(" % re.escape(qualified), src)
    if not m:
        raise AssertionError("no definition of %s" % qualified)
    i = src.index("{", m.end())
    depth = 0
    for j in range(i, len(src)):
        depth += {"{": 1, "}": -1}.get(src[j], 0)
        if depth == 0:
            return src[i:j + 1]
    raise AssertionError("unbalanced %s" % qualified)


def host_block_namespace():
    """The host_link_lines block of `ndt check`, run on its own."""
    m = re.search(r"# --- BEGIN host_link_lines.*?\n(.*?)# --- END host_link_lines ---",
                  check_program(), re.S)
    if not m:
        raise AssertionError("no host_link_lines block in %s" % NDT)
    ns = {}
    exec(compile(m.group(1), NDT, "exec"), ns)
    return ns


class TheDocumentsSayWhatTheCodeDoes(unittest.TestCase):

    def test_the_user_guide_says_which_interfaces_get_a_line(self):
        text = section(read(USER_GUIDE), "Checking the lab")
        self.assertIn("one line for each host-facing interface that sent more than 1 MB during "
                      "the window (at most four)", text)
        program = squeeze(check_program())
        self.assertIn("ifkinnd1andnd1[k]-nd0[k]>1e6", program)
        self.assertIn("fordelta,kincarried[:4]:", program)

    def test_the_user_guide_says_the_figure_is_averaged_over_the_ratios_window(self):
        text = section(read(USER_GUIDE), "Checking the lab")
        self.assertIn("the twin's figure for the edge leaving it, averaged over the same window "
                      "as the ratio", text)
        program = squeeze(check_program())
        self.assertIn("host_integral[k]=host_integral.get(k,0.0)+u*(t-prev_t)", program)
        self.assertIn("HOST_BPS={k:host_integral.get(k,0.0)/windowforkinhost_seen}", program)

    def test_the_user_guide_states_the_threshold_and_its_reason(self):
        text = section(read(USER_GUIDE), "Checking the lab")
        self.assertIn("at least 5 samples were expected (the interface's packet count divided by "
                      "the sampling rate R in force), and with 5 expected, sampling draws none in "
                      "only about 0.7% of windows", text)
        ns = host_block_namespace()
        self.assertEqual(ns["MIN_EXPECTED_SAMPLES"], 5)
        # P(no sample) for 5 expected: Poisson e^-5, and the exact binomial at 1/256 beside it.
        self.assertLess(math.exp(-5), 0.007)
        self.assertLess((1 - 1 / 256) ** (5 * 256), 0.007)

    def test_the_user_guide_names_the_three_cases_the_code_prints(self):
        text = section(read(USER_GUIDE), "Checking the lab")
        for phrase in ["`twin models it but reports zero: N samples expected at 1/R`",
                       "`too few packets for 1/R sampling to show in this window`",
                       "`twin reads zero; not judged, the sample rate is not known: <reason>`"]:
            self.assertIn(phrase, text)
        program = check_program()
        for literal in ["<- twin models it but reports zero: %.1f samples expected at 1/%d",
                        "<- too few packets for 1/%d sampling to show in this window ",
                        "<- twin reads zero; not judged, the sample rate is not known: %s"]:
            self.assertIn(literal, program)

    def test_the_user_guide_says_what_a_line_with_no_twin_edge_means(self):
        text = section(read(USER_GUIDE), "Checking the lab")
        self.assertIn("If the twin's graph has no edge leaving the interface, the line ends with "
                      "`no twin edge for it` instead: the interface carried traffic on a link the "
                      "twin does not model.", text)
        program = check_program()
        self.assertIn('return [head + ", no twin edge for it"]', program)
        self.assertIn("host_seen = {k for k in edge_usage(g0) if k in EXCLUDED}", program)

    def test_the_user_guide_says_the_order_and_the_decimal(self):
        text = section(read(USER_GUIDE), "Checking the lab")
        self.assertIn("The lines are ordered by bytes sent, largest first.", text)
        self.assertIn("N is printed with one decimal; in the `too few packets` line it is cut, "
                      "not rounded, so it never reads 5.0 there.", text)
        self.assertIn("reverse=True)", squeeze(check_program()))

    def test_the_user_guide_names_a_rate_that_is_not_one_number(self):
        text = section(read(USER_GUIDE), "Checking the lab")
        self.assertIn("or when the rate read is not one number (the reason then quotes the words of "
                      "the `sample rate` line: `SAMPLING DISABLED`, `NO sFlow record on any "
                      "bridge`, `sFlow records DISAGREE`, `UNREADABLE` or `unknown`)", text)
        src = ndt_text()
        for word in ['echo "SAMPLING DISABLED', 'echo "NO sFlow record on any bridge',
                     'echo "sFlow records DISAGREE', 'echo "UNREADABLE (',
                     'echo "unknown (could not be read)"',
                     'echo "the sampling rate is $(rate_label "$rate")"']:
            self.assertIn(word, src)

    def test_the_user_guide_says_the_rate_line_may_show_an_unused_number(self):
        text = section(read(USER_GUIDE), "Checking the lab")
        self.assertIn("When the rate is not known, the `sample rate` line can still show a number "
                      "(read from the built pipeline); these lines did not use it.", text)

    def test_the_user_guide_says_what_a_line_with_no_read_means(self):
        text = section(read(USER_GUIDE), "Checking the lab")
        self.assertIn("If no read of the twin succeeded during the window, the line ends with "
                      "`twin not read during the window` and says nothing about zero.", text)
        self.assertIn('return [head + ", twin not read during the window"]', check_program())

    def test_the_user_guide_says_what_a_counter_going_backwards_prints(self):
        text = section(read(USER_GUIDE), "Checking the lab")
        self.assertIn("The same `not judged` line ends `the interface's packet counter went "
                      "backwards` when that counter dropped during the window", text)
        self.assertIn("the interface's packet counter \"\n                        \"went backwards",
                      check_program())

    def test_the_user_guide_says_what_too_few_means(self):
        text = section(read(USER_GUIDE), "Checking the lab")
        self.assertIn("fewer than 5 were expected, too few for a 0 to be called a gap", text)
        self.assertNotIn("what sampling gives on a healthy link", text)

    def test_the_user_guide_says_it_has_not_been_run_live(self):
        text = section(read(USER_GUIDE), "Checking the lab")
        self.assertIn("These host-facing lines have not yet been verified on a live fabric.", text)

    def test_the_api_reference_says_an_edge_covers_about_a_second(self):
        text = section(read(API_DOC), "GET /ndt/get_graph_data")
        self.assertIn("Under Mininet an edge's figure covers about one second and comes in whole "
                      "samples.", text)
        self.assertIn("replaces the edge's figure with it; nothing is averaged across passes",
                      text)
        src = read(COLLECTOR_CPP)
        # The drain runs once a second and divides by the interval it measured...
        self.assertIn("m_stopSignal.waitFor(chrono::seconds(1))", src)
        flat_src = squeeze(src)
        self.assertIn("counter.inputByteCountOnALinkMultiplySampingRate,drainElapsedSeconds);",
                      flat_src)
        self.assertIn("creditHostBoundEgressEdges(drainElapsedSeconds);", flat_src)
        body = squeeze(function_body(read(MONITOR_CPP),
                                     "TopologyAndFlowMonitor::updateLinkInfoLeftLinkBandwidth"))
        self.assertIn("static_cast<double>(accumulatedBytes)*8.0/elapsedSeconds", body)
        # ...and the result replaces the figure: assigned, never added to.
        self.assertIn("edgeProps.linkBandwidthUsage=", body)
        self.assertNotIn("edgeProps.linkBandwidthUsage+=", body)

    def test_the_api_reference_says_the_figure_is_capped_at_the_links_bandwidth(self):
        text = section(read(API_DOC), "GET /ndt/get_graph_data")
        self.assertIn("never above the edge's `link_bandwidth_bps`", text)
        body = squeeze(function_body(read(MONITOR_CPP),
                                     "TopologyAndFlowMonitor::updateLinkInfoLeftLinkBandwidth"))
        # left = 0 when the estimate exceeds the link, and usage = link - left: min(estimate, link).
        self.assertIn("estimatedIn>edgeProps.linkBandwidth?0:edgeProps.linkBandwidth-estimatedIn",
                      body)
        self.assertIn("edgeProps.linkBandwidthUsage=leftIn>edgeProps.linkBandwidth?0:"
                      "edgeProps.linkBandwidth-leftIn;", body)

    def test_the_api_reference_says_what_one_sample_is_worth(self):
        text = section(read(API_DOC), "GET /ndt/get_graph_data")
        self.assertIn("each sample counts as its frame length times the sampling rate, times 8 "
                      "bits, divided by the interval between the two passes", text)
        self.assertIn("one sample is worth its frame length × sampling rate × 8 bits divided by "
                      "that interval (a 1242-byte frame at 1/256 is about 2.5 Mbit/s when the "
                      "interval is one second)", text)
        self.assertNotIn("8 bit/s (a 1242-byte", text)
        self.assertIn("constuint64_tsampledBytes=uint64_t(frameLength)*samplingRate;",
                      squeeze(read(COLLECTOR_CPP)))
        self.assertAlmostEqual(1242 * 256 * 8 / 1e6, 2.5, delta=0.05)

    def test_the_api_reference_says_a_second_without_a_sample_reads_zero(self):
        text = section(read(API_DOC), "GET /ndt/get_graph_data")
        self.assertIn("an edge that was credited no sample in that second reads 0", text)
        src = read(COLLECTOR_CPP)
        # Both drains zero what they paid out, so the next pass starts from nothing.
        egress = squeeze(function_body(src, "FlowLinkUsageCollector::creditHostBoundEgressEdges"))
        self.assertIn("value.inputByteCountOnALinkMultiplySampingRate=0;", egress)
        self.assertGreaterEqual(squeeze(src).count(
            "value.inputByteCountOnALinkMultiplySampingRate=0;"), 2)

    def test_the_api_reference_says_to_average_several_reads(self):
        text = section(read(API_DOC), "GET /ndt/get_graph_data")
        self.assertIn("should average several reads over a few seconds rather than act on one",
                      text)


if __name__ == "__main__":
    unittest.main(verbosity=2)
