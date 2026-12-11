from fastapi import APIRouter, Request, BackgroundTasks, HTTPException
# [Co-developed with claude code -- Adam] GET /p4/table_entry's required, non-empty `table`.
from fastapi import Query
from fastapi.responses import JSONResponse
from starlette.concurrency import run_in_threadpool
import json
import time
from typing import Optional
# [Co-developed with claude code -- Adam] GET /p4/rule_clock and the write handlers' count.
import functools
import threading
# [Co-developed with claude code -- Adam] GET /p4/table_entry's own reader threads.
import asyncio
from concurrent.futures import ThreadPoolExecutor
from google.rpc import code_pb2, status_pb2
from p4.v1 import p4runtime_pb2
from proxy_agent.topology_manager import TopologyManager, UnsupportedMatchError, needs_five_tuple
# [Co-developed with claude code -- Adam] FIXED-ISSUES C-6: an install refused before the switch.
from proxy_agent.topology_manager import FlowRequestUnusable
# [Co-developed with claude code -- Adam] A destination-only modify is honoured at the
# priority its slot holds, and refused (501) at any other (decided 2026-10-16).
from proxy_agent.slot_priority import (CONTROL_PLANE_ROUTE_PRIORITY, SlotPriorityNotHeld,
                                       named_priority)
from proxy_agent import ryu_topology, ryu_flow_stats, slot_priority
# [Co-developed with claude code -- Adam] GET /p4/register's two bmv2 thrift calls.
from proxy_agent import bm_thrift
# [Co-developed with claude code -- Adam]
# The three refusals POST /p4/table_entry has to turn into 409 / 501 / 400. Imported as types
# rather than matched on a message, because a message is a string somebody will reword and a
# status code derived from one would silently become a 500 the day they did. No cycle:
# p4_client imports boot_identity, rule_install_times and sflow_emitter, none of which reach
# back here.
from proxy_agent.p4_client import (ControlPlaneReadOnly, CounterNotFound, RPC_TIMEOUT_S,
                                   DirectCounterUnrenderable, TableEntryInvalid,
                                   TableEntryUnsupported, TableOwnedByNDTwin)
# The binding a route is written through, and the 501 when there is none.
# [Co-developed with claude code -- Adam]
from proxy_agent import route_binding
from proxy_agent.route_binding import RouteWriteUnsupported
# [Co-developed with claude code -- Adam] What POST /p4/table_entry records into, and the one
# place that decides whether a record may be called "journaled". No cycle: rule_journal imports
# only the standard library and rule_install_times.
from proxy_agent import rule_journal
# [Co-developed with claude code -- Adam] GET /p4/rule_clock. No cycle: neither imports this.
from proxy_agent import boot_identity
from proxy_agent.rule_install_times import WRITER_API
from proxy_agent.rule_journal import ReplayPending, SwitchBusy, SwitchGone

# We will attach the topology manager instance to the router later
router = APIRouter()
topology = None # To be injected in main.py

def inject_topology(topo: TopologyManager):
    global topology
    topology = topo


# --- how many API writes are between their handler's entry and its return ---------------------
# [Co-developed with claude code -- Adam]
#
# Served as `api_writes_in_flight` on GET /p4/rule_clock, so a reader that wants every write an
# app sent to have landed (or failed) can wait for it to reach 0. Counted from the handler's
# entry, before the body is read or a pool thread is awaited, down in `finally`: a write whose
# HTTP caller gave up still counts until its handler returns. The five handlers are
# /stats/flowentry/{add,modify,delete,delete_strict} and POST /p4/table_entry.


class _InFlight:
    """A counter shared by the event loop and the threadpool."""

    def __init__(self):
        self._lock = threading.Lock()
        self._n = 0

    def up(self):
        with self._lock:
            self._n += 1

    def down(self):
        with self._lock:
            self._n -= 1

    def value(self):
        with self._lock:
            return self._n


api_writes_in_flight = _InFlight()


def _counts_as_api_write(handler):
    """Count `handler` (an async route handler) in `api_writes_in_flight` while it runs."""
    @functools.wraps(handler)
    async def counted(*args, **kwargs):
        api_writes_in_flight.up()
        try:
            return await handler(*args, **kwargs)
        finally:
            api_writes_in_flight.down()
    return counted

# Injected alongside the topology, for POST /p4/readopt/{dpid} (Phase 7 powerOn).
# [Co-developed with claude code -- Adam]
# The factory lives in main.py because that is where the p4info/json paths and the gRPC port
# numbering are decided; this module only knows how to hand it a dpid. The sample callback is
# the sFlow emitter's, wired the same way startup() wires it.
readopt_client_factory = None
readopt_sample_callback = None
# [Co-developed with claude code -- Adam]
# The third injected piece: main.py's `readopt_switch(topology, dpid, factory, callback)`.
# TopologyManager owns the re-adoption sequence and knows nothing about app packages, and what a
# foreign pipeline changes -- no clone session, the package's entries re-applied afterwards -- is
# package knowledge. So the decision is made where the package is known (main.py) and this module
# stays the translator from a result dict to a status code, which is all it ever was.
readopt_runner = None

def inject_readopt(client_factory, sample_callback, runner):
    global readopt_client_factory, readopt_sample_callback, readopt_runner
    readopt_client_factory = client_factory
    readopt_sample_callback = sample_callback
    readopt_runner = runner


# Injected for GET /sflow/stats. [Co-developed with claude code -- Adam]
# The emitter already counts datagrams_sent, samples_sent and send_errors and has done since it was
# written; nothing in this repository ever read them. Telemetry was measured losing 34% of its bytes
# under CPU contention, and the measurement could not say which stage lost them, because the send
# side had no observable. This is the reader those counters never had.
#
# The emitter instance is injected rather than reached through readopt_sample_callback.__self__,
# which would work -- a bound method carries its instance -- but would make "handle_sample happens
# to be a method" part of this module's contract by accident.
sflow_emitter = None


def inject_emitter(emitter):
    global sflow_emitter
    sflow_emitter = emitter


# --- what the app package switched off. [Co-developed with claude code -- Adam] --------------
#
# 🔴 SKIPPING IS NOT SILENCE. A fabric running somebody else's control plane has
# no telemetry, no discovered links and no proxy-installed routes, and every one of those looks
# from the outside exactly like a fault. `GET /p4/switch_state` is where the kernel and an
# operator already look for this switch's evidence, so it is where the answer to "why is there
# none" has to be.
#
# Callables rather than a dict so the answer is read at request time: `skipped` is null until
# startup has decided, and a snapshot taken at injection would freeze that null in place.
control_plane_report = None
entries_recorded_report = None


def inject_control_plane(report, entries_recorded):
    global control_plane_report, entries_recorded_report
    control_plane_report = report
    entries_recorded_report = entries_recorded


# --- the second half of the same disclosure. [Co-developed with claude code -- Adam]
#
# A second injector rather than three more arguments on the one above: `control_plane` and
# `entries_recorded` answer "what did the package switch off" and "how many rules did it declare",
# and these answer "which program is each switch running" and "what actually got written". Both
# are read at request time for the reason the first pair is -- startup fills them in while the
# kernel is already polling.
#
# `note_api_table_entry_write` is the counter POST /p4/table_entry increments. It lives in main.py
# with the other per-switch bookkeeping; this module holds no state of its own so that a proxy
# restart cannot leave a stale count behind an endpoint.
pipelines_report = None
table_entries_report = None
note_api_table_entry_write = None


def inject_package_reports(pipelines, table_entries, note_api_write):
    global pipelines_report, table_entries_report, note_api_table_entry_write
    pipelines_report = pipelines
    table_entries_report = table_entries
    note_api_table_entry_write = note_api_write


# --- the table-entry journal POST /p4/table_entry writes through. [Co-developed with claude code -- Adam]
#
# Injected, like everything else here, so a test can hand the route its own directory. 🔴 NONE IS
# A DEGRADED MODE, NOT A DEFAULT: with no journal injected the route still writes the entry and
# says `journal.enabled: false`, because an endpoint that refused to write for want of a journal
# would be a worse outage than a missing record. What stops that from being how production runs
# is tests/test_table_entry_journal.py, which imports `main` and asks what it injected -- the
# same assertion test_journal_is_wired_in_main.py makes for the routing journal, for the same
# reason (the rule journal once had fourteen green tests and no caller).
table_journals = None


def inject_table_journals(journals):
    global table_journals
    table_journals = journals


# --- the telemetry half of the disclosure. [Co-developed with claude code -- Adam]
#
# 🔴 A THIRD INJECTOR, NOT THREE MORE ARGUMENTS ON THE SECOND. The pair above answers "which
# program is on each switch and what got written to it". These answer "where does each switch's
# telemetry come from, and is anything actually emitting" -- and that is the question a reader
# asks when the twin shows zeros, which is the same picture a dead fabric shows. Callables, read
# at request time, for the reason the other two are: startup fills them in while the kernel is
# already polling, and `link_emitter.alive` is a live check of a pid that can die at any moment.
telemetry_report = None
pre_entries_report = None
control_plane_telemetry = None


def inject_telemetry_reports(telemetry, pre_entries, fabric_telemetry):
    global telemetry_report, pre_entries_report, control_plane_telemetry
    telemetry_report = telemetry
    pre_entries_report = pre_entries
    control_plane_telemetry = fabric_telemetry


# --- the roles half of the disclosure. [Co-developed with claude code -- Adam]
# A fourth injector, for the reason the third was one: these answer a different question --
# "what may this switch be asked to do, and what could its flow table not be rendered as" -- and
# a reporter that is not injected adds no key at all, so a proxy that has not wired them cannot
# be read as one that reports every switch incapable.
capabilities_report = None
flow_stats_report = None


#: What seeding the declared links did, for the
#: FABRIC -- {directions, error} on a fabric whose links are declared, null on one whose are
#: not. Its own injector, for the same reason as the one below: not injected, no key.
#: [Co-developed with claude code -- Adam]
declared_links_report = None


def inject_declared_links_report(report):
    global declared_links_report
    declared_links_report = report


def inject_roles_reports(capabilities, flow_stats):
    global capabilities_report, flow_stats_report
    capabilities_report = capabilities
    flow_stats_report = flow_stats


#: The fabric's `reroute` -- {available, reason, detail} -- and the
#: heartbeat's disclosure, both TOP-LEVEL because both are facts about the fabric, like
#: `declared_links`. Their own injector, for the same reason: not injected, no key.
#: [Co-developed with claude code -- Adam]
reroute_report = None
heartbeat_report = None


def inject_heartbeat_reports(reroute, heartbeat):
    global reroute_report, heartbeat_report
    reroute_report = reroute
    heartbeat_report = heartbeat


def _read_only_conflict(err, dpid):
    """
    A write refused because this fabric's control plane is somebody else's, as a 409.

    [Co-developed with claude code -- Adam]
    Under `control_plane.mode: external` every write is refused by `P4RuntimeClient._refuse_write`,
    which RAISES `ControlPlaneReadOnly` so that no retry loop can spin on it. `POST
    /p4/table_entry` turned that into a 409; the three flowentry endpoints did not catch it, and
    FastAPI answered 500 -- the proxy looking broken over a request it had refused on purpose,
    before anything reached the switch. The body is `/p4/table_entry`'s 409, word for word.
    """
    return HTTPException(
        status_code=409,
        detail={"error": "external control plane", "dpid": dpid, "message": str(err)})


def _route_write_unsupported(err, dpid):
    """
    A route write this switch has no binding for, as the 501 the other unsupported writes use.

    [Co-developed with claude code -- Adam]
    Replaces what a foreign pipeline used to answer: a 500 out of a
    KeyError, or -- on the seven exercises that declare ndtwin_switch's own names -- a write into
    the author's table that silently MODIFY'd an entry they had declared. The shape is
    `_refuse_unhonourable_priority`'s and the six group/meter endpoints': `outcome:
    unsupported_on_p4` plus a reason word (`unbound`, `owned_by_package`, or
    `no_five_tuple_role`), with `remedy` placed ahead of the prose so it lands inside the 200
    bytes the kernel keeps of a failure body (HttpRoutingStrategyBase.cpp:62-79).
    """
    remedy = {
        route_binding.REASON_UNBOUND:
            "declare roles.ipv4_route in the package, or use POST /p4/table_entry",
        route_binding.REASON_OWNED_BY_PACKAGE:
            "the package owns this table: use POST /p4/table_entry",
        route_binding.REASON_NO_FIVE_TUPLE_ROLE:
            "use POST /p4/table_entry; a bound route takes the destination only",
    }.get(err.reason, "use POST /p4/table_entry")
    return HTTPException(
        status_code=501,
        detail={
            "error": "no NDTwin route binding for this write",
            "outcome": "unsupported_on_p4",
            "reason": err.reason,
            "remedy": remedy,
            "dpid": dpid,
            "message": str(err),
        })


def _grpc_status_name(exc):
    """
    The gRPC status name of an exception, or None if it is not a gRPC error.

    [Co-developed with claude code -- Adam]
    grpc.RpcError exposes code() but the concrete class is an internal name
    (_MultiThreadedRendezvous, _InactiveRpcError) that means nothing in a log. Duck-typed rather
    than `isinstance(exc, grpc.RpcError)`: a non-gRPC exception has no code() and falls back, so
    this stays the one predicate for "did something below us fail with a status", whatever the
    class. (This module imports p4_client, so gRPC is now a transitive
    dependency; an earlier version of this note said it was not, and that half has stopped
    being true.)
    """
    code = getattr(exc, "code", None)
    if not callable(code):
        return None
    try:
        status = code()
    except Exception:  # noqa: BLE001 -- reporting an error must not raise a second one
        return None
    return getattr(status, "name", None)

def _p4rt_error(exc):
    """
    The switch's own reason for refusing a write, or None when the error does not carry one.

    [Co-developed with claude code -- Adam]
    A failed P4Runtime Write comes back at the gRPC top level as UNKNOWN with an empty message.
    The real code and text are in the `grpc-status-details-bin` trailer, one `p4.v1.Error` per
    update (measured on a throwaway simple_switch_grpc, ternary-a0 `stock/01`). `code()` alone
    therefore reports NOT_FOUND, INVALID_ARGUMENT and ALREADY_EXISTS all as UNKNOWN, and a
    caller cannot tell "that entry is not there" from "the switch is broken".

    Returns `{"code": "<google.rpc.Code name>", "message": "..."}` for the first update that was
    not OK. Never raises: this runs while an error is already being reported, and a second
    exception from a malformed trailer would replace the 502 with a 500.
    """
    try:
        trailers = exc.trailing_metadata()
    except Exception:  # noqa: BLE001 -- not a gRPC error, or a stub without trailers
        return None
    try:
        for key, value in trailers or ():
            if key != "grpc-status-details-bin":
                continue
            status = status_pb2.Status()
            status.ParseFromString(value)
            for detail in status.details:
                error = p4runtime_pb2.Error()
                if not detail.Unpack(error) or error.canonical_code == 0:
                    continue
                try:
                    name = code_pb2.Code.Name(error.canonical_code)
                except ValueError:
                    name = str(error.canonical_code)
                return {"code": name, "message": error.message}
    except Exception:  # noqa: BLE001 -- see above
        return None
    return None


