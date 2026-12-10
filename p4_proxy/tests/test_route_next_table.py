"""
A route role that goes through one next-hop table: `route` sets a next id, `nexthop` sets the port.

[Co-developed with claude code -- Adam]

ONOS fabric.p4 forwards in two steps (routing_v4 -> next.simple): the route table's action only
sets a next id, and the next table, keyed on that id, sets the egress port. `roles.ipv4_route`
can name that chain (`params.next_id` plus a `next` block), and the proxy then renders each route
row with the port its next row sets, so the kernel gets the same `nw_dst -> OUTPUT:<port>` rows
it gets from a one-step route table.

Everything here runs on fixtures/two_step_route, whose next ids are unrelated to port numbers
(s1 routes 10.0.3.3 to next id 42, which sends out port 3, and 10.0.2.2 to 300, out port 2). A
package that numbers each next id after the port it leads to cannot tell code that renders a
route's next id as its port from code that follows the next table; this one can. The route
action's parameter (nid), the next table's key (meta.hop_ref) and the role's key (next_id) are
three different names, and fwd takes the port as its second parameter.

What is asserted:
  * `resolve` binds the chain and refuses each shape it cannot follow, by its own test (owner
    ndtwin, an action-profile or selector next table, a next key that is not EXACT or not as wide
    as the next id, no next action that sets the port, a port too narrow for the topology, ...);
  * the manifest shape is checked by app_package, and its key tuples agree with route_binding's;
  * the renderer joins route to next row by the integer value of the next id, lists the route
    row's own match, counters and install age at the priority of its prefix length (so a host
    route wins over a covering prefix), and leaves out and counts every route it cannot follow
    (no next row, a next row whose action sets no port, a route row that sets no next id), never
    raising on what it cannot read;
  * the endpoint and the proxy's client factory carry the chain end to end, and NDTwin's route
    writes to such a switch are refused as for any package-owned table.

unittest rather than pytest because tools/test_workflow/l1_unit_tests.sh executes each of these
files directly and parses "Ran N tests".
"""

from __future__ import annotations

import copy
import json
import os
import shutil
import socket
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
PROXY_DIR = os.path.dirname(HERE)
REPO = os.path.dirname(PROXY_DIR)
sys.path.insert(0, PROXY_DIR)
# Before anything imports `main`: its table-entry journals go to a temp directory, never to the
# checkout's .run/ (tests/journal_isolation.py).
sys.path.append(HERE)
import journal_isolation  # noqa: E402,F401
sys.path.insert(0, os.path.join(PROXY_DIR, "mininet"))

from proxy_agent import route_binding  # noqa: E402
from proxy_agent import ryu_flow_stats as rf  # noqa: E402
from proxy_agent.route_binding import RouteBinding, RouteBindingError  # noqa: E402
from proxy_agent.rule_install_times import RuleInstallTimes  # noqa: E402

import app_package  # noqa: E402

try:
    from google.protobuf import text_format
    from p4.config.v1 import p4info_pb2

    HAVE_PROTOBUF = True
except ImportError:  # pragma: no cover -- depends on the interpreter L1 picks
    HAVE_PROTOBUF = False

try:
    import grpc  # noqa: F401

    import proxy_agent.main as main
    from proxy_agent import api_routes
    from proxy_agent.p4_client import RouteWriteUnsupported

    HAVE_P4RUNTIME = True
except ImportError:  # pragma: no cover
    HAVE_P4RUNTIME = False

FIXTURE = os.path.join(HERE, "fixtures", "two_step_route")
P4INFO = os.path.join(FIXTURE, "build", "two_step_route.p4.p4info.txtpb")

#: two_step_route.p4's chain, as package.json spells it.
CHAIN = {"owner": "package", "table": "HopIngress.route", "match_field": "hdr.ip4.dst",
         "action": "HopIngress.set_next", "params": {"next_id": "nid"},
         "next": {"table": "HopIngress.nexthop", "match_field": "meta.hop_ref",
                  "port": "egress"}}


def chain(**changes):
    """CHAIN with fields replaced; `params` and `next` merge rather than replace."""
    out = copy.deepcopy(CHAIN)
    for key in ("params", "next"):
        if key in changes:
            out[key].update(changes.pop(key))
    out.update(changes)
    return out


def a_p4info():
    p4info = p4info_pb2.P4Info()
    with open(P4INFO) as fh:
        text_format.Merge(fh.read(), p4info)
    return p4info


