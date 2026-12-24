import asyncio
import errno
import hashlib
import ipaddress
import json
import os
import secrets
import socket
import sys
import threading
import time
import uvicorn
from fastapi import FastAPI
from proxy_agent.topology_manager import TopologyManager, NOT_PRIMARY_ERROR
from proxy_agent.p4_client import P4RuntimeClient
# The module as well as the class: `pipeline_carries_telemetry` is a question
# about a FILE, asked before any client exists. [Co-developed with claude code -- Adam]
from proxy_agent import p4_client as p4_client_module
# [Co-developed with claude code -- Adam] A package's entries, and every entry the table-entry
# replay puts back (also one first written through POST /p4/table_entry), are `package` writes on
# the rule clock.
from proxy_agent.rule_install_times import WRITER_PACKAGE
from proxy_agent.sflow_emitter import SFlowEmitter, load_switch_agent_ips
from proxy_agent.kernel_notifier import KernelNotifier
from proxy_agent.rule_journal import (RuleJournal, TableJournals, TABLE_JOURNAL_DIR_ENV_VAR,
                                      table_journal_enabled)
from proxy_agent import rule_journal
from proxy_agent import boot_identity
from proxy_agent import api_routes
from proxy_agent import kernel_notifier
# Which table a destination route is written into, per switch.
# [Co-developed with claude code -- Adam]
from proxy_agent import route_binding
# The root helper's heartbeat report on a foreign fabric.
# [Co-developed with claude code -- Adam]
from proxy_agent import link_heartbeat
# Decides, at import, which app package this process serves, and prints it. Imported before the
# host table below because the host table is built from the package's topology model.
# [Co-developed with claude code -- Adam]
from proxy_agent import profile
import app_package  # noqa: E402 -- profile put mininet/ on sys.path
import topo_from_json  # noqa: E402
# The link-telemetry side of the fabric, for one thing only: reading the manifest its emitter
# writes, with its own reader and its own liveness check. Pure
# stdlib, so importing it here costs a proxy that never runs a `link` switch nothing.
# [Co-developed with claude code -- Adam]
import link_telemetry  # noqa: E402

app = FastAPI(title="P4 Proxy Agent", description="Ryu compatible API for BMv2")

# --- the rule journal ---------------------------------------------------------------------
# [Co-developed with claude code -- Adam]
#
# KNOWN-ISSUES A-4c. rule_journal.py, its 19 tests and test_journal_wiring.py's 14
# all shipped while the line below read `TopologyManager(kernel_notifier=kernel)`. Every one of
# those tests handed a manager a journal itself, so not one of them could see that PRODUCTION
# handed it none: `_note_in_journal` returned on `self._journal is None` on every call, and the
# journal a restart was meant to read came back empty -- which rule_journal.py's own docstring
# says is read as "there was nothing to fall back on". A component that exists, is documented,
# is committed and has no caller; the suite named "journal wiring" was 14/14 green throughout.
#
# 🔴 RECORDING ONLY. Nothing here replays anything. Replay stays opt-in and off
# (rule_journal.REPLAY_ENV_VAR) and still has no call site anywhere -- see rule_journal.py for
# why re-applying requests whose reasons have expired is a decision rather than a default.

#: Overrides where the journal is written. It exists so a test can point the *real* construction
#: path at a temp directory instead of writing into the checkout: wiring is only worth asserting
#: when it can be asserted on the production factory rather than on a copy of it.
RULE_JOURNAL_PATH_ENV_VAR = "NDTWIN_RULE_JOURNAL_PATH"

#: Under `.run/` rather than the proxy root so the checkout does not grow a file per artefact,
#: and gitignored there (see the repo .gitignore) because a journal is per-machine state.
DEFAULT_RULE_JOURNAL_RELPATH = os.path.join(".run", "rule_journal.jsonl")


def default_journal_path():
    """
    Where the journal lives when nobody has said otherwise.

    [Co-developed with claude code -- Adam]
    Anchored to THIS FILE, not to the working directory. stack.sh happens to cd into p4_proxy
    before launching (`cd '$KERNEL_DIR/p4_proxy' && python proxy_agent/main.py`), but nothing
    enforces that, and a cwd-relative path would mean a proxy restarted from anywhere else opens
    a different, empty file and reports "nothing to replay" -- the precise failure the journal
    exists to prevent, arriving as a reassuring sentence. The path has to be the same string on
    the next run or the record is one nobody can find.

    Same derivation as `build_p4_client`'s base_dir, so the journal sits beside the p4info and
    JSON artefacts this proxy already resolves that way.
    """
    base_dir = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    return os.path.join(base_dir, DEFAULT_RULE_JOURNAL_RELPATH)


def build_rule_journal(env=None):
    """
    The journal this proxy records accepted rule writes into.

    `env` is injectable so the path decision stays a pure function of its input rather than of
    process state -- the argument `RuleJournal.replay_enabled` makes for its own gate.
    """
    if env is None:
        env = os.environ
    override = str(env.get(RULE_JOURNAL_PATH_ENV_VAR, "")).strip()
    return RuleJournal(override or default_journal_path())


journal = build_rule_journal()

# [Co-developed with claude code -- Adam]
# Pushes switch/link state to the kernel the way Ryu does. The push is the fast path for
# isEnabled, not the only one -- the kernel's topology poll enables reported switches itself
# (TopologyAndFlowMonitor.cpp:566). See kernel_notifier.py's module docstring for what it
# pushes and why.
kernel = KernelNotifier()

# Built with the notifier already in hand: the beacon watchdog reports link failures through it,
# and a TopologyManager constructed without one silently keeps the bookkeeping to itself. Same
# argument for the journal, and it was the one that went unmade: a manager constructed without
# one silently keeps every rule install to itself too, and the only place that shows is a
# restart with nothing to fall back on. [Co-developed with claude code -- Adam]
topo = TopologyManager(kernel_notifier=kernel, journal=journal)

# Build the static topology (Matches MultiSwitchTopo)
#
# [Co-developed with claude code -- Adam]
# This block was four hard-coded add_host calls for 10.0.0.1-4, then a "quarters" formula
# (`1 + (i-1)//(N//4)`, ports from 3) that reproduced them at any multiple of four. That is why
# P4 had never been measured at 128 hosts: the fabric builds fine (verified -- 10/10 bmv2
# switches up, twin sees 10 switches / 128 hosts / 288 edges), but the proxy only ever knew four
# hosts, and at 128 the hard-coded switch/port were also WRONG -- h2 sits on s1 port 4 in that
# layout, not s2 port 3 -- so even the hosts it did know were unreachable.
#
# The formula is gone now too. It was the THIRD statement of a layout the kernel's topology model
# already states exactly, and it could only ever describe a fabric whose hosts divide evenly over
# s1-s4 -- pod-topo's four hosts sit on four different switches in four different /24s, so the
# formula would have attached every one of them to the wrong port while reporting nothing.
# `tools/test_workflow/test_topo_from_json.py` asserts that what the model produces here is
# element-for-element what the formula produced, at 4 hosts and at 128.


def load_fabric_model(package=None, host_count=None):
    """The topology model this proxy describes: the package's, or the one the host count picks.

    Same decision the Mininet side makes (p4_testbed_topo.fabric_model), through the same two
    functions, because a proxy and a fabric that chose different models is the 2026-08-21 defect
    -- routes computed for 128 hosts on a 4-host fabric, every topology view reading correct.
    """
    package = profile.current() if package is None else package
    if host_count is None:
        host_count = topo_from_json.host_count_override()
    return topo_from_json.load(app_package.topology_path(package, host_count))


def build_host_table(topo, model, package=None):
    """Tell `topo` where every host in `model` plugs in. Returns what it added, for tests.

    Injectable rather than inline so the equivalence with the formula it replaces is assertable
    without a TopologyManager, a model file or an import of this module's globals.
    """
    package = profile.current() if package is None else package
    attach = {name: (dpid, port) for name, dpid, port in topo_from_json.host_links(model)}
    added = []
    for name, ip, mac in topo_from_json.hosts(model):
        where = attach.get(name)
        if where is None:
            # Refused, not skipped. A host in the model with no access link is a host the proxy
            # would compute paths *to* and never be able to program a route for, and the symptom
            # is an empty path rather than an error. topo_from_json.host_links raises for a host
            # attached twice; this is the other half of that check.
            raise topo_from_json.TopologyModelError(
                f"host {name} ({ip}) has no access link in the topology model; the proxy would "
                f"route to it and never be able to install the rule")
        dpid, port = where
        mac_str = topo_from_json.mac_str(mac, name)
        topo.add_host(ip=ip, mac=mac_str, switch_dpid=dpid, port=port)
        added.append((ip, mac_str, dpid, port))
    return added


def switch_dpids(model):
    """The dpids this proxy expects, from the model. `(1, ..., 10)` for both baseline models."""
    return tuple(dpid for dpid, _name in topo_from_json.switches(model))


MODEL = load_fabric_model()
build_host_table(topo, MODEL)

# Links will be discovered dynamically via LLDP

api_routes.inject_topology(topo)
app.include_router(api_routes.router)

# [Co-developed with claude code -- Adam]
# There is deliberately no module-global `p4_clients` here any more. There used to be one,
# assigned once from startup()'s summary and iterated by shutdown_event -- a second copy of a
# mapping TopologyManager already owns. POST /p4/readopt/{dpid} replaces topo.switches[dpid]
# with a freshly built client, and that copy did not follow: shutdown then stopped the
# already-stopped old client and left the new one's channel and receiver thread running.
# topo.switches is the authority, so shutdown reads it directly. (The P4 power design notes, kept
# outside this repository, said this swap was safe because only api_routes and main held
# references -- main's reference was exactly the problem.)
# [Co-developed with claude code -- Adam]
# batch_size defaults to 1, which the emitter documents as byte-for-byte the old
# behaviour -- so with the variable unset nothing changes, and the A/B differs by one value.
#
# 🔴 An env var whose reader does not exist is this repo's most-repeated bug shape: NDTWIN_CLONE_DISABLE
# shipped a committed setter, committed docs and zero readers, so a run that set it was sampling
# normally while being labelled a zero point. This IS the reader. The gate does not take its
# existence on trust either -- it checks that the datagram count actually falls, which is the only
# evidence that the value reached the emitter.
sflow = SFlowEmitter(batch_size=int(os.environ.get("NDTWIN_SFLOW_BATCH", "1")))

#: How long to let mastership settle before pushing pipelines. bmv2 accepts the arbitration
#: message before it has finished electing, and a config push in that window is rejected.
MASTERSHIP_SETTLE_S = 1.0

#: How long startup waits, once for all switches together, for each client's arbitration to be
#: confirmed before it pushes a pipeline. A switch still unconfirmed after this gets no pipeline.
#: Its own number rather than the write deadline's, so retuning one does not move the other.
#: [Co-developed with claude code -- Adam]
MASTERSHIP_WAIT_S = 5.0

#: The switches this proxy expects, and how their gRPC ports are numbered. Derived from the
#: topology model rather than written as `range(1, 11)`: that literal was one of four copies of
#: "this fabric has ten switches" and the only one the proxy owned, so a fabric built from a
#: model with a different switch count left the proxy dialling ports nothing listens on and
#: ignoring switches that were up. Both 10-switch models produce (1, ..., 10), which
#: tests/test_app_package.py asserts. Named so a test can drive `startup` over two fake switches
#: without pretending there are ten. [Co-developed with claude code -- Adam]
DEFAULT_SWITCH_DPIDS = switch_dpids(MODEL)

# [Co-developed with claude code -- Adam]
# Imported, not written again. This was `DEFAULT_GRPC_PORT_BASE = 50050`, a second copy of the
# number p4_testbed_topo.py assigns from -- the fabric picks the ports and this file dials
# them, and nothing tied the two together. F-15 had to change that number (50051-50060 sat
# inside the kernel's ephemeral range, so switches randomly failed to bind); had the copies
# stayed, changing one of them would have left the proxy dialling ports no switch listens on,
# which presents as "the whole fabric is down" rather than as an edit that was half applied.
sys.path.insert(0, os.path.join(
    os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "mininet"))
from grpc_ports import GRPC_PORT_BASE  # noqa: E402
from grpc_ports import thrift_port as thrift_port_for  # noqa: E402

DEFAULT_GRPC_PORT_BASE = GRPC_PORT_BASE


def build_p4_client(dpid, port_base=DEFAULT_GRPC_PORT_BASE, package=None):
    """
    Construct (but do not start) the client for one switch.

    [Co-developed with claude code -- Adam]
    Extracted from build_p4_clients for POST /p4/readopt/{dpid}: after a power-cycle the old
    client object is unusable (closed channel, poisoned queue, dead receiver thread), and
    this is the single place that knows how a dpid becomes an address and a pair of artifact
    paths. Unstarted on purpose -- readopt owns its own start/settle/push sequence, and
    build_p4_clients starts its batch itself.

    The artefact paths and the election id now come from the app package. Without one that is
    `p4_src/build/ndtwin_switch.{p4info.txt,json}` and `(0, 1)` -- the two literals this call
    used to spell out -- so a baseline fabric builds the identical client.
    """
    package = profile.current() if package is None else package
    base_dir = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    p4info_path, json_path = package.pipeline_for(dpid, base_dir)
    client = P4RuntimeClient(
        device_id=dpid,
        grpc_addr=f'localhost:{port_base + dpid}',
        p4info_path=p4info_path,
        json_path=json_path,
        election_id=package.election_id,
        # 🔴 `external` means the exercise brought its own controller. This client then opens no
        # arbitration stream and refuses every write -- see P4RuntimeClient and startup() for
        # what that switches off and where it is disclosed.
        arbitration=package.arbitration,
    )
    # [Co-developed with claude code -- Adam]
    # GET /p4/register reads through bmv2's thrift service. p4_testbed_topo starts switch N on
    # grpc_ports.thrift_port(N), as it starts it on GRPC_PORT_BASE + N. A caller that dials another
    # gRPC base is not on that numbering, and its thrift ports are not known: None (the route then
    # answers 503 "no thrift port") rather than a port that belongs to a different scheme.
    client.thrift_port = thrift_port_for(dpid) if port_base == DEFAULT_GRPC_PORT_BASE else None
    # [Co-developed with claude code -- Adam]
    # Decided HERE, the one construction site -- startup builds every
    # client through this, and readopt's factory is this same function, so a power-cycled switch
    # is re-resolved against the p4info it now runs. A RouteBindingError out of this line is a
    # refusal, not a fallback to unbound: build_p4_clients lets it through and startup
    # dies with the same sentence pre-flight prints.
    client.bind_routes(route_binding_for(package, dpid, client.p4info, base_dir))
    return client


def declared_route_role(package):
    """The package's `roles.ipv4_route` (an app_package.RouteRole), or None.

    [Co-developed with claude code -- Adam] getattr rather than the property: a Package built by
    hand in a test, or any object standing in for one, may predate the field.
    """
    roles = getattr(package, "roles", None)
    return None if roles is None else roles.ipv4_route


def max_port_for(package, dpid):
    """The largest port the package's topology model gives switch `dpid`, or None.

    [Co-developed with claude code -- Adam] What `route_binding.resolve` checks the port
    parameter's width against. Host-facing and switch-facing ports
    both count: a route's output port is either.
    """
    model = load_fabric_model(package)
    ports = [port for _name, host_dpid, port in topo_from_json.host_links(model)
             if host_dpid == int(dpid)]
    for a, a_port, b, b_port in topo_from_json.switch_links(model):
        if a == int(dpid):
            ports.append(a_port)
        if b == int(dpid):
            ports.append(b_port)
    return max(ports) if ports else None


def route_binding_for(package, dpid, p4info, base_dir=None):
    """The RouteBinding switch `dpid` writes destination routes through, or None (unbound).

    [Co-developed with claude code -- Adam] The whole rule:

      * NDTwin's own pipeline                -> route_binding.BASELINE (roles do not apply);
      * a foreign pipeline + roles.ipv4_route -> route_binding.resolve() on THIS p4info, which
                                                 raises RouteBindingError rather than returning
                                                 something that does not fit;
      * a foreign pipeline without roles      -> None.
    """
    base_dir = proxy_root() if base_dir is None else base_dir
    if _pipeline_is_ndtwin(package, dpid, base_dir):
        return route_binding.BASELINE
    role = declared_route_role(package)
    if role is None:
        return None
    return route_binding.resolve(role.as_manifest(), p4info,
                                 max_port=max_port_for(package, dpid),
                                 where=f"s{dpid}: roles.ipv4_route")


# --- what this proxy is not doing, and why. [Co-developed with claude code -- Adam] ---------
#
# 🔴 SKIPPING IS NOT SILENCE. Under `control_plane.mode: external` the proxy deliberately does
# not push a pipeline, does not program a clone session, does not beacon LLDP, does not watch
# links and does not install routes -- every one of which is a thing the twin normally reports
# on. A switch with no telemetry reports zero samples; a fabric with no LLDP reports no links; a
# fabric with no routes reports empty paths. All three of those look EXACTLY like a fault, which
# is the defect of "reporting zero rather than reporting an error". So each skipped step
# is named here, returned by startup(), and served on `GET /p4/switch_state`.
#
# 🔴 THE NAMES LIVE HERE, ABOVE THE PIPELINE SECTION, because the per-switch disclosure below
# needs them. They used to sit further down, next to `_control_plane`, and every reader of them
# was a function body -- so a forward reference worked by accident of call order. A later
# change gave `pipeline_report_for` a `skipped` list, which is built from these at import time,
# and that is exactly the call that would have found them undefined.
#
#: The step names startup() reports. Written down rather than built from strings at the call
#: sites so that a step which stops being skipped, or starts being, changes this list too.
SKIP_PIPELINE = "pipeline_push"
SKIP_CLONE = "clone_session"
SKIP_TELEMETRY = "sflow_telemetry"
SKIP_LLDP = "lldp_discovery"
SKIP_WATCHDOG = "link_watchdog"
SKIP_ROUTES = "install_initial_routes"

#: Everything `external` turns off, in the order startup() would have done it.
EXTERNAL_SKIPS = (SKIP_PIPELINE, SKIP_CLONE, SKIP_TELEMETRY, SKIP_LLDP, SKIP_WATCHDOG,
                  SKIP_ROUTES)

#: What a FOREIGN pipeline turns off ON ONE SWITCH, reported in that switch's own `pipeline`
#: object rather than in the fabric-wide `control_plane.skipped`.
#:
#: 🔴 The distinction is the whole point and it was got wrong once. A mixed fabric -- one package
#: switch beside nine NDTwin ones -- DOES program a clone session, on the nine. Putting
#: `clone_session` in the fabric-wide list there says something about the whole fabric that is true
#: of one switch, and a reader who acts on it goes looking for a telemetry fault on nine switches
#: that have none.
FOREIGN_PIPELINE_SWITCH_SKIPS = (SKIP_CLONE, SKIP_TELEMETRY)

#: What a foreign pipeline ANYWHERE turns off for the WHOLE fabric. All three ride packet-out /
#: packet-in through a controller header a tutorials pipeline does not declare, and a beacon
#: leaves one switch to arrive at another -- so one foreign switch is enough to make the answer
#: no for every link.
FOREIGN_PIPELINE_FABRIC_SKIPS = (SKIP_LLDP, SKIP_WATCHDOG, SKIP_ROUTES)


