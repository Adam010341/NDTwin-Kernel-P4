"""
The rule clock: who wrote each rule's current content, when, and the route that reports it.

[Co-developed with claude code -- Adam]

`duration_sec` on `GET /stats/flow/{dpid}` counts from the FIRST write of an entry, the way
OpenFlow's duration counts from the ADD. On NDTwin's P4 pipeline an app's route for a host is a
MODIFY of the bring-up entry for that host, so the rule keeps the bring-up's age. The record now
also keeps `content_at` (the last write on top of the first stamp) and `writer` (`api`,
`control_plane`, `package`, or None when the last write's outcome is unknown), and
`GET /p4/rule_clock` serves them. What has to hold:

  1. **Every write site names its writer, and the right one.** `writer` is a required keyword
     from the call site down to `RuleInstallTimes.record`; a test per site pins the value.
  2. **The INSERT -> MODIFY fallbacks carry the caller's writer.**
  3. **An app's route over a bring-up entry**: the age stays the bring-up's, `content_at` is the
     app's write, `writer` is `api`. This is the case the whole record exists for.
  4. **A write whose outcome is unknown leaves the writer unknown**, never the one it carried;
     a write the switch answered (a per-update error) changes nothing.
  5. **`api_writes_in_flight`** counts a write handler from its entry until it returns or raises.
  6. **The route's body**: its shape, an unconnected switch, a failed read, 503 with no topology,
     and the reads off the event loop.
  7. **A date ends with its rule.** A delete answered with an error is settled by reading the
     entry back; a pipeline push that raised drops the dates of every client of the switch,
     unless the switch refused it untouched; either leaves the switch `complete: false` until it
     is settled. [Co-developed with claude code -- Adam]
  8. **A write goes through the client the switch has now**: the route writes look the client up
     under the slot's lock, so a readopt that swaps it while they wait is seen.

The mutation gate is tests/shell/mutate_p4_rule_install_time.sh.

unittest rather than pytest, because the lane runs these files directly and parses "Ran N tests".
"""

from __future__ import annotations

import asyncio
import contextlib
import io
import json
import os
import sys
import tempfile
import threading
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))

from proxy_agent.rule_install_times import (  # noqa: E402
    RuleInstallTimes, WRITER_API, WRITER_CONTROL_PLANE, WRITER_PACKAGE,
)

try:
    import grpc
    from fastapi import HTTPException
    from google.rpc import status_pb2
    from p4.v1 import p4runtime_pb2

    from proxy_agent import api_routes, boot_identity, main, route_binding, slot_priority
    from proxy_agent import p4_client as p4_client_module
    from proxy_agent.rule_journal import TableJournals
    from proxy_agent.topology_manager import TopologyManager
    from tests.test_rule_install_times import (
        LPM_TABLE, FakeClock, FakeRpcError, RecordingStub, a_client, read_back_lpm,
    )
    from tests.test_p4_client_writes import a_client as a_writes_client

    HAVE_P4RUNTIME = True
except ImportError:  # pragma: no cover - depends on the interpreter the lane picks
    HAVE_P4RUNTIME = False


if HAVE_P4RUNTIME:
    class AnsweredRpcError(FakeRpcError):
        """A refused write that carries the switch's per-update reason in its trailer, as bmv2
        sends it: UNKNOWN at the top level, the real code in `grpc-status-details-bin`."""

        def __init__(self, canonical_code, code=grpc.StatusCode.UNKNOWN):
            super().__init__(code, "")
            status = status_pb2.Status(code=2)
            status.details.add().Pack(p4runtime_pb2.Error(canonical_code=canonical_code,
                                                          message="refused"))
            self._trailer = status.SerializeToString()

        def trailing_metadata(self):
            return (("grpc-status-details-bin", self._trailer),)

    ALREADY_EXISTS = 6
    NOT_FOUND = 5

    class TableStub(RecordingStub):
        """A switch with tables: an INSERT of an entry it holds is refused ALREADY_EXISTS (as a
        per-update answer) and a MODIFY of one it does not hold NOT_FOUND. `fail` overrides the
        answer for the next writes, in order: an exception to raise, or None to answer normally."""

        def __init__(self):
            super().__init__()
            self.entries = set()
            self.fail = []

        @staticmethod
        def _key(te):
            return (te.table_id, te.priority, tuple(m.SerializeToString() for m in te.match))

        def Write(self, request, timeout=None):
            self.requests.append(request)
            if self.fail:
                planned = self.fail.pop(0)
                if planned is not None:
                    raise planned
            for update in request.updates:
                key = self._key(update.entity.table_entry)
                if update.type == p4runtime_pb2.Update.INSERT:
                    if key in self.entries:
                        raise AnsweredRpcError(ALREADY_EXISTS)
                    self.entries.add(key)
                elif update.type == p4runtime_pb2.Update.MODIFY:
                    if key not in self.entries:
                        raise AnsweredRpcError(NOT_FOUND)
                else:
                    self.entries.discard(key)


class WriterClient:
    """Stands in for P4RuntimeClient at the topology manager's call sites: accepts every write
    and remembers which verb it was and which writer it named."""

    def __init__(self):
        self.calls = []

    def _took(self, verb, writer):
        self.calls.append((verb, writer))
        return True

    def insert_ipv4_route(self, dst_ip, prefix_len, mac, port, *, writer):
        return self._took("insert_ipv4_route", writer)

    def modify_ipv4_route(self, dst_ip, prefix_len, mac, port, *, writer):
        return self._took("modify_ipv4_route", writer)

    def delete_ipv4_route(self, dst_ip, prefix_len):
        return self._took("delete_ipv4_route", None)

    def insert_5tuple_rule(self, keys, priority, mac, port, *, writer):
        return self._took("insert_5tuple_rule", writer)

    def modify_5tuple_rule(self, keys, priority, mac, port, *, writer):
        return self._took("modify_5tuple_rule", writer)

    def delete_5tuple_rule(self, keys, priority):
        return self._took("delete_5tuple_rule", None)

    def insert_5tuple_drop(self, keys, priority, *, writer):
        return self._took("insert_5tuple_drop", writer)

    def write_table_entry(self, spec, op="insert", source=None, *, writer):
        self.calls.append(("write_table_entry", writer))
        return {"dpid": 1, "op": op, "table": spec.get("table"), "match_types": {},
                "priority": None, "priority_honoured": False, "is_default_action": False,
                "op_substituted": False, "entry_key": ("1", spec.get("table"), 0, ())}


H1, H2 = "10.0.0.1", "10.0.0.2"
OUT = [{"type": "OUTPUT", "port": 2}]


def a_fabric(client):
    """h1 -- s1 =p2/p2= s2 -- h2, with `client` behind s1 and s2 alike."""
    topo = TopologyManager()
    for dpid in (1, 2):
        topo.net.add_node(dpid, type="switch")
    topo.add_host(H1, "00:00:00:00:00:01", 1, 1)
    topo.add_host(H2, "00:00:00:00:00:02", 2, 1)
    topo.add_link(1, 2, 2, 2)
    topo.switches = {1: client, 2: client}
    return topo


