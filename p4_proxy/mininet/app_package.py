"""What this P4 fabric is running: NDTwin's own artefacts, or somebody's app package.

[Co-developed with claude code -- Adam]

Why this exists. Every knob a P4 application needs to bring a fabric up -- which topology,
which pipeline, which election id, which CPU port, what to run on each host -- is currently a
literal written down in `proxy_agent/main.py` and `mininet/p4_testbed_topo.py`, several of them
in more than one file. That is fine for exactly one application (`ndtwin_switch.p4`) and is the
reason a second one cannot be run at all. This module is the one place those values come from.

🔴 THE BASELINE IS THE CONTRACT. `baseline()` returns, as data, **the literal value each
replaced site has today** -- election id `(0, 1)`, CPU port `255`, the two `p4_src/build/`
artefact paths, prefix length 24, `grpc_base` 30050, no topology override, no host commands.
With no knob file on disk every caller gets that object, so "the fabric behaves exactly as it
did" is a property a test can assert value by value rather than a claim somebody makes in a
commit message. tests/test_app_package.py asserts every one of them; if a literal here drifts
from the code it stands for, that suite is where it shows.

What this module does NOT do, on purpose:

  * It does not apply anything. It parses, validates and refuses; the proxy and the topology
    script decide what to do with the result. That is what lets one reader serve a FastAPI
    process, a Mininet script running as root, and a unit test that has neither.
  * It does not write the knob. `ndt` does. A reader that also writes is a reader
    whose tests cannot tell a stale file from a fresh one.
  * It does not validate table entries against a p4info. `tools/p4_exercise/preflight.py` does,
    before the fabric is built. All this file counts is HOW MANY entries a package declares, so
    that `GET /p4/switch_state` can say "N recorded, none applied" instead of saying nothing.
"""
from __future__ import annotations

import hashlib
import json
import os
import re
import sys
from dataclasses import dataclass, field
from typing import Optional, Tuple

_HERE = os.path.dirname(os.path.abspath(__file__))
# [Co-developed with claude code -- Adam]
# Same reason proxy_agent/main.py inserts this directory before importing grpc_ports: these
# modules are loaded both as a package-relative import (the Mininet script, which lives here)
# and by the proxy, which is rooted a directory up. Importing rather than re-typing 30050 is
# the F-15 lesson -- the fabric picks the ports and everything else dials them, and a second
# copy of the number is how "the whole fabric is down" gets shipped as a one-line edit.
if _HERE not in sys.path:
    sys.path.insert(0, _HERE)

import grpc_ports  # noqa: E402
import topo_from_json  # noqa: E402

#: The knob. One line: the absolute path of a package directory. Same shape as the
#: `host_count_override` / `bmv2_binary_override` files beside it, and a file rather than an
#: environment variable for the same reason those are: the topology script is launched through
#: `tmux` under a fixed root environment where no operator-set variable arrives
#: (p4_testbed_topo.py's HOST_COUNT_OVERRIDE_PATH carries the long form of this argument).
KNOB_PATH = os.path.join(_HERE, "app_package_override")

#: The only format this reader understands. A package written for a later format is refused
#: rather than read with today's field meanings.
FORMAT = 1

#: The telemetry knob, beside the package knob and shaped like `host_count_override`: first
#: non-blank, non-`#` line wins, a missing file means `auto`.
#:
#: [Co-developed with claude code -- Adam]
#: One word, three readers -- this fabric (which ports get a `tc ...
#: action sample` filter), the proxy (whether it writes a clone session and registers an sFlow
#: agent) and `ndt status`. A file rather than an environment variable for the same reason the
#: three beside it are files: `ndtwin-lab topo-start` launches the topology through `tmux` under
#: a fixed root environment, so no operator-set variable reaches it.
#:
#: `ndt` is the only writer. This module only ever reads it.
TELEMETRY_KNOB_PATH = os.path.join(_HERE, "telemetry_override")

#: What the word may be. `auto` is the default and is resolved PER SWITCH; the other three are
#: what `telemetry_source()` can answer.
TELEMETRY_AUTO = "auto"
TELEMETRY_NONE = "none"
TELEMETRY_COOPERATIVE = "cooperative"
TELEMETRY_LINK = "link"
TELEMETRY_SOURCES = (TELEMETRY_AUTO, TELEMETRY_NONE, TELEMETRY_COOPERATIVE, TELEMETRY_LINK)
#: The three a resolved answer can be. `auto` is a rule, not a source.
TELEMETRY_RESOLVED = (TELEMETRY_NONE, TELEMETRY_COOPERATIVE, TELEMETRY_LINK)

#: A link the exercise did not ask to shape. tools/p4_exercise/common.py's DEFAULT_LINK_BPS,
#: which is what convert.py writes for a tutorials link with no bandwidth element -- kept as a
#: literal here rather than imported because this module must stay importable by a Mininet
#: script running as root with only the standard library, and `tools/p4_exercise/` is not on
#: its path. test_app_package.py reads that file and asserts the two numbers are the same, so
#: the duplication is checked rather than assumed.
DEFAULT_LINK_BPS = 1000000000

MODE_NDTWIN = "ndtwin"
MODE_EXTERNAL = "external"
MODES = (MODE_NDTWIN, MODE_EXTERNAL)

# --- the literals. [Co-developed with claude code -- Adam] -------------------------------
#
# Each of these is the value that stands at the site this module replaces, and the comment
# names that site. They are constants rather than inline defaults so that the baseline test
# can import and compare them, and so a future edit to one of them is a one-line diff that
# the mutation gate immediately reddens.

#: p4_client.py's arbitration bid and the `election_id.low = 1` on every unary request.
BASELINE_ELECTION_ID: Tuple[int, int] = (0, 1)

#: p4_testbed_topo.py's `--cpu-port 255` and p4_client.CPU_PORT.
BASELINE_CPU_PORT = 255

#: p4_testbed_topo.py's `self.addHost(name, ip=f"{ip}/24", ...)`.
BASELINE_PREFIX_LEN = 24

#: main.build_p4_client's two artefact paths, relative to the p4_proxy root, and
#: MultiSwitchTopo's `json_path`. NDTwin's own compiled pipeline.
BASELINE_PIPELINE: Tuple[str, str] = (
    "p4_src/build/ndtwin_switch.p4info.txt",
    "p4_src/build/ndtwin_switch.json",
)

#: grpc_ports.GRPC_PORT_BASE, imported rather than re-typed. See the sys.path note above.
BASELINE_GRPC_BASE = grpc_ports.GRPC_PORT_BASE

#: How a switch's gRPC address and P4Runtime device id are derived from its dpid. The only
#: scheme phase 1 accepts; tutorials controllers that hardcode `127.0.0.1:5005N` / `dev N-1`
#: are rewritten on the CONTROLLER side by tools/p4_exercise/run_external_controller.py, so
#: the fabric's own numbering never has to move.
BASELINE_DEVICE_ID = "dpid"

#: What a package gets when it names no election id. Deliberately NOT (0, 1): a package is by
#: definition a fabric somebody else's controller may also attach to, and an impostor bidding
#: the baseline (0, 1) against a proxy holding (0, 65535) is refused with PERMISSION_DENIED
#: instead of being accepted and wiping every table -- the 2026-08-13 measurement written up
#: in p4_client.py's mastership note. The baseline fabric keeps (0, 1) because changing it
#: would change behaviour nobody asked to change.
PACKAGE_DEFAULT_ELECTION_ID: Tuple[int, int] = (0, 65535)


