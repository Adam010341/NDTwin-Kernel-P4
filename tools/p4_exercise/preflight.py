#!/usr/bin/env python3
"""Say, item by item, whether a P4 app package could be brought up -- before it is.

[Co-developed with claude code -- Adam]

    p4_proxy/venv/bin/python tools/p4_exercise/preflight.py <package_dir>

Exit 0 when every check passes, 1 when any fails. Needs no root, no Mininet and no fabric: it
reads files and parses protobuf, which is the whole point -- the failures it is looking for are
exactly the ones that today show up after `ndt up p4` as a switch that came up with an empty
table and a twin that reports zero rather than an error.

Each check prints PASS or FAIL with a reason. A check that cannot be run prints FAIL, never
PASS -- "could not tell" is not "fine". The one exception is the p4c compile, which prints
`NOT COMPILED (p4c-bm2-ss absent)` and does not pass or fail: a machine without the compiler
can still legitimately run a package built from an already-compiled artefact, and claiming a
compile that did not happen is the thing this whole file exists to prevent.

What it does NOT check, said out loud:

  * That the entries would actually be *installed*. This checks that they *could* be, against
    the p4info they came with -- and, when the switch carries its own pipeline (G4), that the
    p4info they came with IS that switch's.
  * That NDTwin's own pipeline can run this program's entries. It cannot, and it is not asked
    to: a switch whose `pipeline` is null runs `ndtwin_switch`, and its entries are still
    checked against the exercise's own p4info because that is the only program they were ever
    written for. That pairing is a package the fabric will bring up and whose entries nothing
    will apply -- which is what `--ndtwin-pipeline` is for and what the proxy discloses.
  * That the two halves of a pipeline came from one compile, in the sense of a build id. There
    is none to compare (see _check_pipelines); what is checked is that every table and action
    the p4info names exists in the bmv2 json, and the p4info's sha256 is printed so the
    question can be settled between two files that both claim to be the same program.
    What IS compared, when p4c is present, is the package's .p4 against its build output: the
    compile this file makes must give the p4info and the bmv2 json `source.p4info` and
    `source.bmv2_json` carry (`build matches source`; `--no-build-match` leaves it out).
  * that a ternary / range / optional entry would MATCH what its author meant. The shape of
    each is checked with the proxy's own `match_shape` (the arity, the encoding, a value with a
    bit outside its mask, a range with low above high, a don't-care written as a zero mask / the
    whole range / an lpm /0, and the priority every such table needs); what the entry selects is
    for the switch.
"""
import argparse
import math
import os
import re
import shutil
import socket
import subprocess
import sys
import tempfile

if __package__ in (None, ""):
    sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    from p4_exercise import common
else:
    from . import common

PASS = "PASS"
FAIL = "FAIL"
INFO = "INFO"

_MAC_RE = re.compile(r"^([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}$")
_IPV4_RE = re.compile(r"^(\d{1,3}\.){3}\d{1,3}$")

#: The two match types this file checks with its own (looser) encoder. TERNARY, RANGE and
#: OPTIONAL go to the proxy's `match_shape`, and anything else is refused with the proxy's
#: own sentence. The first version was exact and lpm only; the rest came later.
_EXACT_OR_LPM = ("EXACT", "LPM")


def match_type_name(value):
    """The p4info name of a MatchField.MatchType number.

    🔴 READ OUT OF THE ENUM, NOT TRANSCRIBED. The numbering is not 0,1,2,3,...: p4info.proto
    skips 1, so the real map is {0: UNSPECIFIED, 2: EXACT, 3: LPM, 4: TERNARY, 5: RANGE,
    6: OPTIONAL}. A transcribed table that assumed the obvious numbering was off by one and
    made this file report every `lpm` entry of exercises/basic as an unsupported TERNARY --
    caught on the first real run, and it would have been a pre-flight that refuses the one
    package stage one exists to bring up.
    """
    from p4.config.v1 import p4info_pb2

    enum = p4info_pb2.MatchField.MatchType
    try:
        return enum.Name(int(value))
    except ValueError:
        return f"match_type {value}"


class Report:
    """The PASS/FAIL table, and the verdict."""

    #: Whether a package with no roles gets the `roles suggestion` row. Off for the package
    #: `ndt up p4 --app <exercise dir>` generates: its user never edits that package.json, and
    #: one_step.py has already printed the choice as ndt flags.
    #: [Co-developed with claude code -- Adam]
    suggest_roles = True

    def __init__(self):
        self.rows = []

    def add(self, status, label, detail=""):
        self.rows.append((status, label, detail))
        return status

    def ok(self, label, detail=""):
        return self.add(PASS, label, detail)

    def bad(self, label, detail=""):
        return self.add(FAIL, label, detail)

    def note(self, label, detail=""):
        return self.add(INFO, label, detail)

    @property
    def failures(self):
        return [r for r in self.rows if r[0] == FAIL]

    def render(self):
        width = max([len(r[1]) for r in self.rows] + [10])
        lines = []
        for status, label, detail in self.rows:
            line = f"  {status:<4}  {label:<{width}}"
            if detail:
                line += f"  {detail}"
            lines.append(line.rstrip())
        return "\n".join(lines)


# --- p4info ----------------------------------------------------------------------------------

class P4InfoIndex:
    """Tables and actions by name, with the same name-or-alias lookup tutorials uses."""

    def __init__(self, p4info):
        self.p4info = p4info

    @classmethod
    def parse(cls, path):
        from google.protobuf import text_format
        from p4.config.v1 import p4info_pb2

        pb = p4info_pb2.P4Info()
        with open(path, encoding="utf-8") as fh:
            # allow_unknown_field: a p4info written by a newer p4c carries fields this
            # protobuf build does not know, and refusing those would make the check fail on
            # the compiler rather than on the package. tutorials' own helper does the same.
            text_format.Merge(fh.read(), pb, allow_unknown_field=True)
        return cls(pb)

    def table(self, name):
        for t in self.p4info.tables:
            if t.preamble.name == name or t.preamble.alias == name:
                return t
        return None

    def action(self, name):
        for a in self.p4info.actions:
            if a.preamble.name == name or a.preamble.alias == name:
                return a
        return None

    def table_names(self):
        return [t.preamble.name for t in self.p4info.tables]


def encoded_width(value, bitwidth):
    """The number of bytes `value` encodes to, or None when it cannot be encoded.

    Same inference as tutorials' `p4runtime_lib/convert.encode`: a MAC string is six bytes, a
    dotted-quad is four, anything else that is a string is assumed already encoded, and an int
    is packed into ceil(bitwidth/8) -- which is where an out-of-range value is caught.
    """
    if isinstance(value, (list, tuple)):
        if len(value) != 1:
            return None
        value = value[0]
    if isinstance(value, bool):
        return None
    if isinstance(value, int):
        if value < 0 or value >= (1 << bitwidth):
            return None
        return math.ceil(bitwidth / 8.0)
    if isinstance(value, str):
        if _MAC_RE.match(value):
            return 6
        if _IPV4_RE.match(value):
            try:
                socket.inet_aton(value)
            except OSError:
                return None
            return 4
        try:
            socket.inet_pton(socket.AF_INET6, value)
            return 16
        except OSError:
            pass
        return len(value.encode("utf-8"))
    return None


def check_value(value, bitwidth):
    """None when the value fits the field, else why not."""
    want = math.ceil(bitwidth / 8.0)
    got = encoded_width(value, bitwidth)
    if got is None:
        return f"{value!r} cannot be encoded into a {bitwidth}-bit field"
    if got != want:
        return (f"{value!r} encodes to {got} byte(s) but the field is {bitwidth} bits "
                f"({want} byte(s))")
    return None


