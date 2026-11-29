"""Which table, match field, action and parameters a destination route is written with.

[Co-developed with claude code -- Adam]

Until this module every destination route this proxy wrote --
`insert/modify/delete_ipv4_route`, `install_initial_routes`, the delete's read-back -- spelled
five names as string literals: `MyIngress.ipv4_lpm`, `hdr.ipv4.dstAddr`, `MyIngress.ipv4_forward`,
`dstAddr`, `port`. Those are ndtwin_switch.p4's names. Seven of the thirteen tutorials exercises
declare the same five names for a table that means the same thing, so the
literals WROTE INTO THE AUTHOR'S TABLE on a foreign pipeline -- and where the author had already
declared the same /32, the INSERT failed and the MODIFY fallback overwrote it.
Names are not consent.

So a route is written through a `RouteBinding`, and there are exactly three answers to "which
binding does this switch have", decided when its client is built (`main.build_p4_client`, which
readopt uses too):

  * NDTwin's own pipeline      -> `BASELINE`, whose five names are the literals above. The only
                                  place they are spelled (the gate in tests/test_route_binding.py
                                  asserts it), so the baseline cannot drift from itself;
  * a foreign pipeline whose package declares `roles.ipv4_route`
                               -> `resolve(...)` of that declaration against THIS switch's p4info;
  * a foreign pipeline with no `roles`
                               -> None: unbound. Every route write is refused with 501
                                  `unsupported_on_p4`, reason `unbound`.

🔴 NAMES ARE NEVER GUESSED HERE. `resolve` checks what the package said against the p4info and
refuses anything that does not fit; it does not look for a table that "looks like" a route
table. The heuristic exists, and it lives in exactly one place -- tools/p4_exercise/preflight.py,
where it prints a SUGGESTION an author may paste. Its one other caller is `convert.py --auto-role`
(the `ndt up p4 --app <exercise dir>` path), which writes that block into package.json when
exactly one table qualifies -- owner `package` by default, so NDTwin only reads that table -- and
the written block then comes through `resolve` here like any other.
[Co-developed with claude code -- Adam]

🔴 ONE FUNCTION, TWO CALLERS. `resolve` is what pre-flight runs before the fabric
exists and what the proxy runs when it builds each client, so the two refuse the same packages
with the same sentence. A proxy-side failure refuses startup; it does NOT fall back to unbound,
because a package that asked for a binding and silently did not get one would run with every
route write answering 501 and nothing saying why.

Deliberately free of gRPC: pre-flight imports this module, and the only protobuf it touches is
the generated enum `p4info_pb2.MatchField.MatchType`, read by name rather than transcribed (the
numbering skips 1).
"""
from __future__ import annotations

from dataclasses import dataclass
from typing import Optional

#: Where a binding came from.
SOURCE_BASELINE = "baseline"
SOURCE_PACKAGE = "package"

#: Who owns the table a binding names. `ndtwin`: NDTwin writes it, exclusively
#: -- the package's own entries for it are refused at pre-flight.
#: `package`: the author owns it; NDTwin knows the binding (to read and render the table) and
#: writes nothing into it.
OWNER_NDTWIN = "ndtwin"
OWNER_PACKAGE = "package"
OWNERS = (OWNER_NDTWIN, OWNER_PACKAGE)
#: The owner of a role that names none (app_package.ROLE_DEFAULT_OWNER says the same).
#: [Co-developed with claude code -- Adam]
DEFAULT_OWNER = OWNER_PACKAGE

#: The keys of `roles.ipv4_route` and of its `params`, exactly. app_package validates the shape
#: with these same tuples; they are here because `resolve` is handed the same dict.
ROLE_KEYS = ("owner", "table", "match_field", "action", "params")
PARAM_KEYS = ("dst_mac", "port")
#: The second shape: a route through one next-hop table. `params` is exactly NEXT_PARAM_KEYS and
#: the role carries a `next` object of exactly NEXT_KEYS. app_package spells both tuples again,
#: for the reason it spells the two above. [Co-developed with claude code -- Adam]
NEXT_KEYS = ("table", "match_field", "port")
NEXT_PARAM_KEYS = ("next_id",)
#: How a next-hop table matches the next id the route action set.
NEXT_MATCH_TYPE = "EXACT"

