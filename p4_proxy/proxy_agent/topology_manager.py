import collections
import json
import os
import socket
import threading
import time

import networkx as nx

# Shared so the two loaders cannot disagree about which topology file is authoritative.
from proxy_agent import boot_identity  # no cycle: boot_identity imports only the stdlib
from proxy_agent import ryu_topology  # no cycle: ryu_topology imports nothing from here
# [Co-developed with claude code -- Adam] For the Ryu-path loss record (close_ryu_generation).
# No cycle: rule_journal imports only the stdlib and rule_install_times.
from proxy_agent import rule_journal
# No cycle: link_heartbeat imports only the stdlib, and is handed
# this module's beacon interval rather than importing it. [Co-developed with claude code -- Adam]
from proxy_agent import link_heartbeat
# What priority each ipv4_lpm slot was last written with (decided 2026-10-16). No cycle:
# slot_priority imports only the standard library. [Co-developed with claude code -- Adam]
from proxy_agent import slot_priority
from proxy_agent.slot_priority import (CONTROL_PLANE_ROUTE_PRIORITY, SlotPriorityNotHeld,
                                       named_priority)
from proxy_agent.sflow_emitter import DEFAULT_TOPO_FILE
# [Co-developed with claude code -- Adam] Who the rule clock names for each write below. No
# cycle: rule_install_times imports only the standard library.
from proxy_agent.rule_install_times import WRITER_API, WRITER_CONTROL_PLANE, push_void_reason

# [Co-developed with claude code -- Adam]
#
# The ipv4_lpm table keys on the destination address and nothing else, so every other match
# field a caller sends is unrepresentable in it. Those fields used to be read past in silence:
# route_flow picked out nw_dst and dropped the rest, so a rule sent as
#
#   {"ipv4_src": "10.0.0.1", "ipv4_dst": "10.0.0.4", "ip_proto": 17,
#    "udp_src": 35909, "udp_dst": 5001}   priority 100
#
# was installed as "10.0.0.4/32 -> port N" and the proxy answered 200. Verified live: the rule
# took effect and traffic followed the new port, but it applied to *all* traffic to 10.0.0.4
# rather than the one flow the caller named, and the table read back priority 0 rather than 100.
# A Traffic-Engineering rule aimed at one flow silently became a rule for a whole destination.
#
# The P4 support's guiding rule is "where P4 genuinely cannot honour a semantic, the proxy returns an
# explicit error the kernel logs -- never a silent success", so these are rejected now. The
# pipeline does have a ternary flow_5tuple table with real priority (Phase 4); wiring route_flow
# to it is the proper fix and remains Phase 3 work. Until then, refusing beats pretending.
#: How many offending field names are echoed back. The match dict comes from an unauthenticated
#: REST body, so a caller can send thousands of keys; without a cap every one of them is sorted,
#: joined, printed to stdout and echoed in the 400 body. Small amplification, but free to remove.
#: [Co-developed with claude code -- Adam]
MAX_REPORTED_FIELDS = 12

#: How much of a single offending match VALUE is echoed back. Same reasoning as
#: MAX_REPORTED_FIELDS and the same unauthenticated body: a caller can put megabytes behind one
#: key, and the value is echoed into stdout, the proxy's 400 body, and -- via HttpSession's
#: respondToOpResult pass-through -- the kernel's own northbound 400 body.
#: [Co-developed with claude code -- Adam]
MAX_REPORTED_VALUE_CHARS = 64

#: Why a switch is left untouched when this proxy's client never became primary on it: a
#: pipeline push erases every table, and the switch accepts it from a client whose arbitration
#: was refused. Readopt's reply and the startup push loop (main.startup) both say exactly this.
#: Three causes lead here: another controller holds the switch (equal or lower election id), this
#: proxy's own earlier stream still holds it, or the switch is not answering (a readopt of a switch
#: that is down gets the same reply), so the text names all of them. Startup uses it only for a
#: switch that answered its first read.
#: [Co-developed with claude code -- Adam]
NOT_PRIMARY_ERROR = ("arbitration was not granted within the settle window: the old client or "
                     "another controller likely still holds mastership, or the switch is not "
                     "answering. The switch was not touched.")


class UnsupportedMatchError(ValueError):
    """Raised when a match asks for something no table in the pipeline can express."""

    def __init__(self, fields):
        self.fields = sorted(fields)
        shown = self.fields[:MAX_REPORTED_FIELDS]
        extra = len(self.fields) - len(shown)
        # The message used to read "ipv4_lpm keys on the destination address only", which was
        # true when that was the only table written and became misleading the moment
        # flow_5tuple was wired up: a caller sending ip_proto was told the destination-only
        # table could not honour it, when in fact it now can be honoured, and a caller sending
        # dl_dst was told the right thing for the wrong reason. Name both tables and what they
        # cover, so the error says which rules are worth rewriting.
        # [Co-developed with claude code -- Adam]
        super().__init__(
            "no table can honour: "
            + ", ".join(shown)
            + (f" (+{extra} more)" if extra > 0 else "")
            + " -- ipv4_lpm keys on the destination address, flow_5tuple on "
              "in_port/src/dst/proto/L4 ports"
        )


class MalformedMatchError(UnsupportedMatchError):
    """
    Raised when `match` is not a JSON object at all.

    [Co-developed with claude code -- Adam]
    A subclass so the existing `except UnsupportedMatchError` in api_routes still answers 400 --
    which is the right status, and what this used to get wrong. `(match_dict or {}).items()` raised
    AttributeError for a list, string or number, that escaped the handler's only catch, and FastAPI
    turned a malformed request into **500 Internal Server Error**. Same defect class as the three
    500s already fixed on the kernel side.
    """

    def __init__(self, value):
        # Deliberately does not echo the value: it is attacker-controlled and may be huge. The type
        # is what the caller needs.
        ValueError.__init__(self, f"match must be a JSON object, got {type(value).__name__}")
        self.fields = []


def _describe_match_value(value):
    """
    One match value, rendered so it can safely appear in a 400 body.

    [Co-developed with claude code -- Adam]
    Quotes what the CALLER sent, never what this proxy would have substituted -- the rule
    LockManager::describeError states, and it bites here specifically: the proxy rewrites a
    destination to its route key (canonical address, host bits cleared), so a message built
    from the rewritten value would name a value the caller never sent and make that
    substitution invisible, which is the exact failure that rule exists to stop.

    Bounded for MAX_REPORTED_VALUE_CHARS' reason. A non-string is described by type alone, as
    MalformedMatchError does: inet_aton rejects it for its type, and printing the object would
    illustrate nothing while being unbounded in size.
    """
    if not isinstance(value, str):
        return f"a {type(value).__name__}"
    if len(value) > MAX_REPORTED_VALUE_CHARS:
        return f'"{value[:MAX_REPORTED_VALUE_CHARS]}..." ({len(value)} characters)'
    return f'"{value}"'


class MalformedMatchValueError(UnsupportedMatchError):
    """
    Raised when a field the pipeline DOES key on carries a value it cannot encode.

    [Co-developed with claude code -- Adam]
    unsupported_match_fields validates field *names*. Nothing validated the values behind them,
    so `{"nw_dst": "10.0.0.5/32"}` passed every check and reached socket.inet_aton() inside
    insert_ipv4_route, which raises OSError -- uncaught, so FastAPI answered **500**
    (FIXED-ISSUES B-2c). Same defect class as MalformedMatchError one shape up: a
    malformed request is the client's error and must be answered as one, not as a proxy crash.

    A subclass for the same reason MalformedMatchError is one: api_routes catches only
    UnsupportedMatchError, and this has to land in that catch to become a 400 rather than
    escaping to FastAPI as another 500.

    A CIDR destination on a destination-only match is ACCEPTED and installed into ipv4_lpm as
    that prefix, so the longest prefix wins; a /32 is the bare address and writes exactly what it
    always wrote. What is refused here: an address that is not a full dotted quad (including the
    short forms "10.1" and "10.0.1/24"), a malformed prefix (no digits, a length outside 1-32,
    anything after the length), a prefix on a match that compiles to flow_5tuple (that writer
    encodes exact addresses only), a prefix on a source address, an address field that is
    present but empty or null, and the two spellings of one field (nw_dst / ipv4_dst,
    nw_src / ipv4_src) carrying different addresses. The same class covers a number the
    flow_5tuple keys cannot hold: an in_port outside 0-511, a protocol outside 0-255 and an L4
    port outside 0-65535, one that is no number at all, and a JSON boolean or a JSON float
    (`true`, `80.5`, `80.0`), which is named by its type. [Co-developed with claude code -- Adam]

    Reachable from in-repo code, not just hand-written curl: IntentTranslator.cpp:359-362 copies
    the validation agent's `ipv4_dst` into `nw_dst` verbatim, and validation_agent_prompt.txt:113
    tells the model a CIDR prefix is a permitted answer.
    """

    def __init__(self, field, value, action, expected=None, prefix_allowed=False):
        self.fields = [field]
        if expected is not None:
            # [Co-developed with claude code -- Adam] A field that is not an address (in_port,
            # a protocol or an L4 port): the default sentence below would call a port number
            # "not an IPv4 address".
            # A small integer is shown as itself: "a int" would not tell a caller which of
            # 512 and 70000 it sent.
            shown = (str(value) if isinstance(value, int) and not isinstance(value, bool)
                     and abs(value) < 10 ** 12 else _describe_match_value(value))
            ValueError.__init__(
                self,
                f"match field {field} carries {shown}, which is not {expected}. "
                f"No rule was " + action
            )
            return
        # `action` is the past participle of what the caller asked for, so the sentence names
        # what did NOT happen. LockManager::describeError's shape, for its reason: the question
        # after a 400 is always "did it do it anyway?", and for this endpoint it used to be a
        # 500 that answered nothing at all.
        if prefix_allowed:
            # [Co-developed with claude code -- Adam] The destination of a destination-only
            # match (ipv4_lpm), where a prefix is accepted.
            ValueError.__init__(
                self,
                f"match field {field} carries {_describe_match_value(value)}, which is not an "
                f"IPv4 address (e.g. 10.0.0.4) or an IPv4 prefix with a length from "
                f"{slot_priority.MIN_PREFIX_LEN} to {slot_priority.MAX_PREFIX_LEN} (e.g. "
                f"10.0.1.0/24). No rule was " + action
            )
            return
        # [Co-developed with claude code -- Adam] Every other address field: one that compiles
        # to an exact address (flow_5tuple, or a source), where a prefix is unrepresentable.
        ValueError.__init__(
            self,
            f"match field {field} carries {_describe_match_value(value)}, which is not an IPv4 "
            f"address in dotted-quad form (e.g. 10.0.0.4). A prefix is accepted only as the "
            f"destination of a destination-only match (ipv4_lpm); this match compiles to "
            f"exact addresses, so a prefix length cannot be honoured here and is refused "
            f"rather than dropped. No rule was " + action
        )


class FlowRequestUnusable(Exception):
    """
    A flow write refused before any switch was asked, with the HTTP status it is answered with.

    [Co-developed with claude code -- Adam]
    FIXED-ISSUES C-6. route_flow, unroute_flow and modify_flow used to return False for these as
    well as for a write the switch refused, and the endpoints answered every False alike (200
    {"status":"error"} on add and delete, 400 on modify). Now that a write the switch refused is
    a 502 on all three verbs, the causes that are not the switch's need their own codes, or a
    caller would be sent to look at a switch that was never asked anything:

      * 404 -- the dpid is not a switch connected to this proxy (POST /p4/table_entry's 404);
      * 400 -- the match names no destination and nothing a 5-tuple rule could key on; or an
        OUTPUT action's port is not a switch port number from 0 to 511, an action is not an
        object, or the actions are not a list (`malformed action`, see checked_output_port)
        [Co-developed with claude code -- Adam];
      * 501 -- the actions are neither a forward nor, on flow_5tuple, a drop: this data plane
        has no translation for them (outcome `unsupported_on_p4`, as the other 501s);
      * 409 -- `switch not primary`: startup did not push to the switch (see `withhold_routes`),
        so the proxy writes nothing to it until a readopt or a proxy restart confirms this proxy.
    """

    def __init__(self, status, error, message):
        super().__init__(message)
        self.status = status
        self.error = error


class ConflictingMatchValueError(MalformedMatchValueError):
    """
    Raised when the two spellings of one address field (nw_dst / ipv4_dst, nw_src / ipv4_src) are
    both present and name different addresses.

    [Co-developed with claude code -- Adam]
    The proxy reads nw_dst first and the kernel's flow-table cache reads ipv4_dst first, so a
    request carrying both with different values would be installed under one and recorded under
    the other. Neither is "the" answer; the caller is asked to send one. The same address in
    both spellings is accepted, and "the same" is judged after normalisation (host bits cleared,
    /32 == bare address). A subclass of MalformedMatchValueError so it lands in the same 400.
    """

    def __init__(self, fields, values, action):
        self.fields = sorted(fields)
        shown = " and ".join(f"{f} {_describe_match_value(v)}" for f, v in zip(fields, values))
        ValueError.__init__(
            self,
            f"match fields {shown} name different addresses; send one of them, or the same "
            f"address in both. No rule was " + action
        )


#: The match spellings of the destination. [Co-developed with claude code -- Adam]
DESTINATION_MATCH_FIELDS = frozenset({"nw_dst", "ipv4_dst"})

#: The pairs of spellings of one address field. [Co-developed with claude code -- Adam]
ADDRESS_SPELLING_PAIRS = (("nw_dst", "ipv4_dst"), ("nw_src", "ipv4_src"))


def parse_eth_type(value):
    """
    An ethertype as an int, or None if it is not one.

    [Co-developed with claude code -- Adam]
    `int(value)` was used here, and it raises ValueError on `"0x0800"` -- so a caller writing the
    ethertype the way OpenFlow tooling usually writes it had a perfectly valid IPv4 rule **rejected
    with 400**. The falsely-rejected direction is the worse one: it breaks a working client rather
    than merely letting something through.

    bool is excluded before int because `True == 1` in Python and `{"eth_type": true}` is not a
    request to match ethertype 1.
    """
    if isinstance(value, bool):
        return None
    if isinstance(value, int):
        return value
    if isinstance(value, str):
        text = value.strip()
        try:
            return int(text, 16) if text.lower().startswith("0x") else int(text, 10)
        except ValueError:
            return None
    return None


#: The only match fields the table actually keys on.
HONOURED_MATCH_FIELDS = frozenset({"nw_dst", "ipv4_dst"})

#: OpenFlow match field -> the flow_5tuple key it becomes. The table is six ternary keys
#: (ndtwin_switch.p4:307) and has existed since the pipeline was written; nothing on the proxy
#: side ever compiled to it, so every match richer than a destination was refused with a 400 and
#: the table sat empty. [Co-developed with claude code -- Adam]
#:
#: Both spellings of each field are accepted because both are in use: OF1.0-era names (nw_src,
#: tp_dst) come from the kernel's own JSON, OF1.3 names (ipv4_src, tcp_dst) from Ryu-shaped
#: callers. Mapping them to one P4 key rather than picking a winner means a caller never has to
#: know which vocabulary this proxy prefers.
#:
#: `tcp_*` and `udp_*` collapse onto the same key on purpose: the pipeline parses either L4
#: header into meta.l4_src_port / meta.l4_dst_port, so the protocol is what distinguishes them
#: and it is a key in its own right.
FIVE_TUPLE_FIELD_MAP = {
    "in_port":   "standard_metadata.ingress_port",
    "nw_src":    "hdr.ipv4.srcAddr",
    "ipv4_src":  "hdr.ipv4.srcAddr",
    "nw_dst":    "hdr.ipv4.dstAddr",
    "ipv4_dst":  "hdr.ipv4.dstAddr",
    "nw_proto":  "hdr.ipv4.protocol",
    "ip_proto":  "hdr.ipv4.protocol",
    "tp_src":    "meta.l4_src_port",
    "tcp_src":   "meta.l4_src_port",
    "udp_src":   "meta.l4_src_port",
    "tp_dst":    "meta.l4_dst_port",
    "tcp_dst":   "meta.l4_dst_port",
    "udp_dst":   "meta.l4_dst_port",
}

#: The fields that, when present, mean this match cannot be an ipv4_lpm entry. Destination alone
#: still goes to ipv4_lpm: that is the path every existing route takes, it is exact today, and
#: routing all of them through a ternary table instead would change the behaviour of the entire
#: fabric to deliver a feature nobody asked it for.
FIVE_TUPLE_ONLY_FIELDS = frozenset(FIVE_TUPLE_FIELD_MAP) - HONOURED_MATCH_FIELDS

#: The match fields whose values are encoded with socket.inet_aton, on either path: the
#: destination reaches it via insert_ipv4_route (ipv4_lpm), and both source and destination via
#: _encode_5tuple_value (flow_5tuple). Derived from FIVE_TUPLE_FIELD_MAP rather than written out,
#: so a new spelling added there cannot end up validated on one path and not the other.
#: [Co-developed with claude code -- Adam]
IPV4_VALUED_MATCH_FIELDS = frozenset(
    field for field, p4_key in FIVE_TUPLE_FIELD_MAP.items()
    if p4_key in ("hdr.ipv4.srcAddr", "hdr.ipv4.dstAddr")
)


#: The match spellings that land on flow_5tuple's ingress-port key (bit<9>). Derived from
#: FIVE_TUPLE_FIELD_MAP, as IPV4_VALUED_MATCH_FIELDS is. [Co-developed with claude code -- Adam]
IN_PORT_MATCH_FIELDS = frozenset(
    field for field, p4_key in FIVE_TUPLE_FIELD_MAP.items()
    if p4_key == "standard_metadata.ingress_port"
)


#: The match spellings that land on flow_5tuple's protocol and L4 port keys (bit<8> and bit<16>).
#: Derived from FIVE_TUPLE_FIELD_MAP like the two sets above, so a spelling added there is
#: checked here without a second edit. [Co-developed with claude code -- Adam]
L4_VALUED_MATCH_FIELDS = frozenset(
    field for field, p4_key in FIVE_TUPLE_FIELD_MAP.items()
    if p4_key in ("hdr.ipv4.protocol", "meta.l4_src_port", "meta.l4_dst_port")
)


def _not_a_json_integer(field, value, action, noun, p4_key):
    """The refusal for a JSON boolean or a JSON float where the key wants a whole number.

    [Co-developed with claude code -- Adam]
    Names the field and the type of the value ("a bool", "a float"), as every non-string value
    is named, and says what is accepted instead.
    """
    from proxy_agent.p4_client import P4RuntimeClient
    bits = P4RuntimeClient._FIVE_TUPLE_KEY_BITS[p4_key]
    return MalformedMatchValueError(
        field, value, action,
        expected=f"{noun} from 0 to {(1 << bits) - 1} (the key is {bits} bits wide) written as "
                 f"a JSON integer or a string of digits; a boolean, or a number written with "
                 f"a fraction or an exponent such as 80.0, is refused")


def _check_numeric_key_value(field, value, action, noun):
    """MalformedMatchValueError unless the 5-tuple encoder takes this value for `field`.

    [Co-developed with claude code -- Adam]
    The oracle is P4RuntimeClient._encode_5tuple_value itself, so the accepted set cannot drift
    from what the writer puts on the wire, and the range in the message is read from the same
    width table the encoder uses (_FIVE_TUPLE_KEY_BITS), not written out a second time. Imported
    here and not at the top: p4_client is the heavy module (gRPC, protobuf) and only a match that
    names one of these keys needs it.

    The encoder reads what int() reads, which is more than a JSON integer: `true` as 1 (so
    `"ip_proto": true` was protocol 1, ICMP) and a float cut to its whole part (`"tp_dst": 80.5`
    was port 80, `6.9` was TCP). Neither is what the caller wrote, so a value of Python type bool
    or float is refused before the encoder is asked, as the kernel's check of `priority` refuses
    both (FlowJob.hpp) and parse_eth_type refuses a bool. `80.0` and `6e0` are floats once the
    body is parsed and are refused with them. Strings are not narrowed here.
    """
    from proxy_agent.p4_client import P4RuntimeClient
    p4_key = FIVE_TUPLE_FIELD_MAP[field]
    if isinstance(value, bool):
        raise _not_a_json_integer(field, value, action, noun, p4_key)
    if isinstance(value, float):
        raise _not_a_json_integer(field, value, action, noun, p4_key)
    try:
        P4RuntimeClient._encode_5tuple_value(p4_key, value)
    except (ValueError, OverflowError, TypeError, OSError):
        bits = P4RuntimeClient._FIVE_TUPLE_KEY_BITS[p4_key]
        raise MalformedMatchValueError(
            field, value, action,
            expected=f"{noun} from 0 to {(1 << bits) - 1} (the key is {bits} bits wide)") from None