def check_entry(entry, index, where):
    """Everything wrong with one tutorials table entry, as a list of strings."""
    problems = []
    # [Co-developed with claude code -- Adam] A hand-edited runtime file can put anything in the
    # list: say so as a problem, not as an AttributeError out of the tool.
    if not isinstance(entry, dict):
        return [f"{where}: is not an object, it is {type(entry).__name__} ({entry!r:.40})"]
    table_name = entry.get("table")
    table = index.table(table_name) if table_name else None
    if table is None:
        known = ", ".join(index.table_names()[:6]) or "(none)"
        return [f"{where}: table {table_name!r} is not in the p4info (it has: {known})"]

    match_shape = common.import_match_shape()
    kinds = [match_type_name(f.match_type) for f in table.match_fields]
    match = entry.get("match")
    if match and not isinstance(match, dict):
        return [f"{where}: match must be an object of field: value, got {match!r:.40}"]
    # [Co-developed with claude code -- Adam] The proxy takes true or false and nothing else
    # (p4_client.py), so a 1 or a "yes" here would pass pre-flight and be refused at bring-up.
    is_default = entry.get("default_action", False)
    if not isinstance(is_default, bool):
        return [f"{where}: 'default_action' must be true or false, got {is_default!r:.40}"]
    if is_default and match:
        problems.append(f"{where}: a default_action entry cannot also carry a match")
    if not is_default and not match and not match_shape.table_has_priority_column(kinds):
        # On a table with a priority column an entry with no match is a legal catch-all (every
        # field omitted is "any value"); on any other table it names no entry.
        problems.append(f"{where}: neither a match nor default_action -- nothing says which "
                        f"entry of {table_name} this is")

    fields = {f.name: f for f in table.match_fields}
    for field_name, value in (match or {}).items():
        field = fields.get(field_name)
        if field is None:
            known = ", ".join(sorted(fields)) or "(none)"
            problems.append(f"{where}: {table_name} has no match field {field_name!r} "
                            f"(it has: {known})")
            continue
        kind = match_type_name(field.match_type)
        if kind not in _EXACT_OR_LPM:
            # The writer's own check, not a copy of it: the same function builds the entry on
            # the proxy side, so this row and the endpoint's 400/501 say one thing instead of
            # two, and the refusal arrives before the fabric is up rather than one entry at a
            # time after it. [Co-developed with claude code -- Adam]
            try:
                match_shape.shape_field(f"{table_name}.{field_name}", kind, field.bitwidth, value)
            except (match_shape.TableEntryInvalid, match_shape.TableEntryUnsupported) as exc:
                problems.append(f"{where}: {exc}")
            continue
        if kind == "LPM":
            if not (isinstance(value, (list, tuple)) and len(value) == 2):
                problems.append(f"{where}: {field_name} is an lpm match, so its value must be "
                                f"[value, prefix_len]; got {value!r}")
                continue
            addr, prefix = value
            if not isinstance(prefix, int) or isinstance(prefix, bool):
                problems.append(f"{where}: {field_name} prefix length {prefix!r} is not an integer")
            elif not 0 <= prefix <= field.bitwidth:
                # 🔴 A prefix longer than the field is not a near miss. bmv2 takes the mask
                # from this number, and an out-of-range one is either rejected at install time
                # (a switch with no route) or silently truncated (a route that matches the
                # wrong traffic). Neither shows up as an error in the twin.
                problems.append(f"{where}: {field_name} has prefix length {prefix}, which is "
                                f"outside 0..{field.bitwidth} for this field")
            bad = check_value(addr, field.bitwidth)
            if bad:
                problems.append(f"{where}: {field_name} {bad}")
            elif isinstance(prefix, int) and not isinstance(prefix, bool) \
                    and 0 <= prefix <= field.bitwidth:
                # V5 (a /0) and V9 (host bits) only. This file keeps its own looser encoder for
                # exact and lpm values (an IPv6 address passes here and not at the proxy -- a
                # known divergence), so the writer's encoding refusals are not repeated; the
                # two rules below are the ones the writer adds that this file did not have.
                try:
                    match_shape.check_lpm(f"{table_name}.{field_name}",
                                          match_shape.encode_value(addr, field.bitwidth),
                                          prefix, field.bitwidth)
                except match_shape.TableEntryInvalid as exc:
                    if exc.rule in ("V5", "V9"):
                        problems.append(f"{where}: {exc}")
        else:
            if isinstance(value, (list, tuple)) and len(value) != 1:
                problems.append(f"{where}: {field_name} is an exact match but its value is a "
                                f"list of {len(value)}")
                continue
            bad = check_value(value, field.bitwidth)
            if bad:
                problems.append(f"{where}: {field_name} {bad}")

    # V8: an EXACT field cannot be left out of a match entry.
    exact_missing = [f.name for f, kind in zip(table.match_fields, kinds)
                     if kind == "EXACT" and f.name not in (match or {})]
    if exact_missing and not is_default and (match or match_shape.table_has_priority_column(kinds)):
        problems.append(f"{where}: {table_name}: {exact_missing} is an EXACT field and an entry "
                        f"cannot leave one out")
    # V6: the priority, from the same function the writer uses.
    try:
        match_shape.shape_priority(table_name, kinds, entry.get("priority"), is_default)
    except match_shape.TableEntryInvalid as exc:
        problems.append(f"{where}: {exc}")

    action_name = entry.get("action_name")
    action = index.action(action_name) if action_name else None
    if action is None:
        problems.append(f"{where}: action {action_name!r} is not in the p4info")
        return problems
    allowed = {ref.id for ref in table.action_refs}
    if allowed and action.preamble.id not in allowed:
        problems.append(f"{where}: {table_name} does not list {action_name!r} among its actions")

    params = {p.name: p for p in action.params}
    given = entry.get("action_params") or {}
    if not isinstance(given, dict):
        problems.append(f"{where}: action_params must be an object, got {given!r:.40}")
        return problems
    for missing in sorted(set(params) - set(given)):
        problems.append(f"{where}: action {action_name} needs a parameter {missing!r}")
    for extra in sorted(set(given) - set(params)):
        known = ", ".join(sorted(params)) or "(none)"
        problems.append(f"{where}: action {action_name} has no parameter {extra!r} "
                        f"(it has: {known})")
    for pname, pvalue in given.items():
        param = params.get(pname)
        if param is None:
            continue
        bad = check_value(pvalue, param.bitwidth)
        if bad:
            problems.append(f"{where}: {action_name}.{pname} {bad}")
    return problems


# --- the checks ------------------------------------------------------------------------------

def _key_number(key):
    """A switch key as the number it spells, or None when it does not spell one.

    [Co-developed with claude code -- Adam]
    Only ASCII digits are read as a dpid. `str.isdigit()` is also true of `"\u00b2"` and the
    other superscripts, which `int()` then refuses; `isdecimal()` lets through digits of other
    scripts, which `int()` reads (app_package.load reads such a key as a dpid too). This is
    stricter than the loader on purpose: a key like that is a bad key here (`switches keys`
    says so), never a ValueError. Every place that turns a package.json switch key into an
    int goes through here.
    """
    text = str(key)
    if not (text.isascii() and text.isdecimal()):
        return None
    try:
        return int(text)
    except ValueError:                    # more digits than int() will read
        return None


def _key_order(key):
    """Sort key for a switch key: numeric keys in order, anything else last.

    [Co-developed with claude code -- Adam]
    """
    number = _key_number(key)
    return (number if number is not None else 1 << 30, str(key))


def _dpid_order(item):
    """Sort key for a `(dpid_key, ...)` pair: numeric keys in order, anything else last.

    [Co-developed with claude code -- Adam]
    package.json's switch keys are checked by `switches keys`, which reports a non-number as a
    FAIL row; every later check that walks the switches in order must survive the same file
    rather than raise a ValueError from `int()`.
    """
    return _key_order(item[0])


def _check_shape(report, package):
    """False (after a FAIL row each) when a section every later check reads has the wrong type.

    [Co-developed with claude code -- Adam]
    The checks below index into these sections with `.get` and `.items()`; a hand-edited
    package.json that makes one a list or a string is an operator's typo and gets a row that
    names the section, not an AttributeError. Only a TRUTHY wrong-typed value is flagged: an
    empty one (`""`, `[]`) is what the checks below already read as "absent", and the loader
    does too.
    """
    ok = True
    for key in ("source", "control_plane", "bmv2", "hosts", "switches"):
        value = package.get(key)
        if value and not isinstance(value, dict):
            report.bad(key, f"must be an object, got {type(value).__name__}")
            ok = False
    links = package.get("links")
    if links and not isinstance(links, list):
        report.bad("links", f"must be a list, got {type(links).__name__}")
        ok = False
    # Each entry of the two maps the checks walk with `.get`.
    for key, noun in (("switches", "switch"), ("hosts", "host")):
        entries = package.get(key)
        for name, spec in (entries.items() if isinstance(entries, dict) else ()):
            if spec and not isinstance(spec, dict):
                report.bad(key, f"{noun} {name!r} must be an object, got {type(spec).__name__}")
                ok = False
    # Every value the checks join onto the package directory is a path, and a path is a string.
    # [Co-developed with claude code -- Adam]
    # A list or a number there would reach os.path.isabs / os.path.join and raise a TypeError;
    # it gets a row naming the field instead. As with the sections above, only a TRUTHY value
    # is flagged: an empty one is what the checks already read as "no path".
    for section, field, value in _path_fields(package):
        if value and not isinstance(value, str):
            report.bad(section, f"{field} is not a path string, it is {type(value).__name__}")
            ok = False
    return ok


def _path_fields(package):
    """(row label, field name, value) for each path package.json names, as written.

    [Co-developed with claude code -- Adam]
    """
    fields = [("topology", "topology", package.get("topology"))]
    source = package.get("source")
    for key in ("topology_json", "p4", "p4info", "bmv2_json"):
        if isinstance(source, dict):
            fields.append(("source", f"source.{key}", source.get(key)))
    switches = package.get("switches")
    for name, spec in (switches.items() if isinstance(switches, dict) else ()):
        if isinstance(spec, dict):
            fields.append(("switches", f"switches[{name}].entries", spec.get("entries")))
    return fields


def run(package_dir, report=None, compile_p4=True, suggest_roles=True, compare_build=True,
        telemetry=None):
    """Fill a Report for this package directory. Returns the Report.

    `compare_build` is the one switch on the p4c row's second half (`build matches source`);
    see _check_compile.

    [Co-developed with claude code -- Adam]
    `telemetry` is the word `ndt up p4 --telemetry` was given, or None when there was no flag
    (see _check_telemetry).
    """
    report = report or Report()
    report.suggest_roles = suggest_roles
    package_dir = os.path.abspath(package_dir)
    pkg_path = os.path.join(package_dir, "package.json")
    if not os.path.isfile(pkg_path):
        report.bad("package.json", f"not at {pkg_path}")
        return report
    try:
        package = common.load_json(pkg_path)
    except ValueError as exc:
        report.bad("package.json", f"does not parse: {exc}")
        return report
    if not isinstance(package, dict):
        report.bad("package.json", f"is {type(package).__name__}, not an object")
        return report

    fmt = package.get("format")
    if fmt == common.PACKAGE_FORMAT:
        report.ok("format", f"{fmt}")
    else:
        report.bad("format", f"is {fmt!r}, this tool writes and reads format "
                             f"{common.PACKAGE_FORMAT}")
        return report

    report.note("name", str(package.get("name")))
    if not _check_shape(report, package):
        return report
    _check_control_plane(report, package)
    referenced = _check_referenced_files(report, package_dir, package)
    model = _check_topology(report, package_dir, package)
    _check_switch_ports(report, package)
    _check_bmv2_ports(report, package, model)
    _check_hosts(report, package, model)
    pipeline_p4info = _check_pipelines(report, package_dir, package)
    used_p4info = _check_entries(report, package_dir, package, referenced)
    _check_entries_are_for_this_pipeline(report, used_p4info, pipeline_p4info)
    _check_roles(report, package_dir, package, model, pipeline_p4info, referenced)
    _check_telemetry(report, package_dir, package, pipeline_p4info, requested=telemetry)
    _check_pre_entries(report, package_dir, package, model, referenced)
    _check_port_block(report, package)
    _check_compile(report, package_dir, package, compile_p4, compare_build)
    return report


