"""
When this proxy wrote each rule, and the one entry key both sides are required to compute.

[Co-developed with claude code -- Adam]

FIXED-ISSUES G-13. A bmv2 table entry has no age. P4Runtime's TableEntry carries a match, an
action, a priority and (with a direct counter) byte and packet counts -- and nothing that says
when it was installed. So `ryu_flow_stats` had nothing to put in `duration_sec`/`duration_nsec`
and emitted 0/0 for every rule, which the kernel serves verbatim through
`GET /ndt/get_switch_openflow_table_entries`. Measured 2026-09-07 (W16-3, P4 plane, 4 hosts):
one route installed, read back at +12 s and again at +32 s, and that rule -- along with every
rule that was already there -- reported `duration_sec: 0, duration_nsec: 0` while its counters
moved. Every rule on the P4 plane looked equally new, so `ndt`'s residue window could not tell
a rule an app left behind from a bring-up route, and had to mark the whole table UNKNOWN.

The switch cannot answer the question, so the only place an answer can come from is the writer.
This module is that record: the proxy stamps an entry when the switch accepts a write of it, and
the flow-stats renderer subtracts.

**Two properties are load-bearing, and both are about not lying.**

  - **One key function, used by the writer and by the reader.** An install-time record is
    useless if the write side and the read side name the same entry differently: every lookup
    misses, every rule reports 0/0, and nothing anywhere says why. So the key is computed here,
    by `entry_key`, from the shape `p4_client.read_table_entries` produces -- and the write
    paths build that same shape rather than a second, parallel one. Values are canonicalised to
    integers because bmv2 strips leading zero bytes on read-back: `b"\\x0a\\x00\\x00\\x04"`
    going in can come back as three bytes, and a bytes-comparison key would never match its own
    entry (`p4_client._ipv4_route_present` learned this the hard way).

  - **A rule with no record keeps 0/0.** Not the proxy's start time, not the time of the poll.
    0/0 already means "unknown age" to `ndt`, and that is the honest answer for a rule this
    proxy did not install: a bring-up rule from a previous proxy generation, a rule written by
    another controller, or -- most importantly -- a rule installed before this module existed.
    Substituting any available timestamp would turn "I do not know" into a confident wrong
    number, and the residue scan reading it cannot tell the two apart.

**The clock starts once and never restarts.** The stamp is the first write of this entry the
switch accepted; every later write of the same entry -- an idempotent rewrite, or a reroute that
changes where the packets go -- leaves it alone. Only `forget` (a delete) and `clear` (a pipeline
wipe) end it, and the next install after one of those is a new rule with a new stamp. [Co-developed
with claude code -- Adam] So does `void` (a pipeline push that raised, and may have wiped).

The reason is agreement with the
other plane: OVS reports the switch's own `duration`, which OpenFlow counts from the ADD and does
not restart on a MODIFY. A P4 rule now answers the same question as an OVS rule, so a caller
comparing the two planes is comparing the same quantity.

**The cost, stated plainly, because it is a real one.** An app that reroutes a bring-up
destination -- MODIFY of an entry that already exists -- leaves that rule reading as old as the
fabric, so a residue scan filtering by age will not see it. On NDTwin's P4 pipeline that is every
route an app sets for a host, because the route table holds one entry per host; on OVS the app's
rule is a rule of its own beside the router's. So the record also keeps, per entry, when a later
write last landed on it, or may have landed (a write of identical content counts), and who wrote
it (`record`'s `writer`), and GET /p4/rule_clock serves both. [Co-developed with claude code --
Adam] A rule an app *adds* is still visible, and an idempotent rewrite still cannot
make a rule look new -- which matters here because `install_initial_routes` is deliberately
idempotent (`insert_ipv4_route` falls back to MODIFY) and the link watchdog re-runs it on every
link transition, so a fabric flapping a link would otherwise reset every rule's age every few
seconds and no rule could ever look older than the last flap.

**The record dies with the process, and that is consistent rather than lossy.** A proxy restart
re-pushes the pipeline to every switch, and a VERIFY_AND_COMMIT
`SetForwardingPipelineConfig` empties every table (KNOWN-ISSUES A-4c, and `rule_journal`'s
docstring for the measurement). `install_initial_routes` then refills the bring-up paths through
`insert_ipv4_route`, which stamps them. So no rule survives a restart carrying an age from
before it -- the rules that survive were re-installed, and their stamps are true.
"""

