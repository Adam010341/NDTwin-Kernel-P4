#!/usr/bin/env python3
"""What an edge's `link_bandwidth_usage_bps` counts: the documents and the code must agree.

[Co-developed with claude code -- Adam]

Three documents tell a user what the number on an edge counts, and the answer depends on where
the sample is taken:

  * doc/2026-01-02_ndt_api.md, section "GET /ndt/get_graph_data": the paragraph "What
    `link_bandwidth_usage_bps` counts depends on where the edge is sampled";
  * doc/2026-01-02_ndt_api.md, section "POST /ndt/get_total_input_traffic_load_passing_a_switch":
    the paragraph "The sum includes the edges from hosts";
  * doc/2026-10-31_p4-app-guide.md, section 6 ("The two sources do not count the same thing")
    and Appendix A ("Because the clone is made at the end of ingress");
  * doc/2026-11-05_user-guide.md, section 4.5: `ndt check` "compares inter-switch links only, on
    the transmit side".

Each of those sentences states a fact about the code. A user who reads "the edge counts what
the switch took into its pipeline" and plans capacity on it is relying on where the clone sits in
a P4 control, not on the sentence. So every check below has two halves, and each fails on its
own: the sentence is still in its section (whitespace and line wrapping do not matter), and the
code still does what the sentence says. When one of them fails, the message names both, because
the fix is to change the other one with it.

The five facts:

  a. cooperative telemetry: the sample is a clone made by the last statement that can run in the
     ingress control (NDTwin's own pipeline, the telemetry library a user's program includes, and
     the worked example that shows how to include it);
  b. link telemetry: the sample is taken by a `tc` filter on the ingress side of the switch's own
     port, on every port of every link-telemetry switch. That a `tc` ingress filter sees a frame
     before the bmv2 process reads it from its socket is how Linux delivers packets, not
     something in this repository, so only the sentence pins that half;
  c. `ndt check` keeps inter-switch edges only, keyed by the sending interface, and reads
     `tx_bytes` from /proc/net/dev;
  d. the per-switch total sums every edge whose destination is the switch, with no other
     condition, so host edges are in it. That the graph holds host-to-switch edges at all is the
     topology loader's business and is not re-checked here;
  e. `telemetry_status` and `last_sample_age_seconds` are computed from when samples arrived,
     never from the bytes they carried.

Nothing here builds, compiles P4 or starts a kernel: the code side is read from the source text
(P4 and C++ with comments and string literals masked before braces are matched), except fact b,
which runs the pure planning function of p4_proxy/mininet/link_telemetry.py on the shipped
4-host model with stub switches, and fact c, which runs the two functions of `ndt check`'s
embedded Python on a made-up graph and /proc/net/dev.

Run:  python3 tests/python/test_docs_what_an_edge_counts.py -v
"""
import ast
import os
import re
import shutil
import sys
import tempfile
import unittest

REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

API_DOC = "doc/2026-01-02_ndt_api.md"
APP_GUIDE = "doc/2026-10-31_p4-app-guide.md"
USER_GUIDE = "doc/2026-11-05_user-guide.md"

SWITCH_P4 = "p4_proxy/p4_src/ndtwin_switch.p4"
TELEMETRY_P4 = "p4_proxy/p4_src/ndtwin_telemetry.p4"
EXAMPLE_P4 = "tools/p4_exercise/tests/fixtures/basic_telemetry/basic_telemetry.p4"
LINK_TELEMETRY = "p4_proxy/mininet/link_telemetry.py"
FOUR_HOST_MODEL = "setting/StaticNetworkTopologyP4_10Switches_4Hosts.json"
NDT = "tools/test_workflow/ndt"
HTTP_SESSION = "src/ndt_core/http/HttpSession.cpp"
COLLECTOR_CPP = "src/ndt_core/collection/FlowLinkUsageCollector.cpp"
COLLECTOR_HPP = "include/ndt_core/collection/FlowLinkUsageCollector.hpp"

# Where each sentence lives: (document, a text unique to its section heading, a text unique to
# its paragraph inside that section).
API_EDGE = (API_DOC, "GET /ndt/get_graph_data",
            "What `link_bandwidth_usage_bps` counts depends on where the edge is sampled.")