@unittest.skipUnless(HAVE_P4RUNTIME, "P4Runtime protobufs not available in this interpreter")
class EveryWriteSiteNamesItsWriterTest(unittest.TestCase):
    """
    One test per call site of a write method, on the writer that site passes. A site that named
    the wrong writer would date an app's rule as the control plane's (never listed) or the
    reverse (every bring-up route listed as an app's).
    """

    def setUp(self):
        self.client = WriterClient()
        self.topo = a_fabric(self.client)

    def writers(self, verb):
        return [w for v, w in self.client.calls if v == verb]

    def test_route_flow_drop_rule_is_an_api_write(self):
        self.assertTrue(self.topo.route_flow(1, {"dl_type": 2048, "nw_src": H1}, [], 100))
        self.assertEqual(self.writers("insert_5tuple_drop"), [WRITER_API])

    def test_route_flow_five_tuple_rule_is_an_api_write(self):
        self.assertTrue(self.topo.route_flow(1, {"nw_dst": H2, "tp_dst": 80}, OUT, 100))
        self.assertEqual(self.writers("insert_5tuple_rule"), [WRITER_API])

    def test_route_flow_destination_route_is_an_api_write(self):
        self.assertTrue(self.topo.route_flow(1, {"nw_dst": H2}, OUT, 100))
        self.assertEqual(self.writers("insert_ipv4_route"), [WRITER_API])

    def test_the_route_a_delete_hands_back_is_a_control_plane_write(self):
        self.topo.install_initial_routes()
        self.client.calls.clear()
        self.assertTrue(self.topo.unroute_flow(1, {"nw_dst": H2}, 100))
        self.assertEqual(self.writers("insert_ipv4_route"), [WRITER_CONTROL_PLANE])

    def test_modify_flow_five_tuple_rule_is_an_api_write(self):
        self.assertTrue(self.topo.modify_flow(1, {"nw_dst": H2, "tp_dst": 80}, OUT, 7))
        self.assertEqual(self.writers("modify_5tuple_rule"), [WRITER_API])

    def test_modify_flow_destination_route_is_an_api_write(self):
        self.assertTrue(self.topo.modify_flow(1, {"nw_dst": H2}, OUT))
        self.assertEqual(self.writers("modify_ipv4_route"), [WRITER_API])

    def test_the_bring_up_refill_is_a_control_plane_write(self):
        self.topo.install_initial_routes()
        writers = self.writers("insert_ipv4_route")
        self.assertTrue(writers, "the refill wrote nothing; the fixture is wrong")
        self.assertEqual(set(writers), {WRITER_CONTROL_PLANE})

    def test_a_packages_own_entries_are_package_writes(self):
        handle, path = tempfile.mkstemp(suffix=".json")
        with os.fdopen(handle, "w") as fh:
            json.dump({"table_entries": [{"table": "PkgIngress.acl", "match": {}}]}, fh)
        self.addCleanup(os.unlink, path)
        self.assertEqual(main.apply_package_entries(self.client, path)["applied"], 1)
        self.assertEqual(self.writers("write_table_entry"), [WRITER_PACKAGE])

    def test_the_table_entry_replay_writes_as_package(self):
        main._replay_write(self.client, {"table": "PkgIngress.acl"}, "insert")
        self.assertEqual(self.writers("write_table_entry"), [WRITER_PACKAGE])

    def test_a_journaled_post_is_an_api_write(self):
        d = tempfile.mkdtemp(prefix="ndt-rule-clock-")
        self.addCleanup(lambda: __import__("shutil").rmtree(d, True))
        journals = TableJournals(d, enabled=False)
        journals.write_and_journal(lambda: self.client, 1, {"table": "PkgIngress.acl"}, "insert")
        self.assertEqual(self.writers("write_table_entry"), [WRITER_API])

    def test_an_unjournaled_post_is_an_api_write(self):
        saved = (api_routes.topology, api_routes.table_journals,
                 api_routes.note_api_table_entry_write)
        self.addCleanup(self._restore, saved)
        api_routes.topology = self.topo
        api_routes.table_journals = None
        api_routes.note_api_table_entry_write = None

        body = asyncio.run(api_routes.table_entry(JsonRequest(
            {"dpid": 1, "op": "insert", "table": "PkgIngress.acl", "match": {}})))

        self.assertEqual(body["status"], "success")
        self.assertEqual(self.writers("write_table_entry"), [WRITER_API])

    @staticmethod
    def _restore(saved):
        (api_routes.topology, api_routes.table_journals,
         api_routes.note_api_table_entry_write) = saved


class JsonRequest:
    """A request whose body is `data`."""

    def __init__(self, data):
        self.data = data

    async def json(self):
        return self.data


@unittest.skipUnless(HAVE_P4RUNTIME, "P4Runtime protobufs not available in this interpreter")
class TheFallbacksCarryTheWriterTest(unittest.TestCase):
    """
    An INSERT the switch answers UNKNOWN is sent again as a MODIFY, and the MODIFY is the write
    that lands. It must land under the caller's writer: here the refill (control_plane) over an
    entry an app wrote, so a constant writer in the fallback reads as the app's.
    """

    KEYS = {"hdr.ipv4.dstAddr": "10.0.0.4", "hdr.ipv4.protocol": 6}

    def setUp(self):
        self.clock = FakeClock()
        self.stub = RecordingStub()
        self.client = a_client(stub=self.stub, clock=self.clock)

    def clock_of(self, table, priority, match):
        return self.client.rule_install_times.clock_of(1, table, priority, match)

    def insert_answered_unknown_once(self):
        self.clock.advance(50)
        self.stub.write_error = FakeRpcError(grpc.StatusCode.UNKNOWN)
        self.stub.always = False

    def test_the_route_fallback_carries_the_writer(self):
        self.client.insert_ipv4_route("10.0.0.4", 32, "00:00:00:00:00:04", 3, writer=WRITER_API)
        self.insert_answered_unknown_once()
        self.assertTrue(self.client.insert_ipv4_route("10.0.0.4", 32, "00:00:00:00:00:04", 5,
                                                      writer=WRITER_CONTROL_PLANE))
        self.assertEqual(self.clock_of(LPM_TABLE, 0, read_back_lpm()["match"]),
                         {"first_at": 1000.0, "content_at": 1050.0,
                          "writer": WRITER_CONTROL_PLANE})

    def test_the_five_tuple_fallback_carries_the_writer(self):
        table = self.client.FIVE_TUPLE_TABLE
        match = self.client._five_tuple_match(self.KEYS)
        self.client.insert_5tuple_rule(self.KEYS, 101, "00:00:00:00:00:04", 3, writer=WRITER_API)
        self.insert_answered_unknown_once()
        self.assertTrue(self.client.insert_5tuple_rule(self.KEYS, 101, "00:00:00:00:00:04", 5,
                                                       writer=WRITER_CONTROL_PLANE))
        self.assertEqual(self.clock_of(table, 101, match)["writer"], WRITER_CONTROL_PLANE)

    def test_the_five_tuple_drop_fallback_carries_the_writer(self):
        table = self.client.FIVE_TUPLE_TABLE
        match = self.client._five_tuple_match(self.KEYS)
        self.client.insert_5tuple_rule(self.KEYS, 101, "00:00:00:00:00:04", 3, writer=WRITER_API)
        self.insert_answered_unknown_once()
        # a_p4info() declares no drop action; the writer is what is under test, so the drop
        # writer is pointed at the action this p4info has.
        self.client.FIVE_TUPLE_DROP_ACTION = "MyIngress.ipv4_forward"
        self.assertTrue(self.client.insert_5tuple_drop(self.KEYS, 101,
                                                       writer=WRITER_CONTROL_PLANE))
        self.assertEqual(self.clock_of(table, 101, match)["writer"], WRITER_CONTROL_PLANE)

    def test_a_writer_outside_the_three_is_refused_before_anything_is_sent(self):
        with self.assertRaises(ValueError):
            self.client.insert_ipv4_route("10.0.0.4", 32, "00:00:00:00:00:04", 3, writer=None)
        self.assertEqual(self.stub.requests, [])