from __future__ import annotations

import threading
import time

# [Co-developed with claude code -- Adam]
# Who wrote an entry's current content. Every write path names one, and `record` has no
# default for it: a write that forgot to say who it was would otherwise be dated as somebody
# else's. `api`: an application or an operator, through the proxy's write routes. `control_plane`:
# the proxy's own routes (the bring-up refill, and the route a delete hands back). `package`: an
# app package's own entries, and any entry the table-entry replay puts back, including ones first
# written through POST /p4/table_entry.
WRITER_API = "api"
WRITER_CONTROL_PLANE = "control_plane"
WRITER_PACKAGE = "package"
WRITERS = (WRITER_API, WRITER_CONTROL_PLANE, WRITER_PACKAGE)


def check_writer(writer):
    """Raise ValueError unless `writer` is one of WRITERS. Returns it."""
    if writer not in WRITERS:
        raise ValueError(f"writer must be one of {list(WRITERS)}, got {writer!r}")
    return writer


# [Co-developed with claude code -- Adam]
# The gRPC statuses with which a switch refuses a pipeline push without acting on it, so the
# tables it held are still there. Both answer "who is asking": P4Runtime refuses a push from a
# client that is not the primary, and an unauthenticated call is refused before it is served.
# This is the protocol's reading, not checked against a switch's source. Every other status may
# come after the switch began to apply the push (INVALID_ARGUMENT, FAILED_PRECONDITION, INTERNAL,
# UNKNOWN can each come from the step that loads the new program; UNIMPLEMENTED could come from a
# handler that had already acted), or after the request was delivered and the answer lost
# (DEADLINE_EXCEEDED, UNAVAILABLE, CANCELLED, RESOURCE_EXHAUSTED); so can an exception that
# carries no status. The status alone cannot tell those apart from a push that was never
# applied, so they are all treated as a push that may have emptied the tables.
PUSH_REFUSED_STATUSES = frozenset({"PERMISSION_DENIED", "UNAUTHENTICATED"})


def status_name(exc):
    """The gRPC status name `exc` carries (`exc.code().name`), or None. Never raises."""
    code = getattr(exc, "code", None)
    if not callable(code):
        return None
    try:
        return getattr(code(), "name", None)
    except Exception:  # noqa: BLE001 -- an error being inspected must not raise a second one
        return None


def push_void_reason(exc):
    """
    What a pipeline push that raised `exc` means for the record of that switch: None when the
    status is taken to say the switch refused it untouched (PUSH_REFUSED_STATUSES), otherwise
    the sentence `RuleInstallTimes.void` keeps. [Co-developed with claude code -- Adam]
    """
    name = status_name(exc)
    if name in PUSH_REFUSED_STATUSES:
        return None
    return (f"a pipeline push to this switch raised {name or type(exc).__name__} and may have "
            f"emptied its tables: the dates from before it were dropped, and entries still on "
            f"the switch may be undated; this stands until a pipeline push lands")


def _value_key(value):
    """
    One P4Runtime field value in a hashable, leading-zero-insensitive form.

    Bytes become the integer they encode, so a value that bmv2 canonicalised on the way out
    still matches the padded form the write side put on the wire. Never raises: this runs under
    the kernel's 1 Hz flow-stats poll, and a shape neither side anticipated must degrade to a
    key that cannot be confused with a number rather than take the polling path down.
    """
    if isinstance(value, (bytes, bytearray)):
        return int.from_bytes(bytes(value), "big")
    if isinstance(value, int):
        return int(value)
    if value is None:
        return 0
    return ("raw", repr(value))


def is_dont_care(spec):
    """
    Whether this match field says nothing about the packet.

    A ternary field masked to zero matches everything, which is the same as not being in the
    entry at all -- P4Runtime treats an absent key that way, and `ryu_flow_stats` already
    refuses to render one. It is excluded from the key for the same reason, and defined once
    here so the renderer and the key cannot drift into two different opinions about it.
    """
    spec = spec or {}
    return spec.get("type") == "ternary" and _value_key(spec.get("mask", b"")) == 0