#: What a destination route's match must be: one LPM field, 32 bits wide.
ROUTE_MATCH_TYPE = "LPM"
ROUTE_MATCH_BITWIDTH = 32
#: What the next-hop MAC parameter must be.
DST_MAC_BITWIDTH = 48

#: Why a route write was refused with 501. `unbound` and `owned_by_package` are the two
#: reasons for a missing or foreign-owned binding; `no_five_tuple_role` is the 5-tuple refusal
#: on a foreign switch (this cut has no 5-tuple role, so a foreign pipeline cannot take one
#: whatever its roles say).
REASON_UNBOUND = "unbound"
REASON_OWNED_BY_PACKAGE = "owned_by_package"
REASON_NO_FIVE_TUPLE_ROLE = "no_five_tuple_role"


@dataclass(frozen=True)
class RouteBinding:
    """The five names a destination route is written with, and whose table they name.

    `port_bitwidth` is the width the p4info gives the port parameter; the value goes on the
    wire in ceil(width/8) bytes. It is an eighth field, after the seven that name the route and
    its owner -- it is carried because a package binding's port may be any width the p4info
    declares, and re-deriving it on every write would put a p4info walk on the route path.
    BASELINE's 9 is ndtwin_switch.p4's `bit<9>`, i.e. the two bytes the literal code always
    wrote.
    """

    table: str
    match_field: str
    action: str
    dst_mac_param: str
    port_param: str
    owner: str
    source: str
    port_bitwidth: int = 9
    #: [Co-developed with claude code -- Adam] A route through a next-hop table (`_resolve_via_next`)
    #: also names that table and how to follow it; a one-step binding leaves all of these at their
    #: defaults. `next_actions` are the next table's actions that take `next_port_param` (the
    #: port a joined route row is listed with), `next_unfollowed` the ones that do not. Such a
    #: binding has no `dst_mac_param` or `port_param` (None): NDTwin writes no route through it,
    #: and `port_bitwidth` is the narrowest width the followed actions give their port.
    next_table: Optional[str] = None
    next_match_field: Optional[str] = None
    next_id_param: Optional[str] = None
    next_id_bitwidth: int = 0
    next_port_param: Optional[str] = None
    next_actions: frozenset = frozenset()
    next_unfollowed: frozenset = frozenset()

    @property
    def port_bytes(self) -> int:
        return (int(self.port_bitwidth) + 7) // 8

    @property
    def next_port_bitwidth(self) -> int:
        """The followed actions' port width, or 0 for a one-step binding."""
        return int(self.port_bitwidth) if self.next_table is not None else 0


#: 🔴 THE ONLY PLACE THESE FIVE NAMES ARE SPELLED FOR A ROUTE WRITE. They are ndtwin_switch.p4's
#: ipv4_lpm / ipv4_forward, and they are the literals every write path used before this module
#: existed -- so a client bound to BASELINE puts the same bytes on the wire it always did
#: (tests/test_p4_client_writes.py compares the serialised WriteRequests against a capture taken
#: at 6291db35). tests/test_route_binding.py asserts each value, and asserts that no other
#: production module spells the table or action name.
BASELINE = RouteBinding(
    table="MyIngress.ipv4_lpm",
    match_field="hdr.ipv4.dstAddr",
    action="MyIngress.ipv4_forward",
    dst_mac_param="dstAddr",
    port_param="port",
    owner=OWNER_NDTWIN,
    source=SOURCE_BASELINE,
    port_bitwidth=9,
)


