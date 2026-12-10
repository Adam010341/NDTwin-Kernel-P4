"""
/stats/flow/{dpid}: a failed read must be distinguishable from an empty table.

[Co-developed with claude code -- Adam]

The kernel's side of this contract (Classifier::updateFromQueriedTables) applies an empty table
as an authoritative snapshot, sweeping every rule absent from it. This route used to answer the
empty map for *failures* too -- unknown switch, gRPC error -- so a read that failed fast blanked
every flow's path for that switch with nothing logged kernel-side. The kernel shells out
`curl -s` and never sees the HTTP status, so the body shape is the whole signal: a failure must
carry "error", which classifyFlowStatsReply treats as ReportedFailure and keeps the old table.

The handler is called directly rather than through a FastAPI TestClient: it reads only its dpid
argument and the module-global topology, so the routing layer would add a dependency without
adding coverage. It used to be called via asyncio.run -- that stopped being possible when the
handler became a plain `def`, which is itself the subject of BlockingWorkStaysOffTheEventLoopTest
below.
"""

import asyncio
import os
import sys
import threading
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

from fastapi.responses import JSONResponse  # noqa: E402

from proxy_agent import api_routes  # noqa: E402
from proxy_agent.rule_install_times import RuleInstallTimes  # noqa: E402


class FakeTopology:
    def __init__(self, switches):
        self.switches = switches


class FailingClient:
    def read_table_entries(self):
        raise RuntimeError("stream broken")


class HealthyClient:
    # [Co-developed with claude code -- Adam]
    # A real client carries its own install-time record and the handler passes it to the
    # renderer (FIXED-ISSUES G-13). A double without one answers 503 on the *success* path,
    # which is how a stand-in that has drifted from the thing it stands in for should fail.
    def __init__(self):
        self.rule_install_times = RuleInstallTimes()

    def read_table_entries(self):
        return []


class FakeStatus:
    name = "DEADLINE_EXCEEDED"


class DeadlineExceededClient:
    """Stands in for grpc's _MultiThreadedRendezvous: a useless class name over a real status."""

    def read_table_entries(self):
        class _MultiThreadedRendezvous(Exception):
            def code(self):
                return FakeStatus()

        raise _MultiThreadedRendezvous("deadline")


def call(dpid):
    return api_routes.get_flow_stats(dpid)


class ForeignClient(HealthyClient):
    """A client on a foreign pipeline with no roles, whose table holds one row the renderer
    knows and one it does not. [Co-developed with claude code -- Adam]"""

    route_binding = None

    def read_table_entries(self):
        known = {"table": "MyIngress.ipv4_lpm", "priority": 0, "is_default": False,
                 "match": {"hdr.ipv4.dstAddr": {"type": "lpm", "value": b"\x0a\x00\x01\x01",
                                                "prefix_len": 32}},
                 "action": {"name": "MyIngress.ipv4_forward", "params": {"port": b"\x01"}}}
        unknown = dict(known, action={"name": "MyIngress.set_ecmp_select", "params": {}})
        return [known, unknown]


class AForeignSwitchIsRenderedThroughItsBindingTest(unittest.TestCase):
    """At the route: the binding reaches the renderer, the count is kept."""

    def tearDown(self):
        api_routes.topology = None

    def test_the_unknown_row_is_left_out_and_the_count_is_kept_on_the_client(self):
        client = ForeignClient()
        api_routes.topology = FakeTopology(switches={7: client})
        body = call(7)
        self.assertEqual([f["actions"] for f in body["7"]], [["OUTPUT:1"]])
        self.assertEqual(client.last_flow_render[0], 1)

    def test_a_failed_read_records_no_render(self):
        class FailingForeign(ForeignClient):
            def read_table_entries(self):
                raise RuntimeError("stream broken")

        client = FailingForeign()
        api_routes.topology = FakeTopology(switches={7: client})
        self.assertEqual(call(7).status_code, 503)
        self.assertFalse(hasattr(client, "last_flow_render"))


class APackageClient(HealthyClient):
    """A client on a package's pipeline: its route table, and an ACL whose rows are NoAction.
    [Co-developed with claude code -- Adam]"""

    def __init__(self):
        super().__init__()
        from tests.test_ryu_flow_stats import a_renamed_binding
        self.route_binding = a_renamed_binding(owner="package")

    def read_table_entries(self):
        from tests.test_ryu_flow_stats import a_renamed_route, an_acl_permit_row
        return [a_renamed_route(), an_acl_permit_row()]