API_TOTAL = (API_DOC, "POST /ndt/get_total_input_traffic_load_passing_a_switch",
             "The sum includes the edges from hosts.")
GUIDE_SOURCES = (APP_GUIDE, "Who programs the switches, and telemetry",
                 "The two sources do not count the same thing")
GUIDE_APPENDIX = (APP_GUIDE, "Cooperative telemetry",
                  "Because the clone is made at the end of ingress")
USER_CHECK = (USER_GUIDE, "Checking the lab", "It compares inter-switch links only")


def read(rel):
    with open(os.path.join(REPO, rel), encoding="utf-8") as fh:
        return fh.read()


def both_sides(sentence, code, problem):
    """The failure message: which sentence, which code, and that they move together."""
    doc, heading, lead = sentence
    return ("%s\n  sentence: %s, section %r, paragraph %r\n  code:     %s\n"
            "The sentence and the code state the same fact; change one with the other."
            % (problem, doc, heading, lead, code))


# --- the document side ------------------------------------------------------------------------

def flat(text):
    """Whitespace collapsed and bold markers dropped, so re-wrapping or re-emphasis is no change."""
    return " ".join(text.replace("**", "").split())


def section(text, heading):
    """The markdown section whose heading line contains `heading`, up to the next heading of the
    same or a higher level. Raises ValueError unless exactly one heading matches."""
    lines = text.splitlines()
    hits = [i for i, line in enumerate(lines)
            if re.match(r"#{1,6} ", line) and heading in line]
    if len(hits) != 1:
        raise ValueError("%d headings contain %r, not 1" % (len(hits), heading))
    start = hits[0]
    level = len(lines[start]) - len(lines[start].lstrip("#"))
    end = len(lines)
    for j in range(start + 1, len(lines)):
        m = re.match(r"(#{1,6}) ", lines[j])
        if m and len(m.group(1)) <= level:
            end = j
            break
    return "\n".join(lines[start:end])


def paragraph(sentence):
    """The flattened paragraph of `sentence`'s section that holds its lead text."""
    doc, heading, lead = sentence
    body = section(read(doc), heading)
    found = [flat(p) for p in re.split(r"\n\s*\n", body) if flat(lead) in flat(p)]
    if len(found) != 1:
        raise ValueError("%d paragraphs hold the lead text, not 1" % len(found))
    return found[0]


class DocumentCase(unittest.TestCase):

    def assert_says(self, sentence, code, phrases, where=None):
        try:
            text = where if where is not None else paragraph(sentence)
        except ValueError as exc:
            self.fail(both_sides(sentence, code, "the paragraph cannot be found: %s" % exc))
        missing = [p for p in phrases if flat(p) not in text]
        if missing:
            self.fail(both_sides(sentence, code,
                                 "the document no longer says: %s" % "; ".join(map(repr, missing))))


# --- the code side: C-family source with comments and literals masked -------------------------

def mask(src):
    """(code, skeleton), both the length of `src` with newlines kept. In `code` comments are
    blanked; in `skeleton` the insides of string and character literals (raw strings included)
    are blanked as well, so braces and parentheses can be matched on it and the text read back
    from `code` at the same offsets."""
    code, skel = list(src), list(src)
    i, n = 0, len(src)

    def blank(a, b, both):
        for k in range(a, b):
            if src[k] != "\n":
                skel[k] = " "
                if both:
                    code[k] = " "

    while i < n:
        c = src[i]
        if src.startswith("//", i):
            j = src.find("\n", i)
            j = n if j < 0 else j
            blank(i, j, True)
            i = j
        elif src.startswith("/*", i):
            j = src.find("*/", i + 2)
            j = n if j < 0 else j + 2
            blank(i, j, True)
            i = j
        elif c == "R" and src.startswith('R"', i) and (i == 0 or not (src[i - 1].isalnum()
                                                                      or src[i - 1] == "_")):
            open_paren = src.find("(", i + 2)
            delim = src[i + 2:open_paren]
            close = src.find(")" + delim + '"', open_paren)
            j = n if close < 0 else close + len(delim) + 2
            blank(open_paren + 1, j - len(delim) - 2, False)
            i = j
        elif c in "\"'":
            j = i + 1
            while j < n and src[j] != c and src[j] != "\n":
                j += 2 if src[j] == "\\" else 1
            blank(i + 1, j, False)
            i = j + 1
        else:
            i += 1
    return "".join(code), "".join(skel)


