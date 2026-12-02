#!/usr/bin/env bash
#
# Mutation gate for the heartbeat: the proxy's half (the report reader, the
# evidence through the reserved entry, the freeze, detect-only, capabilities / reroute / heartbeat
# on switch_state, the 409), ndt's half (start, stop, status), and 08_heartbeat.sh's self-test.
#
# [Co-developed with claude code -- Adam]
#
# 🔴 EVERY NEW TEST HAS TO HAVE BEEN SEEN RED (the mutation gate rule).
#   * proxy: every test in NEW_CLASSES / NEW_TESTS -- enumerated from the unmutated copy by the
#     unittest loader, not typed -- must go red under some mutation, and a check against the base
#     (CLASSES_BASE) makes NEW_CLASSES name every TestCase class added since;
#   * ndt: every check of tests/shell/test_ndt_heartbeat.sh must go red under some mutation,
#     EXCEPT the named CONTROLS below -- checks that prove a cell reached the branch it is about
#     (an rc of a bring-up or teardown that has nothing to do with the heartbeat). Each is listed
#     with that reason; one that is not a control and never went red fails the gate by name;
#   * 08_heartbeat.sh: every named mutation's self-test case must go red.
# Each mutation also names the ONE test (or check, or self-test case) that must go red for it.
#
# 🔴 EVERY MUTANT IS A COPY. p4_proxy/ (proxy_agent, tests, mininet, p4_src) and tools/p4_exercise
# are copied under a temp dir laid out like the repo; ndt is copied beside its siblings; 08 is
# copied with _common.sh, faults.sh and census_prepare.py; the root helper, which this work
# does NOT change, is only ever COPIED (for its pins) -- and the K mutants change
# that COPY's embedded daemon, to show test_heartbeat_contract sees a rename in the writer. Every
# source is re-hashed at the end, the helper among them. [Co-developed with claude code -- Adam]
#
# Usage:  tests/shell/mutate_p4_heartbeat_w.sh           PROXY_PY=/path/to/python to choose one
# Exit:   0 every mutation caught, every control green, every new test seen red;
#         1 otherwise; 2 refused (no interpreter, or a baseline was red or skipped a test);
#         3 a source changed.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
HBMOD="$REPO/p4_proxy/proxy_agent/link_heartbeat.py"
TOPOMGR="$REPO/p4_proxy/proxy_agent/topology_manager.py"
MAIN="$REPO/p4_proxy/proxy_agent/main.py"
ROUTES="$REPO/p4_proxy/proxy_agent/api_routes.py"
NDT="$REPO/tools/test_workflow/ndt"
HELPER="$REPO/tools/test_workflow/ndtwin-lab"
LIVE_DIR_REL="doc/audit/2026-09-04_p4-tutorial-exercise-prep/live-p1"
LIVE08="$REPO/$LIVE_DIR_REL/08_heartbeat.sh"
NDT_TEST="$HERE/test_ndt_heartbeat.sh"
SOURCES=("$HBMOD" "$TOPOMGR" "$MAIN" "$ROUTES" "$NDT" "$HELPER" "$LIVE08" "$NDT_TEST")
#: The base commit the new classes are counted from.
CLASSES_BASE=580767a8

MODULES="tests.test_link_heartbeat tests.test_heartbeat_watchdog tests.test_heartbeat_fabric \
tests.test_heartbeat_contract tests.test_flowentry_read_only tests.test_flowentry_withheld tests.test_link_state_entry tests.test_route_binding \
tests.test_link_watchdog tests.test_declared_links tests.test_switch_state tests.test_startup"

NEW_CLASSES="tests.test_link_heartbeat:* tests.test_heartbeat_watchdog:* \
tests.test_heartbeat_fabric:* tests.test_heartbeat_contract:* tests.test_flowentry_read_only:* \
tests.test_flowentry_withheld:*"
#: Two first-cut tests changed on purpose (6e246f2d), asserted as they are now.
NEW_TESTS="tests.test_route_binding.AWriteWithNoBindingIs501OnTheRenamedFixtureTest.test_an_external_control_plane_refuses_first_as_it_always_did
tests.test_link_state_entry.TheEntryIsNotWiredInThisCutTest.test_its_one_caller_is_the_watchdog_pass_ingesting_the_heartbeat"

#: test_ndt_heartbeat.sh checks that are CONTROLS: each proves its cell reached the branch it is
#: about, and goes red only when code with nothing to do with the heartbeat breaks.
NDT_CONTROLS="🔴 the bring-up succeeds
  a reused fabric: rc 0
  (it did take the reuse branch)
  a package on NDTwin's pipeline comes up
  (the pipeline kind was read as ndtwin)
  the baseline fabric comes up
  an external package comes up
  (the pipeline kind was read as foreign)
  the teardown succeeds
  and the teardown still went on to the topology
  a proxy that never came up: rc 1
  the replacement comes up"

MAIN_WT="$(git -C "$REPO" worktree list --porcelain 2>/dev/null | awk '/^worktree /{print $2; exit}')"
PY=""
for c in "${PROXY_PY:-}" "$REPO/p4_proxy/venv/bin/python" "${MAIN_WT:-/nonexistent}/p4_proxy/venv/bin/python"; do
    [[ -n "$c" && -x "$c" ]] || continue
    "$c" -c 'import fastapi, networkx, grpc; from p4.config.v1 import p4info_pb2' >/dev/null 2>&1 || continue
    PY="$c"; break
done
[[ -n "$PY" ]] || { echo "REFUSE: no interpreter with fastapi/networkx/grpc/p4runtime. Set PROXY_PY=." >&2; exit 2; }
echo "interpreter: $PY"

BK=$(mktemp -d "${TMPDIR:-/tmp}/ndt-hbw-mutate-XXXXXX")
trap 'rm -rf "$BK"' EXIT
RED_LOG="$BK/ever_red.txt"; : > "$RED_LOG"
NDT_RED_LOG="$BK/ndt_ever_red.txt"; : > "$NDT_RED_LOG"
declare -A BASE_SHA
for f in "${SOURCES[@]}"; do BASE_SHA["$f"]=$(sha256sum "$f" | cut -d' ' -f1); done
SURVIVORS=0
MUTATIONS=0

# === 08's mutant tree, and what it may reach (09-27) ========================
# [Co-developed with claude code -- Adam] 08's self-test runs in a tree of COPIES (08, _common.sh,
# faults.sh, ...) plus links to what it only READS: the proxy's constants (consts imports
# proxy_agent) and the venv's interpreter. _common.sh names the lab-state knobs relative to that
# tree -- $REPO/p4_proxy/mininet/{host_count_override,app_package_override,telemetry_override} --
# so a link to the whole of p4_proxy puts the checkout's real knobs inside every mutant tree, and
# a mutant that writes a knob writes the checkout's. ltree builds the tree; ltree_leaks names every
# way out of it other than the two read-only links; the gate refuses before any mutation runs if
# there is one, and checks that the leak check sees a whole-p4_proxy link (its control).
# [Co-developed with claude code -- Adam] (09-27) the control used to ask
# for "at least one line", and a whole-p4_proxy link gives two -- the knob it exposes and the link
# itself -- so either branch of ltree_leaks alone kept the control green. ltree_control asks for
# each line by name.
ltree() {   # ltree <dir>
    local d="$1"
    mkdir -p "$d/$LIVE_DIR_REL" "$d/tools/test_workflow" "$d/doc/audit/2026-09-25_p4-heartbeat/spike" "$d/tmp"
    cp "$REPO/$LIVE_DIR_REL/_common.sh" "$LIVE08" "$d/$LIVE_DIR_REL/"
    # [Co-developed with claude code -- Adam] 08's identity gate runs these two
    cp "$REPO/$LIVE_DIR_REL/code_identity.py" "$REPO/$LIVE_DIR_REL/venv_fingerprint.sh" "$d/$LIVE_DIR_REL/"
    cp "$REPO/tools/test_workflow/faults.sh" "$REPO/tools/test_workflow/qdisc_snapshot.sh" "$d/tools/test_workflow/"
    cp "$REPO/doc/audit/2026-09-25_p4-heartbeat/spike/census_prepare.py" "$d/doc/audit/2026-09-25_p4-heartbeat/spike/"
    mkdir -p "$d/p4_proxy"   # a real directory: its mininet/ (the knobs) is simply not there
    ln -s "$REPO/p4_proxy/proxy_agent" "$d/p4_proxy/proxy_agent"
    # [Co-developed with claude code -- Adam] The venv is git-excluded, so a linked worktree has none.
    # Link the one the interpreter this gate chose ($PY, which honours PROXY_PY and falls back to the
    # main worktree's) lives in, so 08 runs on the same interpreter as the rest of the gate.
    ln -s "$(dirname "$(dirname "$PY")")" "$d/p4_proxy/venv"
}
ltree_leaks() {   # ltree_leaks <dir> -> one line per way out of the tree; nothing when sealed
    local d="$1" k l
    for k in host_count_override app_package_override telemetry_override; do
        [[ -e "$d/p4_proxy/mininet/$k" ]] && echo "p4_proxy/mininet/$k resolves to $(readlink -f "$d/p4_proxy/mininet/$k")"
    done
    while IFS= read -r l; do
        case "${l#"$d"/}" in
            p4_proxy/proxy_agent|p4_proxy/venv) ;;
            *) echo "${l#"$d"/} is a link to $(readlink -f "$l")" ;;
        esac
    done < <(find "$d" -type l)
}
ltree_control() {   # ltree_control <dir> -> one line per branch of ltree_leaks that does NOT see a
                    # whole-p4_proxy link laid in <dir>; nothing when both do
    local c="$1" got
    mkdir -p "$c"; ln -s "$REPO/p4_proxy" "$c/p4_proxy"
    got="$(ltree_leaks "$c")"
    /usr/bin/grep -qxF "p4_proxy/mininet/host_count_override resolves to $(readlink -f "$REPO/p4_proxy/mininet/host_count_override")" <<<"$got" \
        || echo "the knob branch does not see the checkout's host_count_override through it"
    /usr/bin/grep -qxF "p4_proxy is a link to $(readlink -f "$REPO/p4_proxy")" <<<"$got" \
        || echo "the link branch does not see the link itself"
}
lprobe="$BK/ltree-probe"; ltree "$lprobe"
lleaks="$(ltree_leaks "$lprobe")"
lctl="$BK/ltree-control"; lmiss="$(ltree_control "$lctl")"
if [[ -n "$lmiss" ]]; then
    echo "REFUSE: the leak check's control, a tree that links all of p4_proxy, is not seen whole -- it proves nothing:"
    sed 's/^/  /' <<<"$lmiss"; exit 2
fi
if [[ -n "$lleaks" ]]; then
    echo "REFUSE: 08's mutant tree reaches out of itself -- a mutant could write the checkout's lab state:"
    sed 's/^/  /' <<<"$lleaks"; exit 2
fi
echo "08's mutant tree: only p4_proxy/proxy_agent and p4_proxy/venv lead out of it, and no lab-state knob is in it"
rm -rf "$lprobe" "$lctl"

# === the proxy ====================================================================================
lay_out() {   # $1 = a directory to become a repo-shaped copy
    local d="$1"
    mkdir -p "$d/p4_proxy/p4_src" "$d/tools/test_workflow" "$d/home" "$d/tmp"
    cp -r "$REPO/p4_proxy/proxy_agent" "$REPO/p4_proxy/tests" "$REPO/p4_proxy/mininet" "$d/p4_proxy/"
    cp "$REPO/p4_proxy/p4_src/"*.p4 "$d/p4_proxy/p4_src/"
    cp -rL "$REPO/p4_proxy/p4_src/build" "$d/p4_proxy/p4_src/" 2>/dev/null
    cp -r "$REPO/tools/p4_exercise" "$d/tools/"
    cp "$HELPER" "$d/tools/test_workflow/ndtwin-lab"
    ln -s "$REPO/setting" "$d/setting"
    find "$d" -name __pycache__ -type d -prune -exec rm -rf {} + 2>/dev/null
}

run_against() {
    ( cd "$1/p4_proxy" && HOME="$1/home" TMPDIR="$1/tmp" PYTHONPATH="$1/p4_proxy" \
        PYTHONDONTWRITEBYTECODE=1 timeout 300 "$PY" -m unittest $MODULES -v 2>&1 )
}

red_ids() { sed -n -E 's/^(FAIL|ERROR): ([^ ]+) \(([^)]*)\).*/\3/p' | sort -u; }

report() {   # $1 = mutation name, $2 = mutant dir, $3 = the test that must go red
    local out rc reds
    MUTATIONS=$((MUTATIONS+1))
    out=$(run_against "$2"); rc=$?
    reds=$(red_ids <<<"$out")
    printf '%s\n' "$reds" >> "$RED_LOG"
    if [[ "$rc" -eq 124 ]]; then
        SURVIVORS=$((SURVIVORS+1)); printf '  🔴 HUNG   %-70s\n' "$1"
    elif [[ "$rc" -ne 0 ]] && /usr/bin/grep -qE "^(FAIL|ERROR): $3 " <<<"$out"; then
        printf '  caught   %-70s (%s went red)\n' "$1" "$3"
    else
        SURVIVORS=$((SURVIVORS+1))
        printf '  SURVIVED %-70s (%s stayed green)\n' "$1" "$3"
        /usr/bin/grep -E '^(FAIL|ERROR|OK|Ran )' <<<"$out" | head -5 | sed 's/^/             /'
    fi
    rm -rf "$2"
}

# The parameters are NAMED so tests/shell/check_gate_anchors.py can read this gate. The anchor must
# occur exactly once, so a mutation cannot land somewhere other than where it says.
mutant() {   # $1 = label, $2 = file to mutate, $3 = the anchor, $4 = its replacement
    local label="$1" file="$2" old="$3" new="$4"
    local d="$BK/$label"; mkdir -p "$d"
    lay_out "$d"
    python3 - "$d/${file#"$REPO/"}" "$old" "$new" <<'PY'
import sys
p, a, b = sys.argv[1], sys.argv[2], sys.argv[3]
s = open(p).read()
assert a != b, "identity mutation: %s" % a[:70]
assert s.count(a) == 1, "anchor not unique (%d hits): %s" % (s.count(a), a[:70])
open(p, "w").write(s.replace(a, b))
PY
    echo "$d"
}

echo "proxy baseline (must be green before any mutation):"
base="$BK/base"; mkdir -p "$base"; lay_out "$base"
base_out=$(run_against "$base")
if ! /usr/bin/grep -qE '^OK' <<<"$base_out"; then
    /usr/bin/grep -E '^(Ran |OK|FAILED|FAIL:|ERROR:)' <<<"$base_out" | head -20
    echo "  proxy baseline is RED -- mutations prove nothing on a red baseline"; exit 2
fi
/usr/bin/grep -E '^(Ran |OK)' <<<"$base_out" | sed 's/^/  /'
# [Co-developed with claude code -- Adam] A test the baseline skipped did not run, so a mutation only it
# catches would be scored SURVIVED: refuse instead (lib_gate_skips.sh).
source "$HERE/lib_gate_skips.sh"
gate_baseline_skips <<<"$base_out" || exit 2
NEW_IDS="$BK/new_ids.txt"
( cd "$base/p4_proxy" && PYTHONPATH="$base/p4_proxy" HOME="$base/home" TMPDIR="$base/tmp" \
    PYTHONDONTWRITEBYTECODE=1 "$PY" - $NEW_CLASSES > "$NEW_IDS.raw" <<'PY'
import importlib, sys, unittest
loader = unittest.TestLoader()
for spec in sys.argv[1:]:
    module_name, cls = spec.split(":")
    module = importlib.import_module(module_name)
    classes = ([getattr(module, n) for n in dir(module)
                if isinstance(getattr(module, n), type)
                and issubclass(getattr(module, n), unittest.TestCase)
                and getattr(module, n).__module__ == module.__name__]
               if cls == "*" else [getattr(module, cls)])
    for c in classes:
        for name in loader.getTestCaseNames(c):
            print(f"ID {module_name}.{c.__name__}.{name}")
PY
) || { echo "REFUSE: could not enumerate the new tests"; exit 2; }
{ sed -n 's/^ID //p' "$NEW_IDS.raw"; printf '%s\n' "$NEW_TESTS"; } | sort -u > "$NEW_IDS"
echo "  new proxy tests to be seen red: $(wc -l < "$NEW_IDS")"
# [Co-developed with claude code -- Adam]
# 🔴 THE SCAN READS THIS SEGMENT'S OWN HEAD, NOT THE WORKING TREE. Read from the working tree,
# "every class added since CLASSES_BASE" is also every class any LATER change adds, so this gate
# would go red on trunk the first time somebody else adds a proxy test -- which is exactly what
# the first cut's mutate_roles_binding.sh does at this segment's head (its NEW_CLASSES check,
# pinned to 6291db35, lists the 18 classes added here and counts them as its survivor).
# CLASSES_AT is the last commit of this segment that added a test class (it was later moved from
# d57531d9 to f8309d02, test_heartbeat_contract). A later change that adds one
# moves it, or runs with CLASSES_AT=worktree while it is uncommitted. It
# must be an ancestor of HEAD: a history that lost it (a squash-merge) is refused, not scanned
# as "no classes, none missing".
CLASSES_AT="${CLASSES_AT:-f8309d022bfce242af330976df0e292b98f2fc85}"
if [[ "$CLASSES_AT" != worktree ]] && ! git -C "$REPO" merge-base --is-ancestor "$CLASSES_AT" HEAD 2>/dev/null; then
    echo "REFUSE: CLASSES_AT $CLASSES_AT is not an ancestor of HEAD -- which classes this segment added cannot be read"
    exit 2