# --- whose pipeline is on each switch. [Co-developed with claude code -- Adam] -------------
#
# A package may now name its own compiled artefacts per switch, and almost everything this proxy
# does to a switch assumes NDTwin's: the clone session targets a session ndtwin_switch.p4
# declares, the telemetry path reads a header only that program emits, LLDP rides packet-in /
# packet-out through a controller header a tutorials pipeline does not have at all (measured on
# the p4info: ndtwin_switch declares 2 controller_packet_metadata, `basic` and `source_routing`
# declare none), and install_initial_routes writes `MyIngress.ipv4_lpm` by name.
#
# So the question "is this switch running our pipeline" decides several branches below, and it
# has exactly one definition:


def proxy_root():
    """The p4_proxy directory -- what the package's relative artefact paths resolve against.

    Same derivation as `build_p4_client` and `default_journal_path`, named once so the three
    cannot answer differently for the same process.
    """
    return os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def _pipeline_is_ndtwin(package, dpid, base_dir=None):
    """
    Whether switch `dpid` runs NDTwin's own compiled pipeline under this package.

    [Co-developed with claude code -- Adam]
    🔴 ONE DEFINITION, ON `Package`. This used to compute the equivalence here, because
    `Package.pipeline_is_ndtwin` was being written on a parallel branch and importing it would
    have made this branch unable to run until the other landed. Both are merged, so the rule
    collapses onto its owner, and what is left here is the default for `base_dir`: every caller
    in this file means the p4_proxy root, and making each of them say so was ten chances to say
    something else.

    The predicate itself is a comparison of RESOLVED PATHS, not `spec.pipeline is not None` --
    see app_package.pipeline_is_ndtwin for why that distinction is not cosmetic.
    """
    base_dir = proxy_root() if base_dir is None else base_dir
    return package.pipeline_is_ndtwin(dpid, base_dir)


# --- where each switch's samples come from. [Co-developed with claude code -- Adam]
#
# One word, three readers: this proxy, the fabric bring-up (which hangs `tc ... action sample`
# filters and runs the psample emitter) and `ndt` (which writes the knob and prints it). They
# must agree per switch, because the two sources DOUBLE-COUNT if both run: the pipeline clones a
# sampled packet to the CPU port and the veth filter samples the same packet on the wire, and
# the kernel adds both into the same link's byte total. Nothing errors; every rate reads twice
# what it should, uniformly -- the exact shape the 2026-08-16 clone-stacking incident had.
#
#   none         nothing samples. The control arm of the three-group measurement.
#   cooperative  today's path: the P4 pipeline clones to the CPU, this proxy synthesises sFlow.
#   link         the switch-side veths are sampled instead; this proxy does NOT program a clone
#                session and does NOT register the switch with the emitter.
#   auto         per switch: NDTwin's pipeline -> cooperative, anybody else's -> link.

# 🔴 ONE IMPLEMENTATION, ON `app_package`. These four names and the two functions below were
# computed HERE at first, because app_package's `telemetry_source` was being written on a
# parallel branch, exactly as `pipeline_is_ndtwin` was. Both are merged, so the rule collapses
# onto its owner and what is left on this side is a re-export plus the refusal type.
#
# The values are RE-EXPORTED rather than re-spelled. A second `TELEMETRY_LINK = "link"` here would
# be a string that agrees with app_package's today and is free to stop agreeing, and the
# disagreement would present as a fabric that programs a clone session on a switch the emitter is
# also sampling -- every rate reading exactly double, no error anywhere.
TELEMETRY_AUTO = app_package.TELEMETRY_AUTO
TELEMETRY_NONE = app_package.TELEMETRY_NONE
TELEMETRY_COOPERATIVE = app_package.TELEMETRY_COOPERATIVE
TELEMETRY_LINK = app_package.TELEMETRY_LINK

#: What a RESOLVED source can be. `auto` is a rule, not an answer.
TELEMETRY_SOURCES = app_package.TELEMETRY_RESOLVED
#: Everything that may be WRITTEN, knob or package -- `auto` included.
TELEMETRY_WORDS = app_package.TELEMETRY_SOURCES

#: The knob `ndt up p4 --telemetry <word>` writes, beside `host_count_override` and the app package
#: knob. app_package's path, not a second one: three processes agreeing on a word is the entire
#: point, and they cannot agree on it through two different files.
TELEMETRY_KNOB_PATH = app_package.TELEMETRY_KNOB_PATH


class TelemetryConfigError(RuntimeError):
    """
    The telemetry configuration is one this proxy will not start under.

    [Co-developed with claude code -- Adam]
    🔴 A REFUSAL, NOT A WARNING. Both cases it covers -- a knob or a package
    naming a word that is not a telemetry source, and a switch asked for `cooperative` whose
    program has no controller header -- produce a fabric that comes up, connects, pushes
    pipelines, accepts a clone session and then reports ZERO samples for the whole run. A
    warning about that scrolls past in a tmux pane and the measurement it silently spoiled is
    discovered days later, if at all -- as on 2026-08-20, when a clone session truncating at
    128 bytes gave zero telemetry on every edge and nothing logged an error.

    🔴 IT IS ALSO THE TRANSLATION OF `AppPackageError`. The rule lives in
    app_package now, and that module raises its own type for a bad word. Letting it through
    unwrapped would mean startup's refusal path and the package loader's shared one exception
    class, and a reader of a traceback could not tell "the package is malformed" from "the
    telemetry this fabric was asked for cannot be delivered". Same message, own type.
    """


def read_telemetry_knob(path=None):
    """The telemetry word this machine is configured for, or None when nothing says.

    [Co-developed with claude code -- Adam]
    `app_package.read_telemetry_knob`, with its refusal re-typed. Not re-implemented: see the block
    comment above. Note the one behaviour that changed at the collapse -- app_package's reader
    answers `None` for a knob file that exists and carries no directive line, where the earlier
    proxy-side copy refused it. app_package's is the one implementation now, and `ndt` (the only
    writer) deletes the file rather than emptying it, so an empty one is a half-finished write that
    resolves to "the package decides" instead of stopping the fabric. Recorded here because it is a
    real difference from what the proxy-side copy did, not a detail.
    """
    try:
        # 🔴 THE DEFAULT IS RESOLVED HERE, not left to app_package's own default. The two are
        # the same path by construction (see TELEMETRY_KNOB_PATH above), and passing it makes
        # the module attribute the single place a test -- or a future `ndt` that moves the file
        # -- can redirect. Leaving it None would silently ignore anything set on this module.
        return app_package.read_telemetry_knob(path or TELEMETRY_KNOB_PATH)
    except app_package.AppPackageError as exc:
        raise TelemetryConfigError(str(exc)) from exc


def _telemetry_source(package, dpid, knob_path=None, base_dir=None):
    """
    Where switch `dpid`'s samples come from: `none`, `cooperative` or `link`. Never `auto`.

    [Co-developed with claude code -- Adam]
    One line of delegation, and `test_startup.TheOneImplementationTest` is the permanent guard
    that it stays one: it walks a grid of (package declaration, knob word, NDTwin/foreign dpid)
    and asserts this answer equals `app_package.telemetry_source`'s. That test is trivially true
    while this body is a call -- which is the point. It fails the day somebody re-forks the rule
    here, which is what the earlier proxy-side copy was.
    """
    try:
        return app_package.telemetry_source(
            package, dpid,
            knob_path=knob_path or TELEMETRY_KNOB_PATH,
            base_dir=proxy_root() if base_dir is None else base_dir)
    except app_package.AppPackageError as exc:
        raise TelemetryConfigError(str(exc)) from exc


def _p4info_fingerprint(path):
    """`sha256[:16]` of a p4info file, or None if it cannot be read.

    A stable identifier for "which program is this", following the rule that a benchmark names
    its binary. The bmv2 JSON is deliberately NOT fingerprinted: it carries the absolute path of
    the source in a `program` field, so the same program compiled in two directories has two
    hashes and the difference says nothing.
    """
    try:
        with open(path, "rb") as fh:
            return hashlib.sha256(fh.read()).hexdigest()[:16]
    except OSError:
        return None


def pipeline_carries_telemetry(package, dpid, base_dir=None):
    """Whether switch `dpid`'s program declares the cooperative header.

    [Co-developed with claude code -- Adam]
    Answered from the FILE, so it can be asked before a client exists -- which is what
    `readopt_switch` and the pre-startup disclosure both need. A client that does exist has the
    same answer in `client.packet_in_ids`, and startup uses that one: it is the p4info that
    client will actually talk with.
    """
    base_dir = proxy_root() if base_dir is None else base_dir
    p4info_path, _json_path = package.pipeline_for(dpid, base_dir)
    return p4_client_module.pipeline_carries_telemetry(p4info_path)


def switch_skips_for(package, dpid, ndtwin=None, cooperative=None, base_dir=None):
    """
    The two per-switch steps that were (or will be) skipped on this switch. ONE DEFINITION.

    [Co-developed with claude code -- Adam]
    🔴 This list is what was ACTUALLY
    skipped for this switch, not a restatement of whose pipeline it runs. The difference is the
    whole of the include: a switch running the exercise's own program that has
    `#include "ndtwin_telemetry.p4"` in it CAN clone to the CPU port, and under
    `telemetry.source: cooperative` it gets a clone session and an sFlow registration like any
    NDTwin switch -- so saying it skipped them would be false, and an earlier version said it.

    Four cases, and the first three are the original ones, unchanged:

      * NDTwin's own pipeline               -> []            (nothing was skipped)
      * `external`                          -> both          (nothing is programmed at all, and
                                                              `control_plane.skipped` says so
                                                              fabric-wide)
      * foreign, source is not cooperative  -> both          (`basic` under `auto` resolves to
                                                              `link`: live-p1/02 unchanged)
      * foreign, cooperative, header present-> []            (cooperative telemetry)

    `cooperative` is passed by startup, which KNOWS what it did; left None it is predicted from
    the resolved source and the program's own p4info, which is what the endpoint answers with
    before startup has run. Predicting and recording through one function is deliberate: two
    would be free to disagree, and the disagreement would be a disclosure that contradicts the
    fabric.
    """
    base_dir = proxy_root() if base_dir is None else base_dir
    if ndtwin is None:
        ndtwin = _pipeline_is_ndtwin(package, dpid, base_dir)
    if ndtwin:
        return []
    if package.read_only:
        return sorted(FOREIGN_PIPELINE_SWITCH_SKIPS)
    if cooperative is None:
        try:
            cooperative = (_telemetry_source(package, dpid, base_dir=base_dir)
                           == TELEMETRY_COOPERATIVE
                           and pipeline_carries_telemetry(package, dpid, base_dir))
        except TelemetryConfigError:
            # A knob nobody can read stops the fabric at startup. Until then the honest answer
            # is the conservative one: this switch is running somebody else's program and we
            # have not established that it can carry our telemetry.
            cooperative = False
    return [] if cooperative else sorted(FOREIGN_PIPELINE_SWITCH_SKIPS)


def pipeline_report_for(dpid, package=None):
    """
    What `GET /p4/switch_state` says about one switch's pipeline.

    [Co-developed with claude code -- Adam]
    `skipped` is PER SWITCH and is not the same list as `control_plane.skipped`. The clone
    session and the sFlow registration are programmed into one switch's own PRE, so on a mixed
    fabric they are skipped for the package's switches and done for everybody else -- which is a
    sentence about a switch, not about a fabric. Empty for an NDTwin switch, and emitted anyway:
    `[]` says "nothing was skipped here", and an absent key cannot be told from a proxy too old
    to have one.
    """
    package = profile.current() if package is None else package
    base_dir = proxy_root()
    p4info_path, _json_path = package.pipeline_for(dpid, base_dir)
    ndtwin = _pipeline_is_ndtwin(package, dpid, base_dir)
    return {"ndtwin": ndtwin,
            "p4info": p4info_path,
            "p4info_sha256": _p4info_fingerprint(p4info_path),
            "skipped": switch_skips_for(package, dpid, ndtwin=ndtwin, base_dir=base_dir)}


def package_entries_path(package, dpid):
    """The runtime-entries file this package declares for one switch, or None."""
    for spec in package.switches:
        if spec.dpid == int(dpid):
            return spec.entries
    return None


def apply_package_entries(client, entries_path):
    """
    Write every entry a package declares for one switch. Returns counts; never raises.

    [Co-developed with claude code -- Adam]
        {"applied": n, "failed": n, "errors": ["<table>: <reason>", ...]}

    🔴 One refused entry does not stop the rest, and it does not take startup down either. A
    tutorials runtime file is a list of independent rules: `ipv4_lpm` entries for four hosts plus
    a default action, say. Stopping at the first failure would leave a fabric programmed up to an
    arbitrary point with no record of where, and raising would put us back in the state the
    per-switch guard around the pipeline push was written to fix -- one switch's problem ending
    the whole proxy's startup.

    Each failure is printed AND counted AND named in `errors`. The count reaches
    `GET /p4/switch_state` as `table_entries.failed`, because "the package's rules are not on
    this switch" has to be a number somewhere: a fabric that forwards nothing because five
    inserts were refused looks, from every other view, exactly like a fabric whose links are
    down.
    """
    out = {"applied": 0, "failed": 0, "errors": []}
    if not entries_path:
        return out
    try:
        with open(entries_path) as fh:
            doc = json.load(fh)
    except (OSError, ValueError) as exc:
        # Counted as neither applied nor failed, because with no file there is no denominator:
        # how many entries it held is exactly what could not be read. `errors` is the disclosure,
        # and app_package.load already refuses a package whose entries file will not parse, so
        # reaching this means the file changed under a running proxy.
        out["errors"].append(f"{entries_path} could not be read: {type(exc).__name__}: {exc}")
        print(f"[Proxy Agent] switch {getattr(client, 'device_id', '?')}: {out['errors'][-1]}")
        return out
    entries = doc.get("table_entries") or []
    for index, spec in enumerate(entries):
        table = spec.get("table") if isinstance(spec, dict) else None
        op = spec.get("op", "insert") if isinstance(spec, dict) else "insert"
        try:
            # [Co-developed with claude code -- Adam] These are the package's own entries, so
            # they are `boot` writes: the one owned-table exception (a package route table's
            # default action) is for exactly this caller. Scoped by the `with`, not by a keyword,
            # so a client that does not know the word keeps working.
            with p4_client_module.entry_source(p4_client_module.ENTRY_SOURCE_BOOT):
                client.write_table_entry(spec, op, writer=WRITER_PACKAGE)
            out["applied"] += 1
        except Exception as exc:  # noqa: BLE001 -- one entry must not cost the other four
            out["failed"] += 1
            out["errors"].append(f"entry {index} ({table}): {type(exc).__name__}: {exc}")
            print(f"[Proxy Agent] switch {getattr(client, 'device_id', '?')}: table entry "
                  f"{index} into {table} was NOT applied -- {type(exc).__name__}: {exc}")
    return out


def build_p4_clients(dpids=DEFAULT_SWITCH_DPIDS, port_base=DEFAULT_GRPC_PORT_BASE):
    """
    Connect to each bmv2 switch and return {dpid: client} for the ones that came up.

    [Co-developed with claude code -- Adam]
    Split out of `startup` as the injection point for tests: everything else in startup is
    decision-making about which switches to claim, and this is the only part that needs a real
    gRPC channel. Note that grpc connects lazily, so a client returned here has *not* been
    proven reachable -- `set_forwarding_pipeline_config` in startup is the first real round trip.
    """
    clients = {}
    for i in dpids:
        try:
            client = build_p4_client(i, port_base)
            client.start(push_config=False)
            clients[i] = client
        except route_binding.RouteBindingError as e:
            # [Co-developed with claude code -- Adam] A package whose
            # roles do not fit a switch's p4info REFUSES startup -- the one exception this loop
            # does not turn into "that switch is down". Swallowed here it would become a fabric
            # with one switch missing and no word about why; raised, uvicorn stops on the same
            # sentence tools/p4_exercise/preflight.py prints for the same package.
            print(f"[Proxy Agent] REFUSING to start: {e}")
            raise
        except Exception as e:
            print(f"[Proxy Agent] Failed to connect to Switch {i}: {e}")
    return clients


# The emitter itself, for GET /sflow/stats. [Co-developed with claude code -- Adam]
# The send-side counters have to be readable. sflow_emitter.py was left untouched when this
# reader was added, because four measurement rounds had been taken against its contents.
api_routes.inject_emitter(sflow)


#: The live control-plane report, served on `GET /p4/switch_state`. `skipped` is None until
#: startup() has run, and that is not the same statement as `[]`: "nothing was skipped" and
#: "nobody has started yet" are the two answers this disclosure exists to keep apart.
_control_plane = {"mode": profile.current().mode, "package": profile.current().dir,
                  "skipped": None}


def control_plane_report():
    """What the proxy is and is not doing to this fabric. A copy, so a reader cannot edit it."""
    return dict(_control_plane)


def _record_control_plane(package, skipped):
    _control_plane.update({"mode": package.mode, "package": package.dir,
                           "skipped": sorted(skipped)})
    return control_plane_report()


def entries_recorded_report():
    """{dpid as string: entries the package declares}. How many, never which."""
    return profile.current().entries_recorded()


# --- what is running on each switch, and what got written to it ----------------------------
# [Co-developed with claude code -- Adam]
#
# Two more per-switch disclosures, for the same reason `entries_recorded` exists: under a foreign
# pipeline this proxy stops doing several things, and every one of them presents downstream as a
# fault rather than as a decision.
#
#   pipeline       {"ndtwin": bool, "p4info": <abs>, "p4info_sha256": <16 hex>}
#   table_entries  {"recorded", "applied", "failed", "api_writes", "journaled"}
#
# `journaled` was False and emitted anyway (by design, 2026-09-18) while nothing replayed an
# entry after a proxy restart. It is COMPUTED (`table_journals.journaled`): true when every accepted
# API write of this boot is in a journal that the next startup or readopt replays, and `journal`
# beside it says what was recorded and what the last replay put back.

#: Accepted `POST /p4/table_entry` writes, per switch, for the life of this process. Separate
#: from `applied`, which counts only what the package's own entries file put on the switch: an
#: operator asking "where did these rules come from" is asking exactly which of the two, and one
#: combined number cannot answer it.
_api_writes = {}

#: 🔴 `+= 1` is a read, an add and a store, and the store is not the read's turn of the GIL.
#: `POST /p4/table_entry` runs its write on FastAPI's threadpool, so two operators posting at
#: once can both read 4 and both write 5 -- one rule counted zero times. Every other dict here
#: is written by startup alone, on the event loop, one whole key at a time; this is the only
#: read-modify-write in the file. Three lines, no test: a lock has no observable behaviour to
#: assert that would not just be re-running the race. [Co-developed with claude code -- Adam]
_api_writes_lock = threading.Lock()


# --- the table-entry journal. [Co-developed with claude code -- Adam] -----------------------
#
# POST /p4/table_entry records every accepted write here, one file per switch, and startup and
# readopt replay it: `confirm_fabric` before the first push, then
# `replay_table_journal` for each switch after the package's own entries.

#: Under `.run/` for the reason the routing journal is: per-machine state, gitignored there.
DEFAULT_TABLE_JOURNAL_RELPATH = os.path.join(".run", "table_entry_journal")


#: This boot's fabric generation G: the one cookie every pipeline push
#: of this process carries, and every journal header names. None until `confirm_fabric` has run.
_generation = {"cookie": None}

#: dpid -> what that switch answered COOKIE_ONLY with before this boot's push, as
#: `rule_journal.cookie_before_push` reads it: {"cookie": int or None, "unknown": None or why}.
#: Written by `confirm_fabric`. [Co-developed with claude code -- Adam]
_cookies_before_push = {}