# --- Ryu-shaped topology, polled by the kernel -------------------------------------------
# [Co-developed with claude code -- Adam]
#
# TopologyAndFlowMonitor polls these three and parses them in updateSwitches/updateHosts/
# updateLinks. Serving Ryu's shapes means those functions work unchanged in P4 mode, the same
# way the proxy synthesises sFlow rather than adding a second ingest path.
#
# /ndt/inform_switch_entered alone is not enough: measured on a live kernel it took switches
# from 0/10 to 10/10 enabled but left edges at 0/40, so BFS still found no path. Edges are
# enabled by updateLinks(), which only runs off this poll.


@router.get("/sflow/stats")
async def sflow_stats():
    """Send-side sFlow counters, raw and cumulative. [Co-developed with claude code -- Adam]

    The 34% of telemetry that goes missing can be lost at any of four stages, and this is the only
    one with no observable. samples_sent falling with the twin puts the loss upstream in bmv2;
    samples_sent holding while the twin falls puts it downstream, in the kernel, which would be a
    bug rather than a resource limit.

    Cumulative counters are returned raw, with the wall clock beside them, because the caller must
    differentiate two reads over a window. This project has already published a number obtained by
    averaging a cumulative counter, and it looked entirely reasonable.

    Not wired is an ERROR, never zeros. Returning zeros when the emitter was never injected is
    indistinguishable from "the send side stopped sending" -- which is precisely the signal this
    endpoint exists to detect, so the one failure it must not have is the one that mimics its own
    finding. This repo's largest live defect family is a writer with no reader; the second-largest
    is a reader that silently reports the absence of its own wiring as data.
    """
    if sflow_emitter is None:
        raise HTTPException(status_code=503,
                            detail="sflow emitter not injected -- this is a wiring failure, "
                                   "not a measurement of zero")
    return {
        "t": time.time(),
        "datagrams_sent": sflow_emitter.datagrams_sent,
        "samples_sent": sflow_emitter.samples_sent,
        "send_errors": sflow_emitter.send_errors,
        "batch_size": getattr(sflow_emitter, "batch_size", None),
    }


@router.get("/v1.0/topology/switches")
async def topology_switches():
    if topology is None:
        return []
    # [Co-developed with claude code -- Adam]
    # connected_switch_dpids(), not switches.keys(). render_switches' contract -- "a switch the
    # proxy cannot reach does not appear, so the kernel does not mark it enabled" -- was correct
    # and this caller was the one breaking it: switches.keys() is every client ever built, dead
    # ones included. See connected_switch_dpids for what that cost the twin.
    return ryu_topology.render_switches(topology.connected_switch_dpids())


@router.get("/v1.0/topology/links")
async def topology_links():
    if topology is None:
        return []
    # Links the beacon watchdog believes are down are omitted, or the kernel's next topology poll
    # re-enables the edge -- updateLinks has no path that sets isEnabled false.
    #
    # The poll interval is 5 s for the kernel process's first 90 s and 30 s thereafter
    # (kWhileConverging / kOnceConverged / kConvergingFor in TopologyAndFlowMonitor.cpp's run()).
    # This comment used to say "1 s ... within a second", which was a misreading of the 1 s sleep
    # slice in that same loop -- the slice exists so stop() need not wait out a whole interval.
    # The reason for filtering is unchanged; the undo window is 5-30x wider than stated.
    # See TopologyManager.down_link_endpoints for the full argument.
    # [Co-developed with claude code -- Adam]
    return ryu_topology.render_links(topology.net, topology.down_link_endpoints())


@router.get("/v1.0/topology/hosts")
async def topology_hosts():
    if topology is None:
        return []
    return ryu_topology.render_hosts(topology.net)


@router.get("/ryu_server/all_destination_paths")
async def get_all_paths():
    """
    Host-to-host paths in the shape the kernel's setAllPaths consumes.

    [Co-developed with claude code -- Adam]
    Previously returned TopologyManager's own `[{"node":..., "paths":{...}}]` structure, which
    the kernel cannot read: it requires a `{"status":"success","all_destination_paths":[...]}`
    envelope containing `[node, out_port]` pair lists, and refuses the body outright when
    `status` is absent. That mismatch is why `get_path_switch_count` answered "Path not found"
    in P4 mode even with the graph fully enabled -- `m_switchCountMap` is filled from here, not
    from the topology poll.

    The format matches intelligent_router.py, which is the working reference for OVS mode.
    """
    if not topology:
        return {"status": "success", "all_destination_paths": []}
    # [Co-developed with claude code -- Adam] An external control plane on its own
    # pipeline: the forwarding is its controller's and nothing installed is known here, so no
    # path is reported -- "unknown", not a shortest path over the declared links.
    if getattr(topology, "destination_paths_unknown", False):
        return {"status": "success", "all_destination_paths": []}
    # Links the watchdog believes are down are excluded from the search, or m_switchCountMap ends
    # up holding a route over a dead link. [Co-developed with claude code -- Adam]
    return ryu_topology.render_destination_paths(
        topology.net, topology.down_link_endpoints(), topology.installed_routes())

# [Co-developed with claude code -- Adam]
# These three stay `async def` because they must `await request.json()`, so the blocking half is
# pushed to the threadpool by hand instead. route_flow/unroute_flow/modify_flow all end in a gRPC
# Write against one switch, and a switch that is alive but not answering blocks that call -- on the
# event loop, that is the same total outage get_flow_stats caused (see its docstring for the
# measurement). run_in_threadpool is what FastAPI itself uses for `def` endpoints, so this puts
# them on the identical footing without changing how the body is parsed or how errors propagate.

async def _flowentry_body(request: Request):
    """
    The request body as a dict, or a 400 that says what was wrong with it.

    [Co-developed with claude code -- Adam]
    `await request.json()` raises straight through to a 500 for a body that is not JSON at
    all, and `data.get(...)` does the same for a body that is JSON but not an object (live
    2026-08-16). Same defect class MalformedMatchError closed one layer down: a malformed
    request is the client's error and must be answered as one, not as a proxy crash.
    """
    try:
        data = await request.json()
    except ValueError:
        # json.JSONDecodeError and UnicodeDecodeError are both ValueError subclasses.
        raise HTTPException(status_code=400,
                            detail={"error": "malformed body",
                                    "message": "request body is not valid JSON"})
    if not isinstance(data, dict):
        raise HTTPException(status_code=400,
                            detail={"error": "malformed body",
                                    "message": "request body must be a JSON object, got "
                                               + type(data).__name__})
    return data


def _named_priority(data):
    """
    The priority this caller actually asked for, or None if they asked for none.

    [Co-developed with claude code -- Adam]
    slot_priority.named_priority holds the rule (absent, -1 and 0 are "none named") so that the
    strict-delete refusal here and the modify's slot check in topology_manager cannot drift apart.
    """
    return named_priority(data.get("priority"))


def _refuse_bool_or_float_dpid_and_priority(data, past):
    """
    400 when the body's `dpid` or `priority` is a JSON boolean or a JSON float.

    [Co-developed with claude code -- Adam]
    `true` was read as 1 and `80.0` as 80 (and `1.0` as switch 1), a float was cut by int(), and
    NaN or Infinity reached `int()` in the priority mapping or the response's own JSON rendering
    and answered 500. The kernel's check of `priority` refuses a boolean and a float, and these
    two fields are refused here the same way, ahead of everything else so nothing is looked up or
    written. A string, a negative number or null is not narrowed here, and an integer dpid the
    proxy does not know is still the topology's 404.

    The answer names the field and the type, never the value: a NaN or an Infinity cannot be put
    back into a JSON body. `past` is the past participle of the verb ("installed", "deleted",
    "modified"), for the sentence that says nothing happened.
    """
    for field in ("dpid", "priority"):
        value = data.get(field)
        if isinstance(value, (bool, float)):
            raise HTTPException(
                status_code=400,
                detail={"error": f"malformed {field}", "fields": [field],
                        "message": f"{field} is a {type(value).__name__}, which is not a JSON "
                                   f"integer; a boolean, or a number written with a fraction "
                                   f"or an exponent such as 80.0, is refused. No rule was "
                                   f"{past}"})


def _refuse_unhonourable_priority(data, match, verb):
    """
    Refuse a strict delete whose priority the destination table cannot honour.

    [Co-developed with claude code -- Adam]
    This is deliberately NOT applied
    to /stats/flowentry/add, and the difference is not squeamishness about breaking callers --
    it is that the priority means two different things on the two sides:

      * On an install it is a request about PRECEDENCE. The rule is programmed and does
        forward; what is lost is the layering. add_flow_entry answers that with
        `priority_honoured: false` and a note (disclosed, not refused, since
        2026-08-30), and this change leaves that exactly where it stands.

      * On delete_strict and modify it is IDENTITY -- it names WHICH entry the caller means.
        ipv4_lpm holds one entry per destination and has no priority column, so every priority
        names that same entry. Measured 2026-09-03: a modify at priority 777, a priority that
        had never existed on this switch, rewrote the entry that was there, and a delete at
        priority 999 removed it; both answered 200. A disclosure field cannot repair that,
        because it is read after the rule the caller never named is already gone.

    🔴 Since the 2026-10-16 decision this is the DELETE half only. A destination-only modify
    naming the priority its slot's entry was written with does name that entry (10 for the
    proxy's own route, an install's own priority), so modify_flow_entry no longer refuses
    before the topology: TopologyManager.modify_flow checks the slot under its lock and raises
    SlotPriorityNotHeld, answered by `_slot_priority_not_held` below. Every named priority on a
    strict delete stays refused here, before the topology and so ahead of the read-only (409)
    and route-binding (501) refusals: the 2026-10-16 change does not extend to deletes, and on
    P4 a strict delete at 10 would mean A-4d's restore, not the removal OVS performs.

    501, not 400. The request is well-formed OpenFlow -- nothing about it is the client's
    mistake, and answering 400 makes the same misattribution OpResult::notSent was added to
    stop (OpResult.hpp:78-98). What is true is that this data plane does not implement it, in
    exactly the sense the six group/meter endpoints already mean by it, so this reuses their
    shape: a 501 whose body names why, carrying `outcome: "unsupported_on_p4"`
    (src/ndt_core/routing_management/P4RoutingStrategy.cpp:11-23). A client that already
    handles those six needs no new code for this one.

    The kernel needs no change either: HttpRoutingStrategyBase::post turns any non-2xx into an
    OpResult::failure carrying the status and the body, HttpSession passes 400..599 through,
    and the flow path -- which answers "queued" before the southbound request is made -- books
    it as failed+1 with the reason in get_flow_dispatch_status's `recent_failures` instead of
    counting it in `succeeded`.

    🔴 `remedy` exists because of WHERE that reason is read, not because the message was unclear.
    HttpRoutingStrategyBase.cpp:62-79 puts the response body through `briefly(body, 200)` before
    it becomes OpResult::failure's message, and that string is the whole of what a caller can
    get back: it is `recent_failures[].message` in get_flow_dispatch_status and it is the
    kernel's log line. Measured 2026-09-11 (4312 POSTs, 2152 of 2152 deletes
    refused): this body is 838 bytes, the cut landed mid-word at "data plan", and so every
    reader of the failure record saw the diagnosis and not one of them saw what to do instead.
    `remedy` is placed so that what a caller acts on is inside the 200-byte window. Measured on
    FastAPI's serializer for priorities 1 to 65535: the window always keeps "match the full
    five-tuple; on OVS a non-strict delete removes every rule" ("OVS" starts at byte 152-156). It
    always cuts "it" and the parenthesis after it, and from a four-digit priority on it cuts
    "for" as well.
    p4_proxy/tests/test_flowentry_endpoints.py asserts that against FastAPI's own serializer
    rather than against a hand-counted string. [Co-developed with claude code -- Adam]

    🔴 The remedy used to read "omit priority, or match the full five-tuple". Only the second
    half is true on both planes. On OVS an omitted priority is not "whatever is there": the
    kernel sends a priority-0 strict modify, which edits nothing when the router's route sits at
    10, and a delete without one (-1) is non-strict and removes every rule matching the
    destination, the router's included. A remedy an application author follows has to hold
    wherever the application runs.

    Raises HTTPException(501) or returns None.
    """
    priority = _named_priority(data)
    if priority is None or needs_five_tuple(match):
        return
    # [Co-developed with claude code -- Adam] What a non-strict delete does here depends on the
    # destination: a /32 hands the slot back to the control plane's route (FIXED-ISSUES A-4d),
    # a prefix has no control-plane route to hand back to and is removed outright. The refusal
    # comes before the value checks, so `match` may carry anything; only a well-formed prefix
    # shorter than /32 (or text that is plainly meant as one) takes the prefix wording.
    prefix = _names_a_prefix(match)
    here = ("removes that prefix's entry; nothing is restored" if prefix
            else "restores the route")
    non_strict_here = (
        "here it removes that one prefix entry and restores nothing, since the control "
        "plane writes only /32 host routes and the prefix was never its own" if prefix
        else "here it hands the destination back to the control plane's route (FIXED-ISSUES "
             "A-4d)")
    raise HTTPException(
        status_code=501,
        detail=_priority_refusal_detail(
            priority,
            remedy="match the full five-tuple; on OVS a non-strict delete removes every "
                   f"rule for it (here: {here})",
            message=(
                f"this {verb} names priority {priority}, and on a P4/bmv2 data plane a match "
                "of this shape compiles to the ipv4_lpm table, which has no priority column: "
                "precedence there is the prefix length, and the table holds one entry per "
                "destination. The priority cannot select an entry, so honouring the request "
                f"would {verb} whichever entry that destination has, at whatever priority it "
                "was installed with, rather than the one named -- which is what this used to "
                "do while answering 200. A match naming more than a destination compiles to "
                "flow_5tuple, where priority is part of the entry's identity and is honoured, "
                "on OVS as here. The non-strict route (no priority) is not the same request on "
                f"the two planes: {non_strict_here}, on OVS it removes every rule matching the "
                "destination, the router's own included.")))


def _names_a_prefix(match):
    """
    Whether `match`'s destination is written as a prefix shorter than /32, for the wording of
    the strict-delete refusal. Never raises: the value has not been validated yet.

    [Co-developed with claude code -- Adam]
    """
    if not isinstance(match, dict):
        return False
    value = match.get("nw_dst") or match.get("ipv4_dst")
    if not isinstance(value, str) or "/" not in value:
        return False
    try:
        _addr, length = slot_priority.parse_destination(value)
    except ValueError:
        return True  # "10.0.1.0/33" and the like: not a /32 either, and nothing is restored
    return length < slot_priority.MAX_PREFIX_LEN


def _priority_refusal_detail(priority, remedy, message, **extra):
    """
    The body of a 501 for a priority ipv4_lpm cannot honour, for either verb.

    [Co-developed with claude code -- Adam]
    Key order is part of the contract: `requested_priority` (and, for a modify, `slot_priority`)
    ahead of `remedy`, and `remedy` ahead of the prose, so the fields a program branches on and
    the start of the instruction all land inside the 200 bytes the kernel keeps
    (HttpRoutingStrategyBase.cpp:62-79). The tests measure it on FastAPI's own serializer.
    """
    return {
        "error": "priority not honourable on this table",
        "outcome": "unsupported_on_p4",
        "requested_priority": priority,
        **extra,
        "remedy": remedy,
        "table": "ipv4_lpm",
        "message": message,
    }