#: `roles`. Additive -- `format` stays 1 -- and absent from every
#: package written before it, which then loads exactly as it did (tests/test_app_package.py
#: compares the loaded object against a capture taken at 6291db35).
#:
#: [Co-developed with claude code -- Adam]
#: 🔴 THIS FILE CHECKS THE SHAPE AND NOTHING ELSE. Whether the names exist in a switch's p4info,
#: whether the match is a 32-bit LPM and the MAC 48 bits, whether the port fits the topology --
#: all of that needs protobuf, which this module must not import (a Mininet script running as
#: root imports it with the standard library only). It is `proxy_agent/route_binding.resolve`,
#: called by pre-flight before the fabric exists and by the proxy when it builds each client.
#: The three tuples below are that module's ROLE_KEYS / PARAM_KEYS / OWNERS, spelled again
#: because of that import boundary; tests/test_route_binding.py asserts the two copies agree.
ROLE_NAMES = ("ipv4_route",)
ROLE_KEYS = ("owner", "table", "match_field", "action", "params")
ROLE_PARAM_KEYS = ("dst_mac", "port")
#: The second shape, a route through one next-hop table: `params` is exactly ROLE_NEXT_PARAM_KEYS
#: and a `next` object carries exactly ROLE_NEXT_KEYS (route_binding's NEXT_PARAM_KEYS /
#: NEXT_KEYS, held equal by tests/test_route_next_table.py). [Co-developed with claude code -- Adam]
ROLE_NEXT_KEYS = ("table", "match_field", "port")
ROLE_NEXT_PARAM_KEYS = ("next_id",)
ROLE_OWNERS = ("ndtwin", "package")
#: The owner of a roles.ipv4_route that names none: the author keeps the table and NDTwin only
#: reads it. Spelled again in route_binding as DEFAULT_OWNER; the same test holds the two equal.
#: [Co-developed with claude code -- Adam]
ROLE_DEFAULT_OWNER = "package"


class AppPackageError(ValueError):
    """
    A package cannot be used as declared.

    ValueError so a caller that already funnels malformed-input failures (the topology script's
    pre-flight does) keeps catching it, and a distinct class so the proxy can say which of the
    two readers refused. Every message names the field it is about: "the package is invalid" is
    not something an operator can act on.
    """


@dataclass(frozen=True)
class HostSpec:
    """One host, as the package declares it."""

    name: str
    ip: str
    prefix_len: int
    mac: Optional[str]
    #: Run on this host once Mininet is up, in order. Replaces the fabric's all-pairs static
    #: ARP under a package; empty means "this package wants nothing run here", which is not
    #: the same statement as baseline's "there is no package".
    commands: Tuple[str, ...] = ()


@dataclass(frozen=True)
class SwitchSpec:
    """One switch, as the package declares it."""

    dpid: int
    name: str
    #: This switch's own pipeline as (p4info, bmv2_json), **absolute paths inside the package
    #: directory**, or None for "run NDTwin's own artefacts" (`Package.pipeline`).
    #:
    #: [Co-developed with claude code -- Adam]
    #: Absolute rather than package-relative, and resolved at load time, for the same reason
    #: `entries` is: the two readers of this object -- a proxy started from `p4_proxy/` and a
    #: Mininet script started from anywhere -- do not share a working directory, so a relative
    #: path stored here would name two different files depending on who asked.
    #: A package that carries its own program makes this something other than None; a package
    #: whose switches all say `null` loads unchanged.
    pipeline: Optional[Tuple[str, str]]
    #: Absolute path of this switch's runtime entries file, or None.
    entries: Optional[str]
    #: How many table entries that file declares. Phase 1 applies **none** of them; this count
    #: is what `GET /p4/switch_state` discloses so that "no rules were installed" arrives as a
    #: number rather than as silence.
    entries_recorded: int = 0


@dataclass(frozen=True)
class RouteRole:
    """`roles.ipv4_route`, shape-checked. Which table a destination route goes into, and whose.

    [Co-developed with claude code -- Adam]
    Names only -- nothing here has been checked against a p4info (see ROLE_NAMES above). The
    proxy resolves this per switch into a `proxy_agent.route_binding.RouteBinding`.
    """

    owner: str
    table: str
    match_field: str
    action: str
    dst_mac: Optional[str]
    port: Optional[str]
    #: [Co-developed with claude code -- Adam] A route through a next-hop table: the route
    #: action's next-id parameter and the `next` block. None on a one-step role, whose
    #: `dst_mac` and `port` are then set; a two-step role has those None instead.
    next_id: Optional[str] = None
    next_table: Optional[str] = None
    next_match_field: Optional[str] = None
    next_port: Optional[str] = None

    def as_manifest(self):
        """The package.json spelling, which is what `route_binding.resolve` takes."""
        if self.next_table is not None:
            return {"owner": self.owner, "table": self.table, "match_field": self.match_field,
                    "action": self.action, "params": {"next_id": self.next_id},
                    "next": {"table": self.next_table, "match_field": self.next_match_field,
                             "port": self.next_port}}
        return {"owner": self.owner, "table": self.table, "match_field": self.match_field,
                "action": self.action, "params": {"dst_mac": self.dst_mac, "port": self.port}}


@dataclass(frozen=True)
class Roles:
    """Every role a package declares. This cut knows one."""

    ipv4_route: Optional[RouteRole] = None


@dataclass(frozen=True)
class Package:
    """Everything the fabric reads out of a package -- or, for `baseline()`, out of nowhere."""

    #: The package directory, or None when this is the baseline. The one field that answers
    #: "is anything non-default in play", and the one reported to operators.
    dir: Optional[str] = None
    name: str = "baseline"
    #: Absolute path of the topology model to build from, or None for "pick one by host count",
    #: which is what the fabric does today.
    topology: Optional[str] = None
    mode: str = MODE_NDTWIN
    election_id: Tuple[int, int] = BASELINE_ELECTION_ID
    grpc_base: int = BASELINE_GRPC_BASE
    device_id: str = BASELINE_DEVICE_ID
    cpu_port: int = BASELINE_CPU_PORT
    prefix_len: int = BASELINE_PREFIX_LEN
    #: The fabric-wide pipeline, relative to the p4_proxy root: NDTwin's own two artefacts, and
    #: in format 1 always those. What a package varies is the PER-SWITCH pipeline
    #: (`SwitchSpec.pipeline`); this is what a switch that names none falls back to.
    pipeline: Tuple[str, str] = BASELINE_PIPELINE
    hosts: Tuple[HostSpec, ...] = ()
    switches: Tuple[SwitchSpec, ...] = ()
    #: Recorded verbatim from the package. Read by `shaped_links()`, which is what turns the
    #: ones an exercise actually shaped into `TCLink` arguments.
    links: Tuple[dict, ...] = field(default_factory=tuple)
    #: What this package asks for as its telemetry source: one of TELEMETRY_SOURCES. `auto`
    #: -- the default, and what every package written before this field existed says by omission --
    #: is a RULE rather than an answer; `telemetry_source()` resolves it per switch.
    #:
    #: [Co-developed with claude code -- Adam]
    #: A declaration, not a decision: the knob outranks it, because the knob is
    #: what `ndt up p4 --telemetry <word>` writes and an operator who names a source on the
    #: command line has said something more recent than the package author did.
    telemetry_source: str = TELEMETRY_AUTO
    #: `roles`, or None when the package declares none -- which is every package written before
    #: `roles` existed, and the baseline. None, not an empty Roles: "declared no roles" is the
    #: state the byte-identity capture pins, and a default object here would be a new value in
    #: every loaded package. [Co-developed with claude code -- Adam]
    roles: Optional[Roles] = None

    # --- what callers actually ask ------------------------------------------------------

    @property
    def ipv4_route_role(self) -> Optional[RouteRole]:
        """`roles.ipv4_route`, or None. [Co-developed with claude code -- Adam]"""
        return None if self.roles is None else self.roles.ipv4_route

    @property
    def is_baseline(self) -> bool:
        return self.dir is None

    @property
    def arbitration(self) -> bool:
        """
        Whether this proxy should open a P4Runtime arbitration stream and claim mastership.

        False under `external`: the exercise brings its own controller, and two controllers
        bidding for one switch is not a degraded mode, it is the 2026-08-13 table wipe.
        """
        return self.mode != MODE_EXTERNAL

    @property
    def read_only(self) -> bool:
        """The other half of the same fact, named for the callers that ask it that way."""
        return self.mode == MODE_EXTERNAL

    def pipeline_for(self, dpid, base_dir):
        """(p4info_path, json_path) for one switch, absolute, under `base_dir` (p4_proxy root).

        The per-switch override is consulted first; a switch that declares none gets the
        fabric-wide pair, which in format 1 is always NDTwin's own two artefacts. A per-switch
        pair is already absolute (`_switches` resolved it against the package directory), so
        `base_dir` only ever resolves the fabric-wide one.
        """
        for spec in self.switches:
            if spec.dpid == int(dpid) and spec.pipeline:
                p4info, json_path = spec.pipeline
                return (_under(base_dir, p4info), _under(base_dir, json_path))
        p4info, json_path = self.pipeline
        return (_under(base_dir, p4info), _under(base_dir, json_path))

    def pipeline_is_ndtwin(self, dpid, base_dir) -> bool:
        """Is this switch running NDTwin's own compiled pipeline, or somebody else's?

        [Co-developed with claude code -- Adam]
        🔴 THE QUESTION EVERY DOWNSTREAM SKIP IS ASKED IN. NDTwin's pipeline is the only one
        that has a CPU port with `packet_in`/`packet_out` headers, a clone session the sFlow
        sampler reads, and the tables `install_initial_routes` writes. A tutorials program has
        none of those -- `ndtwin_switch.p4info` declares two `controller_packet_metadata`
        entries, `basic` and `source_routing` declare zero -- so on a foreign pipeline an LLDP
        packet-out is a packet nothing parses, a clone session is a session nothing clones to,
        and the link watchdog, which decides a link is down when no LLDP comes back, marks
        every seeded link down.

        🔴 WHAT THIS IS AND IS NOT. For a package that came through `load`, this is False for
        exactly the switches whose `pipeline` is non-null, and it CANNOT be anything else: a
        per-switch pipeline is required to be relative to the package directory and to resolve
        inside it (`_carried_by_the_package`), while NDTwin's own two artefacts live under the
        p4_proxy root, so the two can never be the same path. A package cannot opt in to
        NDTwin's pipeline by naming it; it opts in by saying `null`, which is what
        `--ndtwin-pipeline` writes.

        It is still a comparison of resolved paths rather than `spec.pipeline is not None`,
        for two reasons that are not cosmetic: it is defined for `baseline()` and for a Package
        built by hand, which have no `switches` at all; and it is the same expression
        `proxy_agent/main.py` computes independently (it does not import this name), so writing it
        two ways would be two answers to one question.
        """
        return self.pipeline_for(dpid, base_dir) == baseline().pipeline_for(dpid, base_dir)

    def host_commands(self):
        """
        {host name: [command, ...]} for a package, or **None** for the baseline.

        None rather than {} is load-bearing. The topology script reads this to decide whether
        to run its own all-pairs static ARP, and "this package asked for no commands" must not
        be able to look like "there is no package": the first means run nothing, the second
        means run the 128-host ARP fan-out the fabric has always run.
        """
        if self.is_baseline:
            return None
        return {h.name: list(h.commands) for h in self.hosts}

    def host_prefix_len(self, name):
        """This host's prefix length, falling back to the fabric-wide one."""
        for h in self.hosts:
            if h.name == name:
                return h.prefix_len
        return self.prefix_len

    def entries_recorded(self):
        """{dpid as string: count} -- what `GET /p4/switch_state` discloses per switch."""
        return {str(s.dpid): s.entries_recorded for s in self.switches}

    def switch_names(self):
        """{dpid: Mininet name}, for a fabric that cannot assume `s<dpid>`."""
        return {s.dpid: s.name for s in self.switches}