@unittest.skipUnless(HAVE_P4RUNTIME, "P4Runtime protobufs not available in this interpreter")
class AnAppRouteOverABringUpEntryTest(unittest.TestCase):
    """
    The case the record exists for. The refill stamps the host's entry as the control plane's;
    an app's route for that host goes through route_flow, whose INSERT meets the entry and lands
    as a MODIFY. The age stays the bring-up's -- `duration_sec` does not change meaning -- and the
    rule clock says the content is the app's, and since when.
    """

    def test_the_age_stays_and_the_content_is_the_apps(self):
        clock = FakeClock()
        client = a_client(stub=TableStub(), clock=clock)
        topo = a_fabric(client)
        client.insert_ipv4_route(H2, 32, "00:00:00:00:00:02", 2, writer=WRITER_CONTROL_PLANE)
        clock.advance(100)

        self.assertTrue(topo.route_flow(1, {"nw_dst": H2}, [{"type": "OUTPUT", "port": 9}],
                                        100))

        entry = read_back_lpm(dst=bytes([10, 0, 0, 2]))
        times = client.rule_install_times
        self.assertAlmostEqual(times.age_seconds(1, LPM_TABLE, 0, entry["match"]), 100.0)
        self.assertEqual(times.clock_of(1, LPM_TABLE, 0, entry["match"]),
                         {"first_at": 1000.0, "content_at": 1100.0, "writer": WRITER_API})


@unittest.skipUnless(HAVE_P4RUNTIME, "P4Runtime protobufs not available in this interpreter")
class AnUnknownOutcomeLeavesTheWriterUnknownTest(unittest.TestCase):
    """
    The refill's INSERT meets an app's rewrite and is answered UNKNOWN with no per-update
    reason; its MODIFY times out. Either may have landed, so the entry's writer is unknown from
    then on -- never the app's it had, never the refill's it carried.
    """

    def setUp(self):
        self.clock = FakeClock()
        self.stub = TableStub()
        self.client = a_client(stub=self.stub, clock=self.clock)
        self.client.insert_ipv4_route("10.0.0.4", 32, "00:00:00:00:00:04", 3, writer=WRITER_API)
        self.match = read_back_lpm()["match"]

    def stamps(self):
        return self.client.rule_install_times.clock_of(1, LPM_TABLE, 0, self.match)

    def test_a_refill_modify_that_timed_out_leaves_the_writer_null(self):
        self.clock.advance(30)
        self.stub.fail = [FakeRpcError(grpc.StatusCode.UNKNOWN),
                          FakeRpcError(grpc.StatusCode.DEADLINE_EXCEEDED)]

        self.assertFalse(self.client.insert_ipv4_route("10.0.0.4", 32, "00:00:00:00:00:04", 5,
                                                       writer=WRITER_CONTROL_PLANE))

        self.assertEqual(self.stamps(), {"first_at": 1000.0, "content_at": 1030.0,
                                        "writer": None})

    def test_a_write_the_switch_answered_changes_nothing(self):
        # Control: a per-update refusal is an answer -- the entry was not written -- so the
        # writer stays the app's.
        self.clock.advance(30)
        self.stub.fail = [AnsweredRpcError(NOT_FOUND)]

        self.assertFalse(self.client.modify_ipv4_route("10.0.0.4", 32, "00:00:00:00:00:04", 5,
                                                       writer=WRITER_CONTROL_PLANE))

        self.assertEqual(self.stamps(), {"first_at": 1000.0, "content_at": None,
                                        "writer": WRITER_API})

    def test_a_table_entry_write_that_timed_out_leaves_the_writer_null_and_raises(self):
        # The generic writer, on a switch with no route binding (a user's table, not NDTwin's).
        stub = TableStub()
        client = a_writes_client(stub=stub)
        client.bind_routes(None)
        client.rule_install_times = RuleInstallTimes(monotonic=self.clock)
        spec = {"table": LPM_TABLE, "match": {"hdr.ipv4.dstAddr": ["10.0.1.1", 32]},
                "action_name": "MyIngress.ipv4_forward",
                "action_params": {"dstAddr": "08:00:00:00:01:11", "port": 1}}
        client.write_table_entry(spec, writer=WRITER_PACKAGE)
        self.clock.advance(30)
        stub.fail = [FakeRpcError(grpc.StatusCode.DEADLINE_EXCEEDED)]

        with self.assertRaises(grpc.RpcError):
            client.write_table_entry(spec, "modify", writer=WRITER_API)

        self.assertEqual(client.rule_install_times.clock_of(
            1, LPM_TABLE, 0, read_back_lpm(dst=bytes([10, 0, 1, 1]))["match"]),
            {"first_at": 1000.0, "content_at": 1030.0, "writer": None})

    # One test per place a write notes an unknown outcome. Each Write times out on a stamped
    # entry and no fallback runs (a timeout is not retried as a MODIFY), so only that one note
    # can make the writer null.

    def five_tuple_stamped(self):
        keys = {"hdr.ipv4.dstAddr": "10.0.0.4", "hdr.ipv4.protocol": 6}
        self.client.insert_5tuple_rule(keys, 101, "00:00:00:00:00:04", 3, writer=WRITER_API)
        self.assertEqual(self.five_tuple_writer(keys), WRITER_API)
        self.clock.advance(30)
        self.stub.fail = [FakeRpcError(grpc.StatusCode.DEADLINE_EXCEEDED)]
        return keys

    def five_tuple_writer(self, keys):
        return self.client.rule_install_times.clock_of(
            1, self.client.FIVE_TUPLE_TABLE, 101, self.client._five_tuple_match(keys))["writer"]

    def timed_out(self):
        self.clock.advance(30)
        self.stub.fail = [FakeRpcError(grpc.StatusCode.DEADLINE_EXCEEDED)]

    def test_a_route_insert_that_timed_out_leaves_the_writer_null(self):
        self.timed_out()
        self.assertFalse(self.client.insert_ipv4_route("10.0.0.4", 32, "00:00:00:00:00:04", 5,
                                                       writer=WRITER_CONTROL_PLANE))
        self.assertEqual(self.stamps(), {"first_at": 1000.0, "content_at": 1030.0,
                                         "writer": None})

    def test_a_route_modify_that_timed_out_leaves_the_writer_null(self):
        self.timed_out()
        self.assertFalse(self.client.modify_ipv4_route("10.0.0.4", 32, "00:00:00:00:00:04", 5,
                                                       writer=WRITER_CONTROL_PLANE))
        self.assertEqual(self.stamps(), {"first_at": 1000.0, "content_at": 1030.0,
                                         "writer": None})

    def test_a_five_tuple_insert_that_timed_out_leaves_the_writer_null(self):
        keys = self.five_tuple_stamped()
        self.assertFalse(self.client.insert_5tuple_rule(keys, 101, "00:00:00:00:00:04", 5,
                                                        writer=WRITER_CONTROL_PLANE))
        self.assertIsNone(self.five_tuple_writer(keys))

    def test_a_five_tuple_modify_that_timed_out_leaves_the_writer_null(self):
        keys = self.five_tuple_stamped()
        self.assertFalse(self.client.modify_5tuple_rule(keys, 101, "00:00:00:00:00:04", 5,
                                                        writer=WRITER_CONTROL_PLANE))
        self.assertIsNone(self.five_tuple_writer(keys))

    def test_a_drop_rule_write_that_timed_out_leaves_the_writer_null(self):
        keys = self.five_tuple_stamped()
        self.client.FIVE_TUPLE_DROP_ACTION = "MyIngress.ipv4_forward"
        self.assertFalse(self.client.insert_5tuple_drop(keys, 101, writer=WRITER_CONTROL_PLANE))
        self.assertIsNone(self.five_tuple_writer(keys))

    def test_an_unknown_outcome_on_an_entry_with_no_stamp_gives_it_none(self):
        self.stub.fail = [FakeRpcError(grpc.StatusCode.DEADLINE_EXCEEDED)]
        self.client.modify_ipv4_route("10.0.0.9", 32, "00:00:00:00:00:09", 5, writer=WRITER_API)
        self.assertEqual(self.client.rule_install_times.clock_of(
            1, LPM_TABLE, 0, read_back_lpm(dst=bytes([10, 0, 0, 9]))["match"]),
            {"first_at": None, "content_at": None, "writer": None})