fi
# scan_classes <NEW_CLASSES> -- every module:class added between CLASSES_BASE and CLASSES_AT that
# the given list does not cover, one per line.
scan_classes() {
    "$PY" - "$REPO" "$CLASSES_BASE" "$CLASSES_AT" "$1" <<'PY'
import ast, glob, os, subprocess, sys
repo, base, at, listed = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4].split()
wild = {s.split(":")[0] for s in listed if s.endswith(":*")}
def classes(src):
    return {n.name for n in ast.parse(src).body if isinstance(n, ast.ClassDef)
            and any(isinstance(f, ast.FunctionDef) and f.name.startswith("test") for f in n.body)}
def show(rev, rel):
    r = subprocess.run(["git", "-C", repo, "show", f"{rev}:{rel}"], capture_output=True, text=True)
    return r.stdout if r.returncode == 0 else None
if at == "worktree":
    rels = sorted(os.path.relpath(p, repo) for p in glob.glob(f"{repo}/p4_proxy/tests/test_*.py"))
    read = lambda rel: open(f"{repo}/{rel}").read()
else:
    names = subprocess.run(["git", "-C", repo, "ls-tree", "--name-only", at, "p4_proxy/tests/"],
                           capture_output=True, text=True, check=True).stdout.split()
    rels = sorted(r for r in names if os.path.basename(r).startswith("test_") and r.endswith(".py"))
    read = lambda rel: show(at, rel)
if not rels:
    sys.exit("no test modules at " + at)
for rel in rels:
    module = "tests." + os.path.basename(rel)[:-3]
    then_src = show(base, rel)
    then = classes(then_src) if then_src is not None else set()
    for cls in sorted(classes(read(rel)) - then):
        if module not in wild:
            print(f"{module}:{cls}")
PY
}
missing=$(scan_classes "$NEW_CLASSES") \
    || { echo "REFUSE: could not compare the test classes with $CLASSES_BASE"; exit 2; }
# The scan's own control: with one module left off the list it must name that module's classes. A
# scan that read nothing (a wrong pin, an empty listing) would otherwise pass as "none missing".
probe=$(scan_classes "${NEW_CLASSES/tests.test_flowentry_read_only:\*/}") \
    || { echo "REFUSE: the class scan's control could not run"; exit 2; }
if ! /usr/bin/grep -qx 'tests.test_flowentry_read_only:ARefusedWriteIsA409Test' <<<"$probe"; then
    echo "REFUSE: the class scan cannot see an omission (its control named: ${probe:-nothing})"
    exit 2
fi
if [[ -n "$missing" ]]; then
    echo "  🔴 NEW_CLASSES omits class(es) added between $CLASSES_BASE and ${CLASSES_AT:0:8}:"
    sed 's/^/       /' <<<"$missing"
    SURVIVORS=$((SURVIVORS+1))
else
    echo "  NEW_CLASSES names every TestCase class added between $CLASSES_BASE and ${CLASSES_AT:0:8}" \
         "(the scan's control, one module left off, named its classes)"
fi
rm -rf "$base"
echo

echo "the report: trusted, alive, this fabric, this period"
m=$(mutant p01 "$HBMOD" \
    '    if st.st_uid != owner_uid:' \
    '    if False:')
report "P01: the owner is not checked (file or directory)" "$m" \
       "test_a_report_owned_by_somebody_else_is_not_evidence"
m=$(mutant p02 "$HBMOD" \
    '    if st.st_mode & 0o022:' \
    '    if False:')
report "P02: group/other-writable is not checked" "$m" "test_an_other_writable_report_is_not_evidence"
m=$(mutant p03 "$HBMOD" \
    '        _check_owner_and_mode(path, st, owner_uid)' \
    '        pass')
report "P03: only the directory is checked, not the report itself" "$m" \
       "test_a_group_writable_report_is_not_evidence"
m=$(mutant p04 "$HBMOD" \
    '    _check_owner_and_mode(directory, dst, owner_uid)' \
    '    pass')
report "P04: the directory is not checked" "$m" "test_a_directory_somebody_else_can_write_is_not_trusted"
m=$(mutant p05 "$HBMOD" \
    'os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC' \
    'os.O_RDONLY | os.O_NONBLOCK | os.O_CLOEXEC')
report "P05: a symlink is followed" "$m" "test_a_symlink_is_not_followed"
m=$(mutant p06 "$HBMOD" \
    '        if not stat.S_ISREG(st.st_mode):' \
    '        if False:')
report "P06: a FIFO (anything not regular) is read" "$m" "test_a_fifo_is_refused_without_blocking"
m=$(mutant p07 "$HBMOD" \
    '            if total > MAX_REPORT_BYTES:' \
    '            if False:')
report "P07: no size cap" "$m" "test_a_report_larger_than_any_heartbeat_writes_is_refused"
m=$(mutant p08 "$HBMOD" \
    '    if status != "running":' \
    '    if False:')
report "P08: a stopped report is evidence" "$m" "test_a_stopped_heartbeat_is_not_running"
m=$(mutant p09 "$HBMOD" \
    '    if age > ALIVE_PERIODS * period or age < -CLOCK_SLACK_S:' \
    '    if age < -CLOCK_SLACK_S:')
report "P09: a report nobody rewrote is alive" "$m" "test_written_longer_ago_than_two_periods_is_stale"
m=$(mutant p09b "$HBMOD" \
    '    if age > ALIVE_PERIODS * period or age < -CLOCK_SLACK_S:' \
    '    if age > ALIVE_PERIODS * period:')
report "P09b: a report from another clock (the future) is alive" "$m" \
       "test_written_in_the_future_is_not_this_clock"
m=$(mutant p09c "$HBMOD" \
    'ALIVE_PERIODS = 2' \
    'ALIVE_PERIODS = 1')
report "P09c: one period of lag is already stale" "$m" "test_written_two_periods_ago_is_still_alive"
m=$(mutant p10 "$HBMOD" \
    '    if float(period) != float(period_expected):' \
    '    if False:')
report "P10: another period is judged with this proxy's timeout" "$m" \
       "test_another_period_is_a_mismatch_the_timeout_would_be_wrong_for"
m=$(mutant p11 "$HBMOD" \
    '    if not declared or missing:' \
    '    if not declared:')
report "P11: a report missing a declared direction is usable" "$m" \
       "test_a_declared_direction_the_report_does_not_carry_is_a_fabric_mismatch"
m=$(mutant p11b "$HBMOD" \
    '    if not declared or missing:' \
    '    if missing:')
report "P11b: nothing declared is usable" "$m" "test_no_declared_direction_at_all_is_not_usable"
m=$(mutant p12 "$HBMOD" \
    'heard={link: reported[link] for link in declared}' \
    'heard=dict(reported)')
report "P12: an undeclared direction is entered as evidence" "$m" \
       "test_a_direction_the_package_does_not_declare_is_disclosed_and_ignored"
m=$(mutant p13 "$HBMOD" \
    '    if not isinstance(doc, dict) or doc.get("format") != REPORT_FORMAT \
            or doc.get("source") != REPORT_SOURCE:' \
    '    if not isinstance(doc, dict):')
report "P13: format and source are not checked" "$m" "test_something_else_s_json_is_unreadable"
m=$(mutant p14 "$HBMOD" \
    '    if not all(isinstance(v, int) and not isinstance(v, bool) for v in link):' \
    '    if False:')
report "P14: a non-integer endpoint is accepted" "$m" "test_a_malformed_direction_is_unreadable"
m=$(mutant p15 "$HBMOD" \
    '                self._session, self._epoch = reading.session, reading.started_mono' \
    '                self._session, self._epoch = reading.session, (self._epoch if self._epoch is not None else reading.started_mono)')
report "P15: a new session keeps the old epoch" "$m" \
       "test_a_new_session_after_a_stop_counts_from_its_own_start"
m=$(mutant p15b "$HBMOD" \
    '                self._session, self._epoch = reading.session, reading.started_mono' \
    '                self._session, self._epoch = reading.session, reading.written_mono')
report "P15b: a new session counts from its report, not its start" "$m" \
       "test_a_new_session_counts_from_the_daemons_own_start"
m=$(mutant p16 "$HBMOD" \
    '                self._epoch = reading.written_mono' \
    '                pass')
report "P16: a gap in the same session does not restart the epoch" "$m" \
       "test_a_gap_in_the_same_session_restarts_the_epoch_at_the_report_that_ended_it"
m=$(mutant p17 "$HBMOD" \
    '            if last is not None and last >= epoch:' \
    '            if last is not None:')
