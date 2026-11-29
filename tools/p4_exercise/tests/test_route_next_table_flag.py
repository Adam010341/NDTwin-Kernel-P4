"""
`--role-ipv4-route ...,next_id=,next_table=,next_match_field=,port=`: a route through a next-hop table.

[Co-developed with claude code -- Adam]

The flag writes the second shape of `roles.ipv4_route` into package.json (`params.next_id` and a
`next` block); conversion, `ndt up p4 --app` and pre-flight then say what was declared, in one
line each. The fixture is p4_proxy/tests/fixtures/two_step_route (route -> nexthop, next ids that
are not port numbers). What a one-step role prints is pinned by test_convert, test_one_step and
test_preflight and by TheOneStepFlagSaysWhatItSaidTest below. ndt's help text is checked by
tests/python/test_ndt_help_route_role.py, since ndt is outside tools/p4_exercise.
"""

from __future__ import annotations

import contextlib
import io
import json
import os
import shutil
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
TOOLS = os.path.dirname(os.path.dirname(HERE))
if TOOLS not in sys.path:
    sys.path.insert(0, TOOLS)
if HERE not in sys.path:
    sys.path.insert(0, HERE)

from p4_exercise import common, convert, one_step, preflight  # noqa: E402

FIXTURE = os.path.join(common.REPO, "p4_proxy", "tests", "fixtures", "two_step_route")
FLAG = ("table=HopIngress.route,match_field=hdr.ip4.dst,action=HopIngress.set_next,"
        "next_id=nid,next_table=HopIngress.nexthop,next_match_field=meta.hop_ref,port=egress")
CHAIN = {"owner": "package", "table": "HopIngress.route", "match_field": "hdr.ip4.dst",
         "action": "HopIngress.set_next", "params": {"next_id": "nid"},
         "next": {"table": "HopIngress.nexthop", "match_field": "meta.hop_ref",
                  "port": "egress"}}


RENAMED = os.path.join(common.REPO, "p4_proxy", "tests", "fixtures", "renamed_route")
RENAMED_FLAG = ("table=RouteIngress.dest_routes,match_field=hdr.ip4.dst,action=RouteIngress.send_via,"
                "dst_mac=next_mac,port=out_port")


class TheOneStepFlagSaysWhatItSaidTest(unittest.TestCase):
    """Texts of the one-step flag, as b1c7ae41d printed them (before the next-hop keys existed)."""

    def refused(self, text):
        with self.assertRaises(convert.ConversionError) as caught:
            convert.parse_role_flag(text)
        return str(caught.exception)

    def test_an_unknown_key_is_refused_with_the_one_step_keys(self):
        self.assertEqual(
            self.refused("table=a,match_field=b,action=c,dst_mac=d,port=e,colour=f"),
            "--role-ipv4-route: unknown key 'colour'; the keys are ['owner', 'table', "
            "'match_field', 'action', 'dst_mac', 'port']")

    def test_a_missing_one_step_key_is_named_as_before(self):
        self.assertEqual(
            self.refused("table=a,match_field=b,action=c,port=e"),
            "--role-ipv4-route: missing ['dst_mac']. Every name is written out -- nothing is "
            "guessed from the p4info")

    def test_the_one_step_conversion_line_is_the_one_it_was(self):
        tmp = tempfile.mkdtemp(prefix="p4_one_step_text_")
        self.addCleanup(shutil.rmtree, tmp, True)
        exercise = os.path.join(tmp, "exercises", "renamed_route")
        shutil.copytree(RENAMED, exercise)
        result = one_step.prepare(exercise, os.path.join(tmp, "run"), role_text=RENAMED_FLAG)
        self.assertIn("  route role    : from --role-ipv4-route: RouteIngress.dest_routes "
                      "hdr.ip4.dst -> RouteIngress.send_via(next_mac, out_port), owner package",
                      one_step.report_lines(result))