def baseline() -> Package:
    """
    The fabric as it stands today, expressed as a package.

    🔴 Every default on `Package` is the literal from the site it replaces, so this returns the
    current behaviour by construction. It is a function rather than a module-level singleton so
    that a caller cannot mutate the one copy everybody shares (the dataclass is frozen, but its
    tuples are not the only way to reach it).
    """
    return Package()


# --- the knob -------------------------------------------------------------------------------


def read_knob(path=None) -> Optional[str]:
    """
    The package directory this machine is configured for, or None for the baseline.

    First non-blank, non-`#` line wins -- the same directive-file shape as `host_count_override`
    and `bmv2_binary_override` next to it, so an operator who has seen one has seen all three.

    Two deliberate differences from those two, both in the refusing direction:

      * the line must be an ABSOLUTE path, and it must name a directory that exists. A relative
        path would resolve against whatever cwd the reader happened to have -- the proxy is
        started from `p4_proxy/` by stack.sh and the topology script from anywhere -- so the
        same file would mean two different packages;
      * a file that exists but carries no directive line is REFUSED, where `host_count_override`
        would fall back to its default. An empty knob is the state `ndt down` is supposed to
        leave behind by deleting the file, so an empty one means a writer stopped halfway, and
        answering "baseline" to that is the silent degradation this whole module exists to avoid.
    """
    path = path or KNOB_PATH
    if not os.path.exists(path):
        return None
    with open(path) as fh:
        for line in fh:
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            if not os.path.isabs(line):
                raise AppPackageError(
                    f"{path}: the app package knob must be an absolute path, got {line!r}; a "
                    f"relative one would resolve against the reader's working directory and the "
                    f"proxy and the topology script do not share one")
            if not os.path.isdir(line):
                raise AppPackageError(
                    f"{path}: app package directory {line!r} does not exist")
            return line
    raise AppPackageError(
        f"{path}: exists but names no package directory. Delete the file to run the baseline "
        f"fabric -- an empty knob is a half-finished write, not a default")


# --- telemetry: one word, three readers ------------------------------
#
# [Co-developed with claude code -- Adam]
#
# `cooperative` is today's path: NDTwin's pipeline clones a sampled packet to the CPU port and
# the proxy synthesises sFlow from it. `link` is the new one: a `tc ... action sample` filter on
# the switch-side veth and a root emitter that turns psample notifications into the same sFlow.
# `none` is neither, which is the control arm the three-group measurement needs. `auto` is the
# rule that picks between the first two per switch, and it is the only one of the four that is
# not an answer -- which is why `telemetry_source()` never returns it.
#
# 🔴 WHY THE RULE IS PER SWITCH. A fabric can be mixed: `exercises/firewall` runs its own
# program on s1 and NDTwin's on s2-s4. Cooperative telemetry needs the `packet_in` header and
# the clone session that only NDTwin's pipeline has, so on s1 it would produce nothing at all
# -- not an error, an empty twin. `auto` therefore asks `pipeline_is_ndtwin` per switch and
# sends the foreign ones down the link path, which needs nothing from the program.

#: The p4_proxy root, spelled exactly as `MultiSwitchTopo` spells it when it resolves a
#: pipeline. Un-normalised on purpose: `pipeline_is_ndtwin` compares two paths resolved against
#: the SAME base, so the spelling cancels -- and keeping one expression means it cannot stop
#: cancelling because two sites normalised differently.
PROXY_ROOT = os.path.join(_HERE, "..")


def read_telemetry_knob(path=None) -> Optional[str]:
    """The telemetry source this machine is configured for, or None for "the package decides".

    The `host_count_override` shape: first non-blank,
    non-`#` line wins; a file that is absent -- or present and carries no directive -- is None.

    🔴 A WORD OUTSIDE THE DOMAIN IS A REFUSAL, not a fallback to `auto`. `ndt` is the only
    writer and it validates before writing, so a bad word here means something else wrote the
    file; answering `auto` to it would bring the fabric up measuring something nobody asked
    for, and every number taken on it would look exactly as valid as a correct one.
    """
    path = path or TELEMETRY_KNOB_PATH
    if not os.path.exists(path):
        return None
    with open(path) as fh:
        for line in fh:
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            if line not in TELEMETRY_SOURCES:
                raise AppPackageError(
                    f"{path}: telemetry source must be one of {list(TELEMETRY_SOURCES)}, got "
                    f"{line!r}")
            return line
    return None


def telemetry_source(package, dpid, knob_path=None, base_dir=None, word=None) -> str:
    """Which telemetry source switch `dpid` runs under: "none", "cooperative" or "link".

    Three layers, most recent first:

      1. the knob, when it names something other than `auto` -- `ndt up p4 --telemetry <word>`;
      2. the package's own `telemetry.source`, when it names something other than `auto`;
      3. `auto`: this switch runs NDTwin's pipeline => `cooperative`, otherwise => `link`.

    [Co-developed with claude code -- Adam]
    `base_dir` exists because layer 3 has to ask `pipeline_is_ndtwin`, which resolves a pair of
    paths; it defaults to the p4_proxy root the fabric itself uses and no caller passes it
    except a test. The proxy computes the same three layers independently in
    `proxy_agent/main.py`, which deliberately does not import this name (the same arrangement as
    for `pipeline_is_ndtwin`), so that a disagreement between the two shows up instead of being
    hidden by a shared import.

    [Co-developed with claude code -- Adam]
    `word` stands in for the knob when it is given: the word a bring-up is ABOUT to write, for a
    caller (`fabric_identity`'s) that has to say what the fabric will resolve to before the file
    exists. It is read exactly as the knob's word would be, and it is refused when it is outside
    the domain. Without it nothing changes: the knob file is read as before.

    Never answers "auto": `auto` is the rule, and a caller that received it back would have to
    implement the rule a second time.
    """
    if word is not None:
        if word not in TELEMETRY_SOURCES:
            raise AppPackageError(
                f"telemetry source must be one of {list(TELEMETRY_SOURCES)}, got {word!r}")
        knob = word
    else:
        knob = read_telemetry_knob(knob_path)
    if knob is not None and knob != TELEMETRY_AUTO:
        return knob
    declared = getattr(package, "telemetry_source", TELEMETRY_AUTO)
    if declared != TELEMETRY_AUTO:
        return declared
    if base_dir is None:
        base_dir = PROXY_ROOT
    return (TELEMETRY_COOPERATIVE if package.pipeline_is_ndtwin(dpid, base_dir)
            else TELEMETRY_LINK)