class OnAPackageSwitchOnlyTheBoundTableReachesTheBodyTest(unittest.TestCase):
    def tearDown(self):
        api_routes.topology = None

    def test_the_other_tables_row_is_left_out_of_the_body_and_counted_on_the_client(self):
        client = APackageClient()
        api_routes.topology = FakeTopology(switches={7: client})
        body = call(7)
        self.assertEqual([f["actions"] for f in body["7"]], [["OUTPUT:3"]])
        self.assertEqual(client.last_flow_render[0], 1)


class ARenderOnNdtwinsOwnPipelineIsCountedTooTest(unittest.TestCase):
    """The route keeps the count of what it left out for a client on NDTwin's own pipeline."""

    def tearDown(self):
        api_routes.topology = None

    def test_a_client_on_ndtwins_pipeline_is_rendered_unchanged_and_its_count_is_kept_too(self):
        # [Co-developed with claude code -- Adam] The body is the unchanged one (the byte-identity
        # tests below pin it); what is new is that the render is counted here as it is for a
        # foreign switch, so switch_state can say what /stats/flow left out. Nothing was.
        client = HealthyClient()
        api_routes.topology = FakeTopology(switches={7: client})
        self.assertEqual(call(7), {"7": []})
        self.assertEqual(client.last_flow_render[0], 0)


# --- a 5-tuple rule reads back at the priority it was installed with ----------------------------
#
# [Co-developed with claude code -- Adam]
# The write path shifts an OpenFlow priority up by one (P4Runtime rejects 0 on a ternary table),
# and a strict delete shifts what it is given the same way. /stats/flow used to print the P4
# value, so a client that read a rule back at 101 and deleted "what it saw" asked for 102 and
# hit nothing. These drive the real TopologyManager write paths over an in-memory table and read
# the result through the real route.

class InMemoryFiveTupleClient:
    """A switch whose flow_5tuple table is a dict, read back in read_table_entries' shape."""

    _WIDTH = {"hdr.ipv4.dstAddr": 4, "hdr.ipv4.srcAddr": 4, "hdr.ipv4.protocol": 1,
              "meta.l4_dst_port": 2, "meta.l4_src_port": 2}

    def __init__(self):
        self.rule_install_times = RuleInstallTimes()
        self.rules = {}      # (sorted key items, P4 priority) -> output port

    def insert_5tuple_rule(self, keys, priority, mac, port, *, writer):
        self.rules[(tuple(sorted(keys.items())), priority)] = port
        return True

    def modify_5tuple_rule(self, keys, priority, mac, port, *, writer):
        # What the switch answers: NOT_FOUND (False) unless the P4 priority is the stored one.
        key = (tuple(sorted(keys.items())), priority)
        if key not in self.rules:
            return False
        self.rules[key] = port
        return True

    def delete_5tuple_rule(self, keys, priority):
        # What the switch answers: NOT_FOUND (False) unless the P4 priority is the stored one.
        return self.rules.pop((tuple(sorted(keys.items())), priority), None) is not None

    def _encode(self, field, value):
        import socket
        if field.endswith(("srcAddr", "dstAddr")):
            return socket.inet_aton(value)
        return int(value).to_bytes(self._WIDTH[field], "big")

    def read_table_entries(self):
        rows = []
        for (items, priority), port in self.rules.items():
            match = {field: {"type": "ternary", "value": self._encode(field, value),
                             "mask": b"\xff" * self._WIDTH[field]}
                     for field, value in items}
            rows.append({"table": "MyIngress.flow_5tuple", "priority": priority,
                         "is_default": False, "match": match,
                         "action": {"name": "MyIngress.ipv4_forward",
                                    "params": {"port": bytes([port])}}})
        return rows