class TheUnknownKeyTextTest(unittest.TestCase):
    """The unknown-key text names the next-hop keys only for a flag that is reaching for them.

    Two conditions each way: the flag carries a next-hop key, and the unknown key starts with
    `next`. Neither: the one-step text, pinned above byte for byte."""

    def refused(self, text):
        with self.assertRaises(convert.ConversionError) as caught:
            convert.parse_role_flag(text)
        return str(caught.exception)

    LONG = ("--role-ipv4-route: unknown key {key!r}; the keys are ['owner', 'table', "
            "'match_field', 'action', 'dst_mac', 'port'], or ['next_id', 'next_table', "
            "'next_match_field'] in place of 'dst_mac'")

    def test_neither_condition_gives_the_one_step_text(self):
        self.assertEqual(
            self.refused("table=a,dst_mac=d,colour=f"),
            "--role-ipv4-route: unknown key 'colour'; the keys are ['owner', 'table', "
            "'match_field', 'action', 'dst_mac', 'port']")

    def test_a_mistyped_next_key_alone_is_told_the_next_keys_too(self):
        self.assertEqual(self.refused("table=a,dst_mac=d,next_tabel=f"),
                         self.LONG.format(key="next_tabel"))

    def test_an_unknown_key_beside_a_next_key_is_told_the_next_keys_too(self):
        self.assertEqual(self.refused("table=a,next_id=b,colour=c"),
                         self.LONG.format(key="colour"))

    def test_both_conditions_give_the_long_text(self):
        self.assertEqual(self.refused("table=a,next_id=b,next_tabel=c"),
                         self.LONG.format(key="next_tabel"))

    def test_a_next_key_after_the_unknown_one_counts_too(self):
        self.assertEqual(self.refused("table=a,colour=c,next_id=b"),
                         self.LONG.format(key="colour"))


class TheNextTableFlagTest(unittest.TestCase):
    """parse_role_flag: the second shape, and what it refuses."""

    def refused(self, text, owner=None):
        with self.assertRaises(convert.ConversionError) as caught:
            convert.parse_role_flag(text, owner=owner)
        return str(caught.exception)

    def test_the_flag_writes_the_chain_shape(self):
        self.assertEqual(convert.parse_role_flag(FLAG), CHAIN)

    def test_owner_package_written_out_is_the_same_role(self):
        self.assertEqual(convert.parse_role_flag("owner=package," + FLAG), CHAIN)

    def test_owner_ndtwin_is_refused_the_chain_is_read_only(self):
        self.assertIn("a route through a next-hop table is read-only in this format",
                      self.refused("owner=ndtwin," + FLAG))

    def test_table_owner_ndtwin_is_refused_too(self):
        self.assertIn("a route through a next-hop table is read-only in this format",
                      self.refused(FLAG, owner="ndtwin"))

    def test_a_mac_parameter_beside_the_next_keys_is_refused(self):
        self.assertIn("dst_mac= and next_id=/next_table=/next_match_field= are two shapes",
                      self.refused(FLAG + ",dst_mac=dmac"))

    def test_an_owner_outside_the_two_words_is_refused(self):
        self.assertIn("owner must be one of", self.refused("owner=nobody," + FLAG))

    def test_a_missing_next_key_is_named(self):
        text = FLAG.replace(",next_match_field=meta.hop_ref", "")
        self.assertIn("missing ['next_match_field']", self.refused(text))

    def test_a_missing_port_is_named_in_the_chain_shape_too(self):
        text = FLAG.replace(",port=egress", "")
        self.assertIn("missing ['port']", self.refused(text))

    def test_a_next_key_alone_names_the_rest_of_the_chain_shape(self):
        self.assertIn("missing ['next_id', 'next_match_field']",
                      self.refused("table=t,match_field=m,action=a,next_table=n,port=p"))

    def test_a_next_key_given_twice(self):
        self.assertIn("'next_table' is given twice",
                      self.refused(FLAG + ",next_table=HopIngress.nexthop"))

    def test_the_conversion_line_names_both_tables(self):
        self.assertEqual(convert.describe_role(CHAIN),
                         "HopIngress.route hdr.ip4.dst -> HopIngress.set_next(nid) -> "
                         "HopIngress.nexthop meta.hop_ref -> egress")

    def test_the_conversion_line_of_a_one_step_role_is_the_one_it_was(self):
        role = {"owner": "package", "table": "t", "match_field": "m", "action": "a",
                "params": {"dst_mac": "d", "port": "p"}}
        self.assertEqual(convert.describe_role(role), convert._describe_candidate(role))