@unittest.skipUnless(HAVE_P4RUNTIME, "P4Runtime protobufs not available in this interpreter")
class APushForgetsTheContentAndTheWriterTest(unittest.TestCase):
    """
    A pipeline push empties the switch, so the record forgets every entry -- the content time
    and the writer as well as the first stamp. A re-record afterwards is a new rule: no content
    time, and the new writer.
    """

    def test_a_push_then_a_rewrite_starts_the_entry_afresh(self):
        clock = FakeClock()
        handle, path = tempfile.mkstemp(suffix=".json")
        with os.fdopen(handle, "wb") as fh:
            fh.write(b"{}")
        self.addCleanup(os.unlink, path)
        client = a_client(clock=clock, json_path=path)
        match = read_back_lpm()["match"]
        client.insert_ipv4_route("10.0.0.4", 32, "00:00:00:00:00:04", 3, writer=WRITER_API)
        clock.advance(10)
        client.modify_ipv4_route("10.0.0.4", 32, "00:00:00:00:00:04", 4, writer=WRITER_API)

        client.set_forwarding_pipeline_config()

        self.assertEqual(client.rule_install_times.clock_of(1, LPM_TABLE, 0, match),
                         {"first_at": None, "content_at": None, "writer": None})
        clock.advance(10)
        client.insert_ipv4_route("10.0.0.4", 32, "00:00:00:00:00:04", 5,
                                 writer=WRITER_CONTROL_PLANE)
        self.assertEqual(client.rule_install_times.clock_of(1, LPM_TABLE, 0, match),
                         {"first_at": 1020.0, "content_at": None,
                          "writer": WRITER_CONTROL_PLANE})


class TheRecordKeepsTheContentBesideTheFirstStampTest(unittest.TestCase):
    """RuleInstallTimes on its own, with no client."""

    MATCH = {"hdr.ipv4.dstAddr": {"type": "lpm", "value": b"\x0a\x00\x00\x04", "prefix_len": 32}}

    def setUp(self):
        self.clock = FakeClockLocal()
        self.times = RuleInstallTimes(monotonic=self.clock)

    def clock_of(self):
        return self.times.clock_of(1, "MyIngress.ipv4_lpm", 0, self.MATCH)

    def test_a_first_write_has_no_content_time(self):
        self.times.record(1, "MyIngress.ipv4_lpm", 0, self.MATCH, writer=WRITER_CONTROL_PLANE)
        self.assertEqual(self.clock_of(), {"first_at": 1000.0, "content_at": None,
                                           "writer": WRITER_CONTROL_PLANE})

    def test_a_rewrite_moves_the_content_time_and_the_writer_but_not_the_first_stamp(self):
        self.times.record(1, "MyIngress.ipv4_lpm", 0, self.MATCH, writer=WRITER_CONTROL_PLANE)
        self.clock.now += 40
        self.times.record(1, "MyIngress.ipv4_lpm", 0, self.MATCH, writer=WRITER_API)
        self.assertEqual(self.clock_of(), {"first_at": 1000.0, "content_at": 1040.0,
                                           "writer": WRITER_API})

    def test_a_delete_forgets_the_content_time_and_the_writer_too(self):
        self.times.record(1, "MyIngress.ipv4_lpm", 0, self.MATCH, writer=WRITER_CONTROL_PLANE)
        self.times.record(1, "MyIngress.ipv4_lpm", 0, self.MATCH, writer=WRITER_API)
        self.times.forget(1, "MyIngress.ipv4_lpm", 0, self.MATCH)
        self.times.record(1, "MyIngress.ipv4_lpm", 0, self.MATCH, writer=WRITER_PACKAGE)
        self.assertEqual(self.clock_of(), {"first_at": 1000.0, "content_at": None,
                                           "writer": WRITER_PACKAGE})

    def test_a_writer_is_required_and_must_be_one_of_the_three(self):
        with self.assertRaises(TypeError):
            self.times.record(1, "MyIngress.ipv4_lpm", 0, self.MATCH)  # noqa -- the point
        with self.assertRaises(ValueError):
            self.times.record(1, "MyIngress.ipv4_lpm", 0, self.MATCH, writer="app")
        self.assertEqual(len(self.times), 0)


class FakeClockLocal:
    """A clock with no P4Runtime import behind it."""

    def __init__(self):
        self.now = 1000.0

    def __call__(self):
        return self.now


class BlockedRequest:
    """A request whose body read waits for `gate`, then is not JSON."""

    def __init__(self, gate):
        self.gate = gate

    async def json(self):
        await self.gate.wait()
        raise ValueError("not JSON")


@unittest.skipUnless(HAVE_P4RUNTIME, "P4Runtime protobufs not available in this interpreter")
class WritesInFlightTest(unittest.TestCase):
    """
    `api_writes_in_flight` is 1 while a write handler is blocked -- here before its body has been
    read -- and back to 0 once the handler raised.
    """

    HANDLERS = ("add_flow_entry", "delete_flow_entry", "modify_flow_entry", "table_entry")

    def run_blocked(self, handler):
        async def scenario():
            gate = asyncio.Event()
            task = asyncio.ensure_future(handler(BlockedRequest(gate)))
            for _ in range(3):
                await asyncio.sleep(0)
            during = api_routes.api_writes_in_flight.value()
            gate.set()
            with self.assertRaises(HTTPException):
                await task
            return during, api_routes.api_writes_in_flight.value()
        return asyncio.run(scenario())

    def test_each_write_handler_counts_until_it_returns(self):
        for name in self.HANDLERS:
            with self.subTest(handler=name):
                self.assertEqual(api_routes.api_writes_in_flight.value(), 0)
                self.assertEqual(self.run_blocked(getattr(api_routes, name)), (1, 0))


class ReadClient:
    """A connected switch for the route: its tables, its record, and where it was read from."""

    def __init__(self, entries, times, error=None):
        self.entries = entries
        self.rule_install_times = times
        self.error = error
        self.route_binding = route_binding.BASELINE if HAVE_P4RUNTIME else None
        self.read_on = []

    def read_table_entries(self):
        self.read_on.append(threading.get_ident())
        if self.error is not None:
            raise self.error
        return list(self.entries)


class ClockTopology:
    """The two things the route reads off the topology: its clients, and the switches it has
    evidence of (`known`, here with no client)."""

    def __init__(self, switches, known=()):
        self.switches = switches
        self.known = known

    def switch_liveness(self):
        return {"switches": {str(d): {} for d in list(self.switches) + list(self.known)}}