class RouteBindingError(ValueError):
    """A package's `roles.ipv4_route` does not fit a switch's p4info. Refuses startup.

    ValueError, like AppPackageError, so a caller that already funnels malformed-package
    failures keeps catching it. The message names the switch and every field that does not fit:
    pre-flight prints it as a FAIL row and the proxy raises it, word for word.
    """


class RouteWriteUnsupported(NotImplementedError):
    """This switch has no binding NDTwin may write a route through. -> HTTP 501.

    [Co-developed with claude code -- Adam]
    NotImplementedError for the reason TableEntryUnsupported is one: it is not a malformed
    request and not a switch fault -- the request is well-formed OpenFlow that this data plane,
    as declared, does not implement -- and api_routes turns it into the 501 shape the six
    group/meter endpoints and the priority refusal already use (`outcome: unsupported_on_p4`).

    Raised BEFORE anything is built or sent, and after `_refuse_write`: an external control
    plane's 409-shaped refusal keeps precedence over this one.
    """

    def __init__(self, reason, device_id, what):
        self.reason = reason
        self.device_id = device_id
        self.what = what
        super().__init__(describe_refusal(reason, device_id, what))


def describe_refusal(reason, device_id, what):
    """The sentence a 501 carries, per reason. One place, so the log and the body agree."""
    if reason == REASON_UNBOUND:
        why = ("this switch runs the app package's own pipeline and the package declares no "
               "roles.ipv4_route, so NDTwin does not know which of its tables is a route "
               "table and writes none of them")
    elif reason == REASON_OWNED_BY_PACKAGE:
        why = ("the app package declares roles.ipv4_route with owner 'package': the author "
               "owns that table, and NDTwin reads it but does not write it")
    elif reason == REASON_NO_FIVE_TUPLE_ROLE:
        # [Co-developed with claude code -- Adam]
        why = ("this switch runs the app package's own pipeline, where NDTwin's flow-entry API "
               "writes at most destination routes (roles.ipv4_route), so a rule that matches on "
               "more than the destination address (source address, protocol or port) is not "
               "supported on it")
    else:
        why = f"no route binding ({reason})"
    return f"switch {device_id}: refusing {what} -- {why}"


# --- resolving a package's declaration against one p4info ---------------------------------------


def _match_type_name(field):
    """The p4info's own name for a match type. Read out of the generated enum, never transcribed:
    P4Runtime skips 1 (EXACT=2, LPM=3, TERNARY=4, ...), so a hand-written table is one off."""
    from p4.config.v1 import p4info_pb2  # local: keep this module importable without protobuf

    try:
        return p4info_pb2.MatchField.MatchType.Name(int(field.match_type))
    except ValueError:
        return f"match_type {field.match_type}"


def _by_name(items, name):
    for item in items:
        if name in (item.preamble.name, item.preamble.alias):
            return item
    return None


def bits_for_port(port):
    """How many bits a port number needs. 0 still needs one bit."""
    return max(1, int(port).bit_length())


