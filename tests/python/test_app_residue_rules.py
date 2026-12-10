#!/usr/bin/env python3
"""Which flow entries can `ndt apps stop` / `ndt apps orphans` NOT rule out as an app's residue?

[Co-developed with claude code -- Adam]

FIXED-ISSUES G-12, measured 2026-09-05 (R6, 1/1, OVS). An app that took a lock, installed a
rule and was then killed by pid left both behind, and every cleanliness verb went green over
them: `ndt apps orphans` answered `ok  no untracked app processes` rc 0 and `ndt status
--check` answered rc 0. Neither was broken -- they look at PROCESSES. Nothing looked at what a
process had changed and left. The decision: list it, do not delete it.

The subject here is `suspect_rules`, the pure half of `residue_rule_lines` in
tools/test_workflow/ndt, extracted verbatim from between its BEGIN/END markers and driven with
FAKE kernel responses -- the real one needs a fabric, a kernel on :8000 and traffic.

🔴 HOW GOOD IS THE ATTRIBUTION, and the reason these cases are shaped the way they are: there
is nothing to attribute WITH. Flow entries carry `cookie`, and it is 0 --
src/ndt_core/collection/Classifier.cpp:229 says "Many hardware switches export cookie=0 for all
rules, so cookie cannot be used as identity", and p4_proxy/proxy_agent/ryu_flow_stats.py:181
writes the constant 0 into every synthesised row. The lock has no owner ON PURPOSE
(LockManager.hpp: the lease id "is deliberately not an owner field"). So the only discriminator
is TIME, and time cannot separate two callers that overlapped. Every case below is therefore a
case about a WINDOW, and `test_two_apps_that_overlapped_get_the_same_rule` pins the limit
rather than hiding it.

🔴 THREE DIRECTIONS, because "list more" has two obvious wrong answers:
  * a selector that returns EVERY rule passes every "is the residue listed" case and buries it
    under the fabric's own baseline -- `test_the_baseline_fabric_is_excluded` is that case;
  * a selector that returns NOTHING passes every "is the baseline excluded" case --
    `test_a_rule_installed_inside_the_window_is_listed` is that one;
  * a selector that silently drops a rule it cannot date reports a clean network it never
    looked at, which is G-12's own failure shape in a new place --
    `test_a_rule_with_no_duration_is_listed_as_unknown_not_dropped`.

    python3 tests/python/test_app_residue_rules.py
    NDT_UNDER_TEST=/tmp/x/ndt python3 tests/python/test_app_residue_rules.py
"""
import json
import os
import re
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))
NDT = os.environ.get("NDT_UNDER_TEST", os.path.join(REPO, "tools", "test_workflow", "ndt"))

MARKERS = re.compile(
    r"# --- BEGIN residue_rules.*?\n(.*?)# --- END residue_rules ---", re.S)


def load_region():
    """Everything between the markers, lifted out of `ndt`.

    Extraction rather than import because the code lives inside a heredoc in a bash script:
    the alternative is a second copy of it here, and a second copy is the thing that goes
    stale while both halves stay green.
    """
    with open(NDT) as fh:
        text = fh.read()
    m = MARKERS.search(text)
    if not m:
        raise AssertionError(
            "the residue_rules markers are not in %s -- the gate cannot see the subject" % NDT)
    ns = {}
    exec(compile(m.group(1), "<residue_rules from ndt>", "exec"), ns)
    for want in ("suspect_rules", "window_blindspot"):
        if want not in ns:
            raise AssertionError("%s is not defined inside the markers" % want)
    return ns


def load_suspect_rules():
    return load_region()["suspect_rules"]


NOW = 1_757_000_000          # the wall clock the fake kernel answers were taken at
APP_STARTED = NOW - 600      # the app ran for the last ten minutes


def flow(duration_sec, dpid=2, priority=96, actions=None, match=None, table_id=0):
    """One row in the shape /ndt/get_switch_openflow_table_entries really returns.

    Field names and types copied from doc/2026-01-02_ndt_api.md section 5, including the
    `cookie: 0` that is the reason none of this can be attributed properly.
    """
    row = {
        "actions": actions if actions is not None else ["OUTPUT:2"],
        "byte_count": 0,
        "cookie": 0,
        "duration_nsec": 91000000,
        "flags": 0,
        "hard_timeout": 0,
        "idle_timeout": 0,
        "length": 96,
        "match": match if match is not None else {"dl_type": 2048, "nw_dst": "10.0.0.3"},
        "packet_count": 0,
        "priority": priority,
        "table_id": table_id,
    }
    if duration_sec is not None:
        row["duration_sec"] = duration_sec
    return (dpid, row)


def entries(*rows):
    """Group (dpid, row) pairs into the per-switch envelope the endpoint wraps them in."""
    by_dpid = {}
    for dpid, row in rows:
        by_dpid.setdefault(dpid, []).append(row)
    return [{"dpid": d, "flows": {str(d): rs}} for d, rs in sorted(by_dpid.items())]


# --- the P4 proxy's rule clock (GET /p4/rule_clock, doc/2026-01-02_ndt_api.md) ------------------
# [Co-developed with claude code -- Adam]
# Times are CLOCK_MONOTONIC seconds. ndt read its own clock at M0 before the request and at M1
# after it; the proxy answered mono_now between the two, on the same host in the same boot.
M0, M1 = 5000.0, 5000.4
BOOT = "boot-a"


def ctx(code="200", m0=M0, m1=M1, boot=BOOT):
    """The report's readings, as residue_report hands them to residue_rule_lines."""
    return "%s %s %s %s" % (code, m0, m1, boot)


def p4entry(first_at, writer="api", content_at=None, table="MyIngress.ipv4_lpm",
            dst="10.0.0.2", priority=0, out=2, shown=True):
    """One entry of the rule clock: the raw P4 key and the form GET /stats/flow shows."""
    return {"table": table, "priority": priority,
            "match": {"hdr.ipv4.dstAddr": {"type": "lpm", "value": dst, "prefix_len": 32}},
            "shown": ({"priority": priority, "match": {"dl_type": 2048, "nw_dst": dst},
                       "actions": ["OUTPUT:%d" % out]} if shown else None),
            "first_at": first_at, "content_at": content_at, "writer": writer}