def a_default_row():
    return {"table": LPM_TABLE, "priority": 0, "is_default": True, "match": {},
            "action": {"name": "MyIngress.send_to_cpu", "params": {}}, "counters": None}


@unittest.skipUnless(HAVE_P4RUNTIME, "P4Runtime protobufs not available in this interpreter")
class TheRuleClockRouteTest(unittest.TestCase):

    def setUp(self):
        saved = (api_routes.topology, api_routes.pipelines_report, api_routes.table_journals,
                 api_routes.HOST_BOOT_ID_PATH)
        self.addCleanup(self._restore, saved)
        api_routes.pipelines_report = None
        api_routes.table_journals = None
        handle, self.boot_id_path = tempfile.mkstemp()
        with os.fdopen(handle, "w") as fh:
            fh.write("1f0e2d3c-host-boot\n")
        self.addCleanup(os.unlink, self.boot_id_path)
        api_routes.HOST_BOOT_ID_PATH = self.boot_id_path

        self.clock = FakeClock()
        times = RuleInstallTimes(monotonic=self.clock)
        self.route = read_back_lpm()
        times.record(1, LPM_TABLE, 0, self.route["match"], writer=WRITER_CONTROL_PLANE)
        self.clock.advance(25)
        times.record(1, LPM_TABLE, 0, self.route["match"], writer=WRITER_API)
        self.unstamped = read_back_lpm(dst=bytes([10, 0, 0, 7]))
        self.ok = ReadClient([self.route, self.unstamped, a_default_row()], times)
        self.broken = ReadClient([], RuleInstallTimes(),
                                 error=FakeRpcError(grpc.StatusCode.DEADLINE_EXCEEDED))
        api_routes.topology = ClockTopology({1: self.ok, 2: self.broken}, known=(3,))

    @staticmethod
    def _restore(saved):
        (api_routes.topology, api_routes.pipelines_report, api_routes.table_journals,
         api_routes.HOST_BOOT_ID_PATH) = saved

    def body(self):
        return asyncio.run(api_routes.rule_clock())

    def test_the_body_has_the_shape_the_reader_parses(self):
        body = self.body()
        self.assertEqual(set(body), {"v", "host_boot_id", "proxy_boot_id", "boot_mono",
                                     "mono_now", "api_writes_in_flight", "switches"})
        self.assertEqual(body["v"], 1)
        self.assertEqual(body["host_boot_id"], "1f0e2d3c-host-boot")
        self.assertEqual(body["proxy_boot_id"], boot_identity.BOOT_ID)
        self.assertEqual(body["boot_mono"], boot_identity.BOOT_MONO)
        self.assertEqual(body["api_writes_in_flight"], 0)
        self.assertEqual(set(body["switches"]), {"1", "2", "3"})
        one = body["switches"]["1"]
        self.assertEqual(set(one), {"pipeline_ndtwin", "read_ok", "read_error", "read_mono",
                                    "complete", "complete_why", "replay_restored",
                                    "unrendered_entries", "undated_rows", "entries"})
        self.assertTrue(one["read_ok"])
        self.assertIsNone(one["read_error"])
        self.assertTrue(one["complete"])
        self.assertLessEqual(one["read_mono"], body["mono_now"])
        self.assertEqual((one["unrendered_entries"], one["undated_rows"]), (0, 1))
        self.assertEqual(len(one["entries"]), 2, "the default row is not an entry")
        dated = one["entries"][0]
        self.assertEqual(set(dated), {"table", "priority", "match", "shown", "first_at",
                                      "content_at", "writer"})
        self.assertEqual((dated["table"], dated["priority"]), (LPM_TABLE, 0))
        self.assertEqual(dated["match"], {"hdr.ipv4.dstAddr": {
            "type": "lpm", "value": "0x0a000004", "prefix_len": 32}})
        self.assertEqual(dated["shown"]["match"].get("nw_dst"), "10.0.0.4")
        self.assertEqual((dated["first_at"], dated["content_at"], dated["writer"]),
                         (1000.0, 1025.0, WRITER_API))
        self.assertEqual((one["entries"][1]["first_at"], one["entries"][1]["writer"]),
                         (None, None))
        json.dumps(body)

    def test_a_switch_whose_read_failed_says_so_and_the_others_still_answer(self):
        body = self.body()
        two = body["switches"]["2"]
        self.assertFalse(two["read_ok"])
        self.assertIn("DEADLINE_EXCEEDED", two["read_error"])
        self.assertEqual(two["entries"], [])
        self.assertTrue(body["switches"]["1"]["read_ok"])

    def test_a_switch_with_no_client_is_answered_as_not_connected(self):
        three = self.body()["switches"]["3"]
        self.assertFalse(three["read_ok"])
        self.assertFalse(three["complete"])
        self.assertIn("not connected", three["read_error"])

    def test_the_reads_run_off_the_event_loop(self):
        loop_thread = threading.get_ident()
        self.body()
        self.assertTrue(self.ok.read_on)
        self.assertNotIn(loop_thread, self.ok.read_on)

    def test_a_busy_switch_is_answered_busy_and_the_others_still_answer(self):
        saved = api_routes.TABLE_READ_WAIT_S
        self.addCleanup(setattr, api_routes, "TABLE_READ_WAIT_S", saved)
        api_routes.TABLE_READ_WAIT_S = 0.3

        async def scenario():
            slots = api_routes._table_read_slot(1)
            for _ in range(api_routes.TABLE_READS_PER_SWITCH):
                await slots.acquire()
            loop = asyncio.get_running_loop()
            began = loop.time()
            body = await api_routes.rule_clock()
            took = loop.time() - began
            for _ in range(api_routes.TABLE_READS_PER_SWITCH):
                slots.release()
            return body, took

        body, took = asyncio.run(scenario())
        one = body["switches"]["1"]
        self.assertFalse(one["read_ok"])
        self.assertTrue(one["read_error"].startswith("switch busy"), one["read_error"])
        self.assertEqual(self.ok.read_on, [], "a busy switch was read anyway")
        self.assertLess(took, 2.0)
        self.assertTrue(self.broken.read_on, "the other switch was not read")

    def test_a_read_gives_its_slot_back(self):
        async def scenario():
            await api_routes.rule_clock()
            slots = api_routes._table_read_slot(1)
            for _ in range(api_routes.TABLE_READS_PER_SWITCH):
                await asyncio.wait_for(slots.acquire(), timeout=1.0)
            return True

        self.assertTrue(asyncio.run(scenario()))

    def test_no_topology_is_a_503(self):
        api_routes.topology = None
        with self.assertRaises(HTTPException) as caught:
            self.body()
        self.assertEqual(caught.exception.status_code, 503)

    def test_an_unreadable_boot_id_is_null(self):
        api_routes.HOST_BOOT_ID_PATH = self.boot_id_path + ".missing"
        self.assertIsNone(self.body()["host_boot_id"])

    def test_writes_in_flight_are_reported(self):
        api_routes.api_writes_in_flight.up()
        try:
            self.assertEqual(self.body()["api_writes_in_flight"], 1)
        finally:
            api_routes.api_writes_in_flight.down()

    def test_the_pipeline_and_the_replay_come_from_their_records(self):
        api_routes.pipelines_report = lambda: {"1": {"ndtwin": True}, "2": {"ndtwin": False}}

        class Journals:
            @staticmethod
            def report(dpid):
                return {"replay": {"restored": [{}, {}]} if dpid == 2 else None}
        api_routes.table_journals = Journals()

        switches = self.body()["switches"]
        self.assertEqual((switches["1"]["pipeline_ndtwin"], switches["1"]["replay_restored"]),
                         (True, None))
        self.assertEqual((switches["2"]["pipeline_ndtwin"], switches["2"]["replay_restored"]),
                         (False, 2))