# --- which links this package actually shaped --------------------------------------------


def _link_endpoint(entry, side, where):
    """One `links[]` endpoint as (name, port). The format is `["h1", 1]` / `["s1", 3]`."""
    value = entry.get(side)
    if (not isinstance(value, (list, tuple)) or len(value) != 2
            or not isinstance(value[0], str) or not isinstance(value[1], int)
            or isinstance(value[1], bool)):
        raise AppPackageError(
            f"{where}: links[].{side} must be [name, port], got {value!r}")
    return (value[0], int(value[1]))


def shaped_links(package):
    """[(a, b, bw_mbps, delay_ms)] for the links this package asked to shape -- and only those.

    `a` and `b` are `(name, port)` tuples in the manifest's own order and orientation (hosts
    first, the way convert.py writes them). `bw_mbps` is None when the link's bandwidth is the
    default one, `delay_ms` is None when it declared no delay; a link where both are None is
    not shaped and is not in this list at all.

    [Co-developed with claude code -- Adam]
    🔴 THE EMPTY LIST IS THE LOAD-BEARING ANSWER. `build_net` passes `link=TCLink` if and only
    if this is non-empty, so a package that shapes nothing -- and the baseline, which has no
    links at all -- builds the Mininet the fabric has always built, with the same constructor
    call. TCLink is not a free "same but configurable": it puts an htb qdisc and a netem on
    every interface it makes, which changes the timing of a fabric nobody asked to shape.

    🔴 A DECLARED ZERO DELAY IS NO DELAY, which is tutorials' own rule and convert.py's: its
    `parse_links` defaults a link with no third element to `'0ms'` and passes it to addLink
    either way, so ecn's `["s1-p3", "s2-p3", "0", 0.5]` asks for exactly the delay pod-topo's
    `["h1", "s1-p1"]` asks for -- none. Installing a netem for it would be a qdisc the exercise
    never asked for.
    """
    where = f"{package.name}: package.json"
    out = []
    for entry in package.links:
        if not isinstance(entry, dict):
            raise AppPackageError(f"{where}: links[] entries must be objects, got {entry!r}")
        bps = entry.get("bandwidth_bps", DEFAULT_LINK_BPS)
        if not isinstance(bps, (int, float)) or isinstance(bps, bool) or bps <= 0:
            raise AppPackageError(
                f"{where}: links[].bandwidth_bps must be a positive number, got {bps!r}")
        delay = entry.get("delay_ms")
        if delay is not None and (not isinstance(delay, (int, float))
                                  or isinstance(delay, bool) or delay < 0):
            raise AppPackageError(
                f"{where}: links[].delay_ms must be a non-negative number, got {delay!r}")
        bw_mbps = None if bps == DEFAULT_LINK_BPS else bps / 1e6
        delay_ms = float(delay) if delay else None
        if bw_mbps is None and delay_ms is None:
            continue
        out.append((_link_endpoint(entry, "a", where), _link_endpoint(entry, "b", where),
                    bw_mbps, delay_ms))
    return out


def shaping_index(package):
    """{frozenset({(name, port), (name, port)}): {"bw": mbps|None, "delay": ms|None}}.

    The same facts as `shaped_links`, keyed the way `MultiSwitchTopo.addLink` can ask: it knows
    each cable as two (node name, port) pairs and has no idea which of them the manifest listed
    first. Unordered, because `["h1", 1] / ["s1", 1]` and the reverse are one cable.
    """
    index = {}
    for a, b, bw_mbps, delay_ms in shaped_links(package):
        index[frozenset((a, b))] = {"bw": bw_mbps, "delay": delay_ms}
    return index


def link_shaping_kwargs(index, a, b):
    """The `bw=`/`delay=` Mininet wants for one cable, or `{}` when it is not shaped.

    🔴 `{}` MATTERS AS MUCH AS THE VALUES. An unshaped link inside a package that shapes one
    other link must reach `addLink` with the same arguments it reaches it with today, or a
    fabric built for one 0.5 Mbit/s bottleneck would quietly have every other cable rebuilt as
    a TCLink with a rate limit of its own.

    `delay` is Mininet's own spelling -- a string with a unit, which is what it hands to netem.
    """
    shaping = index.get(frozenset((a, b)))
    if not shaping:
        return {}
    kwargs = {}
    if shaping["bw"] is not None:
        kwargs["bw"] = shaping["bw"]
    if shaping["delay"] is not None:
        kwargs["delay"] = f"{shaping['delay']}ms"
    return kwargs


def format_shaped_link(entry) -> str:
    """One `shaped_links()` entry as `ndt status` prints it: `s1:3<->s2:3 0.5 Mbit/s`.

    Here rather than in `ndt` so the fabric that installs the shaping and the status line that
    claims it are reading one function. `ndt status` calls this; nothing in this file does.
    """
    (a_name, a_port), (b_name, b_port), bw_mbps, delay_ms = entry
    text = f"{a_name}:{a_port}<->{b_name}:{b_port}"
    if bw_mbps is not None:
        text += f" {bw_mbps:g} Mbit/s"
    if delay_ms is not None:
        text += f" {delay_ms:g}ms"
    return text


# --- loading ---------------------------------------------------------------------------------


def _under(base, path):
    """`path` resolved against `base`, unless it is already absolute."""
    return path if os.path.isabs(path) else os.path.join(base, path)


def _require(obj, key, kind, where):
    if key not in obj:
        raise AppPackageError(f"{where}: required field {key!r} is missing")
    value = obj[key]
    if not isinstance(value, kind):
        raise AppPackageError(
            f"{where}: {key!r} must be {getattr(kind, '__name__', kind)}, got "
            f"{type(value).__name__}")
    return value


def _existing_file(package_dir, value, where):
    path = _under(package_dir, str(value))
    if not os.path.isfile(path):
        raise AppPackageError(f"{where}: {value!r} does not exist (looked at {path})")
    return path


def _carried_by_the_package(package_dir, value, where):
    """`_existing_file`, and the file has to be one the package actually carries.

    [Co-developed with claude code -- Adam]
    🔴 A PIPELINE IS PART OF THE PACKAGE, not a pointer into somebody's home directory. The
    knob names a package directory and nothing else; `ndt up p4 --app <dir>` pre-flights that
    directory; and a package is meant to be copyable to another machine. A `pipeline` that
    resolved to `../../../tutorials/exercises/firewall/build/firewall.json` would pre-flight
    green here and load a *different* program -- or nothing at all -- on any machine where that
    tree is not in the same place, which is the "came up, forwards nothing, reports zero" shape
    this whole format exists to make impossible.

    Symlinks are followed on both sides before comparing, so a link planted inside the package
    is not a way around it. An absolute path is refused outright rather than allowed when it
    happens to point inside: the format's own rule for this field is "relative to package_dir",
    and a package that spells one of its own files absolutely is one
    that stops working when the directory is moved.
    """
    if os.path.isabs(str(value)):
        raise AppPackageError(
            f"{where}: {value!r} is an absolute path; a pipeline is carried by the package and "
            f"is named relative to the package directory, so that moving or copying the "
            f"package moves the program with it")
    path = _existing_file(package_dir, value, where)
    root = os.path.realpath(package_dir)
    real = os.path.realpath(path)
    if not (real == root or real.startswith(root + os.sep)):
        raise AppPackageError(
            f"{where}: {value!r} resolves to {real}, which is outside the package directory "
            f"{root}. A package that reaches outside itself for its own pipeline runs a "
            f"different program -- or none -- on any machine where that path is not there")
    return path