def p4switch(*ents, **kw):
    sw = {"pipeline_ndtwin": True, "read_ok": True, "read_error": None, "read_mono": M0 + 0.1,
          "complete": True, "complete_why": None, "replay_restored": None,
          "unrendered_entries": 0,
          "undated_rows": sum(1 for e in ents if e["first_at"] is None),
          "entries": list(ents)}
    sw.update(kw)
    return sw


def clock(switches, **kw):
    """A rule clock body; switches = {dpid: p4switch(...)}."""
    body = {"v": 1, "host_boot_id": BOOT, "proxy_boot_id": "proxy-1", "boot_mono": 100.0,
            "mono_now": M0 + 0.2, "api_writes_in_flight": 0,
            "switches": {str(d): s for d, s in switches.items()}}
    body.update(kw)
    return json.dumps(body)


def kernel_of(switches, extra=()):
    """The kernel's table for those switches: one row per shown entry, aged 9000 s (the
    kernel's duration is never read on P4), plus `extra` (dpid, row) pairs."""
    rows = []
    for d, sw in switches.items():
        for en in sw["entries"]:
            if en.get("shown"):
                _, row = flow(9000, dpid=d, priority=en["shown"]["priority"],
                              actions=en["shown"]["actions"], match=en["shown"]["match"])
                rows.append((d, row))
    rows.extend(extra)
    return entries(*rows)


LIVE = "live %.1f" % (M0 - 600)                       # an app that started 600 s ago, running
REC = "rec 4000.0 4500.0 pending %s" % BOOT          # a stop's record, same boot, tail pending
REC_CLOSED = "rec 4000.0 4500.0 closed %s" % BOOT    # ... whose writes were seen to drain


class SuspectRules(unittest.TestCase):
    def setUp(self):
        self.suspect_rules = load_suspect_rules()

    def run_it(self, data, started=APP_STARTED, now=NOW):
        return self.suspect_rules(data, started, now)

    # --- the finding itself ---------------------------------------------------------------

    def test_a_rule_installed_inside_the_window_is_listed(self):
        """G-12's own residue: s2, pri 96, ["OUTPUT:2"], installed while the app was alive."""
        out = self.run_it(entries(flow(300)))
        self.assertEqual(1, len(out), out)
        self.assertIn("dpid=2", out[0])
        self.assertIn("pri=96", out[0])
        self.assertIn('"OUTPUT:2"', out[0])
        self.assertIn("installed 5m00s ago", out[0])

    def test_the_baseline_fabric_is_excluded(self):
        """🔴 The direction that makes the report readable at all.

        `ndt up` installs the fabric's own routing rules, and on a 128-host fabric that is
        thousands of them. A selector that returns everything satisfies every case above and
        buries the one rule that matters.
        """
        out = self.run_it(entries(
            flow(300, priority=96),                       # the app's
            flow(9000, priority=10, dpid=1),              # installed at `ndt up`, long before
            flow(9000, priority=0, dpid=1),
            flow(9000, priority=65535, dpid=1),
        ))
        self.assertEqual(1, len(out), out)
        self.assertIn("pri=96", out[0])

    def test_a_rule_installed_one_second_before_the_window_is_excluded(self):
        out = self.run_it(entries(flow(601)))
        self.assertEqual([], out)

    def test_a_rule_installed_exactly_at_the_window_edge_is_kept(self):
        """Inclusive at the start: the app's very first write must not fall through the seam."""
        out = self.run_it(entries(flow(600)))
        self.assertEqual(1, len(out), out)

    # --- "could not tell" is not "not there" ----------------------------------------------

    def test_a_rule_with_no_duration_is_listed_as_unknown_not_dropped(self):
        """🔴 G-12's failure shape in a new place, and the one a tidy implementation invites.

        A rule that does not say how old it is can be placed neither inside nor outside the
        window. Dropping it produces a shorter, cleaner report that has silently stopped
        looking -- exactly what `ndt apps orphans` was doing over the residue in the first
        place.
        """
        out = self.run_it(entries(flow(None)))
        self.assertEqual(1, len(out), out)
        self.assertIn("age=UNKNOWN", out[0])
        self.assertIn("neither inside nor outside", out[0])

    def test_a_non_integer_duration_is_unknown_rather_than_believed(self):
        dpid, row = flow(300)
        row["duration_sec"] = "300"
        self.assertIn("age=UNKNOWN", self.run_it(entries((dpid, row)))[0])

    def test_a_boolean_duration_is_not_read_as_a_number(self):
        """bool is an int in Python; True would otherwise date a rule to one second ago."""
        dpid, row = flow(300)
        row["duration_sec"] = True
        self.assertIn("age=UNKNOWN", self.run_it(entries((dpid, row)))[0])

    def test_a_negative_duration_is_unknown(self):
        dpid, row = flow(300)
        row["duration_sec"] = -5
        self.assertIn("age=UNKNOWN", self.run_it(entries((dpid, row)))[0])

    def test_unknown_age_rules_are_listed_after_the_dated_ones(self):
        out = self.run_it(entries(flow(300), flow(None, dpid=3)))
        self.assertEqual(2, len(out), out)
        self.assertIn("installed", out[0])
        self.assertIn("age=UNKNOWN", out[1])

    # --- the limit of the method, pinned rather than hidden --------------------------------

    def test_two_apps_that_overlapped_get_the_same_rule(self):
        """🔴 The precision ceiling, asserted so nobody reads the output as attribution.

        Two windows that both contain the install produce the same line. With no cookie and no
        owner there is no way to do better, and the report says SUSPECTED for this reason.
        """
        data = entries(flow(300))
        self.assertEqual(1, len(self.run_it(data, started=NOW - 600)))
        self.assertEqual(1, len(self.run_it(data, started=NOW - 400)))

    def test_a_rule_installed_by_anyone_in_the_window_is_listed(self):
        """A curl by hand looks exactly like an app's write. It is listed, and that is honest."""
        out = self.run_it(entries(flow(120, dpid=7, priority=42,
                                       actions=["OUTPUT:3"], match={"in_port": 1})))
        self.assertEqual(1, len(out), out)
        self.assertIn("dpid=7", out[0])

    # --- shapes the endpoint really produces ----------------------------------------------

    def test_no_switches_at_all_is_empty_not_an_error(self):
        self.assertEqual([], self.run_it([]))
        self.assertEqual([], self.run_it(None))

    def test_a_switch_with_no_flows_key_is_skipped(self):
        self.assertEqual([], self.run_it([{"dpid": 1}]))

    def test_a_switch_whose_flow_list_is_null_is_skipped(self):
        self.assertEqual([], self.run_it([{"dpid": 1, "flows": {"1": None}}]))

    def test_every_switch_is_walked_not_just_the_first(self):
        out = self.run_it(entries(flow(100, dpid=1), flow(100, dpid=2), flow(100, dpid=3)))
        self.assertEqual(3, len(out), out)
        self.assertEqual(["dpid=1", "dpid=2", "dpid=3"],
                         [l.split()[0] for l in out])

    def test_rules_on_one_switch_are_ordered_by_priority_descending(self):
        out = self.run_it(entries(flow(100, priority=10), flow(100, priority=99),
                                  flow(100, priority=50)))
        self.assertEqual(["pri=99", "pri=50", "pri=10"], [l.split()[2] for l in out])

    def test_the_match_and_actions_are_printed_verbatim_enough_to_delete_by(self):
        """The line has to carry what /ndt/delete_flow_entry needs: dpid, priority, match."""
        out = self.run_it(entries(flow(100, dpid=4, priority=96,
                                       match={"in_port": 1, "dl_type": 2048})))
        self.assertIn("dpid=4", out[0])
        self.assertIn("pri=96", out[0])
        self.assertIn('"in_port": 1', out[0])
        self.assertIn('"dl_type": 2048', out[0])

    def test_the_age_is_readable_at_three_scales(self):
        self.assertIn("installed 30s ago", self.run_it(entries(flow(30)))[0])
        self.assertIn("installed 5m00s ago", self.run_it(entries(flow(300)))[0])
        self.assertIn("installed 2h00m ago",
                      self.run_it(entries(flow(7200)), started=NOW - 86400)[0])