class AFiveTupleRuleIsReadBackAtTheInstalledPriorityTest(unittest.TestCase):
    MATCH = {"dl_type": 2048, "nw_dst": "10.0.0.1", "nw_proto": 6, "tp_dst": 80}
    OUT = [{"type": "OUTPUT", "port": 3}]

    def setUp(self):
        from tests.test_five_tuple_match import manager_with
        self.client = InMemoryFiveTupleClient()
        self.mgr = manager_with(self.client)
        api_routes.topology = self.mgr

    def tearDown(self):
        api_routes.topology = None

    def shown_priorities(self):
        return [f["priority"] for f in call(1)["1"]]

    def test_install_at_100_shows_100_and_a_strict_delete_at_the_shown_value_succeeds(self):
        self.assertTrue(self.mgr.route_flow(1, self.MATCH, self.OUT, 100))
        self.assertEqual(self.shown_priorities(), [100])

        shown = call(1)["1"][0]["priority"]
        self.assertTrue(self.mgr.unroute_flow(1, self.MATCH, shown))
        self.assertEqual(self.client.rules, {}, "the delete at the shown value removed nothing")
        self.assertEqual(self.shown_priorities(), [])

    def test_a_modify_at_the_shown_priority_edits_that_rule_in_place(self):
        self.assertTrue(self.mgr.route_flow(1, self.MATCH, self.OUT, 100))
        shown = call(1)["1"][0]["priority"]

        self.assertTrue(self.mgr.modify_flow(1, self.MATCH, [{"type": "OUTPUT", "port": 4}],
                                             shown))

        flows = call(1)["1"]
        self.assertEqual([(f["priority"], f["actions"]) for f in flows], [(100, ["OUTPUT:4"])])

    def test_the_lowest_openflow_priorities_read_back_as_installed_too(self):
        # 0 -> P4 1 -> shown 0: the shift is undone exactly, and 0 is not clamped away.
        for priority in (0, 1, 7, 65535):
            with self.subTest(priority=priority):
                self.client.rules.clear()
                self.assertTrue(self.mgr.route_flow(1, self.MATCH, self.OUT, priority))
                self.assertEqual(self.shown_priorities(), [priority])
                self.assertTrue(self.mgr.unroute_flow(1, self.MATCH, priority))
                self.assertEqual(self.client.rules, {})

    def test_the_read_side_undoes_whatever_the_write_side_does(self):
        # Ties the two spellings of the shift together: if p4_priority ever changes, the
        # read-back must follow it.
        from proxy_agent import topology_manager as tm
        for priority in (0, 1, 2, 100, 50000):
            with self.subTest(priority=priority):
                self.client.rules.clear()
                self.client.insert_5tuple_rule({"hdr.ipv4.dstAddr": "10.0.0.1"},
                                               tm.p4_priority(priority), None, 1, writer="api")
                self.assertEqual(self.shown_priorities(), [priority])

    def test_a_destination_only_route_is_not_shifted(self):
        # ipv4_lpm has no priority column; its rows read back 0 and must keep doing so.
        class LpmClient(InMemoryFiveTupleClient):
            def read_table_entries(self):
                return [{"table": "MyIngress.ipv4_lpm", "priority": 0, "is_default": False,
                         "match": {"hdr.ipv4.dstAddr": {"type": "lpm",
                                                        "value": b"\x0a\x00\x00\x01",
                                                        "prefix_len": 32}},
                         "action": {"name": "MyIngress.ipv4_forward",
                                    "params": {"port": b"\x03"}}}]

        api_routes.topology = FakeTopology(switches={1: LpmClient()})
        self.assertEqual(self.shown_priorities(), [0])


# --- NDTwin's own /stats/flow, in HTTP-body bytes -----------------------------------------------
#
# [Co-developed with claude code -- Adam]
# 🔴 RECORDED AT THE BASE, NOT WRITTEN HERE. tests/record_stats_flow_http_body.py, copied verbatim
# into a `git archive d492a346` tree (its production code is trunk 6291db35's) and run there,
# printed these bytes; that file's docstring is the provenance (the sha256 pinned below is of the
# recorder as it stands now, its docstring edited since).
# Comparing the renderer's output re-serialised with sort_keys=True cannot see a
# change of key ORDER -- and key order is what the kernel's parser is handed.
#
# Two deliberate edits since the recording; every other byte is the recording's, and the sha256
# below is of the edited bytes. [Co-developed with claude code -- Adam]
#   * the 5-tuple row's priority reads 100, where the base printed the raw P4 value 101 (a
#     5-tuple rule is shown at the priority it was installed with;
#     AFiveTupleRuleIsReadBackAtTheInstalledPriorityTest);
#   * the l2_forward row keyed on hdr.ethernet.dstAddr is gone: it rendered as `dl_dst`, which
#     the kernel's classifier cannot evaluate and treats as matching every packet, so the row
#     is left out instead (ADestinationMacOnlyRowIsLeftOutTest in test_ryu_flow_stats.py).