def mint_fabric_cookie():
    """A new fabric generation: 64 random bits, never 0."""
    return secrets.randbits(64) or 1


def table_journal_header(dpid, package=None):
    """
    What a switch's journal file says it was made against: its p4info and entries-file digests,
    this boot, and this boot's fabric generation. Allowed to come back thin -- a header that
    cannot be built must not lose the record that triggered it -- so every field degrades to None
    on its own.
    """
    out = {"boot_id": boot_identity.BOOT_ID,
           "fabric_cookie": rule_journal.cookie_hex(_generation["cookie"])}
    try:
        package = profile.current() if package is None else package
        p4info_path, _json_path = package.pipeline_for(dpid, proxy_root())
        out["p4info_sha256"] = _p4info_fingerprint(p4info_path)
        entries = package_entries_path(package, dpid)
        out["entries_sha256"] = _p4info_fingerprint(entries) if entries else None
    except Exception:  # noqa: BLE001
        pass
    return out


def build_table_journals(env=None):
    """
    The per-switch table-entry journals this proxy records API writes into.

    `env` is injectable for the reason `build_rule_journal`'s is. The directory is derived with
    `proxy_root()`, not by repeating `default_journal_path`'s own derivation, so a change to where
    the routing journal lives cannot move this one.
    """
    if env is None:
        env = os.environ
    directory = (str(env.get(TABLE_JOURNAL_DIR_ENV_VAR, "")).strip()
                 or os.path.join(proxy_root(), DEFAULT_TABLE_JOURNAL_RELPATH))
    return TableJournals(directory, enabled=table_journal_enabled(env),
                         read_only=lambda: profile.current().read_only,
                         header_for=table_journal_header)


table_journals = build_table_journals()


def _cookie_seen(client):
    """What one switch's COOKIE_ONLY says: ("cookie", int | None) or ("error", text)."""
    return rule_journal.cookie_seen(client)


def confirm_fabric(clients, journals, package, mint=None):
    """
    The table-entry journal's step 0: which switches are still the fabric their journal was
    written on, and this boot's fabric generation G. Run BEFORE the push loop, for EVERY client
    -- one that will turn out broken, or does not answer at all, included -- and never on an
    external control plane (that fabric is not ours to read a journal against, and its files
    are not touched).

    Per switch: COOKIE_ONLY's answer against its journal header (`rule_journal.cookie_verdict`);
    then one G for the fabric (`rule_journal.fabric_generation`); then, under the switch's
    lock, a confirmed switch's header is rewritten to name this boot and an unconfirmed one's
    file is set aside for a header with nothing under it (`TableJournals.settle`). Every client
    then pushes with G. Returns `(G, {dpid: verdict})`.
    """
    mint = mint_fabric_cookie if mint is None else mint
    verdicts = {}
    seen_before = {}
    for dpid, client in clients.items():
        header, _records, _unreadable = journals.journal_for(dpid).read()
        seen = _cookie_seen(client)
        verdicts[dpid] = rule_journal.cookie_verdict(header, seen)
        # What the Ryu-path loss record needs, kept before the table-entry journal's own rules
        # rewrite the verdict. [Co-developed with claude code -- Adam]
        seen_before[dpid] = rule_journal.cookie_before_push(seen)
    if not journals.enabled:
        # DESIGN 5.4 step 0: a boot that records nothing cannot vouch for
        # what it leaves behind -- a delete made now would be undone by the next start that
        # replays -- so with the journal off every switch is unconfirmed and its file set aside.
        # [Co-developed with claude code -- Adam]
        verdicts = {dpid: dict(v, confirmed=False, reason="the table-entry journal is off")
                    for dpid, v in verdicts.items()}
    generation, verdicts = rule_journal.fabric_generation(verdicts, mint)
    _generation["cookie"] = generation
    # What each switch held before this boot pushes anything: the generation its tables are
    # under, and so which Ryu-path journal records the push is about to wipe (startup's
    # close_ryu_generation). Replaced whole on every call. [Co-developed with claude code -- Adam]
    _cookies_before_push.clear()
    _cookies_before_push.update(seen_before)
    for dpid, client in clients.items():
        client.pipeline_cookie = generation
        verdict = verdicts[dpid]
        with journals.journal_for(dpid).lock:
            journals.settle(dpid, verdict, table_journal_header(dpid, package))
        print(f"[Proxy Agent] switch {dpid}: table-entry journal "
              + ("confirmed by the pipeline cookie" if verdict["confirmed"]
                 else f"set aside, nothing will be replayed ({verdict['reason']})"))
    return generation, verdicts


def _replay_write(client, spec, op):
    """One journaled entry back onto the switch, through the writer, as a `replay` write."""
    with p4_client_module.entry_source(p4_client_module.ENTRY_SOURCE_REPLAY):
        return client.write_table_entry(spec, op, writer=WRITER_PACKAGE)


def _refusal_reason(exc):
    """What a replay report says about a write the switch refused: the per-update reason when
    the switch gave one (`p4rt_error`), the gRPC status name otherwise."""
    p4rt = api_routes._p4rt_error(exc)
    if p4rt is not None:
        return f"{p4rt['code']}: {p4rt['message']}"
    name = api_routes._grpc_status_name(exc)
    return name if name is not None else f"{type(exc).__name__}: {exc}"


def _already_exists(exc):
    """Whether a refused write's per-update reason is ALREADY_EXISTS (bmv2's answer to an insert of
    an entry that is there)."""
    p4rt = api_routes._p4rt_error(exc)
    return p4rt is not None and p4rt.get("code") == "ALREADY_EXISTS"


def _outcome_unknown(exc):
    """Whether a failed write carries no answer about the entry: a gRPC status with no per-update
    error (DEADLINE_EXCEEDED, UNAVAILABLE, ...). Such a write may have landed (p4_client's
    RPC_TIMEOUT_S note), so the replay keeps its record. A refusal the writer made before the
    wire is not a gRPC status, and the switch's own per-update refusal is an answer."""
    return api_routes._grpc_status_name(exc) is not None and api_routes._p4rt_error(exc) is None


def replay_table_journal(client, dpid, journals, package, when):
    """
    The replay for one switch whose pipeline was just pushed: its journal's net
    entries go back on (`TableJournals.replay`), after the package's own entries. The caller
    holds the switch's lock. A journal that is off replays nothing and says so. Returns the
    report.
    """
    if not journals.enabled:
        return journals.note_skipped(dpid, "the table-entry journal is off", when)
    report = journals.replay(dpid, lambda spec, op: _replay_write(client, spec, op),
                             table_journal_header(dpid, package), api_routes._is_not_found,
                             when, describe=_refusal_reason, is_already_exists=_already_exists,
                             outcome_unknown=_outcome_unknown)
    print(f"[Proxy Agent] switch {dpid}: table-entry journal replay {report['status']}, "
          f"{report['succeeded']}/{report['attempted']} net entries back"
          + (f" ({report['skipped_reason']})" if report.get("skipped_reason") else ""))
    return report


def _describe_pipelines(package, dpids):
    return {str(dpid): pipeline_report_for(dpid, package) for dpid in dpids}


def _record_pipeline_skips(dpid, skipped):
    """Re-record one switch's `pipeline.skipped` from what startup actually did to it.

    [Co-developed with claude code -- Adam]
    `_describe_pipelines` fills this in before anything is done, by PREDICTING the telemetry
    decision (see `switch_skips_for`). The prediction and the record come out of the same
    function, so they cannot disagree about shape -- but the record is the one that saw the
    clone session succeed or not, so it is the one that stands.
    """
    entry = _pipelines.get(str(dpid))
    if entry is not None:
        entry["skipped"] = skipped


def _blank_entry_counts(package):
    return {dpid: {"recorded": count, "applied": 0, "failed": 0}
            for dpid, count in package.entries_recorded().items()}


#: Filled at import so the endpoint can answer before startup() has run -- the kernel polls it
#: from the moment the port is open -- and re-recorded by startup() against the switches that
#: actually connected.
_pipelines = _describe_pipelines(profile.current(), DEFAULT_SWITCH_DPIDS)
_table_entries = _blank_entry_counts(profile.current())


def pipelines_report():
    """{dpid as string: what that switch's pipeline is}. A copy per switch."""
    return {dpid: dict(entry) for dpid, entry in _pipelines.items()}


def _dpid_order(key):
    return (0, int(key), "") if str(key).isdigit() else (1, 0, str(key))


def table_entries_report():
    """{dpid as string: how many entries were declared, applied, refused and POSTed}."""
    out = {}
    for dpid in sorted(set(_table_entries) | set(_api_writes) | table_journals.known_dpids(),
                       key=_dpid_order):
        counts = _table_entries.get(dpid, {"recorded": 0, "applied": 0, "failed": 0})
        out[dpid] = {"recorded": counts.get("recorded", 0),
                     "applied": counts.get("applied", 0),
                     "failed": counts.get("failed", 0),
                     "api_writes": _api_writes.get(dpid, 0),
                     # `journaled` is a CLAIM that an entry survives a restart: true while every
                     # accepted API write of this boot is in the journal that startup and readopt
                     # replay (`table_journals.journaled`, through rule_journal's
                     # TABLE_JOURNAL_REPLAYS). `journal`, beside it, says what was recorded and
                     # what the last replay put back. [Co-developed with claude code -- Adam]
                     "journaled": table_journals.journaled(dpid),
                     "journal": table_journals.report(dpid)}
    return out


def note_api_table_entry_write(dpid):
    """One accepted `POST /p4/table_entry`. Called by the route, never by startup."""
    key = str(dpid)
    with _api_writes_lock:
        _api_writes[key] = _api_writes.get(key, 0) + 1
        return _api_writes[key]


def _record_table_entries(dpid, recorded, applied, failed):
    _table_entries[str(dpid)] = {"recorded": recorded, "applied": applied, "failed": failed}


# --- what telemetry each switch has, and why -------------------------------------------------
# [Co-developed with claude code -- Adam]
#
# 🔴 THE SAME ARGUMENT AS `pipeline.skipped`, one layer up. A switch with `link` telemetry has no
# clone session and is not registered with the emitter, and every one of those absences is also
# what a BROKEN cooperative switch looks like. `pipeline.skipped` already names the two steps --
# and it stays exactly as it was, because they really were skipped -- but it
# cannot say WHY, and "why" is the whole difference between a decision and a fault.
#
#   telemetry  {"source", "clone_session", "sflow_registered", "packet_in_ids", "reason"}
#
# `packet_in_ids` is the five metadata ids this switch's own p4info gave, or null for a program
# that declares no controller header. It is disclosed because they are a per-switch fact now:
# "the proxy reads field `egress_port` as id 3" used to be a constant anybody could look up in
# the source, and is now an answer that depends on which program is loaded.

#: {dpid as string: the object above}. Written by startup(), read by the endpoint.
_telemetry = {}

#: Where the fabric bring-up writes what its psample emitter is doing. Read, never written, by
#: this process: the emitter is link_telemetry's and lives in the topology script's
#: process tree. Absent is the ordinary answer -- no `link` switch, no manifest.
#:
#: 🔴 LINK_TELEMETRY'S CONSTANT, NOT A COPY OF ITS VALUE. An earlier version spelled the path
#: here and read the document with a shape taken from a prose description rather than from the
#: writer; it iterated `switches` as a dict when it is a LIST of objects, which produced a
#: list of stringified dicts -- silently wrong, not None, and no fixture could catch it because
#: the fixture was hand-written to the same wrong shape.
LINK_TELEMETRY_MANIFEST = link_telemetry.LINK_TELEMETRY_MANIFEST


def _telemetry_blank(package, dpids):
    """What `telemetry` says before startup has asked a switch anything.

    Resolvable without a client -- the source is a function of the knob, the package and the
    dpid -- so the endpoint answers the kernel's first poll with the truth rather than with a
    null that a reader cannot tell from "this proxy is too old to say".
    """
    out = {}
    for dpid in dpids:
        try:
            source = _telemetry_source(package, dpid)
        except TelemetryConfigError as exc:
            # Recorded, not raised: this runs at import, and a knob nobody can read must fail
            # the STARTUP (where it is a refusal with a message) rather than the module import,
            # which would leave the proxy dead with a traceback and no endpoint to ask.
            out[str(dpid)] = {"source": None, "clone_session": False, "sflow_registered": False,
                              "packet_in_ids": None, "reason": str(exc)}
            continue
        out[str(dpid)] = {"source": source, "clone_session": False, "sflow_registered": False,
                          "packet_in_ids": None,
                          "reason": "startup has not reached this switch yet"}
    return out


def _record_telemetry(dpid, source, clone_session, sflow_registered, packet_in_ids, reason):
    _telemetry[str(dpid)] = {"source": source,
                             "clone_session": bool(clone_session),
                             "sflow_registered": bool(sflow_registered),
                             "packet_in_ids": packet_in_ids,
                             "reason": reason}


def telemetry_report():
    """{dpid as string: that switch's telemetry disclosure}. A copy per switch."""
    return {dpid: dict(entry) for dpid, entry in _telemetry.items()}


def link_emitter_report(path=None):
    """
    A summary of link_telemetry's psample emitter, or None when there is no manifest.

    [Co-developed with claude code -- Adam]
    Read through link_telemetry's own `read_manifest`, and the shape is its `manifest_document`:
    `pid`, `rate`, and `switches` as a LIST of {dpid, name, agent_ip, ports}. What is reported is
    the sorted dpids -- the identifier every other reader of this endpoint already uses.

    🔴 `alive` IS A LIVE CHECK, AND IT IS LINK_TELEMETRY'S CHECK. A manifest left behind by a
    bring-up that died claims the emitter is running just as confidently as one written a second
    ago, and `link` telemetry with a dead emitter samples into nothing: zero on every edge, no error
    anywhere. `link_telemetry.process_is_the_emitter` reads that one pid's `/proc/<pid>/cmdline` and
    so answers "this number is the emitter NOW" rather than "a process has this number" -- pids are
    recycled, and this fabric's teardown signals the number it wrote down. (An earlier
    version used `os.path.exists(f"/proc/{pid}")`, which cannot tell the two apart.)
    It is a read of ONE pid we were given, never a scan for a pattern -- `pkill -f` / `pgrep -f`
    are forbidden in this repo and this is the shape that makes them unnecessary.

    🔴 AND IT IS LINK_TELEMETRY'S `emitter_is_running(document)`, which compares the argv and
    start time the bring-up recorded (decided 2026-09-27) -- the same test the root teardown applies
    before it signals, so this field cannot call a process "alive" that the teardown would not
    stop. [Co-developed with claude code -- Adam]
    """
    document = link_telemetry.read_manifest(path or LINK_TELEMETRY_MANIFEST)
    if document is None:
        return None
    pid = document.get("pid")
    switches = document.get("switches")
    dpids = []
    if isinstance(switches, list):
        for entry in switches:
            if isinstance(entry, dict) and entry.get("dpid") is not None:
                dpids.append(entry["dpid"])
    return {"manifest": path or LINK_TELEMETRY_MANIFEST,
            "pid": pid,
            "alive": link_telemetry.emitter_is_running(document),
            # ints, sorted, because `switch_state`'s own switch map is keyed by dpid and a
            # reader comparing the two should not have to parse a name out of a string.
            "switches": sorted(dpids),
            "rate": document.get("rate")}


def control_plane_telemetry(package=None, knob_path=None, manifest_path=None):
    """
    The fabric-wide half of the telemetry disclosure: what was asked for, and who is emitting.

    [Co-developed with claude code -- Adam]
    `knob` and `package` are the two INPUTS to `_telemetry_source`, reported separately from the
    per-switch answers they produce. A reader looking at a fabric that is sampling nothing has to
    be able to tell "nobody asked for telemetry" from "somebody asked and it did not happen", and
    a resolved word per switch cannot answer the first.
    """
    package = profile.current() if package is None else package
    try:
        knob = read_telemetry_knob(knob_path)
    except TelemetryConfigError as exc:
        knob = f"refused: {exc}"
    try:
        declared = getattr(package, "telemetry_source", None)
    except Exception:  # noqa: BLE001 -- a disclosure must not raise
        declared = None
    return {"knob": "absent" if knob is None else knob,
            "package": declared,
            "link_emitter": link_emitter_report(manifest_path)}


# --- the PRE entries a package declares. [Co-developed with claude code -- Adam] --------------
#
# 🔴 NOT TABLE ENTRIES, AND THE DIFFERENCE IS WHY THEY ARE APPLIED WHERE TABLE ENTRIES ARE NOT.
# A package's `table_entries` name tables inside the exercise's own program, so on an NDTwin
# pipeline they are recorded and deliberately never written (`MyIngress.ipv4_lpm` in `basic.p4`
# is not the one in `ndtwin_switch.p4` even though the strings match). A multicast group and a
# clone session are TARGET-level objects in the PRE: they have no program in them at all, they
# exist on every pipeline, and an exercise whose group is missing forwards nothing to the hosts
# that group was for -- the tutorials `multicast` exercise is exactly that, h1 to h2/h3/h4.

#: {dpid as string: {"multicast": {...}, "clone": {...}}}, each with recorded/applied/failed.
_pre_entries = {}

PRE_ENTRY_KINDS = ("multicast", "clone")


def _blank_pre_counts():
    return {kind: {"recorded": 0, "applied": 0, "failed": 0} for kind in PRE_ENTRY_KINDS}


def pre_entries_report():
    """{dpid as string: how many PRE entries were declared, programmed and refused}."""
    return {dpid: {kind: dict(counts) for kind, counts in entry.items()}
            for dpid, entry in _pre_entries.items()}


def _record_pre_entries(dpid, counts):
    _pre_entries[str(dpid)] = {kind: dict(counts.get(kind, {"recorded": 0, "applied": 0,
                                                            "failed": 0}))
                               for kind in PRE_ENTRY_KINDS}


def read_pre_entries(entries_path):
    """The `multicast_group_entries` / `clone_session_entries` a runtime file declares.

    Returns `{"multicast": [...], "clone": [...]}`; empty lists when the file has neither, which
    is every tutorials exercise but `multicast` and `flowcache`. Never raises: a file that will
    not parse is already refused by `app_package.load`, so reaching that here means it changed
    under a running proxy and the caller counts it as zero declared rather than dying.
    """
    out = {"multicast": [], "clone": []}
    if not entries_path:
        return out
    try:
        with open(entries_path) as fh:
            doc = json.load(fh)
    except (OSError, ValueError):
        return out
    if isinstance(doc, dict):
        out["multicast"] = list(doc.get("multicast_group_entries") or [])
        out["clone"] = list(doc.get("clone_session_entries") or [])
    return out