class ThePlaneWithNoClock(unittest.TestCase):
    """On P4 the flow stats are synthesised and every rule reports duration 0/0.

    🔴 MEASURED, 2026-09-07 (P4 4 hosts, trunk 862c4bf8).
    A route to 10.0.0.3 was installed and /ndt/get_switch_openflow_table_entries read at +12 s
    and +32 s. That entry AND every pre-existing entry answered duration_sec 0, duration_nsec
    0, while packet_count and byte_count moved. p4_proxy/proxy_agent/ryu_flow_stats.py has no
    install time to put in the rows it synthesises.

    Read as an age, that 0 means "installed just now", which places EVERY rule on the plane
    inside EVERY window -- the widening failure M3 exists for, arriving through the data
    instead of through the code. The decision: age=UNKNOWN, list them all, say why.
    """

    def setUp(self):
        ns = load_region()
        self.suspect_rules = ns["suspect_rules"]
        self.window_blindspot = ns["window_blindspot"]
        self.p4_rule_lines = ns["p4_rule_lines"]

    def p4row(self, **kw):
        dpid, row = flow(0, **kw)
        row["duration_nsec"] = 0
        return (dpid, row)

    # --- on P4 duration_sec is never an age -------------------------------------------------
    # [Co-developed with claude code -- Adam]
    # Until the proxy's rule clock existed every P4 rule was age=UNKNOWN. duration_sec on P4 now
    # counts from a rule's FIRST write, and an app's route for a host rewrites that host's entry
    # in place, so the duration would date the app's route as old as the fabric. These four
    # cases keep their place: P4 still never dates a rule by duration_sec.

    def test_on_p4_every_rule_is_unknown_however_old_it_claims_to_be(self):
        """With no usable rule clock, a P4 row's duration dates nothing, young or old."""
        blind, out = self.p4_rule_lines(entries(flow(300), flow(9000, dpid=1)),
                                        "live %f" % (M0 - 600), ctx("503"), "")
        self.assertTrue(blind)
        self.assertEqual(2, len(out), out)
        for line in out:
            self.assertIn("age=UNKNOWN (P4", line)
            self.assertNotIn("installed", line)

    def test_on_p4_the_baseline_is_listed_too_because_nothing_can_be_excluded(self):
        """🔴 With no usable rule clock "list everything" is right -- and it has to SAY why."""
        blind, out = self.p4_rule_lines(entries(flow(300, priority=96),
                                                flow(9000, priority=65535, dpid=1)),
                                        "live %f" % (M0 - 600), ctx("000"), "")
        self.assertIn("gave no answer", blind)
        self.assertEqual(2, len(out), out)
        self.assertTrue(any("pri=65535" in l for l in out), out)

    def test_p4_is_named_as_blind_before_any_rule_is_read(self):
        """The reason a P4 table cannot be windowed is the rule clock's, said once."""
        blind, _ = self.p4_rule_lines(entries(flow(300)), "live 1", ctx("503"), "")
        self.assertIn("answered HTTP 503", blind)
        self.assertEqual("", self.window_blindspot(entries(flow(300)), "p4"),
                         "window_blindspot no longer answers for the P4 plane")

    def test_p4_is_blind_even_with_an_empty_table(self):
        """With no usable rule clock the answer does not depend on what is installed now."""
        blind, out = self.p4_rule_lines([], "live 1", ctx("503"), "")
        self.assertNotEqual("", blind)
        self.assertEqual([], out)

    # --- or the data says so ----------------------------------------------------------------

    def test_duration_zero_and_nsec_zero_is_unknown_not_zero_seconds_ago(self):
        out = self.suspect_rules(entries(self.p4row()), APP_STARTED, NOW, "ovs")
        self.assertEqual(1, len(out), out)
        self.assertIn("age=UNKNOWN", out[0])
        self.assertIn("duration_sec=0 AND duration_nsec=0", out[0])
        self.assertNotIn("installed 0s ago", out[0])

    def test_a_table_that_is_entirely_0_0_is_reported_blind_whatever_the_plane(self):
        why = self.window_blindspot(entries(self.p4row(), self.p4row(dpid=1)), "unknown")
        self.assertIn("duration_sec=0 AND duration_nsec=0", why)

    # --- 🔴 and the other direction, without which "call everything unknown" would pass -----

    def test_a_genuinely_sub_second_rule_is_still_dated(self):
        """sec 0 with nsec set is a rule installed this second. A real switch reports that."""
        dpid, row = flow(0)
        row["duration_nsec"] = 4_000_000
        out = self.suspect_rules(entries((dpid, row)), APP_STARTED, NOW, "ovs")
        self.assertEqual(1, len(out), out)
        self.assertIn("installed 0s ago", out[0])
        self.assertNotIn("age=UNKNOWN", out[0])

    def test_an_ovs_table_with_real_durations_is_not_reported_blind(self):
        self.assertEqual("", self.window_blindspot(entries(flow(300), flow(9000)), "ovs"))

    def test_an_empty_table_is_not_reported_blind_on_ovs(self):
        """No rows is "nothing installed", not "no clock". Saying blind here would make every
        idle OVS fabric look unmeasurable."""
        self.assertEqual("", self.window_blindspot([], "ovs"))
        self.assertEqual("", self.window_blindspot(None, "ovs"))

    def test_one_dated_row_among_zeros_is_enough_to_keep_the_table_readable(self):
        why = self.window_blindspot(entries(self.p4row(), flow(300, dpid=1)), "ovs")
        self.assertEqual("", why)

    def test_the_window_still_excludes_old_rules_on_a_readable_plane(self):
        """🔴 The plane argument must not switch the whole selector off."""
        out = self.suspect_rules(entries(flow(9000)), APP_STARTED, NOW, "ovs")
        self.assertEqual([], out)