# --- a date ends with its rule. [Co-developed with claude code -- Adam] --------------------


def refused(stub, code):
    """Every Write from now on is answered `code`."""
    stub.write_error = FakeRpcError(code)
    stub.always = True


@unittest.skipUnless(HAVE_P4RUNTIME, "P4Runtime protobufs not available in this interpreter")
class ARefusedDeleteIsSettledByReadingBackTest(unittest.TestCase):
    """
    A delete the switch answered with an error may still have removed the entry. NOT_FOUND says
    it is gone; any other answer is settled by reading the entry back: still there keeps the
    date, gone forgets it, and a read that fails keeps it and leaves the switch's record
    incomplete until a later read-back or delete of that entry, or a push that lands. What the
    caller is told does not change. One set per delete path: the route
    (test_rule_install_times has its "there" and "gone"), the 5-tuple rule, the table entry.
    """

    KEYS = {"hdr.ipv4.dstAddr": "10.0.0.4", "hdr.ipv4.protocol": 6}
    SPEC = {"table": LPM_TABLE, "match": {"hdr.ipv4.dstAddr": ["10.0.1.1", 32]},
            "action_name": "MyIngress.ipv4_forward",
            "action_params": {"dstAddr": "08:00:00:00:01:11", "port": 1}}

    def setUp(self):
        self.stub = RecordingStub()
        self.client = a_client(stub=self.stub, clock=FakeClock())

    def incomplete(self, client=None):
        return (client or self.client).rule_install_times.incomplete_why()

    # the route

    def route_stamped(self):
        self.client.insert_ipv4_route("10.0.0.4", 32, "00:00:00:00:00:04", 3, writer=WRITER_API)
        return self.stub.requests[-1].updates[0].entity.table_entry

    def route_date(self):
        return self.client.rule_install_times.clock_of(
            1, LPM_TABLE, 0, read_back_lpm()["match"])["first_at"]

    def test_a_route_delete_whose_read_back_failed_keeps_the_date_and_is_incomplete(self):
        self.route_stamped()
        refused(self.stub, grpc.StatusCode.INTERNAL)
        self.stub.read_error = FakeRpcError(grpc.StatusCode.DEADLINE_EXCEEDED)

        self.assertFalse(self.client.delete_ipv4_route("10.0.0.4", 32))

        self.assertEqual(self.route_date(), 1000.0)
        self.assertIn("1 entry whose delete", self.incomplete() or "")

    def test_a_later_read_back_of_the_route_ends_the_doubt(self):
        written = self.route_stamped()
        refused(self.stub, grpc.StatusCode.INTERNAL)
        self.stub.read_error = FakeRpcError(grpc.StatusCode.DEADLINE_EXCEEDED)
        self.client.delete_ipv4_route("10.0.0.4", 32)
        self.assertIsNotNone(self.incomplete())

        self.stub.read_error = None
        self.stub.held = [written]
        self.assertFalse(self.client.delete_ipv4_route("10.0.0.4", 32))

        self.assertEqual(self.route_date(), 1000.0)
        self.assertIsNone(self.incomplete())

    def test_a_later_delete_of_the_route_ends_the_doubt(self):
        self.route_stamped()
        refused(self.stub, grpc.StatusCode.INTERNAL)
        self.stub.read_error = FakeRpcError(grpc.StatusCode.DEADLINE_EXCEEDED)
        self.client.delete_ipv4_route("10.0.0.4", 32)
        self.assertIsNotNone(self.incomplete())

        self.stub.write_error = None
        self.assertTrue(self.client.delete_ipv4_route("10.0.0.4", 32))

        self.assertIsNone(self.route_date())
        self.assertIsNone(self.incomplete())

    def test_a_push_that_lands_ends_the_doubt(self):
        self.client.json_path = a_json_file(self)
        self.route_stamped()
        refused(self.stub, grpc.StatusCode.INTERNAL)
        self.stub.read_error = FakeRpcError(grpc.StatusCode.DEADLINE_EXCEEDED)
        self.client.delete_ipv4_route("10.0.0.4", 32)
        self.assertIsNotNone(self.incomplete())

        self.client.set_forwarding_pipeline_config()

        self.assertIsNone(self.incomplete())

    # the 5-tuple rule

    def five_tuple_stamped(self):
        self.client.insert_5tuple_rule(self.KEYS, 101, "00:00:00:00:00:04", 3, writer=WRITER_API)
        return self.stub.requests[-1].updates[0].entity.table_entry

    def five_tuple_date(self):
        return self.client.rule_install_times.clock_of(
            1, self.client.FIVE_TUPLE_TABLE, 101,
            self.client._five_tuple_match(self.KEYS))["first_at"]

    def test_a_refused_five_tuple_delete_that_reads_back_there_keeps_the_date(self):
        self.stub.held = [self.five_tuple_stamped()]
        refused(self.stub, grpc.StatusCode.INTERNAL)

        self.assertFalse(self.client.delete_5tuple_rule(self.KEYS, 101))

        self.assertEqual(self.five_tuple_date(), 1000.0)
        self.assertIsNone(self.incomplete())

    def test_a_refused_five_tuple_delete_that_reads_back_gone_forgets_the_date(self):
        self.five_tuple_stamped()
        refused(self.stub, grpc.StatusCode.INTERNAL)

        self.assertFalse(self.client.delete_5tuple_rule(self.KEYS, 101))

        self.assertIsNone(self.five_tuple_date())
        self.assertIsNone(self.incomplete())

    def test_a_five_tuple_delete_whose_read_back_failed_keeps_the_date_and_is_incomplete(self):
        self.five_tuple_stamped()
        refused(self.stub, grpc.StatusCode.UNAVAILABLE)
        self.stub.read_error = FakeRpcError(grpc.StatusCode.UNAVAILABLE)

        self.assertFalse(self.client.delete_5tuple_rule(self.KEYS, 101))

        self.assertEqual(self.five_tuple_date(), 1000.0)
        self.assertIsNotNone(self.incomplete())

    def test_a_five_tuple_delete_answered_not_found_forgets_without_reading(self):
        self.five_tuple_stamped()
        refused(self.stub, grpc.StatusCode.NOT_FOUND)
        self.stub.read_error = FakeRpcError(grpc.StatusCode.UNAVAILABLE)

        self.assertFalse(self.client.delete_5tuple_rule(self.KEYS, 101))

        self.assertIsNone(self.five_tuple_date())
        self.assertIsNone(self.incomplete())

    # the table entry

    def table_client(self):
        stub = RecordingStub()
        client = a_writes_client(stub=stub)
        client.bind_routes(None)
        client.rule_install_times = RuleInstallTimes(monotonic=FakeClock())
        client.write_table_entry(self.SPEC, writer=WRITER_API)
        return client, stub, stub.requests[-1].updates[0].entity.table_entry

    def table_date(self, client):
        return client.rule_install_times.clock_of(
            1, LPM_TABLE, 0, read_back_lpm(dst=bytes([10, 0, 1, 1]))["match"])["first_at"]

    def delete_raises(self, client, code):
        with self.assertRaises(grpc.RpcError) as caught:
            client.write_table_entry(self.SPEC, "delete", writer=WRITER_API)
        self.assertEqual(caught.exception.code(), code, "not the delete's own error")

    def test_a_refused_table_entry_delete_that_reads_back_there_keeps_the_date(self):
        client, stub, written = self.table_client()
        stub.held = [written]
        refused(stub, grpc.StatusCode.INTERNAL)

        self.delete_raises(client, grpc.StatusCode.INTERNAL)

        self.assertEqual(self.table_date(client), 1000.0)
        self.assertIsNone(self.incomplete(client))

    def test_a_refused_table_entry_delete_that_reads_back_gone_forgets_the_date(self):
        client, stub, _written = self.table_client()
        refused(stub, grpc.StatusCode.INTERNAL)

        self.delete_raises(client, grpc.StatusCode.INTERNAL)

        self.assertIsNone(self.table_date(client))
        self.assertIsNone(self.incomplete(client))

    def test_a_table_entry_delete_whose_read_back_failed_keeps_the_date_and_is_incomplete(self):
        client, stub, _written = self.table_client()
        refused(stub, grpc.StatusCode.DEADLINE_EXCEEDED)
        stub.read_error = FakeRpcError(grpc.StatusCode.UNAVAILABLE)

        self.delete_raises(client, grpc.StatusCode.DEADLINE_EXCEEDED)

        self.assertEqual(self.table_date(client), 1000.0)
        self.assertIsNotNone(self.incomplete(client))

    def test_a_table_entry_delete_answered_not_found_forgets_without_reading(self):
        client, stub, _written = self.table_client()
        refused(stub, grpc.StatusCode.NOT_FOUND)
        stub.read_error = FakeRpcError(grpc.StatusCode.UNAVAILABLE)

        self.delete_raises(client, grpc.StatusCode.NOT_FOUND)

        self.assertIsNone(self.table_date(client))
        self.assertIsNone(self.incomplete(client))

    # [Co-developed with claude code -- Adam] Where only the client stopped waiting, where the
    # read cannot see the entry, and what each delete path still answers.

    def test_a_delete_that_timed_out_and_reads_back_there_keeps_the_date_in_doubt(self):
        # The switch may still carry the delete out after the read found the entry, so the
        # date stays and the record is incomplete.
        for code in (grpc.StatusCode.DEADLINE_EXCEEDED, grpc.StatusCode.UNAVAILABLE,
                     grpc.StatusCode.CANCELLED):
            with self.subTest(code=code):
                self.setUp()
                self.stub.held = [self.five_tuple_stamped()]
                refused(self.stub, code)

                self.assertFalse(self.client.delete_5tuple_rule(self.KEYS, 101))

                self.assertEqual(self.five_tuple_date(), 1000.0)
                self.assertIn("1 entry whose delete", self.incomplete() or "")

    def test_a_refused_delete_of_a_default_entry_is_not_read_back_and_keeps_its_date(self):
        # A read of every table never returns a table's default entry, so a read-back would
        # find it gone while it is still there.
        stub = RecordingStub()
        client = a_writes_client(stub=stub)
        client.bind_routes(None)
        client.rule_install_times = RuleInstallTimes(monotonic=FakeClock())
        spec = {"table": LPM_TABLE, "default_action": True,
                "action_name": "MyIngress.ipv4_forward",
                "action_params": {"dstAddr": "08:00:00:00:01:11", "port": 1}}
        client.write_table_entry(spec, writer=WRITER_API)
        reads = []
        stub.Read = lambda request, timeout=None: reads.append(request) or iter(())
        refused(stub, grpc.StatusCode.INTERNAL)

        with self.assertRaises(grpc.RpcError):
            client.write_table_entry(spec, "delete", writer=WRITER_API)

        self.assertEqual(reads, [])
        self.assertEqual(client.rule_install_times.clock_of(
            1, LPM_TABLE, 0, {}, default=True)["first_at"], 1000.0)
        self.assertIsNone(self.incomplete(client))

    def test_a_route_delete_whose_read_back_raises_answers_as_before(self):
        # Answered INTERNAL: the read's failure is swallowed and the delete answers False with
        # its print. Answered UNKNOWN: the read's failure comes out, as it always did.
        self.route_stamped()
        refused(self.stub, grpc.StatusCode.INTERNAL)
        self.stub.read_error = KeyError("unreadable")
        printed = io.StringIO()
        with contextlib.redirect_stdout(printed):
            self.assertFalse(self.client.delete_ipv4_route("10.0.0.4", 32))
        self.assertIn("Failed to delete route", printed.getvalue())

        refused(self.stub, grpc.StatusCode.UNKNOWN)
        with self.assertRaises(KeyError):
            self.client.delete_ipv4_route("10.0.0.4", 32)

    def test_a_table_entry_delete_that_raised_with_no_status_reads_nothing(self):
        # An error with no gRPC status (a closed channel) was raised before anything was sent:
        # no read, the date stays, the record stays whole, and that error comes out.
        client, stub, _written = self.table_client()
        reads = []
        stub.Read = lambda request, timeout=None: reads.append(request) or iter(())
        stub.write_error, stub.always = ValueError("closed channel"), True

        with self.assertRaises(ValueError):
            client.write_table_entry(self.SPEC, "delete", writer=WRITER_API)

        self.assertEqual(reads, [])
        self.assertEqual(self.table_date(client), 1000.0)
        self.assertIsNone(self.incomplete(client))