def _spec_key(spec):
    """One match field's type and values, hashable. An unknown type keeps its own shape."""
    spec = spec or {}
    kind = spec.get("type")
    if kind == "exact":
        return ("exact", _value_key(spec.get("value")))
    if kind == "lpm":
        return ("lpm", _value_key(spec.get("value")), int(spec.get("prefix_len") or 0))
    if kind == "ternary":
        return ("ternary", _value_key(spec.get("value")), _value_key(spec.get("mask")))
    if kind == "range":
        return ("range", _value_key(spec.get("low")), _value_key(spec.get("high")))
    if kind == "optional":
        # Named, not left to the "unknown" branch below: an optional field that falls through
        # is keyed by a repr of its dict, which only agrees with itself while both sides of the
        # lookup build that dict identically. [Co-developed with claude code -- Adam]
        return ("optional", _value_key(spec.get("value")))
    # A match type this proxy does not model. Kept, rather than dropped, so two entries that
    # differ only in it cannot collide onto one install time -- an unknown field is a reason to
    # be more careful, not less.
    return ("unknown", str(kind),
            tuple(sorted(((str(k), _value_key(v)) for k, v in spec.items() if k != "type"),
                         key=lambda kv: kv[0])))


def normalise_match(match):
    """The match fields that identify an entry, ordered, canonicalised, hashable."""
    fields = [(str(name), _spec_key(spec))
              for name, spec in (match or {}).items()
              if not is_dont_care(spec)]
    fields.sort(key=lambda kv: kv[0])
    return tuple(fields)


def entry_key(dpid, table, priority, match, default=False):
    """
    The identity of one table entry: switch, table, priority, match.

    Priority is part of it because on a ternary table it is part of the entry's identity -- two
    `flow_5tuple` rules with the same keys at different priorities are two rules, and
    `delete_5tuple_rule`'s docstring records what happens when that is forgotten. `dpid` is
    stringified so an `int` from a write path and whatever a route handler was given agree.

    [Co-developed with claude code -- Adam]
    **A table's default entry has a key of its own**, `(dpid, table, "default")`. Without it the
    default (no match, priority 0) and a real entry whose every field is left out -- a catch-all
    on a ternary table, which is legal -- would both be `(dpid, table, 0, ())`: one stamp for two
    entries, and in the table-entry journal one identity for two writes, so a `delete` of the
    catch-all would fold away the default's modify. `default` is passed by the writer, which is
    the only code that knows the entry it just built was the default action.
    """
    if default:
        return (str(dpid), str(table), "default")
    return (str(dpid), str(table), int(priority or 0), normalise_match(match))