def body_of(text, opener):
    """One shell function's body, from its `name() {` to the first line that is just `}`."""
    start = text.index(opener)
    return text[start:text.index("\n}\n", start)]


class TheSubjectIsTheShippedCode(unittest.TestCase):
    """🔴 Extraction is only worth anything if it is extracting the code that RUNS."""

    def test_the_markers_are_present_and_wrap_a_definition(self):
        self.assertTrue(callable(load_suspect_rules()))

    def test_ndt_calls_it_exactly_once(self):
        with open(NDT) as fh:
            text = fh.read()
        self.assertEqual(
            1, text.count("for line in suspect_rules(entries, started, now, plane, until):"),
            "suspect_rules is defined but the block does not call it with the plane and the "
            "window's right edge (F3)")

    def test_the_plane_reaches_the_selector_from_the_shell(self):
        """🔴 ndt's P4 answer to FIXED-ISSUES G-13 needs python to get the plane the shell read.

        A `plane` parameter that defaults to "unknown" and is never passed would leave every
        case in ThePlaneWithNoClock green and the shipped tool blind, which is the shape of
        every "the fix is in the file but nothing calls it" defect in this repository.
        """
        with open(NDT) as fh:
            text = fh.read()
        report = body_of(text, "residue_report() {")
        self.assertEqual(1, report.count('residue_rule_lines "$started" "$now" "$plane"'))
        self.assertEqual(1, report.count('plane="$(live_dataplane_kind)"'))
        self.assertEqual(1, text.count('plane = sys.argv[3]'))
        # [Co-developed with claude code -- Adam]
        # On P4 the window on CLOCK_MONOTONIC, the report's readings and the rule clock's body
        # have to arrive too, or every P4 window reads as "no usable rule clock".
        self.assertEqual(1, report.count(
            'residue_rule_lines "$started" "$now" "$plane" "$wend" "$p4w" "$p4ctx"'))
        self.assertEqual(1, report.count('RESIDUE_P4_CLOCK="$(proxy_rule_clock)"'))
        self.assertEqual(1, text.count('3<&0 4<<<"${RESIDUE_P4_CLOCK:-}"'))
        self.assertEqual(1, text.count(
            'blind, rule_lines = p4_rule_lines(entries, p4win, p4ctx,'))

    def test_the_window_end_reaches_the_selector_from_the_shell(self):
        """🔴 The fourth argument is the bound, and a bound nothing passes is not a bound.

        The shell reads the window's right edge from the record a stop left on disk
        (app_window_read) and hands it to residue_rule_lines; if that argument never arrives,
        a closed window is read as running to now and every rule installed since the app
        stopped is attributed to it.
        """
        with open(NDT) as fh:
            text = fh.read()
        report = body_of(text, "residue_report() {")
        self.assertEqual(
            1, report.count('residue_rule_lines "$started" "$now" "$plane" "$wend"'))
        self.assertEqual(1, text.count(
            'until = int(sys.argv[4]) if len(sys.argv) > 4 and sys.argv[4] else None'))

    def test_the_blindspot_is_announced_by_the_shell_too(self):
        with open(NDT) as fh:
            text = fh.read()
        self.assertEqual(1, text.count('print("CANNOTWINDOW " + blind)'))
        self.assertIn('CANNOTWINDOW\\ *', text)
        # [Co-developed with claude code -- Adam] and the P4 report's own questions are read
        report = body_of(text, "residue_report() {")
        self.assertEqual(1, report.count('residue_rule_lines 0 "$now" p4 "" PREMISE "$p4ctx"'))
        self.assertEqual(1, report.count('QUESTION\\ *) warn'))

    def test_the_three_call_sites_that_report_residue_are_wired(self):
        """`stop`, `orphans` and (since 09-07) `status --check`. One wired and one not is the
        shape G-12 was found in."""
        with open(NDT) as fh:
            text = fh.read()
        self.assertEqual(1, text.count("residue_report $targets"))
        self.assertEqual(1, body_of(text, "cmd_apps() {").count("residue_report $APP_NAMES"))
        self.assertEqual(1, body_of(text, "status_residue_row() {")
                         .count("residue_report $APP_NAMES"))

    def test_the_exit_code_is_wired_to_both_verbs_that_can_carry_one(self):
        """Residue must make these red; a report nobody can fail is
        one more green check, which is what G-12 is a finding about."""
        with open(NDT) as fh:
            text = fh.read()
        self.assertEqual(1, body_of(text, "cmd_apps() {").count("residue_verdict; local rrc=$?"),
                         "`ndt apps orphans` does not take its exit code from the residue")
        self.assertEqual(1, body_of(text, "status_residue_row() {")
                         .count("residue_verdict; local rrc=$?"),
                         "the --check row does not take its verdict from the residue")
        self.assertEqual(1, text.count("status_residue_row"
                                       "\n        (( ${#STATUS_RESIDUE_PROBLEMS[@]} > 0 ))"),
                         "`ndt status --check` does not feed the residue into its problems")

    def test_nothing_in_the_residue_path_deletes_anything(self):
        """The decision: list it, do not delete it.

        🔴 Checked per LINE, not by searching the body for a word. The body legitimately
        CONTAINS "delete_flow_entry" and "curl" -- inside the `info` lines that hand the
        operator the command to remove a rule by hand -- so a substring search over the whole
        function has to be written so loosely that a real `curl -X POST .../delete_flow_entry`
        slips past it. That is not hypothetical: the mutation gate's M9 survived exactly that
        version of this test. A line that is not an output statement may not name a mutating
        verb at all.

        🔴 BOTH functions that walk the residue, since 09-07: `status_residue_row` drives the
        same scan for `ndt status --check`, and a checker that stopped at residue_report would
        leave the newer caller unguarded.
        """
        with open(NDT) as fh:
            text = fh.read()
        prints = ("info ", "warn ", "err ", "ok ", "say ", "printf ", "echo", "#")
        for fn in ("residue_report() {", "status_residue_row() {"):
            start = text.index(fn)
            end = text.index("\n}\n", start)
            body = text[start:end]
            for raw in body.splitlines():
                line = raw.strip()
                if not line or line.startswith(prints):
                    continue
                for verb in ("curl", "delete_", "release_lock", "rm ", "ovs-ofctl del", "wget"):
                    self.assertNotIn(
                        verb, line,
                        "%s must report, never remove -- this line acts: %r" % (fn, raw))