def resolve(role, p4info, max_port=None, where="roles.ipv4_route"):
    """
    The RouteBinding `role` names on this p4info, or RouteBindingError listing every mismatch.

    [Co-developed with claude code -- Adam]
    `role` is `roles.ipv4_route` exactly as package.json spells it -- `{"owner", "table",
    "match_field", "action", "params": {"dst_mac", "port"}}` -- because pre-flight hands this
    the raw manifest and the proxy hands it `app_package.RouteRole.as_manifest()`. `max_port` is
    the largest port the package's topology gives this switch (None skips that one check, for a
    caller that has no model). `where` prefixes every message ("s1: roles.ipv4_route").

    Checked in this order, and ALL reported rather than the first:
      * the table exists;
      * `match_field` is a field of that table, its match type is LPM and it is 32 bits wide
        (a route is a destination prefix; anything else would be written as one and mean
        something else);
      * `action` is one of that table's action refs;
      * both params exist on the action, `dst_mac` is 48 bits, `port` is as wide as the p4info
        says AND wide enough for `max_port`;
      * the action takes no third parameter -- NDTwin would have nothing to put in it, and an
        omitted parameter is written as zero (TableEntryInvalid's argument).

    Names may be given as the p4info's full name or its alias -- tutorials' own helper accepts
    both -- and the binding always carries the FULL name, which is what read_table_entries
    reports back, so the renderer and the install-time record compare like with like.

    A role that carries a `next` block is the second shape, a route through one next-hop table,
    and is resolved by `_resolve_via_next`. [Co-developed with claude code -- Adam]
    """
    problems = []
    if not isinstance(role, dict):
        raise RouteBindingError(f"{where}: must be an object, got {type(role).__name__}")
    if "next" in role:
        return _resolve_via_next(role, p4info, max_port, where)
    # [Co-developed with claude code -- Adam] A role that names no owner is DEFAULT_OWNER's.
    role = dict(role, owner=role.get("owner", DEFAULT_OWNER))
    missing = [k for k in ROLE_KEYS if k not in role]
    if missing:
        raise RouteBindingError(f"{where}: missing {missing}")
    params = role.get("params")
    if not isinstance(params, dict) or [k for k in PARAM_KEYS if k not in params]:
        raise RouteBindingError(f"{where}.params: must name both {list(PARAM_KEYS)}")
    owner = role["owner"]
    if owner not in OWNERS:
        raise RouteBindingError(f"{where}.owner: must be one of {list(OWNERS)}, got {owner!r}")

    table = _by_name(p4info.tables, role["table"])
    if table is None:
        known = sorted(t.preamble.name for t in p4info.tables)
        raise RouteBindingError(
            f"{where}.table: {role['table']!r} is not a table of this pipeline "
            f"(it has: {known[:8]})")

    field = None
    for candidate in table.match_fields:
        if candidate.name == role["match_field"]:
            field = candidate
    if field is None:
        problems.append(
            f"{where}.match_field: {table.preamble.name} has no match field "
            f"{role['match_field']!r} (it matches on {[f.name for f in table.match_fields]})")
    else:
        kind = _match_type_name(field)
        if kind != ROUTE_MATCH_TYPE:
            problems.append(
                f"{where}.match_field: {table.preamble.name}.{field.name} is a {kind} match; a "
                f"destination route is an {ROUTE_MATCH_TYPE} match")
        if int(field.bitwidth) != ROUTE_MATCH_BITWIDTH:
            problems.append(
                f"{where}.match_field: {table.preamble.name}.{field.name} is {field.bitwidth} "
                f"bits; an IPv4 destination is {ROUTE_MATCH_BITWIDTH}")
        if len(table.match_fields) != 1:
            problems.append(
                f"{where}.table: {table.preamble.name} matches on "
                f"{[f.name for f in table.match_fields]}; a route table matches on the "
                f"destination alone, and NDTwin would leave the other key(s) unset")

    action = _by_name(p4info.actions, role["action"])
    dst_mac = port = None
    if action is None:
        problems.append(f"{where}.action: {role['action']!r} is not an action of this pipeline")
    else:
        refs = {ref.id for ref in table.action_refs}
        if action.preamble.id not in refs:
            problems.append(
                f"{where}.action: {action.preamble.name} is not one of "
                f"{table.preamble.name}'s actions")
        by_name = {p.name: p for p in action.params}
        dst_mac = by_name.get(params["dst_mac"])
        port = by_name.get(params["port"])
        if dst_mac is None:
            problems.append(
                f"{where}.params.dst_mac: {action.preamble.name} has no parameter "
                f"{params['dst_mac']!r} (it takes {sorted(by_name)})")
        elif int(dst_mac.bitwidth) != DST_MAC_BITWIDTH:
            problems.append(
                f"{where}.params.dst_mac: {action.preamble.name}.{dst_mac.name} is "
                f"{dst_mac.bitwidth} bits; a MAC address is {DST_MAC_BITWIDTH}")
        if port is None:
            problems.append(
                f"{where}.params.port: {action.preamble.name} has no parameter "
                f"{params['port']!r} (it takes {sorted(by_name)})")
        elif int(port.bitwidth) <= 0:
            problems.append(
                f"{where}.params.port: {action.preamble.name}.{port.name} has no width in "
                f"this p4info, so a port number cannot be encoded")
        elif max_port is not None and bits_for_port(max_port) > int(port.bitwidth):
            problems.append(
                f"{where}.params.port: {action.preamble.name}.{port.name} is "
                f"{port.bitwidth} bits and the topology gives this switch port {max_port}")
        if dst_mac is not None and port is not None and dst_mac.name == port.name:
            problems.append(f"{where}.params: dst_mac and port name the same parameter")
        extra = sorted(set(by_name) - {params["dst_mac"], params["port"]})
        if extra:
            problems.append(
                f"{where}.action: {action.preamble.name} also takes {extra}; NDTwin has "
                f"nothing to put there, and an omitted parameter is written as zero")

    if problems:
        raise RouteBindingError("; ".join(problems))
    return RouteBinding(table=table.preamble.name, match_field=field.name,
                        action=action.preamble.name, dst_mac_param=dst_mac.name,
                        port_param=port.name, owner=owner, source=SOURCE_PACKAGE,
                        port_bitwidth=int(port.bitwidth))