class ConvertingWithTheNextTableFlagTest(unittest.TestCase):
    """convert.py main: the manifest written, and the `roles` line."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="p4_exercise_next_table_")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.out = os.path.join(self.tmp, "pkg")

    def main(self, *flags):
        stdout, stderr = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
            rc = convert.main([FIXTURE, "--topology", "pod-topo/topology.json",
                               "--p4", "two_step_route.p4", "--out", self.out, *flags])
        return rc, stdout.getvalue(), stderr.getvalue()

    def test_the_package_carries_the_chain(self):
        rc, _out, err = self.main("--role-ipv4-route", FLAG)
        self.assertEqual(rc, 0, err)
        self.assertEqual(common.load_json(os.path.join(self.out, "package.json"))["roles"],
                         {"ipv4_route": CHAIN})

    def test_the_roles_line_names_the_next_table_keys(self):
        rc, out, err = self.main("--role-ipv4-route", FLAG)
        self.assertEqual(rc, 0, err)
        self.assertIn("  roles         : ipv4_route owner=package table=HopIngress.route "
                      "match_field=hdr.ip4.dst action=HopIngress.set_next next_id=nid "
                      "next_table=HopIngress.nexthop next_match_field=meta.hop_ref port=egress\n",
                      out)

    def test_no_runtime_entry_is_taken_out(self):
        rc, _out, err = self.main("--role-ipv4-route", FLAG)
        self.assertEqual(rc, 0, err)
        for n in (1, 2, 3, 4):
            rel = f"pod-topo/s{n}-runtime.json"
            with open(os.path.join(FIXTURE, rel), encoding="utf-8") as a, \
                    open(os.path.join(self.out, rel), encoding="utf-8") as b:
                self.assertEqual(a.read(), b.read(), rel)

    def test_owner_ndtwin_with_the_next_keys_writes_no_package(self):
        rc, _out, err = self.main("--role-ipv4-route", "owner=ndtwin," + FLAG)
        self.assertEqual(rc, 1)
        self.assertIn("read-only", err)
        self.assertFalse(os.path.exists(self.out))


class OneStepWithTheNextTableFlagTest(unittest.TestCase):
    """`ndt up p4 --app <exercise> --role-ipv4-route ...` (one_step.py): the line it prints."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="p4_one_step_next_table_")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.run_dir = os.path.join(self.tmp, "repo", ".test_run")
        self.exercise = os.path.join(self.tmp, "exercises", "two_step_route")
        shutil.copytree(FIXTURE, self.exercise)

    def main(self, *flags):
        stdout, stderr = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
            rc = one_step.main([self.exercise, "--run-dir", self.run_dir, *flags])
        return rc, stdout.getvalue(), stderr.getvalue()

    def test_the_route_role_line_names_both_tables_and_the_owner(self):
        rc, out, err = self.main("--role-ipv4-route", FLAG)
        self.assertEqual(rc, one_step.RC_OK, out + err)
        self.assertIn("  route role    : from --role-ipv4-route: HopIngress.route hdr.ip4.dst -> "
                      "HopIngress.set_next(nid) -> HopIngress.nexthop meta.hop_ref -> egress, "
                      "owner package\n", out)

    def test_owner_ndtwin_is_a_usage_error(self):
        rc, out, err = self.main("--role-ipv4-route", FLAG, "--table-owner", "ndtwin")
        self.assertEqual(rc, one_step.RC_USAGE, out + err)
        self.assertIn("read-only", err)