report "P17: heard before the epoch counts as heard" "$m" "test_heard_before_the_epoch_is_not_heard"
m=$(mutant p18 "$HBMOD" \
    '                self._was_usable = False
                return reading, None' \
    '                self._was_usable = False
                return reading, []')
report "P18: an unusable report is empty evidence, not none" "$m" \
       "test_an_unusable_report_is_no_evidence_at_all"
m=$(mutant p18b "$HBMOD" \
    '                self._was_usable = False
                return reading, None' \
    '                self._was_usable = False
                return reading, [(link, False, self._clock()) for link in self.declared]')
report "P18b: no report reads as every direction silent (the network-wide false alarm)" "$m" \
       "test_a_heartbeat_that_never_ran_judges_nothing"
m=$(mutant p19 "$HBMOD" \
    '    period = _number(doc.get("period_s"))' \
    '    period = _number(doc.get("period"))')
report "P19: the period is read from the wrong key" "$m" \
       "test_a_well_formed_report_of_this_fabric_is_usable"
m=$(mutant p20 "$HBMOD" \
    '    except FileNotFoundError:
        return Reading(False, REASON_NOT_RUNNING,' \
    '    except FileNotFoundError:
        return Reading(False, REASON_UNREADABLE,')
report "P20: no report reads as unreadable, not as not running" "$m" \
       "test_no_report_at_all_is_a_heartbeat_that_is_not_running"
m=$(mutant p21 "$HBMOD" \
    '    try:
        doc = json.loads(raw)
    except ValueError as exc:
        return Reading(False, REASON_UNREADABLE, f"{path} does not parse: {exc}")' \
    '    doc = json.loads(raw)')
report "P21: a report that does not parse raises" "$m" \
       "test_a_report_that_does_not_parse_is_unreadable_not_a_crash"
m=$(mutant p22 "$HBMOD" \
    '    side = doc.get("side_effects") if isinstance(doc.get("side_effects"), dict) else None' \
    '    side = None')
report "P22: the side-effect counters are dropped" "$m" \
       "test_the_side_effect_counters_travel_with_the_reading"
m=$(mutant p23 "$HBMOD" \
    'REPORT_PATH = "/run/ndtwin-lab/heartbeat.json"' \
    'REPORT_PATH = "/run/ndtwin-lab/hb.json"')
report "P23: the proxy reads a file the helper does not write" "$m" \
       "test_the_report_path_is_the_one_the_root_helper_writes"
m=$(mutant p24 "$HBMOD" \
    'REPORT_OWNER_UID = 0' \
    'REPORT_OWNER_UID = 1000')
report "P24: the report may be owned by a user" "$m" \
       "test_the_owner_is_the_uid_the_helper_expects_of_its_daemon"

echo "the evidence, the one rule, the freeze"
m=$(mutant t01 "$TOPOMGR" \
    '        elif heard:
            entry["seen"] = True
            entry["at"] = max(entry["at"], at)' \
    '        elif heard:
            entry["seen"] = True
            entry["at"] = max(entry["at"], self._clock())')
report "T01: heard evidence is dated now, not when it was heard" "$m" \
       "test_a_heard_report_enters_the_time_it_was_heard_not_now"
m=$(mutant t02 "$TOPOMGR" \
    '        elif heard:
            entry["seen"] = True
            entry["at"] = max(entry["at"], at)' \
    '        elif heard:
            entry["seen"] = True
            entry["at"] = at')
report "T02: evidence can move backwards" "$m" "test_evidence_only_moves_forward"
m=$(mutant t03 "$TOPOMGR" \
    '        elif not entry["down"]:
            entry["at"] = max(entry["at"], at)' \
    '        else:
            entry["at"] = max(entry["at"], at)')
report "T03: silence revives a direction believed down" "$m" \
       "test_a_not_heard_report_on_a_down_direction_moves_nothing"
m=$(mutant t04 "$TOPOMGR" \
    '                                                "seen": heard}' \
    '                                                "seen": True}')
report "T04: a never-heard direction gets no startup grace" "$m" \
       "test_a_not_heard_report_on_a_new_direction_gives_it_the_startup_grace"
m=$(mutant t05 "$TOPOMGR" \
    '        entry["source"] = source' \
    '        pass')
report "T05: the evidence's source is not recorded" "$m" "test_the_source_is_recorded_on_the_evidence"
m=$(mutant t06 "$TOPOMGR" \
    '            elif at is not None:
                self._enter_evidence(' \
    '            if at is not None:
                self._enter_evidence(')
report "T06: timed evidence is entered with no watchdog running" "$m" \
       "test_without_a_watchdog_it_is_recorded_only_whatever_the_time"
m=$(mutant t07 "$TOPOMGR" \
    '            judge_at = self._ingest_link_evidence()' \
    '            judge_at = None')
report "T07: the pass never reads the heartbeat" "$m" \
       "test_a_tenth_past_the_beacon_timeout_both_directions_go_down_and_the_kernel_is_told"
m=$(mutant t08 "$TOPOMGR" \
    '                return _NOTHING_TO_JUDGE
            return self._evidence_judged_at' \
    '                return _NOTHING_TO_JUDGE
            return None')
report "T08: a dead heartbeat is judged at the clock (no freeze)" "$m" \
       "test_a_stale_report_freezes_every_link_where_it_was"
m=$(mutant t08b "$TOPOMGR" \
    '                return _NOTHING_TO_JUDGE
            return self._evidence_judged_at' \
    '                return None
            return self._evidence_judged_at')
report "T08b: evidence never usable yet is judged at the clock" "$m" \
       "test_evidence_attached_anew_judges_nothing_until_it_is_usable"
m=$(mutant t09 "$TOPOMGR" \
    '            self.report_external_link_state(*link, up=heard, source="heartbeat", at=at)' \
    '            self.report_external_link_state(*link, up=heard, source="heartbeat", at=at - 1.0)')
report "T09: the evidence is dated a second early (a stricter second rule)" "$m" \
       "test_a_cable_silent_for_exactly_the_beacon_timeout_is_still_up"
m=$(mutant t10 "$TOPOMGR" \
    '            self.report_external_link_state(*link, up=heard, source="heartbeat", at=at)' \
    '            self.report_external_link_state(*link, up=heard, source="heartbeat", at=min(x[2] for x in items))')
report "T10: one silent cable ages every direction" "$m" "test_the_other_six_directions_stay_up"
m=$(mutant t11 "$TOPOMGR" \
    '            self.report_external_link_state(*link, up=heard, source="heartbeat", at=at)' \
    '            with self._liveness_lock:
                self._enter_evidence(link, heard, at, "heartbeat")')
report "T11: the evidence bypasses the reserved entry" "$m" \
       "test_its_one_caller_is_the_watchdog_pass_ingesting_the_heartbeat"
m=$(mutant t12 "$TOPOMGR" \
    '            if self.routes_to_attached_hosts_only:
                print("[TopologyManager] link transition reported to the kernel and NOT rerouted: "' \
    '            if False:
                print("[TopologyManager] link transition reported to the kernel and NOT rerouted: "')
report "T12: a fabric that skips its routes is rerouted anyway" "$m" \
       "test_a_fabric_that_skips_its_routes_detects_and_does_not_reroute"
m=$(mutant t13 "$TOPOMGR" \
    '            if self.routes_to_attached_hosts_only:
                print("[TopologyManager] link transition reported to the kernel and NOT rerouted: "' \
    '            if True:
                print("[TopologyManager] link transition reported to the kernel and NOT rerouted: "')
report "T13: no fabric is ever rerouted" "$m" "test_an_owned_fabric_reroutes_on_the_transition"
m=$(mutant t14 "$TOPOMGR" \
    '                    **({"source": e["source"]} if "source" in e else {}),' \
    '                    **({}),')
report "T14: link_liveness hides the heartbeat as the source" "$m" \
       "test_link_liveness_names_the_heartbeat_as_the_source"
m=$(mutant t15 "$TOPOMGR" \
    '                    **({"source": e["source"]} if "source" in e else {}),' \
    '                    **({"source": e.get("source", "lldp")}),')
report "T15: an LLDP entry grows a source key" "$m" \
       "test_a_beacon_that_stops_still_times_out_on_the_proxys_clock"
m=$(mutant t16 "$TOPOMGR" \
    '        self.start_link_watchdog(seed_expected=False)' \
    '        self.start_link_watchdog(seed_expected=True)')
report "T16: the heartbeat watchdog seeds from the topology file" "$m" \
       "test_it_watches_the_declared_links_and_runs_the_one_watchdog_thread"
m=$(mutant t17 "$TOPOMGR" \
    '        evidence.poll()
        self.start_link_watchdog(seed_expected=False)' \
    '        self.start_link_watchdog(seed_expected=False)')
report "T17: nothing is read until the first pass" "$m" \
       "test_it_reads_the_report_once_at_once_so_the_state_is_known_before_the_first_pass"
m=$(mutant t18 "$TOPOMGR" \
    'period_s=LLDP_BEACON_INTERVAL_S, clock=self._clock,' \
    'period_s=5, clock=self._clock,')
report "T18: the evidence's period is a literal 5" "$m" \
       "test_the_topology_manager_reads_its_period_from_the_lldp_constant"
m=$(mutant t19 "$TOPOMGR" \
    '            self._last_packet_in[device_id] = now
            if lldp_info:' \
    '            self._last_packet_in[device_id] = now
            for _l, _e in self._link_beacons.items():
                if _l[2] == device_id and _l[3] == ingress_port:
                    _e["at"] = now
            if lldp_info:')
report "T19: a packet-in refreshes the link it arrived on" "$m" \
       "test_punted_heartbeat_frames_do_not_keep_a_cut_link_alive"
m=$(mutant t21 "$TOPOMGR" \
    '        self._record_watchdog_pass(pass_start, len(result["down"]), len(result["up"]))' \
    '        pass')
report "T21: no pass is recorded" "$m" "test_every_pass_is_recorded_with_its_times_and_its_transitions"
m=$(mutant t22 "$TOPOMGR" \
    '        self._watchdog_passes = collections.deque(maxlen=WATCHDOG_PASS_LOG)' \
    '        self._watchdog_passes = collections.deque()')
report "T22: the pass log grows without bound" "$m" "test_the_log_is_bounded"
m=$(mutant t23 "$TOPOMGR" \
    '            if judge_at is _NOTHING_TO_JUDGE:
                result = {"down": [], "up": [], "unacked": []}' \
    '            if judge_at is _NOTHING_TO_JUDGE:
                return {"down": [], "up": [], "unacked": []}')
report "T23: a pass with nothing to judge is not on record" "$m" "test_a_frozen_pass_is_recorded_too"
m=$(mutant t20 "$TOPOMGR" \
    '        #: Heartbeat link evidence and when it was last evaluated -- see the class attributes of the same names.
        #: [Co-developed with claude code -- Adam]
        self._link_evidence = None' \
    '        #: Heartbeat link evidence and when it was last evaluated -- see the class attributes of the same names.
        #: [Co-developed with claude code -- Adam]
        self._link_evidence = link_heartbeat.HeartbeatEvidence((), period_s=5)')
report "T20: every manager gets heartbeat evidence attached" "$m" "test_no_evidence_is_attached_by_default"

echo "which fabric, reroute, and what switch_state says"
m=$(mutant m01 "$MAIN" \
    '    if _fabric.get("declared_links"):
        _fabric["routes_blocked"] = _routes_blocked_word(clients, foreign)' \
    '    if True:
        _fabric["routes_blocked"] = _routes_blocked_word(clients, foreign)')
report "M01: NDTwin's own pipeline starts the heartbeat watchdog" "$m" \
       "test_an_all_ndtwin_fabric_does_not_start_it"
m=$(mutant m01b "$MAIN" \
    '    if _fabric.get("declared_links"):
        _fabric["routes_blocked"] = _routes_blocked_word(clients, foreign)' \
    '    if _fabric.get("declared_links") or read_only:
        _fabric["routes_blocked"] = _routes_blocked_word(clients, foreign)')
report "M01b: an external control plane on NDTwin's own pipeline starts it" "$m" \
       "test_an_external_fabric_on_ndtwins_own_pipeline_does_not_start_it"
m=$(mutant m02 "$MAIN" \
    '        started, error = _start_heartbeat_watchdog(topo)' \
    '        started, error = False, "mutant"')
report "M02: a foreign fabric never starts it" "$m" "test_a_foreign_fabric_starts_it_on_the_helpers_report"
m=$(mutant m03 "$MAIN" \
    '    if _fabric.get("declared_links"):
        _fabric["routes_blocked"] = _routes_blocked_word(clients, foreign)' \
    '    if _fabric.get("declared_links") and routes_owned:
        _fabric["routes_blocked"] = _routes_blocked_word(clients, foreign)')
report "M03: only an owned fabric starts it (no detection without reroute)" "$m" \
       "test_an_unbound_foreign_fabric_starts_it_too_detection_is_not_rerouting"
m=$(mutant m04 "$MAIN" \
    '        started, error = _start_heartbeat_watchdog(topo)' \
    '        started, error = _start_heartbeat_watchdog(topo)
        topo.start_link_watchdog(seed_expected=True)')
report "M04: the LLDP beacon watchdog is started beside it" "$m" \
       "test_the_lldp_beacons_stay_off_and_named_skipped_but_the_watchdog_runs"
m=$(mutant m05 "$MAIN" \
    '        _heartbeat["evidence"] = start(path=HEARTBEAT_REPORT_PATH, owner_uid=HEARTBEAT_REPORT_UID)' \
    '        _heartbeat["evidence"] = start()')
report "M05: the watchdog is not pointed at the helper's report" "$m" \
       "test_a_foreign_fabric_starts_it_on_the_helpers_report"
m=$(mutant m06 "$MAIN" \
    'HEARTBEAT_REPORT_UID = link_heartbeat.REPORT_OWNER_UID' \
    'HEARTBEAT_REPORT_UID = 1000')
report "M06: the report may be a user's" "$m" "test_a_foreign_fabric_starts_it_on_the_helpers_report"
m=$(mutant m07 "$MAIN" \
    '    if start is None:
        return False, ("AttributeError: this topology has no start_heartbeat_watchdog, so no "' \
    '    if start is None and False:
        return False, ("AttributeError: this topology has no start_heartbeat_watchdog, so no "')
report "M07: a topology without the entry is called anyway" "$m" \
       "test_a_topology_without_the_entry_does_not_stop_startup_and_says_so"
m=$(mutant m08 "$MAIN" \
    '        _heartbeat["evidence"] = start(path=HEARTBEAT_REPORT_PATH, owner_uid=HEARTBEAT_REPORT_UID)
    except Exception as e:  # noqa: BLE001 -- disclosed below, never fatal' \
    '        _heartbeat["evidence"] = start(path=HEARTBEAT_REPORT_PATH, owner_uid=HEARTBEAT_REPORT_UID)
    except ImportError as e:  # mutant: an OSError now stops startup')
report "M08: an entry that raises stops startup" "$m" "test_an_entry_that_raises_does_not_stop_startup"
m=$(mutant m09 "$MAIN" \
    '        if blocked is not None:' \
    '        if False:')
report "M09: an unbound fabric says reroute true" "$m" \
       "test_unbound_detects_by_heartbeat_and_does_not_reroute_and_says_why"
m=$(mutant m10 "$MAIN" \
    '        if reading is None or not reading.usable:' \
    '        if reading is None:')
report "M10: a stopped heartbeat still reroutes" "$m" \
       "test_owned_without_a_running_heartbeat_does_not_reroute_and_is_declared"
m=$(mutant m11 "$MAIN" \
    '        if not _fabric.get("heartbeat_watchdog"):' \
    '        if False:')
report "M11: a watchdog that never started is not the reason" "$m" \
       "test_owned_without_the_watchdog_does_not_reroute"
m=$(mutant m12 "$MAIN" \
    '    if route_binding.REASON_UNBOUND in words:' \
    '    if False:')
report "M12: unbound is named owned_by_package" "$m" "test_one_unbound_switch_is_enough"
m=$(mutant m13 "$MAIN" \
    '        elif binding.owner != route_binding.OWNER_NDTWIN:' \
    '        elif False:')
report "M13: a package-owned table does not block the reroute" "$m" \
       "test_a_package_owned_table_says_owned_by_package"
m=$(mutant m14 "$MAIN" \
    '            "link_discovery": "heartbeat" if usable else "declared"}' \
    '            "link_discovery": "declared"}')
report "M14: link_discovery never says heartbeat" "$m" \
       "test_owned_and_usable_reroutes_and_discovers_by_heartbeat"
m=$(mutant m15 "$MAIN" \
    '        for caps in out.values():
            caps.update(live)' \
    '        for caps in out.values():
            pass')
report "M15: capabilities never follow the heartbeat" "$m" \
       "test_owned_and_usable_reroutes_and_discovers_by_heartbeat"
m=$(mutant m16 "$MAIN" \
    '    return {"reroute": bool(available),' \
    '    return {"reroute": bool(available), "reroute_reason": _reason,')
report "M16: the capabilities grow a sixth key" "$m" "test_the_capabilities_keep_their_five_keys"
# [Co-developed with claude code -- Adam] (09-27) link_watchdog leaves
# control_plane.skipped exactly when the heartbeat drives the watchdog. E1 is the list as it was
# before the change; E2 takes it out whether or not the heartbeat watchdog started. E1b (it used to
# be E1's own change again) takes it out only where the routes are
# NDTwin's, so the owned fabric stays green and only the unbound one can catch it.
m=$(mutant e1 "$MAIN" \
    '        if started and SKIP_WATCHDOG in skipped:
            skipped.remove(SKIP_WATCHDOG)' \
    '        pass')
report "E1: link_watchdog stays named skipped while the heartbeat drives it" "$m" \
       "test_the_lldp_beacons_stay_off_and_named_skipped_but_the_watchdog_runs"
m=$(mutant e1b "$MAIN" \
    '        if started and SKIP_WATCHDOG in skipped:
            skipped.remove(SKIP_WATCHDOG)' \
    '        if started and SKIP_WATCHDOG in skipped and routes_owned:
            skipped.remove(SKIP_WATCHDOG)')
report "E1b: link_watchdog leaves the list only where the routes are NDTwin's" "$m" \
       "test_an_unbound_fabric_reports_its_watchdog_running_too"
# [Co-developed with claude code -- Adam] (09-27) the startup line's Skipped
# list is the served one. F2 prints link_watchdog in it whatever the heartbeat decided -- what the
# line said when it was printed before the decision.
m=$(mutant f2 "$MAIN" \
    '        print(foreign_note + f"Skipped: {'"'"', '"'"'.join(sorted(set(skipped)))}. The per-switch skips (no "' \
    '        print(foreign_note + f"Skipped: {'"'"', '"'"'.join(sorted(set(skipped) | {SKIP_WATCHDOG}))}. The per-switch skips (no "')
report "F2: the startup log names link_watchdog skipped while the heartbeat drives it" "$m" \
       "test_the_startup_log_names_the_same_skipped_list_switch_state_serves"
# [Co-developed with claude code -- Adam] 09-27, external detect-only. X1 declares nothing on an
# external control plane (the branch as it was); X2 lets its watchdog pass reroute; X3 asks the
# heartbeat before `external`; X5 predicts its links `none` again; X6/X7 the
# reroute detail; X8 a pipeline push on it (the write the tests count); X9 the external line's list.
m=$(mutant x1 "$MAIN" \
    '    elif read_only and foreign:' \
    '    elif False:')
report "X1: an external control plane on its own pipeline declares nothing" "$m" \
       "test_it_declares_its_links_and_starts_the_heartbeat_watchdog"
m=$(mutant x2 "$MAIN" \
    '    topo.routes_to_attached_hosts_only = SKIP_ROUTES in skipped' \
    '    topo.routes_to_attached_hosts_only = SKIP_ROUTES in skipped and not _fabric.get("external")')
report "X2: the external fabric's watchdog pass may reroute" "$m" \
       "test_the_route_writer_is_left_skipping_so_a_cut_rewrites_nothing"
m=$(mutant x2b "$MAIN" \
    '    topo.routes_to_attached_hosts_only = SKIP_ROUTES in skipped' \
    '    topo.routes_to_attached_hosts_only = SKIP_ROUTES in skipped and not _fabric.get("external")')
report "X2b: (the same, end to end: a real TopologyManager's cut)" "$m" \
       "test_the_cut_is_told_to_the_kernel_and_no_route_is_rewritten"
m=$(mutant x3 "$MAIN" \
    '    if _fabric.get("external"):
        # [Co-developed with claude code -- Adam] The detail says what the heartbeat does for this' \
    '    if _fabric.get("external") and not _fabric.get("declared_links"):
        # [Co-developed with claude code -- Adam] The detail says what the heartbeat does for this')
report "X3: the heartbeat is asked before external" "$m" \
       "test_even_with_every_table_bound_to_ndtwin_it_does_not_reroute"
m=$(mutant x3b "$MAIN" \
    '    if _fabric.get("external"):
        # [Co-developed with claude code -- Adam] The detail says what the heartbeat does for this' \
    '    if _fabric.get("external") and not _fabric.get("declared_links"):
        # [Co-developed with claude code -- Adam] The detail says what the heartbeat does for this')
report "X3b: (the same, seen as the reason on a usable heartbeat)" "$m" \
       "test_reroute_is_false_for_the_external_reason_even_when_the_heartbeat_is_usable"
m=$(mutant x5 "$MAIN" \
    '    fabric = {"lldp": runs, "watchdog": runs, "declared_links": foreign}' \
    '    fabric = {"lldp": runs, "watchdog": runs, "declared_links": foreign and not external}')
report "X5: the prediction says an external fabric declares nothing" "$m" \
       "test_the_prediction_before_startup_says_declared"
m=$(mutant x6 "$MAIN" \
    '                       "route is rewritten." if reading is not None and reading.usable else' \
    '                       "route is rewritten." if True else')
report "X6: the detail says cuts are detected when the heartbeat is not usable" "$m" \
       "test_an_unusable_heartbeat_is_declared_and_still_external"
m=$(mutant x7 "$MAIN" \
    '        if _fabric.get("heartbeat_watchdog"):
            reading = _heartbeat_reading()' \
    '        if False:
            reading = _heartbeat_reading()')
report "X7: the external detail never mentions the heartbeat" "$m" \
       "test_reroute_is_false_for_the_external_reason_even_when_the_heartbeat_is_usable"
m=$(mutant x8 "$MAIN" \
    '        if read_only or not client.json_path:
            continue' \
    '        if not client.json_path:
            continue')
report "X8: a pipeline is pushed on an external control plane" "$m" \
       "test_no_client_is_asked_to_write_anything"
m=$(mutant x9 "$MAIN" \
    '        print(f"[Proxy Agent] external control plane, skipped: {'"'"', '"'"'.join(sorted(set(skipped)))}. "' \
    '        print(f"[Proxy Agent] external control plane, skipped: {'"'"', '"'"'.join(sorted(set(skipped) | {SKIP_WATCHDOG}))}. "')
report "X9: the external line names link_watchdog skipped while the heartbeat drives it" "$m" \
       "test_the_startup_log_names_the_skipped_list_switch_state_serves"
# [Co-developed with claude code -- Adam] A switch startup did not push to is refused by the three
# flow verbs (tests/test_flowentry_withheld.py, which this gate counts whole): W1-W3 take the
# refusal off one verb each, W4 refuses every switch, W5 makes the release a no-op. W6-W9 are
# startup's (tests/test_startup.py): W6 drops the withhold of a switch that is refused after it
# read as confirmed, W7 lets an external fabric's switches be waited for, W8 drops the
# withhold before the wait, W9 drops the release in the wait loop. W10 and W11 mutate readopt
# (same file): W10 stops the old client before the new one is gated, W11 swaps the new client in
# before the gate.
m=$(mutant w1 "$TOPOMGR" \
    '        self._refuse_withheld(dpid, "written")  # [Co-developed with claude code -- Adam]' \
    '        pass')
report "W1: an install is written to a withheld switch" "$m" \
       "test_every_verb_is_409_naming_the_switch_and_nothing_is_written"
m=$(mutant w2 "$TOPOMGR" \
    '        self._refuse_withheld(dpid, "deleted")  # [Co-developed with claude code -- Adam]' \
    '        pass')
report "W2: a delete is written to a withheld switch" "$m" \
       "test_every_verb_is_409_naming_the_switch_and_nothing_is_written"
m=$(mutant w3 "$TOPOMGR" \
    '        self._refuse_withheld(dpid, "modified")  # [Co-developed with claude code -- Adam]' \
    '        pass')
report "W3: a modify is written to a withheld switch" "$m" \
       "test_every_verb_is_409_naming_the_switch_and_nothing_is_written"
m=$(mutant w4 "$TOPOMGR" \
    '        if dpid in getattr(self, "_routes_withheld", ()):' \
    '        if True:')
report "W4: every switch is refused, withheld or not" "$m" \
       "test_a_switch_that_was_never_withheld_is_unaffected"
m=$(mutant w5 "$TOPOMGR" \
    '            self._routes_withheld.discard(dpid)' \
    '            pass')
report "W5: a released switch stays refused" "$m" \
       "test_a_switch_that_was_released_is_written_to_again"
m=$(mutant w6 "$MAIN" \
    '            if i in refused and withhold is not None:' \
    '            if False:')
report "W6: a switch refused after it read as confirmed is not withheld" "$m" \
       "test_a_switch_that_stops_reading_as_confirmed_is_refused_and_withheld"
m=$(mutant w7 "$MAIN" \
    '    gated = [] if read_only else [i for i, c in clients.items() if c.json_path]' \
    '    gated = [i for i, c in clients.items() if c.json_path]')
report "W7: an external fabric's switches are waited for" "$m" \
       "test_an_external_control_plane_waits_for_nothing"
m=$(mutant w8 "$MAIN" \
    '            if not confirmed(i):
                withhold(i)' \
    '            if False:
                withhold(i)')
report "W8: no switch is withheld before the wait" "$m" \
       "test_a_route_written_while_startup_waits_does_not_reach_an_unconfirmed_switch"
m=$(mutant w9 "$MAIN" \
    '                waiting.remove(i)
                if release is not None:
                    release(i)' \
    '                waiting.remove(i)')
report "W9: the wait loop does not release a switch that confirmed" "$m" \
       "test_a_switch_released_mid_wait_and_then_refused_is_withheld_again"
m=$(mutant w10 "$TOPOMGR" \
    '                new.start(push_config=False)
                time.sleep(settle_s)' \
    '                if old is not None and old is not new:
                    old.stop()
                new.start(push_config=False)
                time.sleep(settle_s)')
report "W10: readopt stops the startup client before it gates the new one" "$m" \
       "test_a_readopt_is_refused_while_the_startup_stream_is_up_and_the_switch_stays_withheld"
m=$(mutant w11 "$TOPOMGR" \
    '                new.start(push_config=False)
                time.sleep(settle_s)' \
    '                self.switches[dpid] = new
                new.start(push_config=False)
                time.sleep(settle_s)')
report "W11: readopt swaps the new client in before it gates it" "$m" \
       "test_a_readopt_is_refused_while_the_startup_stream_is_up_and_the_switch_stays_withheld"
m=$(mutant x10 "$MAIN" \
    '        if started and SKIP_WATCHDOG in skipped:
            skipped.remove(SKIP_WATCHDOG)' \
    '        if started and SKIP_WATCHDOG in skipped and not _fabric.get("external"):
            skipped.remove(SKIP_WATCHDOG)')
report "X10: link_watchdog stays named skipped on an external fabric the heartbeat watches" "$m" \
       "test_link_watchdog_leaves_the_list_while_the_heartbeat_drives_it"
# [Co-developed with claude code -- Adam] (09-28) an external control plane on its
# own pipeline reports NO destination path. X11 never marks the fabric (the guess comes back
# through startup); X12 the pull ignores the mark; X13 the push ignores it; X14 the pull
# withholds the paths of every fabric (what the control cell is for).
m=$(mutant x11 "$MAIN" \
    '        topo.destination_paths_unknown = True' \
    '        pass')
report "X11: startup leaves an external fabric's paths to the shortest-path guess" "$m" \
       "test_startup_marks_an_external_fabric_on_its_own_pipeline_only"
m=$(mutant x11b "$MAIN" \
    '        topo.destination_paths_unknown = True' \
    '        pass')
report "X11b: (the same, seen as the paths the pull serves)" "$m" \
       "test_an_external_fabric_serves_no_path_over_its_declared_links"
m=$(mutant x12 "$ROUTES" \
    '    if getattr(topology, "destination_paths_unknown", False):' \
    '    if False:')
report "X12: the pull renders the guess on an external fabric" "$m" \
       "test_an_external_fabric_serves_no_path_over_its_declared_links"
m=$(mutant x13 "$TOPOMGR" \
    '        if self.destination_paths_unknown:' \
    '        if False:')
report "X13: a cut on an external fabric pushes the guess" "$m" \
       "test_a_cut_on_an_external_fabric_pushes_no_path"
m=$(mutant x14 "$ROUTES" \
    '    if getattr(topology, "destination_paths_unknown", False):' \
    '    if True:')
report "X14: the pull withholds the paths of every fabric" "$m" \
       "test_the_same_graph_without_the_flag_does_have_a_path_to_withhold"
m=$(mutant e2 "$MAIN" \
    '        if started and SKIP_WATCHDOG in skipped:' \
    '        if SKIP_WATCHDOG in skipped:')
report "E2: link_watchdog leaves the list even when the heartbeat watchdog did not start" "$m" \
       "test_a_heartbeat_watchdog_that_did_not_start_leaves_the_watchdog_named_skipped"
m=$(mutant m17 "$MAIN" \
    '    return evidence.last() if evidence is not None else None' \
    '    return _heartbeat.setdefault("frozen", evidence.last() if evidence is not None else None)')
report "M17: the answer is the one startup saw" "$m" "test_the_answer_follows_the_heartbeat_after_startup"
m=$(mutant m18 "$MAIN" \
    '        return (False, REROUTE_EXTERNAL,' \
    '        return (False, REROUTE_NO_LLDP_WATCHDOG,')
report "M18: external is not named as the reason" "$m" \
       "test_an_external_fabric_says_external_control_plane"
m=$(mutant m19 "$MAIN" \
    '    _fabric.update(external=read_only, heartbeat_watchdog=None, heartbeat_error=None,' \
    '    _fabric.update(external=False, heartbeat_watchdog=None, heartbeat_error=None,')
report "M19: startup forgets the fabric is external" "$m" \
       "test_an_external_fabric_says_external_control_plane"
m=$(mutant m20 "$MAIN" \
    '        return (True, None, "LLDP and its link watchdog run on this fabric")' \
    '        return (False, REROUTE_NO_LLDP_WATCHDOG, "LLDP and its link watchdog run on this fabric")')
report "M20: an all-NDTwin fabric stops rerouting" "$m" "test_an_all_ndtwin_fabric_is_what_it_was"
m=$(mutant m21 "$MAIN" \
    '        "frames_reached_hosts": (None if side is None
                                 else bool(side.get("forwarded_to_hosts", 0))),' \
    '        "frames_reached_hosts": False,')
report "M21: a frame at a host is never named" "$m" "test_a_frame_that_reached_a_host_is_named"
m=$(mutant m22 "$MAIN" \
    '        "census": HEARTBEAT_CENSUS,' \
    '        "census": {},')
report "M22: the census is not served" "$m" \
       "test_the_block_carries_the_live_counters_and_segment_s_census"
m=$(mutant m23 "$MAIN" \
    '    if not _fabric.get("declared_links") or _fabric.get("heartbeat_watchdog") is None:
        return None
    reading = _heartbeat_reading()
    side =' \
    '    if False:
        return None
    reading = _heartbeat_reading()
    side =')
report "M23: a fabric with no heartbeat serves a heartbeat block" "$m" \
       "test_an_all_ndtwin_fabric_does_not_start_it"
m=$(mutant m24 "$MAIN" \
    '        "state": ("usable" if reading is not None and reading.usable' \
    '        "state": ("usable" if reading is not None')
report "M24: a stopped heartbeat is reported usable" "$m" "test_a_stopped_heartbeat_is_reported_as_what_it_is"
m=$(mutant m25 "$MAIN" \
    'api_routes.inject_heartbeat_reports(reroute_report, heartbeat_report)' \
    'api_routes.inject_heartbeat_reports(None, None)')
report "M25: main never injects the two reports" "$m" "test_main_injects_both"

m=$(mutant m26 "$MAIN" \
    '        "watchdog_passes": _heartbeat_passes(),' \
    '        "watchdog_passes": [],')
report "M26: the passes are not served" "$m" "test_the_watchdogs_passes_are_served"
m=$(mutant m27 "$MAIN" \
    '    _heartbeat["passes"] = getattr(topo, "watchdog_passes", None)' \
    '    _heartbeat["passes"] = None')
report "M27: the passes are not read from the topology" "$m" "test_the_watchdogs_passes_are_served"

echo "the endpoint"
m=$(mutant a01 "$ROUTES" \
    '    if reroute_report is not None:
        state["reroute"] = reroute_report()' \
    '    if False:
        state["reroute"] = reroute_report()')
report "A01: switch_state never carries reroute" "$m" "test_both_blocks_reach_the_endpoint_at_the_top_level"
m=$(mutant a02 "$ROUTES" \
    '    if heartbeat_report is not None:
        state["heartbeat"] = heartbeat_report()' \
    '    if True:
        state["heartbeat"] = heartbeat_report() if heartbeat_report else None')
report "A02: an uninjected reporter still adds a key" "$m" "test_an_uninjected_reporter_adds_no_key"
m=$(mutant a03 "$ROUTES" \
    '        raise _route_write_unsupported(err, dpid)
    except ControlPlaneReadOnly as err:
        # A read-only external control plane refuses the write (409). [Co-developed with claude code -- Adam]
        raise _read_only_conflict(err, dpid)
    except FlowRequestUnusable as err:
        # [Co-developed with claude code -- Adam] FIXED-ISSUES C-6: refused before any switch' \
    '        raise _route_write_unsupported(err, dpid)
    except FlowRequestUnusable as err:
        # [Co-developed with claude code -- Adam] FIXED-ISSUES C-6: refused before any switch')
report "A03: add on an external control plane is 500 again" "$m" "test_add_is_409"
m=$(mutant a04 "$ROUTES" \
    '        raise _route_write_unsupported(err, dpid)
    except ControlPlaneReadOnly as err:
        # A read-only external control plane refuses the write (409). [Co-developed with claude code -- Adam]
        raise _read_only_conflict(err, dpid)
    except FlowRequestUnusable as err:
        # [Co-developed with claude code -- Adam] FIXED-ISSUES C-6, as on add.' \
    '        raise _route_write_unsupported(err, dpid)
    except FlowRequestUnusable as err:
        # [Co-developed with claude code -- Adam] FIXED-ISSUES C-6, as on add.')
report "A04: delete on an external control plane is 500 again" "$m" "test_delete_is_409"
m=$(mutant a05 "$ROUTES" \
    '        raise _route_write_unsupported(err, dpid)
    except ControlPlaneReadOnly as err:
        # A read-only external control plane refuses the write (409). [Co-developed with claude code -- Adam]
        raise _read_only_conflict(err, dpid)
    except FlowRequestUnusable as err:
        # [Co-developed with claude code -- Adam] FIXED-ISSUES C-6: this endpoint'"'"'s refusals are' \
    '        raise _route_write_unsupported(err, dpid)
    except FlowRequestUnusable as err:
        # [Co-developed with claude code -- Adam] FIXED-ISSUES C-6: this endpoint'"'"'s refusals are')
report "A05: modify on an external control plane is 500 again" "$m" "test_modify_is_409"
m=$(mutant a06 "$ROUTES" \
    '        detail={"error": "external control plane", "dpid": dpid, "message": str(err)})' \
    '        detail={"error": "read only", "dpid": dpid, "message": str(err)})')
report "A06: the 409 body is not /p4/table_entry's" "$m" "test_the_body_is_the_table_entry_endpoints_own"
m=$(mutant a07 "$ROUTES" \
    '@router.post("/stats/flowentry/delete_strict")' \
    '@router.post("/stats/flowentry/delete_strict_x")')
report "A07: delete_strict is not the delete handler" "$m" "test_both_delete_routes_are_that_handler"

# [Co-developed with claude code -- Adam] Second pass: the census text
# and the contract between the two writers. The K mutants change the ROOT
# HELPER's embedded daemon -- in the mutant's copy only; the helper itself is never written, and
# the gate checks it byte-identical at the end -- because the contract test is what stands between
# a rename in the writer and a proxy reading `heartbeat_report_unreadable` (or zero hosts) live.
echo "the census, and the helper's report as the proxy reads it"
m=$(mutant m28 "$MAIN" \
    '               "skeletons do not build. The census started the heartbeat by hand (the "
               "helper, not ndt) on all 20. Since 2026-09-27 `ndt up p4 --app` is EXPECTED to "
               "start it on all 20 too -- on the 3 external control planes among them (p4runtime "
               "skeleton and solution, flowcache solution) detect only, and since 2026-09-28 only "
               "after ndt'"'"'s offline drop check proves the program drops the frame -- which is "
               "inferred from ndt'"'"'s rule and not yet measured under ndt (live-p1/08 PART=h5 checks "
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
               "switch ran the package'"'"'s compiled program (the daemon'"'"'s report names "
               "advanced_tunnel.json or flowcache.json for every switch) with no table entry, "
               "every direction heard all 5 frames sent and no host saw one -- the programs'"'"' "
               "default actions, the drop check'"'"'s question. P4Runtime had no pipeline config "
               "pushed (the FAILED_PRECONDITION ndt'"'"'s verify reports as '"'"'no pipeline loaded'"'"'); "
               "live-p1/08 PART=h5 is the first measurement with these programs loaded by their "
               "controllers, entries and all. Any other external program is checked the same way "
               "before the heartbeat starts on it; what its controller does later -- entries it "
               "installs, a pipeline it pushes itself, a default action it changes -- is not "
               "covered.",' \
    '               "skeletons do not build.",')
report "M28: the census does not say which arms ndt up starts it on" "$m" \
       "test_the_census_says_which_of_its_arms_ndt_up_starts_the_heartbeat_on"
m=$(mutant m28b "$MAIN" \
    '               "installs, a pipeline it pushes itself, a default action it changes -- is not "' \
    '               "installs -- is not "')
report "M28b: the census stops saying what the drop check does not cover" "$m" \
       "test_the_census_names_the_punt_blind_spot_on_external_control_planes"
# [Co-developed with claude code -- Adam] The sentence about the earlier raw goes back
# to "no pipeline was loaded", which that raw contradicts.
m=$(mutant m28d "$MAIN" \
    '               "switch of the fabric has). The census ran them with no controller: each "
               "switch ran the package'"'"'s compiled program (the daemon'"'"'s report names "' \
    '               "switch of the fabric has). The census ran them with no controller, so no "
               "pipeline was loaded (the daemon'"'"'s report names "')
report "M28d: the census says no pipeline was loaded" "$m" \
       "test_the_census_names_the_punt_blind_spot_on_external_control_planes"
m=$(mutant k01 "$HELPER" \
    '        end = lambda port: {"dpid": port.dpid, "port": port.port, "ifname": port.ifname}' \
    '        end = lambda port: {"switch_dpid": port.dpid, "port": port.port, "ifname": port.ifname}')
report "K01: the writer renames an endpoint's dpid" "$m" \
       "test_a_running_daemon_that_heard_every_direction_is_usable_evidence"
m=$(mutant k02 "$HELPER" \
    '            "written_mono": now_mono, "written_wall": now_wall,' \
    '            "written_at": now_mono, "written_wall": now_wall,')
report "K02: the writer renames written_mono" "$m" \
       "test_a_running_daemon_that_heard_every_direction_is_usable_evidence"
m=$(mutant k03 "$HELPER" \
    '            "period_s": PERIOD_S,' \
    '            "period": PERIOD_S,')
report "K03: the writer renames period_s" "$m" \
       "test_a_running_daemon_that_heard_every_direction_is_usable_evidence"
m=$(mutant k04 "$HELPER" \
    '                "forwarded_to_hosts": hosts,' \
    '                "to_hosts": hosts,')
report "K04: the writer renames forwarded_to_hosts (the proxy would read zero)" "$m" \
       "test_a_frame_leaving_a_host_port_reaches_the_proxy_as_forwarded_to_hosts"
m=$(mutant k05 "$HELPER" \
    '            "stop_reason": stop_reason,' \
    '            "reason": stop_reason,')
report "K05: the writer renames stop_reason" "$m" \
       "test_a_stopped_daemons_last_report_is_not_evidence_and_says_why"
m=$(mutant k06 "$HELPER" \
    '        os.chmod(tmp, 0o644)' \
    '        os.chmod(tmp, 0o664)')
report "K06: the writer leaves a group-writable report" "$m" \
       "test_the_file_the_daemons_writer_leaves_is_one_the_proxy_trusts"
m=$(mutant k07 "$HELPER" \
    '        rec["last_heard_mono"], rec["last_heard_wall"] = now_mono, now_wall' \
    '        rec["heard_mono"], rec["last_heard_wall"] = now_mono, now_wall')
report "K07: the writer records a heard frame under another key" "$m" \
       "test_a_running_daemon_that_heard_every_direction_is_usable_evidence"

# === ndt ===========================================================================================
echo
echo "ndt"
ndt_run() {   # ndt_run <ndt copy> [helper copy] -> the suite's output
    ( TMPDIR="$BK/tmp" NDT_UNDER_TEST="$1" HELPER_UNDER_TEST="${2:-$HELPER}" timeout 600 bash "$NDT_TEST" 2>&1 )
}
mkdir -p "$BK/tmp"
nmutant() {   # $1 = label, $2 = file to mutate (ndt or the helper), $3 = the anchor, $4 = its replacement
    local label="$1" file="$2" old="$3" new="$4"
    local d="$BK/$label"; mkdir -p "$d"
    cp "$NDT" "$REPO/tools/test_workflow/ports.sh" "$REPO/tools/test_workflow/sudo_surface.sh" "$d/"
    [[ -r "$REPO/tools/test_workflow/components.env" ]] && cp "$REPO/tools/test_workflow/components.env" "$d/"
    cp "$HELPER" "$d/ndtwin-lab"
    python3 - "$d/$(basename "$file")" "$old" "$new" <<'PY'
import sys
p, a, b = sys.argv[1], sys.argv[2], sys.argv[3]
s = open(p).read()
assert a != b, "identity mutation: %s" % a[:70]
assert s.count(a) == 1, "anchor not unique (%d hits): %s" % (s.count(a), a[:70])
open(p, "w").write(s.replace(a, b))
PY
    echo "$d"
}
nreport() {   # $1 = mutation name, $2 = mutant dir, $3 = the check that must go red
    local out
    MUTATIONS=$((MUTATIONS+1))
    out=$(ndt_run "$2/ndt" "$2/ndtwin-lab")
    sed -n 's/^  FAILED   //p' <<<"$out" >> "$NDT_RED_LOG"
    if /usr/bin/grep -qxF -- "  FAILED   $3" <<<"$out"; then
        printf '  caught   %-70s (check "%s" went red)\n' "$1" "$3"
    else
        SURVIVORS=$((SURVIVORS+1))
        printf '  SURVIVED %-70s (check "%s" stayed green)\n' "$1" "$3"
        /usr/bin/grep -E 'FAILED|^Ran ' <<<"$out" | head -4 | sed 's/^/             /'
    fi
    rm -rf "$2"
}
nbase="$BK/nbase"; mkdir -p "$nbase"
cp "$NDT" "$REPO/tools/test_workflow/ports.sh" "$REPO/tools/test_workflow/sudo_surface.sh" "$nbase/"
[[ -r "$REPO/tools/test_workflow/components.env" ]] && cp "$REPO/tools/test_workflow/components.env" "$nbase/"
nbase_out=$(ndt_run "$nbase/ndt")
if [[ "$(tail -1 <<<"$nbase_out")" != *", 0 failed" ]]; then
    tail -3 <<<"$nbase_out"; echo "  ndt baseline is RED"; exit 2
fi
echo "  ndt baseline: $(tail -1 <<<"$nbase_out")"
NDT_CHECKS="$BK/ndt_checks.txt"
sed -n 's/^  ok       //p' <<<"$nbase_out" | sort -u > "$NDT_CHECKS"
rm -rf "$nbase"

m=$(nmutant n01 "$NDT" \
    '    heartbeat_up_step "$app_pipe" "$app_mode"' \
    '    :')
nreport "N01: ndt up never starts the heartbeat" "$m" "🔴 exactly one 'heartbeat start'"
m=$(nmutant n02 "$NDT" \
    '    [[ "$1" == foreign:* ]]' \
    '    true')
nreport "N02: every bring-up starts it (NDTwin's pipeline too)" "$m" "🔴 and never asks for a heartbeat (it has LLDP)"
# [Co-developed with claude code -- Adam] 09-27, external detect-only: N03 is now the condition as it
# was before (no heartbeat on an external control plane); N03b drops the detect-only sentence, N03c
# says it on every foreign fabric.
m=$(nmutant n03 "$NDT" \
    '    [[ "$1" == foreign:* ]]' \
    '    [[ "$1" == foreign:* && "$2" != external ]]')
nreport "N03: an external control plane gets none again" "$m" "🔴 exactly one 'heartbeat start' on an external plane"
m=$(nmutant n03b "$NDT" \
    '        0) if [[ "$2" == external ]]; then' \
    '        0) if false; then')
nreport "N03b: an external fabric is told its cuts are routed around" "$m" "🔴 and ndt says it detects only"
m=$(nmutant n03c "$NDT" \
    '        0) if [[ "$2" == external ]]; then' \
    '        0) if true; then')
nreport "N03c: every foreign fabric is called detect-only" "$m" "🔴 a non-external foreign fabric is not called detect-only"
# [Co-developed with claude code -- Adam] F5 (09-28): the failure branch names the external reason.
m=$(nmutant n03d "$NDT" \
    '           if [[ "$2" == external ]]; then
               warn "  the fabric itself is up; the proxy reports reroute.reason external_control_plane' \
    '           if false; then
               warn "  the fabric itself is up; the proxy reports reroute.reason external_control_plane')
nreport "N03d: a failed start on an external plane names the foreign reason" "$m" \
        "🔴 a failed start on an external plane names external_control_plane"
# [Co-developed with claude code -- Adam] (09-28) on an external control plane the
# heartbeat starts only when the drop check proved the program drops its frame. N40 ignores the
# check; N41 takes could-not-tell as proof; N42 never runs it; N43 withholds it everywhere external;
# N44 hides the check's own lines; N45 fails the bring-up over it; N46 parses no reason out of it;
# N47 writes no record; N48 is silent on could-not-tell; N49 takes a check that never ran as
# proof; N50 runs it on every package; N51 withholds it on a foreign fabric that is not external;
# N52/N53 leave a stale record; N54/N55 the status row.
m=$(nmutant n40 "$NDT" \
    '    if [[ "$2" == external && "${HB_CHECK_RC:-}" != 0 ]]; then' \
    '    if false; then')
nreport "N40: the heartbeat starts on an external plane whatever the check said" "$m" \
        "🔴 and the heartbeat is NOT started"
m=$(nmutant n41 "$NDT" \
    '    if [[ "$2" == external && "${HB_CHECK_RC:-}" != 0 ]]; then' \
    '    if [[ "$2" == external && "${HB_CHECK_RC:-}" == 1 ]]; then')
nreport "N41: could-not-tell is taken as proof" "$m" \
        "🔴 could not tell: NOT started either (unknown is not a drop)"
m=$(nmutant n42 "$NDT" \
    '        if [[ "$app_mode" == external && "$app_pipe" == foreign:* ]]; then
            hb_drop_check_step "$app_dir"' \
    '        if false; then
            hb_drop_check_step "$app_dir"')
nreport "N42: the check never runs" "$m" \
        "🔴 the check ran once, on the package"
m=$(nmutant n43 "$NDT" \
    '    if [[ "$2" == external && "${HB_CHECK_RC:-}" != 0 ]]; then' \
    '    if [[ "$2" == external ]]; then')
nreport "N43: the heartbeat is withheld on every external plane, proven or not" "$m" \
        "🔴 proven dropped: the heartbeat starts"
m=$(nmutant n44 "$NDT" \
    '        0) ok "heartbeat drop check: every program drops its frame (${progs:-?}) -- the declared program'"'"'s default actions only; entries, a pipeline or a default action its controller sets later are not covered (${log#$REPO/})" ;;' \
    '        0) ok "heartbeat drop check: passed" ;;')
nreport "N44: the check's answer and its limit are not said" "$m" \
        "  the check's answer is said, in one line"
m=$(nmutant n44b "$NDT" \
    '    mkdir -p "$(dirname "$log")" 2>/dev/null && printf '"'"'%s\n'"'"' "$out" > "$log" 2>/dev/null' \
    '    :')
nreport "N44b: the whole answer is not kept" "$m" \
        "  and the whole of it is kept, in the log the line names"
# [Co-developed with claude code -- Adam] One log per bring-up.
m=$(nmutant n44c "$NDT" \
    '    log="$REPO/.test_run/logs/heartbeat_drop_check.$(date -u +%Y%m%dT%H%M%SZ).$$.log"' \
    '    log="$REPO/.test_run/logs/heartbeat_drop_check.0.0.log"')
nreport "N44c: every bring-up writes the same log" "$m" \
        "🔴 a second bring-up keeps its own log: the first one's is still there"
m=$(nmutant n48 "$NDT" \
    '        *) warn "heartbeat drop check could not tell (rc $rc) -- $HB_CHECK_WHY (${log#$REPO/})" ;;' \
    '        *) : ;;')
nreport "N48: could-not-tell is not said" "$m" \
        "  saying it could not tell"
m=$(nmutant n45 "$NDT" \
    '        printf '"'"'withheld %s %s\n'"'"' "$(date +%s)" "$why" > "$(hb_withheld_file)" 2>/dev/null
        return 0' \
    '        printf '"'"'withheld %s %s\n'"'"' "$(date +%s)" "$why" > "$(hb_withheld_file)" 2>/dev/null
        exit 1')
nreport "N45: a withheld heartbeat fails the bring-up" "$m" \
        "🔴 NOT dropped: the bring-up still succeeds"
m=$(nmutant n46 "$NDT" \
    '(.*: (NOT_DROPPED|UNKNOWN) -- .*)$/\1/p'"'"' | head -1)"' \
    '(.*: (NEVER_DROPPED|UNKNOWN_NEVER) -- .*)$/\1/p'"'"' | head -1)"')
nreport "N46: the check's reason is not carried to the warning" "$m" \
        "  with the check's own reason"
m=$(nmutant n47 "$NDT" \
    '        printf '"'"'withheld %s %s\n'"'"' "$(date +%s)" "$why" > "$(hb_withheld_file)" 2>/dev/null' \
    '        :')
nreport "N47: no record is written for 'ndt status'" "$m" \
        "🔴 and the record names it for 'ndt status'"
m=$(nmutant n49 "$NDT" \
    '    if [[ "$2" == external && "${HB_CHECK_RC:-}" != 0 ]]; then' \
    '    if [[ "$2" == external && "${HB_CHECK_RC:-0}" != 0 ]]; then')
nreport "N49: a check that never ran is taken as proof" "$m" \
        "🔴 a check that never ran is not proof: NOT started"
m=$(nmutant n50 "$NDT" \
    '        if [[ "$app_mode" == external && "$app_pipe" == foreign:* ]]; then
            hb_drop_check_step "$app_dir"' \
    '        if true; then
            hb_drop_check_step "$app_dir"')
nreport "N50: the check runs on every package" "$m" \
        "🔴 a foreign fabric that is not external: no check"
m=$(nmutant n50b "$NDT" \
    '        if [[ "$app_mode" == external && "$app_pipe" == foreign:* ]]; then
            hb_drop_check_step "$app_dir"' \
    '        if true; then
            hb_drop_check_step "$app_dir"')
nreport "N50b: (the same, on NDTwin's own pipeline)" "$m" \
        "  NDTwin's own pipeline: no check either"
m=$(nmutant n51 "$NDT" \
    '    if [[ "$2" == external && "${HB_CHECK_RC:-}" != 0 ]]; then' \
    '    if [[ "${HB_CHECK_RC:-}" != 0 ]]; then')
nreport "N51: a foreign fabric that is not external is held to the check too" "$m" \
        "  and its heartbeat starts as before"
m=$(nmutant n52 "$NDT" \
    '    rm -f "$(hb_withheld_file)"
    heartbeat_wanted "$1" "$2" || return 0' \
    '    heartbeat_wanted "$1" "$2" || return 0')
nreport "N52: a later bring-up leaves the last one's record" "$m" \
        "🔴 a later bring-up that starts it clears the record"
m=$(nmutant n53 "$NDT" \
    '    # [Co-developed with claude code -- Adam] The withheld record describes the fabric going away.
    rm -f "$(hb_withheld_file)"' \
    '    # [Co-developed with claude code -- Adam] The withheld record describes the fabric going away.
    :')
nreport "N53: 'ndt down' leaves the record behind" "$m" \
        "🔴 'ndt down' clears it with the fabric"
m=$(nmutant n54 "$NDT" \
    '    if [[ -f "$withheld" ]]; then' \
    '    if false; then')
nreport "N54: 'ndt status' does not say a heartbeat was withheld" "$m" \
        "🔴 a heartbeat the last bring-up withheld is said, with why"
m=$(nmutant n55 "$NDT" \
    '    if [[ -f "$withheld" ]]; then' \
    '    if true; then')
nreport "N55: 'ndt status' says withheld with no record" "$m" \
        "  and not when there is no record"
m=$(nmutant n04 "$NDT" \
    '    heartbeat_up_step "$app_pipe" "$app_mode"' \
    '    heartbeat_up_step "$app_pipe" "$app_mode"; [[ -e "$HB_PIDFILE" ]] || { rollback_up "the heartbeat did not start"; return 1; }')
nreport "N04: a heartbeat that does not start fails the bring-up" "$m" "🔴 rc 0 -- the fabric IS up"
m=$(nmutant n05 "$NDT" \
    '        3) info "heartbeat: nothing to watch -- this fabric has no inter-switch link (rc 3)" ;;' \
    '        9) info "heartbeat: nothing to watch -- this fabric has no inter-switch link (rc 3)" ;;')
nreport "N05: rc 3 is warned about as a failure" "$m" "🔴 and not as a failure"
m=$(nmutant n06 "$NDT" \
    '    heartbeat_up_step "$app_pipe" "$app_mode"

    # -- 2 + 3. proxy and kernel, via stack.sh --
    say "[2/3] proxy + kernel"
    info "stack.sh prompt is answered immediately: the fabric is already up"
    # CONVERGE_WAIT is an upper bound, not a sleep. 128 hosts means 16256 destination paths.
    local out rc
    stack_snapshot
    up_started stack
    out="$(printf '"'"'\n'"'"' \
           | TOPO_P4="$topo" CONVERGE_WAIT="${CONVERGE_WAIT:-300}" NO_COLOR=1 \
             STACK_RELAY_TAG="$STACK_RELAY_TAG_VALUE" bash "$STACK" up p4 2>&1)"
    rc=$?' \
    '    # -- 2 + 3. proxy and kernel, via stack.sh --
    say "[2/3] proxy + kernel"
    info "stack.sh prompt is answered immediately: the fabric is already up"
    # CONVERGE_WAIT is an upper bound, not a sleep. 128 hosts means 16256 destination paths.
    local out rc
    stack_snapshot
    up_started stack
    out="$(printf '"'"'\n'"'"' \
           | TOPO_P4="$topo" CONVERGE_WAIT="${CONVERGE_WAIT:-300}" NO_COLOR=1 \
             STACK_RELAY_TAG="$STACK_RELAY_TAG_VALUE" bash "$STACK" up p4 2>&1)"
    rc=$?
    heartbeat_up_step "$app_pipe" "$app_mode"')
nreport "N06: the heartbeat starts after the proxy" "$m" "🔴 before stack.sh starts the proxy"
m=$(nmutant n07 "$NDT" \
    '    heartbeat_stop_step "before the topology it watches is taken down" || {' \
    '    true || {')
nreport "N07: ndt down never stops the heartbeat" "$m" "🔴 one 'heartbeat stop'"
# [Co-developed with claude code -- Adam] Repointed 2026-11-06: [2/3] reads its own rc now, so the
# anchor runs to the line that calls topo-stop, and the stop moves below it as before.
m=$(nmutant n08 "$NDT" \
    '    heartbeat_stop_step "before the topology it watches is taken down" || {
        down_rc=1
        not_verified "the heartbeat daemon (its stop failed; sudo ndtwin-lab heartbeat status says whether it runs)"
    }
    # [Co-developed with claude code -- Adam] The withheld record describes the fabric going away.
    rm -f "$(hb_withheld_file)"

    say "[2/3] topology session"
    # [Co-developed with claude code -- Adam]
    # This was `sudo -n "$LAB" topo-stop 2>&1 | sed ...` with its rc dropped: without the lab grant the step
    # printed the one line from sudo and nothing from ndt, and the rc of the teardown did not count it. A
    # stop that failed is now said and counted; one sudo refused says it did not run, and why, in the words
    # of lab_status_failed_hint. LC_ALL/LANGUAGE pinned the way the capture in sudo_surface.sh pins them, so
    # the wording sudo prints is the one lab_call_verdict reads. lab_hint_said: the sudoers line is printed
    # once, not again under [3/3].
    local stop_out stop_rc stop_v lab_hint_said=0
    stop_out="$(LC_ALL=C LANGUAGE=C sudo -n "$LAB" topo-stop 2>&1)"; stop_rc=$?' \
    '    # [Co-developed with claude code -- Adam] The withheld record describes the fabric going away.
    rm -f "$(hb_withheld_file)"

    say "[2/3] topology session"
    # [Co-developed with claude code -- Adam]
    # This was `sudo -n "$LAB" topo-stop 2>&1 | sed ...` with its rc dropped: without the lab grant the step
    # printed the one line from sudo and nothing from ndt, and the rc of the teardown did not count it. A
    # stop that failed is now said and counted; one sudo refused says it did not run, and why, in the words
    # of lab_status_failed_hint. LC_ALL/LANGUAGE pinned the way the capture in sudo_surface.sh pins them, so
    # the wording sudo prints is the one lab_call_verdict reads. lab_hint_said: the sudoers line is printed
    # once, not again under [3/3].
    local stop_out stop_rc stop_v lab_hint_said=0
    stop_out="$(LC_ALL=C LANGUAGE=C sudo -n "$LAB" topo-stop 2>&1)"; stop_rc=$?
    heartbeat_stop_step "before the topology it watches is taken down" || {
        down_rc=1
        not_verified "the heartbeat daemon (its stop failed; sudo ndtwin-lab heartbeat status says whether it runs)"
    }')
nreport "N08: ndt down stops it after the topology" "$m" "🔴 before topo-stop"
m=$(nmutant n09 "$NDT" \
    '    heartbeat_stop_step "before the topology it watches is taken down" || {
        down_rc=1' \
    '    heartbeat_stop_step "before the topology it watches is taken down" || {
        true')
nreport "N09: a stop that failed is not a failed teardown" "$m" "🔴 a stop that failed: rc 1"
m=$(nmutant n09b "$NDT" \
    '        not_verified "the heartbeat daemon (its stop failed; sudo ndtwin-lab heartbeat status says whether it runs)"' \
    '        true')
nreport "N09b: the claim note does not say what was not verified" "$m" "🔴 and the claim note says what was not verified"
# [Co-developed with claude code -- Adam] Re-anchored 2026-11-16: the same test, now after the flag
# (HB_STEP_STOPPED) the rollback reads is cleared; the mutation is the same one, the pidfile test replaced by `true`.
m=$(nmutant n10 "$NDT" \
    '    HB_STEP_STOPPED=0; [[ -e "$HB_PIDFILE" || -L "$HB_PIDFILE" ]] || return 0' \
    '    HB_STEP_STOPPED=0; true')
nreport "N10: the helper is asked to stop whatever the pidfile says" "$m" "🔴 no pidfile: the helper is not asked at all"
m=$(nmutant n11 "$NDT" \
    'heartbeat_stop_step "before the running topology is replaced" || true; sudo -n "$LAB" topo-stop' \
    'sudo -n "$LAB" topo-stop')
nreport "N11: replacing a topology leaves its heartbeat running" "$m" \
        "🔴 the old heartbeat was stopped before the old topology"
# [Co-developed with claude code -- Adam] N12 and N29 anchor on the rc-0 branch as it reads since the
# external detect-only sentence was added beside it (09-27).
m=$(nmutant n12 "$NDT" \
    '        0) if [[ "$2" == external ]]; then' \
    '        0) heartbeat_stop_step "mutant"; if [[ "$2" == external ]]; then')
nreport "N12: the bring-up stops the heartbeat it just started" "$m" "  nothing was stopped on the way up"
# [Co-developed with claude code -- Adam] N13 re-anchored 2026-11-16 on the block as it reads now (the listing
# tests HB_STEP_STOPPED, set from the helper's answer); the mutation is the same one, the stage's body removed.
m=$(nmutant n13 "$NDT" \
    '            heartbeat)
                # [Co-developed with claude code -- Adam] A stage counts as stopped only when it
                # stopped something: a heartbeat only when the helper said it stopped a daemon
                # (recording the stage does not mean a daemon ran, and a stale or unreadable
                # pidfile makes the helper answer rc 0 having signalled nothing).
                if heartbeat_stop_step "this bring-up is being rolled back"; then
                    (( HB_STEP_STOPPED )) && stopped="${stopped:+$stopped, }heartbeat"
                else
                    rc=1
                fi
                ;;' \
    '            heartbeat)
                ;;')
nreport "N13: a rollback leaves the heartbeat running" "$m" "🔴 the rollback stopped the heartbeat"
m=$(nmutant n14 "$NDT" \
    '        up_started heartbeat
    fi
    out="$(sudo -n "$LAB" heartbeat start 2>&1)"; rc=$?' \
    '        UP_STARTED=(heartbeat ${UP_STARTED[@]+"${UP_STARTED[@]}"})
    fi
    out="$(sudo -n "$LAB" heartbeat start 2>&1)"; rc=$?')
nreport "N14: a rollback stops the heartbeat after the fabric" "$m" "🔴 before it stopped the topology"
m=$(nmutant n15 "$NDT" \
    '    # [Co-developed with claude code -- Adam] The heartbeat row.
    heartbeat_row' \
    '    :')
nreport "N15: ndt status has no heartbeat row" "$m" "🔴 cmd_status prints the heartbeat row"
m=$(nmutant n16 "$NDT" \
    'if status == "running" and period > 0 and age <= 2 * period:' \
    'if status == "running":')
nreport "N16: a report nobody rewrote reads running" "$m" "🔴 a running report nobody rewrote reads STALE"
m=$(nmutant n17 "$NDT" \
    'if hosts:
    out +=' \
    'if False:
    out +=')
nreport "N17: a frame at a host is not named" "$m" "🔴 a frame that reached a host is named"
m=$(nmutant n18 "$NDT" \
    'if not os.path.exists(path):
    print(f"none -- no report at {path} (no heartbeat has run since boot)")' \
    'if False:
    print(f"none -- no report at {path} (no heartbeat has run since boot)")')
nreport "N18: no report reads as unreadable" "$m" "  no report at all"
m=$(nmutant n19 "$NDT" \
    'heartbeat_row() {
    local line' \
    'heartbeat_row() {
    local line
    sudo -n "$LAB" heartbeat status > /dev/null 2>&1')
nreport "N19: the row asks sudo" "$m" "🔴 reading it needs no sudo"
m=$(nmutant n20 "$NDT" \
    '    out = (f"running (pid {d.get('"'"'pid'"'"')}, session {d.get('"'"'session'"'"')}) -- {n} direction(s), "' \
    '    out = (f"running (session {d.get('"'"'session'"'"')}) -- {n} direction(s), "')
nreport "N20: the running row loses its pid" "$m" "🔴 a fresh running report reads running, with its pid"
m=$(nmutant n21 "$NDT" \
    '    n = len(d.get("directions") or [])' \
    '    n = 0')
nreport "N21: the running row miscounts its directions" "$m" "  and its directions"
m=$(nmutant n22 "$NDT" \
    '    out = f"{status} ({d.get('"'"'stop_reason'"'"')}), {age:.0f} s ago"' \
    '    out = f"{status}, {age:.0f} s ago"')
nreport "N22: a stopped row loses why" "$m" "  a stopped report reads stopped, with why"
m=$(nmutant n23 "$NDT" \
    '    print(f"report unreadable ({type(exc).__name__}: {exc})")' \
    '    print("none")')
nreport "N23: an unreadable report is not said" "$m" "  an unreadable report says so"
m=$(nmutant n24 "$NDT" \
    'HB_PIDFILE=/run/ndtwin-lab/heartbeat.pid' \
    'HB_PIDFILE=/run/ndtwin-lab/heartbeat.pidfile')
nreport "N24: ndt's pidfile is not the helper's" "$m" "🔴 ndt's pidfile is the helper's HB_PIDFILE"
m=$(nmutant n25 "$NDT" \
    'HB_REPORT=/run/ndtwin-lab/heartbeat.json' \
    'HB_REPORT=/run/ndtwin-lab/report.json')
nreport "N25: ndt reads a report the helper does not write" "$m" "🔴 ndt's report is the file the helper's daemon writes"
m=$(nmutant n26 "$HELPER" \
    '("heartbeat.pid", "heartbeat.lock", "heartbeat.json")' \
    '("hb.pid", "heartbeat.lock", "heartbeat.json")')
nreport "N26: (a helper COPY) spells its pidfile otherwise" "$m" "  (which the helper spells that way)"
m=$(nmutant n27 "$HELPER" \
    '("heartbeat.pid", "heartbeat.lock", "heartbeat.json")' \
    '("heartbeat.pid", "heartbeat.lock", "hb.json")')
nreport "N27: (a helper COPY) names its report otherwise" "$m" "  (which the helper names that way)"
m=$(nmutant n28 "$NDT" \
    '    [[ -n "$out" ]] && printf '"'"'%s\n'"'"' "$out" | sed '"'"'s/^/      /'"'"'
    case "$rc" in' \
    '    case "$rc" in')
nreport "N28: the helper's start answer is not printed" "$m" "  the helper's answer is printed"
m=$(nmutant n29 "$NDT" \
    '               ok "heartbeat running on the inter-switch veths: a cut' \
    '               ok "started: a cut')
nreport "N29: ndt does not say what the heartbeat is for" "$m" "  and ndt says what it is for"
m=$(nmutant n30 "$NDT" \
    '        *) warn "heartbeat did NOT start (rc $rc): a cut link on this fabric will not be detected."' \
    '        *) info "heartbeat: rc $rc"')
nreport "N30: a heartbeat that did not start is not said" "$m" "🔴 and it says detection is off"
m=$(nmutant n31 "$NDT" \
    '    out="$(sudo -n "$LAB" heartbeat start 2>&1)"; rc=$?' \
    '    out="$(sudo -n "$LAB" heartbeat start 2>/dev/null)"; rc=$?')
nreport "N31: the helper's reason for refusing is dropped" "$m" "  with the helper's reason"
m=$(nmutant n32 "$NDT" \
    '    out="$(sudo -n "$LAB" heartbeat stop 2>&1)"; rc=$?
    [[ -n "$out" ]] && printf '"'"'%s\n'"'"' "$out" | sed '"'"'s/^/      /'"'"'' \
    '    out="$(sudo -n "$LAB" heartbeat stop 2>&1)"; rc=$?')
nreport "N32: the helper's stop answer is not printed" "$m" "  the helper's stop answer is printed"
m=$(nmutant n33 "$NDT" \
    '        err "heartbeat stop exited $rc -- the heartbeat daemon may still be running (its own line is above)"' \
    '        :')
nreport "N33: a failed stop is not said" "$m" "  it says so"
m=$(nmutant n34 "$NDT" \
    '    heartbeat_up_step "$app_pipe" "$app_mode"' \
    '    heartbeat_up_step "$app_pipe" "$app_mode"; rollback_up "mutant" > /dev/null 2>&1')
nreport "N34: a successful bring-up is rolled back after its heartbeat" "$m" "  and no rollback happened"
m=$(nmutant n35 "$NDT" \
    '        3) info "heartbeat: nothing to watch -- this fabric has no inter-switch link (rc 3)" ;;' \
    '        3) info "heartbeat: rc 3" ;;')
nreport "N35: rc 3 is not said as what it is" "$m" "  said as what it is, in ndt's own words"
# [Co-developed with claude code -- Adam] Repointed 2026-11-06 to the line that calls topo-stop now.
m=$(nmutant n36 "$NDT" \
    '    stop_out="$(LC_ALL=C LANGUAGE=C sudo -n "$LAB" topo-stop 2>&1)"; stop_rc=$?' \
    '    stop_out="$(LC_ALL=C LANGUAGE=C sudo -n "$LAB" topo-stop 2>&1)"; stop_rc=$?
    sudo -n "$LAB" cleanup > /dev/null 2>&1')
nreport "N36: (control of the counter) the teardown asks sudo once more" "$m" \
        "  and the teardown's own two sudo calls are the only ones"
m=$(nmutant n37 "$NDT" \
    '            stack)
                # [Co-developed with claude code -- Adam]
                # Some stack component was running before this run asked stack.sh for one: only what' \
    '            heartbeat_x)
                # [Co-developed with claude code -- Adam]
                # Some stack component was running before this run asked stack.sh for one: only what')
nreport "N37: a rollback does not stop the stack first" "$m" "  and after the stack"
m=$(nmutant n38 "$NDT" \
    '|| true; sudo -n "$LAB" topo-stop >/dev/null 2>&1 || stop_rc=$?; }' \
    '|| true; sudo -n "$LAB" topo-stop >/dev/null 2>&1 || stop_rc=$?; heartbeat_up_step "$app_pipe" "$app_mode"; }')
nreport "N38: the heartbeat starts before the new fabric is up" "$m" "  and a new one started after the new topology"
# --- every ndt check, seen red ---------------------------------------------------------------------
never=$(sort -u "$NDT_RED_LOG" | comm -23 "$NDT_CHECKS" - | /usr/bin/grep -vxF -f <(printf '%s\n' "$NDT_CONTROLS") || true)
controls_red=$(sort -u "$NDT_RED_LOG" | /usr/bin/grep -xF -f <(printf '%s\n' "$NDT_CONTROLS") || true)
if [[ -n "$never" ]]; then
    SURVIVORS=$((SURVIVORS+1))
    echo "🔴 ndt checks NEVER SEEN RED ($(/usr/bin/grep -c . <<<"$never")), none of them a named control:"
    sed 's/^/     /' <<<"$never"
else
    echo "every ndt check seen red except the $(/usr/bin/grep -c . <<<"$NDT_CONTROLS") named controls ($(wc -l < "$NDT_CHECKS") checks)"
fi
[[ -n "$controls_red" ]] && echo "  (controls that went red anyway: $(paste -sd';' <<<"$controls_red"))"

# === 08_heartbeat.sh --self-test ===================================================================
echo
echo "08_heartbeat.sh --self-test"
lmutant() {   # $1 = label, $2 = file (08), $3 = the anchor, $4 = its replacement
    local label="$1" file="$2" old="$3" new="$4"
    local d="$BK/$label"
    ltree "$d"   # [Co-developed with claude code -- Adam] (R-N1: the one builder, checked above)
    python3 - "$d/$LIVE_DIR_REL/$(basename "$file")" "$old" "$new" <<'PY'
import sys
p, a, b = sys.argv[1], sys.argv[2], sys.argv[3]
s = open(p).read()
assert a != b, "identity mutation: %s" % a[:70]
assert s.count(a) == 1, "anchor not unique (%d hits): %s" % (s.count(a), a[:70])
open(p, "w").write(s.replace(a, b))
PY
    echo "$d"
}
# [Co-developed with claude code -- Adam] (09-27) no byte-code either. The
# tree's p4_proxy/proxy_agent and p4_proxy/venv are LINKS to the checkout's, so a python that 08
# (or its _common.sh) starts would write __pycache__ into them.
lrun() { ( cd "$1" && TMPDIR="$1/tmp" PYTHONDONTWRITEBYTECODE=1 timeout 300 bash "$LIVE_DIR_REL/08_heartbeat.sh" --self-test 2>&1 ); }
lreport() {   # $1 = mutation name, $2 = mutant dir, $3 = the self-test case that must go red
    local out
    MUTATIONS=$((MUTATIONS+1))
    out=$(lrun "$2")
    if /usr/bin/grep -qF "🔴    $3" <<<"$out" && /usr/bin/grep -q '^SELF-TEST FAIL' <<<"$out"; then
        printf '  caught   %-70s (self-test case "%s" went red)\n' "$1" "$3"
    else
        SURVIVORS=$((SURVIVORS+1))
        printf '  SURVIVED %-70s (self-test case "%s" stayed green)\n' "$1" "$3"
        /usr/bin/grep -E '🔴|SELF-TEST' <<<"$out" | head -4 | sed 's/^/             /'
    fi
    rm -rf "$2"
}
lb="$BK/lbase"
ltree "$lb"
[[ -z "$(ltree_leaks "$lb")" ]] || { echo "REFUSE: the baseline tree leaks: $(ltree_leaks "$lb" | paste -sd';' -)"; exit 2; }
if [[ "$(lrun "$lb" | tail -1)" == "SELF-TEST PASS" ]]; then
    echo "  08 self-test baseline: SELF-TEST PASS"
else
    echo "  08 self-test baseline is RED -- its mutations would prove nothing"; exit 2
fi
rm -rf "$lb"

m=$(lmutant l01 "$LIVE08" \
    '       if (s.get("capabilities") or {}).get("reroute") is not want' \
    '       if False')
lreport "L01: caps accepts any reroute" "$m" "H1 one switch says reroute false"
m=$(lmutant l02 "$LIVE08" \
    '    got = (r.get("available"), r.get("reason"))' \
    '    got = want')
lreport "L02: reroute accepts any answer" "$m" "H1 unavailable is not available"
m=$(lmutant l03 "$LIVE08" \
    '    if h.get("state") == want:' \
    '    if True:')
lreport "L03: hb_state accepts any state" "$m" "H1 a stopped heartbeat is not usable"
m=$(lmutant l04 "$LIVE08" \
    '    n = side.get("forwarded_to_hosts", 0) or 0' \
    '    n = 0')
lreport "L04: the host-port rule is never a STOP" "$m" "host-port rule: the daemon counted one (report)"
m=$(lmutant l05 "$LIVE08" \
    '    if f is not None and r is not None and f[1] is False and r[1] is False:' \
    '    if f is not None and r is not None and (f[1] is False or r[1] is False):')
lreport "L05: one direction down counts as the cut" "$m" "H1 only one direction down"
m=$(lmutant l06 "$LIVE08" \
    '    if f == (True, True) and r == (True, True):' \
    '    if f == (True, True) or r == (True, True):')
lreport "L06: one direction back up counts as recovered" "$m" "H1 only one direction back up"
m=$(lmutant l07 "$LIVE08" \
    '        if into:' \
    '        if False:')
lreport "L07: a route still into the cut is not a failure" "$m" "H1 s3 still routes into the cut"
m=$(lmutant l08 "$LIVE08" \
    '        if set(pre) - set(post):' \
    '        if False:')
lreport "L08: a lost destination is not a failure" "$m" "H1 a destination lost its route"
m=$(lmutant l09 "$LIVE08" \
    '    if not used:
        return f"BAD before the cut no route used' \
    '    if False:
        return f"BAD before the cut no route used')
lreport "L09: a cut nothing routed over passes" "$m" "H1 a cut nothing routed over proves nothing"
m=$(lmutant l10 "$LIVE08" \
    '        if ap in pa.values() or bp in pb.values():' \
    '        if True:')
lreport "L10: pick_cut takes the first cable whether used or not" "$m" "  pick_cut on unused s1-s3 chose"
m=$(lmutant l11 "$LIVE08" \
    '    if s <= float(bound):' \
    '    if s <= float(bound) + 1.0:')
lreport "L11: the 20 s bound has a second of slack" "$m" "H1 over 20 s"
m=$(lmutant l12 "$LIVE08" \
    '    bad = [l for l in lines if "  OK " not in l]' \
    '    bad = []')
lreport "L12: H2 does not see the cut go down" "$m" "H2 went down once"
m=$(lmutant l13 "$LIVE08" \
    '    if c == "501" and d.get("outcome") == "unsupported_on_p4" and d.get("reason") == "unbound":' \
    '    if c == "501":')
lreport "L13: any 501 is the unbound refusal" "$m" "H3 501 for another reason"
m=$(lmutant l14 "$LIVE08" \
    '    if c == "409" and d.get("error") == "external control plane":' \
    '    if c in ("409", "500"):')
lreport "L14: the old 500 passes H4" "$m" "H4 the 500 of before"
m=$(lmutant l15 "$LIVE08" \
    '    diff = [f"{k[0]}/{k[1]}: {a.get(k)} vs {b[k]}" for k in sorted(b) if a.get(k) != b[k]]' \
    '    diff = [f"{k[0]}/{k[1]}" for k in sorted(b) if k not in a]')
lreport "L15: H5 compares arms by presence only" "$m" "H5 one arm differs"
m=$(lmutant l16 "$LIVE08" \
    '        if arm not in want and new:' \
    '        if False:')
lreport "L16: H5 misses a heartbeat on an arm that should have none" "$m" "H5 an arm that should have none had one"
m=$(lmutant l17 "$LIVE08" \
    '    leak = [s for s in ss if s["hosts"] not in ("0", "", "None")]' \
    '    leak = []')
lreport "L17: H5 never STOPs for the host-port rule" "$m" "H5 host-port rule in a sample"
m=$(lmutant l18 "$LIVE08" \
    '        if [[ "$TEARDOWN_DOWN_RC" != 0 && "$TEARDOWN_DOWN_RC" != 3 ]]; then
            keep_claim' \
    '        if false; then
            keep_claim')
lreport "L18: a refused down is released anyway" "$m" \
        "🔴 a refused down ended"
m=$(lmutant l19 "$LIVE08" \
    '    env -u NDT_MEASURING "$REAL_NDT" down > "$1" 2>&1 && rc=0 || rc=$?' \
    '    "$REAL_NDT" down > "$1" 2>&1 && rc=0 || rc=$?')
lreport "L19: a phase's down runs under the caller's measuring=" "$m" \
        "🔴 nd_down:"
m=$(lmutant l20 "$LIVE08" \
    'if [[ "${1:-}" != "--self-test" && -z "${NDT_OWNER:-}" ]]; then' \
    'if false; then')
lreport "L20: no NDT_OWNER is not refused" "$m" "🔴 no NDT_OWNER:"
m=$(lmutant l21 "$LIVE08" \
    ': "${CLAIM_MINUTES:=120}"' \
    ': "${CLAIM_MINUTES_08:=120}"')
lreport "L21: the claim's minutes are _common.sh's 45" "$m" \
        "🔴 CLAIM_MINUTES after the prelude"
m=$(lmutant l22 "$LIVE08" \
    '# 🔴 This script never declares a measurement; see the header.
unset NDT_MEASURING' \
    '# 🔴 This script never declares a measurement; see the header.
:')
lreport "L22: a caller's NDT_MEASURING survives the prelude" "$m" "  NDT_MEASURING after the prelude"
m=$(lmutant l23 "$LIVE08" \
    '        if (( rc == 3 && FABRIC_UP == 0 )); then
            echo "08: '"'"'ndt down'"'"' answered 3 (nothing was up) -- this run had already taken its own fabric down"' \
    '        if false; then
            echo "08: '"'"'ndt down'"'"' answered 3 (nothing was up) -- this run had already taken its own fabric down"')
lreport "L23: a run that took its own fabric down fails on finish's rc 3" "$m" \
        "a run already down ended"
m=$(lmutant l24 "$LIVE08" \
    'k = max(1, math.ceil((now + 0.3 - last - phi) / p))' \
    'k = 1')
lreport "L24: the cut is planned for a round already past" "$m" "  too close gave"
m=$(lmutant l25 "$LIVE08" \
    '    if (( $1 <= H1_WORST )); then echo "$PHI_WORST"; return; fi' \
    '    :')
lreport "L25: no cycle is cut at the worst phase" "$m" "phase_for gave"
m=$(lmutant l26 "$LIVE08" \
    'if len(ts) == 2 and all(isinstance(t, (int, float)) for t in ts):
    print(f"{max(ts):.3f}")' \
    'if len(ts) == 2 and all(isinstance(t, (int, float)) for t in ts):
    print(f"{min(ts):.3f}")')
lreport "L26: the cut's phase is measured from the EARLIER direction" "$m" "report_last gave"

m=$(lmutant l27 "$LIVE08" \
    '    if worst == "1" and phi > 1.0:' \
    '    if False:')
lreport "L27: a worst-phase cycle that missed its phase counts" "$m" "cycle: a worst-phase cut that landed before the round"
m=$(lmutant l28 "$LIVE08" \
    '    rep = [p for p in passes if (p.get("down") or 0) > 0 and p.get("start_mono", 0) >= l]' \
    '    rep = passes or [{"start_mono": 0.0}]')
lreport "L28: any pass is taken as the one that reported" "$m" "cycle: no reporting pass served"

# [Co-developed with claude code -- Adam] (09-26) the in-process instants,
# frames inside a window flagged not dropped, "20 s + what was measured", the restore's record.
m=$(lmutant l29 "$LIVE08" \
    '    budget = b + extra + overhead + window' \
    '    budget = b')
lreport "L29: the budget is the bare 20 s (nothing measured counts)" "$m" \
        "budget: over the strict 20 s by what was measured gave"
m=$(lmutant l30 "$LIVE08" \
    '        elif heard > cs:' \
    '        elif False:')
lreport "L30: a frame heard inside a cut window is not flagged" "$m" "cycle: a frame heard inside a cut window gave"
m=$(lmutant l31 "$LIVE08" \
    '        if h < rs:' \
    '        if h <= re_:')
lreport "L31: a frame inside the restore window is dropped as a leak (the spike's artefact)" "$m" \
        "restore with a frame inside its window gave"
m=$(lmutant l32 "$LIVE08" \
    '        t0="$EPOCHREALTIME"
        # shellcheck disable=SC2086 -- "parent H:D" is two words on purpose' \
    '        t0="$(date +%s.%N)"
        # shellcheck disable=SC2086 -- "parent H:D" is two words on purpose')
lreport "L32: the cut's instant comes from a forked date" "$m" \
        'cut_link/restore_link instants are not $EPOCHREALTIME'
m=$(lmutant l33 "$LIVE08" \
    '    if prev is not None and prev > l + t + 0.001:' \
    '    if False:')
lreport "L33: a pass after the timeout that missed the cut passes" "$m" \
        "cycle: a pass after the timeout that did not report the cut"
m=$(lmutant l34 "$LIVE08" \
    '        if name not in result["first"] and isinstance(h, (int, float)) and h != init.get(name):' \
    '        if isinstance(h, (int, float)) and h != init.get(name):')
lreport "L34: the watcher keeps the LATEST frame, not the first" "$m" "restore_watch gave"
m=$(lmutant l35 "$LIVE08" \
    '    INJECTED_IFACES=("${left[@]}")' \
    '    INJECTED_IFACES=()')
lreport "L35: an end the restore could not clean is forgotten" "$m" "restore_link left"
m=$(lmutant l36 "$LIVE08" \
    'fnum(down - A_s), fnum(prev),' \
    'fnum(down - B_e), fnum(prev),')
lreport "L36: detection counted from the second end's return (the shortest)" "$m" "cycle gave"
m=$(lmutant l37 "$LIVE08" \
    '    ps, pe = rep[-1]["start_mono"], rep[-1].get("end_mono")
    i = passes.index(rep[-1])' \
    '    ps, pe = rep[0]["start_mono"], rep[0].get("end_mono")
    i = passes.index(rep[0])')
lreport "L37: the first pass with a down is taken, not the one that made both down" "$m" \
        "cycle with two reporting passes gave"
m=$(lmutant l38 "$LIVE08" \
    '            if [[ -n "${T_CUT:-}" ]]; then' \
    '            if true; then')
lreport "L38: graph_until reads T_CUT before any cut (unbound under set -u)" "$m" \
        "graph_until before any cut gave"
m=$(lmutant l39 "$LIVE08" \
    '    [[ -z "${5:-}" ]] || sleep_until_mono "$5"' \
    '    :')
lreport "L39: the cut does not wait for its planned instant" "$m" "cut_link: the first call started off the plan"
m=$(lmutant l40 "$LIVE08" \
    '    for name, key, rs, re_ in (("a->b", "ab", RA_s, RA_e), ("b->a", "ba", RB_s, RB_e)):' \
    '    for name, key, rs, re_ in (("a->b", "ab", RA_s, RA_e), ("b->a", "ba", RA_s, RA_e)):')
lreport "L40: both directions judged against end A's restore window" "$m" \
        "restore: b->a heard before ITS end's restore started is a leak too"
m=$(lmutant l41 "$LIVE08" \
    '{ if ($9 <= b) print "yes"; else' \
    '{ if (1) print "yes"; else')
lreport "L41: the strict answer is always yes" "$m" "cut_cycle gave"
m=$(lmutant l42 "$LIVE08" \
    '        res="$(cut -f12 <<<"$RESTORE_ROW")"' \
    '        res="$(cat "$gout.elapsed")"')
lreport "L42: the recovery time is the poll's, not the record's" "$m" "restore_cycle gave"

# [Co-developed with claude code -- Adam] H1 is measured
# against the strict 20 s. 🔴 (09-27) at most ABOUT 20 s -- a cycle over it is
# DISCLOSED, verbatim, above the run's last line, and the run PASSes. L43 is the earlier F1 path
# put back (an OVER cycle fails H1); L44 judges the cycle's strict line again; L45 stops counting it;
# L46 carries the cycle's name but not its own line; L61 discloses only when nothing failed; L62
# drops H3's conclusion. (L50/L51 are H5's sampler mutants.)
m=$(lmutant l43 "$LIVE08" \
    '        disclose "$what: $over of $n cycle(s) over the strict ${DETECT_BOUND_S} s -- disclosed, not a failure (accepted: at most about ${DETECT_BOUND_S} s, the class of NDTwin'"'"'s own LLDP; strict_${DETECT_BOUND_S}s in 30_cycles.tsv) -- $list"' \
    '        VERDICT_RC=1
        VERDICT_WHY="$what: $over of $n cycle(s) OVER the strict ${DETECT_BOUND_S} s${VERDICT_WHY:+ (first failure before it: $VERDICT_WHY)}"
        bad "$VERDICT_WHY"')
lreport "L43: an OVER cycle FAILS H1 again (the earlier F1 path)" "$m" \
        "H1's last line with an OVER cycle was"
m=$(lmutant l44 "$LIVE08" \
    '            note "$label detection time (disclosed, not a failure): ${sv#OVER }"' \
    '            judge "BAD ${sv#OVER }" "$label detection time"')
lreport "L44: the cycle's strict line is judged again" "$m" "cut_cycle gave"
m=$(lmutant l45 "$LIVE08" \
    '        [[ "$CYCLE_STRICT" == OVER* ]] && STRICT_OVER=$(( STRICT_OVER + 1 ))' \
    '        :')
lreport "L45: an OVER cycle is not counted" "$m" "H1's last line with an OVER cycle was"
m=$(lmutant l46 "$LIVE08" \
    '            STRICT_OVER_LIST="${STRICT_OVER_LIST:+$STRICT_OVER_LIST; }$label: ${sv#OVER }"' \
    '            STRICT_OVER_LIST="${STRICT_OVER_LIST:+$STRICT_OVER_LIST; }$label"')
lreport "L46: the disclosure names the cycle but not its own line (not verbatim)" "$m" \
        "H1's last line with an OVER cycle was"
m=$(lmutant l61 "$LIVE08" \
    '    if (( over > 0 )); then
        disclose' \
    '    if (( over > 0 && VERDICT_RC == 0 )); then
        disclose')
lreport "L61: an over-cycle is disclosed only when nothing else failed" "$m" \
        "  H1's last line after an earlier failure was"
m=$(lmutant l62 "$LIVE08" \
    '# its OVER used to be a per-cycle FAIL; now it is repeated above the last line.
strict_conclude H3' \
    '# its OVER used to be a per-cycle FAIL; now it is repeated above the last line.
:')
lreport "L62: H3's one cycle is never concluded (its OVER never reaches the last lines)" "$m" \
        "  a live cut_cycle with no strict_conclude after it"
# [Co-developed with claude code -- Adam] (09-27) an exit before the phase's own
# conclusion (H1's loop, H3) is concluded by w_finish. L63 takes that away.
m=$(lmutant l63 "$LIVE08" \
    '    if (( ${STRICT_CYCLES:-0} > 0 )); then
        strict_conclude "${STRICT_PHASE:-H1}, cut short"
    fi' \
    '    :')
lreport "L63: an early exit drops the over-cycles measured before it" "$m" \
        "  H1's last lines after an early exit following an OVER cycle were"
# [Co-developed with claude code -- Adam] 09-27, external detect-only: H4's two new verdicts and the
# arm list. L64 reads only the source, L65 only one direction, L66 accepts any cable, L67 is the
# 17-arm list as it was.
m=$(lmutant l64 "$LIVE08" \
    '           if not isinstance(v, dict) or v.get("down") is not (word == "down") or v.get("source") != "heartbeat"]' \
    '           if not isinstance(v, dict) or v.get("source") != "heartbeat"]')
lreport "L64: the proxy's cut is read without its down flag" "$m" "H4 one direction still up"
m=$(lmutant l65 "$LIVE08" \
    '    got = {k: links.get(k) for k in (f"{a}:{ap}->{b}:{bp}", f"{b}:{bp}->{a}:{ap}")}' \
    '    got = {k: links.get(k) for k in (f"{a}:{ap}->{b}:{bp}",)}')
lreport "L65: only one direction of the cut is read" "$m" "H4 one direction still up"
m=$(lmutant l66 "$LIVE08" \
    '    if (a, ap, b, bp) in pairs and (b, bp, a, ap) in pairs:' \
    '    if True:')
lreport "L66: any cable is one the package declares" "$m" "H4 a cable the package does not declare"
m=$(lmutant l67 "$LIVE08" \
    'ecn/solution mri/skeleton mri/solution p4runtime/skeleton p4runtime/solution flowcache/solution"' \
    'ecn/solution mri/skeleton mri/solution"')
lreport "L67: HB_ARMS without the external arms (17, as before)" "$m" \
        "HB_ARMS names 17 arms, not 20"
# [Co-developed with claude code -- Adam] (09-28) L68: INT and TERM back on
# w_finish (N-1: a TERM'd run ends PASS). L69: w_finish names every cut-short phase H1. L70: it
# concludes even with nothing pending. L71: no hard ceiling (N-4). L72: an all-within tally is
# disclosed anyway.
m=$(lmutant l68 "$LIVE08" \
    "arm_traps() { trap w_finish EXIT; trap 'interrupted SIGINT 130' INT; trap 'interrupted SIGTERM 143' TERM; }" \
    'arm_traps() { trap w_finish EXIT INT TERM; }')
lreport "L68: INT and TERM run w_finish with the interrupted command's rc" "$m" \
        "TERM mid-H1 with nothing failed before it ended"
m=$(lmutant l69 "$LIVE08" \
    '        strict_conclude "${STRICT_PHASE:-H1}, cut short"' \
    '        strict_conclude "H1, cut short"')
lreport "L69: a cut-short conclusion always says H1" "$m" \
        "  H3's last lines after an early exit following an OVER cycle were"
m=$(lmutant l70 "$LIVE08" \
    '    if (( ${STRICT_CYCLES:-0} > 0 )); then
        strict_conclude "${STRICT_PHASE:-H1}, cut short"' \
    '    if (( ${STRICT_CYCLES:-0} >= 0 )); then
        strict_conclude "${STRICT_PHASE:-H1}, cut short"')
lreport "L70: w_finish concludes with nothing pending" "$m" \
        "  a clean run's output said 'cut short' or did not PASS"
m=$(lmutant l71 "$LIVE08" \
    '    if d > b + DETECT_CEILING_EXTRA_S:' \
    '    if False:')
lreport "L71: no hard ceiling -- a 36 s detection is a NOTE" "$m" \
        "strict 36 s is past the 35 s ceiling: a FAIL"
m=$(lmutant l72 "$LIVE08" \
    '    if (( over > 0 )); then
        disclose' \
    '    if (( over >= 0 )); then
        disclose')
lreport "L72: a tally with every cycle within 20 s is disclosed anyway" "$m" \
        "  an early exit with every cycle within 20 s ended"
# [Co-developed with claude code -- Adam] (09-28) L73 never asks whether the
# kernel accepted the report; L74 does not look at pipeline_commits.
m=$(lmutant l73 "$LIVE08" \
    '    if told == "told" and untold:' \
    '    if False:')
lreport "L73: H4 does not ask whether the kernel accepted the cut" "$m" \
        "H4 down at the proxy, not accepted by the kernel"
m=$(lmutant l74 "$LIVE08" \
    '    keys = ("pipeline_commits", "rules_timed", "table_generation")' \
    '    keys = ("rules_timed",)')
lreport "L74: H4 does not look at pipeline commits across the cut" "$m" \
        "H4 a pipeline commit across the cut"
m=$(lmutant l75 "$LIVE08" \
    '    untold = [k for k, v in got.items() if v.get("reported_to_kernel") is not True]' \
    '    untold = list(got)')
lreport "L75: H4 never believes the kernel accepted anything" "$m" \
        "H4 restored and the kernel accepted it"
# [Co-developed with claude code -- Adam] (09-28) L73b is
# L73 seen on the up side; L76 lets the restore run to the poll's 35 s (F9); L77 does not look at
# table_generation; L78 is the sampler without the report's written_wall.
m=$(lmutant l73b "$LIVE08" \
    '    if told == "told" and untold:' \
    '    if False:')
lreport "L73b: H4 does not ask whether the kernel accepted the restore" "$m" \
        "H4 up at the proxy, not accepted by the kernel"
m=$(lmutant l76 "$LIVE08" \
    '    d, b = float(elapsed), float(bound)
    if d <= b:
        return f"OK recovery' \
    '    d, b = float(elapsed), float(bound) + 15
    if d <= b:
        return f"OK recovery')
lreport "L76: H4's restore judged at the poll's 35 s, not the strict 20 s" "$m" \
        "H4 restore 20.5 s is over the strict 20 s"
m=$(lmutant l77 "$LIVE08" \
    '    keys = ("pipeline_commits", "rules_timed", "table_generation")' \
    '    keys = ("pipeline_commits", "rules_timed")')
lreport "L77: H4 does not look at table_generation across the cut" "$m" \
        "H4 only table_generation moved"
m=$(lmutant l78 "$LIVE08" \
    '                  d.get("written_wall"), d.get("stop_reason") or "",' \
    '                  "-", d.get("stop_reason") or "",')
lreport "L78: the sampler records no written_wall" "$m" \
        "H5 sampler rows"
# [Co-developed with claude code -- Adam] L79: H5 takes a
# reference that is not a whole 06; L79b: H5 judges rc/verdict on the report path too (a C1 from
# another run is then never the same); L80: the sampler records no heard; L81: no controllers;
# L82: the identity gate records and never verifies; L83: it lets an unnamed B through.
m=$(lmutant l79 "$LIVE08" \
    '    if [[ "$_arms" != 26 ]]; then' \
    '    if false; then')
lreport "L79: PART=h5 accepts a 4-arm OLD_06" "$m" \
        "🔴 PART=h5 OLD_06=<4 arms>"
m=$(lmutant l79b "$LIVE08" \
    '            out[(f[0], f[1])] = (f[2], f[3])' \
    '            out[(f[0], f[1])] = (f[2], f[3], f[4] if len(f) > 4 else "")')
lreport "L79b: H5's reference must be the very same run" "$m" \
        "🔴 H5 against the control C1 as the README runs it (a whole 06)"
m=$(lmutant l80 "$LIVE08" \
    '                  se.get("misdelivered"), se.get("foreign_frames"), heard(d))' \
    '                  se.get("misdelivered"), se.get("foreign_frames"), "-")')
lreport "L80: the sampler records no heard" "$m" \
        "H5 sampler rows"
m=$(lmutant l81 "$LIVE08" \
    '    return ",".join(str(p) for p in sorted(pids)) or "-"' \
    '    return "-"')
lreport "L81: the sampler records no controllers" "$m" \
        "🔴 H5 sampler controllers column"
m=$(lmutant l82 "$LIVE08" \
    '    "$VPY" "$LIVE_DIR/code_identity.py" verify "$1" "$3" "$2"' \
    '    echo "SAME CODE APART FROM B (not checked)"')
lreport "L82: the identity gate never compares" "$m" \
        "🔴 identity gate, another B"
m=$(lmutant l83 "$LIVE08" \
    '    [[ -n "$2" ]] || { echo "REFUSED C_IDENTITY is set but B_SHA is not' \
    '    true || { echo "REFUSED C_IDENTITY is set but B_SHA is not')
lreport "L83: the identity gate takes no B_SHA" "$m" \
        "🔴 identity gate, no B_SHA"
# L84/L85: code_identity.py's record, as 08's gate runs it on a real repository: no uncommitted
# files recorded; no parents recorded (a merge reads as no merge).
m=$(lmutant l84 "$REPO/$LIVE_DIR_REL/code_identity.py" \
    '        ident["uncommitted"] = uncommitted(repo)' \
    '        ident["uncommitted"] = []')
lreport "L84: the identity records no uncommitted file" "$m" \
        "🔴 identity gate, a new uncommitted file"
m=$(lmutant l85 "$REPO/$LIVE_DIR_REL/code_identity.py" \
    '        ident["parents"] = git(repo, "rev-list", "--parents", "-n", "1", "HEAD").split()[1:]' \
    '        ident["parents"] = []')
lreport "L85: the identity records no parents" "$m" \
        "  identity gate, the good case"
# [Co-developed with claude code -- Adam] The sampler's ctrl_logs
# column, which places the controller's pipeline push among the samples. L86: no sizes; L87: rounds
# from before the sampler started are listed; L88: the runs directory is not handed to it.
m=$(lmutant l86 "$LIVE08" \
    '                out.append("%s/%s:%d" % (r.name, n, os.stat(os.path.join(r.path, n)).st_size))' \
    '                out.append("%s/%s:0" % (r.name, n))')
lreport "L86: the sampler records no controller log sizes" "$m" \
        "🔴 H5 sampler ctrl_logs column"
m=$(lmutant l87 "$LIVE08" \
    '        rounds = sorted((e for e in os.scandir(runs) if e.is_dir() and e.stat().st_mtime >= began - 2),' \
    '        rounds = sorted((e for e in os.scandir(runs) if e.is_dir()),')
lreport "L87: the sampler lists rounds from before it started" "$m" \
        "🔴 H5 sampler ctrl_logs column"
m=$(lmutant l88 "$LIVE08" \
    '"${SAMPLER_INTERVAL_S:-1.0}" "${SAMPLER_RUNS_DIR:-$LIVE_DIR/../runs}" \' \
    '"${SAMPLER_INTERVAL_S:-1.0}" \')
lreport "L88: the sampler is not told where the rounds are" "$m" \
        "🔴 H5 sampler ctrl_logs column"
m=$(lmutant l47 "$LIVE08" \
    '    if d <= b:
        return f"OK detection {d:.3f} s, within the strict {b:g} s"' \
    '    if d <= b + 1.0:
        return f"OK detection {d:.3f} s, within the strict {b:g} s"')
lreport "L47: the strict bound has a second of slack" "$m" "cut_cycle gave"
m=$(lmutant l48 "$LIVE08" \
    '    local psi="one run samples one psi (watchdog_phase_s in 30_cycles.tsv): the worst psi is not guaranteed to have been sampled"' \
    '    local psi="see 30_cycles.tsv"')
lreport "L48: the one-psi caveat is not printed" "$m" "H1's last line with an OVER cycle was"

# [Co-developed with claude code -- Adam] H5's report sampler (live H5 on cafd518a never sampled:
# a compile error nobody saw) and the two live-path programs the embedded-program sweep found no
# self-test running (report_dirs, graph_until's elapsed).
m=$(lmutant l49 "$LIVE08" \
    '        values = (wall, d.get("status"), d.get("session"), d.get("pid"),' \
    '        values = (wall, f"{d.get(\"status\")}", d.get("session"), d.get("pid"),')
lreport "L49: SAMPLER_PY does not compile again (the live H5 defect)" "$m" "H5 sampler rows"
m=$(lmutant l50 "$LIVE08" \
    '        if [[ "$(head -1 "$out" 2>/dev/null)" == "$SAMPLER_HEADER" ]] && kill -0 "$SAMPLER_PID" 2>/dev/null; then' \
    '        if true; then')
lreport "L50: sampler_start believes a sampler it never saw" "$m" "  a sampler that cannot start"
m=$(lmutant l51 "$LIVE08" \
    '        time.sleep(interval)
    row(fh)' \
    '        time.sleep(interval)')
lreport "L51: the stop path takes no last read" "$m" "  the stop path's last read"
m=$(lmutant l52 "$LIVE08" \
    '> /dev/null 2> "$SAMPLER_ERR" &' \
    '> /dev/null 2>&1 &')
lreport "L52: the sampler's stderr goes to /dev/null again" "$m" "  a sampler that cannot start"
m=$(lmutant l53 "$LIVE08" \
    'ab, ba = got.get((a, ap, b, bp)), got.get((b, bp, a, ap))' \
    'ab, ba = got.get((b, bp, a, ap)), got.get((a, ap, b, bp))')
lreport "L53: report_dirs swaps the two directions" "$m" "report_dirs gave"
m=$(lmutant l54 "$LIVE08" \
    'BEGIN{printf "%.2f\n", b-a}' \
    'BEGIN{printf "%.2f\n", a-b}')
lreport "L54: graph_until's elapsed counts backwards" "$m" "graph_until after a cut gave"

# [Co-developed with claude code -- Adam] (on f4f43a32) a
# sampler that dies after a good start or complains ends the run FAIL; the verdicts need reads
# throughout; consts runs in the self-test.
m=$(lmutant l55 "$LIVE08" \
    '    [[ -s "${SAMPLER_ERR:-}" ]] && fail "H5: the report sampler wrote to its stderr:' \
    '    [[ -s "${SAMPLER_ERR:-}" ]] && bad "H5: the report sampler wrote to its stderr:')
lreport "L55: a sampler's stderr only printed again (bad, not fail)" "$m" \
        "  H5 sampler with a warning on its stderr"
m=$(lmutant l56 "$LIVE08" \
    '    if ! sampler_alive; then' \
    '    if false; then')
lreport "L56: a sampler that died after a good start goes unnoticed" "$m" \
        "H5 sampler killed after a good start"
m=$(lmutant l57 "$LIVE08" \
    '    gaps = sample_gaps(ss, float(t0), float(t1))' \
    '    gaps = []')
lreport "L57: 01's window counts as clean with no sample in it" "$m" \
        "H5 01 with no sample in its window"
m=$(lmutant l58 "$LIVE08" \
    '    gaps = sample_gaps(ss, windows[0][1], float(end)) if windows else []' \
    '    gaps = []')
lreport "L58: a stretch of 06 without reads counts as no session" "$m" \
        "H5 a sampler that stopped reading for 500 s mid-06"
m=$(lmutant l59 "$LIVE08" \
    '        && tr '"'"'\0'"'"' '"'"' '"'"' < "/proc/$SAMPLER_PID/cmdline" 2>/dev/null | /usr/bin/grep -qF "$SAMPLER_STOP"
}' \
    '        && true
}')
lreport "L59: sampler_alive takes any live pid for the sampler" "$m" \
        "  sampler_alive with a reused pid"
m=$(lmutant l60 "$LIVE08" \
    '        '"'"'from proxy_agent import topology_manager as t; print(t.LLDP_BEACON_INTERVAL_S, t.LINK_BEACON_TIMEOUT_S, t.LINK_WATCHDOG_INTERVAL_S)'"'"'' \
    '        '"'"'from proxy_agent import topology_manager as t; print(t.LINK_BEACON_TIMEOUT_S, t.LLDP_BEACON_INTERVAL_S, t.LINK_WATCHDOG_INTERVAL_S)'"'"'')
lreport "L60: consts reads the constants in the wrong order" "$m" "consts gave"

# --- a control that must stay green ----------------------------------------------------------------
m=$(mutant c1 "$HBMOD" \
    '#: The daemon'"'"'s report is a few KiB; anything past this is not one.' \
    '# MUTANT: a comment, and nothing else.
#: The daemon'"'"'s report is a few KiB; anything past this is not one.')
out=$(run_against "$m"); rc=$?
if [[ "$rc" -eq 0 ]]; then echo "  green    C1 (control): a comment-only edit in link_heartbeat.py"
else SURVIVORS=$((SURVIVORS+1)); echo "  🔴 RED   C1 (control): a comment-only edit went red -- these suites detect change, not behaviour"; fi
rm -rf "$m"

# --- every new proxy test, seen red ------------------------------------------------------------------
echo
never=$(sort -u "$RED_LOG" | comm -23 "$NEW_IDS" -)
total=$(wc -l < "$NEW_IDS")
if [[ -n "$never" ]]; then
    SURVIVORS=$((SURVIVORS+1))
    echo "🔴 NEVER SEEN RED: $(/usr/bin/grep -c . <<<"$never") of $total new proxy test(s):"
    sed 's/^/     /' <<<"$never"
else
    echo "every new proxy test seen red: $total of $total"
fi

echo
for f in "${SOURCES[@]}"; do
    [[ "$(sha256sum "$f" | cut -d' ' -f1)" == "${BASE_SHA[$f]}" ]] \
        || { echo "🔴 baseline CHANGED -- ${f#"$REPO/"} was written during the gate"; exit 3; }
done
echo "baseline byte-identical: yes (${#SOURCES[@]} sources, the root helper among them)"
if [[ "$SURVIVORS" -eq 0 ]]; then
    echo "mutation gate: $MUTATIONS mutations, 0 survived"; exit 0
else
    echo "mutation gate: $MUTATIONS mutations, $SURVIVORS survived"; exit 1
fi