class TheWindowHasARightEdge(unittest.TestCase):
    """A window read back from a stop's record is CLOSED, and the bound has to hold.

    `cmd_apps stop` could date the app it had just stopped and no
    later process could, because RESIDUE_WINDOW dies with the shell that filled it. The
    window is now on disk -- which only stops being a lie about the rules if the right edge
    is honoured, since a start with no end attributes every rule installed since.
    """

    def setUp(self):
        self.suspect_rules = load_suspect_rules()

    def test_default_is_open_to_now(self):
        """No bound passed = a live app, whose window really does run to now."""
        out = self.suspect_rules(entries(flow(30)), APP_STARTED, NOW, "ovs")
        self.assertEqual(1, len(out), out)

    def test_a_rule_installed_after_the_window_closed_is_not_listed(self):
        stopped = NOW - 60
        out = self.suspect_rules(entries(flow(30)), APP_STARTED, NOW, "ovs", stopped)
        self.assertEqual([], out)

    def test_a_rule_installed_inside_the_closed_window_is_still_listed(self):
        stopped = NOW - 60
        out = self.suspect_rules(entries(flow(300)), APP_STARTED, NOW, "ovs", stopped)
        self.assertEqual(1, len(out), out)
        self.assertIn("pri=96", out[0])

    def test_the_bound_does_not_rescue_an_undatable_rule(self):
        """🔴 "Could not place it" is not "not this app's" -- the bound must not swallow it."""
        out = self.suspect_rules(entries(flow(None)), APP_STARTED, NOW, "ovs", NOW - 60)
        self.assertEqual(1, len(out), out)
        self.assertIn("age=UNKNOWN", out[0])


class P4Base(unittest.TestCase):
    """[Co-developed with claude code -- Adam] p4_rule_lines, driven with fake rule clocks."""

    def setUp(self):
        ns = load_region()
        self.p4_rule_lines = ns["p4_rule_lines"]
        self.p4_key = ns["_p4_key"]

    def run_p4(self, switches, win=LIVE, text=None, c=None, kernel=None, **body):
        """(blind, [(key, line)]) for one window."""
        if text is None:
            text = clock(switches, **body)
        if kernel is None:
            kernel = kernel_of(switches)
        blind, lines = self.p4_rule_lines(kernel, win, c or ctx(), text)
        out = []
        for l in lines:
            self.assertTrue(l.startswith("@"), "a P4 line carries its identity: %r" % l)
            key, _, rest = l[1:].partition(" ")
            out.append((key, rest))
        return blind, out

    def premise(self, switches, text=None, c=None, kernel=None, **body):
        if text is None:
            text = clock(switches, **body)
        if kernel is None:
            kernel = kernel_of(switches)
        blind, lines = self.p4_rule_lines(kernel, "PREMISE", c or ctx(), text)
        self.assertEqual("", blind)
        self.assertEqual("END", lines[-1], "the premise ends with END: %r" % lines)
        return lines[:-1]

    def assert_all_unknown(self, out, n):
        self.assertEqual(n, len(out), out)
        for _k, l in out:
            self.assertIn("age=UNKNOWN", l)

    # One healthy switch: the twin's own route (control_plane) and an app's 5-tuple-like write
    # long BEFORE the live window. Read whole, it lists nothing.
    def healthy(self, **kw):
        return {1: p4switch(p4entry(4000.0, "control_plane", dst="10.0.0.1", out=1),
                            p4entry(3000.0, "api", dst="10.0.0.2", out=2), **kw)}