class RuleInstallTimes:
    """
    Install times for the entries one switch accepted from this proxy.

    Lives on the `P4RuntimeClient`, so its lifetime is the client's: `readopt_switch` builds a
    new client and pushes a pipeline that empties the switch, and the replacement starts with an
    empty record -- which is correct, because the entries it would have described are gone.
    """

    def __init__(self, monotonic=None, wall=None):
        # Injectable so a test can move time without sleeping, and so the age can never be a
        # function of process state a test cannot see. Monotonic is the load-bearing one: a
        # stepped system clock must not turn a rule installed a minute ago into one installed in
        # the future. [Co-developed with claude code -- Adam]
        self._monotonic = monotonic if monotonic is not None else time.monotonic
        self._wall = wall if wall is not None else time.time
        # Writes arrive from the FastAPI threadpool (the flow-entry handlers run under
        # run_in_threadpool) and from the link watchdog thread, so more than one can be in
        # flight, and the flow-stats poll reads while they do.
        self._lock = threading.Lock()
        #: entry_key -> monotonic reading at the FIRST accepted write of that entry
        self._at = {}
        # [Co-developed with claude code -- Adam]
        # When the entry was last written, and who wrote it. The first stamp above stays what
        # `duration_sec` is counted from; these two answer the question it cannot: an app's
        # route for a host is a MODIFY of the bring-up entry, which keeps the first stamp.
        #: entry_key -> monotonic reading of the last write that landed, or may have landed, on
        #: an entry that already had a stamp. Absent: not rewritten since the first stamp.
        self._content_at = {}
        #: entry_key -> writer of the current content, or None when the last write's outcome is
        #: unknown (it may or may not have replaced the content).
        self._writer = {}
        # [Co-developed with claude code -- Adam]
        # Why this record may be wrong about the switch. Neither changes what is served for an
        # entry; GET /p4/rule_clock reports the switch `complete: false` while either is set.
        #: entry_keys of deletes the switch answered with an error that left the entry in doubt:
        #: the read-back failed, or no answer to the delete came back and the read found the
        #: entry (the switch may still carry it out). Their dates are kept. A key leaves at a later
        #: read-back that settles the entry, a delete that removes it, or `clear`.
        self._unsettled = set()
        #: Why every date was dropped without a push known to have landed (a push that raised),
        #: or None. Ended by `clear`, which the next push that lands calls.
        self._voided = None

    # --- writing ------------------------------------------------------------------

    def now(self):
        """This record's clock. A write path reads it before sending, so an unknown outcome can
        be dated at the attempt. [Co-developed with claude code -- Adam]"""
        return self._monotonic()

    def record(self, dpid, table, priority, match, default=False, *, writer):
        """
        Note that the switch has just accepted a write of this entry. Returns its key.

        [Co-developed with claude code -- Adam]
        `writer` is who wrote it (WRITERS), and it has no default. On a new entry it is the
        first writer; on an entry that already has a stamp this write becomes the content's:
        `content_at` moves to now and `writer` to this one, while the first stamp stays.

        Call this only after the write succeeded. A refused write installed nothing, and dating
        a rule that is not on the switch would put an age on somebody else's entry the next time
        the same key appeared -- the same rule `rule_journal.record` follows for the same reason.

        **An entry that already has a stamp keeps it**, whatever this write changed. See the
        module docstring: OpenFlow's `duration` counts from the ADD and a MODIFY does not restart
        it, so a P4 rule now answers the same question an OVS rule does. A rule only gets a new
        stamp after `forget` or `clear` -- that is, after it has actually left the switch.
        """
        check_writer(writer)
        key = entry_key(dpid, table, priority, match, default)
        with self._lock:
            if key not in self._at:
                self._at[key] = self._monotonic()
            else:
                self._content_at[key] = self._monotonic()
            self._writer[key] = writer
        return key

    def record_unknown_outcome(self, dpid, table, priority, match, default=False, *, at):
        """
        A write of this entry raised with no answer about the entry (a gRPC status and no
        per-update error), so it may have landed. Returns whether the entry had a stamp.

        [Co-developed with claude code -- Adam]
        On an entry with a stamp, `content_at` becomes `at` (the attempt) and `writer` None:
        the content may be the new one, and who wrote what is there is not known. The next
        accepted write or a delete settles it. An entry with no stamp is left without one: it
        is undated either way.
        """
        key = entry_key(dpid, table, priority, match, default)
        with self._lock:
            if key not in self._at:
                return False
            self._content_at[key] = at
            self._writer[key] = None
            return True

    def forget(self, dpid, table, priority, match, default=False):
        """
        Drop this entry's record, because it is no longer on the switch. Returns whether one was
        held.

        A stamp outliving its entry is how a later rule at the same key would inherit an age it
        never had.
        """
        key = entry_key(dpid, table, priority, match, default)
        with self._lock:
            self._content_at.pop(key, None)
            self._writer.pop(key, None)
            self._unsettled.discard(key)
            return self._at.pop(key, None) is not None

    def unsettled(self, dpid, table, priority, match, default=False):
        """
        A delete of this entry was answered with an error and left it in doubt: reading the
        entry back failed, or no answer to the delete came back and the read found the entry,
        which the switch may still remove. Its date is kept -- the rule may still be there --
        and the record reports itself incomplete until a later read-back settles the entry, it
        is deleted, or a push lands. Returns the key. [Co-developed with claude code -- Adam]
        """
        key = entry_key(dpid, table, priority, match, default)
        with self._lock:
            self._unsettled.add(key)
        return key

    def settled(self, dpid, table, priority, match, default=False):
        """
        The entry was read back and is on the switch, so its date stands. Returns whether a
        doubt about it was held. [Co-developed with claude code -- Adam]
        """
        key = entry_key(dpid, table, priority, match, default)
        with self._lock:
            held = key in self._unsettled
            self._unsettled.discard(key)
            return held

    def clear(self):
        """
        Forget everything -- every entry this record described has just ceased to exist.

        The pipeline push is the caller: a VERIFY_AND_COMMIT SetForwardingPipelineConfig empties
        every table on the switch (KNOWN-ISSUES A-4c), so keeping the stamps would date the
        refill by the wipe it replaced. A push that landed also ends every doubt the record
        held. [Co-developed with claude code -- Adam]
        """
        with self._lock:
            self._at.clear()
            self._content_at.clear()
            self._writer.clear()
            self._unsettled.clear()
            self._voided = None

    def void(self, why):
        """
        A pipeline push raised, and may have emptied the switch. Forget every entry, as `clear`
        does, and report the record incomplete (`why`) until a push lands and calls `clear`.

        [Co-developed with claude code -- Adam]
        Kept apart from `clear` because the two say different things: after `clear` the record
        is whole (the tables are known to be empty), after this it is not -- the switch may
        still hold its entries, now undated, or hold none.
        """
        with self._lock:
            for held in (self._at, self._content_at, self._writer, self._unsettled):
                held.clear()
            self._voided = str(why)

    def incomplete_why(self):
        """
        None while this record is whole; otherwise why it is not, as a sentence: a push that
        raised (`void`), and how many entries a delete left in doubt (`unsettled`).
        [Co-developed with claude code -- Adam]
        """
        with self._lock:
            voided = self._voided
            doubts = len(self._unsettled)
        parts = [voided] if voided else []
        if doubts:
            parts.append(
                f"{doubts} {'entry' if doubts == 1 else 'entries'} whose delete was answered "
                f"with an error may be gone (the read-back failed, or no answer to the delete "
                f"came back and it may still be carried out): the dates are kept and may "
                f"belong to rules that are gone; this stands until each is deleted, or a later "
                f"refused delete's read-back settles it, or a pipeline push lands")
        return "; ".join(parts) or None

    # --- reading ------------------------------------------------------------------

    def clock_of(self, dpid, table, priority, match, default=False):
        """
        `{"first_at", "content_at", "writer"}` for this entry, all None when it has no stamp.

        [Co-developed with claude code -- Adam]
        The raw monotonic readings, for `GET /p4/rule_clock`: `first_at` is the stamp
        `duration_sec` counts from, `content_at` the last write on top of it (None: none), and
        `writer` who wrote the current content (None: unknown, or no stamp).
        """
        key = entry_key(dpid, table, priority, match, default)
        with self._lock:
            return {"first_at": self._at.get(key),
                    "content_at": self._content_at.get(key),
                    "writer": self._writer.get(key)}

    def age_seconds(self, dpid, table, priority, match, default=False):
        """
        How long ago this entry was FIRST installed, or **None** if this proxy did not install
        it. Later writes of the same entry do not move it; see `record`.

        None rather than 0.0, and the distinction is the whole point: 0.0 is a rule installed
        just now, None is a rule whose age nobody knows. The renderer maps None to 0/0, which is
        what `ndt` already reads as UNKNOWN.

        Clamped at zero. Monotonic clocks do not run backwards, but an injected one can, and a
        negative duration in an unsigned OpenFlow field would be a very large positive one by
        the time the kernel parsed it.
        """
        key = entry_key(dpid, table, priority, match, default)
        with self._lock:
            installed_at = self._at.get(key)
        if installed_at is None:
            return None
        return max(0.0, self._monotonic() - installed_at)

    def oldest_installed_at_epoch(self):
        """
        Wall-clock time of the EARLIEST install still held here, or None when nothing is held --
        for `GET /p4/switch_state`, and for correlating with the rule journal and the kernel log,
        which are both stamped in epoch seconds.

        This is how far back the record reaches, which is the second question an operator has
        after `rules_timed`. A record whose oldest stamp is seconds old belongs to a proxy that
        has just started, or to a switch whose pipeline was just re-pushed -- and every rule on
        that switch older than this instant will report 0/0 forever, however long it sits there.
        Without it, "few rules are dated" and "this record is brand new" look identical.

        Derived from the monotonic reading rather than stored alongside it, and clamped the same
        way `age_seconds` is. A second stored clock is a second answer, and the two disagree the
        moment the system clock is stepped; deriving it means it can never contradict the
        durations the same entries report.

        [Co-developed with claude code -- Adam]
        The per-entry form of this (`installed_at_epoch(dpid, table, priority, match)`) existed
        first and had no production reader, so it was removed rather than left as an accessor
        nobody calls. It could not acquire one: the only per-entry payload on this plane is
        `ryu_flow_stats`' Ryu flow shape, Ryu has no epoch field, and inventing one there would
        break the impersonation that renderer exists for.
        """
        with self._lock:
            oldest = min(self._at.values(), default=None)
        if oldest is None:
            return None
        return self._wall() - max(0.0, self._monotonic() - oldest)

    def __len__(self):
        with self._lock:
            return len(self._at)

    def __repr__(self):  # pragma: no cover - diagnostics
        return f"<RuleInstallTimes {len(self)} entries>"