def match_close(skel, at):
    """Index of the bracket that closes the one at `at`."""
    pairs = {"{": "}", "(": ")"}
    opener, closer = skel[at], pairs[skel[at]]
    depth = 0
    for k in range(at, len(skel)):
        if skel[k] == opener:
            depth += 1
        elif skel[k] == closer:
            depth -= 1
            if depth == 0:
                return k
    raise ValueError("unbalanced %r at offset %d" % (opener, at))


def block_after(code, skel, start):
    """(begin, end) of the `{...}` body that starts at the first `{` at or after `start`,
    exclusive of the braces themselves."""
    brace = skel.index("{", start)
    return brace + 1, match_close(skel, brace)


def find_one(pattern, text, what):
    hits = list(re.finditer(pattern, text))
    if len(hits) != 1:
        raise ValueError("%s: %d matches, not 1" % (what, len(hits)))
    return hits[0]


def apply_body(rel, control):
    """(code, skeleton, begin, end) of the `apply { ... }` block of P4 control `control`."""
    code, skel = mask(read(rel))
    head = find_one(r"\bcontrol\s+%s\s*\(" % re.escape(control), code, "control " + control)
    params_end = match_close(skel, head.end() - 1)
    begin, end = block_after(code, skel, params_end)
    depth, top_level = 0, []
    for m in re.finditer(r"[{}]|\bapply\s*\{", skel[begin:end]):
        tok = m.group(0)
        if tok == "{":
            depth += 1
        elif tok == "}":
            depth -= 1
        else:
            if depth == 0:
                top_level.append(begin + m.start())
            depth += 1
    if len(top_level) != 1:
        raise ValueError("control %s has %d apply blocks" % (control, len(top_level)))
    a_begin, a_end = block_after(code, skel, top_level[0])
    return code, skel, a_begin, a_end


def nothing_runs_after(rel, control, call):
    """None when `call(...)` occurs once in `control`'s apply block and only closing braces
    follow it there; otherwise what is wrong."""
    code, skel, begin, end = apply_body(rel, control)
    hits = [m for m in re.finditer(call, code[begin:end])]
    if len(hits) != 1:
        return "%s occurs %d times in %s's apply block, not once" % (call, len(hits), control)
    paren = skel.index("(", begin + hits[0].start())
    semicolon = skel.index(";", match_close(skel, paren))
    tail = skel[semicolon + 1:end]
    if not re.fullmatch(r"[\s}]*", tail):
        return ("in %s's apply block something can run after %s: %r"
                % (control, call, " ".join(code[semicolon + 1:end].split())[:200]))
    return None


def cpp_function_body(rel, qualified_name):
    """(code, skeleton) of the body of the one definition of `qualified_name` in `rel`."""
    code, skel = mask(read(rel))
    head = find_one(r"\b%s\s*\(" % re.escape(qualified_name), code, qualified_name)
    params_end = match_close(skel, head.end() - 1)
    begin, end = block_after(code, skel, params_end)
    return code[begin:end], skel[begin:end]


def squeeze(text):
    return re.sub(r"\s+", "", text)


# --- a. cooperative telemetry: the clone is the last thing ingress does ------------------------

COOPERATIVE_CODE = ("%s MyIngress apply (NDTwin's own pipeline), %s NdtwinTelemetrySample "
                    "apply (the library), %s MyIngress apply (the worked example)"
                    % (SWITCH_P4, TELEMETRY_P4, EXAMPLE_P4))
CLONE = r"\bclone_preserving_field_list\s*\(\s*CloneType\.I2E\b"