# --- roles.ipv4_route ---------------------------------------------------------------------------
#
# [Co-developed with claude code -- Adam]
#
# 🔴 THE SAME TWO FUNCTIONS THE PROXY RUNS. The shape goes through `app_package.parse_roles` and
# every p4info through `proxy_agent/route_binding.resolve` -- the loader's and the client
# factory's own code, imported by path -- so a package this table passes is one the proxy starts
# on, and one it fails is refused at bring-up with the same sentence (2.1-4).
#
# 🔴 THE HEURISTIC LIVES HERE AND NOWHERE ELSE (2.1-6). A foreign pipeline with no `roles` whose
# p4info has a table that LOOKS like a destination route table gets one INFO line: the block an
# author could paste. It is never fatal and never consulted by the proxy -- a name is not
# consent.
#
# [Co-developed with claude code -- Adam]
# Its one other caller is `convert.py --auto-role` (what `ndt up p4 --app <exercise dir>` runs),
# which writes the block into package.json when exactly ONE candidate qualifies, with owner
# `package` unless told otherwise: NDTwin then only reads that table to compute flow paths and
# writes nothing into it, so the name is used for reading, not taken as consent to write. The
# written block is then resolved by route_binding.resolve at pre-flight and at proxy start like
# any hand-written one.


def _roles_max_port(model, dpid):
    # A non-numeric switch key is reported by `switches keys`; it has no ports to look up.
    number = _key_number(dpid)
    ports = (_switch_ports(model).get(number)
             if model and number is not None else None)
    return max(ports) if ports else None


def route_role_candidates(route_binding, p4infos, model, rejected=None):
    """Every roles.ipv4_route that every foreign p4info resolves, in name order. The one heuristic.

    `p4infos` is {dpid: P4Info message} for the switches that run the package's own program;
    `model` is the NDTwin topology model, for each switch's highest port. Each candidate carries
    owner `ndtwin`, the stricter of the two owners to resolve.
    [Co-developed with claude code -- Adam]
    A table shaped like a route that `route_binding.resolve` refuses (a port parameter too
    narrow for the topology's highest port, say) is not a candidate; with a `rejected` list
    passed in, it is appended there as (role, the refusal's own sentence), so a caller can say
    why no role was found instead of saying nothing was shaped like one.
    """
    from p4.config.v1 import p4info_pb2

    lpm = p4info_pb2.MatchField.LPM
    shared = None
    for dpid, p4info in p4infos.items():
        found = set()
        for table in p4info.tables:
            fields = list(table.match_fields)
            if len(fields) != 1 or fields[0].match_type != lpm or fields[0].bitwidth != 32:
                continue
            refs = {ref.id for ref in table.action_refs}
            for action in p4info.actions:
                params = list(action.params)
                if action.preamble.id not in refs or len(params) != 2:
                    continue
                macs = [p for p in params if p.bitwidth == 48]
                if len(macs) != 1:
                    continue
                port = [p for p in params if p is not macs[0]][0]
                found.add((table.preamble.name, fields[0].name, action.preamble.name,
                           macs[0].name, port.name))
        shared = found if shared is None else shared & found
    out = []
    for table, field, action, mac, port in sorted(shared or ()):
        role = {"owner": "ndtwin", "table": table, "match_field": field, "action": action,
                "params": {"dst_mac": mac, "port": port}}
        try:
            for dpid, p4info in p4infos.items():
                route_binding.resolve(role, p4info, max_port=_roles_max_port(model, dpid))
        except route_binding.RouteBindingError as exc:
            if rejected is not None:
                rejected.append((role, str(exc)))
            continue
        out.append(role)
    return out


def _suggest_route_role(route_binding, p4infos, model):
    """The first of route_role_candidates, or None: the block pre-flight prints."""
    for role in route_role_candidates(route_binding, p4infos, model):
        return role
    return None


def suggestion_detail(suggestion):
    """The `roles suggestion` row's text for the heuristic's role, offered with owner package.

    [Co-developed with claude code -- Adam]
    Owner package because that is what a role without an owner means: the author keeps the table
    and NDTwin only reads it, to compute flow paths. owner ndtwin is named as the other choice.
    """
    import json as _json

    block = {"ipv4_route": dict(suggestion, owner="package")}
    return ("no roles declared, so NDTwin binds none of this program's tables. Its p4info has a "
            "destination-route-shaped table on every switch; to let NDTwin read it for flow "
            "paths, add to package.json: \"roles\": "
            + _json.dumps(block, sort_keys=False)
            + " (owner package: NDTwin only reads that table; owner ndtwin instead makes NDTwin "
              "write it, and the package's own entries for it must then go -- convert.py "
              "--role-ipv4-route takes them out)")


def _chain_rows(report, route_binding, bound):
    """The rows for a route through a next-hop table: what every switch resolved to, and the next
    table's actions the twin does not follow. [Co-developed with claude code -- Adam]"""
    first = bound[0][1]
    report.ok("roles.ipv4_route resolves",
              f"{len(bound)} switch(es): {route_binding.describe_chain(first)}")
    if first.next_unfollowed:
        names = sorted(n.rsplit(".", 1)[-1] for n in first.next_unfollowed)
        one = len(names) == 1
        report.note("roles.ipv4_route not followed",
                    f"{first.next_table}'s {', '.join(names)} take{'s' if one else ''} no "
                    f"parameter {first.next_port_param!r}: a route whose next id names a row "
                    f"with {'that action' if one else 'one of those actions'} is left out of "
                    f"/stats/flow and counted in unrendered_entries")


def _check_roles(report, package_dir, package, model, pipeline_p4info, referenced):
    """`roles`: its shape, every foreign switch's binding, and the owned table's entries."""
    import json as _json

    raw = package.get("roles")
    route_binding = common.import_route_binding()
    p4infos = {}
    for dpid, path in pipeline_p4info.items():
        try:
            p4infos[dpid] = P4InfoIndex.parse(path).p4info
        except Exception:  # noqa: BLE001 -- _check_pipelines already reported it
            continue

    if raw is None:
        if not p4infos:
            return
        # [Co-developed with claude code -- Adam] No suggestion on an external control plane
        # (a role there binds nothing: the exercise's controller owns every table), and none
        # when the caller has already said what to do (Report.suggest_roles).
        mode = (package.get("control_plane") or {}).get("mode")
        if mode == "external" or not report.suggest_roles:
            return
        suggestion = _suggest_route_role(route_binding, p4infos, model)
        if suggestion is not None:
            report.note("roles suggestion",
                        suggestion_detail(suggestion))
        return

    app_package = common.import_app_package()
    try:
        roles = app_package.parse_roles(raw, "package.json")
    except app_package.AppPackageError as exc:
        report.bad("roles", str(exc))
        return
    role = roles.ipv4_route if roles is not None else None
    if role is None:
        report.note("roles", "declares no ipv4_route")
        return
    if (package.get("control_plane") or {}).get("mode") == "external":
        report.note("roles.ipv4_route",
                    "carried, and bound to nothing: control_plane.mode is external, so the "
                    "exercise's own controller owns every table and NDTwin writes none")
    own = sorted((package.get("switches") or {}).items(), key=_dpid_order)
    own = [k for k, v in own if (v or {}).get("pipeline")]
    if not own:
        report.note("roles.ipv4_route",
                    "applies to no switch: every switch runs NDTwin's own pipeline, which is "
                    "always bound to NDTwin's own table")
        return

    problems, bound = [], []
    for dpid in own:
        p4info = p4infos.get(str(dpid))
        if p4info is None:
            problems.append(f"s{dpid}: its pipeline did not pass (see 'switches pipeline'), so "
                            f"roles.ipv4_route cannot be checked against it")
            continue
        try:
            binding = route_binding.resolve(role.as_manifest(), p4info,
                                            max_port=_roles_max_port(model, dpid),
                                            where=f"s{dpid}: roles.ipv4_route")
        except route_binding.RouteBindingError as exc:
            problems.append(str(exc))
            continue
        bound.append((dpid, binding))
    if problems:
        report.bad("roles.ipv4_route resolves", f"{len(problems)} switch(es); first: "
                                                f"{problems[0]}")
        for extra in problems[1:4]:
            report.bad("", extra)
        if len(problems) > 4:
            report.bad("", f"... and {len(problems) - 4} more")
    elif bound[0][1].next_table is not None:
        _chain_rows(report, route_binding, bound)
    else:
        first = bound[0][1]
        report.ok("roles.ipv4_route resolves",
                  f"{len(bound)} switch(es): {first.table} {first.match_field} -> "
                  f"{first.action}({first.dst_mac_param}, {first.port_param} "
                  f"bit<{first.port_bitwidth}>), owner {first.owner}")

    if not bound:
        # Nothing resolved, so there is no owned table to check entries against -- saying
        # "the owned table has no package entries" about a table the program does not have
        # would be a green row about nothing. [Co-developed with claude code -- Adam]
        return
    if role.owner != route_binding.OWNER_NDTWIN:
        report.note("roles.ipv4_route owner",
                    "package: the author owns the table; NDTwin reads and renders it and "
                    "writes nothing, so NDTwin's route writes to these switches answer 501")
        return
    # 🔴 2.1-5: NDTwin owns the table exclusively, so the package may not
    # declare match entries for it -- each one named. A default action is not a route and stays.
    owned, defaults = [], []
    for dpid, _binding in bound:
        path = referenced.get(f"switches[{dpid}].entries")
        if path is None:
            continue
        try:
            conf = common.load_json(path)
        except ValueError:
            continue              # already reported by 'entries match p4info'
        if not isinstance(conf, dict):
            continue              # ... and so is a file that is not an object
        names = {role.table}
        index_path = pipeline_p4info.get(str(dpid))
        if index_path:
            try:
                table = P4InfoIndex.parse(index_path).table(role.table)
            except Exception:  # noqa: BLE001
                table = None
            if table is not None:
                names = {table.preamble.name, table.preamble.alias} - {""}
        # [Co-developed with claude code -- Adam]
        listed = conf.get("table_entries") or []
        if not isinstance(listed, list):
            continue              # ... and so is a table_entries that is not a list
        for i, entry in enumerate(listed):
            # A table named by a list or an object is not in `names`, and is not hashable either.
            table_name = entry.get("table") if isinstance(entry, dict) else None
            if not isinstance(table_name, str) or table_name not in names:
                continue
            if entry.get("default_action"):
                defaults.append(f"s{dpid} entry {i}: default action "
                                f"{entry.get('action_name')}")
            else:
                owned.append(f"s{dpid} entry {i}: {entry.get('table')} "
                             f"{_json.dumps(entry.get('match'), sort_keys=True)} -> "
                             f"{entry.get('action_name')}")
    if owned:
        report.bad("owned table has no package entries",
                   f"{len(owned)} match entr{'y' if len(owned) == 1 else 'ies'} for "
                   f"{role.table}, which roles.ipv4_route gives to NDTwin: {owned[0]}")
        for extra in owned[1:]:
            report.bad("", extra)
    else:
        report.ok("owned table has no package entries",
                  f"{role.table} is NDTwin's on {len(bound)} switch(es)")
    if defaults:
        report.note("owned table default action",
                    f"kept on {len(defaults)} switch(es) (a default is not a route): "
                    f"{'; '.join(defaults[:4])}")