def _check_in_port_value(field, value, action):
    """MalformedMatchValueError unless the 5-tuple encoder takes this in_port.

    [Co-developed with claude code -- Adam]
    The accepted set is a JSON integer from 0 to 511, or a string that int() reads as one (digits,
    with blanks around them, a sign or underscores); a boolean and a float are refused (see
    _check_numeric_key_value).
    """
    _check_numeric_key_value(field, value, action, "a switch port number")


def _check_l4_value(field, value, action):
    """MalformedMatchValueError unless the 5-tuple encoder takes this protocol or L4 port.

    [Co-developed with claude code -- Adam]
    The accepted set is what the encoder takes for in_port, at the key's own width, less the two
    types that are not a JSON integer: an int, or a digit string with or without surrounding
    blanks, a sign or underscores, that int() reads as 0-255 (the protocol) or 0-65535 (a port).
    A bool and a float (`true`, `80.5`, `80.0`, `6e0`) are refused whatever their value. A string
    with a dot goes through socket.inet_aton: one it reads comes out four bytes wide, which no
    one-byte or two-byte key takes (ValueError), and one it cannot read ("a.b", "1.2.3.4.5")
    raises OSError, so a dotted string is refused whatever it spells.
    """
    noun = "a protocol number" if FIVE_TUPLE_FIELD_MAP[field] == "hdr.ipv4.protocol" \
        else "a port number"
    _check_numeric_key_value(field, value, action, noun)


#: The key whose width an OUTPUT action's port is held to: standard_metadata.ingress_port, bit<9>,
#: the same 0-511 the in_port match takes. ndtwin_switch.p4's forwarding action takes the port as
#: bit<9> too (the `port` parameter of ipv4_forward). [Co-developed with claude code -- Adam]
OUTPUT_PORT_KEY = "standard_metadata.ingress_port"

#: What a refusal of an action that is not an object shows the caller instead.
#: [Co-developed with claude code -- Adam]
ACTION_OBJECT_EXAMPLE = '{"type": "OUTPUT", "port": 2}'


def _describe_action_value(value):
    """An action, or the whole `actions`, as a refusal names it.

    [Co-developed with claude code -- Adam]
    A string between quotes and bounded, an integer below 10^12 as itself, null as null and
    anything else (a larger integer too) by its type: a float is never shown, so a NaN cannot
    reach the response's JSON rendering.
    """
    if value is None:
        return "null"
    if isinstance(value, int) and not isinstance(value, bool) and abs(value) < 10 ** 12:
        return str(value)
    return _describe_match_value(value)


def checked_output_port(actions_dict, action):
    """
    The port of the last OUTPUT action as an int (None when there is none), or a 400.

    [Co-developed with claude code -- Adam]
    The writers do `port.to_bytes(...)`, so a value that is not an int reached them as an
    AttributeError (a float, a string, a list) or an OverflowError (a negative number, 65536 and
    up) and answered 500, while `true` was written as port 1 and 512 as 0x0200, a port the
    9-bit parameter cannot hold. The accepted set is what in_port accepts (see
    _check_numeric_key_value): a JSON integer from 0 to 511, or a string that int() reads as one,
    which is returned as that int so the writers get what they expect. A boolean and a float
    (`true`, `1.5`, `80.0`, `NaN`, `Infinity`, `1e400`) are refused whatever their value; so is
    a negative number, 512 and above, a string that is no number and any other type.

    Every OUTPUT action's port is checked, not only the last, which is the one used: an earlier
    one that was garbage was ignored before and is refused now, so what the journal records
    is a request the proxy would have accepted whole. An OUTPUT action with no `port`, or a null
    one, is not a bad port: it is the action list with no OUTPUT action, which the callers
    already answer (a 501, or, for an empty action list on a match that names more than a
    destination, the drop route_flow writes on flow_5tuple).

    FlowRequestUnusable 400 `malformed action`, naming a number that is not a float as itself
    and any other value by its type (a float is "a float", never its value). Nothing has been
    written when it is raised: the callers run this before they touch a switch. `action` is the
    past participle of what the caller asked for ("written", "modified").

    [Co-developed with claude code -- Adam]
    The same 400 for an `actions` that is not a list and for an action that is not an object.
    A flow row read back from the kernel carries its actions as strings ("OUTPUT:2"), and
    posted back to install or modify it reached `act.get` below and answered 500; so did a
    number, a boolean, a list or null in the list, and an `actions` that was a string, an
    object, a number, a boolean or null. An empty string or an empty object was iterated as an empty list. The string form
    is not read as an action: the refusal says what an action looks like.
    """
    from proxy_agent.p4_client import P4RuntimeClient
    if not isinstance(actions_dict, list):
        raise FlowRequestUnusable(
            400, "malformed action",
            f"actions is {_describe_action_value(actions_dict)}, which is not a list of "
            f"actions; send actions as a JSON array in which every action is an object such "
            f"as {ACTION_OBJECT_EXAMPLE}. Nothing was {action}")
    chosen = None
    for index, act in enumerate(actions_dict):
        if not isinstance(act, dict):
            raise FlowRequestUnusable(
                400, "malformed action",
                f"actions[{index}] is {_describe_action_value(act)}, which is not an action "
                f"object; an action is an object such as {ACTION_OBJECT_EXAMPLE}. "
                f"Nothing was {action}")
        if act.get("type") != "OUTPUT":
            continue
        port = act.get("port")
        chosen = None
        if port is None:
            continue
        if not isinstance(port, (bool, float)):
            try:
                P4RuntimeClient._encode_5tuple_value(OUTPUT_PORT_KEY, port)
                chosen = int(port)
                continue
            except (ValueError, OverflowError, TypeError, OSError):
                pass
        bits = P4RuntimeClient._FIVE_TUPLE_KEY_BITS[OUTPUT_PORT_KEY]
        shown = (str(port) if isinstance(port, int) and not isinstance(port, bool)
                 and abs(port) < 10 ** 12 else _describe_match_value(port))
        raise FlowRequestUnusable(
            400, "malformed action",
            f"the OUTPUT action's port is {shown}, which is not a switch port number from "
            f"0 to {(1 << bits) - 1} (the port is {bits} bits wide) written as a JSON "
            f"integer or a string of digits; a boolean, or a number written with a "
            f"fraction or an exponent such as 80.0, is refused. Nothing was {action}")
    return chosen


def check_match_values(match_dict, action):
    """
    Raises MalformedMatchValueError if an address field, an in_port, a protocol or an L4 port
    carries a value the encoders reject.

    Closes FIXED-ISSUES B-2c: `{"nw_dst": "10.0.0.5/32"}` used to pass field-name validation,
    reach socket.inet_aton() and raise OSError out of the handler as a 500.

    [Co-developed with claude code -- Adam]
    An address must be a full dotted quad, checked with socket.inet_pton: the call the kernel's
    flow-batch check makes (FlowJob.hpp parseIpv4MatchValue), so a value one layer refuses the
    other refuses too. This used to call socket.inet_aton, which also reads "10.1" as 10.0.0.1
    and "0x0a000001" as 10.0.0.1; for a prefix that is a silent re-reading ("10.0.1/24" became
    10.0.0.1/24), and the kernel had already refused those spellings before queueing them.

    An address field that is PRESENT must be a readable address: "", null, 0 and the like are
    refused rather than read as "no destination given". An absent field is absent. The old
    reading (`match_dict.get("nw_dst") or match_dict.get("ipv4_dst")` falling through an empty
    string to the other spelling, or to nothing) meant a delete naming `"nw_dst": ""` could
    drop to a broader match than the caller wrote. The kernel answers 400 for "" and null too; a
    number (0 included) it reads as a host-order integer address, which this function still
    refuses for being no dotted quad (the kernel's check passes it, so it fails here, after the
    request was queued).

    The two spellings of one field (nw_dst / ipv4_dst, nw_src / ipv4_src) may both be present
    only if they name the same address once normalised; otherwise ConflictingMatchValueError.

    The protocol and L4 port keys (ip_proto / nw_proto, tp_src / tcp_src / udp_src, tp_dst /
    tcp_dst / udp_dst) are checked the same way as in_port, at their own widths (bit<8> and
    bit<16>): `int(value).to_bytes(width)` in _encode_5tuple_value used to raise ValueError for
    "abc" and OverflowError for 70000 out of the handler, a 500 on all three verbs. They are
    checked here whatever the value, ahead of the writer (FIXED-ISSUES B-22). A JSON boolean and
    a JSON float (`true`, `80.5`, `80.0`, `6e0`) are refused for in_port and for these keys: int()
    would have read `true` as 1 (protocol 1 is ICMP) and cut `80.5` to port 80, which is not what
    the caller wrote. A digit string is still read as the number it spells.

    in_port is covered since the 5-tuple mask fix. The key is bit<9>, and the writer refuses 512
    and up with an OverflowError raised while it builds the request, which no handler catches (a
    500), so the encoder is called here, as it is for the addresses, ahead of the writer.
    Nothing is skipped when falsy: a match naming in_port goes to flow_5tuple whatever its value,
    and `None` and `""` were 500s before. Like the address check, this runs ahead of the
    read-only (409) and foreign-pipeline (501) refusals and ahead of route_flow's no-OUTPUT early
    return, so a bad in_port answers 400 there too.
    """
    if not isinstance(match_dict, dict):
        return
    # [Co-developed with claude code -- Adam] The destination of a destination-only match may be
    # a prefix (ipv4_lpm is an LPM table). slot_priority's parse_destination is the one parser,
    # so what passes here is what the route key, the slot lock and the write are built from.
    prefix_ok = not needs_five_tuple(match_dict)
    for field in sorted(match_dict):
        if field in IN_PORT_MATCH_FIELDS:
            _check_in_port_value(field, match_dict[field], action)
            continue
        if field in L4_VALUED_MATCH_FIELDS:
            _check_l4_value(field, match_dict[field], action)
            continue
        if field not in IPV4_VALUED_MATCH_FIELDS:
            continue
        value = match_dict[field]
        if prefix_ok and field in DESTINATION_MATCH_FIELDS:
            try:
                slot_priority.parse_destination(value)
            except (ValueError, TypeError):
                raise MalformedMatchValueError(field, value, action,
                                               prefix_allowed=True) from None
            continue
        if not (isinstance(value, str) and slot_priority.is_dotted_quad(value)):
            # No `raise ... from` chain: the socket module's own text names a C function the
            # caller has never heard of and not the field they sent.
            raise MalformedMatchValueError(field, value, action)
    # The two spellings of one field must agree. [Co-developed with claude code -- Adam]
    for first, second in ADDRESS_SPELLING_PAIRS:
        if first in match_dict and second in match_dict:
            a, b = match_dict[first], match_dict[second]
            if _normalised_address(a, prefix_ok and first in DESTINATION_MATCH_FIELDS) != \
                    _normalised_address(b, prefix_ok and second in DESTINATION_MATCH_FIELDS):
                raise ConflictingMatchValueError((first, second), (a, b), action)


def _normalised_address(value, prefix_ok):
    """
    `value` (already accepted by check_match_values) as the thing the switch matches: the route
    key for a destination that may be a prefix, else the four address bytes.

    [Co-developed with claude code -- Adam]
    """
    if prefix_ok:
        return slot_priority.canonical_route_key(value)
    return socket.inet_pton(socket.AF_INET, value)

#: Sent on essentially every IPv4 rule. Validated below, but not a key: ipv4_lpm is IPv4 by
#: construction, so eth_type 0x0800 is a tautology and anything else is unrepresentable.
ETH_TYPE_FIELDS = frozenset({"dl_type", "eth_type"})

IPV4_ETH_TYPE = 0x0800


def unsupported_match_fields(match_dict):
    """
    Names the match fields this table cannot honour, sorted. Empty means the match is expressible.

    A wrong eth_type is reported under its own field name rather than ignored: a caller asking to
    match ARP or IPv6 must not have it quietly serviced as IPv4.

    [Co-developed with claude code -- Adam]
    """
    if match_dict is None:
        return []
    if not isinstance(match_dict, dict):
        # A list, string or number here used to raise AttributeError out of .items() and become a
        # 500. [Co-developed with claude code -- Adam]
        raise MalformedMatchError(match_dict)

    bad = []
    for field, value in match_dict.items():
        if field in HONOURED_MATCH_FIELDS:
            continue
        if field in FIVE_TUPLE_FIELD_MAP:
            # Expressible since the flow_5tuple table was wired up. Before that these were
            # refused with a 400 naming ipv4_lpm, which was accurate about the table being
            # written and misleading about the pipeline's capability -- the table was there the
            # whole time. [Co-developed with claude code -- Adam]
            continue
        if field in ETH_TYPE_FIELDS:
            if parse_eth_type(value) != IPV4_ETH_TYPE:
                bad.append(field)
            continue
        bad.append(field)
    return sorted(bad)


def canonical_destination(match_dict):
    """
    `match_dict` with its destination written the way the switch stores it.

    [Co-developed with claude code -- Adam] check_match_values accepts more than
    one spelling of one entry ("10.0.0.2" and "10.0.0.2/32"; "10.0.1.5/24" and "10.0.1.0/24"),
    and the entry is built from the encoded bytes -- but every lookup keyed by the string
    (dest_paths in _control_plane_port, net.nodes for the next-hop MAC, _installed_routes, the
    journal) missed an alias: an aliased non-strict delete REMOVED the destination's only entry
    instead of restoring it, and an aliased modify on the attachment switch wrote a zero MAC.
    Called once, right after check_match_values, in route_flow, unroute_flow and modify_flow.
    A copy, not an edit: the caller's dict is the request body. Non-string values are left
    alone (check_match_values has already refused them).
    """
    if not isinstance(match_dict, dict):
        return match_dict
    out = match_dict
    for field in ("nw_dst", "ipv4_dst"):
        value = match_dict.get(field)
        if isinstance(value, str) and value:
            # [Co-developed with claude code -- Adam] The route key: a /32 is the bare address
            # it always was, a prefix is "network/len" with its host bits cleared.
            canon = slot_priority.canonical_route_key(value)
            if canon != value:
                if out is match_dict:
                    out = dict(match_dict)
                out[field] = canon
    return out


def p4_priority(openflow_priority):
    """
    OpenFlow priority -> P4Runtime priority for a ternary entry.

    [Co-developed with claude code -- Adam]
    Both are "higher wins", so the mapping is order-preserving by construction. The +1 exists
    because OpenFlow's range starts at 0 and P4Runtime rejects priority 0 on a ternary table:
    shifting the whole scale keeps every relative ordering the caller intended while making the
    lowest band expressible. Clamping 0 to 1 instead would collapse priorities 0 and 1 onto each
    other, which is a silent reordering of exactly the rules a caller was most careful about.

    A missing priority becomes 0 -> 1, the lowest band, which is the right default for a table
    that sits in FRONT of ipv4_lpm: an unprioritised 5-tuple rule should still win over the
    destination-only fallback, but lose to anything anyone bothered to rank. That holds on the
    SWITCH at every priority, because it applies flow_5tuple first. It holds in the twin only
    from OpenFlow priority 1 up: /stats/flow reads a 5-tuple rule back at its OpenFlow priority
    (ryu_flow_stats undoes this +1), so a rule installed at priority 0 reads 0, the same as the
    destination routes, and the kernel's classifier then ranks the two equal.
    [Co-developed with claude code -- Adam]
    """
    try:
        of = int(openflow_priority) if openflow_priority is not None else 0
    except (TypeError, ValueError):
        of = 0
    return max(0, of) + 1


def _journal_rule(match_dict, priority):
    """
    Which switch entry a Ryu-path write touched, as the journal records it for the loss fold.

    [Co-developed with claude code -- Adam]
    ipv4_lpm holds one entry per destination and has no priority column, so the destination
    alone names it: an install at priority 100, a modify at the kernel's default 0 and a
    non-strict delete with no priority all touch the same entry. flow_5tuple entries are named
    by their match fields and the P4 priority the write used.
    """
    if needs_five_tuple(match_dict):
        return ["flow_5tuple", json.dumps(five_tuple_keys(match_dict), sort_keys=True,
                                          default=str), p4_priority(priority)]
    dst = match_dict.get("nw_dst") or match_dict.get("ipv4_dst") if isinstance(match_dict, dict) \
        else None
    return ["ipv4_lpm", dst]


def needs_five_tuple(match_dict):
    """
    Whether this match must go to flow_5tuple rather than ipv4_lpm.

    True as soon as any field beyond the destination appears. Destination-only matches keep
    going to ipv4_lpm unchanged -- see FIVE_TUPLE_ONLY_FIELDS for why that split rather than
    sending everything through the ternary table. [Co-developed with claude code -- Adam]
    """
    if not isinstance(match_dict, dict):
        return False
    return any(f in FIVE_TUPLE_ONLY_FIELDS for f in match_dict)


def five_tuple_keys(match_dict):
    """
    The flow_5tuple keys this match sets, as {p4_field_name: value}, sorted by field name.

    Collapses the accepted spellings onto one P4 key each. A match that sets the same key twice
    under two spellings with DIFFERENT values is a contradiction the caller has to resolve --
    silently keeping whichever dict order surfaced last would install a rule the caller did not
    ask for, and this table is precisely the one people reach for when they need exactness.
    [Co-developed with claude code -- Adam]
    """
    keys = {}
    for field, value in sorted(match_dict.items()):
        p4_field = FIVE_TUPLE_FIELD_MAP.get(field)
        if p4_field is None:
            continue
        if p4_field in keys and keys[p4_field] != value:
            raise UnsupportedMatchError([field])
        keys[p4_field] = value
    return keys


#: How often each switch broadcasts an LLDP beacon on its inter-switch ports.
#: The kernel's liveness policy allows one missed round (kLldpFreshSeconds = 12 s), so changing this
#: means changing that. [Co-developed with claude code -- Adam]
LLDP_BEACON_INTERVAL_S = 5

# [Co-developed with claude code -- Adam]
# Experiment knob for FIXED-ISSUES D-2 (sweep the beacon interval, measure detection AND false
# positives). Placed before the derived constants below so timeout, watchdog and startup grace
# all follow the override -- that derivation chain is the cheap part of the change and splitting
# it would be a fourth constant to keep in sync.
#
# What does NOT follow: kLldpFreshSeconds = 12.0 is a C++ constant
# (DeviceConfigurationAndPowerManager.hpp) -- at 2.5 s the switch-liveness window tolerates 4.8
# beacons instead of 2.4, and above 12 s it would start declaring live switches dead. The knob
# refuses the latter; the former is part of what D-2's experiment is for.
#
# The override announces itself, same rule as NDTWIN_RYU_LLDP_GUARD: this repo has shipped a
# setter with no reader and a reader with no setter, and both produced runs that looked
# configured and were not.
_beacon_env = os.environ.get("NDTWIN_P4_BEACON_S")
if _beacon_env:
    try:
        _beacon = float(_beacon_env)
        if not 0 < _beacon <= 12:
            raise ValueError
        LLDP_BEACON_INTERVAL_S = _beacon
        print(f"NDTWIN: LLDP_BEACON_INTERVAL_S overridden to {LLDP_BEACON_INTERVAL_S}s "
              f"(default 5); timeout/watchdog/grace derive from it", flush=True)
    except ValueError:
        print(f"NDTWIN: ignoring NDTWIN_P4_BEACON_S={_beacon_env!r} (want 0 < s <= 12; above 12 "
              f"the kernel's kLldpFreshSeconds would declare live switches dead); keeping "
              f"{LLDP_BEACON_INTERVAL_S}s", flush=True)

#: Used only when the topology file cannot be read. The previous unconditional behaviour, kept as a
#: fallback so discovery still works, but reported rather than silent.
LLDP_FALLBACK_PORTS = tuple(range(1, 7))