def _slot_priority_not_held(err):
    """
    TopologyManager.modify_flow's SlotPriorityNotHeld, as the 501.

    [Co-developed with claude code -- Adam]
    `slot_priority` (decided 2026-10-16) is what the slot's entry was written with, or null when
    this proxy holds no record of it -- never written by it, or forgotten after a write it
    could not confirm (a refusal, an exception, a deadline that may have hidden a landed write)
    or after a pipeline push. Null is a real answer: it is why the priority names nothing.
    """
    held = err.held
    if held is not None:
        remedy = ("match the full five-tuple, or name slot_priority: the priority this "
                  "destination's entry was written at")
        why = (f"This destination's entry was last written at priority {held}, so a modify at "
               f"{err.requested} would edit an entry other than the one it names.")
    else:
        remedy = ("match the full five-tuple; this destination's entry has no recorded "
                  "priority (slot_priority null) until its route is written again")
        why = ("This proxy holds no record of the priority this destination's entry was written "
               "at -- it did not write it, or a write it could not confirm or a pipeline push "
               "has since made the record unsafe -- so the priority cannot be matched to it.")
    return HTTPException(
        status_code=501,
        detail=_priority_refusal_detail(
            err.requested, remedy=remedy, slot_priority=held,
            message=(
                f"this modify names priority {err.requested}, and on a P4/bmv2 data plane a "
                "destination-only match compiles to the ipv4_lpm table, which has no priority "
                "column and holds one entry per destination. A named priority can only name "
                "that entry if it is the priority the entry was last written with, and this "
                "proxy records that per destination: "
                f"{CONTROL_PLANE_ROUTE_PRIORITY} for its own route (the counterpart of the OVS "
                "router's priority-10 route), or the priority an install asked for. " + why +
                " A match naming more than a destination compiles to flow_5tuple, where "
                "priority is part of the entry's identity and is honoured, on OVS as here. "
                "Leaving the priority out is not the same request on the two planes: on OVS "
                "the kernel then sends a priority-0 strict modify, which edits nothing when the "
                "route is at 10.")))


def _priority_disclosure(match):
    """
    `table` and `priority_honoured` for a write that was not refused.

    [Co-developed with claude code -- Adam]
    The same two fields add_flow_entry already returns, derived by the same predicate the
    topology branches on so they cannot drift from where the rule actually went. Additive, so
    the kernel -- whose only check on this body is `status == "error"`,
    HttpRoutingStrategyBase.cpp:268-270 -- cannot see the difference.

    They describe the TABLE's capability, not this request: a priority-less delete against
    ipv4_lpm reports `priority_honoured: false` even though it asked for nothing, exactly as
    the add endpoint does. Making the field mean "your particular priority survived" would give
    the same word two readings across three endpoints.
    """
    table = "flow_5tuple" if needs_five_tuple(match) else "ipv4_lpm"
    return {"table": table, "priority_honoured": table == "flow_5tuple"}


def _unusable_response(err, dpid, failed_body):
    """
    A FlowRequestUnusable as its status, with the endpoint's own failure body leading.

    [Co-developed with claude code -- Adam] FIXED-ISSUES C-6. Shared by add and delete, whose
    failure bodies are {"status": "error", "message": ...}: a caller that reads those two keys
    reads the same words it always did, whatever the status line now says.
    """
    body = {**failed_body, "error": err.error, "dpid": dpid, "reason": str(err)}
    if err.status == 501:
        body["outcome"] = "unsupported_on_p4"
    return JSONResponse(status_code=err.status, content=body)


#: The body a refused delete answers with, word for word from when it was a 200 (C-6).
#: [Co-developed with claude code -- Adam]
DELETE_FAILED_BODY = {"status": "error", "message": "Failed to delete route"}

#: What a refused modify answers with, as `detail`: the string it carried as a 400 (C-6).
#: [Co-developed with claude code -- Adam]
MODIFY_FAILED_DETAIL = "Failed to modify flow entry in P4 switch"


#: The body a refused install answers with. Kept word for word from when it was a 200 (FIXED-ISSUES
#: C-6): only the status line changed. [Co-developed with claude code -- Adam]
ADD_FAILED_BODY = {"status": "error", "message": "Failed to add route"}


@router.post("/stats/flowentry/add")
@_counts_as_api_write
async def add_flow_entry(request: Request):
    """
    Parses OpenFlow match/actions and delegates to P4 Client

    [Co-developed with claude code -- Adam]
    The kernel sends `priority` on every install and `idle_timeout` when an app asks for one.

    `priority` is now READ, and this comment used to say it never was. It had no meaning while
    every rule went to ipv4_lpm -- an LPM table's tiebreak is the prefix length and nothing
    else -- but a match naming more than a destination now compiles to the ternary flow_5tuple
    table, where priority is both meaningful and mandatory. It is still ignored for the
    destination-only path, which is every rule the kernel itself writes, so this changes nothing
    for existing callers. [Co-developed with claude code -- Adam]

    `idle_timeout` is still read nowhere, and still deliberately: no producer in this system
    asks for ageing, and rejecting it would refuse nothing since nothing sends one.
    """
    data = await _flowentry_body(request)
    _refuse_bool_or_float_dpid_and_priority(data, "installed")  # [Co-developed with claude code -- Adam]
    dpid = data.get("dpid")
    match = data.get("match", {})
    actions = data.get("actions", [])

    # [Co-developed with claude code -- Adam]
    # 400 with the offending field names, rather than servicing a narrowed version of the rule
    # and answering 200. The kernel's HttpRoutingStrategyBase already treats a non-2xx as a
    # failure and logs it with the endpoint, so this reaches an operator instead of becoming a
    # rule that quietly covers more traffic than was asked for.
    try:
        success = await run_in_threadpool(topology.route_flow, dpid, match, actions,
                                          data.get("priority"))
    except UnsupportedMatchError as err:
        raise HTTPException(status_code=400,
                            detail={"error": "unsupported match", "fields": err.fields,
                                    "message": str(err)})
    except RouteWriteUnsupported as err:
        # [Co-developed with claude code -- Adam]
        raise _route_write_unsupported(err, dpid)
    except ControlPlaneReadOnly as err:
        # A read-only external control plane refuses the write (409). [Co-developed with claude code -- Adam]
        raise _read_only_conflict(err, dpid)
    except FlowRequestUnusable as err:
        # [Co-developed with claude code -- Adam] FIXED-ISSUES C-6: refused before any switch
        # was asked, so not the 502 below. Same two leading keys as the 502's body.
        return _unusable_response(err, dpid, ADD_FAILED_BODY)

    if not success:
        # [Co-developed with claude code -- Adam]
        # FIXED-ISSUES C-6. This was a 200 carrying {"status":"error"}, and a caller reading the
        # status line -- which is most of them -- read a refused write as an installed rule: from
        # the 897th install on, every one on a full bmv2 table (1024 entries, 128 of them the
        # fabric's own). Now a 502, the code POST /p4/table_entry gives "the switch refused the
        # write", and the body is unchanged, so the kernel's `status == "error"` check and every
        # log that quotes it still read the same words. bmv2 answers a full table with UNKNOWN and
        # no details, so this proxy cannot say "full" -- only that the switch did not take it.
        #
        # The kernel needs no change: HttpRoutingStrategyBase::post already turns any non-2xx
        # into OpResult::failure (and on P4 marks it confirmsNotProgrammed, as it did the 200
        # error body), so the dispatch log books it under dispatch_failed / rejected_by_switch
        # exactly as before; only its controller_status changes from 200 to 502.
        return JSONResponse(status_code=502, content=dict(ADD_FAILED_BODY))

    # [Co-developed with claude code -- Adam]
    # What is left of the priority-0 readback, and the only part of it that is fixable anywhere:
    # the value was never dropped by any layer. A destination-only match compiles to `ipv4_lpm`, a
    # P4 LPM table with no priority column at all -- precedence there is the prefix length -- so the
    # priority the caller sent is unrepresentable at the destination rather than lost in
    # transit. What was wrong was answering `success` and saying nothing: the answer was true
    # about the request and false about the consequence. Seventeen rules were posted at 902 and
    # 910-927 on 2026-08-30 and every one read back at priority 0, and no response said why.
    #
    # Disclosed, not refused (since 2026-08-30). A 200 -> 400 here is a breaking change for a
    # caller that does not read status codes, and this project has one. Additive fields cost
    # that caller nothing: the kernel's
    # only check on this body is `status == "error"`
    # (src/ndt_core/routing_management/HttpRoutingStrategyBase.cpp:268-270).
    #
    # Derived from the match by the same predicate route_flow branches on, so it cannot drift
    # from where the rule actually went -- the property a capability answer needs, at
    # the one place a caller is already looking.
    table = "flow_5tuple" if needs_five_tuple(match) else "ipv4_lpm"
    body = {"status": "success", "table": table, "priority_honoured": table == "flow_5tuple"}
    if data.get("priority") is not None and table == "ipv4_lpm":
        # Only when a priority was actually asked for. Every rule the kernel writes itself is
        # destination-only and sends none; a note on all of those is a note nobody still reads
        # by the time one matters.
        body["priority_note"] = (
            "ipv4_lpm has no priority column, so this rule's precedence is its prefix length "
            "and the requested priority was not programmed. A match naming more than a "
            "destination compiles to flow_5tuple, where priority is honoured.")
    return body

@router.post("/stats/flowentry/delete")
@router.post("/stats/flowentry/delete_strict")
@_counts_as_api_write
async def delete_flow_entry(request: Request):
    """
    Both delete routes, because ofctl_rest serves both and the kernel uses both.

    [Co-developed with claude code -- Adam]
    FlowRoutingManager::deleteAnEntry defaults priority to -1, which HttpRoutingStrategyBase
    turns into the non-strict POST /stats/flowentry/delete -- the route every priority-less
    delete takes, and the IntentTranslator's only delete call. This proxy served only
    /delete_strict, so the kernel's most natural delete answered 404 in P4 mode (live
    2026-08-16). One handler serves both routes: ipv4_lpm keys on the destination alone and
    holds one entry per destination, so "this exact rule" and "every rule matching this
    destination" name the same rule here -- the reason delete_strict already ignores
    priority. The OpenFlow wildcard half of non-strict (an empty match clears the table) is
    deliberately not honoured: a match without nw_dst is refused, because an accidental
    table wipe is the worse failure.

    [Co-developed with claude code -- Adam] A prefix destination (accepted since 2026-10-23)
    deletes that one prefix entry. On OVS a non-strict delete of 10.0.1.0/24 also removes the
    more specific rules inside it; here the /32 host routes inside it are separate entries and
    stay -- the same "one entry per destination" reading, with the prefix as the destination.
    """
    data = await _flowentry_body(request)
    _refuse_bool_or_float_dpid_and_priority(data, "deleted")  # [Co-developed with claude code -- Adam]
    dpid = data.get("dpid")
    match = data.get("match", {})

    # [Co-developed with claude code -- Adam] Before the topology call, not after: a refusal
    # that answers 501 once the entry is already gone is the same defect wearing a status code.
    _refuse_unhonourable_priority(data, match, "delete")

    try:
        success = await run_in_threadpool(topology.unroute_flow, dpid, match,
                                          data.get("priority"))
    except UnsupportedMatchError as err:
        raise HTTPException(status_code=400,
                            detail={"error": "unsupported match", "fields": err.fields,
                                    "message": str(err)})
    except RouteWriteUnsupported as err:
        # [Co-developed with claude code -- Adam]
        raise _route_write_unsupported(err, dpid)
    except ControlPlaneReadOnly as err:
        # A read-only external control plane refuses the write (409). [Co-developed with claude code -- Adam]
        raise _read_only_conflict(err, dpid)
    except FlowRequestUnusable as err:
        # [Co-developed with claude code -- Adam] FIXED-ISSUES C-6, as on add.
        return _unusable_response(err, dpid, DELETE_FAILED_BODY)
    if success:
        return {"status": "success", **_priority_disclosure(match)}
    # [Co-developed with claude code -- Adam]
    # FIXED-ISSUES C-6, the delete half. This was a 200
    # carrying {"status":"error"}: a delete the switch refused -- a 5-tuple entry not there at that
    # priority, a refused restore that left the caller's rule in place -- read as done to anyone
    # reading the status line. 502 as on add, body unchanged; the kernel already books any
    # non-2xx as a failure (HttpRoutingStrategyBase::post).
    return JSONResponse(status_code=502, content=dict(DELETE_FAILED_BODY))

@router.post("/stats/flowentry/modify")
@_counts_as_api_write
async def modify_flow_entry(request: Request):
    data = await _flowentry_body(request)
    _refuse_bool_or_float_dpid_and_priority(data, "modified")  # [Co-developed with claude code -- Adam]
    dpid = data.get("dpid")
    match = data.get("match", {})
    actions = data.get("actions", [])

    # [Co-developed with claude code -- Adam] No refusal here any more (decided 2026-10-16): a
    # named priority is honoured when it is the one the destination's slot holds, which only
    # the topology knows, and the check has to be atomic with the write. modify_flow raises
    # SlotPriorityNotHeld under the slot's lock and before the switch is touched.

    # [Co-developed with claude code -- Adam]
    # The two branches after the raise were unreachable. More importantly the raise itself
    # fired on every *successful* modify, because modify_ipv4_route had no `return True` on
    # its success path and the None propagated to here as falsy.
    try:
        success = await run_in_threadpool(topology.modify_flow, dpid, match, actions,
                                          data.get("priority"))
    except UnsupportedMatchError as err:
        raise HTTPException(status_code=400,
                            detail={"error": "unsupported match", "fields": err.fields,
                                    "message": str(err)})
    except SlotPriorityNotHeld as err:
        # [Co-developed with claude code -- Adam] Adam, 2026-10-16.
        raise _slot_priority_not_held(err)
    except RouteWriteUnsupported as err:
        # [Co-developed with claude code -- Adam]
        raise _route_write_unsupported(err, dpid)
    except ControlPlaneReadOnly as err:
        # A read-only external control plane refuses the write (409). [Co-developed with claude code -- Adam]
        raise _read_only_conflict(err, dpid)
    except FlowRequestUnusable as err:
        # [Co-developed with claude code -- Adam] FIXED-ISSUES C-6: this endpoint's refusals are
        # HTTPExceptions, so the same fields go in `detail`.
        detail = {"error": err.error, "dpid": dpid, "message": str(err)}
        if err.status == 501:
            detail["outcome"] = "unsupported_on_p4"
        raise HTTPException(status_code=err.status, detail=detail)
    if not success:
        # [Co-developed with claude code -- Adam]
        # FIXED-ISSUES C-6, the modify half. A modify the switch refused was a 400 -- the
        # client's-mistake code for something the client did not do wrong (an entry that is not
        # there, a write bmv2 turned down). 502 as on add and delete, `detail` unchanged; 400 is
        # left to the request's own faults above (a bad match, a value that cannot be encoded).
        raise HTTPException(status_code=502, detail=MODIFY_FAILED_DETAIL)
    return {"status": "success", **_priority_disclosure(match)}