# --- the second shape: a route through one next-hop table ----------------------------------------
# [Co-developed with claude code -- Adam]
#
# ONOS fabric.p4 routes in two steps: routing_v4 matches the destination and its action only sets a
# next id; next.simple matches that id and its action sets the egress port. The role then names both:
#
#     "params": {"next_id": <the route action's parameter that carries the next id>},
#     "next": {"table": <the next-hop table>, "match_field": <its key>, "port": <the port parameter>}
#
# and the renderer lists each route row with the port its next row sets (ryu_flow_stats
# `_render_via_next`). It is read-only: owner `package` only, so every NDTwin route write is refused
# before anything is built, and nothing here has to say how a next id would be written.
#
# Refused here rather than shown wrong: an action-profile or selector next table (its rows read
# back with no action, so there is no port to follow), a next key that is not one EXACT field as
# wide as the next id, a route action with any parameter besides the next id, and a next table none
# of whose actions take the port parameter. A next action without the port parameter is allowed (`next_unfollowed`):
# a route that reaches one of its rows is left out of /stats/flow and counted.


def _is_default_only(ref):
    """Whether a table's action ref is @defaultonly: never the action of a match row."""
    from p4.config.v1 import p4info_pb2  # local: keep this module importable without protobuf

    return int(ref.scope) == p4info_pb2.ActionRef.DEFAULT_ONLY