def apply_package_pre_entries(client, entries_path):
    """
    Program every multicast group and clone session a package declares. Returns counts.

    [Co-developed with claude code -- Adam]
        {"multicast": {"recorded", "applied", "failed"}, "clone": {...}, "errors": [...]}

    One refusal does not stop the rest, for `apply_package_entries`' reason: a runtime file is a
    list of independent objects and stopping half way leaves a fabric programmed to an arbitrary
    point with no record of where.

    🔴 A FAILURE IS COUNTED AS A FAILURE. `write_multicast_group` returns False for a switch that
    refused the write, and False is falsy in the same way a successful write of zero groups is --
    so the count is taken from the return value explicitly rather than from "did anything raise".
    A group counted as applied that is not on the switch makes `pre_entries.failed == 0` a
    sentence about nothing.
    """
    out = {"multicast": {"recorded": 0, "applied": 0, "failed": 0},
           "clone": {"recorded": 0, "applied": 0, "failed": 0},
           "errors": []}
    declared = read_pre_entries(entries_path)
    out["multicast"]["recorded"] = len(declared["multicast"])
    out["clone"]["recorded"] = len(declared["clone"])
    dpid = getattr(client, "device_id", "?")

    for index, spec in enumerate(declared["multicast"]):
        spec = spec if isinstance(spec, dict) else {}
        try:
            ok = client.write_multicast_group(spec.get("multicast_group_id"),
                                              spec.get("replicas") or [],
                                              spec.get("op", "insert"))
        except Exception as exc:  # noqa: BLE001 -- one group must not cost the others
            ok = False
            out["errors"].append(f"multicast entry {index}: {type(exc).__name__}: {exc}")
            print(f"[Proxy Agent] switch {dpid}: multicast group entry {index} was NOT "
                  f"programmed -- {type(exc).__name__}: {exc}")
        if ok:
            out["multicast"]["applied"] += 1
        else:
            out["multicast"]["failed"] += 1
            if len(out["errors"]) == 0 or not out["errors"][-1].startswith(
                    f"multicast entry {index}:"):
                out["errors"].append(
                    f"multicast entry {index}: the switch refused multicast group "
                    f"{spec.get('multicast_group_id')!r}")

    for index, spec in enumerate(declared["clone"]):
        spec = spec if isinstance(spec, dict) else {}
        try:
            ok = client.write_clone_session(
                session_id=spec.get("clone_session_id", spec.get("session_id")),
                replicas=spec.get("replicas") or None)
        except Exception as exc:  # noqa: BLE001
            ok = False
            out["errors"].append(f"clone entry {index}: {type(exc).__name__}: {exc}")
            print(f"[Proxy Agent] switch {dpid}: clone session entry {index} was NOT programmed "
                  f"-- {type(exc).__name__}: {exc}")
        if ok:
            out["clone"]["applied"] += 1
        else:
            out["clone"]["failed"] += 1
            if len(out["errors"]) == 0 or not out["errors"][-1].startswith(
                    f"clone entry {index}:"):
                out["errors"].append(
                    f"clone entry {index}: the switch refused clone session "
                    f"{spec.get('clone_session_id', spec.get('session_id'))!r}")
    return out


#: Filled at import for the reason `_pipelines` is: the kernel polls `GET /p4/switch_state` from
#: the moment the port is open, and a telemetry object that only appears once startup has
#: finished is indistinguishable, to that reader, from a proxy too old to have one.
_telemetry.update(_telemetry_blank(profile.current(), DEFAULT_SWITCH_DPIDS))
_pre_entries.update({str(dpid): _blank_pre_counts() for dpid in DEFAULT_SWITCH_DPIDS})


# --- what each switch can be asked to do ----------------------------------------------------
# [Co-developed with claude code -- Adam]
#
#   capabilities  {"ipv4_route": "ndtwin" | "package" | "unbound",
#                  "five_tuple": bool,       true only for NDTwin's own pipeline
#                  "reroute": bool,          true only where LLDP AND the watchdog run
#                  "link_discovery": "lldp" | "declared" | "heartbeat" | "none",
#                  "binding_source": "baseline" | "package" | null}
#
# 🔴 `reroute` IS A FABRIC FACT REPORTED PER SWITCH. The watchdog is skipped for the whole fabric
# the moment one switch is foreign, so an NDTwin-pipeline switch on a mixed fabric says `false`
# too -- it has five_tuple and a baseline binding, and a failed link next to it is still not
# rerouted around. On a foreign fabric `is_up` for an inter-switch edge comes from the package's
# DECLARED links, not from failure detection, which is what "declared" says.
#
# 🔴 "none" names no mechanism, unlike "lldp", "declared" and "heartbeat", on purpose and disclosed:
# under `control_plane.mode: external` on NDTwin's own pipeline nothing discovers links and nothing
# seeds them, and "lldp" or "declared" would each be a claim about a mechanism that is not running.
# [Co-developed with claude code -- Adam]
# Since 09-27 an external control plane on its OWN pipeline declares its links (and the
# heartbeat judges them, detect only), so it says "declared" / "heartbeat" like any foreign
# fabric; "none" is left for external on NDTwin's pipeline.
#
# 🔴 THE WORD IS THE FABRIC'S MODE, NOT WHAT HAPPENED TO IT. An earlier version
# said "none" when the seed entered nothing or raised, so a foreign fabric with a broken model
# read exactly like an external one. Now: a fabric with a foreign switch -> "declared" (an
# external one included, since 09-27), external on NDTwin's pipeline -> "none", every other
# fabric -> "lldp" -- whether LLDP started (`reroute` says
# that) and whether the declaration reached the graph (the fabric-level `declared_links` on
# switch_state says that) are separate facts, reported separately.

#: What startup did to the fabric as a whole. None until it has run; the endpoint predicts from
#: the package until then, like `_pipelines`.
_fabric = {"lldp": None, "watchdog": None, "declared_links": None,
           # {directions, error} once a foreign fabric's startup has tried the seed; None on
           # every other fabric. [Co-developed with claude code -- Adam]
           "declared_links_seed": None,
           # [Co-developed with claude code -- Adam]
           #   external            the package declares an external control plane
           #   heartbeat_watchdog  the heartbeat-fed watchdog was started on this (foreign) fabric
           #   heartbeat_error     why it was not, as "Type: message"
           #   routes_blocked      None when every foreign switch's route table is NDTwin's, else
           #                       the 501 word for why not: unbound / owned_by_package
           "external": None, "heartbeat_watchdog": None, "heartbeat_error": None,
           "routes_blocked": None}

#: The heartbeat evidence startup attached, for the reports below. [Co-developed with claude code
#: -- Adam]
_heartbeat = {"evidence": None, "passes": None}

#: Where the root helper's daemon writes, and whose file it must be. Module constants so a test can
#: point them at a directory of its own, the way TELEMETRY_KNOB_PATH is patched: a suite reading
#: the real /run/ndtwin-lab would be green or red depending on whether a heartbeat ran on the
#: machine that day. [Co-developed with claude code -- Adam]
HEARTBEAT_REPORT_PATH = link_heartbeat.REPORT_PATH
HEARTBEAT_REPORT_UID = link_heartbeat.REPORT_OWNER_UID

#: `reroute.reason` words beside route_binding's (`unbound` / `owned_by_package`)
#: and link_heartbeat's `heartbeat_*`. [Co-developed with claude code -- Adam]
REROUTE_EXTERNAL = "external_control_plane"
REROUTE_NO_LLDP_WATCHDOG = "link_watchdog_not_running"
REROUTE_NO_HEARTBEAT_WATCHDOG = "heartbeat_watchdog_not_started"

#: {dpid as string: capabilities}, re-recorded by startup and readopt.
_capabilities = {}


def _binding_words(binding):
    """(owner-or-unbound, source-or-None) for a RouteBinding or None."""
    return route_binding.capability_word(binding), route_binding.source_word(binding)


def capabilities_for(owner_word, source_word, ndtwin, external, fabric):
    """One switch's `capabilities`. Pure, so the prediction and the record are one function."""
    if external:
        # The exercise's own controller owns every table and this proxy refuses every write
        # (`_refuse_write`, 409 on /p4/table_entry) whatever the roles say.
        owner_word = (route_binding.OWNER_PACKAGE if source_word is not None
                      else route_binding.REASON_UNBOUND)
    # [Co-developed with claude code -- Adam] `declared` first (09-27): an external control plane on
    # its own pipeline declares its links too, for the heartbeat to judge; `none` is left for the
    # one fabric that neither discovers nor declares -- external on NDTwin's own pipeline.
    if fabric.get("declared_links"):
        discovery = "declared"
    elif external:
        discovery = "none"
    else:
        discovery = "lldp"
    return {
        "ipv4_route": owner_word,
        "five_tuple": bool(ndtwin and not external
                           and source_word == route_binding.SOURCE_BASELINE),
        "reroute": bool(fabric.get("lldp") and fabric.get("watchdog")),
        "link_discovery": discovery,
        "binding_source": source_word,
    }


def _predicted_binding_words(package, dpid, ndtwin):
    """What build_p4_client WILL bind this switch to, in words, before any client exists."""
    if ndtwin:
        return _binding_words(route_binding.BASELINE)
    role = declared_route_role(package)
    if role is None:
        return _binding_words(None)
    return role.owner, route_binding.SOURCE_PACKAGE


def _capabilities_blank(package, dpids):
    """The prediction served before startup has run: from the package alone."""
    ndtwin = {dpid: _pipeline_is_ndtwin(package, dpid) for dpid in dpids}
    foreign = any(not v for v in ndtwin.values())
    external = package.read_only
    runs = not external and not foreign
    # [Co-developed with claude code -- Adam] 09-27: a foreign pipeline declares its links whoever
    # owns the tables -- an external control plane included (detect only).
    fabric = {"lldp": runs, "watchdog": runs, "declared_links": foreign}
    return {str(dpid): capabilities_for(*_predicted_binding_words(package, dpid, ndtwin[dpid]),
                                        ndtwin[dpid], external, fabric)
            for dpid in dpids}


def _record_capabilities(package, clients, foreign):
    """Re-record every switch's capabilities from the clients startup actually built."""
    _capabilities.clear()
    for dpid, client in clients.items():
        owner, source = _binding_words(getattr(client, "route_binding", None))
        _capabilities[str(dpid)] = capabilities_for(owner, source, dpid not in foreign,
                                                    package.read_only, _fabric)


def capabilities_report():
    """{dpid as string: capabilities}. A copy per switch.

    [Co-developed with claude code -- Adam] On a fabric whose
    links are declared, `reroute` and `link_discovery` follow the heartbeat AS IT IS NOW, so
    they are recomputed per request from what the watchdog last read -- a heartbeat that stops
    turns `reroute` false within one read, rather than keeping the answer startup recorded.
    The five keys stay five: the reason is a fabric fact, served as the top-level `reroute`.
    """
    out = {dpid: dict(caps) for dpid, caps in _capabilities.items()}
    live = _heartbeat_capabilities()
    if live is not None:
        for caps in out.values():
            caps.update(live)
    return out


def _routes_blocked_word(clients, foreign):
    """None when every foreign switch binds its route table with owner ndtwin; else the
    501 reason word -- `unbound` if any foreign switch has no binding (the more basic of
    the two), `owned_by_package` otherwise. [Co-developed with claude code -- Adam]"""
    words = set()
    for dpid in foreign:
        binding = getattr(clients.get(dpid), "route_binding", None)
        if binding is None:
            words.add(route_binding.REASON_UNBOUND)
        elif binding.owner != route_binding.OWNER_NDTWIN:
            words.add(route_binding.REASON_OWNED_BY_PACKAGE)
    if route_binding.REASON_UNBOUND in words:
        return route_binding.REASON_UNBOUND
    return route_binding.REASON_OWNED_BY_PACKAGE if words else None


def _heartbeat_reading():
    """The evidence's last reading, or None where there is no evidence or no read yet."""
    evidence = _heartbeat.get("evidence")
    return evidence.last() if evidence is not None else None


def _fabric_reroute():
    """
    (available, reason word or None, detail) for the fabric as it stands -- or None before
    startup has recorded one. ONE function for `capabilities.reroute` and the top-level
    `reroute`, so the two cannot disagree. [Co-developed with claude code -- Adam]
    By case:

      * external: never -- the exercise's controller owns every table. [Co-developed with claude
        code -- Adam] Asked FIRST, before the heartbeat: on its own pipeline an external fabric
        runs the heartbeat watchdog too (09-27), detect only, and a usable heartbeat there must
        not read as a fabric that reroutes;
      * declared links (a foreign fabric): only with the heartbeat watchdog running on a USABLE
        report AND every foreign route table NDTwin's. The tables are named first when both are
        wrong: fixing the heartbeat alone would not make this fabric reroute;
      * every other fabric (NDTwin's own pipeline): LLDP and its watchdog.
    """
    if _fabric.get("lldp") is None:
        return None
    if _fabric.get("external"):
        # [Co-developed with claude code -- Adam] The detail says what the heartbeat does for this
        # fabric NOW; the reason word never changes.
        detects = ""
        if _fabric.get("heartbeat_watchdog"):
            reading = _heartbeat_reading()
            detects = (" A cut link is detected by the heartbeat and told to the kernel, and no "
                       "route is rewritten." if reading is not None and reading.usable else
                       f" The heartbeat watchdog runs but its report is not usable "
                       f"({getattr(reading, 'reason', 'not read')}), so a cut link is not "
                       f"detected either.")
        return (False, REROUTE_EXTERNAL,
                "the package declares an external control plane: its own controller owns every "
                "table and this proxy writes nothing." + detects)
    if _fabric.get("declared_links"):
        blocked = _fabric.get("routes_blocked")
        if blocked is not None:
            return (False, blocked,
                    f"a foreign switch's route table is not NDTwin's ({blocked}): a cut link is "
                    f"detected and told to the kernel, and no route is rewritten")
        if not _fabric.get("heartbeat_watchdog"):
            return (False, REROUTE_NO_HEARTBEAT_WATCHDOG,
                    f"the heartbeat watchdog did not start: {_fabric.get('heartbeat_error')}")
        reading = _heartbeat_reading()
        if reading is None or not reading.usable:
            return (False, reading.reason if reading is not None else link_heartbeat.REASON_NOT_RUNNING,
                    reading.detail if reading is not None else "the report has not been read yet")
        return (True, None, "the heartbeat is usable and every foreign route table is NDTwin's: "
                            "a cut link is detected and routed around")
    if _fabric.get("lldp") and _fabric.get("watchdog"):
        return (True, None, "LLDP and its link watchdog run on this fabric")
    return (False, REROUTE_NO_LLDP_WATCHDOG,
            "LLDP or its link watchdog did not start on this fabric (the proxy log says why)")


def _heartbeat_capabilities():
    """The two capability keys the heartbeat decides, on a fabric whose links are declared;
    None on every other fabric (their capabilities are what startup recorded)."""
    if not _fabric.get("declared_links") or _fabric.get("heartbeat_watchdog") is None:
        return None
    available, _reason, _detail = _fabric_reroute()
    reading = _heartbeat_reading() if _fabric.get("heartbeat_watchdog") else None
    usable = reading is not None and reading.usable
    return {"reroute": bool(available),
            "link_discovery": "heartbeat" if usable else "declared"}


def reroute_report():
    """`GET /p4/switch_state`'s top-level `reroute`: {available, reason, detail}, or None
    before startup has recorded the fabric. [Co-developed with claude code -- Adam]"""
    answer = _fabric_reroute()
    if answer is None:
        return None
    available, reason, detail = answer
    return {"available": available, "reason": reason, "detail": detail}


#: The heartbeat's side-effect census (OBSERVED 2026-09-26; `raw` below names the file): every
#: exercise of live-p1/06, skeleton and
#: solution, brought up with the heartbeat running where it could, every host sniffed for 20 s.
#: Served verbatim on switch_state. Measured numbers, not a claim about any other program: a
#: pipeline outside these 26 arms has not been looked at. [Co-developed with claude code -- Adam]
HEARTBEAT_CENSUS = {
    "measured": "2026-09-26, side-effect census of the heartbeat over the tutorial exercises",
    "raw": "doc/audit/2026-09-25_p4-heartbeat/spike/runs/2026-09-26T052148Z_S_heartbeat/"
           "40_census.tsv",
    "arms": 26,
    "heartbeat_ran": 20,
    "no_inter_switch_link": 4,
    "not_built": 2,
    "arms_where_a_host_saw_a_frame": 0,
    "summary": "13 tutorials exercises x skeleton/solution. On the 20 arms where the heartbeat "
               "ran, no host received a heartbeat frame, and the daemon counted none leaving a "
               "host-facing port and none forwarded to another switch. calc and multicast are "
               "one switch (no inter-switch link, nothing sent); basic_tunnel and flowcache "
               "skeletons do not build. The census started the heartbeat by hand (the "
               "helper, not ndt) on all 20. Since 2026-09-27 `ndt up p4 --app` is EXPECTED to "
               "start it on all 20 too -- on the 3 external control planes among them (p4runtime "
               "skeleton and solution, flowcache solution) detect only, and since 2026-09-28 only "
               "after ndt's offline drop check proves the program drops the frame -- which is "
               "inferred from ndt's rule and not yet measured under ndt (live-p1/08 PART=h5 checks "
               "it per arm). On an external control plane a frame the program punts to ITS OWN "
               "controller is seen neither by this proxy (it has no stream there) nor by the "
               "daemon (it counts frames leaving switch ports); the drop check "
               "(tools/test_workflow/heartbeat_drop_check.py) is what keeps the heartbeat off a "
               "program that does that. The P4 SOURCE of these 3 programs drops it (flowcache "
               "drops every non-IPv4 frame at ingress; advanced_tunnel applies no table to it, so "
               "egress_spec stays 0 -- that no port 0 exists is inferred from bmv2), and the drop "
               "check agrees on a throwaway bmv2 with each program loaded and no controller "
               "(flowcache drops it at ingress; advanced_tunnel sends it to port 0, which no "
               "switch of the fabric has). The census ran them with no controller: each "
               "switch ran the package's compiled program (the daemon's report names "
               "advanced_tunnel.json or flowcache.json for every switch) with no table entry, "
               "every direction heard all 5 frames sent and no host saw one -- the programs' "
               "default actions, the drop check's question. P4Runtime had no pipeline config "
               "pushed (the FAILED_PRECONDITION ndt's verify reports as 'no pipeline loaded'); "
               "live-p1/08 PART=h5 is the first measurement with these programs loaded by their "
               "controllers, entries and all. Any other external program is checked the same way "
               "before the heartbeat starts on it; what its controller does later -- entries it "
               "installs, a pipeline it pushes itself, a default action it changes -- is not "
               "covered.",
    # [Co-developed with claude code -- Adam] The last sentences: the 20 is the census's, not ndt's.
    # It said 17 until 09-27, when `ndt up` started the heartbeat on the external arms as well;
    # "all 20 under ndt" is an EXPECTATION until live-p1/08 PART=h5 measures it (this constant is
    # otherwise measured numbers), and the punt blind spot on external control planes is part of
    # what is served. The census never started the 3 external arms' controllers, so it saw each
    # program's default actions only (no entries) -- what is served about them is that, plus a
    # reading of the P4 source. Decided 09-28: on an external control plane the heartbeat starts
    # only after the offline drop check proves the program drops the frame; its answer on the 3
    # programs is served too.
    # [Co-developed with claude code -- Adam] "no pipeline was loaded" was contradicted by the
    # census's own raw -- census_<arm>/30_report.json names the package's program on every switch
    # and 10_up.txt's "no pipeline loaded" is P4Runtime's FAILED_PRECONDITION -- so the sentence now
    # says what that raw shows; and what the controller does later includes a pipeline it pushes and
    # a default action it changes.
}