@router.post("/p4/readopt/{dpid}")
def readopt(dpid: int):
    """
    Rebuild the proxy's relationship with one restarted bmv2 switch (Phase 7 powerOn).

    [Co-developed with claude code -- Adam]
    P4PowerStrategy calls this after ndtwin-p4-power has relaunched the process and seen its
    gRPC port open. The open port is where the helper's knowledge ends and this endpoint's
    work begins: mastership, pipeline, clone session and routes are all gone with the old
    process. A bmv2 that has been pushed no pipeline answers the liveness probe with
    FAILED_PRECONDITION, so liveness reads `probe_ok` false, the same value as a dead process;
    the probe cannot see empty tables, a missing clone session or a lost stream (the kernel
    never reads `stream_alive`), which is why this endpoint is still needed (see
    readopt_switch's docstring for the measurement).

    Deliberately `def`, not `async def`: the sequence sleeps for the mastership settle and
    then blocks on gRPC round trips, so FastAPI must run it on the threadpool. As an async
    handler it would stall the event loop -- and with it every other endpoint, including the
    /p4/switch_state poll the kernel reads once a second -- for the whole readopt.

    502 for a readopt that failed at a named step, 404 for a dpid startup never knew;
    both carry the step detail so the kernel's log says what actually broke.
    """
    if topology is None:
        raise HTTPException(status_code=503, detail="proxy has no topology yet")
    if readopt_client_factory is None or readopt_runner is None:
        raise HTTPException(status_code=503,
                            detail="readopt is not wired: main.py did not inject a client "
                                   "factory, so this endpoint cannot build connections")

    # [Co-developed with claude code -- Adam]
    # Through main.py's wrapper, not straight at the TopologyManager: under a foreign pipeline
    # the switch gets no clone session and the package's own entries go back on afterwards, and
    # both of those are decisions only the side that holds the package can make. The wrapper
    # returns the same result dict, so the three status codes below are unchanged.
    result = readopt_runner(topology, dpid, readopt_client_factory, readopt_sample_callback)
    if result["status"] == "unknown-switch":
        raise HTTPException(status_code=404, detail=result)
    if result["status"] != "success":
        raise HTTPException(status_code=502, detail=result)
    return result


# Developed in collaboration with Gemini 3.1 Pro.

@router.get("/p4/switch_state")
async def switch_state():
    """
    Per-switch liveness evidence, for the kernel's pingWorker.

    [Co-developed with claude code -- Adam]
    Not a Ryu shape, because Ryu has no equivalent: OVS liveness is answered by `ovs-vsctl list-br`
    on the same host, and there is nothing to impersonate. This is the one endpoint the kernel talks
    to that is openly P4-specific, so it is namespaced under /p4/ rather than pretending otherwise.

    Reports facts, not a verdict. The kernel applies the Up/Down/Unknown policy, so that the
    distinction between "I asked the switch and it did not answer" and "I could not ask" survives
    the trip -- conflating those is what made a single failed `ovs-vsctl` call mark an entire fabric
    dead on the OVS side.

    503 when the proxy has no topology at all, which is a different thing from every switch being
    down and must not be answerable with an empty switch map.

    [Co-developed with claude code -- Adam]
    Two additive fields carry the app package's disclosure:

      * top-level `control_plane` -- {mode, package, skipped}. `skipped` is null before startup
        has run and a list afterwards, so "nothing was skipped" cannot be confused with "nobody
        has started yet".
      * per switch, `entries_recorded` -- how many table entries the package declares for it.
        Phase 1 applies NONE of them, so this number is the difference between "the package's
        rules are not on the switch because we have not built that yet" and "the package had no
        rules". It is 0 on the baseline fabric, which has no package.

    Both are emitted on the baseline fabric too, where they read `mode: ndtwin, package: null,
    skipped: []` and `entries_recorded: 0`. That IS a change to the baseline response, and it is
    deliberate: a disclosure field that only appears when there is something to disclose is
    indistinguishable, to a reader, from a proxy too old to disclose anything -- which is the
    same "reports zero rather than reports an error" shape the fields exist to close.

    Additive in the sense the kernel cares about: it looks up "switches" by name and then named
    keys inside each entry (DeviceConfigurationAndPowerManager::p4LivenessFor), so an unknown
    top-level key and an unknown per-switch key are both inert to that parse.

    Per switch, `flow_stats.unrendered_entries` counts the non-default rows the last
    `GET /stats/flow` render of that switch left out because it could not describe them: on every
    pipeline a ternary mask or range Ryu cannot spell, and a row keyed on the destination MAC
    together with a field that is listed; on a foreign pipeline also an unknown action or a row
    with no usable match, and on a package's pipeline every row of a table other than the bound
    route table. It is null until that switch's first /stats/flow render, on
    every pipeline, and a readopt resets it to null.
    """
    if topology is None:
        raise HTTPException(status_code=503, detail="proxy has no topology yet")
    state = topology.switch_liveness()
    if control_plane_report is not None:
        state["control_plane"] = control_plane_report()
    if entries_recorded_report is not None:
        recorded = entries_recorded_report()
        for dpid, entry in state.get("switches", {}).items():
            entry["entries_recorded"] = recorded.get(str(dpid), 0)
    # [Co-developed with claude code -- Adam]
    # Two more per-switch keys. In a loop of their own rather than folded into the
    # one above, because that loop is `tests/shell/mutate_app_package.sh` M20's anchor and a gate
    # cell that stops resolving is a cell that reports SURVIVOR for everything.
    #
    #   pipeline       which program this switch is running, and a stable identifier for it. The
    #                  sha is of the p4info, never of the bmv2 JSON: that file carries the
    #                  absolute path of its source, so the same program compiled twice in two
    #                  directories has two hashes.
    #   table_entries  recorded / applied / failed / api_writes / journaled / journal.
    #                  `journaled` is true when every API write of this boot is in a journal the
    #                  next startup or readopt replays (`TableJournals.journaled`); `journal`
    #                  says what was recorded and, under `replay`, what the last replay put back
    #                  and why anything did not come back.
    if pipelines_report is not None:
        pipelines = pipelines_report()
        for dpid, entry in state.get("switches", {}).items():
            entry["pipeline"] = pipelines.get(str(dpid))
    if table_entries_report is not None:
        written = table_entries_report()
        for dpid, entry in state.get("switches", {}).items():
            entry["table_entries"] = written.get(
                str(dpid), {"recorded": 0, "applied": 0, "failed": 0, "api_writes": 0,
                            # Through the journals like every other `journaled`, so the one
                            # constant that flips it flips this too.
                            "journaled": (table_journals.journaled(dpid)
                                          if table_journals is not None else False),
                            "journal": (table_journals.report(dpid) if table_journals is not None
                                        else {"enabled": False, "recorded": 0, "not_found": 0,
                                              "failures": 0, "record_complete": False,
                                              "replay": None})})
    # [Co-developed with claude code -- Adam]
    # Three more keys, in loops of their own for the reason the pair above is:
    # each loop is a mutation gate's anchor, and an anchor that stops resolving turns that gate
    # into SURVIVOR for everything it covers.
    #
    #   telemetry    per switch -- where its samples come from, whether a clone session went in,
    #                whether the emitter knows it, and the metadata ids its own p4info gave.
    #                `pipeline.skipped` still lists the two cooperative steps that were skipped
    #                (that list is frozen, and they really were skipped); this says
    #                WHY, which is the difference between a decision and a fault.
    #   pre_entries  per switch -- the multicast groups and clone sessions the package declared
    #                and what became of them. Separate from `table_entries` because they are
    #                target objects rather than program ones, and are programmed on switches
    #                whose table entries are deliberately not.
    #   control_plane.telemetry  fabric-wide -- the knob, the package's declaration, and a
    #                summary of the link emitter (including whether its pid is still alive).
    if telemetry_report is not None:
        per_switch = telemetry_report()
        for dpid, entry in state.get("switches", {}).items():
            entry["telemetry"] = per_switch.get(str(dpid))
    if pre_entries_report is not None:
        pre = pre_entries_report()
        for dpid, entry in state.get("switches", {}).items():
            entry["pre_entries"] = pre.get(
                str(dpid), {"multicast": {"recorded": 0, "applied": 0, "failed": 0},
                            "clone": {"recorded": 0, "applied": 0, "failed": 0}})
    if control_plane_telemetry is not None and "control_plane" in state:
        state["control_plane"]["telemetry"] = control_plane_telemetry()
    # [Co-developed with claude code -- Adam]
    # Two more per-switch keys, in loops of their own for the reason every
    # loop above is one: each is a gate's anchor.
    #
    #   capabilities  what this switch may be asked to do -- ipv4_route (whose route table:
    #                 ndtwin / package / unbound), five_tuple, reroute, link_discovery and
    #                 binding_source. The kernel copies this object verbatim onto
    #                 get_graph_data's node (p4caps::attachToNode), so its keys are an
    #                 outward-visible contract.
    #   flow_stats    `unrendered_entries`: how many non-default rows the last /stats/flow
    #                 render of this switch left out because it could not describe them -- on
    #                 every pipeline a ternary mask or range Ryu cannot spell, or a MAC key beside
    #                 a listed one; on a foreign pipeline also an unknown action or a row with no
    #                 usable match, and on a package's pipeline every row of a table other than
    #                 the bound route table. null
    #                 until that switch's first /stats/flow render, on
    #                 every pipeline; a readopt resets it.
    if capabilities_report is not None:
        caps = capabilities_report()
        for dpid, entry in state.get("switches", {}).items():
            entry["capabilities"] = caps.get(str(dpid))
    if flow_stats_report is not None:
        rendered = flow_stats_report()
        for dpid, entry in state.get("switches", {}).items():
            entry["flow_stats"] = rendered.get(str(dpid), {"unrendered_entries": None})
    # [Co-developed with claude code -- Adam] Top level, because a
    # seed runs once for the whole fabric. `link_discovery` says the fabric's links are
    # DECLARED; this says whether the declaration actually reached the graph.
    if declared_links_report is not None:
        state["declared_links"] = declared_links_report()
    # [Co-developed with claude code -- Adam] `reroute` says
    # whether a cut link is routed around on this fabric and, when not, why -- `capabilities`
    # carries the boolean per switch and keeps its five keys (the GUI contract); `heartbeat` is
    # what the root helper's heartbeat is doing here, its side effects included (null on a
    # fabric that runs none).
    if reroute_report is not None:
        state["reroute"] = reroute_report()
    if heartbeat_report is not None:
        state["heartbeat"] = heartbeat_report()
    return state


#: Attached to every accepted `POST /p4/multicast_group`: nothing records a PRE entry, so a
#: group is lost when the proxy restarts, and the consequence is stated in the response itself
#: rather than only in a document. `POST /p4/table_entry` carried it too until table entries
#: were journaled; a table-entry response whose write is not journaled now carries one of the
#: two sentences below instead.
#: [Co-developed with claude code -- Adam]
TABLE_ENTRY_NOT_JOURNALED = ("not journaled: this entry is lost when the proxy restarts "
                             "(Adam 2026-09-18, option a)")


#: [Co-developed with claude code -- Adam] What a table-entry response says when its write is NOT
#: journaled. Split from `TABLE_ENTRY_NOT_JOURNALED` above, which POST /p4/multicast_group keeps
#: verbatim: a multicast group is recorded nowhere; a table entry is recorded and replayed, and
#: the two sentences below are the two ways a write can still not be. Each says what happens to
#: all three ops, because "lost" is true only of an insert: a write the journal missed makes a
#: modify revert and a deleted entry come back.
TABLE_ENTRY_JOURNAL_WRITE_FAILED = (
    "the switch took this write but the journal did not record it: a later restart or readopt "
    "puts this entry back as the journal last knew it -- an insert does not come back, a "
    "modified entry reverts, a deleted entry returns -- and the replay will not flag it; this "
    "switch's journal is incomplete until the proxy restarts")
TABLE_ENTRY_JOURNAL_OFF = (
    "not journaled: this proxy's table-entry journal is off, so after a restart or readopt "
    "nothing puts this write back -- an inserted entry is gone, and a package entry that was "
    "modified or deleted is back as the package declares it")


#: How long a POST waits for the switch's lock before it answers 503 `switch busy`. One write holds
#: the lock for at most one gRPC round trip, so waiting longer than a round trip's own deadline is
#: waiting for a switch that is not answering -- and every waiter holds a threadpool thread that
#: the other endpoints share.
TABLE_ENTRY_LOCK_TIMEOUT_S = RPC_TIMEOUT_S


def _is_not_found(err):
    """Whether a switch refusal's per-update reason is NOT_FOUND (`p4rt_error`)."""
    p4rt = _p4rt_error(err)
    return p4rt is not None and p4rt.get("code") == "NOT_FOUND"


def _table_entry_journal_view(dpid, recorded):
    """
    What a 200 says about the journal: `(journaled, journal, note)`.

    `journaled` is `rule_journal.journaled_claim(recorded)` -- recorded AND something replays it.
    `journal` is the part that is true whatever `journaled` says: was THIS write recorded, is the
    journal on, and when a recorded entry comes back (`rule_journal.REPLAYED_WHEN`). `note`
    appears exactly when `journaled` is false, and says which of the two reasons it is.
    """
    journaled = rule_journal.journaled_claim(recorded)
    enabled = table_journals is not None and table_journals.enabled
    journal = {"recorded": bool(recorded), "enabled": enabled,
               "replay": rule_journal.REPLAYED_WHEN}
    if journaled:
        return journaled, journal, None
    if not enabled:
        # Off, or none injected at all (a degraded mode): either way nothing records the write.
        return journaled, journal, TABLE_ENTRY_JOURNAL_OFF
    return journaled, journal, TABLE_ENTRY_JOURNAL_WRITE_FAILED