#: How long a discovered link may go without a beacon before it is reported as failed.
#:
#: [Co-developed with claude code -- Adam]
#: Three beacon intervals, so two consecutive misses are tolerated. One interval would report a
#: failure every time a scan happened to land just before a beacon did, and a flapping link report
#: is worse than a slow one: each one makes the kernel tear down the edge, drop it out of BFS and
#: recompute paths.
#:
#: Detection therefore takes between LINK_BEACON_TIMEOUT_S and that plus one scan interval -- 15 to
#: 20 s. Deliberately not tied to the kernel's kLldpFreshSeconds (12 s): that is the freshness
#: window for deciding a *switch* is alive, which is a different question with a different cost of
#: being wrong.
LINK_BEACON_TIMEOUT_S = 3 * LLDP_BEACON_INTERVAL_S

#: How often the watchdog looks for links that have gone quiet.
LINK_WATCHDOG_INTERVAL_S = LLDP_BEACON_INTERVAL_S

#: How long a link that has *never* delivered a beacon is given before it is called down. Only
#: applies to links seeded from the topology file; see TopologyManager.seed_expected_links.
#:
#: [Co-developed with claude code -- Adam]
#: Longer than LINK_BEACON_TIMEOUT_S because silence before the first beacon has an innocent
#: explanation the steady state does not: the far switch may still be loading its pipeline, and
#: until it does it cannot forward a beacon to its CPU port. Reporting that as a link failure would
#: make every link flap once at startup.
LINK_STARTUP_GRACE_S = 6 * LLDP_BEACON_INTERVAL_S

#: First four bytes of the LLDP beacon source MAC.
#:
#: [Co-developed with claude code -- Adam]
#: The beacon used to be sourced from `00:00:00:00:00:{dpid:02x}`, which **is** the host MAC range:
#: main.py registers hosts as 00:00:00:00:00:01 through :04, so the beacons from s1-s4 carried the
#: exact source addresses of h1-h4. Whatever learns from those addresses -- the pipeline, another
#: controller, a capture someone is reading -- is told those hosts live on every inter-switch port.
#:
#: 0x0e has the locally-administered bit set and the multicast bit clear, so this is a valid unicast
#: address that no vendor can be assigned and nothing else here uses. The dpid goes in the low two
#: bytes, which also removes a crash: `bytes.fromhex(f"...{dpid:02x}")` raises for any dpid >= 256,
#: because three hex digits is an odd-length string.
LLDP_SOURCE_MAC_PREFIX = bytes.fromhex("0e000000")


def lldp_source_mac(dpid: int) -> bytes:
    """The six-byte source address for this switch's beacons. See LLDP_SOURCE_MAC_PREFIX."""
    # Masked rather than allowed to overflow: the dpid a receiver acts on comes from the payload,
    # not from here, so two switches 65536 apart sharing a source MAC costs nothing.
    return LLDP_SOURCE_MAC_PREFIX + (int(dpid) & 0xFFFF).to_bytes(2, "big")


def load_switch_links(path=None):
    """
    Every inter-switch link the topology JSON declares, as (src_dpid, src_port, dst_dpid, dst_port).

    [Co-developed with claude code -- Adam]
    One directed tuple per edge, which is the same shape a received LLDP beacon proves and the same
    shape /ndt/link_failure_detected takes -- so a beacon can be matched against a declared link
    without either side translating.

    Host-facing edges are excluded: a beacon sent at a host is answered by nothing and, before the
    source MAC was fixed, actively poisoned learning with a host's own address.

    Reads the kernel's own file, and honours NDTWIN_TOPO_FILE, for the same reason
    load_switch_agent_ips does -- the two must not disagree about the topology. Returns [] when it
    cannot be read, and callers fall back loudly.
    """
    path = path or os.environ.get("NDTWIN_TOPO_FILE") or DEFAULT_TOPO_FILE
    try:
        with open(path) as fh:
            topology = json.load(fh)
    except (OSError, ValueError) as e:
        print(f"[TopologyManager] could not read topology {path}: {e}")
        return []

    switch_dpids = {
        node.get("dpid")
        for node in topology.get("nodes", [])
        if node.get("vertex_type") == 0 and node.get("dpid")
    }
    links = []
    for edge in topology.get("edges", []):
        src, dst = edge.get("src_dpid"), edge.get("dst_dpid")
        # `src_interface`, not `src_port` -- the field is named for the physical interface.
        src_port, dst_port = edge.get("src_interface"), edge.get("dst_interface")
        if src in switch_dpids and dst in switch_dpids and src and dst and src_port and dst_port:
            links.append((int(src), int(src_port), int(dst), int(dst_port)))
    return links


def load_switch_link_ports(path=None):
    """
    dpid -> sorted tuple of ports that face another switch.

    Derived from load_switch_links rather than parsing the file a second time: two readers of the
    same JSON are two chances to disagree about which ports face a switch, and the beacon sender and
    the beacon watchdog disagreeing would make every link look failed.
    [Co-developed with claude code -- Adam]
    """
    ports = {}
    for src, src_port, _dst, _dst_port in load_switch_links(path):
        ports.setdefault(src, set()).add(src_port)
    return {dpid: tuple(sorted(p)) for dpid, p in ports.items()}


#: How often the liveness poller round-trips a P4Runtime RPC to each switch, in seconds.
#: Independent of how often the kernel asks: the kernel polls at 1 Hz and reads the cache, so the
#: probe rate is not multiplied by the number of readers. [Co-developed with claude code -- Adam]
LIVENESS_PROBE_INTERVAL_S = 2.0

#: Per-probe gRPC deadline. Must stay well below the interval so a hung switch cannot make the
#: poller fall behind on the other nine.
LIVENESS_PROBE_TIMEOUT_S = 1.5


#: `_ingest_link_evidence`'s answer when evidence is attached and has never been usable: there is
#: nothing to judge and nothing judged yet to freeze at. [Co-developed with claude code -- Adam]
_NOTHING_TO_JUDGE = object()

#: How many watchdog passes `watchdog_passes` keeps: a minute at the 5 s interval, which covers
#: one cut-and-restore cycle. [Co-developed with claude code -- Adam] The pass times
#: are what makes the watchdog's phase against a cut verifiable.
WATCHDOG_PASS_LOG = 12


#: Guards the lazy creation in TopologyManager.slot_priorities. [Co-developed with claude code --
#: Adam]
_SLOTS_INIT_LOCK = threading.Lock()