def heartbeat_report():
    """
    `GET /p4/switch_state`'s top-level `heartbeat`: what the heartbeat is doing to and for this
    fabric. None on a fabric that runs none -- NDTwin's own pipeline (LLDP), and an external
    control plane on NDTwin's pipeline. [Co-developed with claude code -- Adam] Since
    09-27 an external control plane on its own pipeline runs one (detect only).

    🔴 THE SIDE EFFECTS ARE HERE, NOT IN A DOCUMENT. The frames enter the package's own pipeline
    (bmv2 reads the veth), which is the price of a liveness signal that needs no change to the
    author's program; it is accepted on condition that it is disclosed, and that
    a frame reaching a host stops everything. `side_effects` is the daemon's own count, live;
    `frames_reached_hosts` is that stop condition named rather than left in a number.
    """
    if not _fabric.get("declared_links") or _fabric.get("heartbeat_watchdog") is None:
        return None
    reading = _heartbeat_reading()
    side = reading.side_effects if reading is not None else None
    fmt = lambda links: [f"{s}:{sp}->{d}:{dp}" for s, sp, d, dp in links]  # noqa: E731
    return {
        "watchdog": "running" if _fabric.get("heartbeat_watchdog") else "not_started",
        "error": _fabric.get("heartbeat_error"),
        "report": getattr(_heartbeat.get("evidence"), "path", HEARTBEAT_REPORT_PATH),
        "state": ("usable" if reading is not None and reading.usable
                  else (reading.reason if reading is not None else "not_read")),
        "detail": reading.detail if reading is not None else None,
        "session": getattr(reading, "session", None),
        "pid": getattr(reading, "pid", None),
        "period_s": getattr(reading, "period_s", None),
        "report_age_s": getattr(reading, "age_s", None),
        "directions": len(reading.heard) if reading is not None else 0,
        "missing_directions": fmt(reading.missing) if reading is not None else [],
        "undeclared_directions": fmt(reading.undeclared) if reading is not None else [],
        "side_effects": side,
        "frames_reached_hosts": (None if side is None
                                 else bool(side.get("forwarded_to_hosts", 0))),
        "frame": {"ethertype": "0x88B5", "bytes": 60,
                  "one_per_direction_every_s": getattr(reading, "period_s", None)},
        "census": HEARTBEAT_CENSUS,
        # [Co-developed with claude code -- Adam] The last
        # passes of the one watchdog, on the proxy's monotonic clock -- what places the pass that
        # reported a cut against the cut and the heartbeat round before it.
        "watchdog_passes": _heartbeat_passes(),
        "note": ("the heartbeat proves a veth carries frames, not that a switch is alive (a "
                 "switch powered off by P4PowerStrategy is still heard); its frames are also "
                 "what link telemetry samples, 1 in 256, on those veths"),
    }


def _heartbeat_passes():
    """The watchdog's recorded passes, from the topology startup started the heartbeat on."""
    passes = _heartbeat.get("passes")
    try:
        return passes() if callable(passes) else []
    except Exception:  # noqa: BLE001 -- a disclosure must not take switch_state down
        return []


def _start_heartbeat_watchdog(topo):
    """Start the heartbeat-fed watchdog on a foreign fabric (an external one included, detect only,
    since 09-27). Never raises: returns (started,
    "Type: message" or None). A topology without the entry -- every pre-W test double -- is
    disclosed, not fatal. [Co-developed with claude code -- Adam]"""
    start = getattr(topo, "start_heartbeat_watchdog", None)
    _heartbeat["passes"] = getattr(topo, "watchdog_passes", None)
    if start is None:
        return False, ("AttributeError: this topology has no start_heartbeat_watchdog, so no "
                       "heartbeat is read")
    try:
        _heartbeat["evidence"] = start(path=HEARTBEAT_REPORT_PATH, owner_uid=HEARTBEAT_REPORT_UID)
    except Exception as e:  # noqa: BLE001 -- disclosed below, never fatal
        _heartbeat["evidence"] = None
        print(f"[Proxy Agent] the heartbeat watchdog did not start ({type(e).__name__}: {e}); "
              f"a cut link on this fabric is not detected")
        return False, f"{type(e).__name__}: {e}"
    reading = _heartbeat_reading()
    state = ("usable" if reading is not None and reading.usable
             else getattr(reading, "reason", "not read"))
    print(f"[Proxy Agent] heartbeat watchdog started on the declared links, reading "
          f"{HEARTBEAT_REPORT_PATH} ({state}); judged with the LLDP beacon rule and constants. "
          f"The LLDP beacons stay skipped; the link watchdog runs, fed by the heartbeat.")
    return True, None


def flow_stats_report():
    """{dpid as string: {"unrendered_entries": n or None}} from each client's last render.

    [Co-developed with claude code -- Adam] The count is of the non-default
    rows the most recent /stats/flow render of that switch did not list. On every pipeline,
    NDTwin's own included, that counts a ternary mask or a range Ryu cannot spell, or a MAC key
    beside a listed one. A foreign pipeline also counts an action the renderer does not recognise
    and a row with no usable match (an empty-match catch-all, say); on NDTwin's own pipeline such
    a row is left out of the body too, but it is not counted. A package's pipeline also counts
    every row of a table other than the bound route table. None before the first render:
    "nobody rendered this switch" is not "nothing was left out", and a table read for another
    purpose is not a render.
    """
    out = {}
    for dpid, client in list(topo.switches.items()):
        seen = getattr(client, "last_flow_render", None)
        if seen is not None:
            count = seen[0]
        else:
            count = None
        out[str(dpid)] = {"unrendered_entries": count}
    return out


def routes_owned_by_ndtwin(clients, foreign):
    """Whether EVERY foreign switch has a binding NDTwin owns.

    [Co-developed with claude code -- Adam] Asked of the clients startup built, not of the
    package, because the client is what the route writes will go through. A client with no
    `route_binding` at all counts as unbound -- the safe answer, which keeps the routes skipped.
    """
    if not foreign:
        return False
    for dpid in foreign:
        binding = getattr(clients.get(dpid), "route_binding", None)
        if binding is None or binding.owner != route_binding.OWNER_NDTWIN:
            return False
    return True


def declared_links_report():
    """{"directions": n, "error": "Type: message" or None} on a fabric whose links are declared,
    None on one whose are not (or before startup).
    [Co-developed with claude code -- Adam]"""
    seed = _fabric.get("declared_links_seed")
    if not _fabric.get("declared_links") or seed is None:
        return None
    return dict(seed)


def _fabric_installs_routes():
    """Whether startup left install_initial_routes ON for this fabric. False before startup
    has recorded anything: no decision is not a yes.
    [Co-developed with claude code -- Adam]"""
    skipped = _control_plane.get("skipped")
    return skipped is not None and SKIP_ROUTES not in skipped


def _record_and_report_capabilities(package, clients, foreign):
    _record_capabilities(package, clients, foreign)
    return capabilities_report()


def _declared_links_path(package):
    """The model the declared links are read from: the package's own, else the default lookup.

    [Co-developed with claude code -- Adam] The package's topology is the model this proxy built
    its host table from (`load_fabric_model`), so it is the one whose cables are declared. For a
    package with none, `load_switch_links` falls back to NDTWIN_TOPO_FILE / the default model --
    the same lookup the watchdog's seeding has always used.
    """
    return getattr(package, "topology", None) or None


def _seed_declared_links(topo, package):
    """Enter the package topology's inter-switch links into the proxy's graph.

    Returns `(directions entered, "Type: message" or None)`.

    [Co-developed with claude code -- Adam] Never raises: a fabric whose
    links could not be declared still forwards on the package's own entries. What went wrong is
    returned, and served as the fabric-level `declared_links.error` on switch_state -- an earlier
    version folded it into `link_discovery: "none"`, which is external's word.
    """
    try:
        seeded = topo.seed_declared_links(_declared_links_path(package))
    except Exception as e:  # noqa: BLE001 -- disclosed below, never fatal
        print(f"[Proxy Agent] could not enter the package's declared links "
              f"({type(e).__name__}: {e}); the twin's inter-switch edges stay disabled")
        return 0, f"{type(e).__name__}: {e}"
    # [Co-developed with claude code -- Adam] The second sentence
    # used to end "so a cut link is not noticed and not rerouted around". Detection now comes
    # from the heartbeat when it runs, and switch_state says whether it does.
    print(f"[Proxy Agent] {seeded} declared inter-switch link direction(s) entered from the "
          f"package topology. Their is_up is the DECLARATION until the root helper's heartbeat "
          f"says otherwise: this fabric runs no LLDP, and a cut link is detected only while "
          f"the heartbeat runs (switch_state `heartbeat`, `reroute`).")
    return seeded, None


def _install_owned_routes(topo):
    """install_initial_routes over the declared links, once. Returns (installed, attempted).

    [Co-developed with claude code -- Adam] Only called when every
    foreign switch binds roles.ipv4_route with owner ndtwin, so every write goes through a
    binding NDTwin may write. Once, at startup: there is no watchdog on this fabric to call it
    again, which is what `reroute: false` means.

    [Co-developed with claude code -- Adam] While the root
    helper's heartbeat runs, the heartbeat-fed watchdog calls install_initial_routes again on
    every link transition it reports, and `reroute` is then true. Without it, the sentence above
    stands.
    """
    try:
        installed, attempted = topo.install_initial_routes()
    except Exception as e:  # noqa: BLE001 -- disclosed, the fabric keeps its own entries
        print(f"[Proxy Agent] installing NDTwin's routes into the package's route tables "
              f"failed: {type(e).__name__}: {e}")
        return {"installed": 0, "attempted": None, "error": f"{type(e).__name__}: {e}"}
    # [Co-developed with claude code -- Adam] The parenthesis
    # used to say no watchdog runs here; the heartbeat-fed one reinstalls on a link transition.
    print(f"[Proxy Agent] every foreign switch binds roles.ipv4_route with owner ndtwin: "
          f"{installed} of {attempted} initial routes written into the package's route tables "
          f"(again on every link transition the heartbeat watchdog reports, while it runs)")
    return {"installed": installed, "attempted": attempted}


_capabilities.update(_capabilities_blank(profile.current(), DEFAULT_SWITCH_DPIDS))


def readopt_switch(topology, dpid, client_factory, sample_callback, package=None,
                   journals=None):
    """
    The package's half of `POST /p4/readopt/{dpid}`.

    [Co-developed with claude code -- Adam]
    `TopologyManager.readopt_switch` owns the re-adoption sequence -- build, arbitrate, settle,
    push, clone, routes -- and it knows nothing about app packages, which is right: it is the
    same sequence whatever pipeline the switch runs. What changes under a FOREIGN pipeline is
    what may be done to the switch afterwards, and that is package knowledge, so it is decided
    here and passed in rather than branched on down there.

    Three rules for a foreign pipeline are expressible from this side (the first does not
    apply to a program that includes ndtwin_telemetry.p4 and asks for cooperative telemetry
    -- see `cooperative` in _readopt_switch_locked):

      * no clone session -- `sample_callback=None` is exactly how readopt is told a switch gets
        no telemetry, and a foreign pipeline clones nothing to the CPU port, so a session
        programmed into its PRE would report zero samples forever and look like a broken
        emitter;
      * no route refill -- `install_routes=False`. That parameter was added to
        `TopologyManager.readopt_switch` for this;
        before it existed the refill ran unconditionally and wrote NDTwin's shortest paths into
        `MyIngress.ipv4_lpm` by name -- which against `basic.p4` SUCCEEDS, because that program
        declares the same table with the same action and the same parameter names, so this
        proxy's routes landed on top of the exercise's own forwarding with both sides reporting
        success;
      * the package's entries are re-applied afterwards, because the push that just happened
        emptied every table on the switch (KNOWN-ISSUES A-4c) including the ones this proxy put
        there at startup.

    🔴 NOTHING IS CAUGHT HERE. An earlier version wrapped the call in `except Exception` to turn
    the KeyError the route refill raised against a foreign pipeline into a named failure instead
    of a 500. That was a workaround for not having the parameter; with the parameter the refill
    does not run, so an exception coming out of readopt now means something genuinely went wrong
    and both branches re-raise it unchanged.

    🔴 TWO KEYS ARE OVERWRITTEN for a foreign switch, and both are "reported success without
    doing it" otherwise. `readopt_switch` answers `clone_session: True` when it was handed no
    sample callback -- which means "nothing failed" there and is right for a fabric whose sFlow
    is simply not wired, but here it would tell an operator a session was programmed when the
    decision was that none should be. And `routes_installed: 0` with nothing beside it reads as
    a switch that refused its routes rather than one that was deliberately not offered any.

    🔴 THE WHOLE RE-ADOPTION HOLDS THE SWITCH'S TABLE-JOURNAL LOCK WITH `pending` SET
    (`TableJournals.replaying`). A POST to this switch meanwhile is a 503 `replay pending`,
    so nothing is written between the new client's swap and the replay -- an entry written there
    would be on the switch AND in the file the replay is about to put back. The push carries
    this boot's fabric generation (`_generation`), never a cookie read from a journal header;
    and on a foreign pipeline the journal is replayed after the package's own entries, into
    `result["table_entries"]["replay"]`. The flag comes down even when the readopt fails.
    [Co-developed with claude code -- Adam]
    """
    journals = table_journals if journals is None else journals
    with journals.replaying(dpid):
        return _readopt_switch_locked(topology, dpid, client_factory, sample_callback, package,
                                      journals)


def _with_generation(client_factory):
    """`client_factory`, whose clients push this boot's fabric generation in their cookie."""
    def build(dpid):
        client = client_factory(dpid)
        client.pipeline_cookie = _generation["cookie"]
        return client
    return build


def _readopt_switch_locked(topology, dpid, client_factory, sample_callback, package, journals):
    """`readopt_switch`'s body, run with the switch's journal lock held and `pending` set."""
    package = profile.current() if package is None else package
    ndtwin = _pipeline_is_ndtwin(package, dpid)

    # [Co-developed with claude code -- Adam]
    # The telemetry source decides the clone session here for the same reason it
    # does in startup -- a switch whose samples come from the link emitter must not also clone
    # to the CPU port, or every byte it carries is counted twice. `sample_callback=None` is how
    # readopt is told a switch gets no telemetry, so the two conditions meet in one expression
    # rather than becoming a second parameter nobody passes.
    #
    # 🔴 THE ROUTE REFILL IS NOT TELEMETRY. `install_routes` stays on `ndtwin` alone: a fabric
    # measured by the link emitter still runs NDTwin's pipeline and still wants NDTwin's
    # shortest paths back after a power-cycle. Folding the two conditions together would make
    # `--telemetry link` silently stop refilling the routes of every switch that power-cycles.
    telemetry_source = _telemetry_source(package, dpid)
    # 🔴 THE HEADER DECIDES, NOT WHOSE PIPELINE IT IS. Asked of the p4info
    # FILE rather than of a client, because the client this readopt will use does not exist yet
    # -- `topology.readopt_switch` builds it -- and the clone-session decision is an argument to
    # that call. An NDTwin pipeline carries the header by construction, so the short-circuit
    # keeps a baseline readopt from opening and parsing a file it already knows the answer for.
    cooperative = (telemetry_source == TELEMETRY_COOPERATIVE
                   and (ndtwin or pipeline_carries_telemetry(package, dpid)))

    # The push inside carries this boot's fabric generation, whatever a journal
    # header says. [Co-developed with claude code -- Adam]
    client_factory = _with_generation(client_factory)
    # [Co-developed with claude code -- Adam]
    # 🔴 `sflow_registered` SAYS WHAT THE EMITTER HOLDS. Startup registers a switch only after
    # its push succeeded and the topology file gave it an IP; a switch that skipped either step
    # reaches a readopt with no agent, and `emit()` drops every sample of an unregistered dpid.
    # So a cooperative readopt registers the switch BEFORE the topology layer programs the clone
    # session (as startup does), and takes the agent back if the readopt ends before the new
    # client was swapped in. Whether the new client is live is read off the manager's own table
    # (`switches[dpid]` is no longer the client it held before the call), not guessed from the
    # status words, so it holds on the raising path as well. A switch that already has an agent
    # keeps it: a fresh one would restart the sFlow sequence numbers the collector tracks.
    added_agent = False
    if cooperative and sflow.agent_for(dpid) is None:
        agent_ip = load_switch_agent_ips().get(dpid)
        if agent_ip is not None:
            sflow.register_switch(dpid, agent_ip)
            added_agent = True
    prior = topology.switches.get(dpid)

    def record_readopt_telemetry(lead, clone_session, tail=""):
        sflow_registered = cooperative and sflow.agent_for(dpid) is not None
        no_agent_reason = ""
        if cooperative and not sflow_registered:
            no_agent_reason = (", but this switch has no IP in the topology file, so no "
                               "sFlow agent was registered and its samples are dropped")
        _record_telemetry(
            dpid, telemetry_source, bool(clone_session) and cooperative,
            sflow_registered, None if not cooperative else _telemetry.get(
                str(dpid), {}).get("packet_in_ids"),
            f"{lead}: telemetry source '{telemetry_source}'"
            + ("" if cooperative else ", so no clone session was programmed")
            + no_agent_reason + tail)

    try:
        result = topology.readopt_switch(dpid, client_factory,
                                         sample_callback if cooperative else None,
                                         install_routes=ndtwin)
    except BaseException:
        if topology.switches.get(dpid) is not prior:
            # Raised after the swap: the new client is live and may be cloning. It keeps its
            # agent, and the disclosure says what the emitter holds.
            record_readopt_telemetry(
                "readopt raised after the new client went live", False,
                "; whether its clone session was programmed is not known")
        elif added_agent:
            sflow.unregister_switch(dpid)
        raise
    live = topology.switches.get(dpid) is not prior
    if added_agent and not live:
        sflow.unregister_switch(dpid)
    if live and result.get("status") != "success":
        # The new client is live (pipeline pushed, clone session written) but the readopt
        # failed at its route refill: a sampling switch whose disclosure must say so.
        record_readopt_telemetry(f"readopt failed at step '{result.get('step')}' after the "
                                 f"new client went live", result.get("clone_session"))

    if result.get("status") == "success":
        # The new client's binding was re-resolved by the factory against the program this
        # switch now runs; its capabilities follow it. [Co-developed with claude code -- Adam]
        owner, source = _binding_words(getattr(topology.switches.get(dpid), "route_binding",
                                               None))
        _capabilities[str(dpid)] = capabilities_for(owner, source, ndtwin, package.read_only,
                                                    _fabric)

    if result.get("status") == "success":
        # The push inside readopt empties this switch's PRE along with its tables, so whatever
        # the package declared there goes back on -- on every pipeline, for the reason startup's
        # own PRE loop gives. Recorded, not added to: the counts describe what is on the switch
        # now. [Co-developed with claude code -- Adam]
        pre = apply_package_pre_entries(topology.switches.get(dpid),
                                        package_entries_path(package, dpid))
        _record_pre_entries(dpid, pre)
        # What this re-adoption actually skipped on this switch, by the same function startup
        # uses. [Co-developed with claude code -- Adam]
        _record_pipeline_skips(dpid, switch_skips_for(package, dpid, ndtwin=ndtwin,
                                                      cooperative=cooperative))
        result["pre_entries"] = {kind: dict(pre[kind]) for kind in PRE_ENTRY_KINDS}
        record_readopt_telemetry("re-adopted", result.get("clone_session"))

    if result.get("status") == "success" and not cooperative:
        # 🔴 SAME LIE, TWO CAUSES: a telemetry source other than `cooperative`, or a foreign
        # pipeline whose program does not include the telemetry header.
        # `readopt_switch` answers `clone_session: True` when it was handed no sample callback,
        # which means "nothing failed" -- correct for a fabric whose sFlow is simply not wired,
        # and wrong here, where the decision was that this switch gets none.
        result["clone_session"] = False
        result["telemetry_note"] = (
            f"telemetry source '{telemetry_source}': no clone session was programmed for "
            f"this switch on purpose. Its samples come from somewhere else, and programming "
            f"one here would count every packet twice")

    if (ndtwin and result.get("status") == "success"
            and getattr(topology, "routes_to_attached_hosts_only", False)):
        # [Co-developed with claude code -- Adam]
        result["routes_scope"] = "attached_hosts"
        result["routes_note"] = (
            f"this fabric skips {SKIP_ROUTES} (a switch on it runs a package pipeline whose "
            f"route table NDTwin may not write), so the refill wrote only the routes to hosts "
            f"attached to this switch; a route through another switch would be a path "
            f"half-installed")

    if (ndtwin and result.get("status") == "success" and result.get("routes_pending")
            and not _fabric.get("watchdog")):
        # TopologyManager.readopt_switch promises the link watchdog
        # will install the routes when the beacons resume; on a fabric where no watchdog runs
        # (one with a foreign switch, or one whose watchdog did not start) nothing ever will.
        # Taken back here, not there: that line is another gate's anchor (M-B29).
        # [Co-developed with claude code -- Adam]
        result.pop("routes_pending")
        result["note"] = ("adopted, but no route was installable: no path from this switch "
                          "reaches a host it may write a route to, and no link watchdog runs "
                          "on this fabric to install one later")

    if ndtwin or result.get("status") != "success":
        return result

    result["routes"] = "skipped"
    result["routes_note"] = (
        "this switch runs the app package's own pipeline, so no NDTwin route was installed "
        "(the refill names NDTwin's own tables). Its forwarding is the package's table entries "
        "below. Whether it also has a clone session is in `clone_session`: a package program "
        "that includes p4_proxy/p4_src/ndtwin_telemetry.p4 and asks for cooperative telemetry "
        "gets one.")

    # The pipeline push inside readopt emptied the switch. Whatever the package declared for it
    # is gone with everything else, so it goes back on -- and the counts are re-recorded, not
    # added to, because they describe what is on the switch now.
    counts = apply_package_entries(topology.switches.get(dpid),
                                   package_entries_path(package, dpid))
    _record_table_entries(dpid, _table_entries.get(str(dpid), {}).get("recorded", 0),
                          counts["applied"], counts["failed"])
    result["table_entries"] = dict(counts)
    # The API's entries, after the package's own: re-read from the file -- what was
    # POSTed since startup is in it -- and replayed only if this boot's step 0 confirmed it.
    # [Co-developed with claude code -- Adam]
    result["table_entries"]["replay"] = replay_table_journal(
        topology.switches.get(dpid), dpid, journals, package, "readopt")

    # [Co-developed with claude code -- Adam]
    # On the power-on path: when every foreign switch of this fabric --
    # this one's NEW client included, whose binding build_p4_client just re-resolved against
    # the program it now runs -- binds roles.ipv4_route with owner ndtwin, startup put NDTwin's
    # routes into those tables, and the push inside readopt has just emptied this one. Nothing
    # else would put them back (no watchdog runs here), and a package with owner ndtwin carries
    # no entries of its own for that table, so the switch would come back forwarding nothing.
    # After the package's entries, so the table's default action is in place first.
    #
    # 🔴 THE SAME PREDICATE AS STARTUP: the FABRIC did not skip the routes, and THIS switch's new
    # binding is owner ndtwin. An earlier version asked whether every client is owned now -- so a
    # switch that was unbound or absent at startup (routes skipped for the whole fabric) and came
    # back owned got NDTwin's routes while no other switch had any.
    binding = getattr(topology.switches.get(dpid), "route_binding", None)
    if (_fabric_installs_routes() and binding is not None
            and binding.owner == route_binding.OWNER_NDTWIN):
        routes, attempted = topology.install_initial_routes(only_dpid=dpid)
        result.update({"routes": "installed", "routes_installed": routes,
                       "routes_attempted": attempted,
                       "routes_note": "every foreign switch binds roles.ipv4_route with owner "
                                      "ndtwin, so NDTwin's routes went back into this switch's "
                                      "own route table after the push emptied it"})
        if attempted > 0 and routes == 0:
            result.update({"status": "failed", "step": "routes",
                           "error": f"the switch refused all {attempted} route writes into its "
                                    f"bound route table after accepting the pipeline"})
    elif binding is not None and binding.owner == route_binding.OWNER_NDTWIN:
        # An OWNED table left empty on purpose says why -- not the
        # pre-roles "the refill names NDTwin's own tables", which is not the reason here.
        # [Co-developed with claude code -- Adam]
        why = ("startup has not recorded yet whether this fabric installs routes"
               if _control_plane.get("skipped") is None
               else f"this fabric skipped {SKIP_ROUTES} at startup (a switch on it is unbound "
                    f"or keeps its own route table)")
        result["routes_note"] = (
            f"this switch's route table is bound with owner ndtwin, but {why}, so no NDTwin "
            f"route was written into it: a route here while the rest of the fabric carries none "
            f"would be a path half-installed. The table keeps only its default action (a "
            f"package declares no entries for a table NDTwin owns)")
    return result