class CooperativeSamplesAreTakenAtTheEndOfIngress(DocumentCase):
    """An edge into a switch on cooperative telemetry counts what that switch's pipeline took in,
    because the sample is cloned after everything else ingress does."""

    def test_ndtwins_own_pipeline_clones_last_in_ingress(self):
        problem = nothing_runs_after(SWITCH_P4, "MyIngress", CLONE)
        if problem:
            self.fail(both_sides(API_EDGE, COOPERATIVE_CODE, problem))

    def test_the_telemetry_library_clones_last_in_its_control(self):
        problem = nothing_runs_after(TELEMETRY_P4, "NdtwinTelemetrySample", CLONE)
        if problem:
            self.fail(both_sides(GUIDE_APPENDIX, COOPERATIVE_CODE, problem))

    def test_the_worked_example_applies_the_sampler_last_in_ingress(self):
        problem = nothing_runs_after(EXAMPLE_P4, "MyIngress", r"\bndtwin_sample\s*\.\s*apply\s*\(")
        if problem:
            self.fail(both_sides(GUIDE_APPENDIX, COOPERATIVE_CODE, problem))

    def test_the_api_reference_says_cooperative_counts_what_the_pipeline_took_in(self):
        self.assert_says(API_EDGE, COOPERATIVE_CODE, [
            "With `cooperative` telemetry those samples are drawn at the end of the switch's "
            "ingress control, so the edge counts what the switch took into its pipeline",
            "packets bmv2 could not read because it was at its packet-rate limit are never "
            "sampled",
        ])

    def test_the_app_guide_section_6_says_both_sources(self):
        self.assert_says(GUIDE_SOURCES, COOPERATIVE_CODE + "; " + LINK_CODE, [
            "an edge into the switch counts what the switch took into its pipeline under "
            "`cooperative`",
            "and what arrived at the switch-side port under `link`",
        ])

    def test_the_app_guide_appendix_says_the_clone_is_made_at_the_end_of_ingress(self):
        self.assert_says(GUIDE_APPENDIX, COOPERATIVE_CODE, [
            "Because the clone is made at the end of ingress, packets the switch could not read "
            "never reach it",
            "under overload an edge into the switch counts what the switch took in, not what the "
            "link carried, where link telemetry counts what arrived",
        ])


# --- b. link telemetry: a tc ingress filter on the switch's own port ---------------------------

LINK_CODE = ("%s plan() and _commands(): a `tc filter ... ingress matchall action sample` on "
             "every port of every link-telemetry switch" % LINK_TELEMETRY)


class StubIntf:
    def __init__(self, name):
        self.name = name


class StubSwitch:
    """A Mininet switch, reduced to what link_telemetry.plan() reads off one."""

    def __init__(self, name, dpid, ports):
        self.name = name
        self.device_id = dpid
        self.intfs = {port: StubIntf("%s-eth%d" % (name, port)) for port in ports}
        self.inNamespace = False


class LinkSamplesAreTakenAtTheSwitchPort(DocumentCase):
    """An edge into a switch on link telemetry counts what arrived at the switch's port, because
    the sample is taken by `tc` on that port's ingress, outside the switch program."""

    def test_every_port_of_a_link_switch_gets_a_tc_ingress_sample_filter(self):
        mininet_dir = os.path.join(REPO, "p4_proxy", "mininet")
        saved_path, saved_flag = list(sys.path), sys.dont_write_bytecode
        sys.dont_write_bytecode = True
        sys.path.insert(0, mininet_dir)
        tmp = tempfile.mkdtemp(prefix="ndtwin_edge_counts_")
        try:
            import app_package
            import link_telemetry
            import topo_from_json
            model = topo_from_json.load(os.path.join(REPO, FOUR_HOST_MODEL))
            ports = {}
            for a, ap, b, bp in topo_from_json.switch_links(model):
                ports.setdefault(a, set()).add(ap)
                ports.setdefault(b, set()).add(bp)
            for _name, dpid, port in topo_from_json.host_links(model):
                ports.setdefault(dpid, set()).add(port)
            switches = [StubSwitch(name, dpid, sorted(ports.get(dpid, ())))
                        for dpid, name in topo_from_json.switches(model)]
            names = sorted(i.name for s in switches for i in s.intfs.values())
            knob = os.path.join(tmp, "telemetry_override")
            with open(knob, "w") as fh:
                fh.write("link\n")
            plan = link_telemetry.plan(app_package.baseline(), model, switches, knob_path=knob,
                                       ifindex_of=lambda name, sys_root=None:
                                       1000 + names.index(name))
        finally:
            sys.path[:] = saved_path
            sys.dont_write_bytecode = saved_flag
            shutil.rmtree(tmp, True)

        self.assertTrue(switches, "the shipped model has no switches")
        commands = {tuple(c) for c in plan.commands}
        missing = []
        for switch in switches:
            for port, intf in sorted(switch.intfs.items()):
                want = ("tc", "filter", "add", "dev", intf.name, "ingress", "matchall",
                        "action", "sample")
                if not any(c[:len(want)] == want for c in commands):
                    missing.append("%s port %d (%s)" % (switch.name, port, intf.name))
        if missing:
            self.fail(both_sides(API_EDGE, LINK_CODE,
                                 "no tc ingress sample filter on: %s" % ", ".join(missing[:8])))

    def test_the_api_reference_says_link_counts_what_arrived_at_the_port(self):
        self.assert_says(API_EDGE, LINK_CODE, [
            "With `link` telemetry the samples are taken by `tc` on the switch-side port before "
            "bmv2 reads the packet, so the edge counts what arrived there",
        ])