#: 2120 bytes, sha256 acd86f5b575d90024cc9f09e49317352919ed02a393ec5c6b65440a4c2d4e43b.
BASELINE_NDTWIN_HTTP_BODY = (
    b'{"1":[{"table_id":0,"priority":0,"match":{"nw_dst":"10.0.0.4","dl_type":2048'
    b'},"actions":["OUTPUT:6"],"byte_count":0,"packet_count":0,"duration_sec":0,"d'
    b'uration_nsec":0,"idle_timeout":0,"hard_timeout":0,"cookie":0,"flags":0,"leng'
    b'th":0},{"table_id":0,"priority":0,"match":{"nw_dst":"10.0.1.0/24","dl_type":'
    b'2048},"actions":["OUTPUT:2"],"byte_count":0,"packet_count":0,"duration_sec":'
    b'0,"duration_nsec":0,"idle_timeout":0,"hard_timeout":0,"cookie":0,"flags":0,"'
    b'length":0},{"table_id":0,"priority":100,"match":{"nw_src":"10.0.0.1","nw_dst'
    b'":"10.0.0.4","nw_proto":6,"in_port":3,"dl_type":2048},"actions":["OUTPUT:4"]'
    b',"byte_count":0,"packet_count":0,"duration_sec":0,"duration_nsec":0,"idle_ti'
    b'meout":0,"hard_timeout":0,"cookie":0,"flags":0,"length":0},{"table_id":0,"pr'
    b'iority":0,"match":{"nw_src":"10.0.0.1","nw_dst":"10.0.0.4","nw_proto":6,"dl_'
    b'type":2048},"actions":["OUTPUT:9"],"byte_count":0,"packet_count":0,"duration'
    b'_sec":0,"duration_nsec":0,"idle_timeout":0,"hard_timeout":0,"cookie":0,"flag'
    b's":0,"length":0},{"table_id":0,"priority":0,"match":{"nw_dst":"10.0.0.9","dl'
    b'_type":2048},"actions":["OUTPUT:CONTROLLER"],"byte_count":0,"packet_count":0'
    b',"duration_sec":0,"duration_nsec":0,"idle_timeout":0,"hard_timeout":0,"cooki'
    b'e":0,"flags":0,"length":0},{"table_id":0,"priority":0,"match":{"nw_dst":"10.'
    b'0.0.8","dl_type":2048},"actions":[],"byte_count":0,"packet_count":0,"duratio'
    b'n_sec":0,"duration_nsec":0,"idle_timeout":0,"hard_timeout":0,"cookie":0,"fla'
    b'gs":0,"length":0},{"table_id":0,"priority":0,"match":{"nw_dst":"10.0.0.7","d'
    b'l_type":2048},"actions":[],"byte_count":0,"packet_count":0,"duration_sec":0,'
    b'"duration_nsec":0,"idle_timeout":0,"hard_timeout":0,"cookie":0,"flags":0,"le'
    b'ngth":0},{"table_id":0,"priority":0,"match":{"nw_dst":"10.0.0.6","dl_type":2'
    b'048},"actions":[],"byte_count":0,"packet_count":0,"duration_sec":0,"duration'
    b'_nsec":0,"idle_timeout":0,"hard_timeout":0,"cookie":0,"flags":0,"length":0},'
    b'{"table_id":0,"priority":0,"match":{"nw_dst":"10.0.0.5","dl_type":2048},"act'
    b'ions":[],"byte_count":0,"packet_count":0,"duration_sec":0,"duration_nsec":0,'
    b'"idle_timeout":0,"hard_timeout":0,"cookie":0,"flags":0,"length":0}]}'
)
BASELINE_NDTWIN_HTTP_BODY_SHA256 = "acd86f5b575d90024cc9f09e49317352919ed02a393ec5c6b65440a4c2d4e43b"


class TheNdtwinClientsHttpBodyIsByteIdenticalToTheBaseTest(unittest.TestCase):
    """GET /stats/flow/1 for an NDTwin-pipeline switch, through FastAPI's own serialisation."""

    #: sha256 of tests/record_stats_flow_http_body.py as it stands now (its docstring was edited
    #: after the recording, and this value re-pinned then). Recomputed at every head, so a
    #: recorder edited after this pin cannot keep claiming it produced these bytes.
    RECORDER_SHA256 = "00aa2edf7c902058e603da2217d5b3d436e0bb6a3e02829080cf6e3aa51d7df8"

    def test_the_recorder_in_the_repo_is_the_one_that_recorded(self):
        import hashlib

        from tests import record_stats_flow_http_body as recorder

        with open(recorder.__file__, "rb") as fh:
            self.assertEqual(hashlib.sha256(fh.read()).hexdigest(), self.RECORDER_SHA256)

    def test_the_constant_is_the_recording(self):
        import hashlib

        self.assertEqual(hashlib.sha256(BASELINE_NDTWIN_HTTP_BODY).hexdigest(),
                         BASELINE_NDTWIN_HTTP_BODY_SHA256)

    def test_the_body_is_the_one_the_base_answered_byte_for_byte(self):
        from tests.record_stats_flow_http_body import record

        self.assertEqual(record(), (200, "application/json", BASELINE_NDTWIN_HTTP_BODY))

    def test_a_client_bound_to_the_baseline_answers_the_same_bytes(self):
        # What every real NDTwin client carries since the roles cut; the base had no binding.
        from proxy_agent import route_binding
        from tests.record_stats_flow_http_body import record

        self.assertEqual(record({"route_binding": route_binding.BASELINE}),
                         (200, "application/json", BASELINE_NDTWIN_HTTP_BODY))


