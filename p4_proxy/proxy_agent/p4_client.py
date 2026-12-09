import contextlib
import contextvars
import logging
import threading
import queue
import time
import grpc
import socket
from p4.v1 import p4runtime_pb2
from p4.v1 import p4runtime_pb2_grpc
from p4.config.v1 import p4info_pb2
from google.protobuf import text_format
from google.rpc import status_pb2

from proxy_agent import boot_identity
from proxy_agent import match_shape
from proxy_agent import route_binding as route_binding_module
from proxy_agent.match_shape import (BUILDABLE_MATCH_TYPES, TableEntryInvalid,  # noqa: F401 -- re-exported
                                     TableEntryUnsupported, encode_value)
from proxy_agent.route_binding import RouteWriteUnsupported  # noqa: F401 -- re-exported
from proxy_agent.rule_install_times import (RuleInstallTimes, check_writer, entry_key,
                                            push_void_reason, status_name)
from proxy_agent.sflow_emitter import (TelemetryHeaderMissing, packet_in_metadata_ids,
                                       packet_out_metadata_ids, sample_from_packet_in)


# [Co-developed with claude code -- Adam]
# Every unary gRPC call carries this. Without it a Write to a switch whose channel has gone away
# blocks forever -- and these are reached from the stream-receive thread: handle_packet_in ->
# install_initial_routes -> insert_ipv4_route, so one dead switch stalled packet-in handling for
# every live switch. gRPC's default is no deadline at all, which is the wrong default for a proxy
# that must keep serving the switches still up.
#
# 5 s rather than tighter: bmv2 table writes are not fast under load, and a spurious
# DEADLINE_EXCEEDED would report a rule that did land as a failed install.
RPC_TIMEOUT_S = 5.0


# [Co-developed with claude code -- Adam]
# The statuses of a failed delete that carry no answer: the request may never have been sent, or
# may have reached the switch, which can still carry it out after a read-back has found the entry.
DELETE_MAY_STILL_LAND = frozenset({"DEADLINE_EXCEEDED", "UNAVAILABLE", "CANCELLED"})


def write_outcome_unknown(exc):
    """
    Whether a failed write carries no answer about its entry: a gRPC status with no per-update
    error in the `grpc-status-details-bin` trailer (DEADLINE_EXCEEDED, UNAVAILABLE, a bare
    INTERNAL or UNKNOWN). Such a write may have landed (the RPC_TIMEOUT_S note). The rule the
    table-entry replay uses (`main._outcome_unknown`), read here because this module is the
    one that dates entries. Never raises. [Co-developed with claude code -- Adam]
    """
    code = getattr(exc, "code", None)
    if not callable(code):
        return False
    try:
        if getattr(code(), "name", None) is None:
            return False
    except Exception:  # noqa: BLE001 -- an error being inspected must not raise a second one
        return False
    try:
        trailers = exc.trailing_metadata()
    except Exception:  # noqa: BLE001 -- no trailers: no per-update answer
        return True
    try:
        for key, value in trailers or ():
            if key != "grpc-status-details-bin":
                continue
            status = status_pb2.Status()
            status.ParseFromString(value)
            for detail in status.details:
                error = p4runtime_pb2.Error()
                if detail.Unpack(error) and error.canonical_code != 0:
                    return False
    except Exception:  # noqa: BLE001 -- a trailer that does not parse answers nothing
        return True
    return True


# [Co-developed with claude code -- Adam]
#
# Must match ndtwin_switch.p4. SAMPLE_SESSION is the clone session the pipeline clones telemetry
# samples to; nothing arrives until it is programmed, because a clone to an unconfigured session
# is silently dropped by bmv2.
SAMPLE_SESSION_ID = 250
CPU_PORT = 255


#: The election id every client bid before app packages existed, and the one a fabric with no
#: package still bids. `high` is 0 and `low` is 1, which is what `req.election_id.low = 1` on
#: each unary request used to say inline. [Co-developed with claude code -- Adam]
DEFAULT_ELECTION_ID = (0, 1)


class ControlPlaneReadOnly(RuntimeError):
    """
    A write was attempted against a switch whose control plane belongs to somebody else.

    [Co-developed with claude code -- Adam]
    Raised, never returned as False, and deliberately not a subclass of anything the write paths
    already catch. `insert_ipv4_route` and friends answer False for "the switch refused this",
    and the callers treat that as a transient condition to be retried on the next watchdog pass.
    This is not that: an `external` fabric will refuse every write for as long as it runs, and a
    retry loop quietly spinning on it is how "the exercise's controller was fighting the proxy"
    would get discovered from a packet capture instead of from a message.

    RuntimeError rather than a new root so an `except Exception` in a background loop still
    contains it -- what must not happen is a bare `except grpc.RpcError` swallowing it as a
    switch-side failure.
    """


class CounterNotFound(LookupError):
    """
    A counter was asked for by name and this pipeline's P4Info does not contain it.

    Separate from a read failure on purpose. This one cannot be retried and cannot be sampled
    around: the running pipeline does not have the counter, so any number returned would be
    invented. LookupError so an over-broad `except Exception` in a polling loop still catches it,
    but it can be caught specifically by anything that wants to tell the two apart.
    [Co-developed with claude code -- Adam]
    """


class DirectCounterUnrenderable(RuntimeError):
    """The switch answered a direct-counter read, and this p4info cannot render the answer.
    Not a read failure: the switch did answer. [Co-developed with claude code -- Adam]"""


#: p4info CounterSpec.Unit -> (the word GET /p4/direct_counter reports, counts bytes, counts
#: packets). [Co-developed with claude code -- Adam]
_COUNTER_UNITS = {
    p4info_pb2.CounterSpec.BYTES: ("bytes", True, False),
    p4info_pb2.CounterSpec.PACKETS: ("packets", False, True),
    p4info_pb2.CounterSpec.BOTH: ("both", True, True),
}


def _match_ints(match):
    """`_match_as_dict`'s shape with every bytes value as a big-endian integer, for a JSON body.
    [Co-developed with claude code -- Adam]"""
    return {name: {k: (int.from_bytes(v, "big") if isinstance(v, bytes) else v)
                   for k, v in field.items()}
            for name, field in match.items()}


# --- the generic table-entry writer. [Co-developed with claude code -- Adam] ------------------
#
# Everything above this line writes ONE of two tables, both of them NDTwin's own, both of them
# spelled as literals (`MyIngress.ipv4_lpm`, `MyIngress.flow_5tuple`). A package that brings its
# own pipeline has neither, so the entries it declares -- tutorials' `sX-runtime.json` -- need a
# writer that reads the shape of every entry out of the p4info the switch is actually running.
#
# 🔴 THREE EXCEPTION TYPES, BECAUSE THE THREE FAILURES ARE NOT THE SAME FAILURE. A caller that
# receives one boolean cannot tell "this pipeline has no such table" (the operator pointed at the
# wrong package) from "this proxy cannot build that kind of match" (true of every package, and
# nothing the operator did) from "the switch refused it" (retryable). They map to
# 404 / 501 / 502, and api_routes.table_entry is the only translator. The two this module raises
# itself, TableEntryUnsupported and TableEntryInvalid, are defined in match_shape.py -- the
# pre-flight raises and catches the same two -- and re-exported above under their old names.


class TableOwnedByNDTwin(RuntimeError):
    """
    The table this entry names belongs to NDTwin (see `table_owned_by_ndtwin`). -> HTTP 409.

    [Co-developed with claude code -- Adam]
    Raised BEFORE the entry is built and long before `stub.Write`. Not a malformed request and not
    a switch fault: the entry may be perfectly good, and the answer is "not through this writer".
    The reason is OWNERSHIP, not what the entry would do: every table of NDTwin's own pipeline is
    NDTwin's (an empty match into `flow_5tuple` is a catch-all that matches every packet, and
    NDTwin's own writers are the only ones that decide what is in it), and so is the one table a
    package gives NDTwin with `roles.ipv4_route` owner `ndtwin`.

    `remedy` is the sentence api_routes puts in the 409 body; it differs by binding source, so it
    travels with the exception instead of being guessed again at the route.

    RuntimeError, and not a subclass of ControlPlaneReadOnly, for ControlPlaneReadOnly's reason:
    a bare `except grpc.RpcError` must not swallow it, and an `except Exception` in a background
    loop still contains it. api_routes.table_entry is the only translator.
    """

    def __init__(self, message, remedy=""):
        super().__init__(message)
        self.remedy = remedy


#: Who is asking `write_table_entry` to write. `api`: an operator's POST. `boot`: this proxy
#: applying the app package's own runtime entries at startup or after a readopt. `replay`: this
#: proxy putting the table-entry journal's entries back (main.replay_table_journal). It is
#: treated as `api` -- the owner check refuses it exactly where it refused the POST it
#: replays -- and is named so that it cannot be mistaken for `boot`. Anything else is a
#: ValueError. [Co-developed with claude code -- Adam]
ENTRY_SOURCE_API = "api"
ENTRY_SOURCE_BOOT = "boot"
ENTRY_SOURCE_REPLAY = "replay"
ENTRY_SOURCES = (ENTRY_SOURCE_API, ENTRY_SOURCE_BOOT, ENTRY_SOURCE_REPLAY)

#: The source a `write_table_entry` call that names none gets. A context variable rather than a
#: client attribute so that `main.apply_package_entries` can say "this is boot" for every entry it
#: writes without a keyword argument that each hand-built client double in the test suite would
#: have to learn, and so that it is scoped to the `with` block and to the thread that entered it:
#: a request handler running on the threadpool at the same time still sees `api`.
#:
#: 🔴 LATENT HAZARD: a task or thread created INSIDE an `entry_source("boot")` block inherits
#: "boot" through the copied context. Nothing creates one today -- `apply_package_entries` makes
#: one synchronous call per entry inside the block -- and a future change that does would let
#: that task write an owner-ndtwin default as boot. Keep the block around the single call.
_entry_source = contextvars.ContextVar("p4_table_entry_source", default=ENTRY_SOURCE_API)


@contextlib.contextmanager
def entry_source(source):
    """Within this block, a `write_table_entry` that names no `source` is `source`."""
    if source not in ENTRY_SOURCES:
        raise ValueError(f"entry source must be one of {list(ENTRY_SOURCES)}, got {source!r}")
    token = _entry_source.set(source)
    try:
        yield
    finally:
        _entry_source.reset(token)


#: `op` as a caller spells it -> the P4Runtime Update type. A dict rather than an if/elif chain
#: so an unknown verb is a KeyError-shaped refusal at ONE place, and so the three names this
#: endpoint accepts are readable as a set. [Co-developed with claude code -- Adam]
TABLE_ENTRY_OPS = {
    "insert": p4runtime_pb2.Update.INSERT,
    "modify": p4runtime_pb2.Update.MODIFY,
    "delete": p4runtime_pb2.Update.DELETE,
}


def pipeline_carries_telemetry(p4info_path):
    """Whether the program at `p4info_path` declares the five `packet_in` fields NDTwin needs.

    [Co-developed with claude code -- Adam]
    The same question `P4RuntimeClient.__init__` answers for a client that exists, asked of a
    FILE for a switch that does not have one yet -- `readopt_switch` has to decide whether to
    hand the re-adoption a sample callback BEFORE the new client is built, and that decision
    depends on the program's header rather than on whose pipeline it is.

    Any failure is False: an unreadable or unparseable p4info is a switch this proxy cannot
    reason about, and the safe answer there is "no cooperative telemetry" -- a clone session
    programmed into a program that never clones reports zero samples for the rest of the run
    with nothing erroring anywhere.
    """
    try:
        p4info = p4info_pb2.P4Info()
        with open(p4info_path) as fh:
            text_format.Merge(fh.read(), p4info)
        packet_in_metadata_ids(p4info)
        return True
    except Exception:  # noqa: BLE001 -- a question, not an operation; every failure is "no"
        return False