# Wired the same way the topology is, and at the same point: the endpoints have to be able to
# answer before startup() finishes, because the kernel begins polling the moment the port is
# open. The readopt factory is here too -- that endpoint needs to build clients (paths and port
# numbering live in this file) and to hand new ones the sFlow callback, exactly as startup()
# does for the originals. [Co-developed with claude code -- Adam]
api_routes.inject_readopt(build_p4_client, sflow.handle_sample, readopt_switch)
api_routes.inject_control_plane(control_plane_report, entries_recorded_report)
api_routes.inject_package_reports(pipelines_report, table_entries_report,
                                  note_api_table_entry_write)
api_routes.inject_table_journals(table_journals)
api_routes.inject_telemetry_reports(telemetry_report, pre_entries_report,
                                    control_plane_telemetry)
# Per-switch `capabilities` and `flow_stats`. [Co-developed with claude code -- Adam]
api_routes.inject_roles_reports(capabilities_report, flow_stats_report)
# The fabric-level outcome of the seed. [Co-developed with claude code -- Adam]
api_routes.inject_declared_links_report(declared_links_report)
# The fabric's reroute fact with its reason, and the heartbeat's
# disclosure. [Co-developed with claude code -- Adam]
api_routes.inject_heartbeat_reports(reroute_report, heartbeat_report)