class TheRenderersFiveTupleTableNameIsTheClientsTest(unittest.TestCase):
    def test_the_table_whose_priority_is_unshifted_is_the_one_the_client_writes(self):
        # A second spelling of the name would leave the read-back shifting nothing.
        from proxy_agent import ryu_flow_stats
        from proxy_agent.p4_client import P4RuntimeClient

        self.assertEqual(ryu_flow_stats.FIVE_TUPLE_TABLE, P4RuntimeClient.FIVE_TUPLE_TABLE)


class AFailedReadIsNotAnEmptyTableTest(unittest.TestCase):
    def tearDown(self):
        api_routes.topology = None

    def test_an_unknown_switch_answers_503_with_an_error_body(self):
        # The proxy-restart window: the switch map is empty while the kernel still polls every
        # dpid it knows. The empty-map answer here is what used to blank all ten switches'
        # tables until discovery caught up.
        api_routes.topology = FakeTopology(switches={})

        resp = call(7)

        self.assertIsInstance(resp, JSONResponse)
        self.assertEqual(resp.status_code, 503)
        self.assertIn(b'"error"', resp.body)

    def test_a_read_that_raises_answers_503_with_an_error_body(self):
        # The reported defect: a fast gRPC failure came back inside the kernel's 0.5 s suspicion
        # threshold as {"<dpid>": []} and was applied as a snapshot.
        api_routes.topology = FakeTopology(switches={7: FailingClient()})

        resp = call(7)

        self.assertIsInstance(resp, JSONResponse)
        self.assertEqual(resp.status_code, 503)
        self.assertIn(b'"error"', resp.body)

    def test_the_error_body_is_an_object_carrying_the_error_key(self):
        # The kernel's classifyFlowStatsReply keys on exactly this shape ({"error": ...}); if the
        # shape drifts, the kernel goes back to applying failures as snapshots. This pins the
        # cross-component contract, not a cosmetic detail.
        api_routes.topology = FakeTopology(switches={7: FailingClient()})

        import json as jsonlib
        body = jsonlib.loads(call(7).body)
        self.assertIsInstance(body, dict)
        self.assertIn("error", body)

    def test_a_healthy_read_still_answers_the_plain_ryu_shape(self):
        # The success path must stay a bare dict -- not a JSONResponse -- so render_flow_stats'
        # output reaches the kernel byte-identical to before this change.
        api_routes.topology = FakeTopology(switches={7: HealthyClient()})

        resp = call(7)

        self.assertIsInstance(resp, dict)
        self.assertEqual(resp, {"7": []})

    def test_no_topology_at_all_is_a_failure_not_an_empty_table(self):
        api_routes.topology = None

        resp = call(7)

        self.assertIsInstance(resp, JSONResponse)
        self.assertEqual(resp.status_code, 503)

    def test_a_grpc_failure_is_reported_by_status_name_not_by_python_class(self):
        # Observed in the 2026-08-13 live run: a deadline against a SIGSTOPed switch produced
        # {"error": "... failed: _MultiThreadedRendezvous"}, and the kernel logs this body verbatim
        # in its ReportedFailure warning. An operator reading that log learns nothing -- the class
        # is a grpc internal. The status name is the part that says what happened.
        api_routes.topology = FakeTopology(switches={7: DeadlineExceededClient()})

        import json as jsonlib
        body = jsonlib.loads(call(7).body)

        self.assertIn("DEADLINE_EXCEEDED", body["error"])
        self.assertNotIn("Rendezvous", body["error"])

    def test_a_non_grpc_failure_still_falls_back_to_the_class_name(self):
        # Not every failure here comes from gRPC -- a p4info mismatch raises a plain Python error,
        # and dropping its identity to report nothing would be worse than the class name.
        api_routes.topology = FakeTopology(switches={7: FailingClient()})

        import json as jsonlib
        body = jsonlib.loads(call(7).body)

        self.assertIn("RuntimeError", body["error"])