class P4RuntimeClient:
    """Encapsulates P4Runtime gRPC connection to a single BMv2 switch"""

    #: The fabric generation this client's pipeline pushes carry in
    #: `ForwardingPipelineConfig.cookie`, or None for a push with no cookie. `main.startup` sets it
    #: on every client before its push loop and `main.readopt_switch` on the client its readopt
    #: builds; a later startup reads it back with COOKIE_ONLY (`read_pipeline_cookie`) to tell a
    #: switch this fabric programmed from one that was restarted since. 🔴 A push without it CLEARS
    #: the cookie on the switch (measured), so every push in this proxy carries it. A class default
    #: for the reason `route_binding` is one. [Co-developed with claude code -- Adam]
    pipeline_cookie = None

    #: Moved on BOTH sides of every pipeline push attempt -- before the RPC and, in a `finally`,
    #: after it -- so it differs from any value read before a push began, whether the push was
    #: accepted, refused or timed out (a timed-out push may still have emptied the tables).
    #: topology_manager's slot-priority records are stamped with it and stop counting when it
    #: moves: a pipeline push forgets every priority recorded for this switch (decided 2026-10-16).
    #: A class default for the reason `route_binding` below is one: a double built with __new__
    #: never pushes, and reads 0. [Co-developed with claude code -- Adam]
    pipeline_push_epoch = 0

    #: Which table, match field, action and parameters this client writes a destination route
    #: with -- `route_binding.BASELINE` (NDTwin's own pipeline), a binding resolved from the app
    #: package's `roles.ipv4_route`, or None (a foreign pipeline with no roles: every route
    #: write answers 501).
    #:
    #: [Co-developed with claude code -- Adam]
    #: 🔴 A CLASS DEFAULT, deliberately, and against this file's own habit of making hand-built
    #: doubles fail loudly on a missing attribute. Every client that existed before roles was an
    #: NDTwin-pipeline client, and an existing test's fixture is not edited for roles -- so a
    #: double built with __new__ must keep writing what it always wrote. The one production
    #: construction site, main.build_p4_client (startup AND readopt), always calls bind_routes(),
    #: and tests/test_route_binding.py asserts that it does for all three kinds of switch.
    route_binding = route_binding_module.BASELINE

    def __init__(self, device_id, grpc_addr, p4info_path, json_path=None,
                 election_id=DEFAULT_ELECTION_ID, arbitration=True):
        self.device_id = device_id
        self.grpc_addr = grpc_addr
        self.p4info = self._build_p4info(p4info_path)
        self.json_path = json_path

        # --- which metadata ids THIS switch's program uses.
        # [Co-developed with claude code -- Adam]
        #
        # Resolved once, here, because the p4info is parsed here and because every later reader
        # is on a hot path: `handle_packet_in` runs once per sampled packet at 1-in-256 of all
        # traffic, and re-walking the p4info there would put a linear scan inside the telemetry
        # loop.
        #
        # 🔴 A MISSING HEADER IS NOT A CONSTRUCTION FAILURE. Most pipelines this proxy meets are
        # somebody else's: `basic` and `source_routing` declare no controller header at all, and
        # a client that refused to exist for them could not read their counters, probe them or
        # write their tables -- everything an `external` fabric IS allowed to do. So the absence
        # is recorded and the telemetry path is simply unavailable; `main.startup` is where it
        # becomes a refusal, and only for a switch whose package ASKED for cooperative telemetry.
        try:
            self.packet_in_ids = packet_in_metadata_ids(self.p4info)
            self.packet_in_ids_error = None
        except TelemetryHeaderMissing as exc:
            self.packet_in_ids = None
            self.packet_in_ids_error = str(exc)
        #: {field name: metadata id} for packet_out, `{}` for a program with no such header.
        self.packet_out_ids = packet_out_metadata_ids(self.p4info)

        # --- who this client claims to be. [Co-developed with claude code -- Adam]
        #
        # Was the literal `(0, 1)`, written out at NINE sites: the arbitration message in
        # start(), plus EIGHT unary requests each spelling `req.election_id.low = 1` -- the
        # pipeline push, write_clone_session's `build()` (one site, four RPCs), the three ipv4_lpm
        # writes and the three flow_5tuple writes. Counted, not estimated: an earlier estimate said
        # "12 places" and an earlier draft of this comment said "thirteen"; `/usr/bin/grep -n
        # election_id` on this file at 532b6c31 returns those nine assignments and nothing else. One
        # value in one place now, and the default is that same (0, 1) so a fabric with no app
        # package puts byte-identical requests on the wire.
        #
        # 🔴 It is a parameter because of the mastership note below. A proxy that bids (0, 1) can
        # be impersonated by anything else that bids (0, 1). bmv2 ends the LATER equal stream
        # (INVALID_ARGUMENT "Election id already exists", measured on bmv2 1.15.5 on 2026-11-05)
        # and the earlier stream keeps the primary role, so an impostor is the primary only if it
        # held the switch first (before this proxy's startup, or after this proxy's stream has
        # ended). Its unary RPCs carry the same election id, though, so the switch accepts its
        # pipeline push whether or not its stream survived, and every table is wiped. An app
        # package bids higher (app_package.PACKAGE_DEFAULT_ELECTION_ID), which turns that same
        # push into PERMISSION_DENIED.
        self.election_id = (int(election_id[0]), int(election_id[1]))

        # --- whether this client drives the switch at all.
        #
        # False under an `external` app package: the exercise ships its own controller, that
        # controller holds mastership, and this object exists only to READ. It opens no
        # arbitration stream, starts no receiver thread, and raises ControlPlaneReadOnly from
        # every method that would write. Reads -- probe(), read_table_entries(),
        # read_egress_counter() -- need no election id and work unchanged.
        self.arbitration = bool(arbitration)

        # [Co-developed with claude code -- Adam]
        # True only while this stream holds P4Runtime mastership. Set from the arbitration
        # response, cleared whenever the stream ends. readopt_switch reads it before the
        # destructive pipeline push, and must: this flag being false does NOT stop the switch
        # from accepting our RPCs.
        #
        # Every client built with the DEFAULT election id (0, 1) bids the same number -- see
        # start() and the unary calls below. So a second such client raised against a switch the
        # first one still holds is not a lower-priority backup; it presents the incumbent's exact
        # (device_id, role, election_id). bmv2 terminates its *stream* as a duplicate, leaving
        # this flag false, but P4Runtime identifies the sender of a unary RPC by the 3-tuple in
        # the message rather than by the connection it arrived on, so the impostor's
        # SetForwardingPipelineConfig is accepted and wipes every table.
        #
        # That is what happened on 2026-08-13: readopt against a healthy switch wiped its
        # tables, installed nothing, and reported success. bmv2 was conforming throughout --
        # measured against a third-party client, a genuinely non-primary push is refused with
        # PERMISSION_DENIED. p4_proxy/reference/p4runtime_mastership_probe.py runs the three
        # scenarios against a bmv2 and describes them in its header.
        #
        # 🔴 An app package bids higher than (0, 1) precisely so that an impostor presenting the
        # old default is refused with PERMISSION_DENIED instead of being accepted. And under
        # `arbitration=False` this flag stays False for the life of the client, which is the
        # honest answer: no stream was ever opened, so no mastership was ever claimed.
        self.mastership_confirmed = False

        # --- what this client has destroyed. [Co-developed with claude code -- Adam]
        #
        # KNOWN-ISSUES A-4c. `set_forwarding_pipeline_config` empties every table on this switch
        # (see the note above, and write_clone_session's docstring for the live measurement), and
        # until now that left no trace anywhere: bmv2 keeps running, the port stays open, and the
        # next poll reads a plausible table because install_initial_routes has refilled the
        # bring-up shortest paths. The rules that are actually gone are the ones installed since.
        #
        # `table_generation` is None until this client has committed a pipeline, and a fresh token
        # after each commit. None is not a token: a reader must be able to tell "this client has
        # never wiped this switch" from "it wiped it, and here is which wipe", or the first poll
        # after a start looks exactly like a wipe that already happened.
        #
        # Set only after the RPC returns, so a refused push -- the ordinary case when one bmv2 of
        # ten is down, which startup() catches per switch and continues past -- does not report a
        # wipe that did not occur.
        self.table_generation = None
        #: How many pipelines this client has committed. Diagnostic only; the comparison a reader
        #: makes is on the token, because this counter restarts at zero when readopt replaces the
        #: client object.
        self.pipeline_commits = 0

        # --- when this client wrote each rule. [Co-developed with claude code -- Adam]
        #
        # FIXED-ISSUES G-13. A bmv2 table entry has no age, so /stats/flow/<dpid> reported
        # duration 0/0 for every rule and the P4 plane had no time axis at all -- measured
        # 2026-09-07. This is the only record of when a rule went on, and the write
        # methods below stamp it; ryu_flow_stats subtracts. See rule_install_times.py.
        #
        # Per client, not per process: readopt_switch replaces this object and pushes a pipeline
        # that empties the switch, so the replacement's empty record is the true one.
        self.rule_install_times = RuleInstallTimes()

        #: (row count, monotonic reading) of the most recent read_table_entries, or None when
        #: this client has never read its tables. The denominator for the record above:
        #: `rules_timed` alone cannot distinguish a switch this proxy installed nothing on from
        #: a switch with nothing on it. Assigned as ONE tuple so a reader on another thread can
        #: never see a count paired with somebody else's timestamp. See last_table_read().
        #: [Co-developed with claude code -- Adam]
        self._last_table_read = None


        # [Co-developed with claude code -- Adam]
        # This client owns its subchannel pool. grpc-python's default is a process-global pool
        # keyed by target address, so a brand-new channel to an address is handed whatever
        # subchannel a previous channel left there -- including that address's accumulated
        # reconnect backoff, which climbs toward gRPC's 120 s cap.
        #
        # That is what broke Phase 7 powerOn. While a bmv2 is down the liveness poller keeps
        # probing its old client every LIVENESS_PROBE_INTERVAL_S (2 s, topology_manager.py), so a
        # four-minute outage is ~120 failed connects on that address. readopt_switch then builds a
        # *fresh* client, which inherits the backoff and fails at step "pipeline" with
        # UNAVAILABLE ... Connection refused -- against a port that is listening and accepting TCP.
        # Live: down 1 s readopted first try, down 4 minutes did not. Nor does readopt release the
        # old channel first; old.stop() runs only after the new client has pushed its pipeline, and
        # on the failure path the old client is kept on purpose.
        #
        # Measured against grpc 1.82.1 -- hammer a closed port for 90 s, then start a real server
        # on it and time a fresh channel to READY. Same address, same process, same instant:
        #     with this option     0.00 s
        #     without it          32.56 s
        #
        # Nothing legitimate was being shared. Each switch has its own address
        # (localhost:30051..30060, main.build_p4_client), so there is normally exactly one live
        # client per address; the only sharing that ever occurred was between a dead client and
        # its replacement, which is precisely the bug. Note that gRPC ignores channel options it
        # does not recognise, so a typo here would be silent -- tests/test_p4_client_writes.py
        # pins the exact name.
        self.channel = grpc.insecure_channel(
            grpc_addr, options=[("grpc.use_local_subchannel_pool", 1)])
        self.stub = p4runtime_pb2_grpc.P4RuntimeStub(self.channel)
        
        self.stream_out_q = queue.Queue()
        self.stream_recv_thread = None
        self.is_running = False

        # Declared up front rather than probed with hasattr, so a missing assignment is a
        # None check rather than a silently skipped branch.
        self.packet_in_callback = None   # (device_id, ingress_port, payload) -> None
        self.sample_callback = None      # (device_id, SampledPacket) -> None

        # NDTwin's own names until the factory says otherwise. See `route_binding` above and
        # bind_routes() below. [Co-developed with claude code -- Adam]
        self.bind_routes(route_binding_module.BASELINE)

        #: (unrendered entries, monotonic) of the most recent /stats/flow render of this switch,
        #: or None before the first. `switch_state` serves the count as
        #: `flow_stats.unrendered_entries`. [Co-developed with claude code -- Adam]
        self.last_flow_render = None

    # --- the route binding. [Co-developed with claude code -- Adam]

    def bind_routes(self, binding):
        """Set the binding this client writes destination routes through (None = unbound).

        🔴 TWO ATTRIBUTES, SET TOGETHER. The install-time record keys a route by
        `self.IPV4_LPM_TABLE` (FIXED-ISSUES G-13; that record and its gate,
        tests/shell/mutate_p4_rule_install_time.sh, predate roles and spell it that way), and
        the key has to be the table name read_table_entries reports for THIS switch -- the
        binding's -- or every renamed-table route renders `duration 0/0`, which reads exactly
        like the defect G-13 fixed. So a package binding shadows the class constant on this
        instance, and the baseline (or unbound) leaves the class constant in charge.
        """
        self.route_binding = binding
        if binding is not None and binding.source != route_binding_module.SOURCE_BASELINE:
            self.IPV4_LPM_TABLE = binding.table
        else:
            self.__dict__.pop("IPV4_LPM_TABLE", None)

    def _writable_route_binding(self, what):
        """The binding a destination-route write may use, or RouteWriteUnsupported (-> 501).

        Called AFTER _refuse_write in every route write: an external control plane's refusal
        comes first, and then unbound and owner `package`.
        """
        binding = self.route_binding
        if binding is None:
            raise RouteWriteUnsupported(route_binding_module.REASON_UNBOUND, self.device_id, what)
        if binding.owner != route_binding_module.OWNER_NDTWIN:
            raise RouteWriteUnsupported(route_binding_module.REASON_OWNED_BY_PACKAGE,
                                        self.device_id, what)
        return binding

    def check_route_write(self, what):
        """Raise what a destination-route write would raise before reaching the wire.

        [Co-developed with claude code -- Adam] For topology_manager.modify_flow, which must
        answer a read-only switch (ControlPlaneReadOnly -> 409) and an unbound or package-owned
        route table (RouteWriteUnsupported -> 501 with a reason) BEFORE it judges the priority a
        modify names: those refusals hold whatever priority is named. The same two calls, in
        the same order, every route write makes first.
        """
        self._refuse_write(what)
        self._writable_route_binding(what)

    def _writable_five_tuple_binding(self, what):
        """The 5-tuple writes' action names -- NDTwin's pipeline only.

        `flow_5tuple` exists in ndtwin_switch.p4 and in no exercise, and there is no 5-tuple role
        (only `roles.ipv4_route`), so a switch that is not bound to BASELINE cannot take one
        whatever its roles say.
        """
        binding = self.route_binding
        if binding is None or binding.source != route_binding_module.SOURCE_BASELINE:
            raise RouteWriteUnsupported(route_binding_module.REASON_NO_FIVE_TUPLE_ROLE,
                                        self.device_id, what)
        return binding

    # --- identity and permission. [Co-developed with claude code -- Adam] -------------------

    def _bid(self, message):
        """Stamp this client's election id onto a request. The one place that number is written.

        Returns the message so a caller can build and stamp in one expression. `high` is set
        explicitly rather than left at protobuf's zero default: an election id is a 128-bit
        number in two halves, and a client that only ever wrote the low half could never bid
        above 2**64 - 1 no matter what it was configured with.
        """
        message.election_id.high = self.election_id[0]
        message.election_id.low = self.election_id[1]
        return message

    def _refuse_write(self, what):
        """Raise unless this client is allowed to write to its switch.

        Called first in every method that puts an Update or a pipeline on the wire. `what` names
        the operation, because "read only" without the operation is not something an operator
        can act on.
        """
        if not self.arbitration:
            raise ControlPlaneReadOnly(
                f"switch {self.device_id} ({self.grpc_addr}): refusing {what} -- this fabric's "
                f"app package declares an external control plane, so the exercise's own "
                f"controller holds mastership and this proxy reads only")

    def _build_p4info(self, p4info_path):
        p4info = p4info_pb2.P4Info()
        with open(p4info_path, "r") as f:
            text_format.Merge(f.read(), p4info)
        return p4info

    def _stream_iterator(self):
        """Generator that reads from queue and yields StreamMessageRequest"""
        while self.is_running:
            try:
                # Block for a short time to allow checking is_running
                msg = self.stream_out_q.get(timeout=1.0)
                if msg is None:
                    break
                yield msg
            except queue.Empty:
                continue

    def _stream_receiver(self, stream):
        """Background thread to read StreamMessageResponse (e.g. Packet-In)"""
        try:
            for response in stream:
                if response.HasField("packet"):
                    self.handle_packet_in(response.packet)
                elif response.HasField("arbitration"):
                    # [Co-developed with claude code -- Adam]
                    # status.code 0 (OK) means this stream is the primary. A duplicate
                    # election id never even gets here -- bmv2 kills the stream, which lands
                    # in the except below -- so both refusal shapes leave the flag false.
                    self.mastership_confirmed = response.arbitration.status.code == 0
                    if self.mastership_confirmed:
                        print(f"[{self.device_id}] Received arbitration response: Mastership confirmed.")
                    else:
                        print(f"[{self.device_id}] Arbitration refused: status "
                              f"{response.arbitration.status.code} "
                              f"{response.arbitration.status.message!r}")
                else:
                    print(f"[{self.device_id}] Received unknown stream message.")
        except grpc.RpcError as e:
            if self.is_running:
                print(f"[{self.device_id}] Stream receiver error: {e.details()}")
        finally:
            # A stream that has ended holds no mastership, however it ended.
            self.mastership_confirmed = False

    def handle_packet_in(self, packet):
        """
        Routes a CPU packet to either the telemetry path or the discovery path.

        [Co-developed with claude code -- Adam]

        Telemetry samples and genuine packet-ins share this one channel, and are told apart by
        the `reason` field of packet_in_header_t rather than by inspecting the frame. They cannot
        be separate controller headers -- see the header comment in ndtwin_switch.p4.

        Sampled traffic is high-rate by design, so a sample must never reach the LLDP parser:
        that would try to read every sampled packet as a beacon and, at 1-in-256 of all traffic,
        drown discovery in work it cannot use.
        """
        # A pipeline with no `packet_in` header cannot have sent a sample, and there is no
        # numbering to read one with. Nothing is dropped silently: such a switch is never
        # registered for telemetry in the first place (main.startup), so anything arriving here
        # from it is a genuine packet-in. [Co-developed with claude code -- Adam]
        ids = self.packet_in_ids
        if ids is not None:
            sample = sample_from_packet_in(packet, ids)
            if sample is not None:
                if self.sample_callback:
                    self.sample_callback(self.device_id, sample)
                return

        ingress_port = 0
        ingress_port_id = None if ids is None else ids.ingress_port
        for meta in packet.metadata:
            if meta.metadata_id == ingress_port_id:
                ingress_port = int.from_bytes(meta.value, byteorder='big')

        if self.packet_in_callback:
            self.packet_in_callback(self.device_id, ingress_port, packet.payload)

    def send_packet_out(self, egress_port, payload):
        # A packet-out rides the arbitration stream, which an external-control-plane client
        # never opened -- and it is a write in every sense that matters: the LLDP beacon is how
        # this proxy puts frames on somebody else's fabric. [Co-developed with claude code -- Adam]
        self._refuse_write("a packet-out")
        # The two ids come from this switch's own p4info, by field name.
        # Against ndtwin_switch.p4 they resolve to 1 and 2 -- the literals that used to be
        # written here -- so the beacon on the wire is byte-identical. Against a program that
        # declares the header in another order they would not be, and a beacon whose egress port
        # lands in `_pad` is emitted, accepted and sent nowhere.
        # [Co-developed with claude code -- Adam]
        ids = self.packet_out_ids
        egress_id = ids.get("egress_port")
        if egress_id is None:
            raise TelemetryHeaderMissing(
                ["egress_port"], sorted(ids),
            )
        req = p4runtime_pb2.StreamMessageRequest()
        packet_out = req.packet
        packet_out.payload = payload

        # egress_port
        meta = packet_out.metadata.add()
        meta.metadata_id = egress_id
        meta.value = egress_port.to_bytes(2, byteorder='big')

        # _pad, when the program declares one. A header with no padding field is legal P4 and
        # sending a metadata id it does not have would be refused by PI.
        pad_id = ids.get("_pad")
        if pad_id is not None:
            meta_pad = packet_out.metadata.add()
            meta_pad.metadata_id = pad_id
            meta_pad.value = (0).to_bytes(1, byteorder='big')

        self.stream_out_q.put(req)

    def start(self, push_config=True):
        """Start the P4Runtime session and claim mastership"""
        self.is_running = True

        # [Co-developed with claude code -- Adam]
        # 🔴 An `external` fabric's controller is the primary and this client is a reader. Opening
        # a stream here would bid for mastership against it -- with an election id the package
        # chose, which either loses (useless) or WINS and takes the exercise's controller off its
        # own switch. Neither is an observation. So: no stream, no receiver thread, no
        # mastership, and every write path below raises. Reads need none of it.
        if not self.arbitration:
            print(f"[{self.device_id}] external control plane: no arbitration stream, no "
                  f"pipeline push, no writes. This client reads only.")
            return

        # 1. Open Stream and claim mastership
        req = p4runtime_pb2.StreamMessageRequest()
        req.arbitration.device_id = self.device_id
        self._bid(req.arbitration)
        self.stream_out_q.put(req)
        
        self.stream = self.stub.StreamChannel(self._stream_iterator())
        
        # Start receiver thread
        self.stream_recv_thread = threading.Thread(target=self._stream_receiver, args=(self.stream,))
        self.stream_recv_thread.daemon = True
        self.stream_recv_thread.start()
        
        # 2. Push pipeline config if provided
        if push_config:
            import time
            time.sleep(1.0)
            if self.json_path:
                self.set_forwarding_pipeline_config()

            # Only when we pushed the pipeline ourselves. The clone session lives in the
            # pipeline's PRE, so bmv2 rejects it with FAILED_PRECONDITION ("No forwarding
            # pipeline config set for this device") if no pipeline is loaded yet.
            #
            # [Co-developed with claude code -- Adam]
            # This used to sit outside the branch, which broke the one caller that matters:
            # main.py starts every switch with push_config=False so it can batch the pipeline
            # pushes, so every clone session was attempted before any pipeline existed and all
            # ten failed. When push_config is False the caller owns the ordering and must call
            # write_clone_session() itself after pushing -- main.py does, in its telemetry
            # setup.
            self.write_clone_session()

    def stop(self):
        self.is_running = False
        self.stream_out_q.put(None)
        if self.stream_recv_thread:
            self.stream_recv_thread.join(timeout=2.0)
        self.channel.close()

    @property
    def stream_alive(self) -> bool:
        """
        Whether the P4Runtime stream to this switch is still up.

        [Co-developed with claude code -- Adam]
        _stream_receiver's `for response in stream` raises grpc.RpcError when the switch goes away,
        and the thread then returns, so a dead thread means a broken stream. Corroborating evidence
        only -- it is not proof the switch is gone, because the thread also exits on a normal stop().
        """
        if not self.is_running:
            return False
        return self.stream_recv_thread is not None and self.stream_recv_thread.is_alive()

    def probe(self, timeout_s: float = 2.0) -> dict:
        """
        Round-trips one real P4Runtime RPC and reports whether the switch answered.

        [Co-developed with claude code -- Adam]
        This is the only signal that actually proves a bmv2 process is alive and serving. The
        alternatives were both weaker: grpc's channel connectivity state sits in IDLE until
        something forces a connection, so a switch killed while idle still reads as healthy, and it
        is only reachable through a private attribute; and the stream receiver thread exits on a
        clean stop() too, so it cannot tell "gone" from "shut down".

        GetForwardingPipelineConfig with COOKIE_ONLY is the cheapest request in P4Runtime -- it
        returns a single 64-bit cookie, no p4info and no device config. A bmv2 with a pipeline
        answers it; one with no pipeline pushed answers FAILED_PRECONDITION ("No forwarding
        pipeline config set for this device"), which lands below as ok False, the same value as
        a dead process, told apart only by `detail` (measured 2026-10-04 on stock and bmv2-fast
        simple_switch_grpc).

        @return {"ok": bool, "detail": str}. `detail` carries the gRPC status *name* as well as its
                details string, because bmv2 returns an empty details() for some failures and a
                report of "" is unactionable -- that already happened once with a clone session.
        """
        req = p4runtime_pb2.GetForwardingPipelineConfigRequest()
        req.device_id = self.device_id
        req.response_type = p4runtime_pb2.GetForwardingPipelineConfigRequest.COOKIE_ONLY
        try:
            self.stub.GetForwardingPipelineConfig(req, timeout=timeout_s)
            return {"ok": True, "detail": "answered GetForwardingPipelineConfig"}
        except grpc.RpcError as e:
            code = e.code().name if e.code() is not None else "UNKNOWN"
            details = e.details() or "(no details)"
            return {"ok": False, "detail": f"{code}: {details}"}
        except Exception as e:  # noqa: BLE001 -- a probe must never take the caller down
            return {"ok": False, "detail": f"{type(e).__name__}: {e}"}

    def read_pipeline_cookie(self, timeout_s: float = RPC_TIMEOUT_S):
        """
        The cookie of the pipeline this switch runs, or None when its pipeline carries none.

        [Co-developed with claude code -- Adam]
        One GetForwardingPipelineConfig with COOKIE_ONLY, the RPC `probe` sends. Raises what the
        RPC raises: a bmv2 that has been pushed no pipeline answers FAILED_PRECONDITION (a fresh
        process, whether or not its command line named a JSON), and a switch
        that is not there fails the RPC. `main.startup`'s step 0 reads either as "cannot confirm
        this fabric". Works on an external client too: it is a read, and it needs no mastership.
        The timeout is one write's (`RPC_TIMEOUT_S`), not the probe's 2 s: a false "did not
        answer" here sets the switch's journal aside for good, where a probe's is transient.
        """
        req = p4runtime_pb2.GetForwardingPipelineConfigRequest()
        req.device_id = self.device_id
        req.response_type = p4runtime_pb2.GetForwardingPipelineConfigRequest.COOKIE_ONLY
        reply = self.stub.GetForwardingPipelineConfig(req, timeout=timeout_s)
        if not reply.config.HasField("cookie"):
            return None
        return int(reply.config.cookie.cookie)

    def set_forwarding_pipeline_config(self):
        # 🔴 The single most destructive call in this class: it empties every table on the switch
        # (KNOWN-ISSUES A-4c). Against a fabric whose controller is somebody else's, that would
        # delete the exercise's entire forwarding state and report success.
        # [Co-developed with claude code -- Adam]
        self._refuse_write("a pipeline push")
        print(f"[{self.device_id}] Setting Forwarding Pipeline Config...")
        req = p4runtime_pb2.SetForwardingPipelineConfigRequest()
        req.device_id = self.device_id
        self._bid(req)
        req.action = p4runtime_pb2.SetForwardingPipelineConfigRequest.VERIFY_AND_COMMIT
        with open(self.json_path, "rb") as f:
            req.config.p4_device_config = f.read()
        req.config.p4info.CopyFrom(self.p4info)
        if self.pipeline_cookie is not None:
            req.config.cookie.cookie = int(self.pipeline_cookie)
        # [Co-developed with claude code -- Adam] See `pipeline_push_epoch`.
        self.pipeline_push_epoch += 1
        try:
            self.stub.SetForwardingPipelineConfig(req, timeout=RPC_TIMEOUT_S)
        except Exception as exc:
            # [Co-developed with claude code -- Adam]
            # Raised unchanged. A push that raised may still have emptied the tables, unless
            # its status is taken to say the switch refused it untouched (PUSH_REFUSED_STATUSES
            # in rule_install_times). Then no date from before it may be served: the record drops
            # them and stays incomplete until a push lands.
            why = push_void_reason(exc)
            if why is not None:
                self.rule_install_times.void(why)
            raise
        finally:
            self.pipeline_push_epoch += 1
        # [Co-developed with claude code -- Adam]
        # AFTER the RPC, never before. This line is the only record that every table entry on
        # this switch just ceased to exist (KNOWN-ISSUES A-4c); stamping it ahead of the call
        # would report a wipe for a push that was refused, and a refused push is the ordinary
        # case startup() already handles per switch. Surfaced by TopologyManager.switch_liveness
        # on GET /p4/switch_state, which the kernel already polls once a second.
        self.table_generation = boot_identity.new_table_generation()
        self.pipeline_commits += 1
        # [Co-developed with claude code -- Adam]
        # Every entry this record described has just ceased to exist, so every stamp in it is
        # now describing a rule that is not on the switch. install_initial_routes refills the
        # bring-up paths straight afterwards and re-stamps what it writes; anything it does not
        # rewrite must come back as "age unknown", not as the age of the rule the wipe removed.
        # Alongside table_generation, and after the RPC for the same reason: a refused push
        # destroyed nothing. FIXED-ISSUES G-13, KNOWN-ISSUES A-4c.
        self.rule_install_times.clear()
        # And the row count that record is reported against. The last read counted rows in a
        # table that no longer exists, so keeping it would pair a freshly emptied `rules_timed`
        # with the old table's `rules_total` and read as "this proxy dated none of the 40 rules
        # on this switch" -- a sentence about forty rules that are gone. Back to None, which is
        # "nobody has counted since the wipe", until the next read counts.
        self._last_table_read = None

    # [Co-developed with claude code -- Adam]
    def write_clone_session(self, session_id=SAMPLE_SESSION_ID, egress_port=CPU_PORT,
                            replicas=None):
        """
        Programs the PRE clone session the pipeline samples into.

        Without this, `clone_preserving_field_list` targets a session that does not exist and
        bmv2 drops the copy without an error anywhere -- the pipeline looks correct, the proxy
        looks correct, and no telemetry ever appears. So this is a hard failure, not a warning.

        Falls back to MODIFY when INSERT fails, so a proxy restart against live switches
        reconfigures the session instead of refusing to start.

        DELETE-first, then INSERT, then a settle pair (DELETE+INSERT again) once the
        session is registered -- the settle pair is what actually heals a warm fabric,
        see below.

        Measured live (2026-08-16): a proxy restart re-pushes the
        pipeline, and after that commit the P4Runtime server's clone-session bookkeeping is
        empty while the target's PRE state (multicast group 0x8000+session behind the
        session) survives from the previous proxy generation. The restart's INSERT then
        "succeeds" and *appends* another CPU-port replica to the surviving group -- every
        switch ended with mgid 33018 carrying two identical port-255 nodes, every sampled
        packet was cloned twice, and every twin rate and link-usage figure doubled,
        uniformly and silently (veth reconciliation caught it: twin/veth ~2.0 on all 22
        active edges). A third restart, with this DELETE in place, went 2 -> 3: the
        leading DELETE lands on the emptied bookkeeping (UNKNOWN with empty details --
        the raw-client repro's capture; this docstring first said NOT_FOUND, an inference,
        because the best-effort swallow below never logged the code) and never touches
        the orphaned group.

        The way out came from the same repro's diagnostic phase: a DELETE issued while
        the bookkeeping *does* hold the session destroys the whole backing multicast
        group, orphaned replicas included. After a successful registration the bookkeeping
        always holds the session -- so the settle pair below (DELETE, then INSERT again)
        collapses whatever the group accumulated across any number of pipeline re-commits
        back to exactly one replica, on every success path. Raw phases A-E: 1 node ->
        control unchanged -> 2 -> 3 -> 0 on that one delete.

        **Operational note: with the settle pair in place a proxy restart against a warm
        fabric converges back to a single replica (validated live 2026-08-16: probe-stacked
        group healed by a plain stack start). Restarting the fabric together with the
        proxy remains good hygiene -- it also clears table state -- but is no longer what
        keeps telemetry single.** The veth-vs-twin reconciliation harness is what catches
        this shape; absolute rates alone just look "busier".

        The MODIFY fallback stays, for the path where DELETE+INSERT still fails: without a
        pipeline re-push the server *does* remember the session, and that INSERT returns
        **UNKNOWN with an empty details string**, not ALREADY_EXISTS -- measured 2026-08-13
        (C9) -- so a code-specific check would silently never fire. MODIFY on the same
        session then replaces its config. Nothing is masked by being less specific: a
        genuine failure fails the MODIFY too and is reported.

        `Replica.port_kind` is a oneof: `egress_port` is the uint32 form and `port` a
        bytestring. Only one may be set. class_of_service must stay 0 -- PI rejects anything
        else as unsupported. packet_length_bytes 0 means no truncation on the switch; the
        emitter truncates instead, since it is the side with tests covering it.

        [Co-developed with claude code -- Adam]
        `replicas` is for a package that ships its own `clone_session_entries`
        -- flowcache's controller programs session 57 with its own replica list, and an exercise
        that declared two of them would otherwise get one. 🔴 ITS DEFAULT IS THE OLD BEHAVIOUR
        SPELLED OUT: `None` means exactly `[{"egress_port": egress_port, "instance": 1}]`, so a
        fabric with no package puts byte-identical WriteRequests on the wire -- which is what
        `test_clone_session.py` asserts field by field and what makes this an addition rather
        than a change.
        """
        self._refuse_write("a clone session write")

        wanted = ([{"egress_port": egress_port, "instance": 1}] if replicas is None
                  else [dict(r) for r in replicas])
        # What the log line says this session replicates to. Taken from `wanted` rather than
        # from `egress_port`, which is only the DEFAULT replica's port: a package session
        # printed as "-> port 255" while it actually replicates to 510 is a log line that
        # contradicts the switch. [Co-developed with claude code -- Adam]
        where = ", ".join(str(spec["egress_port"]) for spec in wanted) or "(no replica)"

        def build(update_type):
            req = p4runtime_pb2.WriteRequest()
            req.device_id = self.device_id
            self._bid(req)
            update = req.updates.add()
            update.type = update_type
            session = update.entity.packet_replication_engine_entry.clone_session_entry
            session.session_id = session_id
            session.class_of_service = 0
            session.packet_length_bytes = 0
            for spec in wanted:
                replica = session.replicas.add()
                replica.egress_port = int(spec["egress_port"])
                replica.instance = int(spec.get("instance", 1))
            return req

        try:
            # Best-effort reset: a leftover session from an earlier proxy generation must go,
            # or the INSERT below appends a second replica to it (see the docstring). A
            # missing session makes this DELETE fail, which is the normal first-boot case.
            self.stub.Write(build(p4runtime_pb2.Update.DELETE), timeout=RPC_TIMEOUT_S)
        except grpc.RpcError:
            pass

        try:
            self.stub.Write(build(p4runtime_pb2.Update.INSERT), timeout=RPC_TIMEOUT_S)
            print(f"[{self.device_id}] Clone session {session_id} -> port {where} installed")
        except grpc.RpcError as insert_error:
            # Any INSERT failure, not just ALREADY_EXISTS -- see the docstring. bmv2 reports a
            # duplicate session as UNKNOWN with empty details, so a code-specific check silently
            # never fired.
            try:
                self.stub.Write(build(p4runtime_pb2.Update.MODIFY), timeout=RPC_TIMEOUT_S)
                print(f"[{self.device_id}] Clone session {session_id} already present, updated "
                      f"(INSERT said {insert_error.code().name})")
            except grpc.RpcError as modify_error:
                # Both failed, so this is a real problem. The status code goes in the message,
                # not just details(): bmv2 returns some failures with an empty details() string,
                # leaving nothing to diagnose from. PERMISSION_DENIED usually means this client
                # never won mastership -- e.g. another controller is attached with the same
                # election_id.
                print(f"[{self.device_id}] Clone session {session_id} could not be programmed: "
                      f"INSERT {insert_error.code().name}: {insert_error.details()} / "
                      f"MODIFY {modify_error.code().name}: {modify_error.details()} "
                      f"-- no telemetry samples will be produced by this switch")
                return False

        # The settle pair. The session is registered now, so this DELETE is the one that
        # reaches the backing group (phase E) -- it tears down every replica the group
        # accumulated, and the INSERT rebuilds it with exactly one. Unconditional on both
        # success paths above: on a cold fabric it is a cheap rebuild of a fresh group, on
        # a warm one it is the heal. A failure here is a real failure -- reporting True
        # would hand back a session that may multiply every sample, which is the exact lie
        # the reconciliation harness had to catch once already.
        try:
            self.stub.Write(build(p4runtime_pb2.Update.DELETE), timeout=RPC_TIMEOUT_S)
            self.stub.Write(build(p4runtime_pb2.Update.INSERT), timeout=RPC_TIMEOUT_S)
            return True
        except grpc.RpcError as settle_error:
            print(f"[{self.device_id}] Clone session {session_id} settle failed "
                  f"({settle_error.code().name}: {settle_error.details()}) -- the session "
                  f"may hold stacked replicas and multiply every sample from this switch")
            return False

    # [Co-developed with claude code -- Adam]
    #: A multicast group id of 0 is not a group. P4Runtime reserves it (a `mcast_grp` of 0 in
    #: bmv2 means "do not multicast"), so an entry that asks for it is a package bug that the
    #: switch would answer with INVALID_ARGUMENT -- refused here instead, where the message can
    #: say which entry.
    MULTICAST_GROUP_ID_MIN = 1

    def write_multicast_group(self, group_id, replicas, op="insert"):
        """
        Programs one PRE multicast group: `mcast_grp` N replicates to these (port, instance)s.

        [Co-developed with claude code -- Adam]
        tutorials' `multicast` exercise declares its group in the runtime
        file (`multicast_group_entries`) and its program then sets `standard_metadata.mcast_grp`;
        without the group the packet is dropped by the PRE with nothing logged -- the exercise's
        h1 simply cannot reach h2/h3/h4 and every table entry reads correct.

        `replicas` is the tutorials shape: `[{"egress_port": 2, "instance": 1}, ...]`.
        `instance` defaults to 1 rather than 0, because two replicas to the same port with the
        same instance id are the same replica and the second is silently not added -- which is
        how a group of four becomes a group of three with no error.

        Returns True on success, False on a refusal that was reported. Raises
        `TableEntryInvalid` for a group this proxy will not ask for at all: an id below
        MULTICAST_GROUP_ID_MIN, an empty replica list, a port that is not a number. Those are
        400s at the route, and none of them reaches the switch.

        🔴 THE INSERT/MODIFY FALLBACK IS write_clone_session'S, FOR write_clone_session'S REASON,
        and not the general "retry the other verb" this file refuses elsewhere. bmv2 answers a
        duplicate PRE object with **UNKNOWN and an empty details string** rather than
        ALREADY_EXISTS (measured 2026-08-13, C9), so a code-specific check silently never fires;
        the MODIFY that follows replaces the group's replica list, and a genuine failure fails
        it too and is reported. What is deliberately NOT copied is the clone session's
        DELETE-first settle pair: that exists because a clone session's backing group survives a
        pipeline re-push and accumulates a replica per proxy restart (measured
        2026-08-16), and MODIFY on a multicast group REPLACES the
        replica list outright rather than appending to it, so the stacking shape cannot arise.
        """
        self._refuse_write("a multicast group write")

        verb = str(op or "insert").lower()
        if verb not in ("insert", "modify", "delete"):
            raise TableEntryInvalid(
                f"multicast group op {op!r} is not one of insert, modify, delete")

        try:
            gid = int(group_id)
        except (TypeError, ValueError):
            raise TableEntryInvalid(
                f"multicast_group_id {group_id!r} is not an integer")
        if isinstance(group_id, bool) or gid < self.MULTICAST_GROUP_ID_MIN:
            raise TableEntryInvalid(
                f"multicast_group_id {group_id!r} is not a group: P4Runtime numbers groups from "
                f"{self.MULTICAST_GROUP_ID_MIN}, and 0 means 'do not multicast'")

        wanted = []
        for index, spec in enumerate(replicas or ()):
            if not isinstance(spec, dict):
                raise TableEntryInvalid(
                    f"replica {index} of multicast group {gid} is {spec!r}, not an object with "
                    f"an egress_port")
            if "egress_port" not in spec:
                raise TableEntryInvalid(
                    f"replica {index} of multicast group {gid} names no egress_port")
            port, instance = spec.get("egress_port"), spec.get("instance", 1)
            for label, value in (("egress_port", port), ("instance", instance)):
                if isinstance(value, bool) or not isinstance(value, int):
                    raise TableEntryInvalid(
                        f"replica {index} of multicast group {gid} has {label}={value!r}, which "
                        f"is not a port number")
                if value < 0:
                    raise TableEntryInvalid(
                        f"replica {index} of multicast group {gid} has {label}={value}; "
                        f"P4Runtime ports and instances are unsigned")
            wanted.append((port, instance))

        # A DELETE names the group and nothing else -- P4Runtime identifies the entity by its id
        # -- but an INSERT or MODIFY with no replicas is a group that replicates to nowhere,
        # which forwards exactly as much as no group at all and is far harder to notice.
        if not wanted and verb != "delete":
            raise TableEntryInvalid(
                f"multicast group {gid} declares no replicas; a group that replicates to nothing "
                f"drops every packet sent to it, which reads as a forwarding bug rather than as "
                f"an empty group")

        duplicates = sorted({pair for pair in wanted if wanted.count(pair) > 1})
        if duplicates:
            # Two replicas with the same (port, instance) are ONE replica to the PRE. The second
            # is not rejected, it is absorbed -- so a group of four ports declared with a
            # copy-pasted instance id becomes a group of one and every host but the first stops
            # receiving, with no error anywhere.
            raise TableEntryInvalid(
                f"multicast group {gid} declares the same (egress_port, instance) twice "
                f"{duplicates}: the PRE would hold one replica, not two, and the packets nobody "
                f"receives would look like a forwarding fault")

        def build(update_type):
            req = p4runtime_pb2.WriteRequest()
            req.device_id = self.device_id
            self._bid(req)
            update = req.updates.add()
            update.type = update_type
            group = update.entity.packet_replication_engine_entry.multicast_group_entry
            group.multicast_group_id = gid
            for port, instance in wanted:
                replica = group.replicas.add()
                replica.egress_port = port
                replica.instance = instance
            return req

        if verb == "delete":
            try:
                self.stub.Write(build(p4runtime_pb2.Update.DELETE), timeout=RPC_TIMEOUT_S)
                print(f"[{self.device_id}] Multicast group {gid} deleted")
                return True
            except grpc.RpcError as delete_error:
                print(f"[{self.device_id}] Multicast group {gid} could not be deleted: "
                      f"DELETE {delete_error.code().name}: {delete_error.details()}")
                return False

        first = (p4runtime_pb2.Update.INSERT if verb == "insert"
                 else p4runtime_pb2.Update.MODIFY)
        try:
            self.stub.Write(build(first), timeout=RPC_TIMEOUT_S)
            print(f"[{self.device_id}] Multicast group {gid} -> "
                  f"{[p for p, _i in wanted]} installed")
            return True
        except grpc.RpcError as first_error:
            if verb != "insert":
                print(f"[{self.device_id}] Multicast group {gid} could not be modified: "
                      f"MODIFY {first_error.code().name}: {first_error.details()} -- the group "
                      f"on the switch is whatever was there before")
                return False
            try:
                self.stub.Write(build(p4runtime_pb2.Update.MODIFY), timeout=RPC_TIMEOUT_S)
                print(f"[{self.device_id}] Multicast group {gid} already present, updated "
                      f"(INSERT said {first_error.code().name})")
                return True
            except grpc.RpcError as modify_error:
                print(f"[{self.device_id}] Multicast group {gid} could not be programmed: "
                      f"INSERT {first_error.code().name}: {first_error.details()} / "
                      f"MODIFY {modify_error.code().name}: {modify_error.details()} "
                      f"-- packets sent to this group will be dropped by the PRE")
                return False

    # --- Helper methods for lookups ---
    def _get_table_id(self, name):
        for table in self.p4info.tables:
            if table.preamble.name == name: return table.preamble.id
        raise KeyError(f"Table {name} not found")

    def _get_action_id(self, name):
        for action in self.p4info.actions:
            if action.preamble.name == name: return action.preamble.id
        raise KeyError(f"Action {name} not found")

    def _get_match_field_id(self, table_name, match_name):
        for table in self.p4info.tables:
            if table.preamble.name == table_name:
                for match in table.match_fields:
                    if match.name == match_name: return match.id
        raise KeyError(f"Match field {match_name} not found")

    def _get_action_param_id(self, action_name, param_name):
        for action in self.p4info.actions:
            if action.preamble.name == action_name:
                for param in action.params:
                    if param.name == param_name: return param.id
        raise KeyError(f"Action parameter {param_name} not found")

    # --- the generic writer's lookups. [Co-developed with claude code -- Adam] -----------
    #
    # Separate from the four above, which return an id and accept the fully-qualified
    # `preamble.name` only. These return the DESCRIPTOR, because the generic writer needs the
    # bitwidth and the match type as well as the id, and they accept the `alias` too: tutorials'
    # runtime files and its own p4info helper look names up both ways
    # (`p4runtime_lib/helper.py` tries name then alias), so a package written against that
    # helper would be refused here for a spelling its own toolchain accepts. The four above are
    # left exactly as they were -- they are on the baseline write paths, and package support changes
    # nothing a fabric without a package does.

    def _table_by_name(self, name):
        for table in self.p4info.tables:
            if name in (table.preamble.name, table.preamble.alias):
                return table
        raise KeyError(
            f"table {name!r} is not in the pipeline switch {self.device_id} is running "
            f"({len(self.p4info.tables)} tables: "
            f"{sorted(t.preamble.name for t in self.p4info.tables)[:6]})")

    def _action_by_name(self, name):
        for action in self.p4info.actions:
            if name in (action.preamble.name, action.preamble.alias):
                return action
        raise KeyError(
            f"action {name!r} is not in the pipeline switch {self.device_id} is running")

    @staticmethod
    def _match_field_by_name(table, name):
        for field in table.match_fields:
            if field.name == name:
                return field
        raise KeyError(
            f"{table.preamble.name} has no match field {name!r} "
            f"(it matches on {[f.name for f in table.match_fields]})")

    @staticmethod
    def _action_param_by_name(action, name):
        for param in action.params:
            if param.name == name:
                return param
        raise KeyError(
            f"action {action.preamble.name} has no parameter {name!r} "
            f"(it takes {[p.name for p in action.params]})")

    @staticmethod
    def _match_type_name(field):
        """The p4info's own name for this field's match type.

        [Co-developed with claude code -- Adam]
        🔴 Read out of the generated enum, never transcribed. The values are NOT 0..n --
        P4Runtime skips 1 (UNSPECIFIED=0, EXACT=2, LPM=3, TERNARY=4, RANGE=5, OPTIONAL=6) --
        so a hand-written table would put every entry one match type off, and an lpm written
        as an exact match is a /32 rule that forwards one address and blackholes the subnet.
        """
        return p4info_pb2.MatchField.MatchType.Name(field.match_type)

    def table_honours_priority(self, table):
        """
        Whether an entry's priority selects anything in this table.

        [Co-developed with claude code -- Adam]
        Only a table with a ternary, range or optional field has a priority column; on an
        exact/lpm table P4Runtime's priority is not part of the entry's identity, so every
        priority names the same entry. `_refuse_unhonourable_priority` in api_routes.py makes
        the same distinction for the OpenFlow-shaped endpoints, and made it after a live
        measurement (2026-09-03): a modify at a priority that had never existed rewrote the
        entry that was there and answered 200.

        Defined by what the table HAS (match_shape.table_has_priority_column), not by what this
        writer cannot build: the earlier "any field outside BUILDABLE_MATCH_TYPES" answered True
        only because ternary was unbuildable, and would have answered False for every table the
        day the writer learned to build it.
        """
        return match_shape.table_has_priority_column(
            self._match_type_name(f) for f in table.match_fields)

    def build_table_entry(self, spec):
        """
        `(TableEntry, {field name: match type})` for one tutorials-shaped entry.

        [Co-developed with claude code -- Adam]
        `spec` is one element of a `sX-runtime.json` `table_entries` list, plus the optional
        `priority` and `default_action` those files already use:

            {"table": "MyIngress.ipv4_lpm",
             "match": {"hdr.ipv4.dstAddr": ["10.0.1.1", 32]},
             "action_name": "MyIngress.ipv4_forward",
             "action_params": {"dstAddr": "08:00:00:00:01:11", "port": 1}}

        Every name is resolved against THIS switch's p4info, and every shape decision is made
        from the p4info's declared match type rather than from the value's shape. Guessing from
        the value is what tools/p4_exercise/preflight.py has to do -- it has the entries file and
        not necessarily the pipeline -- and it is a guess: `[v, 32]` is an lpm entry on one table
        and a ternary value/mask pair on another, and the two mean different traffic.

        How each match type is written (match_shape.shape_field holds the rules):

            EXACT     a plain value, or a one-element list
            LPM       [value, prefix_len]
            TERNARY   [value, mask]
            RANGE     [low, high]
            OPTIONAL  a plain value, or a one-element list

        A TERNARY, RANGE, OPTIONAL or LPM field that is left out is "don't care". A table with a
        TERNARY, RANGE or OPTIONAL field also has a priority, which every insert, modify and
        delete must name.

        [Co-developed with claude code -- Adam]
        `idle_timeout_ns`, optional, is the entry's idle timeout in nanoseconds (0: none), for a
        table the program declares with `support_timeout = true` (p4info `idle_timeout_behavior`
        NOTIFY_CONTROL). It has to be sent on a modify too: bmv2 clears an entry's timeout on a
        MODIFY that does not carry one (measured on bmv2 1.15.5, 2026-10-30), so an entry read back
        and sent as a modify keeps its timeout only because GET /p4/table_entry returns it. On a
        table without timeout support, or on a default entry, which matches nothing and so never
        goes idle, a non-zero one is refused.

        Puts nothing on the wire. Everything that can be refused is refused here, so that
        `write_table_entry` reaches `stub.Write` only for an entry this pipeline can represent.
        """
        if not isinstance(spec, dict):
            raise TableEntryInvalid(
                f"a table entry must be an object, got {type(spec).__name__}")
        table_name = spec.get("table")
        if not isinstance(table_name, str) or not table_name:
            raise TableEntryInvalid("a table entry must name its 'table'")
        table = self._table_by_name(table_name)

        match = spec.get("match") or {}
        if not isinstance(match, dict):
            raise TableEntryInvalid(
                f"{table_name}: 'match' must be an object of field name -> value, got "
                f"{type(match).__name__}")
        default_action = spec.get("default_action", False)
        if not isinstance(default_action, bool):
            raise TableEntryInvalid(
                f"{table_name}: 'default_action' must be true or false, got "
                f"{default_action!r}")
        if default_action and match:
            # A default action is what the table does when NOTHING matched. An entry that is
            # both is two different rules, and P4Runtime answers the contradiction with an
            # opaque INVALID_ARGUMENT from the switch rather than naming it.
            raise TableEntryInvalid(
                f"{table_name}: a default action has no match -- it is what the table does when "
                f"no entry matched. This one names {sorted(match)}")

        entry = p4runtime_pb2.TableEntry()
        entry.table_id = table.preamble.id
        entry.is_default_action = default_action

        # Resolve every name against the p4info first (a name this table does not have is a
        # 404, and it is reported before any value is looked at), then hand the values to the
        # one shape check that pre-flight shares (match_shape.py).
        kinds = [self._match_type_name(f) for f in table.match_fields]
        fields = [(f.name, kind, f.bitwidth) for f, kind in zip(table.match_fields, kinds)]
        resolved = {}
        for field_name in match:
            field = self._match_field_by_name(table, field_name)
            resolved[field.name] = match[field_name]
        shaped = match_shape.shape_match(table.preamble.name, fields, resolved,
                                         is_default=default_action)

        match_types = {}
        for field_name, wire in shaped.items():
            field = self._match_field_by_name(table, field_name)
            kind = wire[0]
            match_types[field.name] = kind
            m = entry.match.add()
            m.field_id = field.id
            if kind == "EXACT":
                m.exact.value = wire[1]
            elif kind == "LPM":
                m.lpm.value = wire[1]
                m.lpm.prefix_len = wire[2]
            elif kind == "TERNARY":
                m.ternary.value = wire[1]
                m.ternary.mask = wire[2]
            elif kind == "RANGE":
                m.range.low = wire[1]
                m.range.high = wire[2]
            else:  # OPTIONAL
                m.optional.value = wire[1]

        action_name = spec.get("action_name")
        if action_name is not None:
            if not isinstance(action_name, str) or not action_name:
                raise TableEntryInvalid(
                    f"{table_name}: 'action_name' must be a non-empty string")
            action = self._action_by_name(action_name)
            params = spec.get("action_params") or {}
            if not isinstance(params, dict):
                raise TableEntryInvalid(
                    f"{table_name}: 'action_params' must be an object, got "
                    f"{type(params).__name__}")
            missing = [p.name for p in action.params if p.name not in params]
            if missing:
                # Not defaulted to zero. bmv2 accepts an action with a missing parameter as
                # whatever that parameter's zero means -- port 0, MAC 00:00:00:00:00:00 -- and
                # forwards accordingly, which is a rule that drops traffic while reporting
                # success.
                raise TableEntryInvalid(
                    f"{action.preamble.name} takes {[p.name for p in action.params]} and this "
                    f"entry omits {missing}; an omitted parameter would be written as zero")
            built = entry.action.action
            built.action_id = action.preamble.id
            for name in params:
                param = self._action_param_by_name(action, name)
                written = built.params.add()
                written.param_id = param.id
                written.value = encode_value(params[name], param.bitwidth)

        priority = match_shape.shape_priority(table.preamble.name, kinds,
                                              spec.get("priority"), is_default=default_action)
        if priority:
            entry.priority = priority

        idle = self._idle_timeout(table, spec.get("idle_timeout_ns"), default_action)
        if idle:
            entry.idle_timeout_ns = idle

        return entry, match_types

    #: The largest idle timeout the protobuf's int64 holds. [Co-developed with claude code -- Adam]
    IDLE_TIMEOUT_NS_MAX = (1 << 63) - 1
    #: What may follow the "0x" of an idle timeout given as a string.
    #: [Co-developed with claude code -- Adam]
    HEX_DIGITS = frozenset("0123456789abcdefABCDEF")

    @staticmethod
    def _idle_timeout_as_json(idle):
        """An idle timeout as GET gives it: an integer below 2^53, a "0x..." string from there on
        (about 104 days). The cut is match_shape.JSON_EXACT_INT_BITS, as in
        match_shape.render_value, but taken by value: render_value chooses the form by the
        field's width, and an idle timeout has no width short of the protobuf's int64.
        [Co-developed with claude code -- Adam]"""
        if idle >= 1 << match_shape.JSON_EXACT_INT_BITS:
            return f"0x{idle:x}"
        return idle

    @staticmethod
    def table_ages_entries(table):
        """Whether `table` (a p4info Table) keeps an idle timeout per entry: the program declared
        it `support_timeout = true`. [Co-developed with claude code -- Adam]"""
        return table.idle_timeout_behavior != p4info_pb2.Table.NO_TIMEOUT

    def _idle_timeout(self, table, idle, is_default):
        """The `idle_timeout_ns` an entry may carry on this table, as the int for the wire (0 for
        none), or TableEntryInvalid. [Co-developed with claude code -- Adam]"""
        where = table.preamble.name
        if idle is None:
            return 0
        if isinstance(idle, str) and idle[:2].lower() == "0x":
            # The form GET gives a value at or above 2^53, which a JSON number cannot carry
            # exactly through every reader (match_shape.JSON_EXACT_INT_BITS). Only hex digits
            # after the "0x": int(_, 16) alone also takes "0x1_0", "0x 10", "0x+1" and "0x0x10".
            digits = idle[2:]
            if not digits or not all(c in self.HEX_DIGITS for c in digits):
                raise TableEntryInvalid(
                    f"{where}: 'idle_timeout_ns' {idle!r} is not a hexadecimal number")
            idle = int(digits, 16)
        if isinstance(idle, bool) or not isinstance(idle, int):
            raise TableEntryInvalid(
                f"{where}: 'idle_timeout_ns' must be an integer number of nanoseconds, or a "
                f"\"0x...\" string, got {idle!r}")
        if not 0 <= idle <= self.IDLE_TIMEOUT_NS_MAX:
            raise TableEntryInvalid(
                f"{where}: 'idle_timeout_ns' {idle} is outside 0..{self.IDLE_TIMEOUT_NS_MAX}")
        if idle and not self.table_ages_entries(table):
            raise TableEntryInvalid(
                f"{where} keeps no idle timeout: the program does not declare it with "
                f"support_timeout = true, so the switch has nowhere to put "
                f"idle_timeout_ns {idle}. Leave the key out.")
        if idle and is_default:
            raise TableEntryInvalid(
                f"{where}: a default entry matches nothing, so it never goes idle and takes no "
                f"idle_timeout_ns (got {idle})")
        return idle

    def _match_as_dict(self, table_id, match):
        """A repeated FieldMatch as `{field name: {"type": ..., ...}}` -- the ONE place that
        spells it.

        [Co-developed with claude code -- Adam]
        `read_table_entries` (what the switch holds) and `_built_entry_match` (what this client
        just wrote) both call this. They used to carry a copy each, the write side's knew only
        exact and lpm, and an entry with any other field was recorded under a key its own
        flow-stats row never looked up.
        """
        out = {}
        for m in match:
            name = self._match_field_name(table_id, m.field_id)
            if m.HasField("exact"):
                out[name] = {"type": "exact", "value": m.exact.value}
            elif m.HasField("lpm"):
                out[name] = {"type": "lpm", "value": m.lpm.value,
                             "prefix_len": m.lpm.prefix_len}
            elif m.HasField("ternary"):
                out[name] = {"type": "ternary", "value": m.ternary.value,
                             "mask": m.ternary.mask}
            elif m.HasField("range"):
                out[name] = {"type": "range", "low": m.range.low, "high": m.range.high}
            elif m.HasField("optional"):
                out[name] = {"type": "optional", "value": m.optional.value}
        return out

    def _built_entry_match(self, entry):
        """The match of an entry this client just built, in `read_table_entries`' shape.

        The install-time record is keyed by that shape on both sides (see the note above
        insert_5tuple_rule): a second spelling would mean every lookup misses, every rule
        reports duration 0/0, and the result is indistinguishable from FIXED-ISSUES G-13
        being unfixed. [Co-developed with claude code -- Adam]
        """
        return self._match_as_dict(entry.table_id, entry.match)

    def table_owned_by_ndtwin(self, table):
        """
        Whether `table` (a p4info Table) belongs to NDTwin on this switch.

        [Co-developed with claude code -- Adam]
        Three answers, decided by the binding `main.build_p4_client` resolved for this switch:

          * NDTwin's own pipeline (`BASELINE`)   -> EVERY table is NDTwin's;
          * a foreign pipeline whose package binds `roles.ipv4_route` with owner `ndtwin`
                                                  -> exactly that table;
          * owner `package`, or no roles at all  -> none: the author owns what the author wrote.

        The table is compared by its full name, which is what `route_binding.resolve` stores.
        """
        binding = self.route_binding
        if binding is None:
            return False
        if binding.source == route_binding_module.SOURCE_BASELINE:
            return True
        return (binding.owner == route_binding_module.OWNER_NDTWIN
                and binding.table in (table.preamble.name, table.preamble.alias))

    def _refuse_owned_table(self, spec, op, source):
        """Raise TableOwnedByNDTwin unless `spec` may be written into the table it names.

        [Co-developed with claude code -- Adam]
        Runs after `_refuse_write` (an external control plane's refusal keeps precedence) and
        before anything is built: a table that cannot be resolved here is left for
        `build_table_entry`, whose 404 / 400 it already owns.

        ONE EXCEPTION, deliberately narrow (kept at runtime): the DEFAULT ACTION of
        the table a package binds as `roles.ipv4_route` with owner `ndtwin`, written while this
        proxy applies the package's own entries. `main.py` installs NDTwin's routes after the
        package's entries "so the table's default action is in place first", and NDTwin's
        writers never write a default, so the two never touch the same entry. A default written
        through the API is refused, a baseline table's default is refused whatever the source,
        and so is every match entry. Anything that is not exactly `{"default_action": true}` with
        no match, on an insert or a modify, gets no exception.
        """
        if not isinstance(spec, dict) or not isinstance(spec.get("table"), str):
            return
        try:
            table = self._table_by_name(spec["table"])
        except KeyError:
            return
        if not self.table_owned_by_ndtwin(table):
            return
        binding = self.route_binding
        if (source == ENTRY_SOURCE_BOOT
                and binding.source == route_binding_module.SOURCE_PACKAGE
                and spec.get("default_action") is True
                and not spec.get("match")
                and op in ("insert", "modify")):
            return
        if binding.source == route_binding_module.SOURCE_BASELINE:
            why = "every table of NDTwin's own pipeline is NDTwin's"
            remedy = ("NDTwin's own pipeline takes routes through /stats/flowentry/*; "
                      "this endpoint writes a package pipeline's tables")
        else:
            why = "roles.ipv4_route gives this table to NDTwin"
            remedy = ("roles.ipv4_route gives this table to NDTwin; "
                      "write another table of the package's pipeline")
        what = "default action" if spec.get("default_action") else "table entry"
        raise TableOwnedByNDTwin(
            f"{table.preamble.name} is owned by NDTwin ({why}); a {what} {op} through this "
            f"writer is refused on switch {self.device_id}. Nothing was written.", remedy)

    def write_table_entry(self, spec, op="insert", source=None, *, writer):
        """
        Put one package- or API-supplied table entry on this switch.

        [Co-developed with claude code -- Adam]
        Returns what went on the wire:

            {"dpid", "op", "table", "match_types", "priority", "priority_honoured",
             "is_default_action", "op_substituted"}

        🔴 NO MODIFY FALLBACK, deliberately, and this is the one place in this class that has
        none. `insert_ipv4_route` and `insert_5tuple_rule` retry an ALREADY_EXISTS/UNKNOWN as a
        MODIFY because their caller is the router, which means "make this route be so" and has
        no reader for the difference. This method's callers are an operator's POST and a
        package's own entries file, and both of them are entitled to be told that the entry was
        already there -- a retry would report a clean insert for a switch that overwrote
        somebody's rule. The gRPC error is raised, carrying its status code, and
        api_routes.table_entry turns it into a 502 naming that code.

        Every refusal happens before `stub.Write`: an unknown name, an unbuildable match type, a
        value that does not fit, a priority the table cannot honour, an external control plane,
        and a table NDTwin owns (`TableOwnedByNDTwin`, see `_refuse_owned_table`).
        tests/test_p4_client_writes.py asserts the stub recorded no request for each of the
        first five, and tests/test_table_entry_owner.py asserts it for the owned-table refusal.

        `source` says who is asking: "api" (the default), "boot" or "replay". A call that names
        none gets `entry_source()`'s, which is how `main.apply_package_entries` marks the whole
        of a package's entries as boot. Only a boot write of a package's own owner-ndtwin route
        table's default action escapes the owned-table refusal.

        [Co-developed with claude code -- Adam] `writer` is who the rule clock names for the
        entry (rule_install_times.WRITERS); it has no default.
        """
        check_writer(writer)
        op = str(op or "insert").strip().lower()
        if op not in TABLE_ENTRY_OPS:
            raise TableEntryInvalid(
                f"op must be one of {sorted(TABLE_ENTRY_OPS)}, got {op!r}")
        self._refuse_write(f"a table entry {op}")
        source = _entry_source.get() if source is None else source
        if source not in ENTRY_SOURCES:
            raise ValueError(
                f"entry source must be one of {list(ENTRY_SOURCES)}, got {source!r}")
        self._refuse_owned_table(spec, op, source)

        entry, match_types = self.build_table_entry(spec)

        # 🔴 A default entry is MODIFIED, never inserted: every table already has one (the
        # compiler's, usually NoAction), so an INSERT is refused by the target. tutorials'
        # own `p4runtime_lib/switch.WriteTableEntry` makes the same substitution, which is why
        # no runtime file carries an `op` for these. Disclosed in the result rather than done
        # quietly -- the caller asked for an insert and something else went on the wire.
        substituted = False
        if entry.is_default_action and op == "insert":
            op, substituted = "modify", True
        if op in ("insert", "modify") and not entry.action.HasField("action"):
            raise TableEntryInvalid(
                f"an {op} needs an action; this entry names none. Only a delete may omit it, "
                f"because a delete names the entry to remove and not what it did.")

        req = p4runtime_pb2.WriteRequest()
        req.device_id = self.device_id
        self._bid(req)
        update = req.updates.add()
        update.type = TABLE_ENTRY_OPS[op]
        update.entity.table_entry.CopyFrom(entry)

        table_name = self._table_name(entry.table_id)
        recorded_match = self._built_entry_match(entry)
        attempted_at = self.rule_install_times.now()
        try:
            self.stub.Write(req, timeout=RPC_TIMEOUT_S)
        except Exception as exc:
            # [Co-developed with claude code -- Adam] Raised unchanged; an insert or modify
            # that may have landed leaves its entry's writer unknown.
            if op != "delete" and write_outcome_unknown(exc):
                self.rule_install_times.record_unknown_outcome(
                    self.device_id, table_name, entry.priority, recorded_match,
                    entry.is_default_action, at=attempted_at)
            # [Co-developed with claude code -- Adam] A delete the switch answered with an
            # error: its date is settled by reading the entry back (`_settle_refused_delete`).
            # The delete's own error is what is raised, whatever the read-back did.
            # A default entry is never settled this way: a read of every table does not return
            # it, so the read-back would forget the date of an entry that is still there.
            if op == "delete" and status_name(exc) is not None and not entry.is_default_action:
                try:
                    self._settle_refused_delete(
                        exc, lambda: self._entry_present(table_name, entry.priority,
                                                         recorded_match,
                                                         entry.is_default_action),
                        table_name, entry.priority, recorded_match, entry.is_default_action)
                except Exception:  # noqa: BLE001 -- the doubt is recorded
                    pass
            raise

        if op == "delete":
            self.rule_install_times.forget(self.device_id, table_name, entry.priority,
                                           recorded_match, entry.is_default_action)
        else:
            self.rule_install_times.record(self.device_id, table_name, entry.priority,
                                           recorded_match, entry.is_default_action,
                                           writer=writer)
        # The label comes from the entry's own flag. An empty match is NOT a default action: it is
        # the catch-all, and the log must not describe it as the table's default.
        shown = (sorted(match_types) if match_types
                 else "(default action)" if entry.is_default_action else "(no match fields)")
        print(f"[{self.device_id}] table entry {op}: {table_name} {shown}")
        return {
            "dpid": self.device_id,
            "op": op,
            "table": table_name,
            "match_types": match_types,
            "priority": entry.priority,
            "priority_honoured": self.table_honours_priority(
                self._table_by_name(table_name)),
            "is_default_action": entry.is_default_action,
            "op_substituted": substituted,
            # [Co-developed with claude code -- Adam] The entry's identity, in the one spelling
            # the install-time record and the table-entry journal both use. Computed here
            # because this is where the entry has been built: the caller holds a spec, and
            # "10.0.1.1" and 167772417 are one entry whose key only the built form can say.
            "entry_key": entry_key(
                self.device_id, table_name, entry.priority, recorded_match,
                entry.is_default_action),
        }

    def table_entry_key(self, spec):
        """
        The identity a spec would have, or None if it does not build. Writes nothing.

        [Co-developed with claude code -- Adam]
        For the one caller that has no `write_table_entry` result to read the key from: a delete
        the switch answered NOT_FOUND, which the table-entry journal still records
        and which therefore needs the key of an entry that was never written. Not called before
        a write, so the order of the refusals `write_table_entry` makes is unchanged.
        """
        try:
            entry, _types = self.build_table_entry(spec)
        except Exception:  # noqa: BLE001 -- a spec that does not build has no identity
            return None
        table_name = self._table_name(entry.table_id)
        return entry_key(
            self.device_id, table_name, entry.priority, self._built_entry_match(entry),
            entry.is_default_action)

    # --- Reading tables back -------------------------------------------------------
    # [Co-developed with claude code -- Adam]

    def _table_name(self, table_id):
        for table in self.p4info.tables:
            if table.preamble.id == table_id:
                return table.preamble.name
        return None

    def _action_name(self, action_id):
        for action in self.p4info.actions:
            if action.preamble.id == action_id:
                return action.preamble.name
        return None

    def _match_field_name(self, table_id, field_id):
        for table in self.p4info.tables:
            if table.preamble.id == table_id:
                for match in table.match_fields:
                    if match.id == field_id:
                        return match.name
        return None

    def _action_param_name(self, action_id, param_id):
        for action in self.p4info.actions:
            if action.preamble.id == action_id:
                for param in action.params:
                    if param.id == param_id:
                        return param.name
        return None

    def read_table_entries(self, timeout_s: float = RPC_TIMEOUT_S):
        """
        Every table entry on this switch, with p4info ids resolved to names.

        Returns a list of dicts:

            {"table": "MyIngress.ipv4_lpm",
             "priority": 0,
             "is_default": False,
             "match": {"hdr.ipv4.dstAddr": {"type": "lpm",
                                            "value": b"\\n\\x00\\x00\\x04",
                                            "prefix_len": 32}},
             "action": {"name": "MyIngress.ipv4_forward",
                        "params": {"port": b"\\x03", "dstAddr": b"..."}}}

        Ids are resolved here rather than by the caller because the caller would then need the
        p4info too, and a numeric id in the output is unreadable in a log.

        Raises nothing on a missing name -- an entry referring to an id this p4info does not
        describe is returned with None for that name, so a pipeline/p4info mismatch shows up as
        data instead of an exception on the polling path.

        [Co-developed with claude code -- Adam]
        `timeout_s` is not optional in practice. Read is a *streaming* call, and without a deadline
        it waits forever on a switch whose process is alive but not serving -- which is exactly what
        a SIGSTOPed bmv2 is. Measured 2026-08-13: with s5 stopped, GET /stats/flow/5 never returned
        (cut off at 25 s), against 3 ms healthy. A py-spy dump caught the proxy's asyncio event loop
        parked in this very frame, so the whole agent was unreachable, not just this switch --
        see the callers in api_routes for the other half of that fix.

        DEADLINE_EXCEEDED surfaces as grpc.RpcError, which get_flow_stats already turns into the
        503 + {"error": ...} body the kernel reads as ReportedFailure and keeps the previous table
        for. So a timeout degrades to "this switch was unreadable this poll", never to the empty
        table that Classifier::updateFromQueriedTables would apply as a snapshot.
        """
        req = p4runtime_pb2.ReadRequest()
        req.device_id = self.device_id
        # table_id 0 means "every table", which is what reference/dump_table.py does.
        requested = req.entities.add().table_entry
        requested.table_id = 0
        # Ask for direct-counter data. P4Runtime treats a present (even empty) counter_data in
        # the REQUEST as "send me the counters"; a bare table_id read returns entries with the
        # field unset, which is exactly what the 2026-08-24 live run measured -- every entry
        # reported 0 packets and 0 bytes, including LPM rules that had certainly carried the
        # fabric's own boot traffic. The unit tests could not see this: they hand the renderer a
        # counters dict and check it survives, which exercises everything below the switch and
        # nothing above it. [Co-developed with claude code -- Adam]
        requested.counter_data.SetInParent()

        entries = []
        for response in self.stub.Read(req, timeout=timeout_s):
            for entity in response.entities:
                if not entity.HasField("table_entry"):
                    continue
                te = entity.table_entry

                match = self._match_as_dict(te.table_id, te.match)

                action = None
                if te.action.HasField("action"):
                    a = te.action.action
                    action = {
                        "name": self._action_name(a.action_id),
                        "params": {self._action_param_name(a.action_id, p.param_id): p.value
                                   for p in a.params},
                    }

                # Direct-counter data, when the switch returns it. Both ingress tables carry a
                # direct_counter (ndtwin_switch.p4:263-264) precisely so per-entry byte and
                # packet counts can reach /stats/flow/<dpid> in the shape the kernel's
                # Classifier expects; until now they were dropped here and the renderer
                # hardcoded zeroes.
                #
                # Read defensively rather than assumed: P4Runtime only populates counter_data
                # for tables that actually have a direct counter, and a switch that does not
                # send it must degrade to 0 rather than raise on the polling path -- the same
                # rule the id lookups above follow. A zero here is therefore not proof of an
                # idle rule, only of a rule whose counter was not reported.
                # [Co-developed with claude code -- Adam]
                counters = None
                if te.HasField("counter_data"):
                    counters = {"bytes": te.counter_data.byte_count,
                                "packets": te.counter_data.packet_count}

                entries.append({
                    "table": self._table_name(te.table_id),
                    "priority": te.priority,
                    # A default action has no match fields; the kernel's Classifier would
                    # otherwise read it as a match-everything rule.
                    "is_default": te.is_default_action,
                    "match": match,
                    "action": action,
                    "counters": counters,
                })
        # [Co-developed with claude code -- Adam]
        # Noted HERE, in the one function that reads the table, rather than at the call site.
        # GET /p4/switch_state reports this as `rules_total`, the denominator that says whether
        # "0 of these rules has an age" means the proxy installed none of them or the switch
        # holds none. An additive line the flow-stats poll had to remember is a line the next
        # reader forgets, and the count would then stop moving with nothing saying so.
        #
        # After the loop, so a read that raised (a deadline against a stopped switch) leaves the
        # previous count and its age standing rather than recording a zero the switch never
        # reported -- the same rule the install record follows for a refused write.
        self._last_table_read = (len(entries), time.monotonic())
        return entries

    def last_table_read(self):
        """
        `(rows, seconds since it was read)` for the most recent `read_table_entries`, or None if
        this client has never read its tables.

        [Co-developed with claude code -- Adam]
        An age rather than a timestamp, because the caller is `switch_liveness` and everything it
        reports is an age -- the reader cannot align its monotonic clock with this process's. And
        an age rather than a bare number because the count is from the LAST read, not from one
        taken now: `GET /p4/switch_state` is `async def` and this read blocks on a gRPC stream,
        so counting on demand would put back the 2026-08-13 incident where one SIGSTOPed bmv2
        took the whole agent's event loop with it (`api_routes.get_flow_stats`' docstring). A
        count with no age would let a switch nobody has polled for an hour read as current.

        None, not `(0, ...)`: "nobody has counted this switch's rules" is not "this switch has
        no rules", and the whole of FIXED-ISSUES G-13 is about not letting those collapse.
        """
        seen = self._last_table_read
        if seen is None:
            return None
        rows, at = seen
        return rows, max(0.0, time.monotonic() - at)

    # --- Table Operations ---
    #: The egress counter's name in ndtwin_switch.p4. A parameter rather than a literal so a test
    #: can ask for a counter that does not exist -- the negative control for the defect below.
    EGRESS_COUNTER_NAME = "MyEgress.egress_port_counter"

    def read_egress_counter(self, port, counter_name=None):
        """
        (byte_count, packet_count) for one egress port, or None if it could not be read.

        THREE OUTCOMES, THREE RETURN SHAPES.  This method used to answer `0, 0` to all of them:
        counter absent from P4Info, RPC failed, and the port genuinely forwarded nothing.  A
        caller comparing bmv2's own count against a veth counter is asking "did packets reach the
        pipeline"; the interesting answer is zero, and zero was also what a misconfigured pipeline
        and a dropped connection returned.  The instrument's failure mode was identical to its
        most newsworthy finding.  [Co-developed with claude code -- Adam]

          counter not in P4Info -> raises CounterNotFound.  Structural and permanent: the pipeline
                                   does not have this counter, so no amount of retrying helps and
                                   a number would be a fabrication.
          read failed / no entry -> returns None.  Transient: one lost sample, and the polling
                                   caller stays up, which is why the old code swallowed it. None
                                   still cannot be summed or averaged by accident.
          read succeeded         -> returns (bytes, packets), including a truthful (0, 0).

        `None` is deliberately not unpackable: `b, p = client.read_egress_counter(x)` raises at the
        call site instead of quietly binding zeros. There are no production callers today, so the
        cost of the stricter contract is zero and it is cheapest to impose before the first one.
        """
        name = counter_name if counter_name is not None else self.EGRESS_COUNTER_NAME
        counter_id = None
        for counter in self.p4info.counters:
            # [Co-developed with claude code -- Adam]
            # By full name OR alias, the same pair `_table_by_name` accepts.
            # tutorials' runtime files and its `p4runtime_lib` helpers use both spellings
            # interchangeably -- `MyEgress.egress_port_counter` and `egress_port_counter` name
            # the same object -- so accepting only one turns a correct request into
            # "counter not in this pipeline", which reads as a wiring error.
            if name in (counter.preamble.name, counter.preamble.alias):
                counter_id = counter.preamble.id
                break

        # `is None`, not falsiness: P4Runtime ids are unsigned and an id of 0 is falsy, so the old
        # `if not counter_id` would have reported a real counter as missing.
        if counter_id is None:
            raise CounterNotFound(
                "counter %r is not in this pipeline's P4Info (%d counters present). This is a "
                "wiring or pipeline-version error, not a measurement of zero."
                % (name, len(self.p4info.counters)))

        req = p4runtime_pb2.ReadRequest()
        req.device_id = self.device_id
        entity = req.entities.add()
        counter_entry = entity.counter_entry
        counter_entry.counter_id = counter_id
        counter_entry.index.index = port

        try:
            # [Co-developed with claude code -- Adam]
            # With a deadline, as read_table_entries has: without one a SIGSTOPed bmv2 holds this
            # Read, and the threadpool thread GET /p4/counter runs it on, forever. A deadline
            # surfaces as grpc.RpcError and lands in the `except` below: no sample, not zero.
            for response in self.stub.Read(req, timeout=RPC_TIMEOUT_S):
                for entity in response.entities:
                    if entity.HasField("counter_entry"):
                        data = entity.counter_entry.data
                        return data.byte_count, data.packet_count
        except Exception as e:
            logging.warning("egress counter read failed for port %s: %s -- reporting no sample, "
                            "not zero", port, e)
            return None
        # The RPC succeeded and reported nothing for this index. Still not a zero reading: bmv2
        # omits an entry it has no state for, which is a different fact from "no packets".
        logging.warning("egress counter read for port %s returned no counter_entry -- reporting "
                        "no sample, not zero", port)
        return None

    def direct_counter_by_name(self, name):
        """The p4info DirectCounter named `name` (full name or alias), or None.
        [Co-developed with claude code -- Adam]"""
        for counter in self.p4info.direct_counters:
            if name in (counter.preamble.name, counter.preamble.alias):
                return counter
        return None

    def read_direct_counter(self, name, timeout_s=RPC_TIMEOUT_S):
        """
        One direct counter -- every entry of the table it is attached to -- as
        `{"counter", "table", "unit", "entries"}`, each entry `{"match", "priority", "bytes",
        "packets"}`; or None if the read failed.

        [Co-developed with claude code -- Adam]
        ONE wildcard RPC: a DirectCounterEntry naming only the table. bmv2 answers it on both
        builds, stock and bmv2-fast, with each entry's match, its priority and its data (measured
        2026-10-16 on hc_main's exact table and on ndtwin_switch's ternary flow_5tuple and lpm
        ipv4_lpm). A one-entry read is not
        offered: a GET cannot carry a ternary match and its priority, and for an entry that is
        not there bmv2 answers INVALID_ARGUMENT, which a caller could not tell from a failure.

        The outcomes, as `read_egress_counter`'s plus one:
          not a direct counter in P4Info -> raises CounterNotFound (structural, permanent);
          read failed (a deadline too)   -> None, never an empty list: "the table has no
                                            entries" is a reading, "the switch did not answer"
                                            is not;
          an answer this p4info cannot   -> raises DirectCounterUnrenderable: the switch DID
          be rendered by                    answer, so it is not "failed or ran out of time";
          read succeeded                 -> the dict.

        🔴 NO FABRICATED ZEROS. An entry whose DirectCounterEntry carries no `data` keeps its
        place with `bytes` and `packets` null -- what read_table_entries does with an entry
        whose counter_data is missing (counters None; only the OpenFlow renderer, whose kernel
        shape needs integers, turns that into 0). And a counter declared PACKETS or BYTES counts
        only one unit: the other is null, never the 0 the protobuf default would give, and
        `unit` says which ("bytes", "packets", "both", or "unspecified", when p4info does not
        say -- then both numbers are passed on as the switch sent them).

        A match value is an integer (bytes are not JSON, and POST /p4/table_entry takes
        integers), from `_match_as_dict`, the one place that spells a match.
        """
        counter = self.direct_counter_by_name(name)
        if counter is None:
            raise CounterNotFound(
                "direct counter %r is not in this pipeline's P4Info (%d direct counters "
                "present). This is a wiring or pipeline-version error, not a measurement of zero."
                % (name, len(self.p4info.direct_counters)))
        table_id = counter.direct_table_id
        unit, counts_bytes, counts_packets = _COUNTER_UNITS.get(
            counter.spec.unit, ("unspecified", True, True))

        req = p4runtime_pb2.ReadRequest()
        req.device_id = self.device_id
        req.entities.add().direct_counter_entry.table_entry.table_id = table_id

        answered = []
        try:
            for response in self.stub.Read(req, timeout=timeout_s):
                for entity in response.entities:
                    if entity.HasField("direct_counter_entry"):
                        answered.append(entity.direct_counter_entry)
        except Exception as e:
            logging.warning("direct counter read of %s failed: %s -- reporting no sample, not "
                            "zero", name, e)
            return None

        entries = []
        try:
            for dce in answered:
                if dce.table_entry.table_id != table_id:
                    continue
                has_data = dce.HasField("data")
                entries.append({
                    "match": _match_ints(self._match_as_dict(table_id, dce.table_entry.match)),
                    "priority": dce.table_entry.priority,
                    "bytes": dce.data.byte_count if has_data and counts_bytes else None,
                    "packets": dce.data.packet_count if has_data and counts_packets else None,
                })
        except Exception as e:
            raise DirectCounterUnrenderable(
                "switch %s answered the read of %s, but its answer could not be rendered with "
                "this p4info: %s" % (self.device_id, name, e)) from e
        return {"counter": counter.preamble.name, "table": self._table_name(table_id),
                "unit": unit, "entries": entries}

    #: The P4Runtime oneof keys of a FieldMatch, as `_match_as_dict` spells them, in the order
    #: `match_shape.shape_field` returns them. [Co-developed with claude code -- Adam]
    _WIRE_KEYS = {"exact": ("value",), "lpm": ("value", "prefix_len"),
                  "ternary": ("value", "mask"), "range": ("low", "high"),
                  "optional": ("value",)}

    def table_full_name(self, name):
        """The full name of the table `name` (full name or alias) names, or KeyError when this
        p4info has none. [Co-developed with claude code -- Adam]"""
        return self._table_by_name(name).preamble.name

    def read_table(self, name, timeout_s=RPC_TIMEOUT_S):
        """
        Every entry of one table, each in the shape `write_table_entry` takes:
        `{"table", "entries", "unrendered"}`.

        [Co-developed with claude code -- Adam]
        `name` is the table's full name or its alias; `table` in the answer is the full name. An
        entry is

            {"table": "PkgIngress.acl",
             "match": {"hdr.ipv4.dstAddr": ["10.0.2.0", "255.255.255.0"]},
             "action_name": "PkgIngress.permit", "action_params": {"port": 1},
             "priority": 10, "default_action": False}

        with every value in the one form `match_shape.render_value` gives a field of its width,
        so `build_table_entry` builds it back into the entry the switch holds -- and each entry
        is built that way before it is listed, so an entry the writer would refuse is never in
        `entries`. `priority` is None on a table with no priority column and on the default
        entry, as the writer takes it. The default entry comes last, with `default_action: True`
        and an empty match.

        TWO READS. A wildcard read of a table does not return its default entry, only a read
        that sets `is_default_action` does (measured on bmv2, simple_switch_grpc, 2026-10-04).
        So the table is read once for its entries and once for its default, each with its own
        deadline, and an entry the wrong read returned is skipped rather than reported twice.

        The outcomes:
          a table this p4info does not have -> raises KeyError (`_table_by_name`), before any read;
          a read that failed (a deadline too) -> the gRPC error is raised, carrying its status;
          an entry the writer's shape cannot say -> left out of `entries` and listed in
                                                   `unrendered` with the reason (an action-profile
                                                   action, an id this p4info does not describe,
                                                   a value wider than its field, an entry with
                                                   no action, anything `build_table_entry`
                                                   refuses), so the caller knows the list is not
                                                   the whole table;
          no default entry in the second read    -> an `unrendered` item says so: every table has
                                                   one, so "the switch did not send it" is not an
                                                   answer about the table.

        Not owner-checked and not refused under an external control plane: a ReadRequest needs
        no election id, and reading changes nothing.
        """
        table = self._table_by_name(name)
        table_id = table.preamble.id
        kinds = [self._match_type_name(f) for f in table.match_fields]
        has_priority = match_shape.table_has_priority_column(kinds)

        answered = []
        for default in (False, True):
            req = p4runtime_pb2.ReadRequest()
            req.device_id = self.device_id
            wanted = req.entities.add().table_entry
            wanted.table_id = table_id
            wanted.is_default_action = default
            replies = self.stub.Read(req, timeout=timeout_s)
            for response in replies:
                answered.extend(
                    entity.table_entry for entity in response.entities
                    if entity.HasField("table_entry")
                    and entity.table_entry.table_id == table_id
                    and entity.table_entry.is_default_action == default)

        entries, unrendered = [], []
        for te in answered:
            try:
                entries.append(self._entry_as_written(table, te, has_priority))
            except (TableEntryInvalid, TableEntryUnsupported) as err:
                unrendered.append({"default_action": te.is_default_action,
                                   "priority": self._read_priority(te, has_priority),
                                   "reason": str(err)})
        if not any(te.is_default_action for te in answered):
            unrendered.append({"default_action": True, "priority": None,
                               "reason": f"the switch returned no default entry for "
                                         f"{table.preamble.name}, so what this table does when "
                                         f"nothing matches is not known"})
        return {"table": table.preamble.name, "entries": entries, "unrendered": unrendered}

    @staticmethod
    def _read_priority(te, has_priority):
        """An entry's priority as the writer takes it: None on a table with no priority column
        and on the default entry. [Co-developed with claude code -- Adam]"""
        return te.priority if has_priority and not te.is_default_action else None

    def _entry_as_written(self, table, te, has_priority):
        """One TableEntry the switch sent, as `build_table_entry` takes it, or TableEntryInvalid
        naming what the writer's shape cannot say. [Co-developed with claude code -- Adam]"""
        where = table.preamble.name
        match = {}
        spelled = self._match_as_dict(te.table_id, te.match)
        if None in spelled or len(spelled) != len(te.match):
            raise TableEntryInvalid(
                f"{where}: the switch sent a match field this p4info does not describe "
                f"(field ids {sorted(m.field_id for m in te.match)})")
        for field_name, got in spelled.items():
            field = self._match_field_by_name(table, field_name)
            kind = self._match_type_name(field)
            if got["type"].upper() != kind:
                raise TableEntryInvalid(
                    f"{where}.{field_name} is declared {kind} and the switch sent a "
                    f"{got['type']} match")
            wire = (kind,) + tuple(got[key] for key in self._WIRE_KEYS[got["type"]])
            match[field_name] = match_shape.render_field(
                f"{where}.{field_name}", field.bitwidth, wire)

        which = te.action.WhichOneof("type")
        if which is None:
            raise TableEntryInvalid(
                f"{where}: the switch sent the entry without an action, and POST "
                f"/p4/table_entry takes a modify only with one")
        if which != "action":
            raise TableEntryInvalid(
                f"{where}: the entry's action is an action profile's ({which}), which "
                f"POST /p4/table_entry cannot write")
        sent = te.action.action
        action = next((a for a in self.p4info.actions
                       if a.preamble.id == sent.action_id), None)
        if action is None:
            raise TableEntryInvalid(
                f"{where}: the switch sent action id {sent.action_id}, which this p4info "
                f"does not describe")
        values = {p.param_id: p.value for p in sent.params}
        action_params = {}
        for param in action.params:
            if param.id not in values:
                raise TableEntryInvalid(
                    f"{where}: the switch sent {action.preamble.name} without its "
                    f"parameter {param.name!r}")
            action_params[param.name] = match_shape.render_value(
                values.pop(param.id), param.bitwidth)
        if values:
            raise TableEntryInvalid(
                f"{where}: the switch sent parameter ids {sorted(values)} that "
                f"{action.preamble.name} does not declare")

        spec = {"table": where, "match": match, "action_name": action.preamble.name,
                "action_params": action_params,
                "priority": self._read_priority(te, has_priority),
                "default_action": te.is_default_action}
        # The timeout the switch holds for this entry, or a modify sent back without it would
        # clear it (bmv2 1.15.5, 2026-10-30). Only on a table that ages entries, where it is part
        # of what the entry is; a default entry never goes idle.
        if self.table_ages_entries(table) and not te.is_default_action:
            spec["idle_timeout_ns"] = self._idle_timeout_as_json(te.idle_timeout_ns)
        # Built here, written nowhere: an entry is only listed as a POST body if the writer takes
        # it as one. A don't-care another controller spelled as a zero mask, or a field with no
        # width, is refused here with the writer's own sentence instead of at the caller's POST.
        try:
            self.build_table_entry(spec)
        except (TableEntryInvalid, TableEntryUnsupported) as err:
            raise TableEntryInvalid(f"POST /p4/table_entry would refuse it: {err}") from err
        return spec

    #: Bit width of each flow_5tuple key, from ndtwin_switch.p4. P4Runtime encodes a bit<N> field
    #: in ceil(N/8) bytes, and bmv2 refuses a value OR A MASK with a bit set above bit N-1
    #: ("Bytestring provided does not fit within 9 bits", measured on a throwaway
    #: simple_switch_grpc). ingress_port is bit<9>: two bytes on the wire, but a mask of 0x01ff,
    #: not 0xffff -- so the table is in bits and the byte width is derived from it.
    #: [Co-developed with claude code -- Adam]
    _FIVE_TUPLE_KEY_BITS = {
        "standard_metadata.ingress_port": 9,   # bit<9>
        "hdr.ipv4.srcAddr": 32,                # bit<32>
        "hdr.ipv4.dstAddr": 32,                # bit<32>
        "hdr.ipv4.protocol": 8,                # bit<8>
        "meta.l4_src_port": 16,                # bit<16>
        "meta.l4_dst_port": 16,                # bit<16>
    }

    @classmethod
    def _encode_5tuple_value(cls, p4_field, value):
        """
        (value_bytes, mask_bytes) for one ternary key.

        The mask is all-ones over the field's own bits: every key the caller named is matched
        exactly. A ternary table is used here for its PRIORITY, not for wildcarding -- keys the
        caller did not name are simply absent from the entry, which P4Runtime already treats as
        "don't care". Emitting a partial mask would silently widen a rule the caller wrote
        precisely. "All-ones" is (1 << bits) - 1, which for a field that is not a whole number
        of bytes is NOT every bit of its bytes (bit<9> -> 0x01ff); match_shape.encode_value and
        _encode_in_field hold the generic writer to the same width.
        A value with a bit above the field's width is refused with OverflowError, as one too wide
        for its bytes always was, rather than sent for the switch to refuse.
        [Co-developed with claude code -- Adam]
        """
        bits = cls._FIVE_TUPLE_KEY_BITS[p4_field]
        width = (bits + 7) // 8
        if isinstance(value, str) and "." in value:
            raw = socket.inet_aton(value)
        else:
            raw = int(value).to_bytes(width, byteorder="big")
        if len(raw) != width:
            raise ValueError(
                f"{p4_field} takes {width} byte(s), got {len(raw)} from {value!r}")
        if int.from_bytes(raw, "big") >> bits:
            raise OverflowError(f"{value!r} does not fit in {p4_field}, which is bit<{bits}>")
        return raw, ((1 << bits) - 1).to_bytes(width, byteorder="big")

    # --- the install-time record. FIXED-ISSUES G-13. [Co-developed with claude code -- Adam]
    #
    # bmv2 cannot say how old an entry is, so the write paths below say it instead: each one
    # stamps `self.rule_install_times` once the switch has ACCEPTED the write, and ryu_flow_stats
    # turns the stamp into duration_sec/duration_nsec.
    #
    # 🔴 The match handed to the record is built in the shape `read_table_entries` returns, and
    # the key is computed by rule_install_times.entry_key for both. The alternative -- each side
    # naming an entry its own way -- fails silently and completely: every lookup misses, every
    # rule reports 0/0, and the result is indistinguishable from the defect being fixed.
    #
    # The stamp is the FIRST accepted write of an entry; MODIFY does not restart it (decided
    # 2026-09-08, for agreement with OVS, where `duration` is the switch's own and OpenFlow
    # counts it from the ADD). So a modify records nothing new for an entry already known -- it
    # still calls record(), because a modify is also how an entry this client has never written
    # first reaches the switch.

    #: The two tables this client writes, by their p4info names -- the same strings
    #: `read_table_entries` reports through `_table_name`, because the install-time key is the
    #: table name and a second spelling would be a second key.
    IPV4_LPM_TABLE = "MyIngress.ipv4_lpm"
    FIVE_TUPLE_TABLE = "MyIngress.flow_5tuple"

    #: ipv4_lpm is an LPM table: it has no priority concept, so nothing sets `entry.priority` on
    #: those writes and bmv2 reads them back as 0. Named rather than written as a bare literal at
    #: four call sites, so the write side and the read side cannot disagree by a typo.
    LPM_ENTRY_PRIORITY = 0

    def _note_unknown_route(self, exc, dst_ip, prefix_len, attempted_at):
        """A route insert or modify that raised: when the outcome is unknown, the route's writer
        becomes unknown (`record_unknown_outcome`). [Co-developed with claude code -- Adam]"""
        if write_outcome_unknown(exc):
            self.rule_install_times.record_unknown_outcome(
                self.device_id, self.IPV4_LPM_TABLE, self.LPM_ENTRY_PRIORITY,
                self._lpm_match(dst_ip, prefix_len), at=attempted_at)

    def _note_unknown_5tuple(self, exc, keys, priority, attempted_at):
        """As `_note_unknown_route`, for a flow_5tuple write. [Co-developed with claude code -- Adam]"""
        if write_outcome_unknown(exc):
            self.rule_install_times.record_unknown_outcome(
                self.device_id, self.FIVE_TUPLE_TABLE, priority, self._five_tuple_match(keys),
                at=attempted_at)

    def _lpm_match(self, dst_ip, prefix_len):
        """A destination route's match, in `read_table_entries`' shape, keyed by the binding's
        match field -- the name read_table_entries reports for this switch's route table.
        [Co-developed with claude code -- Adam]"""
        return {self.route_binding.match_field: {"type": "lpm",
                                                 "value": socket.inet_aton(dst_ip),
                                                 "prefix_len": prefix_len}}

    def _build_route_entry(self, entry, binding, dst_ip, prefix_len, next_hop_mac=None,
                           port=None):
        """Fill one destination-route TableEntry from `binding`. No action for a delete.

        [Co-developed with claude code -- Adam] The one place the three
        route writes build their entry, in the order the literal code built it -- table, the
        LPM match, then the action with the MAC first and the port second -- because that order
        is what the serialised bytes are compared against. The port goes out in the width the
        binding's p4info declares; BASELINE's bit<9> is the two bytes the literals always sent.
        """
        entry.table_id = self._get_table_id(binding.table)
        match = entry.match.add()
        match.field_id = self._get_match_field_id(binding.table, binding.match_field)
        match.lpm.value = socket.inet_aton(dst_ip)
        match.lpm.prefix_len = prefix_len
        if next_hop_mac is None:
            return
        action = entry.action.action
        action.action_id = self._get_action_id(binding.action)
        param1 = action.params.add()
        param1.param_id = self._get_action_param_id(binding.action, binding.dst_mac_param)
        param1.value = bytes.fromhex(next_hop_mac.replace(':', ''))
        param2 = action.params.add()
        param2.param_id = self._get_action_param_id(binding.action, binding.port_param)
        param2.value = port.to_bytes(binding.port_bytes, byteorder='big')

    def _five_tuple_match(self, keys):
        """
        A flow_5tuple entry's match, in `read_table_entries`' shape.

        Encoded through `_encode_5tuple_value`, the same function `_build_5tuple_entry` puts on
        the wire, so the recorded key describes the bytes that were actually written.
        """
        out = {}
        for p4_field in sorted(keys):
            value, mask = self._encode_5tuple_value(p4_field, keys[p4_field])
            out[p4_field] = {"type": "ternary", "value": value, "mask": mask}
        return out

    def _build_5tuple_entry(self, entry, keys, priority):
        """Fills a TableEntry for MyIngress.flow_5tuple from {p4_field: value} plus a priority."""
        entry.table_id = self._get_table_id("MyIngress.flow_5tuple")
        for p4_field in sorted(keys):
            value, mask = self._encode_5tuple_value(p4_field, keys[p4_field])
            m = entry.match.add()
            m.field_id = self._get_match_field_id("MyIngress.flow_5tuple", p4_field)
            m.ternary.value = value
            m.ternary.mask = mask
        # P4Runtime requires a non-zero priority on a ternary table, and higher wins. OpenFlow
        # priority means the same thing, so it passes straight through -- this is the whole
        # reason the table exists: ipv4_lpm has no priority concept at all, so two rules the
        # kernel believed were ordered were not.
        entry.priority = int(priority)

    def insert_5tuple_rule(self, keys, priority, next_hop_mac, port, *, writer):
        """
        Inserts a rule into MyIngress.flow_5tuple, which sits in front of ipv4_lpm.

        [Co-developed with claude code -- Adam]
        `keys` is {p4_field_name: value} as produced by topology_manager.five_tuple_keys.
        A match here wins over any ipv4_lpm entry for the same destination, because the pipeline
        applies flow_5tuple first and only falls through on NoAction.

        `writer`: who the rule clock names (rule_install_times.WRITERS); no default.
        """
        check_writer(writer)
        self._refuse_write("a 5-tuple rule insert")
        binding = self._writable_five_tuple_binding("a 5-tuple rule insert")
        req = p4runtime_pb2.WriteRequest()
        req.device_id = self.device_id
        self._bid(req)

        update = req.updates.add()
        update.type = p4runtime_pb2.Update.INSERT
        entry = update.entity.table_entry
        self._build_5tuple_entry(entry, keys, priority)

        action = entry.action.action
        action.action_id = self._get_action_id(binding.action)
        p1 = action.params.add()
        p1.param_id = self._get_action_param_id(binding.action, binding.dst_mac_param)
        p1.value = bytes.fromhex(next_hop_mac.replace(":", ""))
        p2 = action.params.add()
        p2.param_id = self._get_action_param_id(binding.action, binding.port_param)
        p2.value = port.to_bytes(binding.port_bytes, byteorder="big")

        attempted_at = self.rule_install_times.now()
        try:
            self.stub.Write(req, timeout=RPC_TIMEOUT_S)
            self.rule_install_times.record(
                self.device_id, self.FIVE_TUPLE_TABLE, priority, self._five_tuple_match(keys),
                writer=writer)
            print(f"[{self.device_id}] Added 5-tuple rule prio={priority} "
                  f"{ {k.split('.')[-1]: v for k, v in keys.items()} } -> port {port}")
            return True
        except grpc.RpcError as e:
            self._note_unknown_5tuple(e, keys, priority, attempted_at)
            # Same disambiguation as insert_ipv4_route: bmv2 answers UNKNOWN both for "entry
            # already exists" and for genuine failures, so rather than reading the message we do
            # what the caller meant and retry as MODIFY. If that fails too it was a real error.
            if e.code() in (grpc.StatusCode.ALREADY_EXISTS, grpc.StatusCode.UNKNOWN):
                if self.modify_5tuple_rule(keys, priority, next_hop_mac, port, writer=writer):
                    return True
            print(f"[{self.device_id}] Failed to add 5-tuple rule: {e.code()} - {e.details()}")
            return False

    def modify_5tuple_rule(self, keys, priority, next_hop_mac, port, *, writer):
        """Modifies an existing MyIngress.flow_5tuple rule in place. `writer`: as
        insert_5tuple_rule. [Co-developed with claude code -- Adam]"""
        check_writer(writer)
        self._refuse_write("a 5-tuple rule modify")
        binding = self._writable_five_tuple_binding("a 5-tuple rule modify")
        req = p4runtime_pb2.WriteRequest()
        req.device_id = self.device_id
        self._bid(req)

        update = req.updates.add()
        update.type = p4runtime_pb2.Update.MODIFY
        entry = update.entity.table_entry
        self._build_5tuple_entry(entry, keys, priority)

        action = entry.action.action
        action.action_id = self._get_action_id(binding.action)
        p1 = action.params.add()
        p1.param_id = self._get_action_param_id(binding.action, binding.dst_mac_param)
        p1.value = bytes.fromhex(next_hop_mac.replace(":", ""))
        p2 = action.params.add()
        p2.param_id = self._get_action_param_id(binding.action, binding.port_param)
        p2.value = port.to_bytes(binding.port_bytes, byteorder="big")

        attempted_at = self.rule_install_times.now()
        try:
            self.stub.Write(req, timeout=RPC_TIMEOUT_S)
            self.rule_install_times.record(
                self.device_id, self.FIVE_TUPLE_TABLE, priority, self._five_tuple_match(keys),
                writer=writer)
            return True
        except grpc.RpcError as e:
            self._note_unknown_5tuple(e, keys, priority, attempted_at)
            print(f"[{self.device_id}] Failed to modify 5-tuple rule: {e.code()} - {e.details()}")
            return False

    #: [Co-developed with claude code -- Adam]
    #: The flow_5tuple action an OpenFlow empty action list compiles to. ndtwin_switch.p4 lists
    #: `drop` among flow_5tuple's actions; 5-tuple writes are refused on any other pipeline
    #: (`_writable_five_tuple_binding`), so this name is only ever looked up in that p4info.
    FIVE_TUPLE_DROP_ACTION = "MyIngress.drop"

    def _write_5tuple_drop(self, update_type, keys, priority, *, writer):
        """One flow_5tuple Update whose action is drop(); raises what stub.Write raises.
        [Co-developed with claude code -- Adam]"""
        req = p4runtime_pb2.WriteRequest()
        req.device_id = self.device_id
        self._bid(req)
        update = req.updates.add()
        update.type = update_type
        entry = update.entity.table_entry
        self._build_5tuple_entry(entry, keys, priority)
        entry.action.action.action_id = self._get_action_id(self.FIVE_TUPLE_DROP_ACTION)
        attempted_at = self.rule_install_times.now()
        try:
            self.stub.Write(req, timeout=RPC_TIMEOUT_S)
        except grpc.RpcError as e:
            self._note_unknown_5tuple(e, keys, priority, attempted_at)
            raise
        self.rule_install_times.record(
            self.device_id, self.FIVE_TUPLE_TABLE, priority, self._five_tuple_match(keys),
            writer=writer)

    def insert_5tuple_drop(self, keys, priority, *, writer):
        """
        Inserts a flow_5tuple rule that drops what it matches.

        [Co-developed with claude code -- Adam]
        FIXED-ISSUES A-4g. OpenFlow reads an empty action list as "drop", and that is what the
        kernel's BLOCK_HOST sends (match on ipv4_src, `actions: []`). This client only had a
        forwarding writer, so the request never reached the switch while the reply said it had.
        The pipeline applies flow_5tuple before ipv4_lpm and falls through only on a miss, so a
        hit here drops the packet whatever route the destination has.

        Same INSERT-then-MODIFY retry as insert_5tuple_rule, for the same reason: bmv2 answers
        UNKNOWN for "already exists" as well as for real refusals. `writer`: as there.
        """
        check_writer(writer)
        self._refuse_write("a 5-tuple drop rule insert")
        self._writable_five_tuple_binding("a 5-tuple drop rule insert")
        try:
            self._write_5tuple_drop(p4runtime_pb2.Update.INSERT, keys, priority, writer=writer)
            print(f"[{self.device_id}] Added 5-tuple drop rule prio={priority} "
                  f"{ {k.split('.')[-1]: v for k, v in keys.items()} }")
            return True
        except grpc.RpcError as e:
            if e.code() in (grpc.StatusCode.ALREADY_EXISTS, grpc.StatusCode.UNKNOWN):
                if self.modify_5tuple_drop(keys, priority, writer=writer):
                    return True
            print(f"[{self.device_id}] Failed to add 5-tuple drop rule: {e.code()} - "
                  f"{e.details()}")
            return False

    def modify_5tuple_drop(self, keys, priority, *, writer):
        """Turns an existing flow_5tuple rule into a drop. [Co-developed with claude code -- Adam]"""
        check_writer(writer)
        self._refuse_write("a 5-tuple drop rule modify")
        self._writable_five_tuple_binding("a 5-tuple drop rule modify")
        try:
            self._write_5tuple_drop(p4runtime_pb2.Update.MODIFY, keys, priority, writer=writer)
            return True
        except grpc.RpcError as e:
            print(f"[{self.device_id}] Failed to modify 5-tuple drop rule: {e.code()} - "
                  f"{e.details()}")
            return False

    def delete_5tuple_rule(self, keys, priority):
        """
        Deletes a MyIngress.flow_5tuple rule.

        [Co-developed with claude code -- Adam]
        The key set AND the priority must match the installed entry: on a ternary table the
        priority is part of the entry's identity, so deleting with the wrong one removes nothing.
        Measured on a throwaway simple_switch_grpc (2026-10-04, ternary-a0 item 01): the switch
        answers NOT_FOUND "Cannot find match entry" for a priority that is not there and leaves
        the entry alone, and this method returns False. (An earlier version of this note said it
        "reports success"; that was another target's behaviour or an older one, not this one's.)
        It is not the OVS-side defect where modify_flow_entry ignored priority and edited a
        different rule.
        """
        self._refuse_write("a 5-tuple rule delete")
        self._writable_five_tuple_binding("a 5-tuple rule delete")
        req = p4runtime_pb2.WriteRequest()
        req.device_id = self.device_id
        self._bid(req)

        update = req.updates.add()
        update.type = p4runtime_pb2.Update.DELETE
        self._build_5tuple_entry(update.entity.table_entry, keys, priority)

        try:
            self.stub.Write(req, timeout=RPC_TIMEOUT_S)
            self.rule_install_times.forget(
                self.device_id, self.FIVE_TUPLE_TABLE, priority, self._five_tuple_match(keys))
            return True
        except grpc.RpcError as e:
            print(f"[{self.device_id}] Failed to delete 5-tuple rule: {e.code()} - {e.details()}")
            # [Co-developed with claude code -- Adam] The rule's date is settled by reading it
            # back (`_settle_refused_delete`); the answer stays a failed delete either way.
            match = self._five_tuple_match(keys)
            try:
                self._settle_refused_delete(
                    e, lambda: self._entry_present(self.FIVE_TUPLE_TABLE, priority, match),
                    self.FIVE_TUPLE_TABLE, priority, match)
            except Exception:  # noqa: BLE001 -- the doubt is recorded; the answer is False
                pass
            return False

    def insert_ipv4_route(self, dst_ip, prefix_len, next_hop_mac, port, *, writer):
        """Inserts a destination route into this switch's route table -- the binding's.

        [Co-developed with claude code -- Adam] Every name comes from
        `self.route_binding`; on NDTwin's pipeline that is BASELINE, whose names are the
        literals this method used to spell (MyIngress.ipv4_lpm / ipv4_forward(dstAddr, port)),
        and the bytes on the wire are the same (test_p4_client_writes' base capture).

        [Co-developed with claude code -- Adam] `writer`: who the rule clock names
        (rule_install_times.WRITERS); no default, and the MODIFY fallback carries it.
        """
        check_writer(writer)
        self._refuse_write("an ipv4_lpm route insert")
        binding = self._writable_route_binding("an ipv4_lpm route insert")
        req = p4runtime_pb2.WriteRequest()
        req.device_id = self.device_id
        self._bid(req)

        update = req.updates.add()
        update.type = p4runtime_pb2.Update.INSERT
        self._build_route_entry(update.entity.table_entry, binding, dst_ip, prefix_len,
                                next_hop_mac, port)

        attempted_at = self.rule_install_times.now()
        try:
            self.stub.Write(req, timeout=RPC_TIMEOUT_S)
            self.rule_install_times.record(
                self.device_id, self.IPV4_LPM_TABLE, self.LPM_ENTRY_PRIORITY,
                self._lpm_match(dst_ip, prefix_len), writer=writer)
            print(f"[{self.device_id}] Added route: {dst_ip}/{prefix_len} -> port {port}, mac {next_hop_mac}")
            return True
        except grpc.RpcError as e:
            self._note_unknown_route(e, dst_ip, prefix_len, attempted_at)
            # [Co-developed with claude code -- Adam]
            #
            # This used to `pass` on every UNKNOWN and return None either way, on the theory
            # that UNKNOWN only means "entry already exists". bmv2 does report duplicates that
            # way -- UNKNOWN with no details -- but it also returns UNKNOWN for genuine
            # failures such as a bad table name or an out-of-range action parameter, so every
            # real write error was being discarded as a harmless duplicate.
            #
            # The two cannot be told apart from the status alone, so rather than guessing from
            # the message we resolve it by doing what the caller meant: retry as a MODIFY. If
            # the entry existed, the modify succeeds and the write is genuinely done -- which
            # also fixes a second bug, since the old code left the existing entry untouched, so
            # a recalculated (better) path never actually took effect. If the modify fails too,
            # this was a real error and is reported as one.
            if e.code() in (grpc.StatusCode.ALREADY_EXISTS, grpc.StatusCode.UNKNOWN):
                if self.modify_ipv4_route(dst_ip, prefix_len, next_hop_mac, port, writer=writer):
                    return True

            print(f"[{self.device_id}] Failed to add route: {e.code()} - {e.details()}")
            return False

    def _ipv4_route_present(self, dst_ip, prefix_len):
        """
        Whether ipv4_lpm currently holds an entry for exactly dst_ip/prefix_len.

        [Co-developed with claude code -- Adam]
        The read-back that lets delete_ipv4_route tell "no such entry" apart from a refused
        delete, since bmv2 reports both as UNKNOWN (see there). Read-back values come
        canonicalized -- bmv2 strips leading zero bytes -- so the value is padded back to
        address width before comparing, or an address with a leading zero octet would never
        match its own entry.
        """
        want = socket.inet_aton(dst_ip)
        binding = self.route_binding
        for entry in self.read_table_entries():
            if entry["is_default"] or entry["table"] != binding.table:
                continue
            match = entry["match"].get(binding.match_field)
            if not match or match.get("type") != "lpm":
                continue
            if match["prefix_len"] == prefix_len and match["value"].rjust(4, b"\x00") == want:
                return True
        return False

    def _settle_refused_delete(self, exc, present, table, priority, match, default=False):
        """
        Settle the date of an entry whose delete the switch answered with the error `exc`.

        [Co-developed with claude code -- Adam]
        A delete that raised may still have removed the entry, and a date kept for a rule that
        is gone is inherited by the next rule written at that key. NOT_FOUND means gone: the
        date is forgotten. Any other answer is settled by `present()`, which reads the switch:
        still there keeps the date (and ends a doubt about it), gone forgets it. A read that
        raised keeps the date, marks the entry unsettled (the switch's record is incomplete),
        and raises what the read raised. Still there after DELETE_MAY_STILL_LAND, or after an
        error with no status, keeps the date and marks the entry unsettled too: no answer came
        back, so whether the switch will carry the delete out after the read is not known.

        Returns whether the entry is still there. Changes nothing a caller is told: each delete
        path decides its answer as before.
        """
        times = self.rule_install_times
        if status_name(exc) == "NOT_FOUND":
            times.forget(self.device_id, table, priority, match, default)
            return False
        try:
            there = bool(present())
        except Exception:
            times.unsettled(self.device_id, table, priority, match, default)
            raise
        if there and (status_name(exc) in DELETE_MAY_STILL_LAND or status_name(exc) is None):
            times.unsettled(self.device_id, table, priority, match, default)
        elif there:
            times.settled(self.device_id, table, priority, match, default)
        else:
            times.forget(self.device_id, table, priority, match, default)
        return there

    def _entry_present(self, table, priority, match, default=False):
        """Whether the switch holds this entry, by the key the record uses. Reads every table.
        [Co-developed with claude code -- Adam]"""
        want = entry_key(self.device_id, table, priority, match, default)
        return any(entry_key(self.device_id, e["table"], e["priority"], e["match"],
                             e["is_default"]) == want
                   for e in self.read_table_entries())

    def _forget_route(self, dst_ip, prefix_len):
        """
        Drop this route's install stamp, on every path delete_ipv4_route calls success.

        All three of them, not just the clean one: bmv2 reports an already-absent entry as
        UNKNOWN with empty details rather than NOT_FOUND (live, 2026-08-16), so the read-back
        branch below is the one that actually fires, and a stamp left behind there would be
        inherited by the next rule written to the same destination.
        [Co-developed with claude code -- Adam] The read-back branch forgets through
        `_settle_refused_delete`, which also forgets a route an error answer left gone when
        the delete is still reported failed.
        """
        self.rule_install_times.forget(self.device_id, self.IPV4_LPM_TABLE,
                                       self.LPM_ENTRY_PRIORITY,
                                       self._lpm_match(dst_ip, prefix_len))

    def delete_ipv4_route(self, dst_ip, prefix_len):
        """Deletes a destination route from this switch's route table -- the binding's."""
        self._refuse_write("an ipv4_lpm route delete")
        binding = self._writable_route_binding("an ipv4_lpm route delete")
        req = p4runtime_pb2.WriteRequest()
        req.device_id = self.device_id
        self._bid(req)

        update = req.updates.add()
        update.type = p4runtime_pb2.Update.DELETE
        self._build_route_entry(update.entity.table_entry, binding, dst_ip, prefix_len)

        try:
            self.stub.Write(req, timeout=RPC_TIMEOUT_S)
            self._forget_route(dst_ip, prefix_len)
            print(f"[{self.device_id}] Deleted route: {dst_ip}/{prefix_len}")
            return True
        except grpc.RpcError as e:
            # [Co-developed with claude code -- Adam]
            # NOT_FOUND means the entry is already gone, which is what the caller wanted, so
            # it counts as success. Anything else is a real failure and must be reported --
            # previously every outcome returned None and route_flow answered "success".
            if e.code() == grpc.StatusCode.NOT_FOUND:
                self._forget_route(dst_ip, prefix_len)
                return True
            # [Co-developed with claude code -- Adam]
            # bmv2 never actually says NOT_FOUND: deleting an entry that is not there comes
            # back UNKNOWN with empty details (live, 2026-08-16), the same opaque status it
            # uses for genuine failures -- so against the real switch the branch above is
            # dead and the idempotent-teardown intent degraded to an error the kernel logs
            # as a failed flow removal. Worse, unroute_flow skips its bookkeeping on False,
            # so a rule already gone from the switch could never be cleared from
            # _installed_routes and the twin kept advertising it. Same ambiguity as
            # insert_ipv4_route's duplicate case, resolved the same way: by checking whether
            # the caller's goal state holds. Gone -- no matter who removed it -- is done;
            # still present, or unreadable, stays an honest failure.
            #
            # [Co-developed with claude code -- Adam]
            # Every other answer is read back too, to settle the route's date
            # (`_settle_refused_delete`). What the caller is told does not change: only an
            # UNKNOWN whose read-back finds the route gone is a success, and only that
            # read-back may raise something other than an RpcError out of here.
            try:
                there = self._settle_refused_delete(
                    e, lambda: self._ipv4_route_present(dst_ip, prefix_len),
                    self.IPV4_LPM_TABLE, self.LPM_ENTRY_PRIORITY,
                    self._lpm_match(dst_ip, prefix_len))
            except grpc.RpcError:
                there = None
            except Exception:  # noqa: BLE001 -- as before for UNKNOWN; the others never read
                if e.code() == grpc.StatusCode.UNKNOWN:
                    raise
                there = None
            if e.code() == grpc.StatusCode.UNKNOWN and there is False:
                return True
            print(f"[{self.device_id}] Failed to delete route: {e.code()} - {e.details()}")
            return False

    def modify_ipv4_route(self, dst_ip, prefix_len, next_hop_mac, port, *, writer):
        """Modifies a destination route in this switch's route table -- the binding's.
        `writer`: as insert_ipv4_route. [Co-developed with claude code -- Adam]"""
        check_writer(writer)
        self._refuse_write("an ipv4_lpm route modify")
        binding = self._writable_route_binding("an ipv4_lpm route modify")
        req = p4runtime_pb2.WriteRequest()
        req.device_id = self.device_id
        self._bid(req)

        update = req.updates.add()
        update.type = p4runtime_pb2.Update.MODIFY
        self._build_route_entry(update.entity.table_entry, binding, dst_ip, prefix_len,
                                next_hop_mac, port)

        # [Co-developed with claude code -- Adam]
        # The success path had no `return True`, so it fell off the end returning None.
        # topology_manager.modify_flow passed that straight through and api_routes raised
        # HTTPException(400) -- every *successful* modify answered HTTP 400.
        attempted_at = self.rule_install_times.now()
        try:
            self.stub.Write(req, timeout=RPC_TIMEOUT_S)
            self.rule_install_times.record(
                self.device_id, self.IPV4_LPM_TABLE, self.LPM_ENTRY_PRIORITY,
                self._lpm_match(dst_ip, prefix_len), writer=writer)
            print(f"[{self.device_id}] Modified route: {dst_ip}/{prefix_len} -> port {port}, mac {next_hop_mac}")
            return True
        except grpc.RpcError as e:
            self._note_unknown_route(e, dst_ip, prefix_len, attempted_at)
            print(f"[{self.device_id}] Failed to modify route: {e.code()} - {e.details()}")
            return False

# Developed in collaboration with Gemini 3.1 Pro.