def _election_id(value, where, default):
    if value is None:
        return default
    if not isinstance(value, (list, tuple)) or len(value) != 2:
        raise AppPackageError(f"{where}: election_id must be [high, low], got {value!r}")
    try:
        high, low = int(value[0]), int(value[1])
    except (TypeError, ValueError):
        raise AppPackageError(f"{where}: election_id entries must be integers, got {value!r}")
    if high < 0 or low < 0 or (high == 0 and low == 0):
        # (0, 0) is not a bid, it is the absence of one: P4Runtime treats an unset election id
        # as "no mastership wanted", so a client carrying it would be refused every write with
        # a status that reads like a permissions problem.
        raise AppPackageError(
            f"{where}: election_id must be a non-zero, non-negative pair, got {value!r}")
    return (high, low)


def parse_hosts(raw, where):
    """The manifest's `hosts` -> tuple of HostSpec, refusing what the fabric cannot be built from.

    [Co-developed with claude code -- Adam] Public because tools/p4_exercise/convert.py asks it
    the same question about an exercise's hosts before it writes them.
    """
    if not isinstance(raw, dict):
        raise AppPackageError(f"{where}: 'hosts' must be an object, got {type(raw).__name__}")
    out = []
    for name in sorted(raw, key=_host_sort_key):
        spec = raw[name]
        hw = f"{where}: hosts.{name}"
        if not isinstance(spec, dict):
            raise AppPackageError(f"{hw} must be an object, got {type(spec).__name__}")
        ip = str(_require(spec, "ip", str, hw))
        # 🔴 The naming rule, refused rather than papered over. topo_from_json.hosts() derives a
        # host's name from the LAST OCTET of its address (`h{idx}`, topo_from_json.py:86) and
        # every downstream lookup -- the proxy's host table, the topology script's `net.get`,
        # the static ARP fan-out -- keys on that name. A package whose h3 is 10.0.1.7 builds a
        # fabric in which half the code means one host by "h3" and half means another, and
        # nothing anywhere reports it. pod-topo satisfies this (10.0.1.1 -> h1 .. 10.0.4.4 -> h4).
        if not (name.startswith("h") and name[1:].isdigit()):
            raise AppPackageError(
                f"{hw}: host names must be h<N>, got {name!r}; topo_from_json.hosts() derives "
                f"the name from the address and every lookup downstream keys on it")
        last_octet = str(ip).rsplit(".", 1)[-1]
        if not last_octet.isdigit() or int(last_octet) != int(name[1:]):
            raise AppPackageError(
                f"{hw}: name {name!r} does not match the last octet of ip {ip!r}; "
                f"topo_from_json.hosts() would call this host h{last_octet}, so the two halves "
                f"of the fabric would disagree about which host is which")
        prefix_len = spec.get("prefix_len", BASELINE_PREFIX_LEN)
        if not isinstance(prefix_len, int) or isinstance(prefix_len, bool) \
                or not 1 <= prefix_len <= 32:
            raise AppPackageError(f"{hw}: prefix_len must be an integer 1..32, got {prefix_len!r}")
        mac = spec.get("mac")
        if mac is not None and not isinstance(mac, str):
            raise AppPackageError(f"{hw}: mac must be a string like '08:00:00:00:01:11'")
        commands = spec.get("commands", [])
        if not isinstance(commands, list) or any(not isinstance(c, str) for c in commands):
            raise AppPackageError(f"{hw}: commands must be a list of strings")
        out.append(HostSpec(name=name, ip=ip, prefix_len=prefix_len, mac=mac,
                            commands=tuple(commands)))
    return tuple(out)


def _host_sort_key(name):
    return (int(name[1:]), name) if name[1:].isdigit() else (1 << 30, name)


#: The two halves of a per-switch pipeline, in the order `pipeline_for` returns them.
#: Both are required: bmv2 is launched with the json and the proxy pushes the p4info, and a
#: package carrying one of them would run one program while being addressed as another.
PIPELINE_KEYS = ("p4info", "bmv2_json")


def _switch_pipeline(raw, package_dir, sw):
    """One switch's `pipeline` field -> (p4info, bmv2_json) absolute, or None.

    [Co-developed with claude code -- Adam]
    `null` means "NDTwin's own artefacts", which is what every phase-1 package says and what
    `Package.pipeline` holds. Anything else must be an object naming both halves; every refusal
    below names the switch and the key, because "the package is invalid" is not something an
    operator can act on at 2 a.m.
    """
    if raw is None:
        return None
    if not isinstance(raw, dict):
        raise AppPackageError(
            f"{sw}: pipeline must be null or an object with {list(PIPELINE_KEYS)}, got "
            f"{type(raw).__name__}. A two-element list was the phase-1 spelling and is not "
            f"accepted: the two paths are not interchangeable and a swapped pair would launch "
            f"bmv2 on a p4info")
    unknown = sorted(set(raw) - set(PIPELINE_KEYS))
    if unknown:
        raise AppPackageError(
            f"{sw}: pipeline has unknown key(s) {unknown}; it carries exactly "
            f"{list(PIPELINE_KEYS)}. A misspelled key would leave the real one missing and the "
            f"switch running a program nobody named")
    out = []
    for key in PIPELINE_KEYS:
        if key not in raw:
            raise AppPackageError(
                f"{sw}: pipeline names no {key!r}. Both halves are required -- bmv2 is launched "
                f"with the bmv2_json and the proxy pushes the p4info, so half a pipeline is a "
                f"switch whose data plane and control plane describe different programs")
        value = raw[key]
        if not isinstance(value, str) or not value:
            raise AppPackageError(
                f"{sw}: pipeline.{key} must be a non-empty string, got {value!r}")
        out.append(_carried_by_the_package(package_dir, value, f"{sw}: pipeline.{key}"))
    return tuple(out)


def _switches(raw, package_dir, where):
    if not isinstance(raw, dict):
        raise AppPackageError(f"{where}: 'switches' must be an object, got {type(raw).__name__}")
    out = []
    for key in sorted(raw, key=lambda k: (int(k) if str(k).isdigit() else 1 << 30, str(k))):
        spec = raw[key]
        sw = f"{where}: switches.{key}"
        if not (str(key).isdigit() and int(key) > 0):
            raise AppPackageError(
                f"{sw}: switch keys are dpids and must be positive integers, got {key!r}")
        if not isinstance(spec, dict):
            raise AppPackageError(f"{sw} must be an object, got {type(spec).__name__}")
        dpid = int(key)
        name = spec.get("name", f"s{dpid}")
        if not isinstance(name, str) or not name:
            raise AppPackageError(f"{sw}: name must be a non-empty string")
        pipeline = _switch_pipeline(spec.get("pipeline"), package_dir, sw)
        entries_path, entries_recorded = None, 0
        if spec.get("entries") is not None:
            entries_path = _existing_file(package_dir, spec["entries"], f"{sw}: entries")
            entries_recorded = _count_entries(entries_path, f"{sw}: entries")
        out.append(SwitchSpec(dpid=dpid, name=name, pipeline=pipeline,
                              entries=entries_path, entries_recorded=entries_recorded))
    seen = {}
    for spec in out:
        if spec.name in seen:
            raise AppPackageError(
                f"{where}: switches {seen[spec.name]} and {spec.dpid} are both named "
                f"{spec.name!r}; the fabric addresses switches by name")
        seen[spec.name] = spec.dpid
    return tuple(out)