# --- telemetry ----------------------------------------------------------------------------

#: The words a package may declare, and what each one resolves to per switch. Spelled here as
#: well as in the proxy because pre-flight runs BEFORE the fabric exists and must refuse a
#: package the proxy would refuse to start on -- a refusal at bring-up costs a tmux pane full of
#: half-started switches and a `ndt down`. [Co-developed with claude code -- Adam]
TELEMETRY_WORDS = ("auto", "none", "cooperative", "link")

#: The five @controller_header("packet_in") fields the cooperative path needs, by name. The
#: proxy looks them up by name (sflow_emitter.packet_in_metadata_ids) because their ids are
#: positional; so does this.
PACKET_IN_FIELDS = ("reason", "ingress_port", "egress_port", "frame_length", "sampling_rate")


def packet_in_fields(p4info):
    """The names inside this p4info's `packet_in` controller header, as a set (empty if none)."""
    for entry in getattr(p4info, "controller_packet_metadata", []):
        if entry.preamble.name == "packet_in" or entry.preamble.alias == "packet_in":
            return {m.name for m in entry.metadata}
    return set()


def _check_telemetry(report, package_dir, package, pipeline_p4info, requested=None):
    """`telemetry.source`, and whether the pipelines can carry what it asks for.

    [Co-developed with claude code -- Adam]
    🔴 `cooperative` ON A PROGRAM WITH NO CONTROLLER HEADER IS THE CASE THIS EXISTS FOR. Such a
    fabric comes up, pushes its pipelines, accepts a clone session into the PRE (a clone session
    is a target object, so bmv2 takes it against any program) and then reports zero samples for
    the entire run -- every step green, every link reading zero, and zero is what an idle fabric
    reads too. The proxy refuses to start on it; this says so before the switches are launched.

    Only the package is consulted, never the `telemetry_override` knob: the knob is this
    machine's state at bring-up time and pre-flight is a statement about a package directory,
    which somebody may be checking on another machine entirely.

    [Co-developed with claude code -- Adam]
    `requested` is the word of `ndt up p4 --telemetry`, which the bring-up writes into that knob
    and which then outranks the package's own declaration -- unless it is `auto`, which is the
    knob's "no opinion" and leaves the declaration in force. So the source resolved here is the
    one the bring-up will resolve: the flag, else the package's `telemetry.source`, else `auto`.
    Without a flag every row below is the one this function always gave.
    """
    telemetry = package.get("telemetry")
    if telemetry is None:
        report.note("telemetry.source", "not declared (auto: NDTwin's pipeline gets the "
                                        "cooperative path, anybody else's gets link telemetry)")
        source = "auto"
    elif not isinstance(telemetry, dict):
        report.bad("telemetry", f"{telemetry!r} is not an object with a 'source'")
        return
    else:
        source = telemetry.get("source")
        if source in TELEMETRY_WORDS:
            report.ok("telemetry.source", str(source))
        else:
            report.bad("telemetry.source",
                       f"{source!r} is not one of {', '.join(TELEMETRY_WORDS)}. A fabric started "
                       f"on a word nobody reads samples nothing and reports zero, which is "
                       f"indistinguishable from a fabric with no traffic")
            return

    flagged = False
    if requested is not None:
        if requested not in TELEMETRY_WORDS:
            report.bad("telemetry flag",
                       f"--telemetry {requested!r} is not one of {', '.join(TELEMETRY_WORDS)}")
            return
        if requested != "auto":
            report.note("telemetry flag", f"--telemetry {requested} (outranks what the "
                                          f"package declares: {source})")
            source = requested
            flagged = True

    if source != "cooperative":
        return

    # Every switch that carries its OWN program has to declare the header. A switch with
    # `pipeline: null` runs ndtwin_switch.p4, which declares it by construction -- and the
    # package directory does not carry that artefact, so there is nothing here to read.
    missing = []
    for dpid, rel in sorted(pipeline_p4info.items(), key=_dpid_order):
        try:
            index = P4InfoIndex.parse(rel)
        except Exception as exc:  # noqa: BLE001 -- already reported by _check_pipelines
            missing.append(f"s{dpid}: p4info unreadable ({type(exc).__name__})")
            continue
        absent = [name for name in PACKET_IN_FIELDS
                  if name not in packet_in_fields(index.p4info)]
        if absent:
            missing.append(f"s{dpid}: no {', '.join(absent)} in its packet_in header")
    if missing:
        if flagged:
            way_out = ("Include p4_proxy/p4_src/ndtwin_telemetry.p4 in the program, or ask "
                       "for --telemetry link or none")
        else:
            way_out = ("Include p4_proxy/p4_src/ndtwin_telemetry.p4 in the program, or "
                       "declare telemetry.source 'link' or 'none'")
        asked = "asked for with --telemetry cooperative: " if flagged else ""
        report.bad("telemetry cooperative is possible",
                   f"{asked}{len(missing)} switch(es) run a program that cannot clone to the "
                   f"CPU port: {'; '.join(missing[:3])}. {way_out}")
    else:
        report.ok("telemetry cooperative is possible",
                  f"every switch's p4info declares the five packet_in fields")


# --- the PRE entries a runtime file declares ------------------------------------


def _switch_ports(model):
    """{dpid: {port numbers the model gives that switch}}, from the reader's own output."""
    ports = {}
    if not model:
        return ports
    reads = model.get("reads") or {}
    for dpid, _name in reads.get("switches") or ():
        ports.setdefault(dpid, set())
    for a_dpid, a_port, b_dpid, b_port in reads.get("switch_links") or ():
        ports.setdefault(a_dpid, set()).add(a_port)
        ports.setdefault(b_dpid, set()).add(b_port)
    for _host, dpid, port in reads.get("host_links") or ():
        ports.setdefault(dpid, set()).add(port)
    return ports


def _check_pre_entries(report, package_dir, package, model, referenced):
    """`multicast_group_entries` and `clone_session_entries`, against the model's own ports.

    [Co-developed with claude code -- Adam]
    A multicast group replicating to a port the fabric does not build is not an error at the
    switch: the PRE accepts the group, replicates into a port that carries nothing, and the
    host that should have received the packet does not. Which is exactly what a missing group
    looks like, and exactly what a wrong forwarding rule looks like. So the ports are checked
    against the model that will be built rather than against the switch that does not exist yet.

    The CPU port is the one legitimate exception: it is not a link, so no model edge names it,
    and a clone session's whole purpose is to replicate to it.
    """
    switches = package.get("switches") or {}
    ports = _switch_ports(model)
    cpu_port = (package.get("bmv2") or {}).get("cpu_port")
    problems, totals = [], {"multicast": 0, "clone": 0}

    for dpid, spec in sorted(switches.items(), key=_dpid_order):
        if not (spec or {}).get("entries"):
            continue
        path = referenced.get(f"switches[{dpid}].entries")
        if path is None:
            continue              # already reported by 'referenced files'
        try:
            conf = common.load_json(path)
        except ValueError:
            continue              # already reported by 'entries match p4info'
        if not isinstance(conf, dict):
            continue              # ... and so is a file that is not an object
        number = _key_number(dpid)
        known = ports.get(number, set()) if number is not None else set()

        # [Co-developed with claude code -- Adam]
        groups = conf.get("multicast_group_entries") or []
        if not isinstance(groups, list):
            problems.append(f"s{dpid}: multicast_group_entries is not a list, it is "
                            f"{type(groups).__name__}")
            groups = []
        for i, entry in enumerate(groups):
            totals["multicast"] += 1
            where = f"s{dpid} multicast entry {i}"
            if not isinstance(entry, dict):
                problems.append(f"{where}: not an object")
                continue
            gid = entry.get("multicast_group_id")
            if isinstance(gid, bool) or not isinstance(gid, int) or gid < 1:
                problems.append(
                    f"{where}: multicast_group_id {gid!r} is not a positive integer "
                    f"(P4Runtime numbers groups from 1; 0 means 'do not multicast')")
            replicas = entry.get("replicas")
            if not isinstance(replicas, list) or not replicas:
                problems.append(f"{where}: declares no replicas, so the group would drop every "
                                f"packet sent to it")
                continue
            seen = set()
            for j, replica in enumerate(replicas):
                if not isinstance(replica, dict) or "egress_port" not in replica:
                    problems.append(f"{where} replica {j}: no egress_port")
                    continue
                port = replica.get("egress_port")
                instance = replica.get("instance", 1)
                if isinstance(port, bool) or not isinstance(port, int):
                    problems.append(f"{where} replica {j}: egress_port {port!r} is not a port "
                                    f"number")
                    continue
                if isinstance(instance, bool) or not isinstance(instance, int):
                    problems.append(f"{where} replica {j}: instance {instance!r} is not an "
                                    f"integer")
                    continue
                if instance < 0:          # the proxy refuses it too (p4_client.py)
                    problems.append(f"{where} replica {j}: instance {instance} is negative; "
                                    f"P4Runtime instances are unsigned")
                    continue
                if known and port not in known and port != cpu_port:
                    problems.append(
                        f"{where} replica {j}: egress_port {port} is not a port s{dpid} has -- "
                        f"the model gives it {sorted(known)}. The PRE would accept this group "
                        f"and replicate into nothing")
                if (port, instance) in seen:
                    problems.append(
                        f"{where} replica {j}: (egress_port {port}, instance {instance}) is "
                        f"declared twice, and the PRE holds one replica for the pair -- the "
                        f"group would be smaller than it looks")
                seen.add((port, instance))

        clones = conf.get("clone_session_entries") or []
        if not isinstance(clones, list):
            problems.append(f"s{dpid}: clone_session_entries is not a list, it is "
                            f"{type(clones).__name__}")
            clones = []
        for i, entry in enumerate(clones):
            totals["clone"] += 1
            where = f"s{dpid} clone session entry {i}"
            if not isinstance(entry, dict):
                problems.append(f"{where}: not an object")
                continue
            sid = entry.get("clone_session_id", entry.get("session_id"))
            if isinstance(sid, bool) or not isinstance(sid, int) or sid < 1:
                problems.append(f"{where}: clone_session_id {sid!r} is not a positive integer")
            listed = entry.get("replicas") or []
            if not isinstance(listed, list):
                problems.append(f"{where}: replicas is not a list, it is "
                                f"{type(listed).__name__}")
                listed = []
            for j, replica in enumerate(listed):
                if not isinstance(replica, dict) or "egress_port" not in replica:
                    problems.append(f"{where} replica {j}: no egress_port")
                    continue
                port = replica.get("egress_port")
                if isinstance(port, bool) or not isinstance(port, int):
                    problems.append(f"{where} replica {j}: egress_port {port!r} is not a port "
                                    f"number")
                    continue
                if known and port not in known and port != cpu_port:
                    problems.append(
                        f"{where} replica {j}: egress_port {port} is neither a port s{dpid} has "
                        f"nor this package's bmv2.cpu_port ({cpu_port})")

    if not totals["multicast"] and not totals["clone"] and not problems:
        report.note("PRE entries", "none declared (no multicast group, no clone session)")
        return
    if problems:
        report.bad("PRE entries", f"{len(problems)} problem(s); first: {problems[0]}")
        for extra in problems[1:4]:
            report.bad("", extra)
        if len(problems) > 4:
            report.bad("", f"... and {len(problems) - 4} more")
    else:
        report.ok("PRE entries",
                  f"{totals['multicast']} multicast group(s) and {totals['clone']} clone "
                  f"session(s); every replica names a port the model builds")