async def startup(clients_factory, sflow, kernel, topo,
                  *, settle_seconds=MASTERSHIP_SETTLE_S,
                  mastership_wait_seconds=MASTERSHIP_WAIT_S,
                  agent_ips_loader=load_switch_agent_ips,
                  package=None, journals=None):
    """
    Bring the proxy up, and report what it actually claimed.

    [Co-developed with claude code -- Adam]
    Extracted from the `@app.on_event("startup")` body, which could not be tested at all: it read
    four module globals, opened real gRPC channels, and recorded every decision it made in
    `print`. The decisions are the interesting part -- which switches get a pipeline, which get
    telemetry, and above all which get `inform_switch_entered`, the one call that sets isEnabled --
    so they are returned as data:

        {"clients": {dpid: client}, "broken": [...], "telemetry": [...],
         "entered": [...], "not_entered": [...]}

    `broken`, `telemetry` and `entered` are deliberately three separate lists rather than one
    health flag: a switch can hold mastership, take a pipeline, and still have no telemetry, and
    that switch must appear in the graph. Collapsing them would hide the case.

    A fourth key, `control_plane`, says which of the steps below ran at all. Under an app package
    in `external` mode most of them do not, and every one of them is a step whose absence looks
    like a fault downstream -- see EXTERNAL_SKIPS.

    [Co-developed with claude code -- Adam]
    A fifth and sixth, `pipelines` and `table_entries`, say which program each switch is running
    and how many of the package's own rules went onto it. Under a FOREIGN pipeline
    three more things change, all of them disclosed through the same two keys and
    `control_plane.skipped`:

      * per switch -- no clone session and no sFlow registration, because the exercise's
        pipeline does not clone to the CPU port. The PRE write would SUCCEED and produce nothing,
        which is the "reports zero rather than reports an error" shape exactly;
      * per switch -- the package's declared entries are APPLIED, through the same writer
        `POST /p4/table_entry` uses;
      * fabric-wide -- no LLDP, no watchdog and therefore no initial routes, because all three
        ride packet-in/packet-out through a controller header a tutorials pipeline does not
        declare. The watchdog would additionally report every seeded link down inside its
        timeout: a fabric-wide false alarm.

    🔴 THE TWO DISCLOSURES ARE NOT ONE LIST. `control_plane.skipped` carries the fabric-wide
    steps only -- [Co-developed with claude code -- Adam] lldp_discovery; install_initial_routes,
    unless every foreign switch's route table is bound with owner ndtwin (roles),
    when NDTwin installs the routes and it drops off the list; and link_watchdog only when
    the heartbeat watchdog did not start (decided 09-27). Under an external control plane
    the list is EXTERNAL_SKIPS, less link_watchdog when the heartbeat drives it -- and the
    per-switch pair lands on that switch's `pipeline.skipped`. On a mixed fabric
    the switches beside the package's still get a clone session and still sample, so saying
    `clone_session` at fabric level would be a true sentence about one switch told about ten.
    """
    print("[Proxy Agent] Starting up...")

    package = profile.current() if package is None else package
    read_only = package.read_only
    journals = table_journals if journals is None else journals
    skipped = list(EXTERNAL_SKIPS) if read_only else []
    # What this startup does to the fabric as a whole, recorded as it happens.
    # Reset first: a module global that kept the last run's answer would describe a
    # fabric that is not this one. [Co-developed with claude code -- Adam]
    _fabric.update(lldp=False, watchdog=False, declared_links=False, declared_links_seed=None)
    # Reset the same way. [Co-developed with claude code -- Adam]
    _fabric.update(external=read_only, heartbeat_watchdog=None, heartbeat_error=None,
                   routes_blocked=None)
    _heartbeat.update(evidence=None, passes=None)

    clients = clients_factory()
    for dpid, client in clients.items():
        topo.add_switch(dpid, client)

    # [Co-developed with claude code -- Adam]
    # The push gate below decides which switches this proxy may write to. Until it has, a
    # switch whose arbitration is not confirmed gets no route from install_initial_routes either:
    # a packet-in on another switch's stream can run add_link -> install_initial_routes at any
    # moment from here on. Each switch is let back in the moment it confirms (a push that
    # follows empties the tables anyway, so a route skipped in this window costs nothing).
    gated = [] if read_only else [i for i, c in clients.items() if c.json_path]
    withhold = getattr(topo, "withhold_routes", None)
    release = getattr(topo, "release_routes", None)

    def confirmed(i):
        return getattr(clients[i], "mastership_confirmed", False)

    if withhold is not None:
        for i in gated:
            if not confirmed(i):
                withhold(i)

    # Which program each switch is about to run, recorded before anything is done to it so the
    # endpoint can answer while the pushes are still in flight. `foreign` is the set the
    # foreign-pipeline branches turn on; on the baseline fabric, and on any package whose switches
    # all declare `pipeline: null`, it is empty and every branch below is the one that ran before.
    _pipelines.clear()
    _pipelines.update(_describe_pipelines(package, sorted(clients)))
    foreign = {dpid for dpid in clients if not _pipelines[str(dpid)]["ndtwin"]}

    # --- where each switch's samples are to come from.
    # [Co-developed with claude code -- Adam]
    #
    # Resolved for EVERY connected switch before anything is done to any of them, and resolved
    # once: `_telemetry_source` reads a file, and asking it again inside the telemetry loop
    # would let a knob rewritten mid-startup give two switches two answers on one fabric.
    #
    # 🔴 THE REFUSAL IS HERE, BEFORE THE PIPELINE PUSH. `cooperative` on a program with no
    # @controller_header("packet_in") is not a degraded mode: the pipeline cannot clone to the
    # CPU port, the PRE accepts the clone session anyway, the emitter registers an agent, and
    # the switch reports zero samples for the entire run with every intermediate step green.
    # Raising takes the proxy down with a message naming the switch and the missing fields,
    # which is the only moment the difference is still visible. `link` and `none` are silent by
    # design and say so in the disclosure instead.
    telemetry_sources = {}
    for dpid, client in clients.items():
        source = _telemetry_source(package, dpid)
        telemetry_sources[dpid] = source
        if source == TELEMETRY_COOPERATIVE and getattr(client, "packet_in_ids", None) is None:
            raise TelemetryConfigError(
                f"switch {dpid} is configured for 'cooperative' telemetry and the pipeline it "
                f"runs cannot carry it: {getattr(client, 'packet_in_ids_error', None)} "
                f"(p4info {_pipelines[str(dpid)]['p4info']}). Ask for telemetry 'link' or "
                f"'none', or build this switch's program with "
                f"p4_proxy/p4_src/ndtwin_telemetry.p4 included")

    if read_only:
        # 🔴 The whole point of `external`: the exercise's own controller owns this fabric's
        # tables. Two controllers on one bmv2 is not a degraded mode -- P4Runtime identifies the
        # sender of a unary RPC by the election id in the message rather than by the connection
        # it arrived on, so a second controller's SetForwardingPipelineConfig is ACCEPTED and
        # wipes every table the first one installed (measured 2026-08-13, p4_client.py:60-74).
        #
        # Announced in full, because every step below is a capability the twin normally has and
        # does not have now. The branches that skip them are marked `not read_only` one by one
        # rather than by returning early from here: the kernel-acknowledgement block below owns
        # a background retry that matters just as much on this fabric (stack.sh starts the
        # kernel AFTER the proxy, so the first push always lands on a closed port), and an early
        # return is how that kind of thing gets quietly dropped from the second code path.
        # [Co-developed with claude code -- Adam] "watch links" left the sentence on 09-27: on a
        # foreign pipeline the declared links ARE watched now, by the heartbeat, detect only.
        watched = (" Its declared links are watched by the root helper's heartbeat, detect only: "
                   "a cut is told to the kernel and no route is rewritten." if foreign else "")
        # The Skipped list is printed once the heartbeat decision below has settled it (the
        # foreign fabric's line does the same): on a foreign
        # pipeline `link_watchdog` leaves it when the heartbeat drives the watchdog.
        print(f"[Proxy Agent] app package {package.name} declares an EXTERNAL control plane: "
              f"this proxy will not push pipelines, program clone sessions, send LLDP beacons "
              f"or install routes on any of the {len(clients)} switches it "
              f"connected to. It reads only.{watched} What it skipped follows once startup has "
              f"decided it. Reported on GET /p4/switch_state.")

    # Wait ONCE for mastership to be confirmed on all switches.
    # asyncio.sleep, not time.sleep: this coroutine runs on the event loop, and a blocking sleep
    # here stalls every other startup task uvicorn has queued. [Co-developed with claude code -- Adam]
    await asyncio.sleep(settle_seconds)

    # --- the table-entry journal, step 0. [Co-developed with claude code -- Adam]
    #
    # 🔴 BEFORE THE PUSH, because the push is what would overwrite the evidence: each switch's
    # pipeline cookie says which fabric generation programmed it, and the push below replaces it
    # with this boot's. For EVERY client, not only the ones whose push will succeed: a switch
    # that does not answer now cannot confirm its journal, so its file is set aside here and a
    # readopt later finds a header with nothing under it -- never yesterday's entries. Not on an
    # external control plane: nothing is pushed there and its files are not touched.
    if not read_only:
        confirm_fabric(clients, journals, package)

    # Batch push pipeline config
    #
    # [Co-developed with claude code -- Adam]
    # Guarded per switch. This call used to be bare, and set_forwarding_pipeline_config raises
    # grpc._channel._InactiveRpcError when the switch is not listening -- so **one dead bmv2 out of
    # ten stopped the whole proxy from starting**. uvicorn treats an exception in a startup event as
    # fatal, so the process exited with status 3 after printing a traceback, and the other nine
    # switches lost their telemetry, topology feed and flow installs along with it.
    #
    # Found while testing liveness, and it also undermined it: if the proxy cannot run at all while
    # a switch is down, the Down verdict could only ever be reached for a switch that died *after*
    # startup. A switch that was already dead was simply never mentioned.
    #
    # The first loop's try/except does not cover this: grpc connects lazily, so start() succeeds
    # against a dead switch and the failure surfaces here, or asynchronously in the stream receiver.
    broken = set()
    # [Co-developed with claude code -- Adam]
    # 🔴 THE PUSH GATE. SetForwardingPipelineConfig empties every table, and a switch accepts it
    # from a client whose arbitration it refused (p4_proxy/reference/p4runtime_mastership_probe.py,
    # scenario 2): a second proxy started against a live fabric would wipe the first one's
    # switches and both would report success. Readopt has refused such a push since 08-13
    # (TopologyManager.readopt_switch); startup waits here for `mastership_confirmed` and pushes
    # nothing to a switch that never confirms. ONE deadline for all switches, so N silent
    # switches cost one wait, not N.
    #
    # Why it did not confirm decides the words, not the outcome. A switch that answered step 0's
    # COOKIE_ONLY read (`_cookies_before_push[i]["unknown"]` is None) is up and not ours:
    # readopt's own sentence. One that did not answer is down or unreachable, which is what
    # `broken` was always for, and is told so. Neither is pushed to (fail closed).
    #
    # A switch whose step-0 read failed is not waited for: its stream is not retried, so it
    # cannot confirm, and one switch that is down must not cost the fabric the whole wait.
    refused = {}  # dpid -> (the log sentence, the short reason the journal and telemetry carry)
    if gated:
        def unanswered(i):
            return (_cookies_before_push.get(i) or {}).get("unknown")

        waiting = [i for i in gated if unanswered(i) is None]
        deadline = time.monotonic() + mastership_wait_seconds
        while True:
            for i in [i for i in waiting if confirmed(i)]:
                waiting.remove(i)
                if release is not None:
                    release(i)
            if not waiting or time.monotonic() >= deadline:
                break
            await asyncio.sleep(min(0.05, max(0.0, deadline - time.monotonic())))
        for i in gated:
            if confirmed(i):
                if release is not None:
                    release(i)
            elif unanswered(i) is None:
                refused[i] = (NOT_PRIMARY_ERROR,
                              "no pipeline was pushed, this proxy is not primary on it")
            else:
                said = f"did not answer at startup ({unanswered(i)}); no pipeline was pushed"
                refused[i] = (said, f"the switch {said}")
            # [Co-developed with claude code -- Adam]
            # Withheld here as well as at the top: the flag can drop after the first look (a
            # later arbitration message overwrites it, a lost stream clears it), and a switch
            # that read as confirmed then is released above but is refused here.
            if i in refused and withhold is not None:
                withhold(i)
    for i, client in clients.items():
        if read_only or not client.json_path:
            continue
        if i in refused:
            broken.add(i)
            print(f"[Proxy Agent] Switch {i}: {refused[i][0]}")
            # [Co-developed with claude code -- Adam]
            # Withheld when it was classified (above): no route and no /stats/flowentry write
            # until a readopt or a proxy restart confirms this proxy.
            continue
        # KNOWN-ISSUES A-4c: the push empties this switch, and the rules a previous proxy wrote
        # through /stats/flowentry/* under the cookie it held go with it. They are reported
        # (GET /p4/switch_state `ryu_rules_lost`, which the kernel logs), never replayed: the
        # journal holds requests, not the reasons for them. A fresh bmv2 held no cookie, so a
        # whole-stack restart reports nothing; a push that raised may still have emptied the
        # tables, so it reports an unknown count. [Co-developed with claude code -- Adam]
        close = getattr(topo, "close_ryu_generation", None)
        before = _cookies_before_push.get(i) or {"cookie": None, "unknown": None}
        try:
            client.set_forwarding_pipeline_config()
            print(f"[Proxy Agent] Connected to Switch {i}")
        except Exception as e:  # noqa: BLE001 -- one switch must not take down the other nine
            broken.add(i)
            print(f"[Proxy Agent] Switch {i}: pipeline push failed, continuing without it: "
                  f"{type(e).__name__}: {e}")
            if close is not None:
                close(i, before["cookie"], "proxy_restart", client, push_failed=True)
            continue
        if close is not None:
            close(i, before["cookie"], "proxy_restart", client, cookie_unknown=before["unknown"])

    if broken:
        # [Co-developed with claude code -- Adam]
        # Loud and explicit about the consequence, because a partially-started proxy looks healthy.
        # These switches keep their P4RuntimeClient, so the liveness poller still probes them.
        # The probe is a read that needs no mastership; it fails on a switch that is down or that
        # holds no pipeline. So a switch that is down, or whose push failed and which kept no
        # older pipeline, or which answered the startup read with FAILED_PRECONDITION (no pipeline
        # at all, though it counts as having answered), reports probe_ok=false on
        # `GET /p4/switch_state`, which is what lets the kernel show it as down rather than merely
        # absent. One that answered with a pipeline of another controller's, and one whose push
        # failed but which kept an older pipeline, report probe_ok=true, so they can be listed on
        # /v1.0/topology/switches and enabled by the kernel's own topology poll. What none of them
        # get from this proxy is `inform_switch_entered`.
        print(f"[Proxy Agent] {len(broken)} of {len(clients)} switches have no pipeline from this "
              f"proxy ({sorted(broken)}); it will not tell the kernel they entered. "
              f"POST /p4/readopt/<dpid> pushes the pipeline once the cause is gone")

    # --- the package's own table entries. [Co-developed with claude code -- Adam] -----------
    #
    # 🔴 ONLY ON A FOREIGN PIPELINE, and only after the push that loaded it. Under NDTwin's own
    # pipeline a package's entries stay RECORDED AND UNAPPLIED, which is what the first version did
    # and what `live-p1/02` asserts: those files are written against the exercise's tables, and
    # `MyIngress.ipv4_lpm` in `basic.p4` is not `MyIngress.ipv4_lpm` in `ndtwin_switch.p4` even
    # though the two strings are equal -- applying them would put the exercise's forwarding
    # decisions into our pipeline, on top of the routes install_initial_routes computes, and
    # both would report success.
    #
    # Recorded per switch whether or not anything was applied: `recorded` with `applied: 0` on
    # our own pipeline is a sentence ("these exist and were deliberately not used"), and the
    # same pair on a foreign one after a failure is a different sentence that must not look
    # like it.
    entry_errors = {}
    for i, client in clients.items():
        recorded = package.entries_recorded().get(str(i), 0)
        counts = {"applied": 0, "failed": 0, "errors": []}
        if i in foreign and i not in broken and not read_only:
            counts = apply_package_entries(client, package_entries_path(package, i))
            print(f"[Proxy Agent] Switch {i} runs the package's own pipeline: "
                  f"{counts['applied']} of {recorded} declared table entries applied, "
                  f"{counts['failed']} refused")
        _record_table_entries(i, recorded, counts["applied"], counts["failed"])
        if counts["errors"]:
            entry_errors[str(i)] = counts["errors"]

        # --- the table-entry journal, steps 1 and 3-6. [Co-developed with claude code -- Adam]
        #
        # After the package's own entries (a journaled modify or delete may be aimed at one of
        # them), before the PRE, on every switch whose pipeline this startup pushed. Under the
        # switch's lock although nothing else runs yet -- uvicorn serves only after startup --
        # because the snapshot is taken under it wherever it is taken (rule_journal
        # write_snapshot).
        if read_only:
            journals.note_skipped(i, "external control plane")
        elif i in broken:
            # With the journal off a readopt replays nothing either, so it is not promised.
            # [Co-developed with claude code -- Adam]
            what = refused[i][1] if i in refused else "the pipeline push failed"
            journals.note_skipped(i, f"{what}; a readopt of this switch "
                                     "replays its journal" if journals.enabled else
                                     f"{what}, and the table-entry journal is off")
        elif not client.json_path:
            # The push loop's own test: no pipeline was pushed, so nothing was emptied, and a
            # replay would meet every journalled entry still there. [Co-developed with claude
            # code -- Adam]
            journals.note_skipped(i, "no pipeline was pushed to this switch (it has no "
                                     "program file), so nothing was emptied to put back")
        else:
            with journals.journal_for(i).lock:
                replay_table_journal(client, i, journals, package, "startup")

        # --- the PRE half of the same file. [Co-developed with claude code -- Adam]
        #
        # 🔴 ON EVERY SWITCH, NOT ONLY THE FOREIGN ONES -- the one place this loop treats the two
        # kinds differently. A multicast group and a clone session are target objects with no
        # program in them, so `mcast_grp 1 -> ports 2,3,4` means the same thing under
        # ndtwin_switch.p4 as under the exercise's own, and a package that brings NDTwin's
        # pipeline WITH its own topology (`convert --ndtwin-pipeline`, which live-p1/02 uses) is
        # exactly the case that would otherwise silently lose its groups.
        #
        # After the table entries, before the telemetry loop. Before, because this proxy's own
        # clone session is written down there and must win if a package declares the same id;
        # after, because a package's groups are part of its forwarding and its table entries are
        # what reference them.
        pre = _blank_pre_counts()
        if i not in broken and not read_only:
            pre = apply_package_pre_entries(client, package_entries_path(package, i))
            if pre["multicast"]["recorded"] or pre["clone"]["recorded"]:
                print(f"[Proxy Agent] Switch {i}: "
                      f"{pre['multicast']['applied']}/{pre['multicast']['recorded']} multicast "
                      f"group(s) and {pre['clone']['applied']}/{pre['clone']['recorded']} clone "
                      f"session(s) from the package programmed, "
                      f"{pre['multicast']['failed'] + pre['clone']['failed']} refused")
            if pre.get("errors"):
                entry_errors.setdefault(str(i), []).extend(pre["errors"])
        _record_pre_entries(i, pre)

    # --- telemetry --------------------------------------------------------------------
    # [Co-developed with claude code -- Adam]
    #
    # Must come after the pipeline is pushed: the clone session lives in the pipeline's PRE, so
    # programming it earlier would be discarded. start(push_config=False) above is why this is
    # not done inside start().
    # [Co-developed with claude code -- Adam]
    # Loaded unconditionally. This used to read `{} if read_only else agent_ips_loader()`, which
    # made the read-only skip below unreachable: with no agent IPs every switch fell out of the
    # loop one branch earlier, at "no IP in the topology file", so the two guards masked each
    # other and tests/shell/mutate_app_package.sh's M19 survived -- deleting either one changed
    # nothing observable. One guard, one reason, and the message a reader sees is the true one.
    agent_ips = agent_ips_loader()
    telemetry = []

    def _ids_of(client):
        """The five packet_in ids this switch's p4info gave, as a dict, or None."""
        ids = getattr(client, "packet_in_ids", None)
        return None if ids is None else ids.as_dict()

    for i, client in clients.items():
        source = telemetry_sources[i]
        if read_only:
            # Not "telemetry failed" -- telemetry was never attempted. The clone session is a
            # WRITE into the pipeline's PRE, and the pipeline belongs to somebody else's
            # controller. Reported through `control_plane.skipped`, which is the only way a
            # reader can tell this apart from a fabric whose sampling broke.
            _record_telemetry(i, source, False, False, _ids_of(client),
                              "the app package declares an external control plane: this proxy "
                              "writes nothing, so no clone session was programmed whatever the "
                              "telemetry source says")
            continue
        if i in broken:
            # The clone session lives in the pipeline's PRE, so there is nothing to program it into.
            # [Co-developed with claude code -- Adam]
            _record_telemetry(i, source, False, False, _ids_of(client),
                              (f"{refused[i][1]}, so no clone session was programmed"
                               if i in refused else
                               "the pipeline push failed for this switch, so there is no PRE to "
                               "program a clone session into"))
            continue
        if i in foreign and source != TELEMETRY_COOPERATIVE:
            # [Co-developed with claude code -- Adam]
            # 🔴 The PRE write would SUCCEED. A clone session is a target-level object, not part
            # of the P4 program, so bmv2 accepts it against any pipeline -- and then nothing ever
            # clones into it, because a program with no `clone_preserving_field_list` never
            # clones. The result is a switch registered for sFlow, a session programmed, no error
            # anywhere, and zero samples for the rest of the run: "reports zero rather than
            # reports an error" with every intermediate step green.
            #
            # register_switch is skipped for the same reason. A registered switch that never
            # samples is an agent address the kernel attributes nothing to.
            #
            # 🔴 `and source != TELEMETRY_COOPERATIVE` IS THE POINT. An earlier version
            # skipped every foreign switch unconditionally --
            # which made `p4_src/ndtwin_telemetry.p4` decorative: a program that includes it CAN
            # clone to the CPU port, and the proxy still refused to program the session. The
            # cooperative case now falls through to the code below, and `switch_skips_for` says
            # so on that switch's `pipeline.skipped`. `auto` still answers `link` for a foreign
            # pipeline, so `basic` and `source_routing` reach this branch exactly as before and
            # live-p1/02 is unchanged.
            print(f"[Proxy Agent] Switch {i} runs the package's own pipeline, which does not "
                  f"clone to the CPU port; no clone session and no sFlow registration for it "
                  f"({SKIP_CLONE}, {SKIP_TELEMETRY} on GET /p4/switch_state)")
            _record_telemetry(i, source, False, False, _ids_of(client),
                              f"this switch runs the app package's own pipeline, which does not "
                              f"clone to the CPU port; its samples come from '{source}'")
            _record_pipeline_skips(i, switch_skips_for(package, i, ndtwin=False,
                                                       cooperative=False))
            continue

        # --- the source decides, and the two others are not failures.
        # [Co-developed with claude code -- Adam]
        #
        # 🔴 EXCLUSIVE, AND THAT IS THE WHOLE POINT. Under `link` the switch-side veths are
        # sampled by tc filters and a separate emitter synthesises the sFlow. If this proxy ALSO
        # programmed a clone session, the same packet would be counted twice -- once cloned to
        # the CPU and once sampled on the wire -- into the same edge's byte total, and the twin
        # would read exactly double with nothing anywhere reporting an error. `none` is the
        # measurement's control arm and must sample nothing at all.
        #
        # Placed after the `foreign` branch so that branch's message and behaviour are untouched
        # (its `pipeline.skipped` list is frozen), and so an `auto` fabric on NDTwin's
        # own pipeline reaches the code below exactly as it did before telemetry sources.
        if source != TELEMETRY_COOPERATIVE:
            print(f"[Proxy Agent] Switch {i}: telemetry source is '{source}', so this proxy "
                  f"programs no clone session and registers no sFlow agent for it "
                  f"({SKIP_CLONE}, {SKIP_TELEMETRY} on GET /p4/switch_state). "
                  f"{'Its samples come from the link emitter.' if source == TELEMETRY_LINK else 'Nothing samples this switch.'}")
            _record_telemetry(i, source, False, False, _ids_of(client),
                              f"telemetry source '{source}': the cooperative path is off for "
                              f"this switch on purpose, so that nothing is counted twice")
            continue

        agent_ip = agent_ips.get(i)
        if agent_ip is None:
            print(f"[Proxy Agent] Switch {i} has no IP in the topology file; "
                  f"its samples would be attributed to nothing, so telemetry is off for it")
            _record_telemetry(i, source, False, False, _ids_of(client),
                              "this switch has no IP in the topology file, so its samples would "
                              "be attributed to no edge")
            continue

        # 🔴 WHOSE PIPELINE IT IS STOPS MATTERING HERE. Everything below
        # is decided by the resolved source and by whether this switch's own program declares
        # the header -- and the second is guaranteed, because a `cooperative` switch without it
        # already took the refusal above. So a foreign switch that included
        # ndtwin_telemetry.p4 gets the same clone session, the same registration and the same
        # empty `pipeline.skipped` as an NDTwin one.
        _record_pipeline_skips(i, switch_skips_for(package, i, ndtwin=i not in foreign,
                                                   cooperative=True))
        sflow.register_switch(i, agent_ip)
        client.sample_callback = sflow.handle_sample
        if client.write_clone_session():
            telemetry.append(i)
            print(f"[Proxy Agent] Switch {i} sampling to sFlow as {agent_ip}"
                  + (" (its own program carries the cooperative header)" if i in foreign else ""))
            _record_telemetry(i, source, True, True, _ids_of(client),
                              f"cooperative telemetry: the pipeline clones 1-in-N to the CPU "
                              f"port and this proxy emits sFlow as {agent_ip}")
        else:
            # Reported loudly: the pipeline still clones, bmv2 still drops the copy, and
            # everything downstream looks healthy while reporting zero traffic.
            print(f"[Proxy Agent] Switch {i}: clone session failed, NO telemetry from it")
            _record_telemetry(i, source, False, True, _ids_of(client),
                              "cooperative telemetry was asked for and the clone session could "
                              "not be programmed: this switch is registered with the emitter "
                              "and will produce no samples")

    # --- tell the kernel these switches exist -----------------------------------------
    # [Co-developed with claude code -- Adam]
    #
    # Deliberately after the pipeline push, not on mastership: `isEnabled` means "the control
    # plane can drive this switch", and a switch holding mastership with no pipeline loaded
    # cannot forward anything. Doing it here also means we only claim switches we really did
    # set up -- `clients` only contains the ones that connected, and `broken` is excluded below
    # for the same reason: claiming a switch whose pipeline push failed would enable a vertex the
    # control plane demonstrably cannot drive.
    #
    # This is the call that makes the graph live. Without it every vertex and edge stays
    # isEnabled=false, which silently empties BFS pathing, flow-table polling and link-usage
    # attribution -- flows are still detected, but every `path` is [] and every rate is 0.
    usable = [i for i in clients if i not in broken]
    entered = [i for i in usable if kernel.switch_entered(i)]
    not_entered = [i for i in usable if i not in entered]
    if not not_entered:
        print(f"[Proxy Agent] Kernel acknowledged all {len(entered)} usable switches")
    else:
        # [Co-developed with claude code -- Adam]
        # Under stack.sh's ordering this is the NORMAL case, not a failure: the kernel
        # deliberately starts after the proxy, so the startup push always lands on a closed
        # port. Nothing stays broken -- the kernel's topology poll enables switches on its own
        # (TopologyAndFlowMonitor.cpp:566) -- and a bounded background retry re-pushes so the
        # notification path still delivers once the kernel is up. The previous message here
        # declared the graph permanently degraded; the 2026-08-15 overnight audit took it at
        # its word and misdiagnosed a healthy era.
        print(f"[Proxy Agent] Kernel did not acknowledge {len(not_entered)}/{len(usable)} "
              f"switches yet ({not_entered}) -- normal when the kernel starts after the proxy. "
              f"Its topology poll enables switches on its own; retrying the push in the "
              f"background for up to 5 minutes.")
        threading.Thread(
            target=kernel_notifier.renotify_until_acknowledged,
            args=(kernel.switch_entered, not_entered),
            daemon=True,
            name="switch-entered-retry",
        ).start()

    # --- what a foreign pipeline takes away from the whole fabric -----------------------
    # [Co-developed with claude code -- Adam]
    #
    # LLDP discovery, the link watchdog and (through them) install_initial_routes all ride
    # packet-out and packet-in. Those need a controller header, and the p4info says which
    # programs have one: `ndtwin_switch` declares two `controller_packet_metadata` entries,
    # `basic` and `source_routing` declare none. A packet-out into such a pipeline is not an
    # error, it is a frame the parser was never written to emit -- so discovery would find
    # nothing and the watchdog, which seeds every declared link and waits for beacons, would
    # report the ENTIRE fabric down inside its timeout. A fabric-wide false alarm is worse than
    # the absence it replaces, which is the same argument `external` mode already makes.
    #
    # Fabric-wide on ONE switch being foreign, not per switch: a beacon leaves one switch and
    # arrives at another, so a link between an NDTwin switch and a package switch cannot be
    # discovered either, and a watchdog seeded with every declared link would mark it down.
    #
    # 🔴 REBOUND ONTO `read_only` RATHER THAN ADDED AS A SECOND CONDITION. From this line down,
    # every `if not read_only:` is asking one question -- "may this proxy drive this fabric
    # through the CPU port?" -- and the answer is now no for a second reason. The two reasons
    # stay apart where a reader looks for them: `control_plane.mode` says which one, and every
    # switch's `pipeline.ndtwin` says which switches. (The mechanical constraint is real too:
    # `tests/shell/mutate_app_package.sh` M18 anchors on those exact three lines, and that gate
    # belongs to another change's file.)
    #: Whether this startup put NDTwin's routes into a foreign fabric's own route tables.
    #: [Co-developed with claude code -- Adam]
    routes_owned = False
    route_counts = None
    #: [Co-developed with claude code -- Adam] The foreign fabric's startup line, printed once the
    #: heartbeat decision below has settled `skipped`.
    foreign_note = None
    if foreign and not read_only:
        skipped.extend(FOREIGN_PIPELINE_FABRIC_SKIPS)
        # [Co-developed with claude code -- Adam]
        # 🔴 The ONE of the three that can come back, and only when EVERY
        # foreign switch binds roles.ipv4_route with owner `ndtwin`. One unbound switch, or one
        # whose author kept the table (`owner: package`), and the routes stay skipped for the
        # whole fabric exactly as before -- a shortest path that crosses a switch NDTwin may not
        # write is a path half-installed. LLDP and the watchdog are NOT affected: they still
        # ride a controller header these programs do not have.
        routes_owned = routes_owned_by_ndtwin(clients, foreign)
        if routes_owned and SKIP_ROUTES in skipped:
            skipped.remove(SKIP_ROUTES)
        # [Co-developed with claude code -- Adam] "watch links"
        # became "run the LLDP beacon watchdog" -- links on this fabric ARE watched now, by the
        # root helper's heartbeat, and the sentence has to stop saying otherwise.
        steps = ("send LLDP beacons or run the LLDP beacon watchdog" if routes_owned
                 else "send LLDP beacons, run the LLDP beacon watchdog or install routes")
        # [Co-developed with claude code -- Adam] NOT printed here. The
        # Skipped list below is the one `control_plane.skipped` serves, and `link_watchdog` leaves
        # it only after the heartbeat decision further down -- printed here, the log named the
        # watchdog skipped on every fabric the heartbeat drives, one line above the line saying it
        # runs.
        foreign_note = (f"[Proxy Agent] {len(foreign)} of {len(clients)} switches "
                        f"({sorted(foreign)}) run the app package's own pipeline, which carries no "
                        f"controller header: this proxy will not {steps} on ANY switch of this "
                        f"fabric. ")
        read_only = True
        # 🔴 The links come from the package's topology instead of
        # LLDP, through the same add_link LLDP uses -- and NOTHING is sent to the kernel's
        # link_recovery_detected / link_failure_detected. A declaration says "this cable exists",
        # not "this cable just came back"; see TopologyManager.seed_declared_links.
        # 🔴 `declared_links` is the MODE, set whatever the seed managed;
        # the seed's own outcome is `declared_links_seed`, served at fabric level.
        seeded, seed_error = _seed_declared_links(topo, package)
        _fabric.update(lldp=False, watchdog=False, declared_links=True,
                       declared_links_seed={"directions": seeded, "error": seed_error})
    elif read_only and foreign:
        # [Co-developed with claude code -- Adam] 🔴 AN EXTERNAL CONTROL PLANE ON ITS OWN PIPELINE
        # DETECTS, AND NOTHING MORE (09-27). The exercise's controller still owns every table and
        # this proxy still writes nothing: every client here was built without arbitration and
        # refuses every write (`_refuse_write`), and `install_initial_routes` stays in `skipped`,
        # so the watchdog pass below reports a transition and rewrites no route
        # (`routes_to_attached_hosts_only`, set from that list two statements down). What is new
        # is only the detection: the package's cables are declared exactly as on a foreign fabric,
        # and the root helper's heartbeat (`ndt up p4 --app` starts it on every foreign pipeline
        # now) says which of them still carry frames. `reroute` stays false with the reason
        # `external_control_plane` whatever the heartbeat says (`_fabric_reroute` asks
        # `external` first).
        seeded, seed_error = _seed_declared_links(topo, package)
        _fabric.update(lldp=False, watchdog=False, declared_links=True,
                       declared_links_seed={"directions": seeded, "error": seed_error})
        # [Co-developed with claude code -- Adam] The declared links seed the graph
        # for the heartbeat, NOT for paths: the forwarding is the exercise's controller's and none
        # of it is known here, so `/ryu_server/all_destination_paths` reports none (it rendered
        # shortest paths over these links from 09-27 -- a guess served as the twin's answer).
        topo.destination_paths_unknown = True
    elif read_only:
        # `external` on NDTwin's own pipeline: nothing discovers links and nothing seeds them. The
        # root helper refuses a heartbeat on NDTwin's pipeline and `ndt up` asks for none there.
        _fabric.update(lldp=False, watchdog=False, declared_links=False)

    # [Co-developed with claude code -- Adam] The fabric's route
    # skip reaches the route writer itself, so every later writer (readopt's refill) obeys it --
    # not only this startup. Set before the one install below, which only runs when the routes
    # are NOT skipped.
    topo.routes_to_attached_hosts_only = SKIP_ROUTES in skipped
    if routes_owned:
        route_counts = _install_owned_routes(topo)

    # [Co-developed with claude code -- Adam]
    # 🔴 THE HEARTBEAT WATCHDOG, ON A FOREIGN FABRIC ONLY. The
    # links were declared above; the root helper's heartbeat (started by `ndt up p4 --app` on a
    # foreign fabric, never on NDTwin's own pipeline) says which of them still carry frames, and
    # the ONE watchdog pass judges that with the beacon rule. After the route decision, because
    # the pass reads `routes_to_attached_hosts_only` to decide between rerouting and detecting
    # only. The LLDP BEACONS stay off and `lldp_discovery` stays in `control_plane.skipped`: they
    # ride a controller header these programs do not have. [Co-developed with claude code -- Adam]
    # An external control plane on its own pipeline gets it too (09-27), detect only: it skips
    # install_initial_routes, so the pass takes the report-and-do-not-reroute branch.
    # [Co-developed with claude code -- Adam] 🔴 DECIDED 09-27: `link_watchdog` LEAVES
    # `control_plane.skipped` when the heartbeat drives the watchdog -- the watchdog IS running,
    # fed by the heartbeat instead of by beacons, and a list that says it was skipped tells a reader
    # no cut on this fabric is watched. It stays named skipped when the heartbeat watchdog did not
    # start (heartbeat.watchdog `not_started`, with its error): then nothing watches the links.
    if _fabric.get("declared_links"):
        _fabric["routes_blocked"] = _routes_blocked_word(clients, foreign)
        started, error = _start_heartbeat_watchdog(topo)
        _fabric.update(heartbeat_watchdog=started, heartbeat_error=error)
        if started and SKIP_WATCHDOG in skipped:
            skipped.remove(SKIP_WATCHDOG)
    if _fabric.get("external"):
        print(f"[Proxy Agent] external control plane, skipped: {', '.join(sorted(set(skipped)))}. "
              f"Reported on GET /p4/switch_state.")
    if foreign_note is not None:
        print(foreign_note + f"Skipped: {', '.join(sorted(set(skipped)))}. The per-switch skips (no "
                             f"clone session, no sFlow) are on each switch's own `pipeline.skipped`, "
                             f"because the switches beside these still have both. Reported on GET "
                             f"/p4/switch_state.")

    # Start LLDP dynamic topology discovery
    #
    # Skipped under an external control plane: discovery works by sending packet-outs and
    # reading the packet-ins they cause, and both ride the arbitration stream this client did
    # not open. It would also be a write. The consequence -- no discovered links, so
    # `install_initial_routes` is never reached either (its only automatic callers are this and
    # the watchdog below) -- is exactly why both appear in `control_plane.skipped`.
    if not read_only:
        try:
            topo.start_lldp_discovery()
            print("[Proxy Agent] Started LLDP Discovery...")
            _fabric["lldp"] = True
        except Exception as e:
            print(f"[Proxy Agent] Failed to start LLDP discovery: {e}")
            _fabric["lldp"] = False

    # [Co-developed with claude code -- Adam]
    # The other half of LLDP: beacons that stop arriving are how a link failure is detected, and
    # until this existed only the discovery direction was wired. A link that went down stayed up
    # in the twin forever.
    #
    # Skipped under an external control plane for the same reason discovery is: the beacons it
    # waits for are packet-outs this proxy is not allowed to send, so every link would be
    # reported down within the timeout -- a fabric-wide false alarm, which is worse than the
    # absence it replaces. Named in `control_plane.skipped` so "no link failures reported" is
    # not read as "no link failures".
    if not read_only:
        try:
            # seed_expected=True enters every link the topology file declares, so one that was
            # already broken when this process started is reported rather than merely never
            # discovered. The kernel graph is correct either way -- an undiscovered edge is never
            # enabled -- but without seeding nothing says *which* link is missing, and
            # "38/40 edges" is a puzzle rather than a diagnosis.
            #
            # Safe to enable as of 2026-08-10: the receive-side port assumption it rests on was
            # verified live on ten bmv2 switches (32/32 statically, 16/16 observed ingress ports).
            # The startup grace is 30 s against a measured discovery time of ~2 s.
            #
            # ⚠️ That verification is specific to this topology file plus p4_testbed_topo.py. A
            # topology declaring links Mininet does not wire would report them down forever.
            # [Co-developed with claude code -- Adam]
            topo.start_link_watchdog(seed_expected=True)
            print("[Proxy Agent] Started LLDP link watchdog...")
            _fabric["watchdog"] = True
        except Exception as e:
            print(f"[Proxy Agent] Failed to start link watchdog: {e}; link failures will not be "
                  f"reported and the graph will keep showing failed links as up")
            _fabric["watchdog"] = False

    # [Co-developed with claude code -- Adam]
    # Feeds GET /p4/switch_state, which the kernel's pingWorker reads once a second. Without it
    # every switch reports probe_ok=null forever, and the kernel's policy answers Unknown -- so the
    # graph keeps whatever liveness it was last told rather than reporting a fault. That is the safe
    # direction, but it means a failure to start here is invisible on the kernel side, so say so.
    try:
        topo.start_liveness_polling()
        print("[Proxy Agent] Started liveness polling...")
    except Exception as e:
        print(f"[Proxy Agent] Failed to start liveness polling: {e}; /p4/switch_state will report "
              f"no probe results and the kernel will not update bmv2 switch liveness")

    return {
        "clients": clients,
        "broken": sorted(broken),
        "telemetry": telemetry,
        "entered": entered,
        "not_entered": not_entered,
        # What this proxy did NOT do to the fabric, recorded where `GET /p4/switch_state` can
        # serve it. `[]` here means every step ran -- which is the baseline fabric's answer, and
        # is a different statement from the `null` the endpoint serves before startup has run.
        "control_plane": _record_control_plane(package, skipped),
        # [Co-developed with claude code -- Adam]
        # Which program each switch runs, and what this proxy managed to write onto it. Returned
        # as well as served so a test can assert the decision without an HTTP layer, and so the
        # numbers a live run reports come from the same dictionaries the endpoint reads.
        "pipelines": pipelines_report(),
        "table_entries": table_entries_report(),
        # Non-empty only when an entry was refused. The counts say how many; this says which,
        # and a count with no reason is a number nobody can act on.
        "entry_errors": entry_errors,
        # [Co-developed with claude code -- Adam]
        # `telemetry` above stays what it has always been -- the dpids whose
        # clone session went in -- because `live-p1/01` reads it and a key that changes meaning
        # under the same name is the worst of both. These two are new: the word each switch
        # resolved to, and the full per-switch disclosure the endpoint serves.
        "telemetry_sources": {str(dpid): word for dpid, word in telemetry_sources.items()},
        "telemetry_report": telemetry_report(),
        "pre_entries": pre_entries_report(),
        # [Co-developed with claude code -- Adam] What each switch can
        # be asked to do, and -- on a foreign fabric whose every switch binds its route table
        # with owner ndtwin -- how many of NDTwin's routes went into those tables (None when
        # none were attempted, which is every other fabric).
        "capabilities": _record_and_report_capabilities(package, clients, foreign),
        "owned_routes": route_counts,
    }