class P4RuleClockUnusable(P4Base):
    """Rule 2 and rule 3: no P4 rule can be dated, every kernel row is UNKNOWN, one question.

    Each case names ONE cause, over a body that is otherwise healthy, so dropping that cause from
    p4_clock dates the rules and the case goes red.
    """

    def blind_case(self, text, c=None, reason=None):
        sws = self.healthy()
        blind, out = self.run_p4(sws, text=text, c=c)
        self.assertNotEqual("", blind, "the rule clock was used: %r" % out)
        self.assert_all_unknown(out, 2)          # both kernel rows, the baseline included
        if reason:
            self.assertIn(reason, blind)
        q = self.premise(sws, text=text, c=c)
        self.assertEqual(1, sum(1 for l in q if l.startswith("QUESTION")), q)

    def test_control_the_healthy_body_is_used(self):
        """🔴 The control for every case below: the same body, dated, lists nothing."""
        blind, out = self.run_p4(self.healthy())
        self.assertEqual("", blind)
        self.assertEqual([], out)
        self.assertEqual([], self.premise(self.healthy()))

    def test_rule2_no_answer(self):
        self.blind_case("", c=ctx("000"), reason="gave no answer")

    def test_rule2_http_503(self):
        self.blind_case(clock(self.healthy()), c=ctx("503"), reason="answered HTTP 503")

    def test_rule2_http_500_with_a_body_that_looks_whole(self):
        """🔴 500 is rule 2 as much as 503: a fault after a switch's read answers 500."""
        self.blind_case(clock(self.healthy()), c=ctx("500"), reason="answered HTTP 500")

    def test_rule2_http_404_an_older_proxy(self):
        self.blind_case('{"detail": "Not Found"}', c=ctx("404"), reason="answered HTTP 404")

    def test_rule2_not_json(self):
        self.blind_case("<html>busy</html>", reason="did not answer JSON")

    def test_rule2_json_that_is_not_an_object(self):
        self.blind_case("[1, 2]", reason="not an object")

    def test_rule2_version_other_than_1(self):
        self.blind_case(clock(self.healthy(), v=2), reason="version 2, not 1")

    def test_rule2_version_true_is_not_1(self):
        self.blind_case(clock(self.healthy(), v=True), reason="not 1")

    def test_rule2_a_body_ndt_cannot_walk(self):
        sws = self.healthy()
        body = json.loads(clock(sws))
        body["switches"]["1"]["entries"][1]["first_at"] = "3000"
        self.blind_case(json.dumps(body), reason="could not be read")

    # [Co-developed with claude code -- Adam]
    # A stamp that is not a usable time, or an entry that does not say all three of first_at,
    # content_at and writer, makes the body unreadable (rule 2). Each case changes one value of
    # the healthy body; read as it is, each of them would leave a rule out or date it wrongly.
    def stamp_body(self, change):
        body = json.loads(clock(self.healthy()))
        change(body, body["switches"]["1"]["entries"][1])
        return json.dumps(body)

    def test_rule2_stamps_control_honest_values_are_dated(self):
        """🔴 The control for the stamp cases: the same body with an honest api write inside the
        window is dated."""
        text = self.stamp_body(lambda b, en: en.update(first_at=M0 - 100))
        blind, out = self.run_p4(self.healthy(), text=text)
        self.assertEqual("", blind)
        self.assertEqual(1, len(out), out)
        self.assertIn("installed 1m40s ago", out[0][1])

    def test_rule2_first_at_nan(self):
        self.blind_case(self.stamp_body(lambda b, en: en.update(first_at=float("nan"))),
                        reason="holds a time that is not usable")

    def test_rule2_content_at_minus_infinity(self):
        self.blind_case(self.stamp_body(lambda b, en: en.update(content_at=float("-inf"))),
                        reason="holds a time that is not usable")

    def test_rule2_first_at_negative(self):
        self.blind_case(self.stamp_body(lambda b, en: en.update(first_at=-1.0)),
                        reason="holds a time that is not usable")

    def test_rule2_mono_now_infinity(self):
        self.blind_case(self.stamp_body(lambda b, en: b.update(mono_now=float("inf"))),
                        reason="its own clock reading is not a usable time")

    def test_rule2_entry_without_content_at(self):
        self.blind_case(self.stamp_body(lambda b, en: en.pop("content_at")),
                        reason="does not say first_at, content_at and writer")

    def test_rule2_entry_without_first_at(self):
        self.blind_case(self.stamp_body(lambda b, en: en.pop("first_at")),
                        reason="does not say first_at, content_at and writer")

    def test_rule2_entry_without_writer(self):
        self.blind_case(self.stamp_body(lambda b, en: en.pop("writer")),
                        reason="does not say first_at, content_at and writer")

    def test_rule2_first_at_later_than_mono_now(self):
        self.blind_case(self.stamp_body(lambda b, en: en.update(first_at=M0 + 0.3)),
                        reason="written after the proxy's own clock reading")

    def test_rule3_ndt_boot_id_unreadable(self):
        self.blind_case(clock(self.healthy()), c=ctx(boot="-"), reason="this host's boot id")

    def test_rule3_proxy_host_boot_id_null(self):
        self.blind_case(clock(self.healthy(), host_boot_id=None), reason="its host's boot id")

    def test_rule3_proxy_host_boot_id_differs(self):
        self.blind_case(clock(self.healthy(), host_boot_id="boot-b"), reason="boot id differs")

    def test_rule3_ndt_clock_unreadable(self):
        self.blind_case(clock(self.healthy()), c=ctx(m1="-"), reason="its own monotonic clock")

    def test_rule3_proxy_clock_before_ndt_read_it(self):
        self.blind_case(clock(self.healthy(), mono_now=M0 - 1.01), reason="does not agree")

    def test_rule3_proxy_clock_after_ndt_read_it(self):
        self.blind_case(clock(self.healthy(), mono_now=M1 + 1.01), reason="does not agree")

    def test_rule3_the_bound_is_one_second_either_side(self):
        """The edges themselves are inside: [m0 - 1, m1 + 1]."""
        for mono in (M0 - 1, M1 + 1):
            blind, out = self.run_p4(self.healthy(), mono_now=mono)
            self.assertEqual("", blind, mono)