@router.post("/p4/table_entry")
@_counts_as_api_write
async def table_entry(request: Request):
    """
    Write one table entry, in the shape tutorials' `sX-runtime.json` already uses.

    [Co-developed with claude code -- Adam]
    The existing `/stats/flowentry/*` endpoints speak OpenFlow and compile a match down to one of
    NDTwin's own two tables. This one speaks P4: it names a table, an action and their parameters
    out of the pipeline the switch is actually running, which is the only way to program a
    package that brought its own program. It does not write NDTwin's own tables: on a switch
    running NDTwin's pipeline every table answers 409, and on a package pipeline so does the
    `roles.ipv4_route` table when its owner is ndtwin (see the 409 row below).

    An entry for a package pipeline that has a table `PkgIngress.acl` (the names are the
    package's own, not NDTwin's):

        {"dpid": 2, "op": "insert",
         "table": "PkgIngress.acl",
         "match": {"hdr.ip4.src": ["10.0.1.1", 32]},
         "action_name": "PkgIngress.permit",
         "action_params": {"port": 1},
         "default_action": false, "priority": null}

    A match value is read by the p4info's declared type for that field, never by its shape:
    EXACT a plain value (or a one-element list); LPM `[value, prefix_len]`; TERNARY
    `[value, mask]`; RANGE `[low, high]`; OPTIONAL a plain value. A TERNARY, RANGE, OPTIONAL or
    LPM field that is left out means "any value" -- there is no second spelling of that (a zero
    mask, the whole range, an lpm /0 are 400, "omit the field"). A table with a TERNARY, RANGE or
    OPTIONAL field has a priority and every insert, modify and delete names it, 1..2147483647;
    it is part of the entry's identity, so a modify or delete at another priority is the switch's
    NOT_FOUND (502, `p4rt_error.code`), not a change to some other entry.

    [Co-developed with claude code -- Adam]
    `idle_timeout_ns` is optional: the entry's idle timeout in nanoseconds (0, or left out: none),
    on a table the program declares with `support_timeout = true`, as an integer or a "0x..."
    string (the form GET gives it from 2^53 on). Send it on a modify as well
    as on an insert, because bmv2 clears the timeout of an entry modified without one (bmv2
    1.15.5, 2026-10-30); GET /p4/table_entry returns it for that reason. A non-zero one on a table
    without timeout support, or on a default entry, is a 400.

    🔴 JOURNALED: RECORDED, AND REPLAYED AFTER A RESTART -- ON A FABRIC THE PROXY CAN RECOGNISE.
    Every accepted write is appended to this switch's table-entry journal
    (`.run/table_entry_journal/s<dpid>.jsonl`) after the switch took it and before this answer.
    A proxy restart and a readopt push the pipeline, the push empties the tables, and the
    journal's net entries go back on afterwards (`switch_state.table_entries.journal.replay`
    says which did and which did not, and why). `journaled: true` says this write is in that
    journal; `journal: {recorded, enabled, replay}` says the same in parts. The conditions:

      * the switch must still be the one the journal was written on: every push carries a
        fabric generation in its pipeline cookie, and a startup that cannot read it back from
        a switch (a bmv2 started since, a switch that does not answer at that moment) sets that
        switch's journal aside and puts nothing back on it -- even if it is the same bmv2 and
        answers a moment later;
      * an entry written against another p4info is not put back, and neither is a write the
        journal holds as a modify or delete aimed at an entry that was on the switch before
        the journal saw it (one of the package's own entries, an entry whose insert was never
        recorded, or one the replay restored by an insert, which stays a modify in the
        journal): the first start or readopt after any change to that switch's entries file
        drops it as stale;
      * a write that was never answered -- the connection dropped, the proxy died before this
        answer -- is not promised anything: it may be on the switch and not in the journal. A
        confirmed write is in the journal unless the 200 says otherwise (below). A delete the
        switch answered NOT_FOUND is recorded too (a delete whose answer was lost may have
        landed, and a retry meets NOT_FOUND): it leaves the entry's state before it unknown, so
        if nothing later in the journal puts the entry back the replay deletes it again, and if
        something does, the replay's insert falls back to a modify when the package already
        put one there (unless the package's entries file has changed since). A modify has no
        such record: one whose answer was lost is undefined after a restart. Separately, a
        replayed modify that finds nothing there is sent as an insert, unless the entry is a
        default entry or the package's entries file has changed since (the modify is then stale
        first).

    A write the journal could not take (disk full) is still a 200: the write IS on the switch,
    and an error would invite a retry that the switch answers with ALREADY_EXISTS. It says
    `journaled: false`, `journal.recorded: false`, carries a note, and counts a failure in
    switch_state, whose `journaled` is false for this switch until the proxy restarts.
    `table_entries.api_writes` counts them either way. With the journal off
    (NDTWIN_TABLE_JOURNAL=off) nothing is recorded, every 200 says so, and that boot's own start
    sets every switch's journal aside (step 0): an off boot cannot vouch for what it leaves
    behind.
    An app that re-sends its own entries
    after a restart reads the replay report first (boot_identity.py): an insert of an entry the
    replay already put back is the switch's 502, not a no-op.

    Status codes, and what each one means happened to the switch:

        200  the switch accepted the write.
        400  the request cannot be represented in this pipeline -- a value wider than its field,
             an lpm prefix out of range, a ternary value with a bit outside its mask, a range
             with low above high, a don't-care written as a zero mask / the whole range / an lpm
             /0 (say it by leaving the field out), an EXACT field left out, an lpm value with
             host bits, a missing or zero priority on a table that has a priority column, a
             non-zero one on a table that has none or on a default entry, a default action
             carrying a match, an unknown `op`, a non-zero `idle_timeout_ns` on a table without
             `support_timeout` or on a default entry. NOTHING was written.
        404  an unknown dpid, or a table / field / action / parameter this switch's p4info does
             not describe. NOTHING was written.
        409  this fabric's package declares an external control plane, so the proxy reads only
             (`error: "external control plane"`); or the table belongs to NDTwin --
             every table of NDTwin's own pipeline, and the package's `roles.ipv4_route` table
             when its owner is ndtwin (`error: "owned by NDTwin"`, `outcome: "owned_by_ndtwin"`).
             The owner is checked before the entry is built, so on such a table this 409 comes
             before any 400 above. NOTHING was written.
        501  a field of the table has a match type the P4Runtime enum names and no writer can
             build (UNSPECIFIED). TERNARY, RANGE and OPTIONAL are built. NOTHING was written.
        502  the switch itself refused it; the body carries the gRPC status name, and
             `p4rt_error` -- `{"code", "message"}` -- the per-update reason the switch gave
             (NOT_FOUND for a modify or delete at a priority that does not exist, say), because
             the top-level status of a failed Write is UNKNOWN whatever went wrong. 🔴 THIS ONE
             DID REACH THE SWITCH -- it is the switch's answer, so the WriteRequest necessarily
             went out. What it did not do is take effect; whether a partially-applied batch is
             possible is P4Runtime's business and not something this body can claim either way.
        503  `switch busy`: another write to the same switch held its lock for longer than one
             gRPC deadline (`TABLE_ENTRY_LOCK_TIMEOUT_S`): the switch is busy or not answering.
             `replay pending`: the switch is being re-adopted (POST /p4/readopt), answered at
             once. Either way NOTHING was written and the request was NOT validated -- it never
             reached the writer, so the 503 comes before every refusal the writer makes (the
             entry's 400s, the 404 for a name, the 409s), though after the body's own checks (a
             malformed dpid is 400, an unknown one 404), and sending it again may meet any other
             answer.

    The body of a 200 also carries `priority`, the number that went on the wire.

    The 400 / 404 / 409 / 501 / 503 rows are the ones reached BEFORE `stub.Write`, and
    tests/test_table_entry_route.py asserts `stub.requests == []` for each of them --
    "nothing was written" is a claim about the wire, so it is checked on the wire. The 502 row
    is deliberately excluded from that assertion, there and here.

    `def`-shaped work inside an `async def`: the body has to be awaited, and the write blocks on
    a gRPC round trip, so the blocking half goes to the threadpool by hand -- the same treatment
    and the same reason as the three flowentry endpoints above.
    """
    data = await _flowentry_body(request)
    if topology is None:
        raise HTTPException(status_code=503, detail="proxy has no topology yet")

    raw_dpid = data.get("dpid")
    if isinstance(raw_dpid, bool) or not isinstance(raw_dpid, int):
        raise HTTPException(
            status_code=400,
            detail={"error": "malformed body",
                    "message": f"'dpid' must be an integer, got {raw_dpid!r}"})
    client = topology.switches.get(raw_dpid)
    if client is None:
        # 404, the same answer an unknown table gets: from the caller's side both are "the thing
        # you named is not here". A 503 would say "try again", and a dpid the proxy never
        # connected to will not appear by being retried.
        raise HTTPException(
            status_code=404,
            detail={"error": "unknown switch",
                    "message": f"switch {raw_dpid} is not connected to the proxy",
                    "dpid": raw_dpid})

    # Normalised here, once, the way the writer does (p4_client.write_table_entry): the journal
    # decides on the op's spelling (a DELETE answered NOT_FOUND is recorded), and "DELETE" is a
    # delete to the writer.
    op = str(data.get("op", "insert") or "insert").strip().lower()
    spec = {key: data.get(key) for key in
            ("table", "match", "action_name", "action_params", "default_action", "priority",
             "idle_timeout_ns")
            if key in data}

    recorded = False
    try:
        if table_journals is None:
            written = await run_in_threadpool(
                functools.partial(client.write_table_entry, spec, op, writer=WRITER_API))
        else:
            # The lookup is a callable so the client is fetched INSIDE the journal's lock: a
            # readopt that swaps the client while this request waits must not leave it writing
            # through the one that was replaced.
            written, recorded = await run_in_threadpool(
                table_journals.write_and_journal,
                lambda: topology.switches.get(raw_dpid), raw_dpid, spec, op, _is_not_found,
                TABLE_ENTRY_LOCK_TIMEOUT_S)
    except ReplayPending as err:
        # [Co-developed with claude code -- Adam] The switch is being re-adopted.
        raise HTTPException(
            status_code=503,
            detail={"error": "replay pending", "dpid": raw_dpid,
                    "message": f"{err}; nothing was written. Send it again once the readopt "
                               f"has answered"})
    except SwitchBusy as err:
        raise HTTPException(
            status_code=503,
            detail={"error": "switch busy", "dpid": raw_dpid,
                    "message": f"{err}; nothing was written, try again"})
    except SwitchGone:
        raise HTTPException(
            status_code=404,
            detail={"error": "unknown switch",
                    "message": f"switch {raw_dpid} is not connected to the proxy",
                    "dpid": raw_dpid})
    except ControlPlaneReadOnly as err:
        raise HTTPException(
            status_code=409,
            detail={"error": "external control plane", "dpid": raw_dpid,
                    "message": str(err)})
    except TableOwnedByNDTwin as err:
        # [Co-developed with claude code -- Adam] `remedy` before `message`: the body of a long
        # answer gets cut, and the part that says what to do instead has to survive the cut.
        # The remedy depends on whose pipeline it is, so it comes from the exception.
        raise HTTPException(
            status_code=409,
            detail={"error": "owned by NDTwin", "outcome": "owned_by_ndtwin",
                    "remedy": err.remedy,
                    "dpid": raw_dpid, "message": str(err)})
    except TableEntryUnsupported as err:
        raise HTTPException(
            status_code=501,
            detail={"error": "match type not supported", "outcome": "unsupported_on_p4",
                    "remedy": "this table has a match field of a type the P4Runtime enum "
                              "names and no writer can build (UNSPECIFIED); nothing in this "
                              "proxy can write that table",
                    "dpid": raw_dpid, "message": str(err)})
    except TableEntryInvalid as err:
        raise HTTPException(
            status_code=400,
            detail={"error": "invalid table entry", "dpid": raw_dpid, "message": str(err)})
    except KeyError as err:
        # KeyError stringifies with its own quotes (`"table 'x' not found"`), so the argument is
        # unwrapped -- a message a caller reads should not be double-quoted.
        raise HTTPException(
            status_code=404,
            detail={"error": "not in this pipeline", "dpid": raw_dpid,
                    "message": err.args[0] if err.args else str(err)})
    except Exception as err:  # noqa: BLE001 -- gRPC, or anything else the switch did
        reason = _grpc_status_name(err)
        if reason is None:
            raise
        detail = {"error": "the switch refused the write", "dpid": raw_dpid,
                  "grpc_status": reason,
                  "message": f"switch {raw_dpid} refused this entry: {reason}"}
        # E1: the per-update error, which is the switch's actual answer. `grpc_status` stays,
        # for every caller that already reads it.
        p4rt = _p4rt_error(err)
        if p4rt is not None:
            detail["p4rt_error"] = p4rt
            detail["message"] += f" ({p4rt['code']}: {p4rt['message']})"
        raise HTTPException(status_code=502, detail=detail)

    if note_api_table_entry_write is not None:
        note_api_table_entry_write(raw_dpid)
    journaled, journal, note = _table_entry_journal_view(raw_dpid, recorded)
    body = {"status": "success", "dpid": raw_dpid, "op": written["op"],
            "table": written["table"], "match_types": written["match_types"],
            "priority": written["priority"],
            "priority_honoured": written["priority_honoured"],
            "journaled": journaled, "journal": journal}
    if note is not None:
        body["note"] = note
    return body


# --- reading a table's entries back, in the shape POST /p4/table_entry takes ------------------


#: Where GET /p4/table_entry's gRPC reads run: threads of its own, not the threadpool FastAPI
#: shares between every `def` endpoint and every `run_in_threadpool`. With forty GETs to one
#: stopped switch on that shared pool, POST writes and /stats/flow on healthy switches waited
#: behind them for up to about 5 s (max 4.9–5.0 s, median about 0.01 s; bmv2 1.15.5,
#: 2026-10-30), against at most 0.03 s with no switch stopped.
#:
#: One small pool per switch, so a switch that stops answering holds its own threads and no one
#: else's, however many switches stop at once. Its threads are made as they are first needed,
#: so a switch read one table at a time has one. [Co-developed with claude code -- Adam]
#:
#: The threads are not daemon threads: a proxy shutting down waits for a read that is still
#: running, which is up to two read deadlines (2 * RPC_TIMEOUT_S) for a switch that is slow or
#: does not answer.
TABLE_READS_PER_SWITCH = 4
#: How long a GET waits for one of its switch's read slots before answering 503 `switch busy`.
#: A switch takes TABLE_READS_PER_SWITCH reads at a time and other GETs may be waiting ahead of
#: this one, so a busy but healthy switch can give that answer too. This wait and two reads of
#: up to RPC_TIMEOUT_S each come to 13 s (TABLE_READ_WORST_S), which leaves 2 s of a 15 s
#: deadline for converting the entries and sending them. How long that takes on a large table
#: has not been measured.
TABLE_READ_WAIT_S = 3.0
#: The longest a GET /p4/table_entry waits on its switch: the slot wait and two read deadlines.
#: The time to convert and send the entries, and the event loop's own scheduling, come on top.
TABLE_READ_WORST_S = TABLE_READ_WAIT_S + 2 * RPC_TIMEOUT_S

_table_read_pools = {}
_table_read_slots = {}


def _table_read_executor(dpid):
    """The threads this switch's table reads run on, made on first use.
    [Co-developed with claude code -- Adam]"""
    pool = _table_read_pools.get(dpid)
    if pool is None:
        pool = ThreadPoolExecutor(max_workers=TABLE_READS_PER_SWITCH,
                                  thread_name_prefix=f"p4-table-read-s{dpid}")
        _table_read_pools[dpid] = pool
    return pool


def _table_read_slot(dpid):
    """This switch's read slots, an asyncio.Semaphore of the running loop. Kept per loop as well
    as per switch: a semaphore belongs to the loop it was first used on.
    [Co-developed with claude code -- Adam]"""
    loop = asyncio.get_running_loop()
    held = _table_read_slots.get(dpid)
    if held is None or held[0] is not loop:
        held = (loop, asyncio.Semaphore(TABLE_READS_PER_SWITCH))
        _table_read_slots[dpid] = held
    return held[1]


def _readopt_seen(dpid, client):
    """Whether switch `dpid` has been re-adopted since `client` was taken (the client was
    replaced), or is being re-adopted now. [Co-developed with claude code -- Adam]"""
    if topology.switches.get(dpid) is not client:
        return True
    return table_journals is not None and table_journals.pending(dpid)


def _table_read_error(status, error, dpid, table, message, **extra):
    """The HTTPException GET /p4/table_entry raises. [Co-developed with claude code -- Adam]"""
    return HTTPException(status_code=status, detail=dict(
        {"error": error, "dpid": dpid, "table": table, "message": message}, **extra))