# --- c. ndt check: inter-switch edges, transmit side -------------------------------------------

CHECK_CODE = ("%s cmd_check, its embedded Python: twin_rates() keeps edges with both ends in "
              "the switch set, keyed by the sending interface; netdev() reads tx_bytes" % NDT)


def ndt_check_program():
    """The Python program `ndt check` runs, as source text."""
    text = read(NDT)
    start = find_one(r"(?m)^cmd_check\(\)\s*\{", text, "cmd_check").end()
    nxt = re.search(r"(?m)^[A-Za-z_][A-Za-z0-9_]*\(\)\s*\{", text[start:])
    stop = start + nxt.start() if nxt else len(text)
    heredoc = find_one(r"<<\s*'PY'\n", text[start:stop], "cmd_check's python heredoc")
    body_start = start + heredoc.end()
    body_end = find_one(r"(?m)^PY$", text[body_start:stop], "end of cmd_check's heredoc").start()
    return text[body_start:body_start + body_end]


def ndt_check_functions(fake_proc_net_dev):
    """twin_rates and netdev from `ndt check`, compiled on their own, with /proc/net/dev
    replaced by `fake_proc_net_dev`."""
    tree = ast.parse(ndt_check_program())
    keep = [node for node in tree.body
            if (isinstance(node, ast.FunctionDef) and node.name in ("twin_rates", "netdev"))
            or (isinstance(node, ast.Assign)
                and any(isinstance(t, ast.Name) and t.id == "IFACE" for t in node.targets))]
    names = sorted(getattr(n, "name", "IFACE") for n in keep)
    if names != ["IFACE", "netdev", "twin_rates"]:
        raise ValueError("expected IFACE, netdev and twin_rates; found %s" % names)

    def fake_open(path, *args, **kwargs):
        if path != "/proc/net/dev":
            raise AssertionError("ndt check opened %r" % path)
        return iter(fake_proc_net_dev.splitlines(True))

    namespace = {"re": re, "open": fake_open, "SW": set()}
    exec(compile(ast.Module(body=keep, type_ignores=[]), NDT, "exec"), namespace)
    return namespace


PROC_NET_DEV = (
    "Inter-|   Receive                                                |  Transmit\n"
    " face |bytes    packets errs drop fifo frame compressed multicast|bytes    packets errs "
    "drop fifo colls carrier compressed\n"
    "    lo:     5 1 0 0 0 0 0 0      5 1 0 0 0 0 0 0\n"
    "s1-eth1:  111 1 0 0 0 0 0 0    901 2 0 0 0 0 0 0\n"
    "s1-eth3:  222 1 0 0 0 0 0 0    903 2 0 0 0 0 0 0\n"
    "s2-eth1:  333 1 0 0 0 0 0 0    921 2 0 0 0 0 0 0\n"
)