def a_json_file(test):
    handle, path = tempfile.mkstemp(suffix=".json")
    with os.fdopen(handle, "wb") as fh:
        fh.write(b"{}")
    test.addCleanup(os.unlink, path)
    return path


class ReplacementClient:
    """The client a readopt builds: what readopt_switch drives, a record, and a push that
    raises `push_error` (None: lands)."""

    arbitration = True
    mastership_confirmed = True
    pipeline_cookie = None

    def __init__(self, push_error=None):
        self.push_error = push_error
        self.packet_in_callback = None
        self.sample_callback = None
        self.stopped = False
        self.rule_install_times = RuleInstallTimes()

    def start(self, push_config=True):
        pass

    def read_pipeline_cookie(self, timeout_s=None):
        return None

    def set_forwarding_pipeline_config(self):
        if self.push_error is not None:
            raise self.push_error

    def write_clone_session(self):
        return True

    def stop(self):
        self.stopped = True

    def insert_ipv4_route(self, dst_ip, prefix_len, mac, port, *, writer):
        return True


@unittest.skipUnless(HAVE_P4RUNTIME, "P4Runtime protobufs not available in this interpreter")
class APushThatRaisedEndsTheDatesBeforeItTest(unittest.TestCase):
    """
    A pipeline push that raised may still have emptied the switch. No date from before it is
    served, by any client of that switch -- the one that pushed, and the old one a failed
    readopt keeps -- and the record is incomplete until a push lands. A push the switch refused
    with PERMISSION_DENIED or UNAUTHENTICATED is taken to have destroyed nothing: the dates stay.
    """

    def setUp(self):
        self.clock = FakeClock()
        self.stub = RecordingStub()
        self.client = a_client(stub=self.stub, clock=self.clock, json_path=a_json_file(self))
        self.client.insert_ipv4_route("10.0.0.4", 32, "00:00:00:00:00:04", 3, writer=WRITER_API)
        self.match = read_back_lpm()["match"]

    def push_raises(self, error):
        def push(request, timeout=None):
            raise error
        self.stub.SetForwardingPipelineConfig = push

    def date(self, client=None):
        return (client or self.client).rule_install_times.clock_of(
            1, LPM_TABLE, 0, self.match)["first_at"]

    def test_a_push_that_raised_drops_the_dates_until_a_push_lands(self):
        self.push_raises(FakeRpcError(grpc.StatusCode.DEADLINE_EXCEEDED))
        with self.assertRaises(grpc.RpcError):
            self.client.set_forwarding_pipeline_config()

        self.assertIsNone(self.date())
        self.assertIsNone(self.client.rule_install_times.age_seconds(1, LPM_TABLE, 0, self.match))
        why = self.client.rule_install_times.incomplete_why()
        self.assertIn("DEADLINE_EXCEEDED", why or "")

        del self.stub.SetForwardingPipelineConfig
        self.client.set_forwarding_pipeline_config()
        self.assertIsNone(self.client.rule_install_times.incomplete_why())
        self.clock.advance(5)
        self.client.insert_ipv4_route("10.0.0.4", 32, "00:00:00:00:00:04", 3, writer=WRITER_API)
        self.assertEqual(self.date(), 1005.0)

    def test_a_push_whose_status_cannot_say_it_was_untouched_drops_the_dates(self):
        for error in (FakeRpcError(grpc.StatusCode.UNAVAILABLE),
                      FakeRpcError(grpc.StatusCode.INVALID_ARGUMENT),
                      FakeRpcError(grpc.StatusCode.INTERNAL),
                      FakeRpcError(grpc.StatusCode.UNIMPLEMENTED),
                      RuntimeError("no status")):
            with self.subTest(error=error):
                client = a_client(clock=self.clock, json_path=a_json_file(self))
                client.insert_ipv4_route("10.0.0.4", 32, "00:00:00:00:00:04", 3,
                                         writer=WRITER_API)

                def push(request, timeout=None, error=error):
                    raise error
                client.stub.SetForwardingPipelineConfig = push
                with self.assertRaises(type(error)):
                    client.set_forwarding_pipeline_config()
                self.assertIsNone(self.date(client))
                self.assertIsNotNone(client.rule_install_times.incomplete_why())

    def test_a_push_the_switch_refused_untouched_keeps_the_dates(self):
        for code in (grpc.StatusCode.PERMISSION_DENIED, grpc.StatusCode.UNAUTHENTICATED):
            with self.subTest(code=code):
                self.push_raises(FakeRpcError(code))
                with self.assertRaises(grpc.RpcError):
                    self.client.set_forwarding_pipeline_config()
                self.assertEqual(self.date(), 1000.0)
                self.assertIsNone(self.client.rule_install_times.incomplete_why())

    def readopt(self, push_error):
        topo = a_fabric(self.client)
        new = ReplacementClient(push_error)
        return topo, new, topo.readopt_switch(1, lambda dpid: new, None, settle_s=0)

    def test_a_failed_readopt_stops_the_old_client_serving_its_dates(self):
        self.stub.held = [self.stub.requests[0].updates[0].entity.table_entry]
        topo, _new, result = self.readopt(FakeRpcError(grpc.StatusCode.DEADLINE_EXCEEDED))
        self.assertEqual(result["status"], "failed", result)
        self.assertIs(topo.switches[1], self.client, "the old client stays the switch's")

        answer = api_routes._rule_clock_switch(1, topo.switches[1])
        self.assertFalse(answer["complete"])
        self.assertIn("DEADLINE_EXCEEDED", answer["complete_why"])
        self.assertEqual([e["first_at"] for e in answer["entries"]], [None])
        self.assertIsNone(self.client.rule_install_times.age_seconds(1, LPM_TABLE, 0, self.match))

        again, landed, result = self.readopt(None)
        self.assertEqual(result["status"], "success", result)
        self.assertIs(again.switches[1], landed)
        self.assertIsNone(landed.rule_install_times.incomplete_why())

    def test_a_readopt_whose_push_the_switch_refused_untouched_keeps_the_old_dates(self):
        topo, _new, result = self.readopt(FakeRpcError(grpc.StatusCode.PERMISSION_DENIED))
        self.assertEqual(result["status"], "failed", result)
        self.assertEqual(self.date(topo.switches[1]), 1000.0)
        self.assertIsNone(self.client.rule_install_times.incomplete_why())

    def test_a_busy_switch_still_says_whether_its_record_is_whole(self):
        self.client.rule_install_times.void("a pipeline push raised UNAVAILABLE")
        answer = api_routes._rule_clock_busy(1, self.client)
        self.assertFalse(answer["read_ok"])
        self.assertEqual((answer["complete"], answer["complete_why"]),
                         (False, "a pipeline push raised UNAVAILABLE"))