def _resolve_via_next(chain, p4info, max_port, where):
    """`resolve` for a role with a `next` block: a RouteBinding naming both tables, or
    RouteBindingError listing every mismatch. See the block above. The route table is checked
    with the one-step shape's sentences."""
    chain = dict(chain, owner=chain.get("owner", DEFAULT_OWNER))
    absent = [k for k in ROLE_KEYS + ("next",) if k not in chain]
    if absent:
        raise RouteBindingError(f"{where}: missing {absent}")
    hop_params, hop = chain["params"], chain["next"]
    if not isinstance(hop_params, dict) or sorted(hop_params) != sorted(NEXT_PARAM_KEYS):
        raise RouteBindingError(f"{where}.params: a route through a next-hop table names exactly "
                                f"{list(NEXT_PARAM_KEYS)}")
    if not isinstance(hop, dict):
        raise RouteBindingError(f"{where}.next: must be an object, got {type(hop).__name__}")
    reserved = sorted(set(hop) - set(NEXT_KEYS))
    if reserved:
        raise RouteBindingError(
            "; ".join(f"{where}.next.{k}: reserved" for k in reserved)
            + f"; this format follows one next-hop table, named by {list(NEXT_KEYS)} alone")
    if sorted(hop) != sorted(NEXT_KEYS):
        raise RouteBindingError(f"{where}.next: must carry exactly {list(NEXT_KEYS)}")
    if chain["owner"] not in OWNERS:
        raise RouteBindingError(f"{where}.owner: must be one of {list(OWNERS)}, "
                                f"got {chain['owner']!r}")
    if chain["owner"] != OWNER_PACKAGE:
        raise RouteBindingError(
            f"{where}.owner: a route through a next-hop table is read-only in this format: NDTwin "
            f"computes flow paths from it and writes none of it, so its owner is "
            f"{OWNER_PACKAGE!r}, not {chain['owner']!r}")

    faults = []
    routes = _by_name(p4info.tables, chain["table"])
    if routes is None:
        raise RouteBindingError(
            f"{where}.table: {chain['table']!r} is not a table of this pipeline "
            f"(it has: {sorted(t.preamble.name for t in p4info.tables)[:8]})")
    if int(routes.implementation_id) != 0:
        faults.append(
            f"{where}.table: {routes.preamble.name} is implemented with an action profile or "
            f"selector; its rows read back with no action, so the next id they set cannot be read")
    dst = next((f for f in routes.match_fields if f.name == chain["match_field"]), None)
    if dst is None:
        faults.append(
            f"{where}.match_field: {routes.preamble.name} has no match field "
            f"{chain['match_field']!r} (it matches on {[f.name for f in routes.match_fields]})")
    else:
        if _match_type_name(dst) != ROUTE_MATCH_TYPE:
            faults.append(
                f"{where}.match_field: {routes.preamble.name}.{dst.name} is a "
                f"{_match_type_name(dst)} match; a destination route is an {ROUTE_MATCH_TYPE} "
                f"match")
        if int(dst.bitwidth) != ROUTE_MATCH_BITWIDTH:
            faults.append(
                f"{where}.match_field: {routes.preamble.name}.{dst.name} is {dst.bitwidth} bits; "
                f"an IPv4 destination is {ROUTE_MATCH_BITWIDTH}")
        if len(routes.match_fields) > 1:
            faults.append(
                f"{where}.table: {routes.preamble.name} matches on "
                f"{[f.name for f in routes.match_fields]}; a route table matches on the "
                f"destination alone")

    setter = _by_name(p4info.actions, chain["action"])
    nid = None
    if setter is None:
        faults.append(f"{where}.action: {chain['action']!r} is not an action of this pipeline")
    else:
        if setter.preamble.id not in {ref.id for ref in routes.action_refs}:
            faults.append(
                f"{where}.action: {setter.preamble.name} is not one of "
                f"{routes.preamble.name}'s actions")
        takes = {p.name: p for p in setter.params}
        nid = takes.get(hop_params["next_id"])
        if nid is None:
            faults.append(
                f"{where}.params.next_id: {setter.preamble.name} has no parameter "
                f"{hop_params['next_id']!r} (it takes {sorted(takes)})")
        elif int(nid.bitwidth) <= 0:
            faults.append(
                f"{where}.params.next_id: {setter.preamble.name}.{nid.name} has no width in "
                f"this p4info, so its value cannot be compared")
            nid = None
        besides = sorted(set(takes) - {hop_params["next_id"]})
        if besides:
            faults.append(
                f"{where}.action: {setter.preamble.name} also takes {besides}; a route through a "
                f"next-hop table sets the next id alone, and the twin could not tell what the "
                f"rest does")

    hops = _by_name(p4info.tables, hop["table"])
    key, followed, unfollowed, widths = None, set(), set(), []
    if hops is None:
        faults.append(f"{where}.next.table: {hop['table']!r} is not a table of this pipeline")
    elif int(hops.implementation_id) != 0:
        faults.append(
            f"{where}.next.table: {hops.preamble.name} is implemented with an action profile or "
            f"selector; this format follows a direct next-hop table (such a table's rows read "
            f"back with no action, so there is no port to follow)")
    else:
        key = next((f for f in hops.match_fields if f.name == hop["match_field"]), None)
        if key is None:
            faults.append(
                f"{where}.next.match_field: {hops.preamble.name} has no match field "
                f"{hop['match_field']!r} (it matches on {[f.name for f in hops.match_fields]})")
        else:
            if _match_type_name(key) != NEXT_MATCH_TYPE:
                faults.append(
                    f"{where}.next.match_field: {hops.preamble.name}.{key.name} is a "
                    f"{_match_type_name(key)} match; a next id is matched {NEXT_MATCH_TYPE}")
            if nid is not None and int(key.bitwidth) != int(nid.bitwidth):
                faults.append(
                    f"{where}.next.match_field: {hops.preamble.name}.{key.name} is "
                    f"{key.bitwidth} bits and {setter.preamble.name}.{nid.name} is "
                    f"{nid.bitwidth}; a route's next id and the next table's key must be the "
                    f"same width")
            if len(hops.match_fields) > 1:
                faults.append(
                    f"{where}.next.table: {hops.preamble.name} matches on "
                    f"{[f.name for f in hops.match_fields]}; a next-hop table matches on the "
                    f"next id alone")
        actions_by_id = {a.preamble.id: a for a in p4info.actions}
        for ref in hops.action_refs:
            candidate = actions_by_id.get(ref.id)
            if candidate is None or _is_default_only(ref):
                continue
            out = {p.name: p for p in candidate.params}.get(hop["port"])
            if out is None:
                unfollowed.add(candidate.preamble.name)
                continue
            followed.add(candidate.preamble.name)
            widths.append(int(out.bitwidth))
            if int(out.bitwidth) <= 0:
                faults.append(
                    f"{where}.next.port: {candidate.preamble.name}.{out.name} has no width in "
                    f"this p4info, so a port number cannot be read")
            elif max_port is not None and int(out.bitwidth) < bits_for_port(max_port):
                faults.append(
                    f"{where}.next.port: {candidate.preamble.name}.{out.name} is "
                    f"{out.bitwidth} bits and the topology gives this switch port {max_port}")
        if not followed:
            faults.append(
                f"{where}.next.port: no action of {hops.preamble.name} takes a parameter "
                f"{hop['port']!r} (its actions: {sorted(unfollowed)}), so no next row says where "
                f"a packet leaves")

    if faults:
        raise RouteBindingError("; ".join(faults))
    return RouteBinding(table=routes.preamble.name, match_field=dst.name,
                        action=setter.preamble.name, dst_mac_param=None, port_param=None,
                        owner=chain["owner"], source=SOURCE_PACKAGE, port_bitwidth=min(widths),
                        next_table=hops.preamble.name, next_match_field=key.name,
                        next_id_param=nid.name, next_id_bitwidth=int(nid.bitwidth),
                        next_port_param=hop["port"], next_actions=frozenset(followed),
                        next_unfollowed=frozenset(unfollowed))


def _short(name):
    return name.rsplit(".", 1)[-1]


def describe_chain(binding):
    """What pre-flight's `roles.ipv4_route resolves` row says about a route through a next-hop
    table. [Co-developed with claude code -- Adam]"""
    followed = ", ".join(sorted(_short(n) for n in binding.next_actions))
    return (f"{binding.table} {binding.match_field} -> {binding.action}({binding.next_id_param} "
            f"bit<{binding.next_id_bitwidth}>) -> {binding.next_table} {binding.next_match_field} "
            f"-> {binding.next_port_param} bit<{binding.next_port_bitwidth}> "
            f"(followed: {followed}), owner {binding.owner}")


def capability_word(binding: Optional[RouteBinding]) -> str:
    """`capabilities.ipv4_route` for a binding: its owner, or `unbound`."""
    return REASON_UNBOUND if binding is None else binding.owner


def source_word(binding: Optional[RouteBinding]):
    """`capabilities.binding_source`: `baseline`, `package`, or None for unbound."""
    return None if binding is None else binding.source