def _canonical(value):
    """An integer as P4Runtime's canonical bytestring (big-endian, no leading zeros)."""
    return value.to_bytes(max(1, (value.bit_length() + 7) // 8), "big")


def rows_of(switch):
    """fixtures/two_step_route/pod-topo/s<switch>-runtime.json as read_table_entries reports it."""
    with open(os.path.join(FIXTURE, "pod-topo", f"s{switch}-runtime.json")) as fh:
        entries = json.load(fh)["table_entries"]
    rows = []
    for entry in entries:
        match = {}
        for field, value in (entry.get("match") or {}).items():
            if isinstance(value, list) and isinstance(value[1], int):
                match[field] = {"type": "lpm", "value": socket.inet_aton(value[0]),
                                "prefix_len": value[1]}
            elif isinstance(value, list):
                match[field] = {"type": "ternary", "value": socket.inet_aton(value[0]),
                                "mask": socket.inet_aton(value[1])}
            else:
                match[field] = {"type": "exact", "value": _canonical(value)}
        params = {name: (bytes.fromhex(value.replace(":", "")) if isinstance(value, str)
                         else _canonical(value))
                  for name, value in (entry.get("action_params") or {}).items()}
        rows.append({"table": entry["table"], "priority": int(entry.get("priority") or 0),
                     "is_default": bool(entry.get("default_action")), "match": match,
                     "action": {"name": entry["action_name"], "params": params}})
    return rows


def a_chain_binding():
    """What `resolve(CHAIN, two_step_route's p4info)` returns, spelled out, so the renderer's tests
    do not depend on protobuf."""
    return RouteBinding(
        table="HopIngress.route", match_field="hdr.ip4.dst", action="HopIngress.set_next",
        dst_mac_param=None, port_param=None, owner="package", source="package",
        port_bitwidth=9, next_table="HopIngress.nexthop", next_match_field="meta.hop_ref",
        next_id_param="nid", next_id_bitwidth=16, next_port_param="egress",
        next_actions=frozenset({"HopIngress.fwd", "HopIngress.send"}),
        next_unfollowed=frozenset({"HopIngress.tag"}))


def a_route(dst="10.0.4.4", nid=b"\x68", action="HopIngress.set_next", prefix=32):
    return {"table": "HopIngress.route", "priority": 0, "is_default": False,
            "match": {"hdr.ip4.dst": {"type": "lpm", "value": socket.inet_aton(dst),
                                      "prefix_len": prefix}},
            "action": {"name": action, "params": {"nid": nid}}}


def a_next(nid=b"\x68", port=b"\x04", action="HopIngress.send", table="HopIngress.nexthop"):
    params = {"egress": port} if port is not None else {"vlan": b"\x08"}
    return {"table": table, "priority": 0, "is_default": False,
            "match": {"meta.hop_ref": {"type": "exact", "value": nid}},
            "action": {"name": action, "params": params}}


def render(rows, binding=None, install_times=None):
    body, left_out = rf.render_flow_stats_counted(
        1, rows, install_times=install_times,
        binding=a_chain_binding() if binding is None else binding)
    return body["1"], left_out


def ports_by_destination(flows):
    return {f["match"]["nw_dst"]: f["actions"] for f in flows}


# --- resolve ------------------------------------------------------------------------------------


@unittest.skipUnless(HAVE_PROTOBUF, "protobuf / p4runtime not available in this interpreter")
class ResolvingAChainTest(unittest.TestCase):
    """The chain binds, to the full names read_table_entries reports."""

    def setUp(self):
        self.p4info = a_p4info()

    def test_the_chain_resolves_to_its_route_and_next_table_names(self):
        b = route_binding.resolve(CHAIN, self.p4info)
        self.assertEqual((b.table, b.match_field, b.action),
                         ("HopIngress.route", "hdr.ip4.dst", "HopIngress.set_next"))
        self.assertEqual((b.next_table, b.next_match_field, b.next_id_param, b.next_port_param),
                         ("HopIngress.nexthop", "meta.hop_ref", "nid", "egress"))
        self.assertEqual((b.next_id_bitwidth, b.next_port_bitwidth), (16, 9))
        self.assertEqual((b.owner, b.source), ("package", "package"))

    def test_the_followed_actions_are_the_next_tables_actions_that_set_the_port(self):
        b = route_binding.resolve(CHAIN, self.p4info)
        self.assertEqual(b.next_actions, frozenset({"HopIngress.fwd", "HopIngress.send"}))
        # tag takes no `egress`; discard is @defaultonly and is neither.
        self.assertEqual(b.next_unfollowed, frozenset({"HopIngress.tag"}))

    def test_the_spelled_out_binding_the_renderer_tests_use_is_what_resolve_returns(self):
        self.assertEqual(route_binding.resolve(CHAIN, self.p4info), a_chain_binding())

    def test_a_chain_binding_names_no_one_step_mac_or_port_parameter(self):
        b = route_binding.resolve(CHAIN, self.p4info)
        self.assertEqual((b.dst_mac_param, b.port_param), (None, None))

    def test_aliases_resolve_to_the_full_names(self):
        b = route_binding.resolve(chain(table="route", action="set_next",
                                        next={"table": "nexthop"}), self.p4info)
        self.assertEqual((b.table, b.action, b.next_table),
                         ("HopIngress.route", "HopIngress.set_next", "HopIngress.nexthop"))
        self.assertEqual(b.next_actions, frozenset({"HopIngress.fwd", "HopIngress.send"}))

    def test_an_owner_left_out_is_package(self):
        role = chain()
        del role["owner"]
        self.assertEqual(route_binding.resolve(role, self.p4info).owner, "package")

    def test_a_chain_named_by_aliases_resolves_and_joins(self):
        binding = route_binding.resolve(chain(table="route", action="set_next",
                                              next={"table": "nexthop"}), self.p4info)
        flows, _ = render(rows_of(3), binding=binding)
        self.assertEqual(ports_by_destination(flows)["10.0.4.4"], ["OUTPUT:2"])

    def test_a_loaded_chain_resolves_through_its_manifest_to_the_same_binding(self):
        loaded = app_package.parse_roles({"ipv4_route": CHAIN}, "package.json").ipv4_route
        self.assertEqual(route_binding.resolve(loaded.as_manifest(), self.p4info),
                         route_binding.resolve(CHAIN, self.p4info))

    def test_an_action_ref_the_p4info_does_not_describe_is_skipped(self):
        for table in self.p4info.tables:
            if table.preamble.name == "HopIngress.nexthop":
                table.action_refs.add().id = 1
        self.assertEqual(route_binding.resolve(CHAIN, self.p4info).next_actions,
                         frozenset({"HopIngress.fwd", "HopIngress.send"}))

    def test_a_port_that_fits_the_topology_is_not_refused(self):
        self.assertEqual(route_binding.resolve(CHAIN, self.p4info, max_port=510).next_table,
                         "HopIngress.nexthop")

    def test_the_narrowest_followed_port_width_is_the_bindings(self):
        for action in self.p4info.actions:
            if action.preamble.name == "HopIngress.send":
                action.params[0].bitwidth = 8
        self.assertEqual(route_binding.resolve(CHAIN, self.p4info).next_port_bitwidth, 8)

    def test_a_one_step_binding_has_no_next_port_width(self):
        self.assertEqual(route_binding.BASELINE.next_port_bitwidth, 0)

    def test_the_capability_words_are_the_package_owners(self):
        b = route_binding.resolve(CHAIN, self.p4info)
        self.assertEqual((route_binding.capability_word(b), route_binding.source_word(b)),
                         ("package", "package"))

    def test_the_text_pre_flight_prints_names_both_tables_and_the_followed_actions(self):
        b = route_binding.resolve(CHAIN, self.p4info)
        self.assertEqual(
            route_binding.describe_chain(b),
            "HopIngress.route hdr.ip4.dst -> HopIngress.set_next(nid bit<16>) -> "
            "HopIngress.nexthop meta.hop_ref -> egress bit<9> (followed: fwd, send), "
            "owner package")


@unittest.skipUnless(HAVE_PROTOBUF, "protobuf / p4runtime not available in this interpreter")
class AChainIsRefusedTest(unittest.TestCase):
    """Each shape the join cannot follow is refused at binding, naming why."""

    def setUp(self):
        self.p4info = a_p4info()

    def refused(self, role, max_port=None):
        with self.assertRaises(RouteBindingError) as caught:
            route_binding.resolve(role, self.p4info, max_port=max_port, where="s1: roles.ipv4_route")
        return str(caught.exception)

    def test_owner_ndtwin_is_refused_the_chain_is_read_only(self):
        self.assertIn("a route through a next-hop table is read-only",
                      self.refused(chain(owner="ndtwin")))

    def test_an_owner_outside_the_two_words(self):
        self.assertIn("owner: must be one of", self.refused(chain(owner="nobody")))

    def test_a_role_missing_a_key_is_refused_naming_it(self):
        role = chain()
        del role["table"]
        self.assertIn("s1: roles.ipv4_route: missing ['table']", self.refused(role))

    def test_a_next_id_with_no_width_is_refused(self):
        for action in self.p4info.actions:
            if action.preamble.name == "HopIngress.set_next":
                action.params[0].bitwidth = 0
        message = self.refused(CHAIN)
        self.assertIn("params.next_id: HopIngress.set_next.nid has no width in this p4info",
                      message)
        self.assertNotIn("must be the same width", message)

    def test_a_port_with_no_width_is_refused(self):
        for action in self.p4info.actions:
            if action.preamble.name == "HopIngress.send":
                action.params[0].bitwidth = 0
        self.assertIn("next.port: HopIngress.send.egress has no width in this p4info",
                      self.refused(CHAIN))

    def test_a_route_table_behind_an_action_profile_is_refused_with_why(self):
        self.assertIn("table: HopIngress.route_prof is implemented with an action profile",
                      self.refused(chain(table="HopIngress.route_prof")))

    def test_an_action_selector_next_table_is_refused_with_why(self):
        message = self.refused(chain(next={"table": "HopIngress.nexthop_sel"}))
        self.assertIn("s1: roles.ipv4_route.next.table: HopIngress.nexthop_sel is implemented "
                      "with an action profile or selector", message)

    def test_a_next_key_that_is_not_exact(self):
        self.assertIn("HopIngress.nexthop_lpm.meta.hop_ref is a LPM match; a next id is "
                      "matched EXACT", self.refused(chain(next={"table": "HopIngress.nexthop_lpm"})))

    def test_a_next_key_wider_than_the_next_id(self):
        message = self.refused(chain(next={"table": "HopIngress.nexthop_wide",
                                           "match_field": "meta.hop_ref32"}))
        self.assertIn("HopIngress.nexthop_wide.meta.hop_ref32 is 32 bits and "
                      "HopIngress.set_next.nid is 16", message)

    def test_a_next_id_wider_than_the_next_key(self):
        message = self.refused(chain(action="HopIngress.set_next_wide"))
        self.assertIn("HopIngress.nexthop.meta.hop_ref is 16 bits and "
                      "HopIngress.set_next_wide.nid is 32", message)

    def test_a_next_table_with_a_second_key(self):
        self.assertIn("HopIngress.nexthop_pair matches on ['meta.hop_ref', "
                      "'standard_metadata.ingress_port']",
                      self.refused(chain(next={"table": "HopIngress.nexthop_pair"})))

    def test_a_next_match_field_the_next_table_does_not_have(self):
        self.assertIn("next.match_field: HopIngress.nexthop has no match field 'meta.vlan'",
                      self.refused(chain(next={"match_field": "meta.vlan"})))

    def test_a_next_table_the_pipeline_does_not_have(self):
        self.assertIn("next.table: 'HopIngress.nope' is not a table of this pipeline",
                      self.refused(chain(next={"table": "HopIngress.nope"})))

    def test_a_next_table_with_no_action_that_sets_the_port(self):
        self.assertIn("next.port: no action of HopIngress.nexthop_tags takes a parameter "
                      "'egress'", self.refused(chain(next={"table": "HopIngress.nexthop_tags"})))

    def test_a_port_too_narrow_for_the_topology(self):
        self.assertIn("next.port: HopIngress.fwd.egress is 9 bits and the topology gives this "
                      "switch port 600", self.refused(CHAIN, max_port=600))

    def test_a_route_action_with_a_second_parameter(self):
        self.assertIn("HopIngress.set_next_tagged also takes ['tos']",
                      self.refused(chain(action="HopIngress.set_next_tagged")))

    def test_a_next_id_parameter_the_route_action_does_not_take(self):
        self.assertIn("params.next_id: HopIngress.set_next has no parameter 'nope'",
                      self.refused(chain(params={"next_id": "nope"})))

    def test_a_route_action_the_route_table_does_not_list(self):
        self.assertIn("HopIngress.send is not one of HopIngress.route's actions",
                      self.refused(chain(action="HopIngress.send")))

    def test_a_route_action_the_pipeline_does_not_have(self):
        self.assertIn("action: 'HopIngress.nope' is not an action of this pipeline",
                      self.refused(chain(action="HopIngress.nope")))

    def test_a_route_table_the_pipeline_does_not_have(self):
        self.assertIn("table: 'HopIngress.nope' is not a table of this pipeline",
                      self.refused(chain(table="HopIngress.nope")))

    def test_a_route_match_that_is_not_lpm(self):
        self.assertIn("HopIngress.acl.hdr.ip4.src is a TERNARY match",
                      self.refused(chain(table="HopIngress.acl", match_field="hdr.ip4.src")))

    def test_a_route_match_that_is_not_32_bits(self):
        message = self.refused(chain(table="HopIngress.nexthop_lpm", match_field="meta.hop_ref"))
        self.assertIn("HopIngress.nexthop_lpm.meta.hop_ref is 16 bits; an IPv4 destination is 32",
                      message)
        self.assertNotIn("is a LPM match", message)

    def test_a_route_table_with_a_second_key(self):
        self.assertIn("a route table matches on the destination alone",
                      self.refused(chain(table="HopIngress.nexthop_pair",
                                         match_field="meta.hop_ref")))

    def test_a_route_match_field_the_table_does_not_have(self):
        self.assertIn("match_field: HopIngress.route has no match field 'hdr.ip4.src'",
                      self.refused(chain(match_field="hdr.ip4.src")))

    def test_a_mac_parameter_beside_a_next_id_is_refused(self):
        self.assertIn("params: a route through a next-hop table names exactly ['next_id']",
                      self.refused(chain(params={"dst_mac": "dmac"})))

    def test_a_next_block_missing_a_key(self):
        role = chain()
        del role["next"]["port"]
        self.assertIn("next: must carry exactly ['table', 'match_field', 'port']",
                      self.refused(role))

    def test_a_next_block_that_is_not_an_object(self):
        self.assertIn("next: must be an object, got list", self.refused(dict(CHAIN, next=[])))

    def test_a_key_inside_the_next_block_beyond_the_three_is_reserved(self):
        for key in ("next", "params", "pinned", "actions"):
            with self.subTest(key=key):
                self.assertIn(f"next.{key}: reserved", self.refused(chain(next={key: {}})))

    def test_every_problem_is_reported_not_just_the_first(self):
        message = self.refused(chain(action="HopIngress.set_next_tagged",
                                     next={"table": "HopIngress.nexthop_sel"}), max_port=600)
        self.assertIn("also takes ['tos']", message)
        self.assertIn("is implemented with an action profile or selector", message)


# --- the manifest shape -------------------------------------------------------------------------


class TheTwoStepShapeTest(unittest.TestCase):
    """app_package checks the second shape of roles.ipv4_route, and nothing more."""

    def parsed(self, route):
        return app_package.parse_roles({"ipv4_route": route}, "package.json").ipv4_route

    def refused(self, route):
        with self.assertRaises(app_package.AppPackageError) as caught:
            self.parsed(route)
        return str(caught.exception)

    def test_the_chain_loads_and_round_trips_to_what_package_json_says(self):
        role = self.parsed(CHAIN)
        self.assertEqual((role.next_id, role.next_table, role.next_match_field, role.next_port),
                         ("nid", "HopIngress.nexthop", "meta.hop_ref", "egress"))
        self.assertEqual(role.as_manifest(), CHAIN)

    def test_the_one_step_shape_carries_no_next_fields(self):
        role = self.parsed({"owner": "package", "table": "t", "match_field": "m",
                            "action": "a", "params": {"dst_mac": "d", "port": "p"}})
        self.assertIsNone(role.next_table)
        self.assertNotIn("next", role.as_manifest())

    def test_an_owner_left_out_is_package(self):
        route = chain()
        del route["owner"]
        self.assertEqual(self.parsed(route).owner, "package")

    def test_an_owner_outside_the_two_words_is_refused(self):
        self.assertIn("roles.ipv4_route.owner must be one of", self.refused(chain(owner="x")))

    def test_an_unknown_key_beside_the_next_block_is_refused_naming_it(self):
        self.assertIn("unknown ['nexthop']", self.refused(dict(CHAIN, nexthop={})))

    def test_params_that_are_not_an_object_are_refused(self):
        self.assertIn("roles.ipv4_route.params must be an object",
                      self.refused(dict(CHAIN, params="nid")))

    def test_params_without_the_next_id_are_refused_naming_it(self):
        self.assertIn("missing ['next_id']", self.refused(dict(CHAIN, params={})))

    def test_owner_ndtwin_is_refused_the_chain_is_read_only(self):
        self.assertIn("a route through a next-hop table is read-only",
                      self.refused(chain(owner="ndtwin")))

    def test_a_mac_parameter_beside_a_next_block_is_refused(self):
        self.assertIn("params must carry exactly ['next_id']",
                      self.refused(chain(params={"dst_mac": "dmac"})))

    def test_a_next_block_inside_the_next_block_is_refused_as_reserved(self):
        message = self.refused(chain(next={"next": {"table": "x", "match_field": "y",
                                                    "port": "z"}}))
        self.assertIn("roles.ipv4_route.next.next: reserved", message)
        self.assertIn("this format follows one next-hop table", message)

    def test_every_other_key_inside_the_next_block_is_reserved_by_name(self):
        for key in ("params", "pinned", "actions"):
            with self.subTest(key=key):
                self.assertIn(f"roles.ipv4_route.next.{key}: reserved",
                              self.refused(chain(next={key: {}})))

    def test_a_one_step_role_with_a_next_id_parameter_and_no_next_block_is_refused(self):
        self.assertIn("params must carry exactly ['dst_mac', 'port']; missing ['dst_mac', "
                      "'port'], unknown ['next_id']",
                      self.refused({k: v for k, v in CHAIN.items() if k != "next"}))

    def test_a_one_step_role_missing_its_port_is_refused(self):
        self.assertIn("params must carry exactly ['dst_mac', 'port']; missing ['port']",
                      self.refused({"table": "t", "match_field": "m", "action": "a",
                                    "params": {"dst_mac": "d"}}))

    def test_a_next_block_missing_a_key_is_refused_naming_it(self):
        route = chain()
        del route["next"]["match_field"]
        self.assertIn("missing ['match_field']", self.refused(route))

    def test_a_next_block_with_an_unknown_key_is_refused_naming_it(self):
        self.assertIn("roles.ipv4_route.next.ports: reserved",
                      self.refused(chain(next={"ports": "x"})))

    def test_a_next_block_that_is_not_an_object(self):
        self.assertIn("roles.ipv4_route.next must be an object", self.refused(dict(CHAIN, next=[])))

    def test_an_empty_name_in_the_next_block(self):
        self.assertIn("roles.ipv4_route.next.port must be a non-empty string",
                      self.refused(chain(next={"port": ""})))

    def test_an_empty_next_id_name(self):
        self.assertIn("roles.ipv4_route.params.next_id must be a non-empty string",
                      self.refused(chain(params={"next_id": ""})))

    def test_the_loader_and_the_resolver_agree_on_the_chain_keys(self):
        self.assertEqual(app_package.ROLE_NEXT_KEYS, route_binding.NEXT_KEYS)
        self.assertEqual(app_package.ROLE_NEXT_PARAM_KEYS, route_binding.NEXT_PARAM_KEYS)


# --- the join -----------------------------------------------------------------------------------


class TheJoinRendersThePortTheNextRowSetsTest(unittest.TestCase):
    """A route row is listed with its next row's port: never its next id."""

    def test_each_s1_route_leaves_by_the_port_its_next_row_sets_not_by_its_next_id(self):
        flows, _ = render(rows_of(1))
        self.assertEqual(ports_by_destination(flows),
                         {"10.0.1.1": ["OUTPUT:1"], "10.0.2.2": ["OUTPUT:2"],
                          "10.0.3.3": ["OUTPUT:3"], "10.0.4.4": ["OUTPUT:4"],
                          "10.0.5.0/24": ["OUTPUT:3"], "10.0.5.5": ["OUTPUT:4"],
                          "10.0.6.0/24": ["OUTPUT:3"], "10.0.7.7": []})

    def test_a_host_route_is_listed_above_its_covering_prefix(self):
        # 10.0.5.0/24 -> next 1000 -> port 3 and 10.0.5.5/32 -> next 2000 -> port 4, both joined.
        # The kernel takes the highest priority, so the priority is the prefix length: listed at
        # one priority, which of the two applies to 10.0.5.5 would be up to the kernel's table.
        by_dst = {f["match"]["nw_dst"]: f for f in render(rows_of(1))[0]}
        self.assertEqual((by_dst["10.0.5.5"]["priority"], by_dst["10.0.5.5"]["actions"]),
                         (32, ["OUTPUT:4"]))
        self.assertEqual((by_dst["10.0.5.0/24"]["priority"], by_dst["10.0.5.0/24"]["actions"]),
                         (24, ["OUTPUT:3"]))

    def test_on_s2_the_next_ids_follow_no_pattern_of_the_ports(self):
        flows, left_out = render(rows_of(2))
        self.assertEqual(ports_by_destination(flows),
                         {"10.0.3.3": ["OUTPUT:1"], "10.0.4.4": ["OUTPUT:2"],
                          "10.0.1.1": ["OUTPUT:4"], "10.0.2.2": ["OUTPUT:3"]})
        self.assertEqual(left_out, 0)

    def test_routes_sharing_a_next_row_keep_their_own_counters_and_ages(self):
        clock = [1000.0]
        times = RuleInstallTimes(monotonic=lambda: clock[0], wall=lambda: 1_700_000_000.0)
        one, two, hop = a_route(dst="10.0.1.1"), a_route(dst="10.0.2.2"), a_next(port=b"\x01")
        one["counters"] = {"bytes": 100, "packets": 1}
        two["counters"] = {"bytes": 200, "packets": 2}
        hop["counters"] = {"bytes": 99999, "packets": 999}
        times.record(1, one["table"], one["priority"], one["match"], writer="api")
        clock[0] += 5
        times.record(1, two["table"], two["priority"], two["match"], writer="api")
        clock[0] += 2
        by_dst = {f["match"]["nw_dst"]: f for f in render([one, two, hop], install_times=times)[0]}
        self.assertEqual([(by_dst[d]["byte_count"], by_dst[d]["packet_count"],
                           by_dst[d]["duration_sec"]) for d in ("10.0.1.1", "10.0.2.2")],
                         [(100, 1, 7), (200, 2, 2)])

    def test_two_routes_that_share_a_next_id_are_both_listed(self):
        flows, left_out = render(rows_of(3))
        self.assertEqual(ports_by_destination(flows),
                         {"10.0.1.1": ["OUTPUT:1"], "10.0.2.2": ["OUTPUT:1"],
                          "10.0.3.3": ["OUTPUT:2"], "10.0.4.4": ["OUTPUT:2"]})
        self.assertEqual(left_out, 0)

    def test_a_padded_next_id_joins_its_canonical_next_key(self):
        flows, left_out = render([a_route(nid=b"\x00\x68"), a_next(nid=b"\x68", port=b"\x02")])
        self.assertEqual((ports_by_destination(flows), left_out),
                         ({"10.0.4.4": ["OUTPUT:2"]}, 0))

    def test_a_canonical_next_id_joins_a_padded_next_key(self):
        flows, left_out = render([a_route(nid=b"\x68"), a_next(nid=b"\x00\x68", port=b"\x02")])
        self.assertEqual((ports_by_destination(flows), left_out),
                         ({"10.0.4.4": ["OUTPUT:2"]}, 0))

    def test_the_next_row_may_come_before_or_after_the_route(self):
        flows, _ = render([a_next(port=b"\x03"), a_route()])
        self.assertEqual(ports_by_destination(flows), {"10.0.4.4": ["OUTPUT:3"]})

    def test_the_listed_row_is_the_route_rows_match_at_its_prefix_length(self):
        route = a_route(dst="10.0.4.0", prefix=24)
        route["priority"] = 7
        flows, _ = render([route, a_next()])
        self.assertEqual((flows[0]["match"], flows[0]["priority"], flows[0]["table_id"]),
                         ({"nw_dst": "10.0.4.0/24", "dl_type": 2048}, 24, 0))

    def test_the_counters_are_the_route_rows_not_the_next_rows(self):
        route, nxt = a_route(), a_next()
        route["counters"] = {"bytes": 1500, "packets": 3}
        nxt["counters"] = {"bytes": 99999, "packets": 999}
        flows, _ = render([route, nxt])
        self.assertEqual((flows[0]["byte_count"], flows[0]["packet_count"]), (1500, 3))

    def test_the_install_age_is_looked_up_under_the_route_rows_own_priority(self):
        clock = [1000.0]
        times = RuleInstallTimes(monotonic=lambda: clock[0], wall=lambda: 1_700_000_000.0)
        route = a_route()
        route["priority"] = 7
        times.record(1, route["table"], 7, route["match"], writer="api")
        clock[0] += 3
        flows, _ = render([route, a_next()], install_times=times)
        self.assertEqual((flows[0]["priority"], flows[0]["duration_sec"]), (32, 3))

    def test_the_install_age_is_the_route_rows(self):
        clock = [1000.0]
        times = RuleInstallTimes(monotonic=lambda: clock[0], wall=lambda: 1_700_000_000.0)
        route, nxt = a_route(), a_next()
        times.record(1, route["table"], route["priority"], route["match"], writer="api")
        clock[0] += 7
        flows, _ = render([route, nxt], install_times=times)
        self.assertEqual(flows[0]["duration_sec"], 7)

    def test_a_next_row_recorded_alone_dates_no_route(self):
        clock = [1000.0]
        times = RuleInstallTimes(monotonic=lambda: clock[0], wall=lambda: 1_700_000_000.0)
        route, nxt = a_route(), a_next()
        times.record(1, nxt["table"], nxt["priority"], nxt["match"], writer="api")
        clock[0] += 7
        flows, _ = render([route, nxt], install_times=times)
        self.assertEqual((flows[0]["duration_sec"], flows[0]["duration_nsec"]), (0, 0))

    def test_the_join_leaves_the_shared_vocabulary_as_it_was(self):
        # Asserted against what the module declares, not against a copy taken first: an earlier
        # test in the same process may already have rendered through a chain.
        render(rows_of(1))
        self.assertNotIn("hdr.ip4.dst", rf.FIELD_TO_RYU)
        self.assertEqual(
            dict(rf.FIELD_TO_RYU),
            {route_binding.BASELINE.match_field: "nw_dst", "hdr.ipv4.srcAddr": "nw_src",
             "hdr.ipv4.protocol": "nw_proto", "meta.l4_src_port": "tp_src",
             "meta.l4_dst_port": "tp_dst", "standard_metadata.ingress_port": "in_port"})

    def test_the_join_leaves_the_shared_forwarding_actions_as_they_were(self):
        render(rows_of(1))
        for followed in a_chain_binding().next_actions | {"HopIngress.set_next"}:
            self.assertNotIn(followed, rf.FORWARDING_ACTIONS)
        self.assertEqual(
            dict(rf.FORWARDING_ACTIONS),
            {route_binding.BASELINE.action: route_binding.BASELINE.port_param,
             "MyIngress.forward_l2": "port"})

    def test_the_joined_body_is_the_one_a_one_step_table_with_the_same_routes_gives(self):
        # What the kernel is handed cannot tell the two pipelines apart, which is why it needs
        # no change: the same destinations and ports, rendered through a one-step binding.
        one_step = RouteBinding(table="HopIngress.route", match_field="hdr.ip4.dst",
                                action="HopIngress.forward", dst_mac_param="dmac",
                                port_param="egress", owner="package", source="package")
        rows = []
        for dst, port in (("10.0.1.1", 1), ("10.0.2.2", 2), ("10.0.3.3", 3), ("10.0.4.4", 4)):
            row = a_route(dst=dst, action="HopIngress.forward")
            row["action"]["params"] = {"egress": bytes([port]), "dmac": bytes(6)}
            rows.append(row)
        two_step = [dict(f, priority=0) for f in render(rows_of(3))[0]]
        for row, port in zip(rows, (1, 1, 2, 2)):
            row["action"]["params"]["egress"] = bytes([port])
        self.assertEqual(json.dumps(sorted(two_step, key=json.dumps), sort_keys=True),
                         json.dumps(sorted(render(rows, binding=one_step)[0], key=json.dumps),
                                    sort_keys=True))


class WhatTheJoinCannotFollowIsLeftOutAndCountedTest(unittest.TestCase):
    """Absent from the body and counted in unrendered_entries -- never described wrongly."""

    def test_a_route_whose_next_id_has_no_next_row_is_absent(self):
        flows, _ = render([a_route(), a_route(dst="10.0.9.9", nid=b"\xc7"), a_next()])
        self.assertEqual(list(ports_by_destination(flows)), ["10.0.4.4"])

    def test_a_route_whose_next_id_has_no_next_row_is_counted(self):
        self.assertEqual(render([a_route(dst="10.0.9.9", nid=b"\xc7"), a_next()])[1], 1)

    def test_a_route_to_a_next_row_whose_action_sets_no_port_is_absent_and_counted(self):
        flows, left_out = render([a_route(nid=b"\x6c"),
                                  a_next(nid=b"\x6c", port=None, action="HopIngress.tag")])
        self.assertEqual((flows, left_out), ([], 1))

    def test_a_next_row_whose_followed_action_lacks_the_port_value_is_not_read_as_port_zero(self):
        nxt = a_next()
        nxt["action"]["params"] = {}
        self.assertEqual(render([a_route(), nxt]), ([], 1))

    def test_a_next_row_whose_action_is_not_a_followed_one_is_not_followed(self):
        # It carries a parameter called `egress`, but its action is not one the binding follows.
        self.assertEqual(render([a_route(), a_next(action="HopIngress.mirror")]), ([], 1))

    def test_a_next_row_without_its_key_names_no_next_id(self):
        nxt = a_next(nid=b"\x00", port=b"\x02")
        nxt["match"] = {}
        route = a_route(nid=b"\x00")
        self.assertEqual(render([route, nxt]), ([], 1))

    def test_a_route_row_with_no_next_id_value_is_not_read_as_next_id_zero(self):
        route = a_route()
        route["action"]["params"] = {}
        self.assertEqual(render([route, a_next(nid=b"\x00", port=b"\x02")]), ([], 1))

    def test_a_route_row_whose_action_is_not_the_declared_one_is_absent_and_counted(self):
        self.assertEqual(render([a_route(action="HopIngress.set_next_tagged"), a_next()]),
                         ([], 1))

    def test_a_route_row_that_sets_no_next_id_is_not_read_as_a_drop(self):
        # In a two-step pipeline NoAction on the route table leaves whatever next id an earlier
        # table set, and the next table still runs: rendering it as a drop would be a guess.
        self.assertEqual(render([a_route(action="NoAction"), a_next()]), ([], 1))

    def test_a_route_row_with_an_action_neither_bound_nor_a_drop_is_counted(self):
        # fabric.p4's routing_v4 lists nop_routing_v4 beside set_next_id_routing_v4.
        self.assertEqual(render([a_route(action="HopIngress.nop_route"), a_next()]), ([], 1))
        self.assertEqual(render([a_route(action="HopIngress.discard"), a_next()]), ([], 1))

    def test_a_route_row_with_a_drop_action_is_listed_as_a_drop(self):
        flows, left_out = render([a_route(action="HopIngress.drop"), a_next()])
        self.assertEqual(([f["actions"] for f in flows], flows[0]["priority"], left_out),
                         ([[]], 32, 0))

    def test_a_host_route_with_no_next_row_under_a_covering_prefix_is_left_out_and_counted(self):
        # 10.0.6.6/32 -> next 2222, which has no next row. The /32 is absent and counted, so the
        # flow to 10.0.6.6 follows the /24's row: the covering route's path.
        flows, left_out = render([r for r in rows_of(1)
                                  if r["table"] != "HopIngress.route"
                                  or (r["match"].get("hdr.ip4.dst") or {}).get("value", b"")[:3]
                                  == b"\x0a\x00\x06"])
        self.assertEqual((ports_by_destination(flows), left_out),
                         ({"10.0.6.0/24": ["OUTPUT:3"]}, 3))

    def test_a_row_of_another_table_on_the_same_key_is_ignored_and_counted(self):
        # nexthop_alt is keyed on the same field and its action has a parameter called egress,
        # with another port. Only the bound next table is joined.
        rows = [a_route(nid=b"\x23\x29"), a_next(nid=b"\x23\x29", port=b"\x04"),
                a_next(nid=b"\x23\x29", port=b"\x02", table="HopIngress.nexthop_alt")]
        for order in (rows, rows[::-1]):
            with self.subTest(alt_first=order is not rows):
                flows, left_out = render(order)
                self.assertEqual((ports_by_destination(flows), left_out),
                                 ({"10.0.4.4": ["OUTPUT:4"]}, 1))

    def test_rows_the_join_cannot_read_are_counted_and_never_raise(self):
        no_action = a_route(dst="10.0.1.1")
        no_action["action"] = None             # a route table behind an action profile
        empty_default = a_next()
        empty_default.update(is_default=True, match={}, action={"name": "HopIngress.discard",
                                                                 "params": {}})
        portless = a_next(nid=b"\x69")
        portless["action"]["params"] = {}      # a followed action read back without its port
        rows = [no_action, empty_default, a_route(dst="10.0.2.2", nid=b"\x69"), portless]
        self.assertEqual(render(rows), ([], 2))

    def test_a_route_row_whose_match_cannot_be_said_is_counted(self):
        route = a_route()
        route["match"] = {"meta.nothing_ryu_knows": {"type": "exact", "value": b"\x01"}}
        self.assertEqual(render([route, a_next()]), ([], 1))

    def test_the_next_tables_rows_are_never_listed(self):
        flows, _ = render(rows_of(3))
        self.assertEqual(len(flows), 4)

    def test_the_next_tables_rows_are_never_counted(self):
        # s3: four routes, two next rows, the route table's default -- nothing left out.
        self.assertEqual(render(rows_of(3))[1], 0)
        self.assertEqual(render([a_next(), a_next(nid=b"\x69")])[1], 0)

    def test_a_row_of_another_table_is_counted(self):
        acl = [r for r in rows_of(1) if r["table"] == "HopIngress.acl"]
        self.assertEqual(len(acl), 1, "the fixture changed under this test")
        flows, left_out = render([a_route(), a_next()] + acl)
        self.assertEqual((list(ports_by_destination(flows)), left_out), (["10.0.4.4"], 1))

    def test_a_default_row_is_never_counted(self):
        route, nxt = a_route(), a_next()
        route["is_default"] = nxt["is_default"] = True
        self.assertEqual(render([route, nxt]), ([], 0))

    def test_s1_lists_what_it_follows_and_counts_what_it_cannot(self):
        # Counted: 10.0.8.8 (next row sets no port), 10.0.9.9 and 10.0.6.6 (no next row),
        # 10.0.10.10 (NoAction), the nexthop_alt row and the acl row.
        flows, left_out = render(rows_of(1))
        self.assertEqual((len(flows), left_out), (8, 6))
        for absent in ("10.0.8.8", "10.0.9.9", "10.0.6.6", "10.0.10.10"):
            self.assertNotIn(absent, ports_by_destination(flows))

    def test_every_switch_of_the_fixture(self):
        self.assertEqual([(len(f), n) for f, n in (render(rows_of(s)) for s in (1, 2, 3, 4))],
                         [(8, 6), (4, 0), (4, 0), (4, 0)])


#: A one-step package binding's /stats/flow body, produced at b1c7ae41d (before the join existed)
#: by `one_step_package_render()` below: renamed_route's s1 rows, one with counters, one with an
#: install record 12.25 s old, bound with owner package.
BASE_ONE_STEP_PACKAGE_RENDER = (
    '{"1": [{"actions": ["OUTPUT:1"], "byte_count": 1500, "cookie": 0, "duration_nsec": 0, "dura'
    'tion_sec": 0, "flags": 0, "hard_timeout": 0, "idle_timeout": 0, "length": 0, "match": {"dl_t'
    'ype": 2048, "nw_dst": "10.0.1.1"}, "packet_count": 3, "priority": 0, "table_id": 0}, {"actio'
    'ns": ["OUTPUT:2"], "byte_count": 0, "cookie": 0, "duration_nsec": 250000000, "duration_sec":'
    ' 12, "flags": 0, "hard_timeout": 0, "idle_timeout": 0, "length": 0, "match": {"dl_type": 204'
    '8, "nw_dst": "10.0.2.2"}, "packet_count": 0, "priority": 0, "table_id": 0}, {"actions": ["OU'
    'TPUT:3"], "byte_count": 0, "cookie": 0, "duration_nsec": 0, "duration_sec": 0, "flags": 0, "'
    'hard_timeout": 0, "idle_timeout": 0, "length": 0, "match": {"dl_type": 2048, "nw_dst": "10.0'
    '.3.3"}, "packet_count": 0, "priority": 0, "table_id": 0}, {"actions": ["OUTPUT:4"], "byte_co'
    'unt": 0, "cookie": 0, "duration_nsec": 0, "duration_sec": 0, "flags": 0, "hard_timeout": 0, '
    '"idle_timeout": 0, "length": 0, "match": {"dl_type": 2048, "nw_dst": "10.0.4.4"}, "packet_co'
    'unt": 0, "priority": 0, "table_id": 0}]}')


def one_step_package_render():
    from tests.test_ryu_flow_stats import (FakeClock, RENAMED_S1_RUNTIME, a_renamed_binding,
                                           rows_as_read_back)
    rows = rows_as_read_back(RENAMED_S1_RUNTIME)
    rows[1]["counters"] = {"bytes": 1500, "packets": 3}
    clock = FakeClock()
    times = RuleInstallTimes(monotonic=clock, wall=FakeClock(1_700_000_000.0))
    times.record(1, rows[2]["table"], rows[2]["priority"], rows[2]["match"], writer="api")
    clock.advance(12.25)
    body, left_out = rf.render_flow_stats_counted(1, rows, install_times=times,
                                                  binding=a_renamed_binding(owner="package"))
    return json.dumps(body, sort_keys=True), left_out


class AOneStepBindingIsNotJoinedTest(unittest.TestCase):
    """The join runs for a chain binding only: one-step and NDTwin's own rows render as before."""

    def test_a_one_step_package_bindings_body_is_the_one_the_base_produced(self):
        self.assertEqual(one_step_package_render(), (BASE_ONE_STEP_PACKAGE_RENDER, 1))

    def test_a_chain_bindings_vocabulary_does_not_take_its_route_action(self):
        # Were a chain binding ever rendered the one-step way, its route action must not read as
        # a known action (listed as an uncounted drop): it is left out and counted instead.
        _fields, actions = rf._vocabulary(a_chain_binding())
        self.assertNotIn("HopIngress.set_next", actions)

    def test_a_one_step_package_binding_still_renders_its_route_action(self):
        from tests.test_ryu_flow_stats import a_renamed_binding, a_renamed_route
        body, left_out = rf.render_flow_stats_counted(1, [a_renamed_route(port=3)],
                                                      binding=a_renamed_binding())
        self.assertEqual(([f["actions"] for f in body["1"]], left_out), ([["OUTPUT:3"]], 0))

    def test_ndtwins_own_pipeline_still_renders_its_base_capture(self):
        from tests.test_ryu_flow_stats import BASELINE_NDTWIN_RENDER, ndtwin_pipeline_render
        self.assertEqual(ndtwin_pipeline_render(), BASELINE_NDTWIN_RENDER)


# --- the endpoint and the proxy's client --------------------------------------------------------


class AChainClient:
    """A client on two_step_route's s1, bound to the chain."""

    def __init__(self):
        self.rule_install_times = RuleInstallTimes()
        self.route_binding = a_chain_binding()

    def read_table_entries(self):
        return rows_of(1)


class FakeTopology:
    def __init__(self, switches):
        self.switches = switches


@unittest.skipUnless(HAVE_P4RUNTIME, "P4Runtime protobufs not available in this interpreter")
class TheEndpointServesTheJoinedRowsTest(unittest.TestCase):
    def setUp(self):
        self.saved = api_routes.topology
        self.addCleanup(setattr, api_routes, "topology", self.saved)

    def test_stats_flow_lists_the_joined_routes_and_the_client_keeps_the_count(self):
        client = AChainClient()
        api_routes.topology = FakeTopology(switches={1: client})
        body = api_routes.get_flow_stats(1)
        self.assertEqual(ports_by_destination(body["1"])["10.0.4.4"], ["OUTPUT:4"])
        self.assertEqual(len(body["1"]), 8)
        self.assertEqual(client.last_flow_render[0], 6)

    def test_rows_it_cannot_read_still_get_a_body_and_a_count(self):
        client = AChainClient()
        no_action = a_route(dst="10.0.1.1")
        no_action["action"] = None
        portless = a_next(nid=b"\x69")
        portless["action"]["params"] = {}
        client.read_table_entries = lambda: [no_action, a_route(dst="10.0.2.2", nid=b"\x69"),
                                             portless, a_route(), a_next()]
        api_routes.topology = FakeTopology(switches={1: client})
        body = api_routes.get_flow_stats(1)
        self.assertIsInstance(body, dict, "the endpoint answered an error body")
        self.assertEqual(ports_by_destination(body["1"]), {"10.0.4.4": ["OUTPUT:4"]})
        self.assertEqual(client.last_flow_render[0], 2)


@unittest.skipUnless(HAVE_P4RUNTIME, "P4Runtime protobufs not available in this interpreter")
class TheProxyBindsAChainFromThePackageTest(unittest.TestCase):
    """package.json -> app_package.load -> build_p4_client -> the chain binding, per switch."""

    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.mkdtemp(prefix="ndtwin_route_next_table_")
        tools = os.path.join(REPO, "tools")
        if tools not in sys.path:
            sys.path.insert(0, tools)
        from p4_exercise import convert  # noqa: E402

        out = os.path.join(cls.tmp, "two_step")
        convert.convert(FIXTURE, "pod-topo/topology.json", out, p4_rel="two_step_route.p4",
                        role_ipv4_route=copy.deepcopy(CHAIN))
        cls.package = app_package.load(out)

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.tmp, True)

    def build(self, dpid=1):
        client = main.build_p4_client(dpid, package=self.package)
        self.addCleanup(client.channel.close)
        return client

    def test_the_loaded_role_is_the_chain(self):
        self.assertEqual(self.package.roles.ipv4_route.as_manifest(), CHAIN)

    def test_every_switch_is_bound_to_the_chain(self):
        for dpid in (1, 2, 3, 4):
            with self.subTest(dpid=dpid):
                binding = self.build(dpid).route_binding
                self.assertEqual((binding.next_table, binding.next_port_param, binding.owner),
                                 ("HopIngress.nexthop", "egress", "package"))

    def test_ndtwins_route_writes_are_refused_as_owned_by_the_package(self):
        with self.assertRaises(RouteWriteUnsupported) as caught:
            self.build().check_route_write("an ipv4_lpm route insert")
        self.assertEqual(caught.exception.reason, "owned_by_package")


if __name__ == "__main__":
    unittest.main(verbosity=2)