class TopologyManager:
    """Maintains the network state and computes shortest paths via BFS"""

    #: Also a class attribute, with the same value __init__ gives it (see there): the A-4d
    #: restore now reads it, and tests/test_delete_restores_route.py builds its manager with
    #: `TopologyManager.__new__`, so an instance-only attribute would turn every existing
    #: restore test into an AttributeError. False is the pre-roles behaviour, every host.
    #: [Co-developed with claude code -- Adam]
    routes_to_attached_hosts_only = False

    #: [Co-developed with claude code -- Adam] True on an external control plane
    #: running its own pipeline: that fabric's forwarding is its own controller's, nothing
    #: installed is known here, and a shortest path over the package's declared links is a guess
    #: -- so no destination path is reported, pulled or pushed. The declared links still seed the
    #: graph (the heartbeat judges them). A class attribute for the reason
    #: `routes_to_attached_hosts_only` is one; False everywhere else.
    destination_paths_unknown = False

    #: Link evidence from outside this proxy's LLDP -- the veth
    #: heartbeat's report on a foreign fabric (link_heartbeat.HeartbeatEvidence) -- and the clock
    #: reading of the last pass that had usable evidence, which is where a dead heartbeat freezes
    #: the judgement. Class attributes too, with the values __init__ gives them, for the reason
    #: `routes_to_attached_hosts_only` is one: managers built with `__new__` must not turn every
    #: watchdog pass into an AttributeError. None / None is "no such evidence here", which is
    #: every fabric that runs LLDP. [Co-developed with claude code -- Adam]
    _link_evidence = None
    _evidence_judged_at = None

    def __init__(self, kernel_notifier=None, clock=time.monotonic, journal=None):
        # [Co-developed with claude code -- Adam]
        # `kernel_notifier` is optional so the many tests that build a bare TopologyManager keep
        # working, and because bookkeeping-only is a genuinely useful mode: without one the beacon
        # watchdog still tracks link state and reports it through switch_liveness(), it just tells
        # nobody. `clock` is injected because every freshness decision in here is arithmetic on it,
        # and a test that has to sleep for fifteen seconds to check a fifteen-second timeout is a
        # test nobody will run.
        self._kernel = kernel_notifier
        self._clock = clock

        self.net = nx.DiGraph()
        self.switches = {} # dpid -> P4RuntimeClient
        self.dest_paths = {} # To match Ryu's format

        # --- Graph structure lock. [Co-developed with claude code -- Adam]
        #
        # `net` is written by the gRPC stream-receive threads (`handle_packet_in` -> `add_link`
        # when LLDP discovers a neighbour) and by startup (`add_switch`/`add_host`), while the
        # link watchdog thread reads the whole thing to recompute destination paths.
        #
        # The graph is append-only -- nothing anywhere calls `remove_node`/`remove_edge` -- so a
        # reader can never observe a deletion. What it *can* observe is an insertion partway
        # through its own traversal, and networkx traversals iterate the adjacency dicts
        # directly: `RuntimeError: dictionary changed size during iteration`. In
        # `push_destination_paths` that lands inside a `except Exception` whose job is to keep the
        # watchdog thread alive, so the failure mode is a silently skipped push -- exactly the
        # stale-paths window the push exists to close.
        #
        # Separate from `_liveness_lock`, and the two are never held at once (see
        # `push_destination_paths`): they guard unrelated state and nesting them would be an
        # ordering hazard for no gain.
        #
        # ⚠️ Scope, as of 2026-08-11. Taken by: the writers below, `push_destination_paths`, and
        # `calculate_all_paths` (which copies under it and then walks the copy).
        #
        # Still unlocked, deliberately and with different risk:
        #
        #   - `api_routes.py` — `render_links`, `render_hosts` and `render_destination_paths` all
        #     iterate `topology.net` straight off the HTTP thread. Same RuntimeError is possible,
        #     but uvicorn turns an exception in a handler into a 500 for that one request; it does
        #     not lose a thread. A caller retries and gets an answer.
        #   - `install_initial_routes` — reads `net.nodes[x]` / `net.edges[x, y]` one key at a time
        #     rather than iterating, and a single dict lookup is atomic under the GIL. It is the
        #     *iteration* that raises "dictionary changed size", which is why `calculate_all_paths`
        #     was the one that had to move and these did not.
        #
        # Separate from `_liveness_lock`, and the two are never held at once (see
        # `push_destination_paths`).
        self._net_lock = threading.RLock()

        # --- the priority each ipv4_lpm slot was last written with. [Co-developed with claude
        # code -- Adam] See slot_priority.py. Every ipv4_lpm write below holds its slot's lock
        # across the write and the record; the slot lock is taken BEFORE _net_lock, never while
        # holding it.
        self._slots = slot_priority.SlotPriorities()

        # --- What we have actually written to the switches. [Co-developed with claude code -- Adam]
        #
        # (dpid, dst_host_ip) -> out_port, recorded only when the write succeeded. This exists
        # because `net` and the rules in the switches are allowed to disagree, and until now
        # nothing noticed: routes are installed when a link is *discovered* and never again, so
        # after a link fails the graph grows a new shortest path that no switch has been told
        # about. Advertising that path told consumers a route existed when the packets were being
        # dropped. Guarded by _net_lock, which is an RLock, so the install path may hold it already.
        self._installed_routes = {}

        # [Co-developed with claude code -- Adam]
        # Switches startup did not push a pipeline to because this proxy never became primary
        # on them (or they did not answer). `install_initial_routes` writes no route to them,
        # and the three /stats/flowentry verbs answer 409 for them: an equal-election-id write
        # is accepted while the other controller is up, so a write would land in tables that
        # controller owns. Startup adds every switch that does not read as confirmed at its first
        # look, takes each one out when it confirms, and adds back every switch it refuses when it
        # classifies them; the ones that never confirm stay.
        # `readopt_switch` lets a switch back in once its pipeline push has succeeded. Guarded
        # by _net_lock.
        self._routes_withheld = set()

        # --- the durable half of the same question. [Co-developed with claude code -- Adam]
        #
        # KNOWN-ISSUES A-4c. `_installed_routes` above answers "where will a packet go", and it
        # dies with this process: a restart rebuilds it from whatever install_initial_routes
        # rewrites, which is the bring-up shortest path and not what was actually there. The
        # journal answers the other question -- "what was this proxy asked to do" -- and it is
        # the only place that answer can survive a restart, because nothing kernel-side keeps
        # one either (FlowRoutingManager holds no map of installed entries; DispatchOutcomeLog
        # discards a successful job's actions; m_cachedOpenFlowTables is replaced wholesale by
        # the poll every ~10 s).
        #
        # It also records what `_installed_routes` structurally cannot: 5-tuple rules, which are
        # excluded from that map on purpose (see route_flow) and therefore have no record
        # anywhere else in the system.
        #
        # Optional, and None in every existing construction site, so a manager built without one
        # behaves exactly as before. See rule_journal.py for why replay is a separate decision
        # from recording.
        self._journal = journal
        #: dpid -> the `ryu_rules_lost` record of the last pipeline push this proxy made to that
        #: switch (`close_ryu_generation`). Served per switch on GET /p4/switch_state, which the
        #: kernel reads once a second. [Co-developed with claude code -- Adam]
        self._ryu_rules_lost = {}
        #: dpid -> accepted writes since that switch's last pipeline push that the journal could
        #: not record. They make the next loss record's count incomplete. [Co-developed with
        #: claude code -- Adam]
        self._journal_write_failures = {}

        # --- Liveness evidence. [Co-developed with claude code -- Adam]
        #
        # Guarded by its own lock rather than sharing one with the graph: it is written by the LLDP
        # receive path and the probe thread, and read by an HTTP handler, and none of those should
        # wait on a BFS.
        #
        # monotonic() rather than time(): a wall-clock step (ntp, suspend/resume) would otherwise
        # make a switch look stale or impossibly fresh.
        self._liveness_lock = threading.Lock()

        #: dpid -> monotonic timestamp of the last CPU packet received *from* that switch. Proves
        #: its stream and CPU port are working.
        self._last_packet_in = {}

        #: dpid -> monotonic timestamp of the last LLDP beacon seen that *originated* from that
        #: dpid, wherever it was received. Proves it is forwarding, which the gRPC probe does not.
        self._last_lldp_from = {}

        #: dpid -> {"ok": bool, "detail": str, "at": monotonic}. Last probe result.
        self._last_probe = {}

        #: (src_dpid, src_port, dst_dpid, dst_port) -> {"at": monotonic, "down": bool, "acked": bool}
        #:
        #: [Co-developed with claude code -- Adam]
        #: One entry per *direction*, created the first time a beacon proves that direction carries
        #: frames. A link the proxy has never seen a beacon on is absent rather than down: the twin
        #: cannot distinguish "this link is broken" from "this link was already broken when I
        #: started", and claiming the former would be inventing evidence.
        #:
        #: `down` is what the watchdog believes; `acked` is whether the kernel has been told the
        #: current belief. Two fields rather than one because the report can fail -- a kernel that
        #: is restarting must not cost us the notification permanently, which is how a failed link
        #: would show as up for the rest of the run.
        self._link_beacons = {}

        self._liveness_thread = None
        self._liveness_running = False
        # Event rather than time.sleep so stop() returns promptly instead of after a whole interval.
        self._liveness_stop = threading.Event()

        self._lldp_thread = None
        self._lldp_running = False
        self._lldp_stop = threading.Event()

        self._link_watchdog_thread = None
        self._link_watchdog_running = False
        self._link_watchdog_stop = threading.Event()

        #: dpid -> ports facing another switch, read once from the topology file. See
        #: load_switch_link_ports. [Co-developed with claude code -- Adam]
        self._link_ports = load_switch_link_ports()
        self._link_ports_warned = False

        #: (src_dpid, src_port, dst_dpid, dst_port) directions entered from the package's
        #: topology rather than discovered. Empty on every fabric that
        #: runs LLDP. Guarded by _liveness_lock, like the beacon evidence it stands beside in
        #: `link_liveness`. [Co-developed with claude code -- Adam]
        self._declared_links = set()

        #: True on a fabric that skips
        #: install_initial_routes (startup sets it from `control_plane.skipped`): every route
        #: the control plane writes after that stops at the hosts attached to the switch it is
        #: written on. There are TWO writers left there, and both obey it: readopt's refill
        #: (install_initial_routes) and the A-4d restore of a withdrawn application rule
        #: (`_control_plane_port`).
        #: Before the declared links existed,
        #: `net` had no inter-switch edge on such a fabric and no other route was computable;
        #: with them, a shortest path can cross a switch whose table NDTwin may not write, and
        #: that is a path half-installed. False (every host, as before) everywhere else.
        #: [Co-developed with claude code -- Adam]
        self.routes_to_attached_hosts_only = False
        #: See the class attribute. [Co-developed with claude code -- Adam]
        self.destination_paths_unknown = False

        #: What `report_external_link_state` has been told, and what it
        #: did with it. Guarded by _liveness_lock. [Co-developed with claude code -- Adam]
        self._external_reports = {"received": 0, "routed_through_watchdog": 0,
                                  "recorded_only": 0, "last": None}

        #: Heartbeat link evidence and when it was last evaluated -- see the class attributes of the same names.
        #: [Co-developed with claude code -- Adam]
        self._link_evidence = None
        self._evidence_judged_at = None
        #: The last WATCHDOG_PASS_LOG passes: {start_mono, end_mono, down, up} on `self._clock`.
        #: Appended by the one watchdog thread, read (copied) by the HTTP thread.
        self._watchdog_passes = collections.deque(maxlen=WATCHDOG_PASS_LOG)

        # Serialises readopt_switch. Power operations are operator-paced, so contention is
        # not expected; the lock exists so that two concurrent readopts of the same dpid
        # cannot interleave their build/swap/stop sequences and leave a stopped client in
        # the switches map. [Co-developed with claude code -- Adam]
        self._readopt_lock = threading.Lock()

    def slot_priorities(self):
        """The slot-priority record; created on first use for managers built with `__new__`.

        [Co-developed with claude code -- Adam] For the reason the class attributes above give:
        a test double built without __init__ must not turn every route write into an
        AttributeError. Lazily, under a module lock, so two first writers share one record.
        """
        slots = self.__dict__.get("_slots")
        if slots is None:
            with _SLOTS_INIT_LOCK:
                slots = self.__dict__.get("_slots")
                if slots is None:
                    slots = self._slots = slot_priority.SlotPriorities()
        return slots

    def _write_slot(self, dpid, ipv4_dst, client, write, after):
        """
        Run one ipv4_lpm write and settle the slot's record from its outcome. Caller holds the
        slot's lock.

        [Co-developed with claude code -- Adam]
        `after` is what a confirmed write leaves in the slot (see SlotPriorities.settle). An
        exception out of `write` forgets the slot too -- `finally`, not `except`, so no path
        out of here leaves the old priority recorded against an entry that may have changed.
        """
        slots = self.slot_priorities()
        begun = slots.begin(client)
        accepted = False
        try:
            accepted = bool(write())
        finally:
            slots.settle(dpid, ipv4_dst, client, begun, accepted, after)
        return accepted

    def add_switch(self, dpid, client):
        if dpid not in self.switches:
            self.switches[dpid] = client
            with self._net_lock:
                self.net.add_node(dpid, type='switch')
            client.packet_in_callback = self.handle_packet_in

    def add_link(self, src_dpid, dst_dpid, src_port, dst_port):
        # Both directions under one acquisition: a reader that saw only the forward edge would
        # compute a path the reverse of which does not exist yet.
        with self._net_lock:
            self.net.add_edge(src_dpid, dst_dpid, port=src_port)
            self.net.add_edge(dst_dpid, src_dpid, port=dst_port)

    def add_host(self, ip, mac, switch_dpid, port):
        with self._net_lock:
            self.net.add_node(ip, type='host', mac=mac)
            self.net.add_edge(switch_dpid, ip, port=port)
            self.net.add_edge(ip, switch_dpid, port=0)

    def seed_declared_links(self, path=None):
        """
        Enter every inter-switch link the package topology declares into `net`. Returns how many
        directions were entered.

        [Co-developed with claude code -- Adam]
        On a fabric with a foreign switch there is no LLDP (the programs
        carry no controller header), so `net` never learned a single inter-switch edge,
        `render_links` served none, and the kernel's `updateLinks` never enabled one: a
        live run on 2026-09-19 had all eight of pod-topo's inter-switch directions at
        `is_enabled: false, is_up: false`. The package already carries the topology -- it is the
        model this proxy built its host table from -- so its cables are entered here, through
        `add_link`, the one entry point LLDP uses, and served like any discovered link.

        🔴 A DECLARATION, NOT A DETECTION. Three things this deliberately does NOT do:

          * tell the kernel anything. No `link_recovery_detected`, no `link_failure_detected`:
            a declared cable has not "just come back", and a recovery report for an edge the
            kernel holds declared-down would fight the kernel's own resurrection guard
            (`m_linkResurrectionDeclined`). The edges come up through the ordinary topology
            poll, which is how every LLDP-discovered edge comes up too;
          * enter `_link_beacons`. That map is beacon EVIDENCE, and the watchdog reads it; a
            declared link has none, and nothing on this fabric would ever refresh it;
          * claim failure detection. `is_up` on these edges means "the package says this cable
            exists". A cut is not noticed and not rerouted around -- `capabilities.reroute` is
            false on this fabric, and `link_liveness` marks every one `source: "declared"`.
            [Co-developed with claude code -- Adam] That holds
            until the root helper's heartbeat runs. Then `start_heartbeat_watchdog` judges these
            same directions, and an entry it has evidence for says `source: "heartbeat"`.

        A link whose far switch never connected (it is not a switch node in `net`) is skipped
        and counted: LLDP would never have discovered it either, and entering it would give
        `net` a node with no type, which path computation would route THROUGH.
        """
        links = load_switch_links(path)
        entered, skipped = 0, []
        for src, src_port, dst, dst_port in links:
            if not (self.net.nodes.get(src, {}).get("type") == "switch"
                    and self.net.nodes.get(dst, {}).get("type") == "switch"):
                skipped.append((src, src_port, dst, dst_port))
                continue
            self.add_link(src, dst, src_port, dst_port)
            with self._liveness_lock:
                for direction in ((src, src_port, dst, dst_port), (dst, dst_port, src, src_port)):
                    if direction not in self._declared_links:
                        self._declared_links.add(direction)
                        entered += 1
        if skipped:
            print(f"[TopologyManager] {len(skipped)} declared link direction(s) name a switch "
                  f"this proxy is not connected to and were not entered: {sorted(skipped)[:4]}")
        return entered

    def declared_links(self):
        """The directions `seed_declared_links` entered, sorted. [Co-developed with claude code
        -- Adam]"""
        with self._liveness_lock:
            return sorted(self._declared_links)

    def reroutable_down_endpoints(self):
        """
        The `(dpid, port)` down reports that justify moving traffic, as opposed to reporting it.

        [Co-developed with claude code -- Adam]
        Not the same set as `down_link_endpoints`, and deliberately so. That one answers "what
        should the twin stop claiming", where over-reporting is the safe direction. This one
        answers "what should we reprogram switches because of", where over-reacting moves traffic
        off links that are carrying it perfectly well.

        The difference is one measured failure mode. Taking a bmv2 interface down stalls that
        switch's entire packet-in path, so *every* link into it goes quiet at once and the
        watchdog reports them all: one real break produced five down directions, of which three
        were healthy links whose beacons simply had nowhere to be delivered. Rerouting on those
        three would have pulled traffic off working links, and put it back when the interface
        returned.

        The signature is distinguishable, because the two causes differ in what else is true:

          - a genuine single link failure leaves the switch's *other* inbound links beaconing;
          - a stalled CPU path silences all of them together, while the switch still answers
            P4Runtime -- `probe_ok` stayed true throughout the measurement.

        So an all-inbound-quiet switch that is still answering gRPC is treated as a switch-level
        symptom and its links are left in the routing graph. If it stops answering gRPC the switch
        really is gone, and its links are excluded like any other failure.

        **The amnesty is per link, not per switch**, because the switch that stalled is also the
        switch whose interface was taken down -- so the one genuinely broken link is always among
        the reports being forgiven, and forgiving it too would go on routing traffic into a link
        that is physically dead. The two are separable by the same asymmetry that defines the
        stall: a stalled CPU path stops the switch *receiving*, so only the inbound direction goes
        quiet and the outbound one keeps beaconing; a real break kills both directions. Checked
        against the five reports the measured fault produced -- the three false ones each had a
        live reverse, and both directions of the real break were down.

        An unknown reverse (never discovered) is treated as live, which keeps the conservative
        direction: this set decides what to reprogram, where doing nothing costs less than moving
        traffic off a link that was working.
        """
        with self._liveness_lock:
            down_links = {link for link, e in self._link_beacons.items() if e["down"]}
            inbound = {}
            for (src, src_port, dst, dst_port) in self._link_beacons:
                inbound.setdefault(dst, set()).add((src, src_port, dst, dst_port))
            probe_ok = {dpid: (p or {}).get("ok") for dpid, p in self._last_probe.items()}

        suspect = set()
        for dpid, links in inbound.items():
            if links and all(link in down_links for link in links) and probe_ok.get(dpid) is True:
                suspect.add(dpid)

        reroutable = set()
        for (src, src_port, dst, dst_port) in down_links:
            if dst in suspect and (dst, dst_port, src, src_port) not in down_links:
                continue  # inbound-only silence at a stalled switch: the link itself is fine
            reroutable.add((src, src_port))
        return reroutable

    def calculate_all_paths(self, exclude_endpoints=()):
        """
        Calculates all-pairs shortest paths using BFS.

        [Co-developed with claude code -- Adam]
        `exclude_endpoints` -- `(dpid, port)` sources whose link must not be used -- exists because
        this feeds `install_initial_routes`, and it used to search the whole graph including links
        the watchdog had already reported down. That is why calling the installer after a failure
        would have changed nothing: it recomputed the identical route, straight back into the dead
        link.

        Walks a snapshot, not the live graph, for the reason `push_destination_paths` does: this
        runs on a *gRPC receive thread*. `handle_packet_in` discovers a link, calls `add_link`, then
        calls `install_initial_routes` -- which lands here -- while the other switches' receive
        threads are calling `add_link` of their own. A concurrent insert during the traversal raises
        `RuntimeError: dictionary changed size during iteration`, and `_stream_receiver` only
        catches `grpc.RpcError`, so the exception escapes and that switch's receive thread is gone
        for the rest of the run.

        What made it worth fixing over any other race is how it fails. The dead thread stops
        delivering packet-ins, so every inbound link into that switch goes quiet at once while the
        switch keeps answering P4Runtime -- which is exactly the signature `reroutable_down_endpoints`
        forgives. The watchdog would decline to reroute and the twin would report stale state
        indefinitely, with nothing logged. The suppression built for a bmv2 measurement artefact was
        also, silently, hiding this.
        """
        paths_dict = {}

        # Copied under the lock, then released: the traversal below is pure CPU over a frozen
        # structure, and `install_initial_routes` follows it with up to 40 blocking gRPC writes
        # that must not be holding the graph lock while they wait.
        with self._net_lock:
            search = self.net.copy()

        nodes = list(search.nodes())
        drop = ryu_topology.down_edges(search, exclude_endpoints)
        if drop:
            search = nx.restricted_view(search, [], drop)

        # [Co-developed with claude code -- Adam]
        # 🔴 This used to be `nx.shortest_path` per pair, which is BFS, which breaks an
        # equal-length tie by neighbour iteration order -- i.e. by `add_link` insertion order,
        # i.e. by LLDP packet-in arrival across the ten receive threads named above. On the
        # shipped 4-host P4 fabric that is an eight-way tie for h3 -> h1, and eight bring-ups of
        # one command produced four different fabric-wide routing tables and five different
        # published utilisations for the s3-s7 link (2026-09-03). `canonical_paths_to`
        # ranks the equal-distance candidates by a fixed digest of (destination, here, candidate)
        # instead: same edge set, same answer, whatever order it arrived in. See the block above
        # `_node_token` in ryu_topology for why the key is destination-keyed and hashed rather
        # than lowest-dpid-wins.
        #
        # One distance sweep per destination now serves every source, so this also stops being
        # a quadratic number of full searches.
        for dst in nodes:
            paths_dict[dst] = {
                src: {"path": path, "length": len(path) - 1}
                for src, path in ryu_topology.canonical_paths_to(search, dst).items()
            }

        self.dest_paths = paths_dict
        return self.dest_paths

    def get_all_destination_paths_formatted(self):
        """Formats exactly like intelligent_router.py for NDTwin compatibility"""
        data = []
        for node, paths in self.dest_paths.items():
            if type(node) == str:
                formatted_node = node
            else:
                formatted_node = str(node)
                
            # format the keys of paths (the source nodes) to string if they are DPIDs
            formatted_paths = {}
            for src, path_info in paths.items():
                if type(src) == str:
                    formatted_src = src
                else:
                    formatted_src = str(src)
                formatted_paths[formatted_src] = path_info
                
            data.append({"node": formatted_node, "paths": formatted_paths})
        return data

    def route_flow(self, dpid, match_dict, actions_dict, priority=None):
        """
        Translates OpenFlow match/actions into P4 Client commands.
        Called when NDTwin POSTs to /stats/flowentry/add

        [Co-developed with claude code -- Adam]
        The body's `priority` and `idle_timeout` never reach here, and the source review of
        2026-08-17 settled why neither is a defect -- written down because "silently
        ignored" reads like one:

        `priority` is not expressible. ipv4_lpm is a single-key LPM table holding one entry
        per destination, and P4Runtime gives priority only to ternary and range matches; the
        prefix length is the entire tiebreak. delete_flow_entry's docstring depends on the
        same fact. The consequence is a real asymmetry worth knowing: under OVS a TE
        migration at priority 100 *layers over* the default rule at 10, while here it
        *replaces* the destination's only entry.

        That replacement is what makes the withdrawal asymmetric too, and this docstring used
        to stop one sentence short of saying so (doc/FIXED-ISSUES.md A-4d): the control plane's
        route is gone the moment this write lands, so a plain delete afterwards left the
        destination with no entry at all rather than back where it started. unroute_flow now
        restores it instead of removing it; the restore is recomputed from dest_paths, not
        remembered from here, so nothing on this path has to be snapshotted.

        `idle_timeout` has no producer. The kernel omits the field for 0 and -1
        (HttpRoutingStrategyBase.cpp:409), the TE app's live path sends no timeout key at all
        and its disabled path sends 0, and the OVS control plane never sets one either -- so
        nothing in this system asks for ageing in either fabric. Honouring it would mean
        annotating ipv4_lpm in ndtwin_switch.p4 (all ten tables compile with
        support_timeout: false), recompiling, re-pushing every pipeline, and handling
        P4Runtime IdleTimeoutNotification here, because P4Runtime notifies the controller
        rather than deleting the entry the way OpenFlow does.

        Either way a /32 migration written through this method survives only until the next link
        transition or discovery that runs install_initial_routes, which rewrites every
        (switch, host) /32 entry. On a routes_to_attached_hosts_only fabric a link transition does
        not run it (the transition is reported and not rerouted), so the /32 stays until it is
        written again. A prefix rule (a.b.c.d/len, len 1-31) is not rewritten by
        that refill, which writes /32 host routes only: it stays until it is deleted or its
        switch is re-pushed (readopt). Anything built on top of "the rule stays until it ages
        out" needs both facts first.
        """
        if dpid not in self.switches:
            print(f"[TopologyManager] Switch {dpid} not found for routing!")
            # [Co-developed with claude code -- Adam] FIXED-ISSUES C-6: see FlowRequestUnusable.
            raise FlowRequestUnusable(
                404, "unknown switch",
                f"switch {dpid} is not connected to the proxy; nothing was written")
        self._refuse_withheld(dpid, "written")  # [Co-developed with claude code -- Adam]
            
        client = self.switches[dpid]

        # [Co-developed with claude code -- Adam] Refuse what ipv4_lpm cannot express; see
        # UnsupportedMatchError above for what silently dropping these actually did.
        bad = unsupported_match_fields(match_dict)
        if bad:
            print(f"[TopologyManager] Refusing rule for DPID {dpid}: "
                  f"neither table can honour {bad}")
            raise UnsupportedMatchError(bad)

        # The field names are expressible; the values behind them still have to be encodable.
        # Before this, a CIDR destination reached inet_aton and left as a 500 (B-2c).
        # [Co-developed with claude code -- Adam]
        check_match_values(match_dict, "installed")
        match_dict = canonical_destination(match_dict)

        # Parse match (OpenFlow JSON)
        # NDTwin sends: {"dl_type": 2048, "nw_dst": "10.0.0.1"}
        ipv4_dst = match_dict.get("nw_dst") or match_dict.get("ipv4_dst")

        # Parse actions
        # NDTwin sends: [{"type": "OUTPUT", "port": 1}]
        # [Co-developed with claude code -- Adam] The port is an int from 0 to 511 or a 400.
        out_port = checked_output_port(actions_dict, "written")

        if out_port is None:
            # [Co-developed with claude code -- Adam]
            # FIXED-ISSUES A-4g. OpenFlow reads an empty action list as "drop", and BLOCK_HOST
            # sends exactly that (match on ipv4_src, `actions: []`). This returned False for it,
            # so the block never reached the switch. On flow_5tuple, which lists drop() among its
            # actions and is applied before ipv4_lpm, it is now a drop rule. On ipv4_lpm it stays
            # refused: a destination-only drop would replace the destination's route (its one
            # entry), which is not what a drop rule means on OVS, where it layers over the route.
            if not actions_dict and needs_five_tuple(match_dict):
                keys = five_tuple_keys(match_dict)
                prio = p4_priority(priority)
                print(f"[TopologyManager] Pushing 5-tuple drop rule to DPID {dpid} "
                      f"prio={prio} keys={sorted(keys)}")
                return self._note_in_journal(
                    "install", dpid, match_dict, actions_dict, priority,
                    bool(client.insert_5tuple_drop(keys, prio, writer=WRITER_API)))
            print("[TopologyManager] No OUTPUT action found")
            # [Co-developed with claude code -- Adam] FIXED-ISSUES C-6: see FlowRequestUnusable.
            raise FlowRequestUnusable(
                501, "actions not supported",
                "this install has no OUTPUT action. On a P4/bmv2 data plane an empty action "
                "list (a drop) is honoured only on a match naming more than a destination "
                "(flow_5tuple); a destination-only drop, or any action other than OUTPUT, has "
                "no translation here. Nothing was written")

        # ---- the 5-tuple branch -----------------------------------------------------------
        # [Co-developed with claude code -- Adam]
        # A match naming anything beyond the destination goes to flow_5tuple, which sits in
        # front of ipv4_lpm and has real priority. Note this is NOT recorded in
        # _installed_routes: that map is keyed (dpid, ipv4_dst) and answers "which port does
        # this switch use for this destination", which a 5-tuple rule does not have a
        # single-valued answer to -- two rules can send the same destination different ways on
        # different L4 ports. Writing one in would make render_destination_paths confidently
        # wrong rather than silent, and silent is the honest state until the renderer grows a
        # notion of finer-grained rules.
        if needs_five_tuple(match_dict):
            keys = five_tuple_keys(match_dict)
            prio = p4_priority(priority)
            next_hop_mac = "00:00:00:00:00:00"
            if ipv4_dst and ipv4_dst in self.net.nodes:
                next_hop_mac = self.net.nodes[ipv4_dst].get("mac", "00:00:00:00:00:00")
            print(f"[TopologyManager] Pushing 5-tuple rule to DPID {dpid} "
                  f"prio={prio} keys={sorted(keys)} -> port {out_port}")
            # Journalled even though _installed_routes deliberately is not written here: this
            # is the rule class with no record anywhere else, so it is the one a restart loses
            # irrecoverably. [Co-developed with claude code -- Adam]
            return self._note_in_journal(
                "install", dpid, match_dict, actions_dict, priority,
                bool(client.insert_5tuple_rule(keys, prio, next_hop_mac, out_port,
                                               writer=WRITER_API)))

        if not ipv4_dst:
            print("[TopologyManager] Unsupported match criteria (needs nw_dst)")
            # [Co-developed with claude code -- Adam] FIXED-ISSUES C-6: see FlowRequestUnusable.
            raise FlowRequestUnusable(
                400, "unsupported match",
                "the match names no destination (nw_dst / ipv4_dst) and no other field a "
                "5-tuple rule keys on, so neither table can hold it. Nothing was written")
            
        # For a full implementation, we need to know the destination MAC if routing to a host.
        # NDTwin OF rules just output to a port. In P4 we require next_hop_mac.
        # [Co-developed with claude code -- Adam] `ipv4_dst` is now the route key (a bare
        # address for /32, "network/len" otherwise); see _route_target for the MAC.
        address, prefix_len, next_hop_mac = self._route_target(dpid, ipv4_dst, out_port)

        # Push rule via P4 client
        print(f"[TopologyManager] Pushing P4 rule to DPID {dpid}: {address}/{prefix_len} -> Port {out_port} (MAC: {next_hop_mac})")
        # [Co-developed with claude code -- Adam]
        # Was `insert_ipv4_route(...)` followed by an unconditional `return True`, so the
        # REST layer answered {"status":"success"} even when the gRPC write was rejected or
        # the switch was unreachable. Return what actually happened.
        # [Co-developed with claude code -- Adam] The slot now holds the application's entry,
        # at the priority it asked for (decided 2026-10-16): a later modify must name that one.
        with self.slot_priorities().lock(dpid, ipv4_dst):
            # [Co-developed with claude code -- Adam] The client is looked up under the slot lock,
            # not before it: a readopt that swapped the client in between would have this write
            # land through, and be dated on, a client nobody reads any more.
            client = self.switches[dpid]
            success = self._write_slot(
                dpid, ipv4_dst, client,
                lambda: client.insert_ipv4_route(address, prefix_len, next_hop_mac, out_port,
                                                 writer=WRITER_API),
                slot_priority.install_priority(priority))
            if success:
                # [Co-developed with claude code -- Adam]
                # `_installed_routes` had exactly one writer before this: install_initial_routes.
                # Traffic-Engineering and Energy-Saving both reroute through this endpoint --
                # /stats/flowentry/add -- and every one of those rewrites was invisible to the
                # map, so render_destination_paths kept reporting the *old* hop the switch no
                # longer had. This is the same lie decision B (installed_routes existing at all)
                # was written to stop, walking back in through the REST door instead of the
                # watchdog.
                with self._net_lock:
                    self._installed_routes[(dpid, ipv4_dst)] = out_port
        return self._note_in_journal("install", dpid, match_dict, actions_dict, priority,
                                     success)

    def _note_in_journal(self, op, dpid, match_dict, actions, priority, accepted):
        """
        Record one write, but only if the switch took it.

        [Co-developed with claude code -- Adam]
        KNOWN-ISSUES A-4c. `accepted` is passed in rather than checked by the caller so that
        every one of the six success paths -- three verbs times the ipv4_lpm and flow_5tuple
        branches -- goes through the same gate. Recording a refused write would put a rule in
        the journal that was never installed, and a replay would then create one that never
        existed; that is the same defect as insert_ipv4_route returning None for a rejected
        write and every consumer being told the route existed.

        Never raises. The journal is a record of routing, not a precondition for it: a full
        disk must not stop the fabric forwarding. RuleJournal.record already returns False
        instead of raising, and this second belt exists so a future journal implementation
        cannot turn a logging failure into an outage.
        """
        if not accepted or self._journal is None:
            return accepted
        try:
            # The cookie of the client that took the write: which fabric generation's tables
            # the rule went into, so a later push can tell whether it wiped this rule. And the
            # switch entry it touched, which is what the loss fold keys on.
            # [Co-developed with claude code -- Adam]
            recorded = self._journal.record(op=op, dpid=dpid, match=match_dict, actions=actions,
                                 priority=priority,
                                 cookie=getattr(self.switches.get(dpid), "pipeline_cookie",
                                                None),
                                 rule=_journal_rule(match_dict, priority))
            detail = "the journal refused the write"
        except Exception as exc:  # noqa: BLE001 -- see the docstring
            recorded = False
            detail = f"{type(exc).__name__}: {exc}"
        if recorded is False:
            # Counted, so the next pipeline push's loss record says its count may be short.
            # [Co-developed with claude code -- Adam]
            self._journal_write_failures[dpid] = self._journal_write_failures.get(dpid, 0) + 1
            print(f"[TopologyManager] WARN: could not journal the {op} on DPID {dpid} "
                  f"({detail}); the rule IS on the switch, and the next pipeline push that "
                  f"wipes it will report its count as incomplete")
        return accepted

    def close_ryu_generation(self, dpid, wiped_cookie, cause, client, push_failed=False,
                             cookie_unknown=None):
        """
        Record what a pipeline push of `dpid` just discarded of the Ryu-path rules, loudly.

        [Co-developed with claude code -- Adam]
        KNOWN-ISSUES A-4c. Called right after each pipeline push this proxy makes -- startup's
        push loop and `readopt_switch` -- with the cookie the switch's tables were under BEFORE
        the push (readopt passes a tuple: that cookie and its old client's, each folded). The
        journal folds those generations' writes (`RuleJournal.wiped`), and the
        result becomes this switch's `ryu_rules_lost` on GET /p4/switch_state, which the kernel
        reads once a second, logs, and copies onto its graph. Nothing is written back to the
        switch: a journal holds requests and not their reasons, and a replayed
        traffic-engineering detour is a path nobody wants any more.

        The count is null (unknown) in two cases, each with its reason in `count_unknown`:
        `push_failed` (the push raised, and a refused or interrupted push may still have emptied
        the tables; the switch is not marked, so the next push counts these again), and
        `cookie_unknown` (the switch could not say which generation it held before the push --
        anything but a fresh bmv2's FAILED_PRECONDITION -- so which rules it held is unknown).

        `id` is the client's `table_generation`, the token that changed with this very push.
        Returns the record, or None when this manager has no journal to read.
        """
        if self._journal is None:
            return None
        lost, unreadable = self._journal.wiped(dpid, wiped_cookie, cause, mark=not push_failed)
        failures = (self._journal_write_failures.get(dpid, 0) if push_failed
                    else self._journal_write_failures.pop(dpid, 0))
        reason = None
        if push_failed:
            reason = ("the pipeline push raised, and a push that fails may still have emptied "
                      "the switch's tables; `rules` are the ones the journal says were on it")
        elif cookie_unknown:
            reason = (f"the switch did not say which fabric generation it held before the push "
                      f"({cookie_unknown}), so which of the journal's rules it held is unknown")
        record_id = (getattr(client, "table_generation", None)
                     or boot_identity.new_table_generation())
        record = rule_journal.loss_record(lost, unreadable, cause, record_id,
                                          count_known=reason is None, unknown_reason=reason,
                                          write_failures=failures)
        self._ryu_rules_lost[dpid] = record
        if record["count"] is None or record["count"] or unreadable or failures:
            shown = "an unknown number of" if record["count"] is None else record["count"]
            print(f"[TopologyManager] 🔴 DPID {dpid}: the pipeline push ({cause}) discarded "
                  f"{shown} rule(s) installed through the Ryu-compatible API "
                  f"({unreadable} journal line(s) unreadable, {failures} write(s) not "
                  f"journaled). They were NOT replayed; the apps that installed them must "
                  f"resend them. GET /p4/switch_state ryu_rules_lost {record_id}")
        return record

    def _route_target(self, dpid, route_key, out_port):
        """
        (address, prefix length, next-hop MAC) for an ipv4_lpm write of `route_key` out of
        `out_port` on `dpid`.

        [Co-developed with claude code -- Adam] A /32 is unchanged: the
        destination host's MAC when the destination is a node, zero otherwise -- what every
        write wrote before prefixes. A prefix names no single host, so it takes the MAC of the
        host behind `out_port` on this switch when there is one (the one host that port
        reaches) and zero otherwise; ipv4_forward rewrites the destination MAC, so a zero MAC
        on a transit hop is replaced by the next switch's own entry, as for any non-host /32.
        """
        address, prefix_len = slot_priority.split_route_key(route_key)
        zero = "00:00:00:00:00:00"
        if prefix_len == slot_priority.MAX_PREFIX_LEN:
            mac = zero
            if route_key in self.net.nodes:
                mac = self.net.nodes[route_key].get("mac", zero)
            return address, prefix_len, mac
        with self._net_lock:
            for neighbour in self.net.successors(dpid) if dpid in self.net else ():
                if (self.net.edges[dpid, neighbour].get("port") == out_port
                        and self.net.nodes[neighbour].get("type") == "host"):
                    return address, prefix_len, self.net.nodes[neighbour].get("mac", zero)
        return address, prefix_len, zero

    def _control_plane_port(self, dpid, ipv4_dst):
        """
        The port `install_initial_routes` would write for this (switch, destination) right now,
        or None if the control plane has no route to it.

        [Co-developed with claude code -- Adam]
        The same three lookups install_initial_routes makes -- the destination's path from this
        switch, the next node on it, that edge's port -- so a restore cannot diverge from the
        route the control plane would install a moment later on any link transition.

        Reads `dest_paths` as it stands rather than recalculating. `calculate_all_paths`
        reassigns `self.dest_paths` as a side effect, and a delete is the wrong place to move
        global state; the map is refreshed on discovery and on every link transition, and a
        transition rewrites this entry anyway, so there is no window in which it is stale in a
        way that matters.

        None is a real answer, not a failure: a destination the fabric cannot currently reach,
        or one the control plane never routed at all (an address outside the topology, which is
        the only kind of rule that is purely an application's own).
        """
        with self._net_lock:
            info = (self.dest_paths.get(ipv4_dst) or {}).get(dpid)
            if not info:
                return None
            path = info.get("path") or []
            try:
                next_node = path[path.index(dpid) + 1]
            except (ValueError, IndexError):
                return None
            if self.routes_to_attached_hosts_only and next_node != ipv4_dst:
                # The path crosses another switch on a fabric that skips its routes: the
                # control plane would not write it (install_initial_routes skips it the same
                # way), so there is nothing to hand the slot back to -- the withdrawal is a
                # removal. [Co-developed with claude code -- Adam]
                return None
            try:
                return self.net.edges[dpid, next_node]["port"]
            except KeyError:
                return None

    def unroute_flow(self, dpid, match_dict, priority=None):
        if dpid not in self.switches:
            # [Co-developed with claude code -- Adam] FIXED-ISSUES C-6: see FlowRequestUnusable.
            raise FlowRequestUnusable(
                404, "unknown switch",
                f"switch {dpid} is not connected to the proxy; nothing was deleted")
        self._refuse_withheld(dpid, "deleted")  # [Co-developed with claude code -- Adam]

        # [Co-developed with claude code -- Adam] As route_flow: a delete whose match names
        # fields we ignored would remove a broader rule than the caller asked to remove, which
        # is worse than refusing.
        bad = unsupported_match_fields(match_dict)
        if bad:
            print(f"[TopologyManager] Refusing delete for DPID {dpid}: "
                  f"neither table can honour {bad}")
            raise UnsupportedMatchError(bad)

        # [Co-developed with claude code -- Adam] As route_flow: delete_ipv4_route reaches the
        # same inet_aton, so the same value was the same 500 on the way out.
        check_match_values(match_dict, "deleted")
        match_dict = canonical_destination(match_dict)

        client = self.switches[dpid]
        ipv4_dst = match_dict.get("nw_dst") or match_dict.get("ipv4_dst")

        # [Co-developed with claude code -- Adam]
        # The priority is part of a ternary entry's identity, so a delete that omits it removes
        # nothing and reports success -- the same shape as the OVS-side defect where
        # modify_flow_entry ignored priority and edited someone else's rule. The caller must
        # send the priority it installed with; p4_priority maps both through the same shift, so
        # a delete matching the install's OpenFlow priority hits the same entry.
        if needs_five_tuple(match_dict):
            keys = five_tuple_keys(match_dict)
            prio = p4_priority(priority)
            print(f"[TopologyManager] Deleting 5-tuple rule on DPID {dpid} "
                  f"prio={prio} keys={sorted(keys)}")
            return self._note_in_journal("delete", dpid, match_dict, [], priority,
                                         bool(client.delete_5tuple_rule(keys, prio)))

        if not ipv4_dst:
            # [Co-developed with claude code -- Adam] FIXED-ISSUES C-6: the wildcard half of a
            # non-strict delete is refused on purpose (delete_flow_entry's docstring), and that is
            # the request's shape, not the switch's verdict.
            raise FlowRequestUnusable(
                400, "unsupported match",
                "the match names no destination (nw_dst / ipv4_dst) and no other field a "
                "5-tuple rule keys on; a delete that would clear the table is refused. Nothing "
                "was deleted")
            
        # ---- give the slot back to the control plane, do not empty it -----------------------
        # [Co-developed with claude code -- Adam]
        # doc/FIXED-ISSUES.md A-4d. ipv4_lpm holds one entry per destination, and route_flow
        # writes the same dst/32 key install_initial_routes does -- so an application's rule
        # does not sit on top of the control plane's route, it *replaces* it, through
        # insert_ipv4_route's MODIFY fallback. Deleting it therefore removed the destination's
        # only entry, the table missed to its send_to_cpu() default, handle_packet_in dropped
        # everything that was not LLDP, and the destination measured 0 MB with 100% ping loss.
        #
        # The same two calls are safe under OVS because a migration at priority 100 layers over
        # the router's rule at priority 10 and deleting the top one uncovers the one underneath.
        # A single-key LPM table has no underneath. The equivalent is to put back what the
        # control plane would have there, which is what a delete on OVS effectively leaves.
        #
        # Restoring through insert_ipv4_route rather than delete-then-insert is the point, not a
        # shortcut: the entry exists, so that call is refused as a duplicate and lands as an
        # in-place MODIFY. A DELETE followed by an INSERT reaches the same final state and
        # black-holes the destination for the width of the gap -- the same failure, briefly.
        # [Co-developed with claude code -- Adam] One slot step: the restore puts a
        # control-plane entry back (recorded at CONTROL_PLANE_ROUTE_PRIORITY, as the refill's),
        # a removal leaves nothing to record.
        #
        # [Co-developed with claude code -- Adam] A prefix route (2026-10-23) is never the
        # control plane's -- install_initial_routes writes one /32 per host -- so its slot has
        # nothing to hand back and the withdrawal is a removal. The host routes inside the
        # prefix are separate entries and are not touched.
        address, prefix_len = slot_priority.split_route_key(ipv4_dst)
        with self.slot_priorities().lock(dpid, ipv4_dst):
            # Under the slot lock, as in route_flow. [Co-developed with claude code -- Adam]
            client = self.switches[dpid]
            restore_port = (self._control_plane_port(dpid, ipv4_dst)
                            if prefix_len == slot_priority.MAX_PREFIX_LEN else None)
            if restore_port is not None:
                _addr, _len, next_hop_mac = self._route_target(dpid, ipv4_dst, restore_port)
                print(f"[TopologyManager] Withdrawing rule for {ipv4_dst} on DPID {dpid}: "
                      f"restoring control-plane route -> port {restore_port}")
                success = self._write_slot(
                    dpid, ipv4_dst, client,
                    lambda: client.insert_ipv4_route(address, prefix_len, next_hop_mac,
                                                     restore_port,
                                                     writer=WRITER_CONTROL_PLANE),
                    CONTROL_PLANE_ROUTE_PRIORITY)
                if success:
                    with self._net_lock:
                        self._installed_routes[(dpid, ipv4_dst)] = restore_port
                # A refused restore leaves the caller's own rule in the switch, so the delete did
                # not happen and must not be reported as though it had. A restore that went in is
                # journaled like the removal below: without it the install it undid would be
                # reported as lost by the next pipeline push. [Co-developed with claude code --
                # Adam]
                return self._note_in_journal("delete", dpid, match_dict, [], priority, success)

            # No control-plane route to hand the slot back to -- the destination is unreachable
            # in the current graph, or was never one this fabric routes. Removal is the honest
            # outcome. [Co-developed with claude code -- Adam] -- as above: report the real
            # outcome.
            success = self._write_slot(dpid, ipv4_dst, client,
                                       lambda: client.delete_ipv4_route(address, prefix_len),
                                       None)
            if success:
                # Withdraw the record along with the rule. Left in place, the twin would keep
                # advertising a route to a destination the switch no longer has one for at all
                # -- worse than the stale-port case route_flow's write closes, because there is
                # nothing left on the switch for the packet to reach.
                with self._net_lock:
                    self._installed_routes.pop((dpid, ipv4_dst), None)
        # Journalled: without the delete, a replay resurrects a rule that was deliberately
        # removed -- which is one of the three things a restart already does today.
        # [Co-developed with claude code -- Adam]
        return self._note_in_journal("delete", dpid, match_dict, [], priority, success)

    def modify_flow(self, dpid, match_dict, actions_dict, priority=None):
        if dpid not in self.switches:
            # [Co-developed with claude code -- Adam] FIXED-ISSUES C-6: see FlowRequestUnusable.
            raise FlowRequestUnusable(
                404, "unknown switch",
                f"switch {dpid} is not connected to the proxy; nothing was modified")
        self._refuse_withheld(dpid, "modified")  # [Co-developed with claude code -- Adam]

        # [Co-developed with claude code -- Adam] As route_flow.
        bad = unsupported_match_fields(match_dict)
        if bad:
            print(f"[TopologyManager] Refusing modify for DPID {dpid}: "
                  f"neither table can honour {bad}")
            raise UnsupportedMatchError(bad)

        # [Co-developed with claude code -- Adam] As route_flow.
        check_match_values(match_dict, "modified")
        match_dict = canonical_destination(match_dict)

        client = self.switches[dpid]
        ipv4_dst = match_dict.get("nw_dst") or match_dict.get("ipv4_dst")

        # [Co-developed with claude code -- Adam] As route_flow: an int from 0 to 511 or a 400.
        out_port = checked_output_port(actions_dict, "modified")

        if out_port is None:
            # [Co-developed with claude code -- Adam] FIXED-ISSUES C-6: see FlowRequestUnusable.
            raise FlowRequestUnusable(
                501, "actions not supported",
                "this modify has no OUTPUT action. On a P4/bmv2 data plane a modify can only "
                "rewrite a forwarding entry's port; nothing was modified")

        # As unroute_flow: on a ternary table the priority identifies the entry. A modify with
        # the wrong one edits nothing and says it worked. [Co-developed with claude code -- Adam]
        if needs_five_tuple(match_dict):
            keys = five_tuple_keys(match_dict)
            prio = p4_priority(priority)
            next_hop_mac = "00:00:00:00:00:00"
            if ipv4_dst and ipv4_dst in self.net.nodes:
                next_hop_mac = self.net.nodes[ipv4_dst].get("mac", "00:00:00:00:00:00")
            return self._note_in_journal(
                "modify", dpid, match_dict, actions_dict, priority,
                bool(client.modify_5tuple_rule(keys, prio, next_hop_mac, out_port,
                                               writer=WRITER_API)))

        if not ipv4_dst:
            # [Co-developed with claude code -- Adam] FIXED-ISSUES C-6: see FlowRequestUnusable.
            raise FlowRequestUnusable(
                400, "unsupported match",
                "the match names no destination (nw_dst / ipv4_dst) and no other field a "
                "5-tuple rule keys on, so neither table can hold it. Nothing was modified")

        # [Co-developed with claude code -- Adam] The route key, as in route_flow.
        address, prefix_len, next_hop_mac = self._route_target(dpid, ipv4_dst, out_port)

        # ---- a named priority must be the one the slot holds -------------------------------
        # [Co-developed with claude code -- Adam] Decided 2026-10-16, amending
        # the 2026-09-03 decision for one case. ipv4_lpm has no priority column, so a named
        # priority can only name the entry in this slot if it is the priority that entry was
        # written with: CONTROL_PLANE_ROUTE_PRIORITY for the proxy's own route (what TE and ESA
        # modify, as they modify Ryu's priority-10 route on OVS), or an install's own. Anything
        # else -- no record, a forgotten one, another value -- is SlotPriorityNotHeld (501) and
        # nothing is written. The check and the write are one step under the slot's lock.
        #
        # Order: the request's own faults are already answered (400, above); then the switch's
        # own refusals, which hold whatever priority is named -- read-only (409) and no route
        # binding (501 with a `reason`) -- and only then the priority. A read-only or foreign
        # switch never has a record, and "priority not held" would name the wrong fault there.
        named = named_priority(priority)
        slots = self.slot_priorities()
        with slots.lock(dpid, ipv4_dst):
            # Under the slot lock, as in route_flow. [Co-developed with claude code -- Adam]
            client = self.switches[dpid]
            if named is not None:
                check = getattr(client, "check_route_write", None)
                if check is not None:
                    check("an ipv4_lpm route modify")
                held = slots.held(dpid, ipv4_dst, client)
                if held != named:
                    raise SlotPriorityNotHeld(dpid, ipv4_dst, named, held)
            success = self._write_slot(
                dpid, ipv4_dst, client,
                lambda: client.modify_ipv4_route(address, prefix_len, next_hop_mac, out_port,
                                                 writer=WRITER_API),
                slot_priority.KEEP)
            if success:
                # As route_flow: the port just changed, so the record has to move with it or a
                # renderer reading _installed_routes sends packets down the pre-modify hop.
                with self._net_lock:
                    self._installed_routes[(dpid, ipv4_dst)] = out_port
        return self._note_in_journal("modify", dpid, match_dict, actions_dict, priority,
                                     success)

    # [Co-developed with claude code -- Adam]
    def withhold_routes(self, dpid):
        """Keep route writes (install_initial_routes, /stats/flowentry/*) off `dpid`.

        For a switch startup did not push to; `release_routes` or a successful
        `readopt_switch` lets it back in. Startup also calls it for every switch that does not
        read as confirmed at its first look (before the wait), and again for every switch it
        refuses when it classifies them."""
        with self._net_lock:
            self._routes_withheld.add(dpid)

    # [Co-developed with claude code -- Adam]
    def release_routes(self, dpid):
        """Let route writes reach `dpid` again. Idempotent."""
        with self._net_lock:
            self._routes_withheld.discard(dpid)

    # [Co-developed with claude code -- Adam]
    def routes_withheld(self):
        """The switches route writes are kept off, sorted."""
        with self._net_lock:
            return sorted(self._routes_withheld)

    # [Co-developed with claude code -- Adam]
    def _refuse_withheld(self, dpid, what):
        """Raise the 409 a flow write to a withheld switch answers with. Nothing is written."""
        # One set lookup (atomic under the GIL); getattr because some unit tests build the
        # manager without __init__.
        if dpid in getattr(self, "_routes_withheld", ()):
            raise FlowRequestUnusable(
                409, "switch not primary",
                f"switch {dpid} was not given a pipeline at proxy start because this proxy is "
                f"not primary on it (another controller holds it, or it did not answer); "
                f"POST /p4/readopt/{dpid} once no other controller holds the switch and this "
                f"proxy's own stream to it has ended, or restart the proxy. Nothing was {what}")