class P4SwitchUnanswered(P4Base):
    """Rule 4: a switch whose rules cannot be dated is one question, and its entries (else its
    kernel rows) are UNKNOWN under every window; the other switches are still answered.

    The entry on the switch in question is an api write from BEFORE the window -- excluded when
    the switch is answered -- so dropping a cause turns UNKNOWN into nothing listed.
    """

    def two(self, **kw):
        return {1: p4switch(p4entry(3000.0, "api", dst="10.0.0.1"), **kw),
                2: p4switch(p4entry(3000.0, "api", dst="10.0.0.2"))}

    def unanswered_case(self, sws, why, text=None, kernel=None, n=1):
        blind, out = self.run_p4(sws, text=text, kernel=kernel)
        self.assertEqual("", blind)
        self.assert_all_unknown(out, n)
        for _k, l in out:
            self.assertTrue(l.startswith("dpid=1 "), l)
            self.assertIn(why, l)
        q = [l for l in self.premise(sws, text=text, kernel=kernel) if l.startswith("QUESTION")]
        self.assertEqual(1, len(q), q)
        self.assertIn("switch 1 ", q[0])

    def test_control_both_switches_answered(self):
        blind, out = self.run_p4(self.two())
        self.assertEqual(("", []), (blind, out))

    def test_rule4_absent_from_the_rule_clock(self):
        """Its kernel rows stand in: the rule clock has no entry for it."""
        sws = self.two()
        kernel = kernel_of(sws)
        text = clock({2: sws[2]})
        self.unanswered_case(sws, "is absent from the proxy's rule clock", text=text, kernel=kernel)

    def test_rule4_no_client(self):
        sws = self.two(read_ok=False, read_error="switch 1 is not connected", complete=False,
                       pipeline_ndtwin=None, entries=[])
        sws[1]["entries"] = []
        self.unanswered_case(sws, "could not be read by the proxy (switch 1 is not connected)",
                             kernel=kernel_of(self.two()))

    def test_rule4_switch_busy(self):
        sws = self.two(read_ok=False, read_error="switch busy: no read slot within 3 s")
        sws[1]["entries"] = []
        self.unanswered_case(sws, "switch busy", kernel=kernel_of(self.two()))

    def test_rule4_read_ok_false_with_entries_still_unanswered(self):
        self.unanswered_case(self.two(read_ok=False, read_error="read failed"), "could not be read")

    def test_rule4_pipeline_not_ndtwin(self):
        self.unanswered_case(self.two(pipeline_ndtwin=False), "does not run NDTwin's own pipeline")

    def test_rule4_pipeline_unknown(self):
        self.unanswered_case(self.two(pipeline_ndtwin=None), "has no pipeline record")

    def test_rule4_record_incomplete(self):
        self.unanswered_case(self.two(complete=False, complete_why="a delete left in doubt"),
                             "incomplete record at the proxy (a delete left in doubt)")

    def test_rule4_unrendered_entries(self):
        self.unanswered_case(self.two(unrendered_entries=1), "cannot show")

    def test_rule4_replay_restored(self):
        self.unanswered_case(self.two(replay_restored=3), "a replay put back")

    def test_rule4_replay_restored_zero_is_answered(self):
        blind, out = self.run_p4(self.two(replay_restored=0))
        self.assertEqual(("", []), (blind, out))

    def test_rule4_a_switch_only_the_rule_clock_has_is_evaluated(self):
        """dpid 9 is not in the kernel's table: its api write inside the window is DATED."""
        sws = {9: p4switch(p4entry(M0 - 100, "api", dst="10.0.0.9"))}
        blind, out = self.run_p4(sws, kernel=[])
        self.assertEqual("", blind)
        self.assertEqual(1, len(out), out)
        self.assertIn("dpid=9 ", out[0][1])
        self.assertIn("installed 1m40s ago", out[0][1])

    def test_rule4_dpid_keys_match_as_numbers(self):
        """The kernel says 1, the rule clock "1": the same switch, answered."""
        sws = self.two()
        kernel = kernel_of(sws)
        for sw in kernel:
            sw["dpid"] = str(sw["dpid"])
        blind, out = self.run_p4(sws, kernel=kernel)
        self.assertEqual(("", []), (blind, out))


class P4OtherBoot(P4Base):
    """Rule 6, with values that overlap: a record from boot A, window [100, 200] on A's clock;
    ndt and the proxy are now in boot B, where 150 means something else."""

    def test_rule6_other_boot_is_never_compared(self):
        sws = {1: p4switch(p4entry(150.0, "api", dst="10.0.0.1"),
                           p4entry(None, None, dst="10.0.0.2"))}
        win = "rec 100.0 200.0 pending boot-a"
        c = ctx(boot="boot-b")
        blind, out = self.run_p4(sws, win=win, c=c, host_boot_id="boot-b")
        self.assertEqual("", blind)
        self.assertEqual(1, len(out), "the api write at 150 is not listed: %r" % out)
        self.assertIn("nw_dst\": \"10.0.0.2", out[0][1])
        self.assertIn("age=UNKNOWN", out[0][1])

    def test_rule6_control_same_values_same_boot_are_dated(self):
        """🔴 The control: the same numbers in the same boot ARE compared (150 is in [100, 200])."""
        sws = {1: p4switch(p4entry(150.0, "api", dst="10.0.0.1"))}
        blind, out = self.run_p4(sws, win="rec 100.0 200.0 pending %s" % BOOT)
        self.assertEqual(1, len(out), out)
        self.assertIn("installed", out[0][1])