# --- the per-switch pipeline -------------------------------------------------------------------

def bmv2_json_names(bmv2):
    """(table names, action names) a compiled bmv2 JSON declares.

    Tables live under `pipelines[].tables[].name` (ingress and egress are separate pipelines)
    and actions at the top level. Both are the fully-qualified P4 names -- `MyIngress.ipv4_lpm`,
    `MyIngress.ipv4_forward`, `NoAction` -- which is the same spelling p4info's
    `preamble.name` uses, so the two are directly comparable.
    """
    tables = set()
    for pipe in bmv2.get("pipelines") or []:
        for table in (pipe or {}).get("tables") or []:
            if isinstance(table, dict) and table.get("name"):
                tables.add(table["name"])
    actions = {a["name"] for a in (bmv2.get("actions") or [])
               if isinstance(a, dict) and a.get("name")}
    return tables, actions


def _sha16(path):
    import hashlib

    with open(path, "rb") as fh:
        return hashlib.sha256(fh.read()).hexdigest()[:16]


def pipeline_path_problem(package_dir, rel):
    """Why `rel` is not a usable pipeline path for this package, or None when it is.

    [Co-developed with claude code -- Adam]
    🔴 THE SAME THREE RULES THE LOADER ENFORCES, IN THE SAME ORDER -- relative, present, inside
    the package -- because a pre-flight that is more permissive than the loader is worse than no
    pre-flight at all. It hands an operator a green table and then `ndt up p4 --app <dir>` dies
    in `app_package.load` (p4_proxy/mininet/app_package.py, `_carried_by_the_package`), with
    `mn -c` possibly already run, over a package this tool just approved. The whole reason this
    file exists is to move refusals to the moment the operator is still holding the package.

    Absolute paths and `../` escapes are the two that matter: a pipeline is CARRIED BY the
    package, so that copying the package to another machine copies the program with it. One
    that points at `~/tutorials/exercises/firewall/build/firewall.json` passes every check on
    the machine that built it and loads a different program, or nothing, anywhere else.
    """
    if not isinstance(rel, str):
        # [Co-developed with claude code -- Adam]
        return f"{rel!r} is not a path string, it is {type(rel).__name__}"
    if os.path.isabs(rel):
        return (f"{rel} is an absolute path. A pipeline is carried by the package and named "
                f"relative to the package directory, so that moving the package moves the "
                f"program with it -- app_package.load refuses this, and this package would "
                f"fail at `ndt up p4 --app`, not here")
    path = os.path.join(package_dir, rel)
    if not os.path.isfile(path):
        return f"{rel} is not at {path}"
    root, real = os.path.realpath(package_dir), os.path.realpath(path)
    if not (real == root or real.startswith(root + os.sep)):
        return (f"{rel} resolves to {real}, which is OUTSIDE the package directory {root}. A "
                f"pipeline must be relative to the package and inside it -- app_package.load "
                f"refuses this, and this package would fail at `ndt up p4 --app`, not here")
    return None


def _check_pipelines(report, package_dir, package):
    """Each switch's own program. Returns {dpid: realpath of its p4info} for the ones that pass.

    [Co-developed with claude code -- Adam]
    🔴 THE TWO HALVES HAVE TO BE ONE COMPILE. bmv2 is launched with the json and the proxy
    pushes the p4info; if they came from different builds the switch runs one program while
    every table id, action id and field id the controller uses belongs to another. What that
    looks like afterwards is not a crash -- it is `INVALID_ARGUMENT` on some writes, silence on
    the rest, and a data plane that forwards the wrong traffic.

    There is no sha to compare them by: p4c writes no build id into either file, and the bmv2
    json's own sha is not even stable for one program (it embeds the absolute source path in
    `program`, so the same .p4 compiled in two directories gives two shas -- measured earlier).
    What CAN be checked without running anything is containment: every table and every action
    the p4info names must exist in the json, because the json is the full program and the
    p4info is the externally-visible subset of it. A p4info from a different program
    almost always names something the json does not.

    The p4info's OWN sha is stable, and it is printed: it is the identifier to quote when
    asking "is this the program the entries were written for", and it is printed for exactly
    that reason. The json's `program` field -- an absolute path into whoever's home directory
    compiled it -- is printed as information, never compared.
    """
    switches = package.get("switches") or {}
    named = {k: (v or {}).get("pipeline") for k, v in switches.items()}
    named = {k: p for k, p in named.items() if p is not None}
    if not named:
        report.ok("switches pipeline", "all null (every switch runs NDTwin's own artefact)")
        return {}

    problems, resolved, notes = [], {}, []
    for key in sorted(named, key=_key_order):
        spec, where = named[key], f"s{key}"
        if not isinstance(spec, dict):
            problems.append(f"{where}: pipeline is a {type(spec).__name__}, not an object with "
                            f"'p4info' and 'bmv2_json'")
            continue
        absent = [k for k in ("p4info", "bmv2_json") if not spec.get(k)]
        if absent:
            problems.append(f"{where}: pipeline names no {absent}; both halves are required")
            continue
        paths = {}
        for k in ("p4info", "bmv2_json"):
            rel = spec[k]
            bad = pipeline_path_problem(package_dir, rel)
            if bad:
                problems.append(f"{where}: pipeline.{k} {bad}")
                continue
            paths[k] = os.path.join(package_dir, rel)
        if len(paths) != 2:
            continue
        try:
            index = P4InfoIndex.parse(paths["p4info"])
        except Exception as exc:  # noqa: BLE001 -- an unreadable p4info is a FAIL, not a crash
            problems.append(f"{where}: pipeline.p4info {spec['p4info']} does not parse: "
                            f"{type(exc).__name__}: {exc}")
            continue
        try:
            bmv2 = common.load_json(paths["bmv2_json"])
        except ValueError as exc:
            problems.append(f"{where}: pipeline.bmv2_json {spec['bmv2_json']} does not parse: "
                            f"{exc}")
            continue
        json_tables, json_actions = bmv2_json_names(bmv2)
        stray_tables = sorted({t.preamble.name for t in index.p4info.tables} - json_tables)
        stray_actions = sorted({a.preamble.name for a in index.p4info.actions} - json_actions)
        if stray_tables or stray_actions:
            problems.append(
                f"{where}: the p4info and the bmv2 json are not one compile -- the p4info names "
                f"table(s) {stray_tables[:3]} and action(s) {stray_actions[:3]} the json does "
                f"not have. bmv2 would run {os.path.basename(spec['bmv2_json'])} while every id "
                f"the controller writes came from {os.path.basename(spec['p4info'])}")
            continue
        resolved[str(key)] = os.path.realpath(paths["p4info"])
        notes.append((where, spec, paths, bmv2))

    if problems:
        report.bad("switches pipeline", f"{len(problems)} problem(s); first: {problems[0]}")
        for extra in problems[1:4]:
            report.bad("", extra)
        if len(problems) > 4:
            report.bad("", f"... and {len(problems) - 4} more")
    else:
        report.ok("switches pipeline",
                  f"{len(named)} of {len(switches)} switch(es) carry their own program; "
                  f"p4info tables and actions are all in the bmv2 json")
    for where, spec, paths, bmv2 in notes:
        sha = _sha16(paths["p4info"])
        report.note(f"{where} pipeline",
                    f"{spec['bmv2_json']}  p4info sha256:{sha}  "
                    f"program={bmv2.get('program')}")
    return resolved


def _check_entries_are_for_this_pipeline(report, used_p4info, pipeline_p4info):
    """The p4info an entries file names must be the p4info that switch's pipeline names.

    [Co-developed with claude code -- Adam]
    🔴 OTHERWISE THE ENTRIES WERE VALIDATED AGAINST A PROGRAM THE SWITCH IS NOT RUNNING, and
    every row above that says "entries match p4info" is true of the wrong thing. It is not
    hypothetical in this format: a tutorials `sX-runtime.json` names its p4info INSIDE the file
    (`"p4info": "build/basic.p4.p4info.txtpb"`), so firewall's s1 -- whose `program` is
    `build/firewall.json` -- is one edit away from carrying entries checked against `basic`.
    Compared by realpath, not by the strings: two spellings of one file are one file, and
    saying they disagree would be a refusal an operator cannot act on.

    Switches whose pipeline is null are not checked: they run NDTwin's own artefact, whose
    p4info an exercise's entries will never name, and stage two applies none of them there.
    """
    shared = sorted(set(used_p4info) & set(pipeline_p4info), key=_key_order)
    if not shared:
        return
    wrong = [(k, used_p4info[k], pipeline_p4info[k]) for k in shared
             if used_p4info[k] != pipeline_p4info[k]]
    if wrong:
        key, used, want = wrong[0]
        report.bad("entries p4info is the pipeline's",
                   f"{len(wrong)} switch(es) disagree; s{key}'s entries were checked against "
                   f"{os.path.basename(used)} but that switch runs {os.path.basename(want)}. "
                   f"The rows above say those entries are valid -- for a program this switch "
                   f"is not running")
    else:
        report.ok("entries p4info is the pipeline's",
                  f"{len(shared)} switch(es); entries and pipeline name the same p4info")