@router.get("/p4/table_entry")
async def read_table_entry(dpid: int, table: str = Query(..., min_length=1)):
    """
    Every entry of one table of one switch: `GET /p4/table_entry?dpid=<n>&table=<name>`.

    [Co-developed with claude code -- Adam]
    The read-back of POST /p4/table_entry. `GET /stats/flow/{dpid}` renders only what Ryu can
    spell, so an app that wrote its own table had no way to see whether its entry is there.
    `table` is the full name or the alias, as for the counter and register routes. The answer:

        {"dpid": 2, "table": "PkgIngress.acl",
         "entries": [{"dpid": 2, "table": "PkgIngress.acl",
                      "match": {"hdr.ipv4.dstAddr": ["10.0.2.0", "255.255.255.0"]},
                      "action_name": "PkgIngress.permit", "action_params": {"port": 1},
                      "priority": 10, "default_action": false}],
         "unrendered": []}

    Each entry is a POST body less its `op`: add `"op": "modify"` or `"op": "delete"` and send
    it back unchanged. Every entry in `entries` has been built with the writer's own
    `build_table_entry` (nothing is written), so the switch is the only thing left to refuse it --
    a `const entries` table, or a `const default_action`, it refuses whatever is sent. A value is
    in the one form its width reads back in (match_shape.render_value): a bit<32> as a dotted
    address, a bit<48> as a MAC, a width up to 53 bits as an integer, a wider one as a lower-case
    "0x..." string (a JSON number loses precision above 2^53 in many readers); a match field as
    POST takes its type -- a plain value (exact, optional), `[value, prefix_len]` (lpm),
    `[value, mask]` (ternary), `[low, high]` (range). A field the entry does not match on is left
    out, as POST writes "any value". Tables and actions come back under their full names, also
    when they were written by alias. `priority` is null on a table with no priority column and
    on the default entry. On a table declared `support_timeout`, every entry but the default also
    carries `idle_timeout_ns` as the switch holds it, since bmv2 clears the timeout of an entry
    modified without one (bmv2 1.15.5, 2026-10-30). The table's default entry comes last,
    `default_action: true`, empty match. An entry POST could not write back (an action-profile
    action, an id this p4info does not describe, an entry the writer refuses) is not in
    `entries`: it is listed in `unrendered` with its reason, as is a default entry the switch did
    not return, so an empty `unrendered` says `entries` is the whole table.

        200  the read succeeded. An empty table answers its default entry alone in `entries`.
        404  `unknown switch`: a dpid the proxy did not set up; `not in this pipeline`: a table
             this switch's p4info does not describe. Nothing was read.
        422  `dpid` missing or not an integer, `table` missing or empty (FastAPI's own body).
        503  `table not read`: the read failed with a gRPC error -- the switch is not connected
             (UNAVAILABLE), did not answer within its deadline (RPC_TIMEOUT_S per read,
             DEADLINE_EXCEEDED), has no pipeline since a restart (FAILED_PRECONDITION), or any
             other status; `grpc_status` names it. NOT AN EMPTY TABLE. `replay pending`: the
             switch is being re-adopted and its entries put back -- checked before the read, and
             again after it, since a readopt that starts during the read empties the tables and
             replaces the client; either way no table is answered. `no topology`: none yet.

    An error other than a gRPC one is not caught: it is a fault in this proxy, and FastAPI
    answers 500. The table is resolved before the read for that reason, so that "no such table"
    is the only KeyError that becomes the 404.

    Every table can be read, NDTwin's own included: the owner rule (409 owned_by_ndtwin) is
    about writes. Works under an external control plane: a ReadRequest has no election id.

    The read blocks on gRPC, so it never runs on the event loop (get_flow_stats' docstring says
    what that cost once). It does not run on FastAPI's shared threadpool either: each switch has
    a pool of its own, at most TABLE_READS_PER_SWITCH reads at a time. So a switch that stops
    answering ties up its own threads and nothing else, however many switches stop: POST writes,
    /stats/flow and other switches' reads go on. A GET that waits TABLE_READ_WAIT_S for a slot
    of its switch answers 503 `switch busy`, nothing read. A GET waits on its switch for at most
    TABLE_READ_WORST_S (13 s), which leaves 2 s of a 15 s deadline for converting the entries
    and sending them; how long that takes on a large table has not been measured.

    A readopt during the wait for a slot replaces the client and closes the old one's channel, so
    the switch is looked at again once a slot is free, and a read that fails is put down to a
    readopt when one happened: both answer 503 `replay pending` rather than reading through the
    closed channel (a ValueError, not a gRPC error) and answering 500.
    """
    if topology is None:
        raise _table_read_error(503, "no topology", dpid, table, "proxy has no topology yet")
    client = topology.switches.get(dpid)
    if client is None:
        raise _table_read_error(404, "unknown switch", dpid, table,
                                f"switch {dpid} is not one of the switches this proxy set up; "
                                f"nothing was read")
    readopting = table_journals is not None and table_journals.pending(dpid)
    if readopting:
        raise _table_read_error(503, "replay pending", dpid, table,
                                f"switch {dpid} is being re-adopted and its entries put back; "
                                f"nothing was read. Ask again once the readopt has answered")
    try:
        full_name = client.table_full_name(table)
    except KeyError as err:
        raise _table_read_error(404, "not in this pipeline", dpid, table,
                                err.args[0] if err.args else str(err))
    slots = _table_read_slot(dpid)
    try:
        await asyncio.wait_for(slots.acquire(), timeout=TABLE_READ_WAIT_S)
    except asyncio.TimeoutError:
        raise _table_read_error(503, "switch busy", dpid, table,
                                f"no read slot of switch {dpid} came free for this request within "
                                f"{TABLE_READ_WAIT_S:g} s ({TABLE_READS_PER_SWITCH} reads at a "
                                f"time per switch, others may be waiting); nothing was read; "
                                f"retry")
    if _readopt_seen(dpid, client):
        slots.release()
        raise _table_read_error(503, "replay pending", dpid, table,
                                f"switch {dpid} was re-adopted while this read waited for a slot; "
                                f"nothing was read. Ask again once the readopt has answered")
    reader = asyncio.get_running_loop().run_in_executor(
        _table_read_executor(dpid), client.read_table, full_name)
    # The slot is given back when the read ends, not when this request does: a caller that hangs
    # up leaves its read running against the switch, and the slot has to go on counting it.
    reader.add_done_callback(lambda _finished: slots.release())
    try:
        reading = await asyncio.shield(reader)
    except Exception as err:  # noqa: BLE001 -- only a gRPC failure is turned into a 503
        if _readopt_seen(dpid, client):
            raise _table_read_error(503, "replay pending", dpid, table,
                                    f"switch {dpid} was re-adopted while {table} was being read, "
                                    f"and the read failed; ask again once the readopt has "
                                    f"answered")
        reason = _grpc_status_name(err)
        if reason is None:
            raise
        raise _table_read_error(503, "table not read", dpid, table,
                                f"reading {table} from switch {dpid} failed: {reason}. This is "
                                f"NOT an empty table", grpc_status=reason)
    # A readopt that began while the table was being read pushes the pipeline (which empties the
    # tables) and swaps the client, so what was read may be a table half put back.
    still_this_switch = (topology.switches.get(dpid) is client
                         and not (table_journals is not None and table_journals.pending(dpid)))
    if not still_this_switch:
        raise _table_read_error(503, "replay pending", dpid, table,
                                f"switch {dpid} was re-adopted while {table} was being read, so "
                                f"what was read may be incomplete. Ask again once the readopt has "
                                f"answered")
    return {"dpid": dpid, "table": reading["table"],
            "entries": [dict({"dpid": dpid}, **entry) for entry in reading["entries"]],
            "unrendered": reading["unrendered"]}


# --- reading one counter -----------------------------------------------------------------------


@router.get("/p4/counter/{name}")
async def counter(name: str, dpid: int, index: int = 0):
    """
    One counter cell of one switch: `GET /p4/counter/<name>?dpid=<n>&index=<i>`.

    [Co-developed with claude code -- Adam]
    The exercises measure with counters -- `link_monitor` keys one per switch id, `mri` counts
    per hop -- and until now the only way to read a bmv2 counter through this proxy was not to.
    `read_egress_counter` has existed with a carefully-argued three-outcome contract and NO
    production caller since it was written; this is that caller, and the three outcomes are the
    three status codes.

        200  the read succeeded. `bytes` and `packets` are the switch's own numbers, and a
             truthful (0, 0) is a 200 -- a port that forwarded nothing is a measurement.
        404  an unknown dpid, or a counter this switch's p4info does not describe. Structural
             and permanent: the running pipeline does not have it, so no retry helps, and a
             zero would be a fabrication. `name` is accepted as either the full
             `preamble.name` (`MyEgress.egress_port_counter`) or the alias
             (`egress_port_counter`) -- tutorials' own helpers use both spellings.
        503  the read failed, or the switch reported no entry for that index. 🔴 EXPLICITLY NOT
             A ZERO. bmv2 omits an entry it holds no state for, and a dropped connection
             returns nothing at all; answering 0 for either makes the instrument's failure mode
             identical to its most interesting finding (see read_egress_counter's docstring).

    🔴 WORKS UNDER AN EXTERNAL CONTROL PLANE, and that is the point of it being a read. A
    P4Runtime ReadRequest carries no election id, so it needs no mastership -- an `external`
    fabric's own controller owns the tables and this proxy can still say what the counters hold.
    Every write endpoint answers 409 there; this one answers 200.

    `def`-shaped work in an `async def`: the read blocks on a gRPC round trip, so it goes to the
    threadpool by hand -- the same treatment as the write endpoints above, and for the same
    reason (the kernel polls /p4/switch_state once a second on this event loop).
    """
    if topology is None:
        raise HTTPException(status_code=503, detail="proxy has no topology yet")
    client = topology.switches.get(dpid)
    if client is None:
        raise HTTPException(
            status_code=404,
            detail={"error": "unknown switch", "dpid": dpid,
                    "message": f"switch {dpid} is not connected to the proxy"})
    if index < 0:
        raise HTTPException(
            status_code=400,
            detail={"error": "invalid index", "dpid": dpid, "counter": name,
                    "message": f"index {index} is negative; counter indices are unsigned"})

    if _counter_kind(client, name) == "direct":
        # [Co-developed with claude code -- Adam]
        # It IS in this pipeline, it just has no index: say so and where it is read, rather than
        # "not in this pipeline", which sent the reader looking for a wiring error. Nothing is read.
        raise HTTPException(status_code=404, detail={
            "error": "direct counter", "dpid": dpid, "counter": name,
            "message": f"{name} is a direct counter: it has one cell per entry of its table, not "
                       f"an index. Read it at GET /p4/direct_counter/{name}?dpid={dpid}"})

    try:
        reading = await run_in_threadpool(client.read_egress_counter, index, name)
    except CounterNotFound as err:
        raise HTTPException(
            status_code=404,
            detail={"error": "not in this pipeline", "dpid": dpid, "counter": name,
                    "message": str(err)})

    if reading is None:
        raise HTTPException(
            status_code=503,
            detail={"error": "counter not read", "dpid": dpid, "counter": name, "index": index,
                    "message": f"switch {dpid} returned no counter entry for {name}[{index}], "
                               f"or the read failed. This is NOT a reading of zero: bmv2 omits "
                               f"an entry it holds no state for, and a zero here would be "
                               f"indistinguishable from a port that carried no traffic"})

    byte_count, packet_count = reading
    return {"dpid": dpid, "counter": name, "index": index,
            "bytes": byte_count, "packets": packet_count}


def _counter_kind(client, name):
    """"indexed", "direct" or None: which list of this switch's p4info names `name` (full name or
    alias). [Co-developed with claude code -- Adam]"""
    for kind, counters in (("indexed", client.p4info.counters),
                           ("direct", client.p4info.direct_counters)):
        if any(name in (c.preamble.name, c.preamble.alias) for c in counters):
            return kind
    return None


# --- reading one direct counter --------------------------------------------------------------


@router.get("/p4/direct_counter/{name}")
async def direct_counter(name: str, dpid: int):
    """
    Every entry of a direct counter's table with its counts: `GET /p4/direct_counter/<name>?dpid=<n>`.

    [Co-developed with claude code -- Adam]
    A direct counter has one cell per table entry and no index, so `GET /p4/counter` cannot
    read it. The answer is the whole table, from ONE wildcard P4Runtime read:

        {"dpid": 2, "counter": "HcIngress.dc_k2", "table": "HcIngress.t_dcount", "unit": "both",
         "entries": [{"match": {"hdr.udp.dstPort": {"type": "exact", "value": 40012}},
                      "priority": 0, "bytes": 335, "packets": 5}]}

    A match field is `{"type", ...}` with integer values: `value` (exact, optional), `value` and
    `prefix_len` (lpm), `value` and `mask` (ternary), `low` and `high` (range). `priority` is
    the switch's own (0 on a table with no priority column, as P4Runtime defines it). The caller
    finds its own entry by match; the size of the answer is bounded by the table's declared size.
    `bytes` / `packets` is null, never 0, for a unit the counter does not count (`unit` says
    which it counts) and for an entry the switch sent no data for.

        200  the read succeeded, including entries at 0 / 0 and an empty table (`entries: []`).
        404  an unknown dpid, or a name that is not a direct counter of this switch's p4info --
             `error: "indexed counter"`, pointing at GET /p4/counter, when it is an indexed one.
             Nothing was read.
        502  `direct counter not rendered`: the switch answered, and rendering its answer
             raised. Only then: a match-field id this p4info does not know does not raise, it
             comes back under a null field name, as read_table_entries does (two unknown ids
             on one entry collide and one is lost).
        503  `direct counter not read`: the read failed, its deadline (RPC_TIMEOUT_S) included.
             🔴 NOT AN EMPTY TABLE AND NOT A ZERO. `replay pending`: the switch is being
             re-adopted (POST /p4/readopt) and its tables are being put back, so a read now
             would report entries missing that are about to return; nothing was read. It is
             checked once, before the read (POST /p4/table_entry checks again under the
             journal's lock): a readopt that starts after the check can still meet this read
             mid-push. Also 503 before the proxy has a topology.

    Every direct counter can be read, NDTwin's own included: the owner rule (409 owned_by_ndtwin)
    is about writes, and GET /stats/flow already reports NDTwin's direct counters. Works under an
    external control plane, for GET /p4/counter's reason: a ReadRequest has no election id.

    The refusals below are laid out differently from GET /p4/counter's on purpose: the gates
    under tests/shell mutate both routes by their exact text, and two copies of one block would
    make an anchor match twice or, worse, match the other route.
    """
    if topology is None:
        raise HTTPException(status_code=503, detail={
            "error": "no topology", "message": "proxy has no topology yet"})
    client = topology.switches.get(dpid)
    if client is None:
        raise HTTPException(status_code=404, detail={
            "error": "unknown switch", "dpid": dpid,
            "message": f"switch {dpid} is not connected to the proxy; nothing was read"})
    if table_journals is not None and table_journals.pending(dpid):
        raise HTTPException(status_code=503, detail={
            "error": "replay pending", "dpid": dpid, "counter": name,
            "message": f"switch {dpid} is being re-adopted and its entries put back; nothing was "
                       f"read. Ask again once the readopt has answered"})
    # Direct first: a name that is a direct counter here is read even if an indexed counter
    # shares it (an alias may), so the pointer below is only for names that are not one.
    if client.direct_counter_by_name(name) is None and _counter_kind(client, name) == "indexed":
        raise HTTPException(status_code=404, detail={
            "error": "indexed counter", "dpid": dpid, "counter": name,
            "message": f"{name} is an indexed counter, not a direct one. Read a cell at "
                       f"GET /p4/counter/{name}?dpid={dpid}&index=<i>"})

    try:
        reading = await run_in_threadpool(client.read_direct_counter, name)
    except CounterNotFound as err:
        raise HTTPException(status_code=404, detail={
            "error": "not in this pipeline", "dpid": dpid, "counter": name, "message": str(err)})
    except DirectCounterUnrenderable as err:
        raise HTTPException(status_code=502, detail={
            "error": "direct counter not rendered", "dpid": dpid, "counter": name,
            "message": str(err)})

    if reading is None:
        raise HTTPException(status_code=503, detail={
            "error": "direct counter not read", "dpid": dpid, "counter": name,
            "message": f"the read of {name} on switch {dpid} failed or ran out of time. This is "
                       f"NOT a reading of zero and NOT an empty table"})

    # `counter` is the full name even when asked by alias, so two callers' answers agree.
    return dict(reading, dpid=dpid)