def hosts_agree_with_the_model(hosts, model_hosts, topology, where):
    """The manifest's hosts and the topology model's must be the same hosts.

    [Co-developed with claude code -- Adam]
    🔴 These are two independent descriptions of one network, and this repo's most expensive
    class of defect is exactly that: the 2026-08-21 round computed routes for 128 hosts on a
    4-host fabric with every topology view reading correct, and topo_from_json exists because
    the model and the fabric were two lists nobody compared. A package carries both -- the
    manifest says which commands h1 runs and which address it has, the model says where h1
    plugs in and what MAC it gets -- so they can disagree, and if they do the fabric builds one
    host while the proxy's commands configure another. Nothing downstream notices: the host
    comes up, the commands run, and the pings go nowhere.

    tools/p4_exercise/preflight.py checks this too, and that is not a reason to skip it here: a
    package reaching the proxy has not necessarily been through pre-flight (the knob is a file
    an operator can edit), and "somebody else validated it" is not a property this process can
    observe. Names, addresses and -- when the manifest declares one -- MACs.

    A manifest with NO hosts is not checked: declaring none is legitimate (the fabric is then
    built entirely from the model and no host commands run), and it is a different statement
    from declaring the wrong ones.
    """
    if not hosts:
        return
    declared = {h.name: h for h in hosts}
    from_model = {name: (ip, mac) for name, ip, mac in model_hosts}

    missing = sorted(set(from_model) - set(declared), key=_host_sort_key)
    extra = sorted(set(declared) - set(from_model), key=_host_sort_key)
    if missing or extra:
        raise AppPackageError(
            f"{where}: 'hosts' and the topology model {os.path.basename(topology)} describe "
            f"different fabrics -- only in the model: {missing[:5]}; only in package.json: "
            f"{extra[:5]}. The fabric is built from the model and the host commands are keyed "
            f"by these names, so a host in one and not the other is configured by nobody")

    for name in sorted(declared, key=_host_sort_key):
        spec = declared[name]
        model_ip, model_mac = from_model[name]
        if str(model_ip) != spec.ip:
            raise AppPackageError(
                f"{where}: hosts.{name} has ip {spec.ip!r} but the topology model gives it "
                f"{model_ip!r}. The fabric addresses it from the model and this package's "
                f"commands assume the other address")
        if spec.mac is None:
            continue
        model_mac_str = topo_from_json.mac_str(model_mac, name)
        if model_mac_str.lower() != spec.mac.lower():
            raise AppPackageError(
                f"{where}: hosts.{name} has mac {spec.mac!r} but the topology model gives it "
                f"{model_mac_str!r}. Static ARP entries written from one and resolved against "
                f"the other are a fabric that drops every frame for this host")


# The private spellings stay: `load` calls them by these names, and
# tests/shell/mutate_app_package.sh anchors on that call (M26).
_hosts = parse_hosts
_hosts_agree_with_the_model = hosts_agree_with_the_model


def parse_roles(raw, where) -> Optional[Roles]:
    """`roles` -> Roles, or None when the manifest declares none. Shape only; names every field.

    [Co-developed with claude code -- Adam]
    This cut knows ONE role, `ipv4_route`, with exactly the keys
    `owner`, `table`, `match_field`, `action`, `params` -- `owner` may be left out (see below) --
    and `params` exactly `dst_mac`, `port`.
    Anything else -- another role name, a missing key, an extra key -- is refused naming it,
    because a misspelled key would leave the real one missing and the fabric running a binding
    nobody declared. `owner` is `ndtwin` or `package` and nothing else.

    tools/p4_exercise/preflight.py calls this same function, so pre-flight refuses exactly the
    shapes the loader refuses, with the same sentence.

    [Co-developed with claude code -- Adam] `owner` may be left out, and is then
    ROLE_DEFAULT_OWNER (`package`). Every package written before that names its owner, so what
    those load as does not change; `format` stays 1.
    """
    if raw is None:
        return None
    if not isinstance(raw, dict):
        raise AppPackageError(f"{where}: 'roles' must be an object, got {type(raw).__name__}")
    unknown = sorted(set(raw) - set(ROLE_NAMES))
    if unknown:
        raise AppPackageError(
            f"{where}: roles names {unknown}, and this format knows only {list(ROLE_NAMES)}. "
            f"A role this reader does not understand would be silently ignored, and the fabric "
            f"would run without the binding its author declared")
    route = raw.get("ipv4_route")
    if route is None:
        return Roles(ipv4_route=None)
    rw = f"{where}: roles.ipv4_route"
    if not isinstance(route, dict):
        raise AppPackageError(f"{rw} must be an object, got {type(route).__name__}")
    route = dict(route, owner=route.get("owner", ROLE_DEFAULT_OWNER))
    if "next" in route:
        return Roles(ipv4_route=_route_via_next(route, rw))
    missing = [k for k in ROLE_KEYS if k not in route]
    extra = sorted(set(route) - set(ROLE_KEYS))
    if missing or extra:
        raise AppPackageError(
            f"{rw} must carry exactly {list(ROLE_KEYS)}; missing {missing}, unknown {extra}. "
            f"Every name is written out -- nothing here is guessed from the p4info")
    params = route["params"]
    if not isinstance(params, dict):
        raise AppPackageError(f"{rw}.params must be an object, got {type(params).__name__}")
    missing = [k for k in ROLE_PARAM_KEYS if k not in params]
    extra = sorted(set(params) - set(ROLE_PARAM_KEYS))
    if missing or extra:
        raise AppPackageError(
            f"{rw}.params must carry exactly {list(ROLE_PARAM_KEYS)}; missing {missing}, "
            f"unknown {extra}")
    values = {k: route[k] for k in ("owner", "table", "match_field", "action")}
    values.update({"dst_mac": params["dst_mac"], "port": params["port"]})
    for key, value in values.items():
        if not isinstance(value, str) or not value:
            spelled = key if key in ROLE_KEYS else f"params.{key}"
            raise AppPackageError(f"{rw}.{spelled} must be a non-empty string, got {value!r}")
    if values["owner"] not in ROLE_OWNERS:
        raise AppPackageError(
            f"{rw}.owner must be one of {list(ROLE_OWNERS)}, got {values['owner']!r}")
    return Roles(ipv4_route=RouteRole(**values))


def _route_via_next(route, rw):
    """`roles.ipv4_route` with a `next` block -> RouteRole. Shape only, as parse_roles.

    [Co-developed with claude code -- Adam]
    The second shape: a route table whose action sets a next id, followed through ONE next-hop
    table to the port. `params` is exactly `next_id`, `next` exactly `table`, `match_field`,
    `port`, and the owner is `package`: NDTwin reads both tables to compute flow paths and
    writes neither. Any other key inside `next` (a `next` of its own, `params`, `pinned`, ...)
    is refused by name as reserved.
    """
    keys = ROLE_KEYS + ("next",)
    missing = [k for k in keys if k not in route]
    extra = sorted(set(route) - set(keys))
    if missing or extra:
        raise AppPackageError(
            f"{rw} must carry exactly {list(keys)}; missing {missing}, unknown {extra}. "
            f"Every name is written out -- nothing here is guessed from the p4info")
    params, nxt = route["params"], route["next"]
    if not isinstance(params, dict):
        raise AppPackageError(f"{rw}.params must be an object, got {type(params).__name__}")
    missing = [k for k in ROLE_NEXT_PARAM_KEYS if k not in params]
    extra = sorted(set(params) - set(ROLE_NEXT_PARAM_KEYS))
    if missing or extra:
        raise AppPackageError(
            f"{rw}.params must carry exactly {list(ROLE_NEXT_PARAM_KEYS)} beside a `next` block; "
            f"missing {missing}, unknown {extra}")
    if not isinstance(nxt, dict):
        raise AppPackageError(f"{rw}.next must be an object, got {type(nxt).__name__}")
    reserved = sorted(set(nxt) - set(ROLE_NEXT_KEYS))
    if reserved:
        # A `next` inside `next`, `params`, `pinned` or anything else: kept for a later format.
        raise AppPackageError(
            "; ".join(f"{rw}.next.{k}: reserved" for k in reserved)
            + f"; this format follows one next-hop table, named by {list(ROLE_NEXT_KEYS)} alone")
    missing = [k for k in ROLE_NEXT_KEYS if k not in nxt]
    if missing:
        raise AppPackageError(
            f"{rw}.next must carry exactly {list(ROLE_NEXT_KEYS)}; missing {missing}")
    values = {k: route[k] for k in ("owner", "table", "match_field", "action")}
    values["next_id"] = params["next_id"]
    values.update({f"next_{k}": nxt[k] for k in ("table", "match_field", "port")})
    for key, value in values.items():
        if not isinstance(value, str) or not value:
            spelled = (key if key in ROLE_KEYS else "params.next_id" if key == "next_id"
                       else f"next.{key[len('next_'):]}")
            raise AppPackageError(f"{rw}.{spelled} must be a non-empty string, got {value!r}")
    owner = values["owner"]
    if owner not in ROLE_OWNERS:
        raise AppPackageError(f"{rw}.owner must be one of {list(ROLE_OWNERS)}, got {owner!r}")
    if owner != ROLE_DEFAULT_OWNER:
        raise AppPackageError(
            f"{rw}.owner: a route through a next-hop table is read-only in this format: NDTwin "
            f"computes flow paths from it and writes none of it, so its owner is "
            f"{ROLE_DEFAULT_OWNER!r}, not {owner!r}")
    return RouteRole(dst_mac=None, port=None, **values)