def _check_control_plane(report, package):
    cp = package.get("control_plane") or {}
    mode = cp.get("mode")
    if mode in ("ndtwin", "external"):
        report.ok("control_plane.mode", mode)
    else:
        report.bad("control_plane.mode", f"{mode!r} is neither 'ndtwin' nor 'external'")

    base = cp.get("grpc_base")
    if base == common.REQUIRED_GRPC_BASE:
        report.ok("control_plane.grpc_base", str(base))
    else:
        report.bad("control_plane.grpc_base",
                   f"{base!r}: stage one allows only {common.REQUIRED_GRPC_BASE}, the block "
                   f"grpc_ports.py assigns (F-15). A controller that has to be moved is moved "
                   f"on the controller's side by run_external_controller.py, not here")

    dev = cp.get("device_id")
    if dev == common.REQUIRED_DEVICE_ID:
        report.ok("control_plane.device_id", str(dev))
    else:
        report.bad("control_plane.device_id",
                   f"{dev!r}: stage one allows only {common.REQUIRED_DEVICE_ID!r}")

    eid = cp.get("election_id")
    if (isinstance(eid, (list, tuple)) and len(eid) == 2
            and all(isinstance(v, int) and not isinstance(v, bool) and v >= 0 for v in eid)):
        report.ok("control_plane.election_id", f"[{eid[0]}, {eid[1]}]")
    else:
        report.bad("control_plane.election_id", f"{eid!r} is not a [high, low] pair of integers")

    cpu = (package.get("bmv2") or {}).get("cpu_port")
    if isinstance(cpu, int) and not isinstance(cpu, bool) and cpu >= 0:
        report.ok("bmv2.cpu_port", str(cpu))
    else:
        report.bad("bmv2.cpu_port", f"{cpu!r} is not a port number")

    switches = package.get("switches") or {}
    if not switches:
        report.bad("switches", "the package declares none")
        return
    bad_keys = [k for k in switches if (_key_number(k) or 0) < 1]
    if bad_keys:
        report.bad("switches keys", f"not positive integers: {sorted(bad_keys)[:5]}")
    else:
        report.ok("switches keys", f"{len(switches)} dpids: "
                                   f"{sorted(_key_number(k) for k in switches)}")
    misnamed = sorted(k for k, v in switches.items()
                      if (v or {}).get("name") != f"s{k}")
    if misnamed:
        report.bad("switches name", f"dpid(s) {misnamed} are not named sN for their own N")
    else:
        report.ok("switches name", "every sN has dpid N")


def _check_referenced_files(report, package_dir, package):
    """Every path package.json names, resolved against package_dir. Returns {label: abs_path}."""
    refs = {}
    topo = package.get("topology")
    if topo:
        refs["topology"] = topo
    source = package.get("source") or {}
    for key in ("topology_json", "p4", "p4info", "bmv2_json"):
        if source.get(key):
            refs[f"source.{key}"] = source[key]
    for dpid, spec in sorted((package.get("switches") or {}).items(), key=_dpid_order):
        if (spec or {}).get("entries"):
            refs[f"switches[{dpid}].entries"] = spec["entries"]

    missing, resolved = [], {}
    for label, rel in refs.items():
        path = rel if os.path.isabs(rel) else os.path.join(package_dir, rel)
        if os.path.isfile(path):
            resolved[label] = path
        else:
            missing.append(f"{label}={rel}")
    if missing:
        report.bad("referenced files", f"{len(missing)} missing: {', '.join(missing[:4])}")
    else:
        report.ok("referenced files", f"{len(refs)} present")
    return resolved


def _check_topology(report, package_dir, package):
    rel = package.get("topology")
    if not rel:
        report.bad("topology", "package.json names no topology")
        return None
    path = rel if os.path.isabs(rel) else os.path.join(package_dir, rel)
    if not os.path.isfile(path):
        report.bad("topology", f"not at {path}")
        return None
    T = common.import_topo_from_json()
    try:
        model = T.load(path)
    except ValueError as exc:
        report.bad("topology", f"does not parse: {exc}")
        return None

    reads = {}
    for name in ("switches", "hosts", "switch_links", "host_links"):
        try:
            reads[name] = getattr(T, name)(model)
        except T.TopologyModelError as exc:
            report.bad(f"topo_from_json.{name}", str(exc))
        except Exception as exc:  # noqa: BLE001 -- a reader crash is a FAIL, not a traceback
            report.bad(f"topo_from_json.{name}", f"{type(exc).__name__}: {exc}")
        else:
            report.ok(f"topo_from_json.{name}", f"{len(reads[name])} entries")
    if len(reads) != 4:
        return None

    model_dpids = {d for d, _ in reads["switches"]}
    pkg_dpids = {_key_number(k) for k in (package.get("switches") or {})
                 if _key_number(k) is not None}
    if model_dpids == pkg_dpids:
        report.ok("switches agree", f"model and package.json both say {sorted(pkg_dpids)}")
    else:
        report.bad("switches agree",
                   f"model has {sorted(model_dpids)}, package.json has {sorted(pkg_dpids)}")

    _check_links_agree(report, package, reads)
    return {"model": model, "reads": reads}


class _UnreadableLink(Exception):
    """A `links` entry the model could not hold; the message says why, in a few words.

    [Co-developed with claude code -- Adam]
    """


def _manifest_links(package):
    """package.json's `links` as the tuples topo_from_json reads: (cables, access, unreadable).

    [Co-developed with claude code -- Adam]
    `unreadable` is a list of (index, reason) for each entry that is not a link.
    """
    cables, access, unreadable = set(), set(), []
    for i, link in enumerate(package.get("links") or []):
        try:
            if not isinstance(link, dict):
                raise _UnreadableLink("not an object")
            if "a" not in link or "b" not in link:
                raise _UnreadableLink("needs both 'a' and 'b'")
            # A string of two characters would unpack too, so the end's type is asked first.
            if not all(isinstance(end, (list, tuple)) and len(end) == 2
                       for end in (link["a"], link["b"])):
                raise _UnreadableLink("an end is not a [node, port] pair")
            (a_name, a_port), (b_name, b_port) = link["a"], link["b"]
            if not (isinstance(a_name, str) and isinstance(b_name, str)):
                raise _UnreadableLink("a node name is not a string")
            # Ports are integers. Anything else is not a link the model could hold, and letting
            # it through would put ports of mixed types into sets that are sorted below. A
            # host's port too, as app_package._link_endpoint requires: the loader reads the
            # ports of a shaped link only, so `["h1", "1"]` loads, and this refuses it anyway.
            if any(isinstance(p, bool) or not isinstance(p, int) for p in (a_port, b_port)):
                raise _UnreadableLink("port is not an integer")
            # The order of a link's ends is irrelevant to the fabric: app_package.shaping_index
            # matches a cable either way round. convert writes the host first, but a hand-written
            # `{"a": ["s1", 3], "b": ["h1", 1]}` describes the same cable, so it is read the same.
            if a_name.startswith("s") and b_name.startswith("h"):
                a_name, a_port, b_name, b_port = b_name, b_port, a_name, a_port
            try:
                if a_name.startswith("h") and b_name.startswith("s"):
                    access.add((a_name, common.switch_name_to_dpid(b_name), b_port))
                elif a_name.startswith("s") and b_name.startswith("s"):
                    ends = sorted([(common.switch_name_to_dpid(a_name), a_port),
                                   (common.switch_name_to_dpid(b_name), b_port)])
                    cables.add((ends[0][0], ends[0][1], ends[1][0], ends[1][1]))
                else:
                    raise _UnreadableLink("neither a host-switch nor a switch-switch link")
            except ValueError as exc:
                # The reader's own first sentence: `sX` is not of the form sN, `s0` has no dpid.
                raise _UnreadableLink(str(exc).split(". ")[0]) from None
        except _UnreadableLink as exc:
            unreadable.append((i, str(exc)))
    return cables, access, unreadable


def _check_links_agree(report, package, reads):
    """The manifest's links and the model's cabling must be the same set of links.

    [Co-developed with claude code -- Adam]
    The fabric is built from the model; package.json's `links` key the link-shaping index. A
    count match is not agreement: the manifest can put a cable on another port, and every row
    that only counts would stay green.
    """
    model_cables, model_access = set(reads["switch_links"]), set(reads["host_links"])
    cables, access, unreadable = _manifest_links(package)
    listed = len(package.get("links") or [])
    n_links = len(reads["switch_links"]) + len(reads["host_links"])
    if (not unreadable and cables == model_cables and access == model_access
            and listed == n_links):
        report.ok("links agree", f"{n_links} links in both")
        return

    def show(link):
        if len(link) == 4:
            return f"s{link[0]} port {link[1]} - s{link[2]} port {link[3]}"
        return f"{link[0]} - s{link[1]} port {link[2]}"

    detail = (f"model has {n_links} ({len(reads['switch_links'])} inter-switch + "
              f"{len(reads['host_links'])} access), package.json lists {listed}")
    only_manifest = sorted(cables - model_cables) + sorted(access - model_access)
    only_model = sorted(model_cables - cables) + sorted(model_access - access)
    if only_manifest:
        detail += f"; only in package.json: {', '.join(show(l) for l in only_manifest[:3])}"
    if only_model:
        detail += f"; only in the model: {', '.join(show(l) for l in only_model[:3])}"
    if unreadable:
        # Up to three, each with its reason: with two bad links the second is named somewhere.
        shown = "; ".join(f"links[{i}] is not a readable link ({why})"
                          for i, why in unreadable[:3])
        more = f"; and {len(unreadable) - 3} more" if len(unreadable) > 3 else ""
        detail += f"; {shown}{more}"
    report.bad("links agree", detail)