# --- reading a register through bmv2's thrift service ------------------------------------------

#: The most cells one GET /p4/register answers. [Co-developed with claude code -- Adam]
REGISTER_CELLS_MAX = 4096
#: The largest array a multi-cell read fetches whole (bm_register_read_all) to slice from; past
#: it only one cell at a time (`index`) is read. 65536 i64 are 512 KiB on the wire.
REGISTER_READ_ALL_MAX = 65536
#: Where bmv2's thrift service listens, from the proxy's side of the host. The fabric's switches
#: run on this host (p4_testbed_topo), as their gRPC ports do.
REGISTER_THRIFT_HOST = "127.0.0.1"


def _register_error(status, error, dpid, name, message, **extra):
    """The HTTPException GET /p4/register raises. A helper rather than the inline blocks the two
    counter routes use: the gates under tests/shell anchor on those blocks' exact text.
    [Co-developed with claude code -- Adam]"""
    return HTTPException(status_code=status, detail=dict(
        {"error": error, "dpid": dpid, "register": name, "message": message}, **extra))


def _register_by_name(client, name):
    """The p4info Register named `name` (full name or alias), or None."""
    for reg in client.p4info.registers:
        if name in (reg.preamble.name, reg.preamble.alias):
            return reg
    return None


@router.get("/p4/register/{name}")
async def register(name: str, dpid: int, index: Optional[int] = None,
                   start: Optional[int] = None, count: Optional[int] = None):
    """
    Cells of one register array: `GET /p4/register/<name>?dpid=<n>[&index=<i> | &start=<s>&count=<c>]`.

    [Co-developed with claude code -- Adam]
    🔴 BMV2 ONLY, THROUGH ITS THRIFT SERVICE. bmv2's P4Runtime answers every RegisterEntry read
    UNIMPLEMENTED, and the PI installed with it has no register support in any layer,
    so this route asks the
    switch's own thrift service -- simple_switch_CLI's `register_read` -- on the port
    p4_testbed_topo gives it (grpc_ports.thrift_port: 9090 + dpid). Every answer says so in
    `source: "bmv2-thrift"`. A hardware target has no such service; there this route answers 503.

        {"dpid": 2, "register": "HcIngress.r_mark", "bitwidth": 32, "size": 16, "start": 0,
         "values": [4737], "source": "bmv2-thrift"}

    `index=i` is one cell (`start=i`, one value). `start` / `count` is a range; with neither,
    the whole array. At most REGISTER_CELLS_MAX cells per request. A value is the register's
    bit<W> value, W at most 63: bmv2's thrift carries an i64, and a bit<64> cell at or above 2^63
    comes back as 2^63 - 1 (measured on both builds, 2026-10-16), so a bit<64> register is
    refused rather than answered with a number that may be a different one.

    🔴 THE THRIFT PORT MUST BE THIS SWITCH'S. Two checks, before EVERY read, nothing remembered:
      1. the dpid's own switch answers one P4Runtime round trip (client.probe) -- else 503
         `switch not reachable` and thrift is not asked;
      2. on the read's own thrift connection, bm_mgmt_get_info answers this client's device id and
         thrift port -- else 502 `thrift device mismatch` and no register is read.
    Caught: a bmv2 on that port with another device id or port number, whenever it appears (also
    after earlier reads); any bmv2 on that port while the dpid's switch is not answering P4Runtime.
    NOT caught by these checks alone: a bmv2 with the SAME device id and port number (a
    p4lang-tutorials switch numbers itself exactly as the fabric does) holding 9090 + dpid while the
    dpid's own switch answers P4Runtime -- that rests on the premise that a switch the fabric
    launched with --thrift-port 9090 + dpid holds that port while it runs. Measured on stock and
    bmv2-fast, 2026-10-17: a bmv2 started on a thrift port that is already held prints `Address
    already in use` and exits, so a fabric switch that answers P4Runtime does hold its own.

        200  the read succeeded. A 0 is a 0: the cell holds it.
        400  `index out of range` (the array's size is in p4info and is checked before the
             switch is asked; a `start` past the end is one too), a negative or empty range, or
             `index` given with `start`/`count`.
        404  an unknown dpid, or a name that is not a register of this switch's p4info.
        413  `too many cells`: more than REGISTER_CELLS_MAX asked for, or a range out of an array
             larger than REGISTER_READ_ALL_MAX (read it cell by cell with `index`).
        501  a register this route cannot represent: bit<64> or wider, or not a bit<W>.
        502  `thrift device mismatch`: the thrift port answers for another switch (nothing was
             read). `register refused`: bmv2 does not know a register p4info has (the program
             and the p4info disagree). `register answer invalid`: an answer that is not these
             calls' answer -- including a whole array of another size than p4info's, or a value
             outside bit<W>. `register answer not understood`: bytes that are not thrift at all.
        503  `switch not reachable`: the dpid's own switch does not answer P4Runtime (nothing
             was read). `register not read`: no thrift connection, or it broke or ran out of time.
             🔴 NOT A ZERO. The whole request -- the liveness round trip, then the identity and
             the read on one thrift connection -- shares ONE RPC_TIMEOUT_S budget, so a request
             takes at most about RPC_TIMEOUT_S (5 s), plus whatever its two hops to a worker
             thread wait for a free one. `thrift not installed`: the
             proxy's interpreter has no `thrift` package (the rest of the proxy runs). Also
             `replay pending`
             while the switch is being re-adopted (its registers are reset by the pipeline push),
             checked once, before the read; `no thrift port` when the client has none; and no
             topology yet.

    Every register can be read. A thrift read needs no mastership, so it works under an external
    control plane too; and it was measured (2026-10-16) not to put P4Runtime's reads out of sync
    (only a CLI table write did). The reads run on a worker thread.
    """
    if topology is None:
        raise _register_error(503, "no topology", dpid, name, "proxy has no topology yet")
    client = topology.switches.get(dpid)
    if client is None:
        raise _register_error(404, "unknown switch", dpid, name,
                              f"switch {dpid} is not connected to the proxy; nothing was read")
    journals = table_journals
    if journals is not None and journals.pending(dpid):
        raise _register_error(503, "replay pending", dpid, name,
                              f"switch {dpid} is being re-adopted, which resets its registers; "
                              f"nothing was read. Ask again once the readopt has answered")
    reg = _register_by_name(client, name)
    if reg is None:
        raise _register_error(404, "not in this pipeline", dpid, name,
                              f"{name} is not a register of the pipeline switch {dpid} runs "
                              f"({len(client.p4info.registers)} registers)")
    full, size = reg.preamble.name, reg.size
    if not reg.type_spec.HasField("bitstring") or not reg.type_spec.bitstring.HasField("bit"):
        raise _register_error(501, "register type not readable", dpid, full,
                              f"{full} is not a bit<W> register; only bit<W> is read here")
    width = reg.type_spec.bitstring.bit.bitwidth
    if width > 63:
        raise _register_error(501, "register too wide", dpid, full,
                              f"{full} is bit<{width}>; bmv2's thrift carries a signed 64-bit "
                              f"value and answers 2^63 - 1 for every cell at or above 2^63, so "
                              f"bit<64> and wider cannot be read truthfully here")

    if index is not None and (start is not None or count is not None):
        raise _register_error(400, "invalid range", dpid, full,
                              "give `index`, or `start` and `count`, not both")
    if index is not None:
        start, count = index, 1
    start = 0 if start is None else start
    if start < 0:
        raise _register_error(400, "invalid range", dpid, full,
                              f"start {start}: start must be >= 0")
    if start >= size:
        raise _register_error(400, "index out of range", dpid, full,
                              f"cell {start} asked of {full}[{size}]", size=size)
    count = (size - start) if count is None else count
    if count < 1:
        raise _register_error(400, "invalid range", dpid, full, f"count {count}: count must be >= 1")
    if start + count > size:
        raise _register_error(400, "index out of range", dpid, full,
                              f"cells {start}..{start + count - 1} asked of {full}[{size}]",
                              size=size)
    if count > REGISTER_CELLS_MAX:
        raise _register_error(413, "too many cells", dpid, full,
                              f"{count} cells asked; at most {REGISTER_CELLS_MAX} per request",
                              size=size)
    if count > 1 and size > REGISTER_READ_ALL_MAX:
        raise _register_error(413, "too many cells", dpid, full,
                              f"{full} has {size} cells, more than {REGISTER_READ_ALL_MAX}: read "
                              f"it one cell at a time with `index`", size=size)
    port = getattr(client, "thrift_port", None)
    if port is None:
        raise _register_error(503, "no thrift port", dpid, full,
                              f"switch {dpid} has no thrift port known to the proxy")

    # One budget for the whole request: the liveness round trip and the thrift connection (the
    # identity and the read on it) share RPC_TIMEOUT_S.
    deadline = time.monotonic() + RPC_TIMEOUT_S

    def left():
        return max(0.001, deadline - time.monotonic())

    # The dpid's own P4Runtime switch must answer NOW: p4_testbed_topo launched it with
    # --thrift-port 9090 + dpid, so while it runs that port is its own.
    alive = await run_in_threadpool(client.probe, left())
    if not alive.get("ok"):
        raise _register_error(503, "switch not reachable", dpid, full,
                              f"switch {dpid} does not answer P4Runtime ({alive.get('detail')}), so "
                              f"whatever holds its thrift port cannot be taken for it; nothing "
                              f"was read")
    expected = (client.device_id, port)
    try:
        if count == 1:
            raw = [await run_in_threadpool(bm_thrift.read_register_as, REGISTER_THRIFT_HOST, port,
                                           full, start, expected, left())]
        else:
            whole = await run_in_threadpool(bm_thrift.read_register_as, REGISTER_THRIFT_HOST, port,
                                            full, None, expected, left())
            if len(whole) != size:
                raise _register_error(502, "register answer invalid", dpid, full,
                                      f"bmv2 answered {len(whole)} cells for an array p4info "
                                      f"declares as {size}", source="bmv2-thrift")
            raw = whole[start:start + count]
    except bm_thrift.ThriftDeviceMismatch as err:
        raise _register_error(502, "thrift device mismatch", dpid, full,
                              f"{err} (switch {dpid}); nothing was read", source="bmv2-thrift")
    except bm_thrift.ThriftNotInstalled as err:
        raise _register_error(503, "thrift not installed", dpid, full, str(err),
                              source="bmv2-thrift")
    except bm_thrift.ThriftUnreachable as err:
        raise _register_error(503, "register not read", dpid, full,
                              f"{err}. This is NOT a reading of zero", source="bmv2-thrift")
    except bm_thrift.RegisterReadRefused as err:
        raise _register_error(502, "register refused", dpid, full, str(err),
                              code=bm_thrift.ERROR_NAMES.get(err.code, err.code),
                              source="bmv2-thrift")
    except bm_thrift.ThriftAnswerNotUnderstood as err:
        raise _register_error(502, "register answer not understood", dpid, full, str(err),
                              source="bmv2-thrift")
    except bm_thrift.ThriftAnswerInvalid as err:
        raise _register_error(502, "register answer invalid", dpid, full, str(err),
                              source="bmv2-thrift")
    outside = [v for v in raw if not 0 <= v < (1 << width)]
    if outside:
        raise _register_error(502, "register answer invalid", dpid, full,
                              f"bmv2 answered {outside[:3]} for a bit<{width}> register: the "
                              f"program and the p4info disagree", source="bmv2-thrift")
    return {"dpid": dpid, "register": full, "bitwidth": width, "size": size, "start": start,
            "values": list(raw), "source": "bmv2-thrift"}


# --- programming one multicast group ----------------------------------------------------------


@router.post("/p4/multicast_group")
async def multicast_group(request: Request):
    """
    Write one PRE multicast group, in the shape tutorials' `sX-runtime.json` already uses.

    [Co-developed with claude code -- Adam]
        {"dpid": 1, "op": "insert", "multicast_group_id": 1,
         "replicas": [{"egress_port": 2, "instance": 1}, {"egress_port": 3, "instance": 1}]}

    The `multicast` exercise is the one that needs it: its program sets
    `standard_metadata.mcast_grp` and the PRE decides what that means. Without the group the
    packet is dropped inside the PRE -- no table misses, no error, h1 simply cannot reach
    h2/h3/h4 while every rule reads correct. That is the failure this endpoint exists to make
    impossible to mistake for a forwarding bug.

    Status codes, and what each one means happened to the switch:

        200  the switch accepted the write.
        400  the request is not a group this proxy will ask for -- a malformed body, an id below
             1 (P4Runtime numbers groups from 1 and 0 means "do not multicast"), no replicas at
             all, a replica with no port or a negative one, or the same (egress_port, instance)
             twice. NOTHING was written.
        404  an unknown dpid. NOTHING was written.
        409  this fabric's package declares an external control plane, so the proxy reads only.
             NOTHING was written.
        502  the switch itself refused it, after an INSERT and the MODIFY that follows. 🔴 THIS
             ONE DID REACH THE SWITCH: it is the switch's answer, so the WriteRequest
             necessarily went out. The gRPC status names are printed by the client rather than
             returned here, because `write_multicast_group` keeps `write_clone_session`'s
             boolean contract (its rules and its messages follow that
             method), and a body that invented a status name would be reporting one it did not
             see. tests/test_multicast_group.py asserts `stub.requests == []` for the
             400/404/409 rows and deliberately not for this one.

    🔴 THE DUPLICATE-REPLICA REFUSAL IS NOT PEDANTRY. Two replicas with the same port and the
    same instance id are ONE replica to the PRE: the second is absorbed, not rejected, so a
    four-port group written with a copy-pasted `instance` silently becomes a one-port group and
    three hosts stop receiving. That is a 400 with the pair named, in `write_multicast_group`.
    """
    data = await _flowentry_body(request)
    if topology is None:
        raise HTTPException(status_code=503, detail="proxy has no topology yet")

    raw_dpid = data.get("dpid")
    if isinstance(raw_dpid, bool) or not isinstance(raw_dpid, int):
        raise HTTPException(
            status_code=400,
            detail={"error": "malformed body",
                    "message": f"'dpid' must be an integer, got {raw_dpid!r}"})
    client = topology.switches.get(raw_dpid)
    if client is None:
        raise HTTPException(
            status_code=404,
            detail={"error": "unknown switch", "dpid": raw_dpid,
                    "message": f"switch {raw_dpid} is not connected to the proxy"})

    replicas = data.get("replicas")
    if replicas is not None and not isinstance(replicas, list):
        raise HTTPException(
            status_code=400,
            detail={"error": "malformed body", "dpid": raw_dpid,
                    "message": f"'replicas' must be a list, got {replicas!r}"})

    op = data.get("op", "insert")
    group_id = data.get("multicast_group_id")

    try:
        written = await run_in_threadpool(client.write_multicast_group, group_id,
                                          replicas or [], op)
    except ControlPlaneReadOnly as err:
        raise HTTPException(
            status_code=409,
            detail={"error": "external control plane", "dpid": raw_dpid,
                    "message": str(err)})
    except TableEntryInvalid as err:
        raise HTTPException(
            status_code=400,
            detail={"error": "invalid multicast group", "dpid": raw_dpid,
                    "message": str(err)})

    if not written:
        raise HTTPException(
            status_code=502,
            detail={"error": "the switch refused the write", "dpid": raw_dpid,
                    "multicast_group_id": group_id,
                    "message": f"switch {raw_dpid} refused multicast group {group_id!r}; the "
                               f"gRPC status names are in the proxy log. Packets sent to this "
                               f"group will be dropped by the PRE"})

    return {"status": "success", "dpid": raw_dpid, "op": str(op or "insert").lower(),
            "multicast_group_id": group_id,
            "replicas": len(replicas or []),
            # The same not-journaled warning `POST /p4/table_entry` carried before its own journal:
            # nothing records a PRE entry, and a group that vanishes on a proxy restart
            # is a forwarding change nobody will connect to the restart.
            "journaled": False, "note": TABLE_ENTRY_NOT_JOURNALED}