# Developed in collaboration with Gemini 3.1 Pro.
    def install_initial_routes(self, only_dpid=None):
        """
        Installs routing rules in all switches for all hosts, avoiding links believed down.

        [Co-developed with claude code -- Adam]
        Called on discovery and, since failover, on a link transition. A destination that has no
        route at all once the failed links are excluded is simply not written: the switch keeps
        the rule it already has, so traffic for it continues into the dead link and starts working
        again by itself when the link returns. Deleting the rule instead would make the drop
        explicit at the switch, but it needs a reinstall on recovery, and the twin already reports
        the loss honestly -- `render_destination_paths` withdraws any path whose installed route
        is broken.

        `only_dpid` restricts the writes to one switch, for `readopt_switch`: a freshly
        restarted bmv2 has empty tables, and rewriting the other nine switches' rules along
        with it would be forty gRPC round trips to say what those switches already know.
        Returns `(accepted, attempted)`: accepted alone cannot distinguish "nothing was
        routable" (honest, the watchdog reinstalls later) from "the switch refused every
        write" (its tables stay empty and nothing schedules a refill) -- readopt needs the
        difference (live 2026-08-13).
        """
        self.calculate_all_paths(self.reroutable_down_endpoints())
        print("[TopologyManager] Installing initial routes proactively...")
        installed = 0
        attempted = 0
        for dst, src_paths in self.dest_paths.items():
            # We only care about routing TO hosts
            if self.net.nodes[dst].get('type') != 'host':
                continue

            ipv4_dst = dst
            next_hop_mac = self.net.nodes[dst].get("mac", "00:00:00:00:00:00")

            for src, path_info in src_paths.items():
                # We only need to install a rule on the switch if it's a switch
                if self.net.nodes[src].get('type') != 'switch':
                    continue
                if only_dpid is not None and src != only_dpid:
                    continue
                # [Co-developed with claude code -- Adam]
                with self._net_lock:
                    if src in self._routes_withheld:
                        continue

                path = path_info['path']
                # The next node in the path
                next_node = path[path.index(src) + 1]
                if self.routes_to_attached_hosts_only and next_node != dst:
                    # Crosses another switch on a fabric that skips its routes -- see
                    # `routes_to_attached_hosts_only`. Not attempted, so not counted: the same
                    # answer the graph gave before the declared links were in it.
                    # [Co-developed with claude code -- Adam]
                    continue
                # The port connecting src to next_node
                out_port = self.net.edges[src, next_node]['port']

                print(f"[TopologyManager] Proactive Rule: DPID {src}: {ipv4_dst}/32 -> Port {out_port} (MAC: {next_hop_mac})")
                # [Co-developed with claude code -- Adam]
                # Record only what the switch accepted. The return value was discarded here, so a
                # failed write was indistinguishable from a successful one, and every consumer
                # went on being told the route existed.
                attempted += 1
                # [Co-developed with claude code -- Adam] The proxy's own route: recorded at the
                # control plane's priority, or forgotten if the switch did not confirm it.
                with self.slot_priorities().lock(src, ipv4_dst):
                    # Under the slot lock, as in route_flow: a readopt may swap the client
                    # while this waits. [Co-developed with claude code -- Adam]
                    client = self.switches[src]
                    ok = self._write_slot(
                        src, ipv4_dst, client,
                        lambda: client.insert_ipv4_route(ipv4_dst, 32, next_hop_mac, out_port,
                                                         writer=WRITER_CONTROL_PLANE),
                        CONTROL_PLANE_ROUTE_PRIORITY)
                    if ok:
                        with self._net_lock:
                            self._installed_routes[(src, ipv4_dst)] = out_port
                if ok:
                    installed += 1
        return installed, attempted

    def installed_routes(self):
        """
        Snapshot of the rules actually written to the switches: (dpid, dst_ip) -> out_port.

        [Co-developed with claude code -- Adam]
        The honest answer to "where will a packet for this host go", as opposed to the answer
        `net` gives, which is "where would it go if the switches had been programmed with the
        current shortest path". Those two are the same thing only until the first link failure.
        """
        with self._net_lock:
            return dict(self._installed_routes)

    def readopt_switch(self, dpid, client_factory, sample_callback=None, settle_s=1.0,
                       install_routes=True):
        """
        Re-adopt one bmv2 switch after its process was restarted (Phase 7 powerOn).

        [Co-developed with claude code -- Adam]
        A restarted bmv2 comes back with nothing pushed through P4Runtime: no pipeline, no
        clone session, no table entries, and no P4Runtime mastership -- the old client's stream
        died with the old process and nothing re-establishes it. The liveness probe is a unary
        RPC on a channel gRPC quietly reconnects, and a bmv2 that has been pushed no pipeline
        answers COOKIE_ONLY with FAILED_PRECONDITION, so liveness reads `probe_ok` false for it
        -- the same value as a dead process (measured 2026-10-04 on stock and bmv2-fast
        simple_switch_grpc).
        The probe cannot see empty tables, a missing
        clone session or a lost stream (switch_liveness does serve `stream_alive`, but the
        kernel's verdict reads only probe_ok, probe_age_s and last_lldp_age_s), which is why
        readopt is still needed. This method is what makes "powered on" true rather than merely reported:
        a restarted bmv2 has no pipeline, clone session, mastership or routes until readopt pushes them.

        A *new* client rather than restarting the old one: stop() closes the channel, poisons
        the outbound queue with its None sentinel, and lets the receiver thread die -- every
        step of resurrecting that object is a trap, and a fresh client is the path `startup()`
        already proves works. The sequence mirrors startup()'s for one switch: callbacks are
        wired before start() so no packet-in arrives to a None callback, the pipeline settles
        for `settle_s` (bmv2 accepts arbitration before it finishes electing, and a config
        push in that window is rejected), and the clone session goes in only after the
        pipeline it lives in.

        `install_routes=False` leaves the shortest-path refill out. [Co-developed with claude
        code -- Adam] It exists for exactly one caller -- a switch running an
        app package's OWN pipeline -- and for a reason that has no other expression here: the
        refill writes `MyIngress.ipv4_lpm` and `MyIngress.ipv4_forward` BY NAME, and against a
        foreign program those names either do not exist (a KeyError out of the id lookup, which
        would come out of this method and be read as a proxy crash) or, worse, DO exist and mean
        something else -- `basic.p4` declares that exact table with that exact action and those
        exact parameter names -- so the write succeeds and this proxy's shortest paths land on
        top of the exercise's own forwarding, with both sides reporting success.

        The caller that passes False owns the disclosure: this method then reports
        `routes_installed: 0, routes_attempted: 0` and, deliberately, does NOT add the
        `routes_pending` note -- that note promises the link watchdog will install them when the
        beacons resume, and on the fabric this flag is for there is no watchdog running at all.
        `main.readopt_switch` adds the named `routes: "skipped"` key.

        Route counts of zero are possible and honest: right after a power-on the link
        watchdog may still believe this switch's links are down (its beacons have not resumed
        yet), and `install_initial_routes` excludes those links. The watchdog's recovery path
        re-installs routes when the beacons return; this call installs what is believed
        routable *now*.

        Returns a dict rather than raising, so the HTTP layer decides status codes:
          {"status": "success", "dpid": ..., "clone_session": bool, "routes_installed": int}
          {"status": "unknown-switch", ...} | {"status": "failed", "step": ..., "error": ...}
        """
        if dpid not in self.switches:
            return {"status": "unknown-switch", "dpid": dpid,
                    "detail": f"the proxy has no client for dpid {dpid}; readopt can only "
                              f"replace a connection that startup once established"}

        with self._readopt_lock:
            old = self.switches.get(dpid)

            try:
                new = client_factory(dpid)
            except Exception as e:  # noqa: BLE001 -- report, never take the handler down
                return {"status": "failed", "step": "build",
                        "error": f"{type(e).__name__}: {e}"}

            # [Co-developed with claude code -- Adam]
            # 🔴 An external control plane cannot be readopted, and the REASON has to be the
            # true one. A client built for `control_plane.mode: external` bids for nothing, so
            # `mastership_confirmed` is False for its whole life -- and the mastership gate
            # below would therefore answer "arbitration was not granted within the settle
            # window: the old client or another controller likely still holds mastership, or the
            # switch is not answering".
            # That sentence describes a race this proxy lost. What actually happened is that it
            # was configured never to enter the race, which is a different thing an operator
            # would act on differently. Same fail-closed outcome, checked first, named for what
            # it is.
            if not new.arbitration:
                try:
                    new.stop()
                except Exception:  # noqa: BLE001 -- already reporting the first failure
                    pass
                return {"status": "failed", "step": "control_plane", "dpid": dpid,
                        "error": "this fabric's app package declares an external control "
                                 "plane: the exercise's own controller holds mastership and "
                                 "this proxy is read-only, so it can neither push a pipeline "
                                 "nor reinstall routes. The switch was not touched."}

            # Before start(): the receiver thread runs from the moment the stream opens, and
            # handle_packet_in drops packets whose callback is still None.
            new.packet_in_callback = self.handle_packet_in
            if sample_callback is not None:
                new.sample_callback = sample_callback

            pushing = False
            try:
                new.start(push_config=False)
                time.sleep(settle_s)
                # [Co-developed with claude code -- Adam]
                # Destructive gate. SetForwardingPipelineConfig erases every table on the
                # switch, and a refused arbitration does not stop the switch from accepting
                # it: every client bids the same hardcoded election_id (0, 1), so against a
                # healthy switch this "new" client presents the incumbent's own credentials.
                # bmv2 kills the duplicate *stream* (leaving mastership_confirmed false) but
                # still honours the unary push, because P4Runtime identifies a unary sender by
                # the 3-tuple in the message, not by its connection.
                #
                # The route writes that would refill the tables are then refused with "Not
                # primary" -- but only because old.stop() below runs before
                # install_initial_routes, so by then no primary is left to impersonate. Not
                # because Write is checked more strictly than the push; measured, both are
                # accepted while the incumbent is still up.
                #
                # Unguarded, that sequence wiped the tables, installed nothing, and reported
                # success (live 2026-08-13, s1 and s6). If this stream did not become primary
                # inside the settle window there is nothing readopt can safely do; leave the
                # switch untouched and say why.
                # p4_proxy/reference/p4runtime_mastership_probe.py, scenarios 2 and 3.
                if not getattr(new, "mastership_confirmed", False):
                    try:
                        new.stop()
                    except Exception:  # noqa: BLE001 -- already reporting the first failure
                        pass
                    return {"status": "failed", "step": "mastership",
                            "error": NOT_PRIMARY_ERROR}
                # [Co-developed with claude code -- Adam]
                # What the switch holds BEFORE the push decides which journal records the push
                # discards. Not `old.pipeline_cookie` alone: startup stamps this boot's cookie on
                # every client, pushed or not, so after a failed startup push the old client names
                # a generation the switch never held. Read here, after the mastership gate and
                # before the push; `cookie_seen` never raises.
                before = rule_journal.cookie_before_push(rule_journal.cookie_seen(new))
                # Both generations are folded. A write is journaled under the cookie of the
                # client that took it, and that client may carry a cookie the switch does not
                # hold (a write accepted by an old client whose push failed); a rule tagged with
                # either one is gone after this push. When the switch says it holds no cookie
                # (a bmv2 that has been pushed no pipeline, as after a power-cycle, or one
                # whose pipeline carries none) only the old client's remains, which is what the
                # record has always counted. When the cookie could not be read, the same candidates are
                # listed and the count stays unknown (`before["unknown"]`).
                wiped = tuple(dict.fromkeys(
                    c for c in (before["cookie"], getattr(old, "pipeline_cookie", None))
                    if c is not None)) or None
                pushing = True
                new.set_forwarding_pipeline_config()
            except Exception as e:  # noqa: BLE001
                try:
                    new.stop()
                except Exception:  # noqa: BLE001 -- already reporting the first failure
                    pass
                # The old client stays in place: it is just as dead, but the liveness poller
                # keeps probing it, so the switch keeps reporting Down instead of vanishing.
                failed = {"status": "failed", "step": "pipeline",
                          "error": f"{type(e).__name__}: {e}"}
                if pushing:
                    # A push that raised may still have emptied the tables: the count is
                    # unknown, not zero. [Co-developed with claude code -- Adam]
                    failed["ryu_rules_lost"] = self.close_ryu_generation(
                        dpid, wiped, "readopt", new, push_failed=True)
                    # [Co-developed with claude code -- Adam] For the same reason the old
                    # client, which stays the switch's, must not go on serving the dates of
                    # rules the push may have removed. The new client's record dropped its own
                    # in set_forwarding_pipeline_config. None: the switch is taken to have
                    # refused the push untouched (rule_install_times.PUSH_REFUSED_STATUSES).
                    why = push_void_reason(e)
                    if why is not None and old is not None:
                        old.rule_install_times.void(why)
                return failed

            # The push above emptied the switch: report what of the Ryu-path rules went with
            # it, against the generation the switch held before the push. Right after the push,
            # before the clone session and the swap, so no write through the new client can
            # land in the journal ahead of the mark. [Co-developed with claude code -- Adam]
            ryu_lost = self.close_ryu_generation(dpid, wiped, "readopt", new,
                                                 cookie_unknown=before["unknown"])
            # The pipeline went in, so this proxy is primary here: routes may be written again.
            # [Co-developed with claude code -- Adam]
            self.release_routes(dpid)

            # Same policy as startup(): a failed clone session costs telemetry, not the
            # switch. It forwards fine; it just reports zero traffic, and the caller is told.
            clone_ok = bool(new.write_clone_session()) if sample_callback is not None else True

            # The swap. switch_liveness reads self.switches under this lock; everything else
            # does single-key lookups, which the GIL keeps atomic.
            with self._liveness_lock:
                self.switches[dpid] = new

            # [Co-developed with claude code -- Adam] The push above emptied this switch's
            # tables, and the refill below writes /32 host routes only, so a prefix route
            # recorded for it (2026-10-23) is gone from the switch; left in the record, the
            # path view would follow a /24 the switch no longer has. Host-route records are
            # left as they were (the refill rewrites them).
            with self._net_lock:
                for key in [k for k in self._installed_routes
                            if k[0] == dpid and "/" in str(k[1])]:
                    del self._installed_routes[key]

            if old is not None and old is not new:
                try:
                    old.stop()
                except Exception as e:  # noqa: BLE001
                    print(f"[TopologyManager] readopt {dpid}: old client refused to stop "
                          f"cleanly ({type(e).__name__}: {e}); continuing with the new one")

            if install_routes:
                routes, attempted = self.install_initial_routes(only_dpid=dpid)
            else:
                # Not "nothing was routable" -- nothing was ATTEMPTED, on purpose. See the
                # docstring: the refill names NDTwin's own tables, and this switch is not
                # running NDTwin's program. [Co-developed with claude code -- Adam]
                routes, attempted = 0, 0

        # [Co-developed with claude code -- Adam]
        # Zero installed is still honest when zero were *attempted* (the watchdog may hold
        # this switch's links down until its beacons resume; its recovery path reinstalls).
        # Zero installed out of several attempted means the switch refused every write after
        # accepting the pipeline: its tables are empty, nothing schedules a refill, and
        # calling that success is how a healthy switch went dark with a 200 (live
        # 2026-08-13).
        if attempted > 0 and routes == 0:
            return {"status": "failed", "step": "routes", "dpid": dpid,
                    "clone_session": clone_ok, "ryu_rules_lost": ryu_lost,
                    "error": f"the switch refused all {attempted} route writes after "
                             f"accepting the pipeline; its tables are empty until a proxy "
                             f"restart or a link-watchdog recovery reinstalls them"}

        why_no_routes = "" if install_routes else (
            " (the route refill was not run: this switch is not running NDTwin's own pipeline)")
        print(f"[TopologyManager] readopt {dpid}: pipeline pushed, clone_session={clone_ok}, "
              f"{routes} of {attempted} routes installed{why_no_routes}")
        result = {"status": "success", "dpid": dpid, "clone_session": clone_ok,
                  "routes_installed": routes, "routes_attempted": attempted,
                  "ryu_rules_lost": ryu_lost}

        # [Co-developed with claude code -- Adam]
        # Nothing was even attempted: this switch's links are still down, so no path in
        # dest_paths crosses it and there is nothing to write. The adoption did succeed --
        # mastership, pipeline and clone session are all in place -- but the tables are empty
        # for as long as rediscovery takes, and the caller is entitled to know that rather
        # than to read "success" as "forwarding".
        #
        # Measured live 2026-08-13: readopt returned in 2 s with attempted=0 and the switch
        # held no rules; the link-watchdog's recovery path installed all four about 30 s later.
        # Reporting it as a failure was the other option and is worse -- rediscovery genuinely
        # takes time, so every ordinary power-on would report failure, and a status nobody can
        # act on is one everybody learns to ignore.
        #
        # 🔴 `and install_routes`: this note PROMISES that the link watchdog will install the
        # routes when the beacons resume, and the one caller that passes install_routes=False is
        # a fabric where the watchdog was never started (a foreign pipeline has no controller
        # header, so there are no beacons to resume). Making that promise there would be a
        # reassurance about a thing that is never going to happen.
        # [Co-developed with claude code -- Adam]
        if attempted == 0 and install_routes:
            result["routes_pending"] = True
            result["note"] = ("adopted, but no route was installable yet: this switch's links "
                              "are still down, so no path crosses it. The link watchdog "
                              "installs them when the beacons resume.")
        return result

    # --- LLDP Discovery Logic ---
    def create_lldp_packet(self, dpid, port):
        dst_mac = bytes.fromhex("0180c200000e")
        src_mac = lldp_source_mac(dpid)
        ethertype = bytes.fromhex("88cc")
        payload = f"DPID:{dpid},PORT:{port}".encode('utf-8')
        return dst_mac + src_mac + ethertype + payload

    def lldp_ports_for(self, dpid):
        """
        The ports this switch should beacon on: its inter-switch links from the topology file.

        [Co-developed with claude code -- Adam]
        Was `range(1, 7)` for every switch. On this topology s1-s4 have three interfaces and s5-s10
        have four, so between two and three of every switch's beacons went to a port that does not
        exist -- and the two that do exist on s1-s4 are the only ones that could ever discover a
        link anyway, because port 3 faces a host.

        Falls back to the old range when the topology cannot be read, because beaconing on nothing
        means no discovery at all, but says so: a silent fallback here would look like a working
        topology-derived list.
        """
        ports = self._link_ports.get(dpid)
        if ports:
            return ports
        if not self._link_ports_warned:
            self._link_ports_warned = True
            print("[TopologyManager] no inter-switch ports in the topology file; beaconing on "
                  f"{LLDP_FALLBACK_PORTS[0]}..{LLDP_FALLBACK_PORTS[-1]} on every switch, which "
                  "sends to ports that may not exist")
        return LLDP_FALLBACK_PORTS

    def parse_lldp_packet(self, packet_bytes):
        if len(packet_bytes) < 14:
            return None
        ethertype = packet_bytes[12:14].hex()
        if ethertype != "88cc":
            return None
        try:
            payload = packet_bytes[14:].decode('utf-8')
            if payload.startswith("DPID:"):
                parts = payload.split(",")
                dpid = int(parts[0].split(":")[1])
                port = int(parts[1].split(":")[1])
                return dpid, port
        except:
            pass
        return None

    def handle_packet_in(self, device_id, ingress_port, payload):
        # [Co-developed with claude code -- Adam]
        # Recorded before anything else, and unconditionally. Every packet that arrives here is
        # proof that `device_id`'s stream and CPU port are working *right now*, and the beacon's own
        # DPID field is proof that switch is still forwarding -- which the gRPC probe cannot show,
        # because bmv2 answers control-plane RPCs whether or not its pipeline moves packets.
        #
        # Previously all of this evidence was thrown away: the only action taken was adding a link,
        # and the `if not edge_exists` guard below means that after the first beacon of each pair
        # every subsequent one did nothing at all. The topology converges in seconds and then
        # thousands of proofs-of-life per minute were discarded.
        now = self._clock()
        lldp_info = self.parse_lldp_packet(payload)
        with self._liveness_lock:
            self._last_packet_in[device_id] = now
            if lldp_info:
                self._last_lldp_from[lldp_info[0]] = now
                if lldp_info[0] != device_id:
                    # This beacon is proof that this exact link carried a frame just now, and the
                    # four values are exactly what /ndt/link_failure_detected wants. Recorded here
                    # and reported by the watchdog, never reported from here: this is the gRPC
                    # stream receive thread, and an HTTP call on it with a three-second timeout
                    # would stall packet-in for every switch behind this one.
                    # [Co-developed with claude code -- Adam]
                    link = (lldp_info[0], lldp_info[1], device_id, ingress_port)
                    entry = self._link_beacons.get(link)
                    if entry is None:
                        # acked=True: a link the kernel has never been told is down needs no telling
                        # that it is up.
                        #
                        # This comment used to credit inform_switch_entered with enabling the edges
                        # too. It does not: HttpSession::handleInformSwitchEntered calls
                        # setVertexUp and setVertexEnable on the switch vertex and nothing else.
                        # Switch-to-switch edges are enabled by the kernel's topology poll --
                        # updateLinks, keyed on (src dpid, src port), reading the Ryu-shaped
                        # /v1.0/topology/links this proxy serves. `enableSwitchAndEdges` does what
                        # the old comment described, but its only caller is IntentTranslator's
                        # ENABLE_SWITCH task branch.
                        #
                        # That poll is *not* 1 s, which this comment also used to say: see
                        # down_link_endpoints below for the interval and why the difference
                        # matters.
                        #
                        # Both claims above are unchanged and still true -- exactly those two
                        # flags, exactly one caller. What is gone is their line numbers
                        # (one in HttpSession.cpp, one in IntentTranslator.cpp), which were
                        # exact when written and had drifted by two commits later. This comment
                        # exists to be the accurate correction of an earlier wrong one, so it is
                        # the last place that should carry a pointer with a shelf life.
                        #
                        # The conclusion survives the correction: the poll brings a newly discovered
                        # link up on its own. What the wrong reason hid is that the same poll also
                        # brings a *failed* link back up, which is why down_link_endpoints exists.
                        self._link_beacons[link] = {"at": now, "down": False, "acked": True,
                                                    "seen": True}
                    else:
                        entry["at"] = now
                        # A seeded link that has now spoken graduates to the steady-state timeout;
                        # without this it would keep the startup grace period for the whole run.
                        entry["seen"] = True

        if lldp_info:
            src_dpid, src_port = lldp_info

            # Avoid self-loops and ignore if edge already exists
            if src_dpid == device_id:
                return

            edge_exists = self.net.has_edge(src_dpid, device_id)
            if not edge_exists:
                print(f"[TopologyManager] Discovered link: S{src_dpid}-p{src_port} -> S{device_id}-p{ingress_port}")
                self.add_link(src_dpid, device_id, src_port, ingress_port)
                self.install_initial_routes()

    # --- Liveness. [Co-developed with claude code -- Adam]
    #
    # The kernel's pingWorker used to mark every bmv2 switch UP once a second with no evidence at
    # all, so a switch that had been killed reported healthy within one second and the twin could
    # never show a fault. `is_up` also gates power, CPU, temperature and getAvgLinkUsage, so one
    # fabricated field made several others meaningless.
    #
    # This side reports *facts* and leaves the verdict to the kernel, which applies a three-state
    # policy with its own thresholds (Up / Down / Unknown, where Unknown leaves the graph alone).
    # Deciding here would put the policy in the process that cannot be unit-tested against the
    # graph, and would hide the distinction that matters: "I asked and it said no" is not the same
    # as "I could not ask".

    def start_liveness_polling(self):
        """Starts the background prober. Idempotent."""
        if self._liveness_running:
            return
        self._liveness_running = True

        def _loop():
            while self._liveness_running:
                # Snapshot the dict: add_switch can insert while we iterate.
                for dpid, client in list(self.switches.items()):
                    if not self._liveness_running:
                        break
                    try:
                        result = client.probe(timeout_s=LIVENESS_PROBE_TIMEOUT_S)
                    except Exception as e:  # noqa: BLE001
                        # A probe that raises must not kill the poller, or every switch freezes at
                        # its last known state and the kernel is told stale facts forever.
                        result = {"ok": False, "detail": f"probe raised {type(e).__name__}: {e}"}
                    with self._liveness_lock:
                        self._last_probe[dpid] = {
                            "ok": bool(result.get("ok")),
                            "detail": str(result.get("detail", "")),
                            "at": time.monotonic(),
                        }
                if self._liveness_stop.wait(LIVENESS_PROBE_INTERVAL_S):
                    break

        self._liveness_stop.clear()
        self._liveness_thread = threading.Thread(target=_loop, daemon=True, name="liveness-probe")
        self._liveness_thread.start()

    def stop_liveness_polling(self, timeout=2.0):
        """
        Stops the prober and waits for it.

        [Co-developed with claude code -- Adam]
        The flag alone left the thread inside `time.sleep`, so shutdown continued and tore down the
        P4RuntimeClients this loop was about to probe. Joining it is what makes the three background
        loops actually symmetric, rather than symmetric-looking.
        """
        self._liveness_running = False
        self._liveness_stop.set()
        thread, self._liveness_thread = self._liveness_thread, None
        if thread is not None and thread.is_alive():
            thread.join(timeout)

    def connected_switch_dpids(self):
        """
        The switches this proxy currently holds a working session with, for
        `GET /v1.0/topology/switches`.

        [Co-developed with claude code -- Adam]
        `self.switches` is not that set. It is every client `startup` ever built, and killing a
        switch's process does not remove its entry -- so serving its keys made that endpoint
        claim a dead switch was connected while `/p4/switch_state`, from this same object at the
        same moment, reported `probe_ok: false` and `stream_alive: false`. Two endpoints of one
        process disagreeing, and the kernel believes this one: `updateSwitches` sets
        `isUp = true` unconditionally for every dpid listed here, so the twin announced a
        powered-off bmv2 as alive once per topology poll until the 1 Hz liveness worker corrected
        it a second later. Measured 2026-08-12 at 10 Hz: an up-blip every poll, tracking the
        poll's own 5s-then-30s cadence exactly.

        Only a definite `False` excludes a switch. A probe that has never completed leaves `ok`
        absent, and that is *not* evidence of death -- reporting it as disconnected would black
        out the whole fabric for the first seconds of every run. It is the same three-state rule
        the kernel's own `p4LivenessFor` applies, kept the same on purpose so the two processes
        cannot disagree about what "no reading" means.

        Staleness is deliberately not re-checked here. If the prober stalls, the last verdict
        stands; a stale `False` keeps a switch out of this list, which only withholds the claim
        that it is up, and withholding a claim is the safe direction for an endpoint whose sole
        consumer turns membership into liveness.
        """
        with self._liveness_lock:
            return [dpid for dpid in sorted(self.switches)
                    if (self._last_probe.get(dpid) or {}).get("ok") is not False]

    def switch_liveness(self):
        """
        The evidence for each switch the proxy knows about, for `GET /p4/switch_state`.

        Ages are seconds since the event, or None when it has never happened -- which is why they
        are ages rather than timestamps: the reader has no way to align its own monotonic clock with
        this process's, and "never" has to be representable as something other than "very old".

        `probe_ok` is None when no probe has completed yet, so the kernel can tell startup from a
        failure. Reporting a not-yet-probed switch as down would mark the whole fabric dead for the
        first two seconds of every run.
        """
        now = time.monotonic()

        def age(then):
            return None if then is None else round(now - then, 3)

        with self._liveness_lock:
            dpids = sorted(set(self.switches) | set(self._last_probe) | set(self._last_lldp_from))
            out = {}
            for dpid in dpids:
                probe = self._last_probe.get(dpid)
                client = self.switches.get(dpid)
                # [Co-developed with claude code -- Adam] FIXED-ISSUES G-13. See the four keys
                # below. Read off the client as plain attributes, guarded only by "is there a
                # client at all" -- a dpid can be in this report on probe or beacon evidence
                # alone, with nothing in self.switches. A getattr default here would let a
                # client that stopped carrying the record report `rules_timed: null` for the
                # rest of the run, which reads exactly like a proxy that installed nothing.
                #
                # RuleInstallTimes' lock is taken inside _liveness_lock. It is a leaf: nothing
                # in that module calls back into this one, so there is no order to invert.
                rules_timed, oldest_installed_at = None, None
                rules_total, rules_total_age_s = None, None
                if client is not None:
                    seen = client.last_table_read()
                    if seen is not None:
                        rules_total, rules_total_age_s = seen[0], round(seen[1], 3)
                    install_times = client.rule_install_times
                    rules_timed = len(install_times)
                    oldest_installed_at = install_times.oldest_installed_at_epoch()
                out[str(dpid)] = {
                    "probe_ok": None if probe is None else probe["ok"],
                    "probe_detail": "" if probe is None else probe["detail"],
                    "probe_age_s": None if probe is None else age(probe["at"]),
                    "last_packet_in_age_s": age(self._last_packet_in.get(dpid)),
                    "last_lldp_age_s": age(self._last_lldp_from.get(dpid)),
                    "stream_alive": bool(client.stream_alive) if client is not None else False,
                    "grpc_addr": getattr(client, "grpc_addr", None),
                    # [Co-developed with claude code -- Adam]
                    # KNOWN-ISSUES A-4c. Changes every time this proxy commits a pipeline to
                    # this switch, which is every time it empties the switch's tables. None
                    # until the first commit, which is not the same statement -- see
                    # P4RuntimeClient.table_generation.
                    #
                    # A reader holds (boot_id, table_generation) per switch; either one
                    # differing from the last poll means every rule it installed on that
                    # switch is gone. Per switch rather than per process because
                    # POST /p4/readopt/{dpid} wipes one switch with no restart at all.
                    #
                    # Additive: the kernel reads named keys out of this entry
                    # (DeviceConfigurationAndPowerManager::p4LivenessFor looks up "probe_ok", then
                    # "probe_age_s", then "last_lldp_age_s"), so an unknown key is inert to
                    # the existing parse and no reader has to be updated in lockstep.
                    "table_generation": getattr(client, "table_generation", None),
                    "pipeline_commits": getattr(client, "pipeline_commits", 0),
                    # [Co-developed with claude code -- Adam] What the last push of this switch
                    # discarded of the rules written through /stats/flowentry/*, and that it
                    # was not replayed (close_ryu_generation). null before this proxy has
                    # pushed to the switch. The kernel logs it and copies it onto its graph.
                    "ryu_rules_lost": self._ryu_rules_lost.get(dpid),
                    # [Co-developed with claude code -- Adam]
                    # FIXED-ISSUES G-13, and the reason these four are here at all: on this
                    # plane `duration 0/0` means "this proxy has no record of installing that
                    # rule", NOT "installed just now" -- and from /stats/flow/<dpid> alone an
                    # operator cannot tell which. These say which.
                    #
                    #   rules_timed  how many entries this client holds an install stamp for
                    #   rules_total  how many rows its last table read returned
                    #
                    # 0 of 40 is a proxy that installed none of them (a fabric brought up by a
                    # previous generation, or by somebody else); 40 of 40 is a fully dated
                    # table; 0 of null is a switch nobody has read.
                    #
                    # `rules_total` is the count from that LAST read, carrying its own age, and
                    # is deliberately not a read taken here: read_table_entries blocks on a gRPC
                    # stream and this report answers an `async def` endpoint, so counting on
                    # demand would put back the 2026-08-13 incident in which one SIGSTOPed bmv2
                    # took the entire agent's event loop with it (api_routes.get_flow_stats).
                    # The kernel's own 1 Hz /stats/flow poll is what keeps it fresh.
                    #
                    # null is not 0 in any of the four: "nobody counted" and "counted none" are
                    # the two answers this whole fix exists to keep apart.
                    #
                    # Additive, like table_generation above.
                    "rules_timed": rules_timed,
                    "rules_total": rules_total,
                    "rules_total_age_s": rules_total_age_s,
                    # Wall-clock epoch of the earliest stamp this client still holds, or null.
                    # How far back the record reaches: seconds old means the record itself is
                    # new (a fresh proxy, or a pipeline just re-pushed), so rules older than it
                    # will report 0/0 however long they sit there. Epoch rather than an age
                    # because what it gets compared against -- the rule journal, the kernel log
                    # -- is stamped in epoch seconds.
                    "oldest_rule_installed_at": oldest_installed_at,
                }

        return {
            "status": "success",
            "probe_interval_s": LIVENESS_PROBE_INTERVAL_S,
            "switches": out,
            # [Co-developed with claude code -- Adam]
            # Which proxy process is answering. A different value than last poll means this
            # process rebuilt `_installed_routes` from scratch, so everything it reports about
            # which rules exist describes what it re-installed, not what was there. See
            # boot_identity.
            "boot_id": boot_identity.BOOT_ID,
            "boot_at": boot_identity.BOOT_AT,
            # Additive, and the kernel reads only "switches" (DeviceConfigurationAndPowerManager
            # looks that key up by name), so this cannot change how it parses the reply. It is here
            # so the link watchdog's state can be seen without waiting for a POST to arrive at the
            # kernel. [Co-developed with claude code -- Adam]
            "links": self.link_liveness(),
            # [Co-developed with claude code -- Adam] How many link-state
            # reports arrived from outside this proxy's LLDP, and whether they were acted on.
            # Only the heartbeat watchdog pass reports here (`_ingest_link_evidence`);
            # elsewhere the counts stay zero and are emitted anyway, so "none arrived" and
            # "not reported" stay distinct.
            "external_link_reports": self.external_link_report(),
        }

    def start_lldp_discovery(self):
        """
        Starts the beacon sender. Idempotent; stop it with stop_lldp_discovery().

        [Co-developed with claude code -- Adam]
        The thread used to be `while True:` with its handle assigned to a local that was
        immediately discarded, so there was no way to stop it and no way to reach it. main.py's
        shutdown handler stopped the liveness poller and then tore down every P4RuntimeClient
        underneath this loop, which kept calling send_packet_out on them.
        """
        if self._lldp_running:
            return
        self._lldp_running = True
        self._lldp_stop.clear()

        def _loop():
            while self._lldp_running:
                # list() so a switch registering mid-pass cannot raise "changed size during
                # iteration" in here. [Co-developed with claude code -- Adam]
                for dpid, client in list(self.switches.items()):
                    for port in self.lldp_ports_for(dpid):
                        pkt = self.create_lldp_packet(dpid, port)
                        client.send_packet_out(port, pkt)
                # Beacon first, then wait: a stop during the wait breaks out immediately instead of
                # after a full interval.
                if self._lldp_stop.wait(LLDP_BEACON_INTERVAL_S):
                    break

        self._lldp_thread = threading.Thread(target=_loop, daemon=True, name="lldp-beacon")
        self._lldp_thread.start()

    def stop_lldp_discovery(self, timeout=2.0):
        """Stops the beacon sender and waits for it, so no beacon can outlive the clients."""
        self._lldp_running = False
        self._lldp_stop.set()
        thread, self._lldp_thread = self._lldp_thread, None
        if thread is not None and thread.is_alive():
            thread.join(timeout)

    # --- Link failure detection. [Co-developed with claude code -- Adam]
    #
    # The other half of LLDP. Beacons arriving is how a link is discovered; beacons *stopping* is how
    # a link failure is detected, and only the first half was ever wired up -- KernelNotifier had
    # working link_failure/link_recovery methods that nothing called, so a link that went down stayed
    # up in the twin for the rest of the run. Ryu's side has done this all along
    # (intelligent_router.py's on_link_delete), which is what made the P4 path quietly worse rather
    # than visibly incomplete.
    #
    # Evidence lives on the receive thread, decisions live here, and reporting lives on this
    # thread rather than the receive thread: an HTTP POST with a three-second timeout on the gRPC
    # stream thread would stall packet-in for every switch behind it.

    def seed_expected_links(self, path=None):
        """
        Enter every link the topology file declares, so one that was already down when the proxy
        started can be reported rather than presumed up.

        [Co-developed with claude code -- Adam]
        ✅ **The receive-side assumption below was verified live on 2026-08-10** (10 bmv2 switches).
        Two independent checks, both clean:
          - Static: every one of the 32 declared switch-to-switch directions matches the wiring in
            p4_testbed_topo.py combined with bmv2's own `-i <port>@<iface>` mapping, which is the
            identity (port N == sX-ethN) on all ten switches.
          - Live: all 16 `Discovered link: S<a>-p<x> -> S<b>-p<y>` lines the proxy logged carry an
            ingress port equal to the topology file's `dst_interface`. Zero contradictions. (Only
            16 appear because add_link builds both directions from one beacon, so the reverse never
            logs as newly discovered.)
        So enabling this no longer risks reporting the whole fabric down, and main.py now passes
        seed_expected=True. The parameter still defaults to False so that a caller which has not
        thought about startup behaviour does not acquire it by accident.

        The assumption the verification above was about: that the topology file's
        `src_interface`/`dst_interface` numbers are the numbers bmv2 uses for those ports. If that
        were false, every seeded link would time out while the real beacons created separate
        entries, and the twin would report the whole fabric failed. It holds on this topology; a
        differently-wired one has to be checked again, since nothing enforces it.

        Returns the number of links seeded -- 0 means the topology file gave us nothing, which the
        caller must treat as a failure to seed, not as a fabric with no links.
        """
        links = load_switch_links(path)
        now = self._clock()
        with self._liveness_lock:
            for link in links:
                if link not in self._link_beacons:
                    self._link_beacons[link] = {"at": now, "down": False, "acked": True,
                                                "seen": False}
        return len(links)

    def _link_timeout(self, entry):
        """How long this link may stay silent. Longer if it has never spoken; see the constants."""
        return LINK_BEACON_TIMEOUT_S if entry.get("seen", True) else LINK_STARTUP_GRACE_S

    def check_link_beacons(self, now=None):
        """
        One watchdog pass: report links that have gone quiet, and links whose beacons have returned.

        Split from the thread so it can be driven directly with an injected clock. A test for a
        fifteen-second timeout that actually waits fifteen seconds does not get run.

        Reports are retried until the kernel accepts one. A kernel that is restarting would
        otherwise cost us the notification permanently, and the symptom -- a failed link shown as
        up for the rest of the run -- is indistinguishable from the bug this whole method fixes.

        Returns {"down": [...], "up": [...], "unacked": [...]}: links reported failed in this pass,
        links reported recovered, and links whose report the kernel did not accept and which will be
        retried on the next pass. With no notifier the first two still list the transitions, so the
        bookkeeping is observable without a kernel.
        """
        now = self._clock() if now is None else now

        with self._liveness_lock:
            for entry in self._link_beacons.values():
                down = (now - entry["at"]) > self._link_timeout(entry)
                if down != entry["down"]:
                    entry["down"] = down
                    # The kernel has not been told this yet, whatever it was told before.
                    entry["acked"] = False
            # Snapshot what still needs telling and drop the lock before any HTTP happens: holding
            # it across a three-second timeout would block the receive thread recording beacons,
            # which is how a slow kernel would manufacture the link failures it is being told about.
            unacked = [(link, entry["down"]) for link, entry in self._link_beacons.items()
                       if not entry["acked"]]

        reported_down, reported_up, still_unacked = [], [], []
        for link, down in unacked:
            if self._notify_link(link, down):
                with self._liveness_lock:
                    entry = self._link_beacons.get(link)
                    # Only acknowledge the belief we actually reported.
                    #
                    # Currently unreachable, and the comment here used to claim otherwise: "a beacon
                    # can arrive while the POST is in flight, flipping `down` back". It cannot. A
                    # beacon only refreshes `at`; the belief is flipped in the loop above and
                    # nowhere else, and there is one watchdog thread, so `entry["down"]` cannot
                    # differ from `down` by the time the report returns. A mutation removing this
                    # comparison survived all 34 tests for exactly that reason.
                    #
                    # Kept, because the moment a second reporter exists -- a retry worker, a
                    # second watchdog, an HTTP handler that forces a re-report -- acknowledging a
                    # belief someone else has already replaced would leave the kernel holding
                    # "down" with nothing remaining to correct it. Cheap, and the failure it
                    # prevents is silent and permanent.
                    if entry is not None and entry["down"] == down:
                        entry["acked"] = True
                (reported_down if down else reported_up).append(link)
            else:
                still_unacked.append(link)

        return {"down": reported_down, "up": reported_up, "unacked": still_unacked}

    def _notify_link(self, link, down):
        """Tell the kernel about one link transition. True when it accepted it, or when there is no
        kernel to tell -- bookkeeping-only mode must not accumulate an unacked backlog forever."""
        if self._kernel is None:
            return True
        src_dpid, src_port, dst_dpid, dst_port = link
        report = self._kernel.link_failure if down else self._kernel.link_recovery
        try:
            return bool(report(src_dpid, src_port, dst_dpid, dst_port))
        except Exception as e:  # noqa: BLE001 -- KernelNotifier promises not to raise; do not rely
            print(f"[TopologyManager] link report raised {type(e).__name__}: {e}")
            return False

    def start_link_watchdog(self, seed_expected=False, path=None):
        """Starts the beacon-timeout watchdog. Idempotent. See seed_expected_links for the flag."""
        if seed_expected:
            seeded = self.seed_expected_links(path)
            if seeded:
                print(f"[TopologyManager] link watchdog seeded with {seeded} declared links")
            else:
                # Seeding is the only reason the watchdog knows about a link that has been down
                # since before we started, so seeding nothing means that whole capability is off
                # again -- silently, and at exactly the moment an operator believes it is on.
                # load_switch_links prints when the file cannot be read, but says nothing when the
                # file parses and simply yields no switch-to-switch edges, which a schema change
                # would do.
                print("[TopologyManager] WARNING: seeding was requested but the topology file "
                      "declared no switch-to-switch links. Links already down at startup will "
                      "NOT be reported; only links that beacon at least once are watched.")
        if self._link_watchdog_running:
            return
        self._link_watchdog_running = True
        self._link_watchdog_stop.clear()

        def _loop():
            # Waits first: at startup nothing has been discovered yet, so an immediate pass has
            # nothing to say.
            while not self._link_watchdog_stop.wait(LINK_WATCHDOG_INTERVAL_S):
                if not self._link_watchdog_running:
                    break
                self.run_watchdog_pass()

        self._link_watchdog_thread = threading.Thread(target=_loop, daemon=True, name="link-watchdog")
        self._link_watchdog_thread.start()

    def stop_link_watchdog(self, timeout=2.0):
        self._link_watchdog_running = False
        self._link_watchdog_stop.set()
        thread, self._link_watchdog_thread = self._link_watchdog_thread, None
        if thread is not None and thread.is_alive():
            thread.join(timeout)

    def run_watchdog_pass(self):
        """
        One full watchdog iteration: check beacons, log the transitions, push fresh paths if any.

        [Co-developed with claude code -- Adam]
        Split out of the thread for the same reason `check_link_beacons` was: what the thread does
        *with* the result is behaviour, and behaviour that only exists inside a `while` loop with a
        five-second wait in it does not get tested. It was not, and a mutation proved it -- deleting
        the push call left all 48 tests green, because every test called `push_destination_paths`
        directly and nothing asserted the loop calls it.

        Returns the `check_link_beacons` result, or None when the pass raised.

        [Co-developed with claude code -- Adam]
        On a fabric with link evidence attached (the veth
        heartbeat on a foreign fabric), the pass first enters that evidence through
        `report_external_link_state(..., at=)` and then judges it with the SAME
        `check_link_beacons`, so one rule and one set of constants decide for LLDP and for the
        heartbeat alike. See `_ingest_link_evidence` for the freeze.
        """
        pass_start = self._clock()
        try:
            judge_at = self._ingest_link_evidence()
            if judge_at is _NOTHING_TO_JUDGE:
                result = {"down": [], "up": [], "unacked": []}
            else:
                result = self.check_link_beacons(now=judge_at)
        except Exception as e:  # noqa: BLE001
            # A pass that raises must not kill the watchdog, or link failures stop being reported
            # with no signal that they have.
            print(f"[TopologyManager] link watchdog pass failed: {type(e).__name__}: {e}")
            return None
        for link in result["down"]:
            print(f"[TopologyManager] link down (no beacon for {LINK_BEACON_TIMEOUT_S}s): {link}")
        for link in result["up"]:
            print(f"[TopologyManager] link back up: {link}")
        if result["down"] or result["up"]:
            # [Co-developed with claude code -- Adam]
            # Reprogram first, announce second. The push advertises the routes that are installed,
            # so pushing first would publish a snapshot that is honest but already out of date, and
            # the corrected one would not arrive until the next transition. Installing is
            # idempotent -- insert_ipv4_route falls back to MODIFY -- so a pass whose links did not
            # actually move rewrites the same rules rather than doing damage.
            #
            # 🔴 DETECTION IS NOT REROUTING. A fabric that skips
            # install_initial_routes -- a foreign switch on it is unbound, or keeps its own route
            # table (`owner: package`) -- has had the transition told to the kernel above and
            # has its paths re-pushed below, and NOTHING is written into a switch: a shortest
            # path through a table NDTwin may not write is a path half-installed, and the
            # author's entries stay exactly what they were. `routes_to_attached_hosts_only` is
            # that fabric's one flag (startup sets it from `control_plane.skipped`); every fabric
            # that runs LLDP has it False, so its pass is the pass it was.
            # [Co-developed with claude code -- Adam] Since 09-27 an external control plane takes
            # this branch too (the reason named here used to be
            # only the roles one) -- and, decided 09-28, its paths are NOT re-pushed:
            # `push_destination_paths` knows none there (`destination_paths_unknown`).
            if self.routes_to_attached_hosts_only:
                print("[TopologyManager] link transition reported to the kernel and NOT rerouted: "
                      "this fabric skips install_initial_routes (a switch on it is unbound or "
                      "keeps its own route table, or the package's own controller owns every "
                      "table -- an external control plane)")
            else:
                try:
                    self.install_initial_routes()
                except Exception as e:  # noqa: BLE001
                    # A failed reinstall must not cost the kernel its failure notification,
                    # which is the part that worked before failover existed.
                    print(f"[TopologyManager] reroute after transition failed: "
                          f"{type(e).__name__}: {e}")
            self.push_destination_paths()
        # [Co-developed with claude code -- Adam] On record, so the
        # pass that reported a cut can be placed against the cut (see WATCHDOG_PASS_LOG).
        self._record_watchdog_pass(pass_start, len(result["down"]), len(result["up"]))
        return result

    def _record_watchdog_pass(self, start, down, up):
        passes = getattr(self, "_watchdog_passes", None)
        if passes is not None:
            passes.append({"start_mono": start, "end_mono": self._clock(), "down": down, "up": up})

    def watchdog_passes(self):
        """The last WATCHDOG_PASS_LOG watchdog passes, oldest first, as {start_mono, end_mono,
        down, up} on this manager's monotonic clock. [Co-developed with claude code -- Adam]"""
        return [dict(p) for p in list(getattr(self, "_watchdog_passes", None) or ())]

    def push_destination_paths(self):
        """
        Recompute host-to-host paths and push them to the kernel. Returns True when it accepted them.

        [Co-developed with claude code -- Adam]
        Called on a link transition, not on a timer: the kernel's own
        `refreshDestinationPathsPeriodically` already pulls this every 60 s once loaded, so the only
        thing missing was latency. Without the push, `get_path_switch_count` answers from routes over
        a dead link for up to a minute after the watchdog reports it.

        The failed links are excluded from the search here for the same reason they are excluded from
        the pull -- pushing paths that traverse the link we just reported as down would contradict the
        report in the same breath.
        """
        if self._kernel is None:
            return False
        if self.destination_paths_unknown:
            # [Co-developed with claude code -- Adam] An external control plane's
            # forwarding is its own controller's: no path is known, so none is pushed (the
            # kernel refuses an empty snapshot anyway), and a guess over the declared links is
            # exactly what this flag withholds.
            print("[TopologyManager] destination paths not pushed: this fabric's forwarding "
                  "belongs to its external controller, so no path is known here")
            return False
        try:
            # Snapshot inside the lock, compute outside it. The search walks every host pair, and
            # holding the graph lock across that would block the LLDP receive threads that feed it.
            # The copy is cheap here for a reason worth stating: this proxy serves the P4 topology
            # (10 switches, 4 hosts), so the walk is 12 ordered host pairs over a 14-node graph --
            # not the 128-host OVS fabric, which this side never sees.
            with self._net_lock:
                snapshot = self.net.copy()
            # Deliberately after the graph lock is released: `down_link_endpoints` takes
            # `_liveness_lock`, and holding both at once would fix an order that nothing else here
            # promises to respect.
            down = self.down_link_endpoints()
            body = ryu_topology.render_destination_paths(snapshot, down, self.installed_routes())
            return bool(self._kernel.all_destination_paths(body["all_destination_paths"]))
        except Exception as e:  # noqa: BLE001 -- must not kill the watchdog thread
            print(f"[TopologyManager] destination-path push failed: {type(e).__name__}: {e}")
            return False

    def down_link_endpoints(self):
        """
        `(dpid, port)` for every link direction the watchdog believes is down.

        [Co-developed with claude code -- Adam]
        Exists because reporting a link failure is not enough on its own. `updateLinks` on the kernel
        side only ever sets `isUp`/`isEnabled` to **true** -- it has no path that sets either false --
        and it runs on a topology poll keyed on (src dpid, src port). This side never forgets a
        link either: `add_link` has no counterpart, so a link discovered once is reported forever.
        So the sequence was: watchdog reports the failure, the kernel takes the edge down, and the
        next poll puts it straight back up because the proxy was still listing it.
        The failure report was real, its effect did not outlive one poll, and nothing anywhere said so.

        The poll interval is 5 s for the kernel process's first 90 s and 30 s thereafter --
        `kWhileConverging`, `kOnceConverged` and `kConvergingFor` in `TopologyAndFlowMonitor.cpp`'s
        `run()`. This comment used to say 1 s, which was a misreading of the 1 s sleep slice in the
        same loop; that slice exists so `stop()` need not wait out a whole interval. The defect is
        unchanged; only the size of the window is.

        The correction had been made here and nowhere else: `api_routes.topology_links`,
        `ryu_topology.render_links` and this class's own `handle_packet_in` all still asserted the
        1 s figure -- the three places that actually serve or feed the endpoint. Fixed 2026-08-12.
        If you change this number again, grep the package for "topology poll" before you stop.

        Filtering the topology reply is the fix that works with the kernel as it stands, rather than
        against it: an edge the poll never mentions keeps whatever state it was last given. Keyed on
        the source endpoint because that is the key the kernel enables on -- both directions are
        tracked separately, so a one-way failure removes one direction and leaves the other.

        Fifth instance of "should replace, can only add" on this project, and the first one I shipped
        myself: the two halves each only added, so together they could never take anything away.
        """
        with self._liveness_lock:
            down = set()
            for (src, src_port, dst, dst_port), entry in self._link_beacons.items():
                if not entry["down"]:
                    continue
                down.add((src, src_port))

                # The far end of the same physical link, withheld too unless its own direction has
                # live evidence. `add_link` creates *both* directions from a single beacon, so the
                # reverse edge often exists as an inference rather than an observation -- and an
                # inferred direction can never be reported down, because no beacon tuple for it was
                # ever created to time out. Left in, it keeps half the edge lit on a link that is
                # wholly dead: exactly the case where the far switch died, so its beacons never
                # arrived anywhere to be missed.
                #
                # A reverse direction that is genuinely still passing beacons stays reported. That
                # is the one-way failure, and telling the kernel less than we know about it would be
                # its own error.
                reverse = self._link_beacons.get((dst, dst_port, src, src_port))
                if reverse is None or reverse["down"]:
                    down.add((dst, dst_port))
            return down

    def link_liveness(self):
        """
        Per-link beacon evidence, for `GET /p4/switch_state`. Ages, not timestamps, for the same
        reason switch_liveness reports ages. [Co-developed with claude code -- Adam]
        """
        now = self._clock()
        with self._liveness_lock:
            out = {
                f"{s}:{sp}->{d}:{dp}": {
                    "last_beacon_age_s": None if not e.get("seen", True) else round(now - e["at"], 3),
                    "down": e["down"],
                    "reported_to_kernel": e["acked"],
                    # [Co-developed with claude code -- Adam] The
                    # evidence's source, where it came from outside LLDP (`heartbeat`). Absent on
                    # an LLDP entry, so every LLDP fabric's report is exactly what it was.
                    **({"source": e["source"]} if "source" in e else {}),
                }
                for (s, sp, d, dp), e in sorted(self._link_beacons.items())
            }
            # [Co-developed with claude code -- Adam] A declared link has
            # no beacon evidence and no down/up belief -- nothing on its fabric detects either --
            # so it says what it is instead of borrowing the beacon fields' shape. `down: null`,
            # not false: "nobody is checking" is not "checked and up". Only on a fabric that
            # declared its links, so every LLDP fabric's report is exactly what it was.
            for s, sp, d, dp in sorted(self._declared_links):
                out.setdefault(f"{s}:{sp}->{d}:{dp}", {
                    "source": "declared",
                    "last_beacon_age_s": None,
                    "down": None,
                    "reported_to_kernel": False,
                })
            return out

    # --- the external link-state entry --------------------------------------------------------
    # [Co-developed with claude code -- Adam]
    #
    # 🔴 THE ENTRY FOR LINK STATE FROM OUTSIDE THE PIPELINE. Its one caller is the watchdog
    # pass's `_ingest_link_evidence`, which reads the root helper's veth-heartbeat report file
    # and reports every declared direction here with `at`. There is no HTTP route: nothing can
    # POST link state at this proxy (tests/test_link_state_entry.py says both).

    def report_external_link_state(self, src_dpid, src_port, dst_dpid, dst_port, up, source,
                                   at=None):
        """
        One link direction's state, reported by something other than this proxy's LLDP.

        Decided first by whether the link watchdog is running, then by `at`:

          * running, without `at`: the report becomes beacon evidence, and the next
            watchdog pass handles it exactly as it handles a beacon timeout or a returning
            beacon -- `check_link_beacons` flips the belief, `_notify_link` tells the kernel,
            `run_watchdog_pass` reroutes and pushes the paths. The SAME path, not a parallel
            one: a down report is recorded as silence past the link's timeout, an up report as
            a beacon heard now. LLDP stays authoritative where it runs -- a link still beaconing
            comes back up on the next beacon, as it would after any false timeout;
          * not running (no link watchdog was started on this fabric): RECORDED ONLY. No evidence
            is written, no route is touched, the kernel is not told -- there is no watchdog to act
            on it and nothing that would ever take it back. The count is served on
            `GET /p4/switch_state` as `external_link_reports`.

        `at` makes the report evidence AS OF A TIME rather than
        as of now -- what a heartbeat report is: "last heard at t" (`up=True, at=t`), or "not
        heard since t" (`up=False, at=t`, t being the evidence's epoch). See `_enter_evidence`.
        Without `at` the report is evidence as of now. With `at` and the watchdog running -- the
        heartbeat watchdog on a foreign fabric, the only production caller -- `_enter_evidence`
        enters the report as beacon evidence as of `at`, and the same pass judges it as above.

        Returns {"applied": bool, "link": [...], "why": str}.
        """
        link = (int(src_dpid), int(src_port), int(dst_dpid), int(dst_port))
        now = self._clock()
        with self._liveness_lock:
            self._external_reports["received"] += 1
            self._external_reports["last"] = {"link": list(link), "up": bool(up),
                                              "source": str(source)}
            watchdog = self._link_watchdog_running
            if not watchdog:
                self._external_reports["recorded_only"] += 1
            elif at is not None:
                self._enter_evidence(link, bool(up), float(at), str(source))
            else:
                entry = self._link_beacons.get(link)
                if entry is None:
                    entry = self._link_beacons[link] = {"at": now, "down": False,
                                                        "acked": True, "seen": True}
                entry["seen"] = True
                # Silence past the timeout, or a beacon heard now: the two facts the watchdog
                # already knows how to act on.
                entry["at"] = now if up else now - self._link_timeout(entry) - 1.0
                self._external_reports["routed_through_watchdog"] += 1
        if not watchdog:
            print(f"[TopologyManager] external link report {link} up={bool(up)} from {source}: "
                  f"recorded only -- no link watchdog runs on this fabric, so nothing is "
                  f"rerouted and the kernel is not told")
            return {"applied": False, "link": list(link),
                    "why": "no link watchdog on this fabric: recorded, not acted on"}
        return {"applied": True, "link": list(link),
                "why": "entered as beacon evidence; the next watchdog pass reports and reroutes"}

    def external_link_report(self):
        """What `report_external_link_state` was told and did, for `GET /p4/switch_state`."""
        with self._liveness_lock:
            out = dict(self._external_reports)
            out["last"] = None if out["last"] is None else dict(out["last"])
            return out

    # --- the veth heartbeat ----------------------------------------------------------------------
    # [Co-developed with claude code -- Adam]
    #
    # On a foreign fabric the programs carry no controller header, so LLDP cannot run and the
    # beacon watchdog has nothing to judge (it stays named in
    # `control_plane.skipped`). The root helper's heartbeat sends frames over the veths instead
    # and reports what it heard; the watchdog thread below is the SAME thread, the pass the SAME
    # pass, and the evidence enters through report_external_link_state.

    def _enter_evidence(self, link, heard, at, source):
        """`report_external_link_state`'s `at` branch. Caller holds `_liveness_lock`.

        heard: this direction was last heard at `at`. Entered as the beacon's `at`, only ever
        forward -- evidence does not get older by being reported twice.

        not heard: silent since `at` (the evidence's epoch). A direction the watchdog has never
        seen gets `at` with `seen: False`, i.e. the startup grace from that epoch -- the same
        treatment `seed_expected_links` gives a declared link. One it already believes UP moves
        its silence clock forward to the epoch: whatever it did before the epoch nobody was
        listening. One it believes DOWN is not touched: silence is not evidence of recovery, so
        a restarted heartbeat that has not heard a dead link yet does not bring it back.
        """
        entry = self._link_beacons.get(link)
        if entry is None:
            entry = self._link_beacons[link] = {"at": at, "down": False, "acked": True,
                                                "seen": heard}
        elif heard:
            entry["seen"] = True
            entry["at"] = max(entry["at"], at)
        elif not entry["down"]:
            entry["at"] = max(entry["at"], at)
        entry["source"] = source
        self._external_reports["routed_through_watchdog"] += 1

    def attach_link_evidence(self, evidence):
        """Feed every watchdog pass from `evidence` (a `link_heartbeat.HeartbeatEvidence`, or
        anything with its `poll()`) before it judges. Idempotent; see start_heartbeat_watchdog."""
        self._link_evidence = evidence
        self._evidence_judged_at = None

    def heartbeat_evidence(self):
        """The attached evidence, or None on a fabric that has none (every LLDP fabric)."""
        return self._link_evidence

    def start_heartbeat_watchdog(self, path=link_heartbeat.REPORT_PATH,
                                 owner_uid=link_heartbeat.REPORT_OWNER_UID):
        """
        Watch this fabric's DECLARED links with the root helper's heartbeat report, on the one
        watchdog thread. Returns the evidence object.

        The directions are the ones `seed_declared_links` entered -- the package's cables -- so
        the heartbeat judges exactly the edges the kernel was given. The period it is compared
        with is LLDP_BEACON_INTERVAL_S: one constant, not a second copy. Nothing is
        seeded into the evidence map: an entry appears when the report first says something
        about that direction, so before the heartbeat has ever been usable `link_liveness` still
        says `source: declared, down: null` -- nobody has checked.

        One read now, so the fabric's state is known before the first pass; that read judges
        nothing (the first pass, one interval later, does).
        """
        evidence = link_heartbeat.HeartbeatEvidence(
            self.declared_links(), period_s=LLDP_BEACON_INTERVAL_S, clock=self._clock,
            path=path, owner_uid=owner_uid)
        self.attach_link_evidence(evidence)
        evidence.poll()
        self.start_link_watchdog(seed_expected=False)
        return evidence

    def _ingest_link_evidence(self):
        """
        Enter the attached evidence for this pass, and say when to judge it.

        Returns None where no evidence is attached -- the pass then judges at the clock, which is
        every LLDP fabric's pass, unchanged. Otherwise:

          * usable evidence: every declared direction is reported through
            `report_external_link_state(..., at=)`, and the pass judges NOW;
          * no usable evidence (not running, stale, untrusted, another fabric, another period):
            🔴 FROZEN. Nothing is entered, and the pass judges at the clock reading of the last
            pass that had usable evidence -- where every belief already was, so nothing
            transitions, while a report the kernel did not accept is still retried. The
            heartbeat's death is not the network's: judged at the clock, every
            link it stopped hearing would time out together;
          * never usable yet: `_NOTHING_TO_JUDGE`.
        """
        evidence = self._link_evidence
        if evidence is None:
            return None
        _reading, items = evidence.poll()
        if items is None:
            if self._evidence_judged_at is None:
                return _NOTHING_TO_JUDGE
            return self._evidence_judged_at
        now = self._clock()
        for link, heard, at in items:
            self.report_external_link_state(*link, up=heard, source="heartbeat", at=at)
        self._evidence_judged_at = now
        return now