class BlockingWorkStaysOffTheEventLoopTest(unittest.TestCase):
    """
    No endpoint may run a gRPC round trip on the asyncio event loop.

    [Co-developed with claude code -- Adam]
    Measured 2026-08-13. With s5 SIGSTOPed -- process alive, not answering gRPC -- the proxy stopped
    serving *every* endpoint, not just s5's. /p4/switch_state went from 1.9 ms to no response at
    all, and the kernel, unable to read any switch's liveness, walked its graph from 40/40 edges
    down to 32/40: one switch's fault amplified into total loss of fabric state. py-spy on the live
    process named the frame -- MainThread inside run_endpoint_function -> get_flow_stats ->
    read_table_entries, with run_forever underneath. The same dump showed the liveness prober idle
    and healthy and the AnyIO worker pool entirely unused, so the evidence the kernel wanted was
    already cached and a free worker was already there to serve it.

    These tests pin the dispatch decision, because that is what actually broke. A deadline on the
    gRPC call (tests/test_p4_client_writes.py ReadDeadlineTest) bounds how long a stall lasts; only
    getting the call off the loop stops one switch's stall from being everyone's outage. Asserting
    on iscoroutinefunction is not an implementation detail -- it is the exact predicate FastAPI's
    run_endpoint_function branches on to choose the threadpool.
    """

    def tearDown(self):
        api_routes.topology = None

    def test_get_flow_stats_is_dispatched_to_the_threadpool_not_the_loop(self):
        self.assertFalse(
            asyncio.iscoroutinefunction(api_routes.get_flow_stats),
            "get_flow_stats is a coroutine again, so FastAPI will run its blocking gRPC read on "
            "the event loop -- one unresponsive switch takes down every endpoint",
        )

    def test_a_flow_entry_write_runs_on_a_worker_thread(self):
        # These three must stay `async def` (they await request.json()), so the offload is by hand
        # and a rewrite could drop it without changing any response. Comparing thread identity
        # tests the property that matters rather than the spelling of the call.
        # [Co-developed with claude code -- Adam]
        # `status` only, not the whole response dict. This test's subject is which THREAD the
        # southbound call ran on; the response is checked just far enough to know the handler
        # ran to completion. Comparing the entire body made it a change detector for a
        # neighbouring concern -- it went red when add_flow_entry began disclosing which table
        # the rule reached and whether the priority was honoured, a change this
        # test has no opinion about. The shape of that body is pinned in
        # test_flowentry_endpoints.py, where it is the subject.
        for name, payload, expected in (
            ("add_flow_entry", {"dpid": 1, "match": {}, "actions": []}, "success"),
            ("delete_flow_entry", {"dpid": 1, "match": {}}, "success"),
            ("modify_flow_entry", {"dpid": 1, "match": {}, "actions": []}, "success"),
        ):
            with self.subTest(handler=name):
                topo = ThreadRecordingTopology()
                api_routes.topology = topo
                handler = getattr(api_routes, name)

                async def drive():
                    return threading.get_ident(), await handler(FakeRequest(payload))

                loop_thread, resp = asyncio.run(drive())

                self.assertEqual(resp["status"], expected)
                self.assertTrue(topo.threads, "the handler never reached the topology manager")
                for t in topo.threads:
                    self.assertNotEqual(
                        t, loop_thread,
                        f"{name} called the switch on the event loop thread; a switch that is "
                        f"alive but not answering will freeze the whole proxy",
                    )


class ThreadRecordingTopology:
    """Records which thread each switch-facing call ran on."""

    def __init__(self):
        self.threads = []

    def _record(self):
        self.threads.append(threading.get_ident())
        return True

    # `priority` is forwarded by the handlers as of 2026-08-24 -- meaningless for ipv4_lpm,
    # mandatory for the ternary flow_5tuple table a richer match compiles to. These stubs only
    # care which thread they ran on, so they accept it and ignore it.
    def route_flow(self, dpid, match, actions, priority=None):
        return self._record()

    def unroute_flow(self, dpid, match, priority=None):
        return self._record()

    def modify_flow(self, dpid, match, actions, priority=None):
        return self._record()


class FakeRequest:
    def __init__(self, payload):
        self._payload = payload

    async def json(self):
        return self._payload


if __name__ == "__main__":
    unittest.main(verbosity=2)