@router.get("/stats/flow/{dpid}")
def get_flow_stats(dpid: int):
    """
    This switch's tables in Ryu's /stats/flow/<dpid> shape.

    [Co-developed with claude code -- Adam]
    The kernel polls this and feeds the body to Classifier::updateFromQueriedTables, which is
    what produces every flow's `path`. Previously a hardcoded `[]`, which is why P4 paths were
    always empty -- and, because the kernel wraps the body as {"dpid": N, "flows": <body>}, a
    bare list also made `flows` a list where the documented shape is a map.

    A failure answers 503 with {"error": ...} -- it used to answer the empty map, on the theory
    that a transient gRPC failure should cost one poll rather than produce a parse-error log
    line. But the kernel's side of this contract says the opposite: an empty table is a snapshot
    that MUST be applied (Classifier::updateFromQueriedTables sweeps every rule absent from it),
    and its only guard was latency -- a read that failed *fast* sailed under the 0.5 s suspicion
    threshold and blanked every flow's path for that switch, with nothing logged kernel-side.
    The two policies contradicted each other, and the kernel's is the one grounded in a measured
    incident (the 2026-08-07 Ryu wedge), so the proxy now says "failed" distinguishably.

    The kernel shells out `curl -s`, which never sees the status code -- the *body shape* is the
    signal. classifyFlowStatsReply treats an object carrying "error" as ReportedFailure and keeps
    the previous table. The unknown-switch case answers the same way because it is the same
    situation from the caller's side: right after a proxy restart the switch map is empty while
    the kernel is still polling every dpid it knows, and an empty-map answer here would have
    blanked all ten switches' tables until discovery caught up.

    [Co-developed with claude code -- Adam]
    Deliberately `def`, not `async def` -- the same reason readopt is, and this endpoint is where
    that reason was learned. read_table_entries blocks on a gRPC stream, so as a coroutine it ran
    that block *on the event loop*: one bmv2 that stopped answering took the entire agent down,
    every endpoint, for as long as it stayed stopped. Measured 2026-08-13 with s5 SIGSTOPed --
    /p4/switch_state went from 1.9 ms to no response at all, and the kernel, unable to read any
    switch's liveness, walked the graph down from 40/40 edges to 32/40. A single switch's fault
    amplified into total loss of fabric state.

    py-spy on the live proxy named the frame: MainThread, inside run_endpoint_function ->
    get_flow_stats -> read_table_entries, with `run_forever` underneath it. The same dump showed
    the liveness prober idle and healthy and the AnyIO worker pool completely unused -- the
    Unknown-state evidence the kernel needed was sitting in the cache the whole time, and a free
    threadpool worker was sitting right there to serve it. Hence `def`: FastAPI dispatches
    non-coroutine endpoints to that pool, and the loop stays free to answer everyone else.
    """
    client = topology.switches.get(dpid) if topology else None
    if client is None:
        return JSONResponse(
            status_code=503,
            content={"error": f"switch {dpid} is not connected to the proxy"},
        )
    try:
        # [Co-developed with claude code -- Adam]
        # A switch that is not on NDTwin's own pipeline is rendered
        # through ITS binding (a package's roles, or none), and the rows whose action is not
        # one this renderer recognises are left out and counted rather than described as drops.
        # NDTwin's own pipeline goes through the same call with the baseline binding: its body is
        # the one its byte-identity capture and the rule-clock gate were written against, except
        # that a 5-tuple row is shown at the priority it was installed with and a row keyed on the
        # destination MAC is left out. A ternary mask or range Ryu cannot spell is left out of it
        # and counted here, as on a foreign switch, so `GET /p4/switch_state` can say how many
        # `flow_stats.unrendered_entries` there are; a row with no usable match (an empty-match
        # catch-all, say) is left out of it too but is counted only on a foreign switch. On a
        # package's pipeline only the rows of the bound route table are listed; the others are
        # left out and counted.
        binding = getattr(client, "route_binding", route_binding.BASELINE)
        # [Co-developed with claude code -- Adam]
        # The client's OWN install record, not a fresh one and not a module global: it is the
        # object the write paths on this same client stamped, and the switch it describes is the
        # switch these entries were just read from. FIXED-ISSUES G-13.
        #
        # Read as a plain attribute rather than through getattr(..., None): an optional argument
        # production forgets to pass is the exact shape of the rule journal's wiring gap (see the
        # rule-journal block in main.py), where the rule journal had 33 green tests and no caller
        # because every one of them injected the journal itself.
        # If a client cannot answer this, the endpoint must fail loudly here rather than serve
        # duration 0/0 forever and let the silence read as "P4 has no clock".
        body, unrendered = ryu_flow_stats.render_flow_stats_counted(
            dpid, client.read_table_entries(), install_times=client.rule_install_times,
            binding=binding)
        client.last_flow_render = (unrendered, time.monotonic())
        return body
    except Exception as e:
        # [Co-developed with claude code -- Adam]
        # The gRPC status name, not the Python class name. A deadline against a stopped switch
        # raises _MultiThreadedRendezvous, and that is what the kernel used to log verbatim in its
        # ReportedFailure warning -- an internal grpc class telling an operator nothing about what
        # went wrong. `probe()` already made this argument and already reads e.code().name; this
        # path just never got the same treatment. Found by the 2026-08-13 live run of this fix.
        #
        # Read by duck-typing rather than importing grpc: this module has no gRPC dependency today
        # and the reason to add one would be a single attribute lookup.
        reason = _grpc_status_name(e) or type(e).__name__
        print(f"[Proxy Agent] Reading tables from switch {dpid} failed: {reason}: {e}")
        return JSONResponse(
            status_code=503,
            content={"error": f"reading tables from switch {dpid} failed: {reason}"},
        )



# --- GET /p4/rule_clock: when each rule became what it is ----------------------------------------
# [Co-developed with claude code -- Adam]

#: Where the host's boot id is read. One value per boot of the host, readable without root.
HOST_BOOT_ID_PATH = "/proc/sys/kernel/random/boot_id"

#: The version of the rule clock's body.
RULE_CLOCK_VERSION = 1


def _host_boot_id():
    """This host's boot id, or None when it cannot be read."""
    try:
        with open(HOST_BOOT_ID_PATH) as fh:
            value = fh.read().strip()
    except OSError:
        return None
    return value or None


def _as_json(value):
    """A value of `read_table_entries`' match, made JSON: bytes as "0x..." hex, as read."""
    if isinstance(value, (bytes, bytearray)):
        return "0x" + bytes(value).hex()
    if isinstance(value, dict):
        return {str(k): _as_json(v) for k, v in value.items()}
    if isinstance(value, (list, tuple)):
        return [_as_json(v) for v in value]
    return value


def _rule_clock_shown(dpid, entry, binding):
    """
    The entry as `GET /stats/flow/{dpid}` lists it (`priority`, `match`, `actions`), or None
    when that route leaves it out. Rendered one entry at a time, so a binding through a next-hop
    table (whose rows are joined across two tables) shows nothing here.
    """
    if binding is not None and binding.next_table is not None:
        return None
    body, _unrendered = ryu_flow_stats.render_flow_stats_counted(dpid, [entry], binding=binding)
    flows = body.get(str(dpid)) or []
    if not flows:
        return None
    flow = flows[0]
    return {"priority": flow.get("priority"), "match": flow.get("match"),
            "actions": flow.get("actions")}


def _rule_clock_replay_restored(dpid):
    """How many entries the last table-entry replay of this switch put back; None if none ran."""
    if table_journals is None:
        return None
    replay = table_journals.report(dpid).get("replay")
    if replay is None:
        return None
    return len(replay.get("restored") or [])


def _rule_clock_pipeline_ndtwin(dpid):
    """Whether this switch runs NDTwin's own pipeline; None when there is no pipeline record."""
    if pipelines_report is None:
        return None
    entry = pipelines_report().get(str(dpid))
    if not entry or entry.get("ndtwin") is None:
        return None
    return bool(entry["ndtwin"])


def _rule_clock_switch(dpid, client):
    """One switch's part of GET /p4/rule_clock. Reads its tables: runs on a pool thread."""
    out = {"pipeline_ndtwin": None, "read_ok": False, "read_error": None, "read_mono": None,
           "complete": False, "complete_why": None, "replay_restored": None,
           "unrendered_entries": 0, "undated_rows": 0, "entries": []}
    if client is None:
        out["read_error"] = f"switch {dpid} is not connected to the proxy"
        out["complete_why"] = "no client: the proxy holds no record for this switch"
        return out
    out["pipeline_ndtwin"] = _rule_clock_pipeline_ndtwin(dpid)
    out["replay_restored"] = _rule_clock_replay_restored(dpid)
    # The record is the client's own. It is incomplete after a pipeline push that raised (the
    # dates from before it were dropped, and the switch may still hold those entries) and while
    # a delete answered with an error could not be read back (that entry's date is kept and may
    # outlive its rule); see RuleInstallTimes.incomplete_why. [Co-developed with claude code --
    # Adam]
    why = client.rule_install_times.incomplete_why()
    out["complete"], out["complete_why"] = why is None, why
    try:
        entries = client.read_table_entries()
    except Exception as err:  # noqa: BLE001 -- the switch's answer, reported
        reason = _grpc_status_name(err) or type(err).__name__
        out["read_error"] = f"reading tables from switch {dpid} failed: {reason}"
        return out
    out["read_mono"] = time.monotonic()
    out["read_ok"] = True
    binding = getattr(client, "route_binding", route_binding.BASELINE)
    times = client.rule_install_times
    for entry in entries:
        if entry.get("is_default"):
            continue
        clock = times.clock_of(dpid, entry.get("table"), entry.get("priority"),
                               entry.get("match"))
        shown = _rule_clock_shown(dpid, entry, binding)
        if shown is None:
            out["unrendered_entries"] += 1
        if clock["first_at"] is None:
            out["undated_rows"] += 1
        out["entries"].append({
            "table": entry.get("table"), "priority": entry.get("priority"),
            "match": _as_json(entry.get("match") or {}), "shown": shown,
            "first_at": clock["first_at"], "content_at": clock["content_at"],
            "writer": clock["writer"]})
    return out


def _rule_clock_busy(dpid, client):
    """A switch whose read slots stayed taken for TABLE_READ_WAIT_S: answered, not read."""
    out = _rule_clock_switch(dpid, None)
    out["read_error"] = (f"switch busy: no read slot of switch {dpid} came free within "
                         f"{TABLE_READ_WAIT_S:g} s ({TABLE_READS_PER_SWITCH} reads at a time per "
                         f"switch); nothing was read")
    why = client.rule_install_times.incomplete_why()
    out["complete"], out["complete_why"] = why is None, why
    out["pipeline_ndtwin"] = _rule_clock_pipeline_ndtwin(dpid)
    out["replay_restored"] = _rule_clock_replay_restored(dpid)
    return out


@router.get("/p4/rule_clock")
async def rule_clock():
    """
    When each rule on each switch became what it is, and who wrote it.

    [Co-developed with claude code -- Adam]
    `GET /stats/flow/{dpid}` dates a rule from the FIRST write of its entry, the way OpenFlow's
    duration counts from the ADD; on NDTwin's P4 pipeline an app's route for a host replaces
    that host's bring-up entry in place, so the age stays the bring-up's. This route reports,
    for every table entry, `first_at` (that first stamp), `content_at` (the last write on top
    of it that landed or may have landed; null: none) and `writer` (`api`, `control_plane`,
    `package`, or null when the last write's outcome is unknown, or when the entry has no
    stamp). Times are CLOCK_MONOTONIC seconds of the proxy's host; compare them only on a host
    whose boot id is `host_boot_id`.

    Every switch's tables are read at the request, each on its own switch's reader threads,
    never on the event loop, after taking one of the switch's read slots (shared with
    GET /p4/table_entry). A switch with no client, whose slots stayed taken for TABLE_READ_WAIT_S
    ("switch busy"), or whose read failed answers `read_ok: false` with `read_error`; the others
    still answer. 503 when the proxy has no topology yet. doc/2026-01-02_ndt_api.md, "When each
    rule was last written", says which cases were run on a live fabric on 2026-12-10; the others
    only in unit tests.
    """
    if topology is None:
        raise HTTPException(status_code=503, detail="proxy has no topology yet")
    clients = dict(topology.switches)
    # A switch the proxy has evidence of (a probe, a beacon) but no client for is answered too,
    # as not connected. The liveness report keys dpids as strings, the switch map as integers.
    known = {int(d) if str(d).isdigit() else d
             for d in topology.switch_liveness().get("switches", {})}
    dpids = sorted(set(clients) | known,
                   key=lambda d: (0, int(d), "") if str(d).isdigit() else (1, 0, str(d)))
    loop = asyncio.get_running_loop()

    async def one(dpid):
        client = clients.get(dpid)
        if client is None:
            return _rule_clock_switch(dpid, None)
        # The switch's read slot, as GET /p4/table_entry takes it: a switch that does not answer
        # holds at most its slots, and a busy switch answers busy here instead of queueing.
        read_slots = _table_read_slot(dpid)
        try:
            await asyncio.wait_for(read_slots.acquire(), timeout=TABLE_READ_WAIT_S)
        except asyncio.TimeoutError:
            return _rule_clock_busy(dpid, client)
        reader = loop.run_in_executor(_table_read_executor(dpid), _rule_clock_switch,
                                      dpid, client)
        # Given back when the read ends, not when this request does.
        reader.add_done_callback(lambda _finished: read_slots.release())
        return await asyncio.shield(reader)

    answers = await asyncio.gather(*(one(dpid) for dpid in dpids))
    return {"v": RULE_CLOCK_VERSION,
            "host_boot_id": _host_boot_id(),
            "proxy_boot_id": boot_identity.BOOT_ID,
            "boot_mono": boot_identity.BOOT_MONO,
            "mono_now": time.monotonic(),
            "api_writes_in_flight": api_writes_in_flight.value(),
            "switches": {str(dpid): answer for dpid, answer in zip(dpids, answers)}}