class NdtCheckComparesInterSwitchTransmit(DocumentCase):
    """`ndt check` says nothing about a host's link, because it compares only inter-switch
    edges, and it compares the sender's transmit counter."""

    def test_only_inter_switch_edges_keyed_by_the_sending_interface(self):
        ns = ndt_check_functions(PROC_NET_DEV)
        ns["SW"] = {1, 2}
        graph = {"edges": [
            {"src_dpid": 1, "src_interface": 1, "dst_dpid": 2, "dst_interface": 1,
             "link_bandwidth_usage_bps": 10},
            {"src_dpid": 2, "src_interface": 1, "dst_dpid": 1, "dst_interface": 1,
             "link_bandwidth_usage_bps": 20},
            {"src_dpid": 0, "src_interface": 0, "dst_dpid": 1, "dst_interface": 3,
             "link_bandwidth_usage_bps": 30},
            {"src_dpid": 1, "src_interface": 3, "dst_dpid": 0, "dst_interface": 0,
             "link_bandwidth_usage_bps": 40},
        ]}
        got = ns["twin_rates"](graph)
        if got != {"s1-eth1": 10, "s2-eth1": 20}:
            self.fail(both_sides(USER_CHECK, CHECK_CODE,
                                 "twin_rates() on two inter-switch and two host edges gave %r"
                                 % (got,)))

    def test_ground_truth_is_the_transmit_byte_counter(self):
        got = ndt_check_functions(PROC_NET_DEV)["netdev"]()
        if got != {"s1-eth1": 901, "s1-eth3": 903, "s2-eth1": 921}:
            self.fail(both_sides(USER_CHECK, CHECK_CODE,
                                 "netdev() read %r, not the tx_bytes column" % (got,)))

    def test_the_user_guide_says_inter_switch_and_transmit_side(self):
        self.assert_says(USER_CHECK, CHECK_CODE, [
            "It compares inter-switch links only, on the transmit side (`tx_bytes` of the "
            "sending interface)",
            "host-facing ports are not compared",
        ])


# --- d. the per-switch total: every edge into the switch -------------------------------------

TOTAL_ROUTE = "/ndt/get_total_input_traffic_load_passing_a_switch"
TOTAL_CODE = ("%s, the handler %s is routed to: the scan over boost::edges adds an edge's "
              "linkBandwidthUsage under the one condition e.dstDpid == dpid"
              % (HTTP_SESSION, TOTAL_ROUTE))


class PerSwitchTotalIncludesHostEdges(DocumentCase):
    """The per-switch total includes what hosts send in, so on cooperative telemetry it inherits
    what those edges count."""

    def test_the_handler_sums_every_edge_whose_destination_is_the_switch(self):
        code, skel = mask(read(HTTP_SESSION))
        route = find_one(r'"%s"' % re.escape(TOTAL_ROUTE), code, "route " + TOTAL_ROUTE)
        handler = re.compile(r"\b(handle\w+)\s*\(").search(code, route.end())
        self.assertIsNotNone(handler, both_sides(API_TOTAL, TOTAL_CODE, "no handler routed"))
        body, bskel = cpp_function_body(HTTP_SESSION, "HttpSession::" + handler.group(1))
        loop = find_one(r"\bfor\s*\(", bskel, "for loops in " + handler.group(1))
        header_end = match_close(bskel, loop.end() - 1)
        if "boost::edges" not in body[loop.end():header_end]:
            self.fail(both_sides(API_TOTAL, TOTAL_CODE, "the loop is not over boost::edges"))
        begin, end = block_after(body, bskel, header_end)
        loop_code, loop_skel = body[begin:end], bskel[begin:end]
        conditions = []
        for m in re.finditer(r"\bif\s*\(", loop_skel):
            close = match_close(loop_skel, m.end() - 1)
            conditions.append(" ".join(loop_code[m.end():close].split()))
        problems = []
        if conditions != ["e.dstDpid == dpid"]:
            problems.append("the scan's conditions are %r, not ['e.dstDpid == dpid']"
                            % conditions)
        if re.search(r"\b(continue|break|return)\b", loop_skel):
            problems.append("the scan can skip an edge (continue/break/return)")
        if "totalLoad+=e.linkBandwidthUsage;" not in squeeze(loop_code):
            problems.append("the scan no longer adds e.linkBandwidthUsage to totalLoad")
        if '{"total_input_traffic_load_bps",totalLoad}' not in squeeze(body):
            problems.append("total_input_traffic_load_bps is no longer totalLoad")
        if problems:
            self.fail(both_sides(API_TOTAL, TOTAL_CODE, "; ".join(problems)))

    def test_the_api_reference_says_host_edges_are_in_the_sum(self):
        self.assert_says(API_TOTAL, TOTAL_CODE, [
            "The sum includes the edges from hosts.",
            "On a switch with `cooperative` telemetry such an edge counts what the switch took "
            "into its pipeline, not what arrived at the port",
        ])
        try:
            whole = flat(section(read(API_DOC), API_TOTAL[1]))
        except ValueError as exc:
            self.fail(both_sides(API_TOTAL, TOTAL_CODE, str(exc)))
        self.assert_says(API_TOTAL, TOTAL_CODE, [
            "It sums link_bandwidth_usage_bps for all edges whose destination DPID equals the "
            "provided dpid",
        ], where=whole)