class P4PerEntry(P4Base):
    """Rule 7 under one window, and rule 8's identity."""

    def one(self, en, win=LIVE):
        blind, out = self.run_p4({1: p4switch(en)}, win=win)
        self.assertEqual("", blind)
        return out

    def test_7a_control_plane_is_never_listed(self):
        """The twin's own route, written inside the window, rewritten too."""
        self.assertEqual([], self.one(p4entry(M0 - 10, "control_plane", content_at=M0 - 5)))

    def test_7b_no_stamp_is_unknown(self):
        out = self.one(p4entry(None, "api"))
        self.assert_all_unknown(out, 1)
        self.assertIn("no write time", out[0][1])

    def test_7b_writer_null_is_unknown(self):
        """An unknown outcome on a stamp from long before the window: UNKNOWN, not excluded."""
        out = self.one(p4entry(3000.0, None))
        self.assert_all_unknown(out, 1)
        self.assertIn("outcome of the last write", out[0][1])

    def test_7b_package_is_unknown(self):
        out = self.one(p4entry(3000.0, "package"))
        self.assert_all_unknown(out, 1)
        self.assertIn("app package", out[0][1])

    def test_7b_a_writer_ndt_does_not_know_is_unknown(self):
        self.assert_all_unknown(self.one(p4entry(3000.0, "operator")), 1)

    def test_7c_rewritten_inside_the_window_is_unknown(self):
        """Every app's route for a host: the bring-up entry, rewritten in place by the app."""
        out = self.one(p4entry(3000.0, "api", content_at=M0 - 10))
        self.assert_all_unknown(out, 1)
        self.assertIn("rewritten in place inside this window", out[0][1])

    def test_7c_never_dated_at_first_at(self):
        """🔴 first_at AND content_at inside the window: UNKNOWN, not dated (rc 4)."""
        out = self.one(p4entry(M0 - 100, "api", content_at=M0 - 10))
        self.assert_all_unknown(out, 1)
        self.assertNotIn("installed", out[0][1])

    def test_7c_not_under_the_first_writers_window(self):
        """first_at in window A, content_at in window B: listed under B only."""
        en = p4entry(4100.0, "api", content_at=4700.0)
        a = self.one(en, win="rec 4000.0 4200.0 closed %s" % BOOT)
        b = self.one(en, win="rec 4600.0 4800.0 closed %s" % BOOT)
        self.assertEqual([], a, "listed under the first writer's window: %r" % a)
        self.assert_all_unknown(b, 1)

    def test_7c_rewritten_before_the_window_is_not_listed(self):
        self.assertEqual([], self.one(p4entry(3000.0, "api", content_at=3500.0)))

    def test_7d_a_write_inside_the_window_is_dated(self):
        out = self.one(p4entry(M0 - 100, "api"))
        self.assertEqual(1, len(out), out)
        self.assertIn("installed 1m40s ago", out[0][1])
        self.assertNotIn("age=UNKNOWN", out[0][1])

    def test_7d_a_write_before_the_window_is_excluded(self):
        self.assertEqual([], self.one(p4entry(M0 - 601, "api")))

    def test_7d_the_window_start_is_inclusive(self):
        self.assertEqual(1, len(self.one(p4entry(M0 - 600, "api"))))

    def test_7d_a_write_after_a_closed_window_is_excluded(self):
        self.assertEqual([], self.one(p4entry(4600.0, "api"), win=REC_CLOSED))

    def test_7d_inside_a_recorded_window_is_dated(self):
        out = self.one(p4entry(4400.0, "api"), win=REC)
        self.assertEqual(1, len(out), out)
        self.assertIn("installed", out[0][1])

    def test_7e_a_write_after_a_pending_tail_is_unknown(self):
        """Nothing waited for the app's writes to drain: a later api write may be the app's."""
        out = self.one(p4entry(4600.0, "api"), win=REC)
        self.assert_all_unknown(out, 1)
        self.assertIn("does not yet wait for an app's last writes to reach the switches", out[0][1])

    def test_7e_a_rewrite_after_a_pending_tail_is_unknown(self):
        self.assert_all_unknown(self.one(p4entry(3000.0, "api", content_at=4600.0), win=REC), 1)

    def test_7e_an_open_tail_is_read_as_pending(self):
        win = "rec 4000.0 4500.0 open %s" % BOOT
        self.assert_all_unknown(self.one(p4entry(4600.0, "api"), win=win), 1)

    def test_7e_a_closed_tail_excludes_a_later_rewrite(self):
        self.assertEqual([], self.one(p4entry(3000.0, "api", content_at=4600.0), win=REC_CLOSED))

    def test_rule8_one_rule_has_one_key_under_every_window(self):
        """UNKNOWN under one window, dated under another: the same identity (the report then
        counts it once, as dated)."""
        en = p4entry(4400.0, "api")
        k1 = self.one(en, win=REC)[0]
        k2 = self.one(dict(en, content_at=4450.0), win=REC)[0]
        self.assertIn("installed", k1[1])
        self.assertIn("age=UNKNOWN", k2[1])
        self.assertEqual(k1[0], k2[0])

    def test_rule8_equal_shown_in_different_tables_are_two_rules(self):
        """Two entries that print alike but live in different tables are two rules."""
        a = p4entry(M0 - 100, "api", table="MyIngress.ipv4_lpm")
        b = p4entry(M0 - 100, "api", table="MyIngress.ipv4_host")
        blind, out = self.run_p4({1: p4switch(a, b)})
        self.assertEqual(2, len(out), out)
        self.assertNotEqual(out[0][0], out[1][0])
        self.assertEqual({"MyIngress.ipv4_lpm", "MyIngress.ipv4_host"},
                         {l.split()[1].split("=", 1)[1] for _k, l in out})

    def test_the_line_carries_what_a_delete_needs(self):
        """dpid, priority and the match in the form the kernel's delete takes."""
        out = self.one(p4entry(M0 - 100, "api", dst="10.0.0.7", priority=5))
        line = out[0][1]
        self.assertTrue(line.startswith("dpid=1 table=MyIngress.ipv4_lpm pri=5 match="), line)
        self.assertIn('"nw_dst": "10.0.0.7"', line)

    def test_dated_rules_are_listed_before_unknown_ones(self):
        blind, out = self.run_p4({1: p4switch(p4entry(None, "api", dst="10.0.0.1"),
                                              p4entry(M0 - 100, "api", dst="10.0.0.2"))})
        self.assertIn("installed", out[0][1])
        self.assertIn("age=UNKNOWN", out[1][1])


class P4KernelCrossCheck(P4Base):
    """Rule 9 and the kernel's cached table: printed, never counted, never a date."""

    def test_rule9_a_kernel_row_the_proxy_did_not_read_is_a_note(self):
        sws = self.healthy()
        _, gone = flow(9000, dpid=1, priority=0, match={"dl_type": 2048, "nw_dst": "10.0.0.9"})
        q = self.premise(sws, kernel=kernel_of(sws, extra=[(1, gone)]))
        notes = [l for l in q if l.startswith("NOTE")]
        self.assertEqual(1, len(notes), q)
        self.assertIn("not on the switch at the proxy's read (not counted)", notes[0])
        self.assertIn("10.0.0.9", notes[0])
        self.assertEqual([], [l for l in q if l.startswith("QUESTION")])
        blind, out = self.run_p4(sws, kernel=kernel_of(sws, extra=[(1, gone)]))
        self.assertEqual([], out, "the row the proxy did not read is not listed")

    def test_rule9_a_matching_kernel_row_is_no_note(self):
        self.assertEqual([], self.premise(self.healthy()))

    def test_rule9_the_kernels_staleness_markers_are_printed(self):
        sws = self.healthy()
        kernel = kernel_of(sws)
        kernel[0]["stale_since"] = 1757000000
        kernel[0]["stale_polls"] = 3
        kernel[0]["last_error"] = "no_response"
        kernel.append({"dpid": 1, "flows": {}, "never_read": True})
        q = self.premise(sws, kernel=kernel)
        self.assertTrue(any("stale since 1757000000" in l for l in q), q)
        self.assertTrue(any("never read" in l for l in q), q)
        self.assertEqual([], [l for l in q if l.startswith("QUESTION")])

    def test_an_old_kernel_row_does_not_date_the_rule(self):
        """The kernel's row is 9000 s old; the rule clock says inside the window."""
        out = self.run_p4({1: p4switch(p4entry(M0 - 100, "api"))})[1]
        self.assertEqual(1, len(out), out)
        self.assertIn("installed 1m40s ago", out[0][1])

    def test_an_entry_with_no_kernel_row_is_listed(self):
        """Written since the kernel's last poll -- the proxy's read is the one that counts."""
        out = self.run_p4({1: p4switch(p4entry(M0 - 5, "api"))}, kernel=[])[1]
        self.assertEqual(1, len(out), out)
        self.assertIn("installed 5s ago", out[0][1])


if __name__ == "__main__":
    unittest.main(verbosity=2)