def _check_switch_ports(report, package):
    """No switch port may be claimed by two of package.json's `links`.

    [Co-developed with claude code -- Adam]
    The model is what the fabric is built from, and topo_from_json checks it (the
    `topo_from_json.*` rows); `links agree` holds the manifest to it. This row is the manifest
    on its own: its `links` key the link-shaping index (a doubled port there shapes the wrong
    cable), and the doubled port is named here rather than found by a difference.
    """
    claimed, clashes = {}, []
    for i, link in enumerate(package.get("links") or []):
        ends = [(link or {}).get("a"), (link or {}).get("b")] if isinstance(link, dict) else None
        if not ends or any(not (isinstance(e, (list, tuple)) and len(e) == 2) for e in ends):
            clashes.append(f"links[{i}] is not an object with 'a' and 'b' of [node, port]")
            continue
        for name, port in ends:
            if not (isinstance(name, str) and name.startswith("s")):
                continue                      # a host end: its port is the host's own
            try:
                prior = claimed.get((name, port))
            except TypeError:                 # a list or object for a port: `links agree`
                continue                      # fails on it, so skip it here
            if prior is not None:
                clashes.append(f"{name} port {port} is used by links[{prior}] and links[{i}]")
            else:
                claimed[(name, port)] = i
    if clashes:
        report.bad("switch ports", f"{len(clashes)} problem(s); first: {clashes[0]}")
    else:
        report.ok("switch ports", f"{len(claimed)} switch ports, each on one link")


#: The highest port number a switch can carry a cable on, as this fabric starts bmv2.
#:
#: [Co-developed with claude code -- Adam]
#: `BMv2Switch.start` (p4_proxy/mininet/p4_testbed_topo.py) launches simple_switch_grpc with
#: `-i <port>@<interface>` per cable, `--cpu-port <bmv2.cpu_port>`, and neither `--drop-port` nor
#: `--max-port-count`. The binary the fabric runs (`simple_switch_grpc --help`, bmv2 1.15)
#: says of `--drop-port`: default 511, "when using standard v1model.p4, this
#: value must fit within 9 bits ... you will need this option when you wish to use port 511 as a
#: valid dataplane port". So a v1model program addresses ports 0..511 (`egress_spec` is bit<9>)
#: and 511 is the one bmv2 drops to; a cable on 511 can carry nothing out and one above it can
#: be named by no program. `--max-port-count` (default 512) is "not an upper bound on each
#: port number", so it is not what refuses port 600 -- the nine bits are.
BMV2_MAX_DATA_PORT = 510


def _port_links(model):
    """[(dpid, port, link text)] for every switch port the model cables, in model order.

    [Co-developed with claude code -- Adam]
    """
    if not model:
        return []
    reads = model.get("reads") or {}
    out = []
    for a_dpid, a_port, b_dpid, b_port in reads.get("switch_links") or ():
        text = f"s{a_dpid} port {a_port} - s{b_dpid} port {b_port}"
        out.append((a_dpid, a_port, text))
        out.append((b_dpid, b_port, text))
    for host, dpid, port in reads.get("host_links") or ():
        out.append((dpid, port, f"{host} - s{dpid} port {port}"))
    return out


def _check_bmv2_ports(report, package, model):
    """Two things bmv2 cannot do with a port, found before `ndt up p4` starts it.

    [Co-developed with claude code -- Adam]
      * a cable on a port number bmv2 cannot have (see BMV2_MAX_DATA_PORT);
      * a cable on the CPU port. `bmv2.cpu_port` is one number for every switch of the fabric
        and bmv2's own help for `--cpu-port` says "do not add an interface with this port
        number": it is the packet-in/out channel, not a data port. Each switch is checked,
        because each one is started with the same number.
    """
    if model is None:
        return                                # `topology` already failed; nothing to look at
    links = _port_links(model)
    out_of_range = [(dpid, port, text) for dpid, port, text in links
                    if port < 0 or port > BMV2_MAX_DATA_PORT]
    if out_of_range:
        shown = "; ".join(f"port {port} of s{dpid} (link {text})"
                          for dpid, port, text in out_of_range[:3])
        more = f"; and {len(out_of_range) - 3} more" if len(out_of_range) > 3 else ""
        report.bad("bmv2 port range",
                   f"{len(out_of_range)} cabled port(s) outside 0..{BMV2_MAX_DATA_PORT}: "
                   f"{shown}{more}. A v1model program names a port in 9 bits (0..511) and bmv2 "
                   f"drops to 511, so no program can send a packet out of such a port")
    else:
        report.ok("bmv2 port range",
                  f"{len(links)} cabled switch ports, all within 0..{BMV2_MAX_DATA_PORT}")

    cpu = (package.get("bmv2") or {}).get("cpu_port")
    if not (isinstance(cpu, int) and not isinstance(cpu, bool) and cpu >= 0):
        return                                # `bmv2.cpu_port` already failed
    clashes = [(dpid, text) for dpid, port, text in links if port == cpu]
    if clashes:
        shown = "; ".join(f"s{dpid} has link {text} on it" for dpid, text in clashes[:4])
        more = f"; and {len(clashes) - 4} more" if len(clashes) > 4 else ""
        report.bad("cpu port not cabled",
                   f"bmv2.cpu_port {cpu} is also a cabled port: {shown}{more}. The fabric starts "
                   f"every switch with --cpu-port {cpu}, the port bmv2 keeps for packet-in/out "
                   f"and says not to add an interface on. Move the cable or choose another "
                   f"cpu_port")
    else:
        report.ok("cpu port not cabled", f"{cpu} is on no cable")


def _check_hosts(report, package, model):
    pkg_hosts = package.get("hosts") or {}
    if not pkg_hosts:
        report.bad("hosts", "the package declares none")
        return
    # The naming rule, checked against the package's own map before the model is consulted:
    # topo_from_json derives h<N> from the last octet and never reads a host's device_name, so
    # a mismatch here is a host the package can name and the fabric cannot (topo_from_json.py:86).
    wrong = []
    for name, spec in sorted(pkg_hosts.items()):
        ip = (spec or {}).get("ip")
        if not ip:
            wrong.append(f"{name} (no ip)")
            continue
        try:
            expected = f"h{common.host_index_from_ip(ip)}"
        except ValueError:
            wrong.append(f"{name} has ip {ip!r}, whose last octet is not a number")
            continue
        if name != expected:
            wrong.append(f"{name} on {ip} would be built as {expected}")
    if wrong:
        report.bad("hosts named h<last octet>", "; ".join(wrong[:4]))
    else:
        report.ok("hosts named h<last octet>", f"{len(pkg_hosts)} hosts")

    if model is None:
        return
    model_hosts = {name for name, _ip, _mac in model["reads"]["hosts"]}
    if model_hosts == set(pkg_hosts):
        report.ok("hosts agree", f"model and package.json both say {sorted(model_hosts)}")
    else:
        report.bad("hosts agree",
                   f"model has {sorted(model_hosts)}, package.json has {sorted(pkg_hosts)}")


def _check_entries(report, package_dir, package, referenced):
    """Table entries against the p4info the exercise shipped them with.

    Returns {dpid as string: realpath of the p4info the entries named}, which
    `_check_entries_are_for_this_pipeline` compares against the switch's own pipeline.
    """
    switches = package.get("switches") or {}
    with_entries = {k: v for k, v in switches.items() if (v or {}).get("entries")}
    if not with_entries:
        mode = (package.get("control_plane") or {}).get("mode")
        report.note("entries", f"none (control plane '{mode}' brings its own)")
        _check_source_p4info(report, package_dir, package)
        return {}

    total, problems = 0, []
    parsed_any = False
    used_p4info = {}
    for dpid, spec in sorted(with_entries.items(), key=_dpid_order):
        path = referenced.get(f"switches[{dpid}].entries")
        if path is None:
            problems.append(f"s{dpid}: entries file missing (see 'referenced files')")
            continue
        try:
            conf = common.load_json(path)
        except ValueError as exc:
            problems.append(f"s{dpid}: {spec['entries']} does not parse: {exc}")
            continue
        if not isinstance(conf, dict):
            problems.append(f"s{dpid}: {spec['entries']} is not an object, it is "
                            f"{type(conf).__name__}")
            continue
        p4info_rel = conf.get("p4info")
        if not p4info_rel:
            problems.append(f"s{dpid}: {spec['entries']} names no p4info, so its entries "
                            f"cannot be checked against anything")
            continue
        if not isinstance(p4info_rel, str):
            # [Co-developed with claude code -- Adam]
            problems.append(f"s{dpid}: p4info in {spec['entries']} is not a path string, it is "
                            f"{type(p4info_rel).__name__}")
            continue
        p4info_path = (p4info_rel if os.path.isabs(p4info_rel)
                       else os.path.join(package_dir, p4info_rel))
        if not os.path.isfile(p4info_path):
            problems.append(f"s{dpid}: p4info {p4info_rel} is not at {p4info_path}")
            continue
        try:
            index = P4InfoIndex.parse(p4info_path)
        except Exception as exc:  # noqa: BLE001
            problems.append(f"s{dpid}: p4info {p4info_rel} does not parse: "
                            f"{type(exc).__name__}: {exc}")
            continue
        parsed_any = True
        used_p4info[str(dpid)] = os.path.realpath(p4info_path)
        entries = conf.get("table_entries") or []
        if not isinstance(entries, list):
            problems.append(f"s{dpid}: table_entries in {spec['entries']} is not a list, it is "
                            f"{type(entries).__name__}")
            continue
        total += len(entries)
        for i, entry in enumerate(entries):
            problems.extend(check_entry(entry, index, f"s{dpid} entry {i}"))

    if parsed_any:
        report.ok("p4info parses", "google.protobuf.text_format into p4.config.v1.P4Info")
    else:
        report.bad("p4info parses", "no switch's p4info could be read")

    if problems:
        report.bad("entries match p4info",
                   f"{len(problems)} problem(s); first: {problems[0]}")
        for extra in problems[1:6]:
            report.bad("", extra)
        if len(problems) > 6:
            report.bad("", f"... and {len(problems) - 6} more")
    else:
        report.ok("entries match p4info",
                  f"{total} entr{'y' if total == 1 else 'ies'} across "
                  f"{len(with_entries)} switch(es); recorded, NOT applied in stage one")
    return used_p4info