def _count_entries(path, where):
    """
    How many table entries this runtime file declares. Not what they are -- that is preflight.

    Counted rather than trusted from a field, and a file that cannot be parsed is refused here:
    reporting "0 entries recorded" for a file we could not read is the same sentence a package
    with genuinely no entries produces, and those two must not be confusable.
    """
    try:
        with open(path) as fh:
            doc = json.load(fh)
    except (OSError, ValueError) as exc:
        raise AppPackageError(f"{where}: {path} is not readable JSON: {exc}") from exc
    entries = doc.get("table_entries")
    if entries is None:
        return 0
    if not isinstance(entries, list):
        raise AppPackageError(f"{where}: {path} has a 'table_entries' that is not a list")
    return len(entries)


def load(package_dir) -> Package:
    """
    Read and validate one package directory. Raises AppPackageError naming the bad field.

    Everything refused here is refused BEFORE a switch is started, which is the whole point:
    the failure mode this replaces is a fabric that comes up, forwards nothing, and reports
    zero rather than an error.
    """
    if not isinstance(package_dir, str) or not package_dir:
        raise AppPackageError(f"package_dir must be a path, got {package_dir!r}")
    package_dir = os.path.abspath(package_dir)
    if not os.path.isdir(package_dir):
        raise AppPackageError(f"app package directory {package_dir!r} does not exist")
    manifest_path = os.path.join(package_dir, "package.json")
    where = os.path.join(os.path.basename(package_dir), "package.json")
    try:
        with open(manifest_path) as fh:
            doc = json.load(fh)
    except OSError as exc:
        raise AppPackageError(f"{manifest_path} cannot be read: {exc}") from exc
    except ValueError as exc:
        raise AppPackageError(f"{manifest_path} is not valid JSON: {exc}") from exc
    if not isinstance(doc, dict):
        raise AppPackageError(f"{where}: the manifest must be an object")

    fmt = doc.get("format")
    if fmt != FORMAT:
        raise AppPackageError(
            f"{where}: 'format' must be {FORMAT}, got {fmt!r}. A package written for another "
            f"format would be read with this one's field meanings")

    name = doc.get("name") or os.path.basename(package_dir)
    if not isinstance(name, str):
        raise AppPackageError(f"{where}: 'name' must be a string")

    topology = _existing_file(package_dir, _require(doc, "topology", str, where),
                              f"{where}: topology")
    # Parsed here, not merely existence-checked: an unreadable model is a fabric that cannot be
    # built, and finding that out at `addLink` time means Mininet has already been torn down.
    try:
        model = topo_from_json.load(topology)
        topo_from_json.switches(model)
        model_hosts = topo_from_json.hosts(model)
        # [Co-developed with claude code -- Adam] The cabling is read here too, for the same
        # reason: a switch port two links claim is only found when the builder reads the
        # cables, and by then the running fabric has been torn down. Both reads raise.
        topo_from_json.switch_links(model)
        topo_from_json.host_links(model)
    except (OSError, ValueError, KeyError, TypeError, AttributeError) as exc:
        raise AppPackageError(
            f"{where}: topology {topology} is not a usable NDTwin topology model: "
            f"{type(exc).__name__}: {exc}") from exc

    hosts = _hosts(doc.get("hosts", {}), where)
    _hosts_agree_with_the_model(hosts, model_hosts, topology, where)
    switches = _switches(doc.get("switches", {}), package_dir, where)

    cp = doc.get("control_plane") or {}
    if not isinstance(cp, dict):
        raise AppPackageError(f"{where}: 'control_plane' must be an object")
    mode = cp.get("mode", MODE_NDTWIN)
    if mode not in MODES:
        raise AppPackageError(
            f"{where}: control_plane.mode must be one of {list(MODES)}, got {mode!r}")
    election_id = _election_id(cp.get("election_id"), f"{where}: control_plane",
                              PACKAGE_DEFAULT_ELECTION_ID)
    grpc_base = cp.get("grpc_base", BASELINE_GRPC_BASE)
    if grpc_base != BASELINE_GRPC_BASE:
        raise AppPackageError(
            f"{where}: control_plane.grpc_base must be {BASELINE_GRPC_BASE} in format {FORMAT}, "
            f"got {grpc_base!r}. The fabric's port block is pre-flighted against the kernel's "
            f"ephemeral range at that base (grpc_ports.py, F-15); a controller that wants "
            f"different ports is rewritten on the controller side")
    device_id = cp.get("device_id", BASELINE_DEVICE_ID)
    if device_id != BASELINE_DEVICE_ID:
        raise AppPackageError(
            f"{where}: control_plane.device_id must be {BASELINE_DEVICE_ID!r} in format "
            f"{FORMAT}, got {device_id!r}")

    bmv2 = doc.get("bmv2") or {}
    if not isinstance(bmv2, dict):
        raise AppPackageError(f"{where}: 'bmv2' must be an object")
    cpu_port = bmv2.get("cpu_port", BASELINE_CPU_PORT)
    if not isinstance(cpu_port, int) or isinstance(cpu_port, bool) or not 0 <= cpu_port <= 511:
        raise AppPackageError(f"{where}: bmv2.cpu_port must be an integer 0..511, got {cpu_port!r}")

    links = doc.get("links", [])
    if not isinstance(links, list):
        raise AppPackageError(f"{where}: 'links' must be a list")

    # Optional, additive, `format` stays 1. A package that says nothing
    # here means `auto`, which is what every package written before this field existed means.
    telemetry = doc.get("telemetry") or {}
    if not isinstance(telemetry, dict):
        raise AppPackageError(f"{where}: 'telemetry' must be an object")
    telemetry_source = telemetry.get("source", TELEMETRY_AUTO)
    if telemetry_source not in TELEMETRY_SOURCES:
        # 🔴 REFUSED, not defaulted. A misspelt source that fell back to `auto` would bring the
        # fabric up measuring something other than what the package asked for, and every reading
        # taken on it would look valid -- which is the silent-degradation shape this whole
        # module exists to avoid. The message lists the domain so the fix is one edit.
        raise AppPackageError(
            f"{where}: telemetry.source must be one of {list(TELEMETRY_SOURCES)}, got "
            f"{telemetry_source!r}")

    # Optional, additive, `format` stays 1. Absent means None, and
    # a package without it loads into exactly the object it loaded into before the field existed.
    roles = parse_roles(doc.get("roles"), where)

    return Package(
        dir=package_dir,
        name=name,
        topology=topology,
        mode=mode,
        election_id=election_id,
        grpc_base=grpc_base,
        device_id=device_id,
        cpu_port=cpu_port,
        prefix_len=BASELINE_PREFIX_LEN,
        pipeline=BASELINE_PIPELINE,
        hosts=hosts,
        switches=switches,
        links=tuple(links),
        telemetry_source=telemetry_source,
        roles=roles,
    )


def current(knob_path=None) -> Package:
    """`load(read_knob())`, or `baseline()` when there is no knob. The whole decision."""
    directory = read_knob(knob_path)
    return baseline() if directory is None else load(directory)


# --- choosing the topology model -------------------------------------------------------------


def topology_path(package, host_num, setting_dir=None, env=None):
    """
    Which topology model this fabric builds from.

    A package states it; without one the host count picks it, which is the rule `ndt up` and
    the topology script already use (topo_from_json.model_path).

    🔴 A package and `NDTWIN_P4_TOPO_FILE` that disagree are refused rather than silently
    ranked. That pairing is the 2026-08-21 defect in a new costume -- an override naming one
    model while the rest of the run sized itself from another built a fabric the twin had no
    model for, and every topology view still read correct.
    """
    if package is not None and package.topology:
        env = os.environ if env is None else env
        override = env.get("NDTWIN_P4_TOPO_FILE")
        if override and os.path.abspath(override) != os.path.abspath(package.topology):
            raise AppPackageError(
                f"NDTWIN_P4_TOPO_FILE={override} disagrees with the app package's topology "
                f"{package.topology}. One of them would build the fabric while the other was "
                f"handed to the kernel; unset the variable or point it at the package's model")
        return package.topology
    return topo_from_json.model_path(host_num, setting_dir=setting_dir, env=env)