@app.on_event("startup")
async def startup_event():
    await startup(build_p4_clients, sflow, kernel, topo)


@app.on_event("shutdown")
async def shutdown_event():
    print("[Proxy Agent] Shutting down...")
    # [Co-developed with claude code -- Adam]
    # All three background loops, not just the poller: the LLDP beacon thread had no stop at all,
    # so it kept calling send_packet_out on clients that shutdown() had already torn down.
    topo.stop_lldp_discovery()
    topo.stop_link_watchdog()
    topo.stop_liveness_polling()
    # topo.switches, not a startup-time copy: readopt swaps entries in it, and the copy went
    # stale the first time a switch was power-cycled. list() because readopt may be mid-swap.
    for dpid, client in list(topo.switches.items()):
        try:
            client.stop()
        except Exception as e:  # noqa: BLE001
            print(f"[Proxy Agent] switch {dpid} refused to stop cleanly "
                  f"({type(e).__name__}: {e}); continuing shutdown")
    sflow.close()

#: The address the HTTP API listens on. Loopback unless the operator says otherwise.
#:
#: [Co-developed with claude code -- Adam]
#: The API has no authentication, and it can do real damage to the fabric: `POST /p4/readopt/{dpid}`
#: re-pushes the pipeline (which empties the switch's tables), and `/p4/table_entry`,
#: `/p4/multicast_group` and `/stats/flowentry/*` write rules. It used to bind 0.0.0.0, so anyone
#: who could reach the machine could call them. Every consumer in this repo (the kernel's
#: `P4_PROXY_IP_AND_PORT = "localhost:8081"`, `ndt`, `stack.sh`, the health tools) runs on the
#: same machine, so loopback costs them nothing. To listen elsewhere, set NDTWIN_PROXY_HOST
#: (`0.0.0.0` for every interface, or one address) -- and put your own access control in front.
HOST_ENV_VAR = "NDTWIN_PROXY_HOST"
DEFAULT_HOST = "127.0.0.1"
PORT = 8081


def listen_host(env=None) -> str:
    """The address to listen on: NDTWIN_PROXY_HOST when set and non-empty, else loopback."""
    if env is None:
        env = os.environ
    return (env.get(HOST_ENV_VAR) or "").strip() or DEFAULT_HOST


def _is_loopback(host: str) -> bool:
    """Whether `host` (a numeric address) is loopback; ::ffff:127.0.0.1 counts as 127.0.0.1."""
    try:
        ip = ipaddress.ip_address(host.split("%", 1)[0])
    except ValueError:
        return False
    mapped = getattr(ip, "ipv4_mapped", None)
    return (mapped or ip).is_loopback


def _is_wildcard(host: str) -> bool:
    try:
        return ipaddress.ip_address(host.split("%", 1)[0]).is_unspecified
    except ValueError:
        return False


def _hostport(host: str, port: int) -> str:
    return f"[{host}]:{port}" if ":" in host else f"{host}:{port}"


def _refuse(text: str):
    print(text, file=sys.stderr)
    sys.exit(1)


def _refuse_port_taken(port: int, detail: str, answered: bool = True):
    """The refusal for a taken port; `detail` says how it was found taken.

    [Co-developed with claude code -- Adam]
    `answered` is False when nothing answered a connection on the port, so neither "almost
    certainly running" nor "`curl` would answer" can be said there."""
    if not answered:
        _refuse(
            f"[Proxy Agent] REFUSING to start: port {port} is already in use ({detail}).\n"
            f"[Proxy Agent] Another proxy agent may be running behind a packet filter on this\n"
            f"[Proxy Agent] machine's loopback, or another program still holds the port. This\n"
            f"[Proxy Agent] process has NOT connected to any switch and has NOT installed any\n"
            f"[Proxy Agent] rules -- two agents writing to the same BMv2 fabric corrupt each\n"
            f"[Proxy Agent] other's forwarding state.\n"
            f"[Proxy Agent] Stop the running agent first, or free port {port}.")
        return
    _refuse(
        f"[Proxy Agent] REFUSING to start: port {port} is already in use ({detail}).\n"
        f"[Proxy Agent] Another proxy agent is almost certainly running. This process has\n"
        f"[Proxy Agent] NOT connected to any switch and has NOT installed any rules --\n"
        f"[Proxy Agent] two agents writing to the same BMv2 fabric corrupt each other's\n"
        f"[Proxy Agent] forwarding state, and `curl :{port}` would answer from the other one.\n"
        f"[Proxy Agent] Stop the running agent first, or free port {port}.")


def _answers_on_loopback(port: int):
    """'127.0.0.1' or '::1' when something already accepts connections there on `port`, else None.

    [Co-developed with claude code -- Adam]
    Binding one address does not conflict with a listener on another: a proxy on 127.0.0.1 and
    a second one asked for ::1 (or one LAN address) would both bind. The proxy's own clients
    and every other proxy start through loopback, so loopback is where a running agent is
    looked for before a non-wildcard address is bound."""
    for family, addr in ((socket.AF_INET, "127.0.0.1"), (socket.AF_INET6, "::1")):
        try:
            probe = socket.socket(family, socket.SOCK_STREAM)
        except OSError:  # no IPv6 here
            continue
        try:
            probe.settimeout(0.5)
            if probe.connect_ex((addr, port)) == 0:
                return addr
        except OSError:
            pass
        finally:
            probe.close()
    return None


def _held_on_loopback(port: int):
    """'127.0.0.1' or '::1' when a socket there already holds `port` against a bind, else None.

    [Co-developed with claude code -- Adam]
    The connect in _answers_on_loopback cannot see a listener whose packets a packet filter
    drops: a connect to a filtered ::1 times out with an agent listening behind it, while a
    bind there still fails with EADDRINUSE. The throwaway socket gets the options the real one
    would (SO_REUSEADDR and, for ::1, IPV6_V6ONLY) and is closed at once. With SO_REUSEADDR,
    a socket that is not listening and has SO_REUSEADDR itself does not count: connections an
    agent left in TIME_WAIT, or another agent's sockets while both start at once. A port that
    another program's socket still holds without SO_REUSEADDR does count (a TIME_WAIT after it
    closed a connection, a socket bound but not listening, a connection whose listener closed),
    so a start is refused while it holds the port. Only EADDRINUSE counts: no IPv6 on this
    host, an address it does not have, or a port it may not bind leaves loopback free."""
    for family, addr in ((socket.AF_INET, "127.0.0.1"), (socket.AF_INET6, "::1")):
        try:
            probe = socket.socket(family, socket.SOCK_STREAM)
        except OSError:  # no IPv6 here
            continue
        try:
            probe.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            if family == socket.AF_INET6:
                probe.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
            probe.bind((addr, port))
        except OSError as exc:
            if exc.errno == errno.EADDRINUSE:
                return addr
        finally:
            probe.close()
    return None


def claim_listen_socket(host: str = None, port: int = PORT):
    """
    Take the listening socket before uvicorn is allowed to run the app.

    [Co-developed with claude code -- Adam]
    uvicorn runs the ASGI lifespan *before* it binds -- `server.py:103-104` awaits
    `lifespan.startup()` and the bind comes afterwards; the ordering is the same in every
    uvicorn installed here (0.49.0, 0.51.0, 0.52.1), so it is not a version quirk. This
    proxy's startup event opens gRPC channels, pushes pipeline config and installs forwarding
    rules, which means a second instance launched against a taken port writes to the fabric
    first and discovers it cannot serve second. Measured: ten `Setting Forwarding Pipeline
    Config...` calls, LLDP discovery started and the link watchdog seeded, all before
    `[Errno 98] address already in use`.

    So the guard cannot live in uvicorn's bind-failure path -- by the time that runs, the
    damage is done. It has to be here, ahead of `Server.run`.

    The socket is handed to uvicorn rather than closed and re-bound, because closing it would
    reopen exactly the race this exists to remove.
    """
    if host is None:
        host = listen_host()
    # A numeric address only (AI_NUMERICHOST): a hostname would resolve to whichever address the
    # resolver lists first, and a typo would otherwise fail somewhere less obvious.
    try:
        family, _type, _proto, _canon, sockaddr = socket.getaddrinfo(
            host, port, type=socket.SOCK_STREAM,
            flags=socket.AI_PASSIVE | socket.AI_NUMERICHOST)[0]
        sock = socket.socket(family, socket.SOCK_STREAM)
    except OSError as exc:
        _refuse(f"[Proxy Agent] REFUSING to start: {HOST_ENV_VAR}={host!r} is not an address "
                f"this machine can listen on ({exc}). Use a numeric IPv4 or IPv6 address, "
                f"or leave it unset for {DEFAULT_HOST}.")
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    if not _is_wildcard(host):
        taken = _answers_on_loopback(port)
        if taken:
            sock.close()
            _refuse_port_taken(port, f"something answers on {_hostport(taken, port)}")
        held = _held_on_loopback(port)
        if held:
            sock.close()
            _refuse_port_taken(port, f"{_hostport(held, port)} cannot be bound, though nothing "
                                     f"answered a connection there", answered=False)
    try:
        sock.bind(sockaddr)
    except OSError as exc:
        sock.close()
        if exc.errno == errno.EADDRINUSE:
            _refuse_port_taken(port, exc.strerror)
        _refuse(f"[Proxy Agent] REFUSING to start: cannot listen on {HOST_ENV_VAR}={host!r} "
                f"port {port} ({exc.strerror}). Is the address assigned to this machine?")
    sock.listen(2048)
    bound_host, bound_port = sock.getsockname()[:2]
    print(f"[Proxy Agent] HTTP API listening on {_hostport(bound_host, bound_port)}", flush=True)
    if not _is_loopback(bound_host):
        print(f"[Proxy Agent] WARNING: {bound_host} is not loopback, and this API has no "
              f"authentication: anything that can reach it can re-push pipelines and write "
              f"rules. Drop {HOST_ENV_VAR} to listen on {DEFAULT_HOST} only.", file=sys.stderr)
    return sock


if __name__ == "__main__":
    listen_sock = claim_listen_socket()
    # uvicorn is told the address the socket actually holds, not a second reading of the
    # setting. With `sockets=` it serves on that socket and ignores host/port (and prints no
    # "running on" line), so the line claim_listen_socket printed is the record of the address.
    _host, _port = listen_sock.getsockname()[:2]
    uvicorn.Server(uvicorn.Config(app, host=_host, port=_port)).run(sockets=[listen_sock])

# Developed in collaboration with Gemini 3.1 Pro.