class PreflightOnAChainPackageTest(unittest.TestCase):
    """pre-flight resolves the chain on every switch, says what it follows and what it does not."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="p4_exercise_preflight_next_table_")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.pkg = os.path.join(self.tmp, "pkg")
        convert.convert(FIXTURE, "pod-topo/topology.json", self.pkg, p4_rel="two_step_route.p4",
                        role_ipv4_route=convert.parse_role_flag(FLAG))

    def report(self):
        return preflight.run(self.pkg, compile_p4=False)

    def row(self, label):
        report = self.report()
        rows = [r for r in report.rows if r[1] == label]
        self.assertTrue(rows, f"no {label!r} row in:\n{report.render()}")
        return rows[0]

    def edit_role(self, **next_changes):
        path = os.path.join(self.pkg, "package.json")
        data = common.load_json(path)
        data["roles"]["ipv4_route"]["next"].update(next_changes)
        with open(path, "w", encoding="utf-8") as fh:
            fh.write(common.dumps(data))

    def test_the_chain_package_passes(self):
        report = self.report()
        self.assertEqual(report.failures, [], report.render())

    def test_the_resolves_row_names_the_chain_and_the_followed_actions(self):
        self.assertEqual(
            self.row("roles.ipv4_route resolves"),
            (preflight.PASS, "roles.ipv4_route resolves",
             "4 switch(es): HopIngress.route hdr.ip4.dst -> HopIngress.set_next(nid bit<16>) -> "
             "HopIngress.nexthop meta.hop_ref -> egress bit<9> (followed: fwd, send), "
             "owner package"))

    def test_the_actions_it_does_not_follow_are_named(self):
        status, _label, detail = self.row("roles.ipv4_route not followed")
        self.assertEqual(status, preflight.INFO)
        self.assertEqual(detail, "HopIngress.nexthop's tag takes no parameter 'egress': a route "
                                 "whose next id names a row with that action is left out of "
                                 "/stats/flow and counted in unrendered_entries")

    def test_an_action_selector_next_table_fails_here_before_the_proxy_refuses(self):
        self.edit_role(table="HopIngress.nexthop_sel")
        status, _label, detail = self.row("roles.ipv4_route resolves")
        self.assertEqual(status, preflight.FAIL)
        self.assertIn("HopIngress.nexthop_sel is implemented with an action profile or selector",
                      detail)

    def test_several_actions_it_does_not_follow_are_named_together(self):
        class Rows:
            def __init__(self):
                self.rows = []

            def ok(self, label, detail):
                self.rows.append((preflight.PASS, label, detail))

            def note(self, label, detail):
                self.rows.append((preflight.INFO, label, detail))

        route_binding = common.import_route_binding()
        binding = route_binding.RouteBinding(
            table="r", match_field="m", action="a", dst_mac_param=None, port_param=None,
            owner="package", source="package", next_table="X.hops", next_match_field="k",
            next_id_param="n", next_id_bitwidth=16, next_port_param="egress",
            next_actions=frozenset({"X.send"}), next_unfollowed=frozenset({"X.tag", "X.mirror"}))
        rows = Rows()
        preflight._chain_rows(rows, route_binding, [(1, binding)])
        self.assertEqual(rows.rows[1][2],
                         "X.hops's mirror, tag take no parameter 'egress': a route whose next id "
                         "names a row with one of those actions is left out of /stats/flow and "
                         "counted in unrendered_entries")

    def test_owner_ndtwin_written_into_package_json_fails_here(self):
        path = os.path.join(self.pkg, "package.json")
        data = common.load_json(path)
        data["roles"]["ipv4_route"]["owner"] = "ndtwin"
        with open(path, "w", encoding="utf-8") as fh:
            fh.write(common.dumps(data))
        status, _label, detail = self.row("roles")
        self.assertEqual(status, preflight.FAIL)
        self.assertIn("read-only", detail)


if __name__ == "__main__":
    unittest.main(verbosity=2)