# [Co-developed with claude code -- Adam]


# --- what a running fabric was built from ----------------------------------------------------
#
# [Co-developed with claude code -- Adam]
#
# `ndt up p4` may keep a fabric that is already running only if it was built from the inputs the
# new run would build it from. The topology script, which is the only process that reads those
# inputs, records an identity next to the switch manifest; `ndt` computes the identity of what it
# is about to build and compares the two. One function computes both, because two would be free
# to stop agreeing and every `ndt up` would then rebuild (or none would).
#
# 🔴 CONTENT, NOT PATHS. A package edited in place has the same path as before and different
# bytes; a copy of a package has another path and the same bytes, and builds the same fabric.
# So the digest is over what the files say. It is also deliberately not over the whole package
# tree: a run writes logs and captures into an exercise directory, and that would rebuild the
# fabric every time. The one thing this does not see is a file a host command names inside its
# command string (a script in the package directory): the string is compared, the file is not.

#: Where the topology script writes the record. Beside the switch manifest, outside the checkout:
#: it describes a RUNNING fabric, and a copy left in a checkout would read as one that is up.
FABRIC_RECORD_PATH = "/tmp/ndtwin_p4_fabric.json"

#: The only record format this module compares. A record of another version is "unknown" to a
#: reader, never compared field by field.
FABRIC_IDENTITY_VERSION = 1


def _file_sha256(path):
    """sha256 of a file's bytes, or the word for why there are none."""
    digest = hashlib.sha256()
    try:
        with open(path, "rb") as fh:
            for chunk in iter(lambda: fh.read(1 << 20), b""):
                digest.update(chunk)
    except FileNotFoundError:
        return "missing"
    except OSError:
        return "unreadable"
    return digest.hexdigest()


def _natural_key(name):
    """Sort key that puts `s2` before `s10`."""
    return [int(part) if part.isdigit() else part for part in re.split(r"(\d+)", name)]


def fabric_identity(package, model_path, telemetry_sources, json_paths, extras=None,
                    base_dir=None, model=None):
    """What a fabric built from these inputs is: {"version", "compared", "recorded", "digest"}.

    `compared` is flat, one string per component, and is what the digest covers:

      model            sha256 of the topology model's bytes
      package          sha256 of package.json's bytes, or `baseline`
      pipeline/s<d>    that switch's bmv2 JSON and p4info, hashed together
      entries/s<d>     that switch's runtime entries file, or `none`
      links            the links the package shapes, as canonical JSON
      telemetry/s<d>   the telemetry source that switch resolves to
      hosts            how many hosts the model declares
      bmv2             the real path of the simple_switch_grpc binary (extras["bmv2"])

    `recorded` is what a reader may want to print but that must not make two builds differ:
    the address bmv2 listens on (extras["bmv2_host"]), which the topology reads from its own
    root environment and `ndt` cannot reproduce.

    `telemetry_sources` is {dpid: "none"|"cooperative"|"link"}: the RESOLVED source, not the
    knob's word, so `auto` and an absent knob are one answer when they resolve alike. `json_paths`
    is {dpid: bmv2 JSON path}; the p4info beside it is asked of the package the same way
    `pipeline_for` asks it. A file that is not there is hashed as `missing`, so two fabrics that
    lack the same file agree and a file that appears or disappears is a difference.
    """
    extras = extras or {}
    base_dir = PROXY_ROOT if base_dir is None else base_dir
    if model is None:
        model = topo_from_json.load(model_path)
    compared = {
        "model": _file_sha256(model_path),
        "package": ("baseline" if package.is_baseline
                    else _file_sha256(os.path.join(package.dir, "package.json"))),
        "links": json.dumps([[list(a), list(b), bw, delay]
                             for a, b, bw, delay in shaped_links(package)],
                            sort_keys=True, separators=(",", ":")),
        "hosts": str(len(topo_from_json.hosts(model))),
    }
    binary = extras.get("bmv2")
    compared["bmv2"] = (os.path.realpath(binary) if binary and os.path.isabs(binary)
                        else str(binary))
    entries = {spec.dpid: spec.entries for spec in package.switches}
    for dpid in sorted(json_paths):
        p4info = package.pipeline_for(dpid, base_dir)[0]
        compared[f"pipeline/s{dpid}"] = (_file_sha256(json_paths[dpid]) + "+"
                                         + _file_sha256(p4info))
        compared[f"entries/s{dpid}"] = (_file_sha256(entries[dpid]) if entries.get(dpid)
                                        else "none")
    for dpid in sorted(telemetry_sources):
        compared[f"telemetry/s{dpid}"] = telemetry_sources[dpid]
    canonical = json.dumps(compared, sort_keys=True, separators=(",", ":"))
    return {
        "version": FABRIC_IDENTITY_VERSION,
        "compared": compared,
        "recorded": {"bmv2_host": extras.get("bmv2_host")},
        "digest": hashlib.sha256(canonical.encode()).hexdigest(),
    }


#: What `ndt` calls the binary when the override file is absent or names none.
BMV2_STOCK_LABEL = "simple_switch_grpc (stock, PATH)"


def bmv2_override_directive(path):
    """The directive of a `bmv2_binary_override` file: its first line that is not blank or a comment.

    [Co-developed with claude code -- Adam]
    The one reader of that file. The topology script resolves the binary it launches through it
    (`resolve_bmv2_launcher`) and `ndt` reads the same file through it (`bmv2_binary_named`), so
    the two cannot stop agreeing about what the file says: a last line with no newline, CRLF line
    ends and blanks around the path are all the same directive. None when there is none; a missing
    file raises FileNotFoundError, which the caller words.
    """
    with open(path, encoding="utf-8") as fh:
        lines = fh.readlines()
    return next((ln.strip() for ln in lines
                 if ln.strip() and not ln.strip().startswith("#")), None)


def bmv2_binary_named(path):
    """What `ndt` shows and compares for the bmv2 binary: the directive, or BMV2_STOCK_LABEL.

    [Co-developed with claude code -- Adam]
    The label for an absent, unreadable or directive-less file is not a path, so it differs from
    every binary a fabric records and a fabric is rebuilt over it; the topology script then
    refuses the same file with its own message.
    """
    try:
        return bmv2_override_directive(path) or BMV2_STOCK_LABEL
    except (OSError, UnicodeError):
        return BMV2_STOCK_LABEL


def wanted_fabric_identity(app_dir, host_num, word, binary=None, setting_dir=None,
                           base_dir=None, binary_override=None):
    """The identity a bring-up of `app_dir` (None: the baseline) would record, before it runs.

    `ndt`'s side of the comparison. It resolves every input the way the topology script does --
    `topology_path` for the model (so the model that is hashed is the one the BUILDER reads, not
    whatever file `ndt` hands the kernel), `pipeline_for` for each switch's program,
    `telemetry_source` for each switch's source -- with `word` as the telemetry knob's word, the
    one this bring-up is about to write. The environment is empty on purpose: the topology
    script runs under the lab's fixed root environment, where `NDTWIN_P4_TOPO_FILE` is not set.

    The bmv2 binary is `binary` when given, else what the override file at `binary_override`
    names (`bmv2_binary_named`, the reader the topology script resolves its launcher through).
    """
    base_dir = PROXY_ROOT if base_dir is None else base_dir
    if binary is None and binary_override is not None:
        binary = bmv2_binary_named(binary_override)
    package = baseline() if not app_dir else load(app_dir)
    model_path = topology_path(package, host_num, setting_dir=setting_dir, env={})
    model = topo_from_json.load(model_path)
    dpids = [dpid for dpid, _name in topo_from_json.switches(model)]
    json_paths = {dpid: package.pipeline_for(dpid, base_dir)[1] for dpid in dpids}
    sources = {dpid: telemetry_source(package, dpid, base_dir=base_dir, word=word)
               for dpid in dpids}
    return fabric_identity(package, model_path, sources, json_paths,
                           extras={"bmv2": binary}, base_dir=base_dir, model=model)


def identity_differences(wanted, recorded):
    """The components on which two identities disagree, in a stable order. [] when none.

    A component only one side has is a difference. Both arguments are `fabric_identity`'s
    documents; only their `compared` parts are read.
    """
    a, b = wanted["compared"], recorded["compared"]
    return sorted((name for name in set(a) | set(b) if a.get(name) != b.get(name)),
                  key=_natural_key)