# --- e. telemetry_status says samples arrive, not what they count ------------------------------

STATUS_CODE = ("%s classifyTelemetry (its inputs), %s telemetryStatusFor (what it reads), %s "
               "handleGetGraphData (where the two edge fields come from)"
               % (COLLECTOR_HPP, COLLECTOR_CPP, HTTP_SESSION))


class TelemetryStatusIsAboutArrival(DocumentCase):
    """A `"live"` status with a small age says samples are arriving; it cannot say the figure
    counts what the link carried, because it is computed from arrival times only."""

    def test_the_status_decision_takes_times_only(self):
        code, skel = mask(read(COLLECTOR_HPP))
        decl = find_one(r"\bclassifyTelemetry\s*\(", code, "classifyTelemetry declaration")
        params = code[decl.end():match_close(skel, decl.end() - 1)]
        bad = [" ".join(p.split()) for p in params.split(",")
               if not re.search(r"(Millis|Seconds)\s*(=.*)?$", p.strip())]
        if bad or not params.strip():
            self.fail(both_sides(API_EDGE, STATUS_CODE,
                                 "classifyTelemetry takes something other than a time: %r"
                                 % (bad or params,)))

    def test_the_status_lookup_reads_arrival_times_only(self):
        body, _skel = cpp_function_body(COLLECTOR_CPP, "FlowLinkUsageCollector::telemetryStatusFor")
        fields = set(re.findall(r"\bsecond\s*\.\s*(\w+)", body))
        members = set(re.findall(r"\bm_\w+", body))
        problems = []
        if not fields or any(not re.search(r"Timestamp|Millis", f) for f in fields):
            problems.append("it reads %s from the per-port record" % sorted(fields))
        extra = members - {"m_counterReportsMutex", "m_counterReports",
                           "m_lastSampleFromAgentMillis"}
        if extra:
            problems.append("it reads %s as well" % sorted(extra))
        if "returnclassifyTelemetry(" not in squeeze(body):
            problems.append("its answer is not classifyTelemetry's")
        whole = squeeze(mask(read(COLLECTOR_CPP))[0])
        if "m_lastSampleFromAgentMillis[agentIp]=sampleAt;" not in whole:
            problems.append("the per-agent time is no longer set when a sample arrives")
        if problems:
            self.fail(both_sides(API_EDGE, STATUS_CODE, "; ".join(problems)))

    def test_the_edge_fields_come_from_that_lookup(self):
        body, _skel = cpp_function_body(HTTP_SESSION, "HttpSession::handleGetGraphData")
        flat_body = squeeze(body)
        want = ["telemetry=m_flowLinkUsageCollector->telemetryStatusFor(",
                '{"telemetry_status",telemetry.status}',
                '{"last_sample_age_seconds",telemetry.lastSampleAgeSeconds}']
        missing = [w for w in want if w not in flat_body]
        if missing:
            self.fail(both_sides(API_EDGE, STATUS_CODE,
                                 "handleGetGraphData no longer has %s" % missing))

    def test_the_api_reference_says_status_is_about_arrival(self):
        self.assert_says(API_EDGE, STATUS_CODE, [
            "The edge's `telemetry_status` and `last_sample_age_seconds` stay `\"live\"` and "
            "small in both cases: they say samples are arriving, not what the figure counts",
        ])


# --- the measurement the API reference quotes --------------------------------------------------

class TheApiParagraphKeepsItsMeasurement(DocumentCase):
    """The figures are a dated record of one run; only their presence is checked."""

    def test_the_measured_figures_and_their_date_are_there(self):
        self.assert_says(API_EDGE, "the measurement the paragraph reports (no code side)", [
            "is credited from the samples that switch's side of the link produces",
            "2026-11-15",
            "4.2 Mbit/s",
            "82.8 Mbit/s",
        ])


if __name__ == "__main__":
    unittest.main(verbosity=2)