class SwappingSlots:
    """
    The slot locks, with a seam: the first `lock()` after `arm()` swaps the switch's client
    before the lock is taken -- what a readopt does when it lands between a route write's
    lookup of its client and its slot lock. No sleeping: the swap happens at that one point.
    """

    def __init__(self, topo, dpid, replacement):
        self._real = slot_priority.SlotPriorities()
        self._topo, self._dpid, self._replacement = topo, dpid, replacement
        self._armed = False

    def arm(self):
        self._armed = True

    def lock(self, dpid, ipv4_dst):
        if self._armed:
            self._armed = False
            self._topo.switches[self._dpid] = self._replacement
        return self._real.lock(dpid, ipv4_dst)

    def __getattr__(self, name):
        return getattr(self._real, name)


@unittest.skipUnless(HAVE_P4RUNTIME, "P4Runtime protobufs not available in this interpreter")
class TheClientIsTakenUnderTheSlotLockTest(unittest.TestCase):
    """
    Each ipv4_lpm write looks its client up under the slot's lock. A readopt that swapped the
    client while the write waited for the lock must see the write go through the new client: a
    write through the old one would land on a client nobody reads, and be dated there.
    """

    def setUp(self):
        self.old, self.new = WriterClient(), WriterClient()
        self.topo = a_fabric(self.old)
        self.topo.switches = {1: self.old, 2: WriterClient()}
        self.slots = SwappingSlots(self.topo, 1, self.new)
        self.topo._slots = self.slots

    def assert_written_through_the_new_client(self, verb):
        self.assertEqual([v for v, _w in self.new.calls], [verb])
        self.assertEqual([v for v, _w in self.old.calls if v == verb], [],
                         "written through the client the readopt replaced")

    def test_route_flow_writes_through_the_client_it_finds_under_the_lock(self):
        self.slots.arm()
        self.assertTrue(self.topo.route_flow(1, {"nw_dst": H2}, OUT, 100))
        self.assert_written_through_the_new_client("insert_ipv4_route")

    def test_modify_flow_writes_through_the_client_it_finds_under_the_lock(self):
        self.slots.arm()
        self.assertTrue(self.topo.modify_flow(1, {"nw_dst": H2}, OUT))
        self.assert_written_through_the_new_client("modify_ipv4_route")

    def test_unroute_flow_writes_through_the_client_it_finds_under_the_lock(self):
        self.topo.install_initial_routes()
        self.old.calls.clear()
        self.slots.arm()
        self.assertTrue(self.topo.unroute_flow(1, {"nw_dst": H2}, 100))
        self.assert_written_through_the_new_client("insert_ipv4_route")

    def test_the_refill_writes_through_the_client_it_finds_under_the_lock(self):
        self.slots.arm()
        self.topo.install_initial_routes(only_dpid=1)
        self.assertTrue(self.new.calls, "the refill wrote nothing; the fixture is wrong")
        self.assertEqual(self.old.calls, [], "written through the client the readopt replaced")


if __name__ == "__main__":
    unittest.main(verbosity=2)