def _check_source_p4info(report, package_dir, package):
    """With no entries there is still a p4info to parse -- the one the exercise was built from."""
    rel = (package.get("source") or {}).get("p4info")
    if not rel:
        report.bad("p4info parses",
                   "the package carries no p4info at all (source.p4info is null and no switch "
                   "has entries), so nothing here can be checked against the program")
        return
    path = rel if os.path.isabs(rel) else os.path.join(package_dir, rel)
    try:
        index = P4InfoIndex.parse(path)
    except Exception as exc:  # noqa: BLE001
        report.bad("p4info parses", f"{rel}: {type(exc).__name__}: {exc}")
        return
    report.ok("p4info parses", f"{rel}: {len(index.table_names())} table(s)")


def _check_port_block(report, package):
    dpids = sorted(_key_number(k) for k in (package.get("switches") or {})
                   if _key_number(k) is not None)
    if not dpids:
        report.bad("gRPC port block", "no dpids to check")
        return
    g = common.import_grpc_ports()
    base = (package.get("control_plane") or {}).get("grpc_base", g.GRPC_PORT_BASE)
    if not isinstance(base, int) or isinstance(base, bool):
        report.bad("gRPC port block", f"grpc_base {base!r} is not a port number")
        return
    ports = g.grpc_port_block(dpids, base=base)
    try:
        warning = g.assert_port_block_is_safe(ports)
    except g.PortBlockError as exc:
        report.bad("gRPC port block", str(exc))
        return
    detail = f"{min(ports)}-{max(ports)} safe on this machine"
    if warning:
        report.bad("gRPC port block", warning)
    else:
        report.ok("gRPC port block", detail)


def _bmv2_json_without_positions(path):
    """A bmv2 json as data, with what follows the SOURCE FILE'S PLACE and LAYOUT taken out.

    [Co-developed with claude code -- Adam]
    The same .p4 compiled from two directories gives two different jsons (measured): the
    top-level `program` and every `source_info` hold the path it was compiled by, and a
    `source_info` also holds line, column and the source text. None of that is the program, so
    none of it is compared; what is left is the parsers, tables, actions and control flow.

    Not everything that moves with a line is inside a `source_info`: for a bare statement in a
    control's apply block (an assignment, `setValid()`) p4c makes an action named `<stem><line>`
    and a table named `tbl_<stem><line>`, which are part of the program as far as this
    comparison can tell. An edit that shifts such a statement therefore reads as a different
    build until it is rebuilt.
    """
    doc = common.load_json(path)

    def strip(node):
        if isinstance(node, dict):
            return {k: strip(v) for k, v in node.items() if k != "source_info"}
        if isinstance(node, list):
            return [strip(v) for v in node]
        return node

    doc = strip(doc)
    if isinstance(doc, dict):
        doc.pop("program", None)
    return doc


def _check_build_matches_source(report, package_dir, package, out_p4info, out_json):
    """The program this check just compiled must be the one `build/` -- and so the package -- carries.

    [Co-developed with claude code -- Adam]
    🔴 A package copies `build/<stem>.json` and its p4info as they are; it never compiles the
    .p4 beside them. Edit the .p4, forget `make`, and the conversion still succeeds, the p4c row
    above still says rc=0, and the fabric runs the PREVIOUS program while the operator reads the
    new one. The two files p4c just wrote are the answer to "what does this source build to", so
    they are compared with the ones the package names under `source.p4info` and
    `source.bmv2_json`: the p4info as a parsed message (its text layout is not the program), the
    bmv2 json with the path and positions taken out (`_bmv2_json_without_positions`). Both are
    compared because a p4info only lists tables and actions: an edit inside an action or an
    apply block leaves it unchanged and changes only the json.

    Only `source.*` is compared. A switch whose pipeline is another program (a per-switch
    `program` override) points at other files, which this compile says nothing about.
    """
    source = package.get("source") or {}
    carried = [(key, source.get(key)) for key in ("p4info", "bmv2_json")]
    carried = [(key, rel) for key, rel in carried if rel]
    if not carried:
        report.note("build matches source",
                    "the package names no build output (source.p4info, source.bmv2_json) to "
                    "compare with the program")
        return

    def resolve(rel):
        return rel if os.path.isabs(rel) else os.path.join(package_dir, rel)

    import hashlib
    import json

    problems, shown = [], []
    for key, rel in carried:
        path = resolve(rel)
        if not os.path.isfile(path):
            continue                      # `referenced files` has already failed on it
        try:
            if key == "p4info":
                built = P4InfoIndex.parse(out_p4info).p4info
                shipped = P4InfoIndex.parse(path).p4info
                same = built == shipped
                with open(out_p4info, "rb") as fh:
                    built_sha = hashlib.sha256(fh.read()).hexdigest()[:16]
                shipped_sha = _sha16(path)
                what = "p4info"
            else:
                built = _bmv2_json_without_positions(out_json)
                shipped = _bmv2_json_without_positions(path)
                same = built == shipped

                def canon_sha(doc):
                    text = json.dumps(doc, sort_keys=True, separators=(",", ":"))
                    return hashlib.sha256(text.encode("utf-8")).hexdigest()[:16]

                built_sha, shipped_sha = canon_sha(built), canon_sha(shipped)
                what = "bmv2 json (path and source positions left out)"
        except Exception as exc:  # noqa: BLE001 -- an unreadable file is a FAIL, not a crash
            problems.append(f"{rel} could not be compared: {type(exc).__name__}: {exc}")
            continue
        shown.append(f"{rel} {what} sha256:{shipped_sha}")
        if not same:
            problems.append(f"the {what} this compile gives has sha256:{built_sha} but "
                            f"{rel} carries sha256:{shipped_sha}")
    if problems:
        exercise = source.get("exercise_dir")
        # [Co-developed with claude code -- Adam]
        # The same sentence convert's missing-build refusals give (common.rebuild_advice).
        rebuild = common.rebuild_advice(source.get("p4"), exercise, source.get("p4info"),
                                        source.get("bmv2_json"))
        report.bad("build matches source",
                   f"{'; '.join(problems)}. The package ships the build output, not the "
                   f"source, so the fabric would run a different program from {source.get('p4')}. "
                   f"Rebuild with {rebuild}, then convert again "
                   f"(a preflight.py run by hand can skip this row with --no-build-match, e.g. "
                   f"when the exercise's Makefile passes P4C_ARGS; `ndt up p4 --app` cannot)")
    elif shown:
        report.ok("build matches source",
                  f"{source.get('p4')} compiles to what the package carries: "
                  f"{'; '.join(shown)}")


def _check_compile(report, package_dir, package, compile_p4, compare_build=True):
    rel = (package.get("source") or {}).get("p4")
    if not rel:
        report.note("p4c-bm2-ss", "source.p4 is null -- nothing to compile")
        return
    if not compile_p4:
        report.note("p4c-bm2-ss", "skipped (--no-compile)")
        return
    p4c = shutil.which("p4c-bm2-ss")
    if p4c is None:
        # Not a PASS and not a FAIL: the compiler's absence says nothing about the package.
        report.note("p4c-bm2-ss", "NOT COMPILED (p4c-bm2-ss absent)")
        return
    path = rel if os.path.isabs(rel) else os.path.join(package_dir, rel)
    if not os.path.isfile(path):
        report.bad("p4c-bm2-ss", f"source.p4 {rel} is not at {path}")
        return
    with tempfile.TemporaryDirectory(prefix="p4_exercise_preflight_") as tmp:
        stem = os.path.splitext(os.path.basename(path))[0]
        out_json = os.path.join(tmp, f"{stem}.json")
        out_p4info = os.path.join(tmp, f"{stem}.p4.p4info.txtpb")
        cmd = [p4c, "--p4v", "16", "--p4runtime-files", out_p4info, "-o", out_json, path]
        try:
            proc = subprocess.run(cmd, capture_output=True, text=True, timeout=600)
        except subprocess.TimeoutExpired:
            report.bad("p4c-bm2-ss", "timed out after 600 s; the program was not compiled")
            return
        if proc.returncode != 0:
            tail = (proc.stderr or proc.stdout or "").strip().splitlines()
            report.bad("p4c-bm2-ss", f"rc={proc.returncode}: "
                                     f"{tail[-1] if tail else '(no output)'}")
            return
        import hashlib

        def sha(p):
            with open(p, "rb") as fh:
                return hashlib.sha256(fh.read()).hexdigest()[:16]

        report.ok("p4c-bm2-ss",
                  f"rc=0  {os.path.basename(out_json)} sha256:{sha(out_json)}  "
                  f"{os.path.basename(out_p4info)} sha256:{sha(out_p4info)}")
        if compare_build:
            _check_build_matches_source(report, package_dir, package, out_p4info, out_json)


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("package_dir")
    ap.add_argument("--no-compile", action="store_true",
                    help="skip the p4c compile (it is the only slow check)")
    # [Co-developed with claude code -- Adam]
    ap.add_argument("--no-role-suggestion", action="store_true",
                    help="print no `roles suggestion` row (ndt passes this for the package it "
                         "generated from an exercise, whose role choice it has already printed)")
    # [Co-developed with claude code -- Adam]
    ap.add_argument("--no-build-match", action="store_true",
                    help="do not compare what the compile gives with the build output the "
                         "package carries (an exercise whose Makefile passes P4C_ARGS, or a "
                         "build that is meant to differ from its source)")
    # [Co-developed with claude code -- Adam]
    ap.add_argument("--telemetry", choices=TELEMETRY_WORDS, default=None, metavar="WORD",
                    help="the telemetry source the bring-up will be asked for (ndt passes its own "
                         "--telemetry here): one of " + ", ".join(TELEMETRY_WORDS) + ". It "
                         "outranks the package's telemetry.source unless it is `auto`, so a "
                         "program that cannot do `cooperative` fails here and not at bring-up. "
                         "Never reads the telemetry_override knob")
    args = ap.parse_args(argv)

    print(f"pre-flight: {os.path.abspath(args.package_dir)}")
    report = run(args.package_dir, compile_p4=not args.no_compile,
                 compare_build=not args.no_build_match,
                 telemetry=args.telemetry,
                 suggest_roles=not args.no_role_suggestion)
    print(report.render())
    n_fail = len(report.failures)
    if n_fail:
        print(f"\nFAIL -- {n_fail} check(s) failed; do NOT bring this package up")
        return 1
    print("\nPASS -- every check passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
