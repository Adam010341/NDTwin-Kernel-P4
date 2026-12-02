#!/usr/bin/env bash
#
# The three helpers live-p1/03 uses to check that the twin's liveness follows the exercise's own
# pipeline pushes, driven OFFLINE.
#
# [Co-developed with claude code -- Adam]
#
# WHAT THIS IS FOR. `live-p1/03` used to assert `3 switches, 3 up` after `ndt up p4 --app` over
# an external package, and on 2026-09-18 that assertion passed and then failed on two runs of
# the same code. Neither reading was about the fabric: under `mode: external` NDTwin loads no
# pipeline, the liveness probe is a GetForwardingPipelineConfig, a bmv2 with no program answers
# FAILED_PRECONDITION, and the twin's own policy calls such a switch Down. The only writer of
# isUp there is the proxy's `inform_switch_entered` background retry (30 x 10 s, and it does not
# consult read_only), which the kernel's 1 Hz pingWorker undoes a second later -- so `3 up` was
# one read landing in a <= 1 s window, and the same script's `ndt status` a second later read
# `0 up, 3 enabled`. It was replaced with the property that IS stable: the switches the
# twin calls up are exactly the switches the exercise's controller loaded a program onto.
#
# 🔴 WHAT MUST NOT HAPPEN IS HALF THE SUBJECT:
#   * the expectation is PARSED OUT OF THE CONTROLLER'S OWN LOG, never written down. A constant
#     would keep passing the day the exercise programs different switches, and would be 03
#     agreeing with itself;
#   * an EMPTY expectation is refused. If the log named no switch, "the twin agrees with the
#     controller" is an equality between two empty sets -- true of a dead fabric, a broken
#     parser and a controller that never started, alike. That is the greenest possible way to
#     check nothing, and it is the control this whole check rests on;
#   * the match is EXACT, not "at least". s3 never gets a program in this exercise, so a twin
#     calling it up is reporting liveness it has no evidence for -- which is the defect being
#     replaced, in a new costume.
#
# `_common.sh` is sourced in a subshell (it defines names and sets variables; nothing runs until
# `start_step`), `curl` is a stub answering a fixture graph, and nothing here reaches root, a
# port, Mininet or the real lab.
#
# Run:  bash tests/shell/test_live_p1_common.sh
# Env:  COMMON_UNDER_TEST=<path>  (tests/shell/mutate_live_p1_common.sh points it at a copy)
# Exit: 0 every check passed, 1 some check failed
set -uo pipefail
export NO_COLOR=1
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REAL_REPO="$(cd "$HERE/../.." && pwd)"
LIVE="$REAL_REPO/doc/audit/2026-09-04_p4-tutorial-exercise-prep/live-p1"
COMMON="${COMMON_UNDER_TEST:-$LIVE/_common.sh}"
[[ -r "$COMMON" ]] || { echo "  FAILED   no _common.sh at $COMMON"; echo "Ran 1 checks, 1 failed"; exit 1; }

PASS=0; FAIL=0

# [Co-developed with claude code -- Adam] Premise: the helpers below call the proxy's interpreter by
# path. Without it dozens of checks fail under names that have nothing to do with Python, so one
# check names the cause, and its sentence is printed again just before the summary line.
PROXY_PY="$REAL_REPO/p4_proxy/venv/bin/python"
PROXY_PY_NOTE=""
if [[ -f "$PROXY_PY" && -x "$PROXY_PY" ]]; then
    PASS=$((PASS+1)); printf '  ok       premise: the proxy interpreter %s exists\n' "$PROXY_PY"
else
    FAIL=$((FAIL+1))
    PROXY_PY_NOTE="  FAILED   premise: the proxy interpreter $PROXY_PY is missing (create p4_proxy/venv: see section 2 of doc/2026-11-05_user-guide.md); failures that call it follow from this"
    printf '%s\n' "$PROXY_PY_NOTE"
fi
check() {   # <name> <expected> <actual>
    if [[ "$2" == "$3" ]]; then PASS=$((PASS+1)); printf '  ok       %s\n' "$1"
    else FAIL=$((FAIL+1)); printf '  FAILED   %s\n             expected: [%s]\n             actual:   [%s]\n' "$1" "$2" "$3"; fi
}
has()   { /usr/bin/grep -qF -- "$2" <<<"$3" && { PASS=$((PASS+1)); printf '  ok       %s\n' "$1"; } \
          || { FAIL=$((FAIL+1)); printf '  FAILED   %s\n             no match for: [%s]\n' "$1" "$2"; }; }
hasnt() { /usr/bin/grep -qF -- "$2" <<<"$3" && { FAIL=$((FAIL+1)); printf '  FAILED   %s\n             unexpected: [%s]\n' "$1" "$2"; } \
          || { PASS=$((PASS+1)); printf '  ok       %s\n' "$1"; }; }
section() { printf '\n%s\n' "$1"; }

FIX="$(mktemp -d "${TMPDIR:-/tmp}/live-p1-common-XXXXXX")"
# [Co-developed with claude code -- Adam] A signal ENDS the run (2026-09-28). The handler used to
# clean up and return, so on INT or TERM the suite went on running with its nolab sudo, mnexec and iperf (FIX/nolab) deleted,
# and its next sudo went to whatever sudo came next on PATH -- on a machine with a NOPASSWD grant,
# to root. The EXIT trap does the cleaning on the way out; INT and TERM only exit, with the
# shell's usual 128+signal status.
trap 'rm -rf "$FIX"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# --- 🔴 NO LAB, EVEN WHILE ONE IS UP (2026-09-27) -------------------------------------------------
# [Co-developed with claude code -- Adam] On 09-26 at 17:55Z a worker ran this suite while the
# somebody's live 06 had a fabric up: section 5e's cells gave link_usage_round a package whose hosts
# are h1..h3, host_pid found the live fabric's h1/h2, and -- sudo and iperf being real in drive() --
# a 2 Mbit/s iperf ran between them and landed in that arm's G1 counters (+375 kB). "Offline" had
# meant "offline as long as nobody else has a fabric up". So this suite now ALWAYS runs as if a
# fabric were up, and can never reach one:
#   * a `ps` on PATH that lists four Mininet host shells h1..h4 BEFORE the real process table
#     (pids above pid_max -- no process can have them, a signal aimed at one reaches nobody; first,
#     because host_pid takes the first match and a live fabric's hosts must never be it -- F1);
#     host_pid reads nothing else, so any path that would drive a live fabric's hosts is taken
#     here on every run, not only on the night somebody's lab is up;
#   * `sudo`, `mnexec`, `iperf` and `iperf3` on PATH that record the call and refuse it.
# A stub in a cell (a shell function) still answers first; what reaches these files is a call
# no stub caught, and section 14 fails the suite for each one. No process's argv carries the
# host-shell marker: the lines are printed by bash builtins inside the ps file.
NOLAB="$FIX/nolab"; mkdir -p "$NOLAB/bin"; : > "$NOLAB/calls"
for c in sudo mnexec iperf iperf3; do
    cat > "$NOLAB/bin/$c" <<SHIM
#!/bin/bash
printf '%s %s\\n' "$c" "\$*" >> "$NOLAB/calls"
echo "$c: refused -- this suite never reaches a lab" >&2
exit 1
SHIM
done
cat > "$NOLAB/bin/ps" <<'PSEOF'
#!/bin/bash
# [Co-developed with claude code -- Adam] 🔴 THE FAKE ROWS COME FIRST (09-27): host_pid takes the
# FIRST row whose argv ends mininet:hN, so with the real table first a real fabric's h2 won over the
# fake one -- the control below went red and the guard handed a live host's pid to its sudo. A
# header-less listing (every column named `x=`, which is what host_pid asks for) gets the fake rows
# and then the real table; one with a header keeps it on top.
spec=""; prev=""
for a in "$@"; do
    [[ "$prev" == -o || "$prev" == -eo || "$prev" == -axo || "$prev" == -Ao ]] && spec="$spec,$a"
    [[ "$a" == -o?* ]] && spec="$spec,${a#-o}"
    prev="$a"
done
[[ "$spec" == *args* || "$spec" == *cmd* || "$spec" == *command* ]] || exec /usr/bin/ps "$@"
IFS=, read -r -a cols <<<"${spec#,}"
fake() {
    local h c line
    for h in 1 2 3 4; do
        line=""
        for c in "${cols[@]}"; do
            case "${c%%=*}" in
                pid|ppid|pgid|sid) line+="$((4194390 + h)) " ;;
                comm) line+="bash " ;;
                args|cmd|command) line+="bash --norc -is mininet:h$h " ;;
                *) line+="- " ;;
            esac
        done
        printf '%s\n' "${line% }"
    done
}
headerless=1
for c in "${cols[@]}"; do [[ "$c" == *=* ]] || headerless=0; done
if (( headerless )); then
    fake
    exec /usr/bin/ps "$@"
fi
real="$(/usr/bin/ps "$@")"; rc=$?
printf '%s\n' "$real" | head -1
fake
printf '%s\n' "$real" | tail -n +2
exit $rc
PSEOF
chmod +x "$NOLAB/bin"/*
export PATH="$NOLAB/bin:$PATH"

# mkgraph <file> <up-dpid,...> -- a /ndt/get_graph_data body for three switches and three hosts.
# Every switch is is_enabled, which is what an external fabric really looks like after the
# proxy's inform_switch_entered retry has landed; only is_up varies.
mkgraph() {
    python3 - "$1" "${2:-}" <<'PY'
import json, sys
up = {int(x) for x in sys.argv[2].split(",") if x}
nodes = [{"device_name": "s%d" % d, "dpid": d, "vertex_type": 0,
          "is_up": d in up, "is_enabled": True} for d in (1, 2, 3)]
nodes += [{"device_name": "h%d" % h, "dpid": 0, "vertex_type": 1} for h in (1, 2, 3)]
json.dump({"nodes": nodes, "edges": []}, open(sys.argv[1], "w"))
PY
}
G_NONE="$FIX/g_none.json"; mkgraph "$G_NONE" ""
G_12="$FIX/g_12.json";     mkgraph "$G_12" "1,2"
G_123="$FIX/g_123.json";   mkgraph "$G_123" "1,2,3"
G_3="$FIX/g_3.json";       mkgraph "$G_3" "3"
printf 'not a graph at all\n' > "$FIX/g_junk.json"
# 🔴 A graph the kernel DID answer, that contains no switch at all. Distinct from junk on the
# wire and distinct from "nothing is up": on an external fabric nothing being up is the ordinary
# state, so a kernel that has lost the switches entirely must not read the same as one that is
# simply reporting them all down.
python3 -c '
import json, sys
json.dump({"nodes": [{"device_name": "h1", "dpid": 0, "vertex_type": 1}], "edges": []},
          open(sys.argv[1], "w"))' "$FIX/g_noswitch.json"

# Controller logs, verbatim in shape from live-p1/runs/2026-09-18T132821Z_03_app_p4runtime/
# 37_skeleton_controller.log.
cat > "$FIX/log_s1s2.txt" <<'LOG'
[adapter] s1: 127.0.0.1:50051 device_id=0  ->  localhost:30051 device_id=1
Installed P4 Program using SetForwardingPipelineConfig on s1
Installed P4 Program using SetForwardingPipelineConfig on s2
Installed ingress tunnel rule on s1
TODO Install transit tunnel rule
LOG
cat > "$FIX/log_none.txt" <<'LOG'
[adapter] running          /home/user/tutorials/exercises/p4runtime/mycontroller.py
Traceback (most recent call last):
  grpc._channel._InactiveRpcError: failed to connect
LOG
cat > "$FIX/log_s10.txt" <<'LOG'
Installed P4 Program using SetForwardingPipelineConfig on s10
Installed P4 Program using SetForwardingPipelineConfig on s2
LOG

# --- the seam -------------------------------------------------------------------------------
# 🔴 THE GRAPH IS A SEQUENCE, not a constant: one file per curl, the last repeating. That is the
# only way to tell "waited until it became right" from "read once and got lucky", which is the
# distinction this whole suite is about. The counter is a file because every curl in these
# helpers runs inside a command substitution.
STUBS='
KERNEL_URL="http://localhost:8000"
PY="'"$REAL_REPO"'/p4_proxy/venv/bin/python"
curl() {
    printf "%s\n" "$*" >> "'"$FIX"'/curl.log"
    local i seq
    i="$(cat "'"$FIX"'/g.n" 2>/dev/null)"; i="${i:-0}"
    echo "$(( i + 1 ))" > "'"$FIX"'/g.n"
    read -r -a seq <<< "${GRAPH_SEQ:-}"
    [[ ${#seq[@]} -eq 0 ]] && return 1
    cat "${seq[i]:-${seq[$(( ${#seq[@]} - 1 ))]}}"
}
sleep() { printf "sleep %s\n" "$*" >> "'"$FIX"'/sleep.log"; }
sudo()   { printf "sudo %s\n" "$*" >> "'"$FIX"'/stub_lab.log"; return 1; }
mnexec() { printf "mnexec %s\n" "$*" >> "'"$FIX"'/stub_lab.log"; return 1; }
iperf()  { printf "iperf %s\n" "$*" >> "'"$FIX"'/stub_lab.log"; return 1; }
iperf3() { printf "iperf3 %s\n" "$*" >> "'"$FIX"'/stub_lab.log"; return 1; }
'
drive() {   # drive <shell code> -> its output plus a trailing RC=<n>
    : > "$FIX/curl.log"; : > "$FIX/sleep.log"; rm -f "$FIX/g.n"
    bash -c "source '$COMMON' >/dev/null 2>&1
$STUBS
$1
echo \"RC=\$?\"" 2>&1
}
rc_of() { sed -n 's/^RC=//p' <<<"$1" | tail -1; }
one()   { drive "$1" | /usr/bin/grep -v '^RC=' | head -1; }
reads() {
    local n; n="$(/usr/bin/grep -c 'get_graph_data' "$FIX/curl.log" 2>/dev/null)"
    [[ "$n" =~ ^[0-9]+$ ]] || n=0
    printf '%s' "$n"
}

# =============================================================================================
section "1. controller_program_set -- the expectation comes out of the controller's own log"
# =============================================================================================
check "  the two switches this exercise programs"        "1,2" "$(one "controller_program_set '$FIX/log_s1s2.txt'")"
check "🔴 a controller that programmed nothing gives an EMPTY set" "" "$(one "controller_program_set '$FIX/log_none.txt'")"
check "🔴 s10 is dpid 10, not dpid 1"                    "2,10" "$(one "controller_program_set '$FIX/log_s10.txt'")"
check "  a log that is not there is empty, not an error" "" "$(one "controller_program_set '$FIX/no-such.log'")"

# =============================================================================================
section "2. kernel_up_set -- which switches the twin says are up, right now"
# =============================================================================================
check "  two of three up"                                "1,2" "$(one "GRAPH_SEQ='$G_12'; kernel_up_set")"
check "  all three up"                                   "1,2,3" "$(one "GRAPH_SEQ='$G_123'; kernel_up_set")"
check "🔴 none up is an EMPTY answer, not a missing one"  "" "$(one "GRAPH_SEQ='$G_NONE'; kernel_up_set")"
OUT="$(drive "GRAPH_SEQ='$G_NONE'; kernel_up_set")"
check "  and it is rc 0 -- 'nothing is up' is a reading" "0" "$(rc_of "$OUT")"
OUT="$(drive "GRAPH_SEQ='$FIX/g_junk.json'; kernel_up_set")"
check "🔴 an unreadable graph is rc 1, NOT an empty set"  "1" "$(rc_of "$OUT")"
OUT="$(drive "kernel_up_set")"
check "  and so is an endpoint that does not answer"     "1" "$(rc_of "$OUT")"
OUT="$(drive "GRAPH_SEQ='$FIX/g_noswitch.json'; kernel_up_set")"
check "🔴 a graph with no switches in it is rc 1 too"    "1" "$(rc_of "$OUT")"

# =============================================================================================
section "3. await_kernel_up_set -- it waits, and it matches EXACTLY"
# =============================================================================================
# (a) it waits rather than sampling: nothing, nothing, then the two the controller programmed.
OUT="$(drive "GRAPH_SEQ='$G_NONE $G_NONE $G_12'; await_kernel_up_set '1,2' 20 '$FIX/out.txt'")"
check "🔴 it waits until the up set becomes the expected one" "0" "$(rc_of "$OUT")"
# Three polls plus one more: the raw capture re-reads the graph to write the per-switch rows.
check "  which took three polls, not one"                "4" "$(reads)"
has   "  and it says how long it took"                   "reached after:                      2s" "$(cat "$FIX/out.txt")"
has   "  the file names the expectation and its source"  "expected (from the controller log): 1,2" "$(cat "$FIX/out.txt")"
has   "  and the per-switch rows behind the verdict"     "dpid is_up is_enabled" "$(cat "$FIX/out.txt")"

# (b) 🔴 EXACT, not "at least". The switch the controller never touched has to be down.
OUT="$(drive "GRAPH_SEQ='$G_123'; await_kernel_up_set '1,2' 3 '$FIX/out.txt'")"
check "🔴 a THIRD switch reported up is not a match"     "1" "$(rc_of "$OUT")"
has   "  and the failure says what it saw"               "never became '1,2'" "$OUT"
has   "  with the last reading in it"                    "(last: 1,2,3)" "$OUT"
has   "  the file keeps both sides"                      "kernel up set (last read):          1,2,3" "$(cat "$FIX/out.txt")"

# (c) the timeout path, when nothing ever comes up
OUT="$(drive "GRAPH_SEQ='$G_NONE'; await_kernel_up_set '1,2' 3 '$FIX/out.txt'")"
check "🔴 a set that never arrives is a failure"         "1" "$(rc_of "$OUT")"
has   "  naming what it gave up after"                   "gave up after:                      3s" "$(cat "$FIX/out.txt")"
check "  after polling for the whole timeout (+1 for the capture)" "4" "$(reads)"

# (d) the wrong switches entirely
OUT="$(drive "GRAPH_SEQ='$G_3'; await_kernel_up_set '1,2' 2 '$FIX/out.txt'")"
check "  s3 up while 1,2 were expected is not a match"   "1" "$(rc_of "$OUT")"

# (e) 🔴 THE CONTROL, and the reason this section is worth anything: an empty expectation is
# refused OUTRIGHT and immediately. Two empty sets comparing equal is what a dead fabric, a
# broken parser and a controller that never started all look like.
OUT="$(drive "GRAPH_SEQ='$G_NONE'; await_kernel_up_set '' 20 '$FIX/out.txt'")"
check "🔴 an EMPTY expected set is refused, not satisfied" "1" "$(rc_of "$OUT")"
has   "  saying why an empty-to-empty match proves nothing" "the expected set is EMPTY" "$OUT"
check "🔴 and it refuses WITHOUT reading the graph at all" "0" "$(reads)"
has   "  the file records the refusal too"               "REFUSED: empty expected set" "$(cat "$FIX/out.txt")"

# (f) the happy path of the exercise as it really is: the log says 1,2 and the twin gets there.
OUT="$(drive "GRAPH_SEQ='$G_NONE $G_12'
await_kernel_up_set \"\$(controller_program_set '$FIX/log_s1s2.txt')\" 20 '$FIX/out.txt'")"
check "🔴 end to end: log -> expectation -> twin agrees" "0" "$(rc_of "$OUT")"
has   "  and the expectation really came from the log"   "expected (from the controller log): 1,2" "$(cat "$FIX/out.txt")"
# ... and the same wiring over a log that programmed nothing must NOT pass.
OUT="$(drive "GRAPH_SEQ='$G_NONE'
await_kernel_up_set \"\$(controller_program_set '$FIX/log_none.txt')\" 20 '$FIX/out.txt'")"
check "🔴 a controller that programmed nothing fails the step" "1" "$(rc_of "$OUT")"

# =============================================================================================
section "4. model_switch_dpids / assert_probe_ok_follows_set -- the proxy's side, same set"
# =============================================================================================
# 🔴 THE UNIVERSE IS PART OF THE CLAIM. The first draft of 03 wrote `for d in (1, 2, 3)`, so the
# SET was computed from the controller's log and the thing it was subtracted from was typed --
# and "s3 is computed, not typed" was only half true. A four-switch package would have had its
# fourth switch silently unchecked, which is the quietest green there is.

mkpkg() {   # mkpkg <dir> <n-switches> [host prefix: h (10.0.N.N) | zz (10.9.9.N)]
    mkdir -p "$1/ndtwin"
    python3 - "$1/ndtwin/topology.json" "$2" "${3:-h}" <<'PYP'
import json, sys
ns, hp = int(sys.argv[2]), sys.argv[3]
nodes = [{"device_name": "s%d" % d, "dpid": d, "vertex_type": 0} for d in range(1, ns + 1)]
nodes += [{"device_name": "%s%d" % (hp, h), "dpid": 0, "vertex_type": 1,
           "ip": ["10.0.%d.%d" % (h, h) if hp == "h" else "10.9.9.%d" % h]}
          for h in (1, 2, 3)]
json.dump({"nodes": nodes, "edges": [], "links": []}, open(sys.argv[1], "w"))
PYP
}
PKG3="$FIX/pkg3"; mkpkg "$PKG3" 3
# [Co-developed with claude code -- Adam] 🔴 PKGZ IS FOR EVERY CELL THAT REACHES host_pid: its hosts
# are zz1..zz3, names no fabric has (the no-ns cell's rule, 5e). PKG3's h1..h3 are the names a
# live fabric uses -- the 09-26 17:55Z iperf went through them.
PKGZ="$FIX/pkgz"; mkpkg "$PKGZ" 3 zz
PKG4="$FIX/pkg4"; mkpkg "$PKG4" 4
PKG_BAD="$FIX/pkg-bad"; mkdir -p "$PKG_BAD/ndtwin"; printf 'not json\n' > "$PKG_BAD/ndtwin/topology.json"

# mkss <file> <dpid>:<True|False|null>... -- a switch_state whose subject is probe_ok.
mkss() {
    local f="$1"; shift
    python3 - "$f" "$@" <<'PYS'
import json, sys
d = {"status": "success", "switches": {}}
for spec in sys.argv[2:]:
    dpid, word = spec.split(":")
    d["switches"][dpid] = {"probe_ok": {"True": True, "False": False, "null": None}[word]}
json.dump(d, open(sys.argv[1], "w"))
PYS
}
SS_OK="$FIX/ss_ok.json";     mkss "$SS_OK"   1:True 2:True 3:False
SS_MISS="$FIX/ss_miss.json"; mkss "$SS_MISS" 1:True 2:False 3:False
SS_EXTRA="$FIX/ss_extra.json"; mkss "$SS_EXTRA" 1:True 2:True 3:True
SS_OK4="$FIX/ss_ok4.json";   mkss "$SS_OK4"  1:True 2:True 3:False 4:True

check "  the model's dpids, ascending"                   "1,2,3" "$(one "model_switch_dpids '$PKG3' | paste -sd, -")"
check "🔴 a four-switch package declares four"           "1,2,3,4" "$(one "model_switch_dpids '$PKG4' | paste -sd, -")"
check "🔴 an unreadable model gives NOTHING, not a guess" "" "$(one "model_switch_dpids '$PKG_BAD'")"

OUT="$(drive "assert_probe_ok_follows_set '$SS_OK' '$PKG3' '1,2' 'after skel'")"
check "  the exercise's own shape passes"                "0" "$(rc_of "$OUT")"
has   "  and says which switch got a program"            "switch 1 probe_ok True   (the controller loaded a program onto it)" "$OUT"
has   "  and which never did"                            "switch 3 probe_ok False   (no controller ever loaded a program onto it)" "$OUT"
OUT="$(drive "assert_probe_ok_follows_set '$SS_MISS' '$PKG3' '1,2' 'after skel'")"
check "🔴 a programmed switch that is not answering is red" "1" "$(rc_of "$OUT")"
has   "  naming it and what was wanted"                  "switch 2 got a program from the controller and its probe_ok is 'False', want True" "$OUT"
OUT="$(drive "assert_probe_ok_follows_set '$SS_EXTRA' '$PKG3' '1,2' 'after skel'")"
check "🔴 a switch answering that nobody programmed is red" "1" "$(rc_of "$OUT")"
has   "  naming it too"                                  "switch 3 never got a program and its probe_ok is 'True', want False" "$OUT"

# 🔴 THE CELL THAT SAYS THE UNIVERSE IS NOT THE LITERAL 1,2,3: the same expected set over a
# FOUR-switch package, where s4 is answering and nobody programmed it. A hardcoded universe
# would never look at s4 and this would pass.
OUT="$(drive "assert_probe_ok_follows_set '$SS_OK4' '$PKG4' '1,2' 'after skel'")"
check "🔴 the fourth switch of a four-switch package IS checked" "1" "$(rc_of "$OUT")"
has   "  and it is the one named"                        "switch 4 never got a program" "$OUT"

# The same two controls await_kernel_up_set has.
OUT="$(drive "assert_probe_ok_follows_set '$SS_OK' '$PKG3' '' 'after skel'")"
check "🔴 an EMPTY expected set is refused here too"     "1" "$(rc_of "$OUT")"
has   "  for the same reason"                            "the expected set is EMPTY" "$OUT"
# 🔴 rc 1 ALONE DOES NOT SAY IT REFUSED. With the refusal gone the loop still runs, every switch
# falls into the "nobody programmed this" half, and the two that ARE answering fail it -- rc 1
# for a completely different reason, over a fabric it should never have looked at. The refusal
# is immediate, so the evidence is that no switch was read at all.
hasnt "🔴 and it refuses without reading a single probe" "probe_ok" "$OUT"
OUT="$(drive "assert_probe_ok_follows_set '$SS_OK' '$PKG_BAD' '1,2' 'after skel'")"
check "🔴 an unreadable model is refused, not assumed"   "1" "$(rc_of "$OUT")"
has   "  saying there is no universe to check against"   "no universe to check the probes against" "$OUT"

# =============================================================================================
section "5. the generic cell: link usage follows the iperf path"
# =============================================================================================
# 🔴 THE ONE CHECK IN THIS SUITE THAT IS ABOUT NDTwin RATHER THAN ABOUT AN EXERCISE. Every other
# acceptance here is a claim about one program: source_routing's ttl, the twin's liveness under
# p4runtime's controller. This one says that while a flow crosses the fabric the twin's
# `link_bandwidth_usage_bps` is non-zero exactly on the interfaces that carried it -- whatever
# program the switches are running -- and it is the assertable half of the rule "record the link
# bytes BEFORE you ask what the flow was".
#
# 🔴 THE ON-PATH SET IS MEASURED, NOT WRITTEN DOWN. It is the tx_bytes delta on each `sN-ethP`
# across the same window. A path this file typed out would be this file agreeing with itself,
# and would be wrong the first time an exercise's own control plane routed a flow the other way
# round the pod.

# mkgraph_usage <file> <"<src_dpid>:<port>:<dst_dpid>:<bps>" ...> -- a /ndt/get_graph_data body.
# dst_dpid 0 is the host placeholder, which is how a host-facing edge is spelled.
mkgraph_usage() {
    local f="$1"; shift
    python3 - "$f" "$@" <<'PYU'
import json, sys
nodes = [{"device_name": "s%d" % d, "dpid": d, "vertex_type": 0, "is_up": True}
         for d in (1, 2, 3)]
nodes += [{"device_name": "h%d" % h, "dpid": 0, "vertex_type": 1} for h in (1, 2)]
edges = []
for spec in sys.argv[2:]:
    src, port, dst, bps = spec.split(":")
    edges.append({"src_dpid": int(src), "src_interface": int(port), "dst_dpid": int(dst),
                  "dst_interface": 1, "link_bandwidth_usage_bps": float(bps)})
json.dump({"nodes": nodes, "edges": edges}, open(sys.argv[1], "w"))
PYU
}

# --- 5a. onpath_ifaces: the measurement -------------------------------------------------------
cat > "$FIX/nd.before" <<'ND'
s1-eth1 1000
s1-eth2 1000
s1-eth3 1000
s2-eth1 1000
ND
cat > "$FIX/nd.after" <<'ND'
s1-eth1 2000000
s1-eth2 1000
s1-eth3 11001
s2-eth1 11000
ND
# 🔴 THE CLASS TRAVELS WITH THE NAME: s1-eth1 moved 1,999,000 B and is the PRIMARY; s1-eth3's 10,001
# B is over the 10 kB threshold but far under 5% of the primary, so it is MINOR -- real bytes the
# sampler cannot be expected to have caught.
OUT="$(drive "onpath_ifaces '$FIX/nd.before' '$FIX/nd.after' | paste -sd, -")"
check "🔴 only the interfaces that moved bytes are on the path" "s1-eth1 P 1999000,s1-eth3 M 10001" "$(/usr/bin/grep -v '^RC=' <<<"$OUT" | head -1)"
check "  and onpath_primary gives the old one-name shape"  "s1-eth1" \
      "$(drive "onpath_ifaces '$FIX/nd.before' '$FIX/nd.after' > '$FIX/nd.onpath'" >/dev/null; drive "onpath_primary '$FIX/nd.onpath' | paste -sd, -" | /usr/bin/grep -v '^RC=' | head -1)"
# 🔴 THE THRESHOLD IS 10 kB AND NOT "> 0 bytes". LLDP, ARP and the proxy's own probes keep every
# link faintly busy; with a threshold of zero every interface in the fabric is on every path and
# the off-path half of the assertion has nothing left to be about. s2-eth1 grew by EXACTLY 10000
# and is out; s1-eth3 grew by 10001 and is in.
OUT="$(drive "onpath_ifaces '$FIX/nd.before' '$FIX/nd.after' 1 | paste -sd, -")"
check "  a threshold of 1 byte puts the noise on the path too" "s1-eth1 P 1999000,s1-eth3 M 10001,s2-eth1 M 10000" "$(/usr/bin/grep -v '^RC=' <<<"$OUT" | head -1)"

printf 's1-eth1 1000\n' > "$FIX/nd.short"
OUT="$(drive "onpath_ifaces '$FIX/nd.short' '$FIX/nd.after'")"
has   "🔴 an interface in only ONE reading is named, not silently zero" "is in only one of the two readings -- skipped" "$OUT"
hasnt "  and it is not on the path"                      "s1-eth3" "$(/usr/bin/grep -v 'only one of' <<<"$OUT")"

# --- 5b. twin_usage_integral: the twin's side -------------------------------------------------
G_USAGE="$FIX/g_usage.json"
mkgraph_usage "$G_USAGE" 1:1:0:8000 1:3:2:16000 2:3:1:0 3:1:0:0 0:1:1:99999
OUT="$(drive "GRAPH_SEQ='$G_USAGE'; twin_usage_integral '$FIX/int.txt' 1 4; cat '$FIX/int.txt'")"
check "  the integral is rc 0 when the graph answered"   "0" "$(rc_of "$OUT")"
# 1 s at 4 Hz is four samples, each weighted by the nominal 1/4 s: 8000 bps -> 8000 bit.
has   "  a host-facing edge integrates its rate over the window" "s1-eth1 8000.000 host" "$OUT"
has   "  and an inter-switch edge is marked as one"      "s1-eth3 16000.000 switch" "$OUT"
has   "  an edge the twin reports at zero is still listed" "s2-eth3 0.000 switch" "$OUT"
has   "  with the sample count and the measured span"    "# samples=4" "$OUT"
# 🔴 THE host->switch DIRECTION IS DROPPED, and it has to be: its key would be `s0-eth1`, which
# is no interface at all, and /proc/net/dev has nothing to join it to.
hasnt "🔴 the host->switch direction has no sN-ethP to be" "s0-eth" "$OUT"
OUT="$(drive "twin_usage_integral '$FIX/int2.txt' 1 4")"
check "🔴 a graph that never answered is rc 1, not an empty integral" "1" "$(rc_of "$OUT")"
has   "  saying there is no twin reading for the window" "there is no twin reading for this window" "$OUT"

# --- 5c. assert_link_usage_follows_path -------------------------------------------------------
mkint() {   # mkint <file> <"<key> <bits> <kind>" ...>
    local f="$1"; shift
    : > "$f"
    local row; for row in "$@"; do printf '%s\n' "$row" >> "$f"; done
    printf '# samples=4 span=1s\n' >> "$f"
}
# 🔴 `P` because these fixtures ARE the flow: the class column is onpath_ifaces' output
# format now, and a file without it would exercise a shape nothing produces.
printf 's1-eth1 P 2000000\ns1-eth3 P 2000000\n' > "$FIX/onpath.txt"
mkint "$FIX/i_good.txt" "s1-eth1 8000.000 host" "s1-eth3 16000.000 switch" \
                        "s1-eth2 0.000 switch" "s2-eth1 400.000 host"
OUT="$(drive "assert_link_usage_follows_path '$FIX/onpath.txt' '$FIX/i_good.txt' 'green'")"
check "  usage on the path and nothing off it is green"  "0" "$(rc_of "$OUT")"
has   "  and it says so"                                 "green: link usage follows the iperf path" "$OUT"

mkint "$FIX/i_zero.txt" "s1-eth1 8000.000 host" "s1-eth3 0.000 switch" "s1-eth2 0.000 switch"
OUT="$(drive "assert_link_usage_follows_path '$FIX/onpath.txt' '$FIX/i_zero.txt' 'zero'")"
check "🔴 an interface that carried the flow and reads 0 is red" "1" "$(rc_of "$OUT")"
has   "  naming it"                                      "s1-eth3 carried the flow (2000000 B, primary) and the twin integrated 0.000 bit" "$OUT"

mkint "$FIX/i_missing.txt" "s1-eth1 8000.000 host"
OUT="$(drive "assert_link_usage_follows_path '$FIX/onpath.txt' '$FIX/i_missing.txt' 'gap'")"
check "🔴 an on-path interface with NO twin edge is red"  "1" "$(rc_of "$OUT")"
has   "  and says the link is not modelled"              "the twin has NO edge for it" "$OUT"

# --- 5c-bis. the off-path FLOOR --------------------------------
# 🔴 "EXACTLY 0" OFF THE PATH WOULD GO RED ON A CORRECT FABRIC, AT RANDOM. After the kernel
# banks a sample's frame length BEFORE it asks what the flow was, ARP and LLDP count
# toward link usage; the proxy beacons LLDP along every switch-switch link and the pipeline
# samples 1/256, so ONE beacon drawn in an eight-second window is banked as 256 x its frame
# length -- tens of kilobits on an edge that carried nothing. The bound is therefore a floor:
# ONE SAMPLE'S WORTH (256 x MTU x 8 bit = 256 x 1500 x 8 = 3,072,000 bit) or 2% of the smallest
# PRIMARY on-path integral, WHICHEVER IS LARGER.
# 🔴 THE ABSOLUTE TERM IS ONE SAMPLE, NOT THE OLD 5 kbit: below one sample there is nothing the
# sampler could have reported, so a bound under it bounds noise that cannot exist -- and
# max(5000, 3072000) is always the latter, which is why that constant was removed rather than
# left inside the max() reading like a rule. For a realistic 8-second flow the absolute term
# DOMINATES; the 2% one only takes over above 153.6 Mbit on-path (3,072,000 / 0.02).
check "  the floor is one sample even for a small on-path integral" "3072000.000" \
      "$(one "link_usage_floor '$FIX/onpath.txt' '$FIX/i_good.txt'")"
mkint "$FIX/i_big.txt" "s1-eth1 16000000.000 host" "s1-eth3 16000000.000 switch"
printf 's1-eth1 P 16000000\ns1-eth3 P 16000000\n' > "$FIX/onpath2.txt"
check "  and a 16 Mbit flow does not raise it: 2% is 320 kbit, under one sample" "3072000.000" \
      "$(one "link_usage_floor '$FIX/onpath2.txt' '$FIX/i_big.txt'")"
# 🔴 THE 2% TERM IS STILL THERE AND STILL TAKES OVER when the flow is big enough for it to mean
# something -- 2% of 400 Mbit is 8 Mbit, well above one sample.
mkint "$FIX/i_huge.txt" "s1-eth1 400000000.000 host" "s1-eth3 400000000.000 switch"
check "🔴 above 153.6 Mbit the 2% term decides again"     "8000000.000" \
      "$(one "link_usage_floor '$FIX/onpath2.txt' '$FIX/i_huge.txt'")"

# A sampled LLDP beacon on an off-path inter-switch link: ~500 bit frame x 256 = ~128 kbit --
# under one sample's worth of a 1500-byte frame (3,072,000 bit), which is the floor that decides
# this case, and under 2% of a 16 Mbit on-path integral (320 kbit) as well.
mkint "$FIX/i_beacon.txt" "s1-eth1 16000000.000 host" "s1-eth3 16000000.000 switch" \
                          "s1-eth2 128000.000 switch"
OUT="$(drive "assert_link_usage_follows_path '$FIX/onpath2.txt' '$FIX/i_beacon.txt' 'beacon'")"
check "🔴 one sampled LLDP beacon off the path is NOT a failure" "0" "$(rc_of "$OUT")"
has   "  and the floor it was judged against is in the raw" "off-path floor 3072000.000 bit" "$OUT"
has   "  with the edge's own integral beside it"         "off-path s1-eth2  128000.000 bit" "$OUT"

# ... and an edge carrying real traffic off the path still is one.
# 🔴 ABOVE ONE SAMPLE, so it is a real reading and not something the sampler could not have
# produced: 4 Mbit is more than 3.07 Mbit.
mkint "$FIX/i_leak.txt" "s1-eth1 16000000.000 host" "s1-eth3 16000000.000 switch" \
                        "s1-eth2 4000000.000 switch"
OUT="$(drive "assert_link_usage_follows_path '$FIX/onpath2.txt' '$FIX/i_leak.txt' 'leak'")"
check "🔴 an inter-switch link off the path carrying the FLOW is red" "1" "$(rc_of "$OUT")"
has   "  naming it, the bits and the floor"              "s1-eth2 is an inter-switch link that did NOT carry the flow and the twin integrated 4000000.000 bit on it, at or over the 3072000.000 bit floor" "$OUT"

# 🔴 THE FLOOR IS TAKEN FROM THE SMALLEST ON-PATH INTEGRAL, AND THE TWO ENDS DIFFER IN
# PRACTICE. The on-path edges of one window are not equal: the host-facing edge carries the
# flow once and an inter-switch edge on a longer path carries it again, so `min` and `max` are
# a factor of several apart -- and `min` is the conservative end, the one that still catches an
# off-path link with real traffic on it.
# 🔴 SCALED SO THE 2% TERM IS THE ONE UNDER TEST: 2% of 400 Mbit is 8 Mbit, above one
# sample, and the off-path edge at 10 Mbit is above that.
mkint "$FIX/i_spread.txt" "s1-eth1 400000000.000 host" "s1-eth3 6400000000.000 switch" \
                          "s1-eth2 10000000.000 switch"
check "  the floor follows the SMALLEST on-path integral"  "8000000.000" \
      "$(one "link_usage_floor '$FIX/onpath2.txt' '$FIX/i_spread.txt'")"
OUT="$(drive "assert_link_usage_follows_path '$FIX/onpath2.txt' '$FIX/i_spread.txt' 'spread'")"
check "🔴 and 10 Mbit off the path is red against it"      "1" "$(rc_of "$OUT")"
has   "  naming the floor the smallest on-path edge set"  "at or over the 8000000.000 bit floor" "$OUT"

# 🔴 THE FLOOR IS NOT A BLANK CHEQUE: in a quiet window it is one sample's worth (3,072,000
# bit), so an off-path edge carrying more than one sample's worth is still red there -- and an
# edge carrying less than that is under the smallest thing the sampler could have reported.
mkint "$FIX/i_offpath.txt" "s1-eth1 8000.000 host" "s1-eth3 16000.000 switch" \
                           "s1-eth2 4000000.000 switch"
OUT="$(drive "assert_link_usage_follows_path '$FIX/onpath.txt' '$FIX/i_offpath.txt' 'quiet'")"
check "🔴 and in a quiet window the floor is one sample"   "1" "$(rc_of "$OUT")"
has   "  naming that floor"                              "at or over the 3072000.000 bit floor" "$OUT"
mkint "$FIX/i_under.txt" "s1-eth1 8000.000 host" "s1-eth3 16000.000 switch" \
                         "s1-eth2 12.000 switch"
check "  12 bit of stray on an off-path link is under it" "0" \
      "$(rc_of "$(drive "assert_link_usage_follows_path '$FIX/onpath.txt' '$FIX/i_under.txt' 'stray'")")"

# host-facing edges are held to the same floor -- a host's link is never quiet.
mkint "$FIX/i_arp.txt" "s1-eth1 8000.000 host" "s1-eth3 16000.000 switch" \
                       "s2-eth1 4999.000 host"
check "  a host-facing edge under the floor is fine"     "0" \
      "$(rc_of "$(drive "assert_link_usage_follows_path '$FIX/onpath.txt' '$FIX/i_arp.txt' 'arp'")")"
# 🔴 ONE SAMPLE IS THE UNIT NOW: a host-facing edge is red only above 3,072,000 bit, because
# below that the sampler could not have produced a reading at all.
mkint "$FIX/i_arplot.txt" "s1-eth1 8000.000 host" "s1-eth3 16000.000 switch" \
                          "s2-eth1 3072001.000 host"
OUT="$(drive "assert_link_usage_follows_path '$FIX/onpath.txt' '$FIX/i_arplot.txt' 'arp2'")"
check "🔴 and one over it is red"                         "1" "$(rc_of "$OUT")"
has   "  naming the floor it passed"                     "at or over the 3072000.000 bit floor" "$OUT"

# 🔴 THE CONTROL. With nothing measured as on-path the first clause is vacuous and the second is
# "every edge is zero" -- which a fabric that moved no packet at all satisfies perfectly, and
# that fabric is what a broken iperf, a missing sudo grant and a dead switch all look like.
: > "$FIX/onpath_empty.txt"
OUT="$(drive "assert_link_usage_follows_path '$FIX/onpath_empty.txt' '$FIX/i_good.txt' 'empty'")"
check "🔴 an EMPTY on-path set is refused, not satisfied" "1" "$(rc_of "$OUT")"
has   "  saying why"                                     "the on-path interface set is EMPTY" "$OUT"
# 🔴 rc 1 ALONE DOES NOT SAY IT REFUSED. With the refusal gone the loops still run, every edge
# falls into the off-path half, and the host-facing one is over the ARP allowance -- rc 1 for a
# completely different reason, over a window this helper should never have judged. The evidence
# that it refused is that no edge was named at all.
hasnt "🔴 and it refuses WITHOUT judging a single edge"   "s1-eth1" "$OUT"

# --- 5d. assert_link_usage_absent: the positive control ---------------------------------------
# 🔴 WITHOUT THIS THE CELL ABOVE HAS NO DISCRIMINATING POWER. A twin that reported a constant
# non-zero on every edge would pass "usage follows the path" on every run, for ever.
mkint "$FIX/i_silent.txt" "s1-eth1 0.000 host" "s1-eth3 0.000 switch"
OUT="$(drive "assert_link_usage_absent '$FIX/onpath.txt' '$FIX/i_silent.txt' 'none-group'")"
check "  telemetry off: the twin reports nothing on the path" "0" "$(rc_of "$OUT")"
has   "  and says what that proves"                      "with telemetry off the twin reports nothing on the path" "$OUT"
OUT="$(drive "assert_link_usage_absent '$FIX/onpath.txt' '$FIX/i_good.txt' 'none-group'")"
check "🔴 telemetry off and the twin still reporting is RED" "1" "$(rc_of "$OUT")"
has   "  because the cell above would then prove nothing" "the cell above has no discriminating power" "$OUT"
OUT="$(drive "assert_link_usage_absent '$FIX/onpath_empty.txt' '$FIX/i_silent.txt' 'none-group'")"
check "🔴 and an EMPTY on-path set is refused here too"   "1" "$(rc_of "$OUT")"
has   "  for the same reason"                            "the on-path interface set is EMPTY" "$OUT"

# --- 5e. link_usage_round: the two refusals it can decide offline -----------------------------
# The measurement itself needs a fabric and is run live. What CAN be decided here is the pair of
# refusals, and both are the same rule: an answer about permissions or about the package is never
# rendered as a reading about link usage.
mkdir -p "$FIX/pkg1host/ndtwin"
python3 -c '
import json, sys
json.dump({"nodes": [{"device_name": "h1", "dpid": 0, "vertex_type": 1, "ip": ["10.0.1.1"]}],
           "edges": [], "links": []}, open(sys.argv[1], "w"))' "$FIX/pkg1host/ndtwin/topology.json"
OUT="$(drive "link_usage_round '$FIX/pkg1host' 'one-host' '$FIX/lur1'")"
check "🔴 a model with one host cannot carry a flow"      "1" "$(rc_of "$OUT")"
has   "  and says so instead of measuring nothing"       "does not name two hosts to run a flow between" "$OUT"
# 🔴 HOST NAMES NO FABRIC CAN HAVE, AND THAT IS THE POINT (found during the live-fix round).
# This cell used `$PKG3`, whose hosts are h1..h3 -- the names a REAL fabric uses. It passed only
# while no lab was up: with a live run in progress, `host_pid h1` returns a genuine namespace pid,
# the refusal never fires, and the cell went red for a reason that has nothing to do with the code
# under test. A test whose result depends on whether somebody else has a fabric up is not testing
# what it says.
mkdir -p "$FIX/pkg-nons/ndtwin"
python3 -c '
import json, sys
json.dump({"nodes": [{"device_name": "zz1", "dpid": 0, "vertex_type": 1, "ip": ["10.9.9.1"]},
                     {"device_name": "zz3", "dpid": 0, "vertex_type": 1, "ip": ["10.9.9.3"]}],
           "edges": [], "links": []}, open(sys.argv[1], "w"))' "$FIX/pkg-nons/ndtwin/topology.json"
OUT="$(drive "link_usage_round '$FIX/pkg-nons' 'no-ns' '$FIX/lur2'")"
check "🔴 a host with no namespace is rc 2, a refusal"    "2" "$(rc_of "$OUT")"
has   "  named as the permission answer it is"           "never a reading about link usage" "$OUT"

# 🔴 THE DESTINATION IS A PARAMETER, AND TWO EXERCISES NEED IT. "The model's last host" is a
# property of the MODEL, and for exercises/multicast and exercises/p4runtime it is a host the
# exercise deliberately cannot reach -- sig-topo replicates ports 1,2,3 and p4runtime's
# controller wires h1<->h2 and never touches s3. Measuring to those produces an EMPTY on-path
# set, which this cell refuses: correctly, and about the wrong thing.
# [Co-developed with claude code -- Adam] 🔴 AND THEY RUN ON PKGZ (09-27). These two cells used
# $PKG3's h1..h3, whose names a live fabric has: on 09-26 at 17:55Z, with a live 06 up, host_pid
# found its h1/h2 and a real iperf ran into that arm's counters. The destination rule does not care
# what the hosts are called; the cells now also pin that each stopped at the namespace refusal (rc
# 2) -- before any flow -- and section 14 checks that nothing got further.
OUT="$(drive "link_usage_round '$PKGZ' 'to-zz2' '$FIX/lur3' follows zz2")"
has   "  a named destination is the one the flow runs to" "zz1 -> zz2 (10.9.9.2)" "$OUT"
check "  and, zz2 having no namespace, it stopped there (rc 2)" "2" "$(rc_of "$OUT")"
OUT="$(drive "link_usage_round '$PKGZ' 'default' '$FIX/lur4'")"
has   "  and with none named it is the model's LAST host" "zz1 -> zz3 (10.9.9.3)" "$OUT"
check "  stopping at the same refusal (rc 2)"             "2" "$(rc_of "$OUT")"
OUT="$(drive "link_usage_round '$PKGZ' 'to-zz9' '$FIX/lur5' follows zz9")"
check "🔴 a destination the model does not declare is refused" "1" "$(rc_of "$OUT")"
has   "  rather than silently falling back to another host" "declares no host 'zz9'" "$OUT"

# =============================================================================================
section "9. 🔴 no live-p1 script reintroduces the \`set -u\` \`local\` hazard"
# =============================================================================================
# Under `set -u`, bash 5.2 declares EVERY name in a `local` list before assigning any of them,
# so `local a="$1" b="${a}.log"` expands an unset `a` and the function dies on its own first
# line. `05_link_usage_generic.sh` and `06_thirteen.sh` both had it and NEITHER HAD EVER BEEN
# RUN, so nothing in the repo said a word (found via 06's new test).
#
# 🔴 WHY THIS IS A SCANNER AND NOT A RUN OF 05. `group()` is reachable only after p4c, two
# convert.py runs, two pre-flights and a lab claim; a stub deep enough to reach it would be a
# stub of the whole step, and would pin the stub rather than the script. What actually
# regresses here is the SHAPE, in any of these files, including ones written later -- so that
# is what is checked, with a positive control below so the check cannot pass by finding nothing.
# 🔴 `python3`, NOT `$PY`. The first version used `$PY`, which is not set in this file's scope
# -- so the scan errored, printed NOTHING, and the "no script has the hazard" check went GREEN
# on empty output. The positive control below is the only reason that was caught, which is the
# entire argument for having one.
# 🔴 THE SCANNER MUST FAIL WHEN THE SCANNER FAILS. The first version printed nothing when `python3`
# itself could not run -- and "prints nothing" is exactly what "no script has the hazard" looks
# like, so the check went GREEN on a scan that never happened. (That is not hypothetical: it shipped
# that way for one iteration, with `$PY` unset, and only the positive control caught it.) A tool
# that cannot run has not answered; this returns non-zero and says so on stderr, and `hazard_check`
# below turns that into a FAILED cell.
hazard_scan() {   # hazard_scan <file>... -- prints "<file>:<line> <name> reads $<earlier>"
    local out err rc
    err="$(mktemp "${TMPDIR:-/tmp}/hazard-err-XXXXXX")"
    out="$(hazard_scan_raw "$@" 2>"$err")"; rc=$?
    if (( rc != 0 )) || [[ -s "$err" ]]; then
        printf 'SCANNER-FAILED rc=%s %s\n' "$rc" "$(tr '\n' ' ' < "$err")"
        rm -f "$err"
        return 3
    fi
    rm -f "$err"
    printf '%s' "$out"
    [[ -z "$out" ]] || printf '\n'
    return 0
}

hazard_scan_raw() {
    python3 - "$@" <<'PYH'
import re, sys
for path in sys.argv[1:]:
    try:
        lines = open(path, errors="replace").read().splitlines()
    except OSError:
        continue
    for n, line in enumerate(lines, 1):
        m = re.match(r"\s*local\s+(.*)$", line)
        if not m:
            continue
        seen = []
        for chunk in re.finditer(r"([A-Za-z_][A-Za-z0-9_]*)=(\"(?:[^\"\\]|\\.)*\"|\S*)",
                                 m.group(1)):
            name, val = chunk.group(1), chunk.group(2)
            for prev in seen:
                if re.search(r"\$\{?%s\b" % re.escape(prev), val):
                    print("%s:%d %s reads $%s" % (path, n, name, prev))
            seen.append(name)
PYH
}

OUT="$(hazard_scan "$LIVE"/*.sh)"; SCAN_RC=$?
check "  the scanner itself ran"                         "0" "$SCAN_RC"
check "🔴 no live-p1 script has a cross-referencing \`local\`" "" "$(printf '%s' "$OUT")"
[[ -n "$OUT" ]] && printf '%s\n' "$OUT" | sed 's/^/             /'

# 🔴 THE POSITIVE CONTROL. Without it "found nothing" and "cannot find anything" read the same.
mkdir -p "$FIX/bin"
cat > "$FIX/hazard.sh" <<'HZ'
f() {
    local ex="$1" which="$2" log="$RUN/${ex}_${which}.log" rc
    echo "$log$rc"
}
HZ
OUT="$(hazard_scan "$FIX/hazard.sh")"
has   "  and the scanner finds one that IS there"        "log reads \$ex" "$OUT"
has   "  naming both of the names it read"               "log reads \$which" "$OUT"

# ... and the shape that is FINE must not be flagged: separate statements are the fix.
cat > "$FIX/ok.sh" <<'OK'
f() {
    local ex="$1" which="$2"
    local log rc
    log="$RUN/${ex}_${which}.log"
    echo "$log$rc"
}
OK
check "🔴 and the FIXED shape is not flagged"            "" "$(hazard_scan "$FIX/ok.sh")"

# 🔴 THE CONTROL: break the INTERPRETER, not the input.
# With no `python3` reachable the scan cannot happen -- and the cell above, which asserts an
# EMPTY result, would be satisfied by that silence. This is the difference between "I looked
# and found nothing" and "I could not look".
# 🔴 THE PATH MUST STILL HAVE coreutils. `PATH=/nonexistent` killed `mktemp` inside hazard_scan
# before python3 was ever reached -- so that cell proved the function fails when the SHELL loses its
# tools, which is not the thing under test. This PATH has everything the function itself uses and
# nothing called `python3`, so the only thing that can fail is the interpreter, and the rc it
# reports must be 127 (command not found).
mkdir -p "$FIX/nopy"
for t in mktemp tr rm cat sed grep; do
    src="$(command -v "$t" 2>/dev/null)" && ln -sf "$src" "$FIX/nopy/$t"
done
OUT="$(PATH="$FIX/nopy" hazard_scan "$FIX/hazard.sh" 2>&1)"; SCAN_RC=$?
check "🔴 no python3 on PATH is NOT a clean scan"         "3" "$SCAN_RC"
has   "  and it says so out loud"                        "SCANNER-FAILED" "$OUT"
has   "🔴 naming the rc that says 'command not found'"    "rc=127" "$OUT"
# ... and the control for THIS control: the same PATH still runs the function's own tools, so a
# red here would mean the fixture broke the shell rather than the interpreter.
# (`/bin/bash` by absolute path: the trimmed PATH deliberately has no `bash` either, and this
# control is about the tools the FUNCTION uses, not about how this line finds a shell.)
check "  (the trimmed PATH still has the tools hazard_scan itself uses)" "0" \
      "$(PATH="$FIX/nopy" /bin/bash -c 'mktemp -u >/dev/null && tr -d "" </dev/null' >/dev/null 2>&1; echo $?)"
# (an empty needle matches everything, so "it did not print an empty result" is asserted by
# the rc-3 and SCANNER-FAILED cells above, not by a `hasnt ""` that can never fail)

# ... and the same for an interpreter that exists but fails.
cat > "$FIX/bin/python3" <<'BOGUS'
#!/bin/sh
echo "ImportError: something the scanner needs is missing" >&2
exit 1
BOGUS
chmod +x "$FIX/bin/python3"
OUT="$(PATH="$FIX/bin:$PATH" hazard_scan "$FIX/hazard.sh" 2>&1)"; SCAN_RC=$?
check "🔴 an interpreter that fails is not a clean scan either" "3" "$SCAN_RC"
has   "  naming what it said"                            "ImportError" "$OUT"

# 🔴 THE NEGATIVE CONTROL FOR THE CONTROL: a working interpreter must NOT trip the guard, or
# every run of this suite would refuse and the two cells above would be vacuous.
OUT="$(hazard_scan "$FIX/ok.sh")"; SCAN_RC=$?
check "  a working interpreter is not reported as failed" "0" "$SCAN_RC"
hasnt "  and prints no SCANNER-FAILED"                   "SCANNER-FAILED" "$OUT"

# =============================================================================================
section "10. 🔴 a teardown step that fails must not kill the teardown"
# =============================================================================================
# Found by the first live run. `_common.sh` runs under `set -euo pipefail` and `finish()` is the
# EXIT trap, so a non-zero `ndt down` ENDED THE TRAP half way: live 02's log stops at `== teardown`
# and live 03's at "stopping the exercise controller" -- no `ndt down rc=` line, no `ndt release`,
# and no verdict line at all, while the
# README promises the last line is PASS or FAIL. A teardown is the one place where every step
# must run BECAUSE an earlier one failed, and `-e` inverts exactly that; it took the release
# with it, leaving the lab claimed by a finished run.
FIX10="$(mktemp -d "${TMPDIR:-/tmp}/common-finish-XXXXXX")"
mkdir -p "$FIX10/bin" "$FIX10/run"
cat > "$FIX10/bin/ndt" <<'STUBNDT'
#!/usr/bin/env bash
echo "$*" >> "$NDTLOG"
case "${1:-}" in
    down)    echo "stub: down says something was wrong"; exit 1 ;;
    release) echo "stub: released"; exit 0 ;;
    claim)   exit 0 ;;
    *)       exit 0 ;;
esac
STUBNDT
chmod +x "$FIX10/bin/ndt"

# The smallest driver that exercises the real `finish`: source the file under test, claim, and
# let the EXIT trap run with a `down` that fails.
# 🔴 `set -euo pipefail`, THE LINE EVERY REAL STEP SCRIPT HAS (02_app_basic.sh:43, and the
# others). `_common.sh` does NOT set it -- the steps do -- so a driver here that used
# `set -uo pipefail` would never have `-e` on, and the whole scenario would be vacuous: the
# mutation that removes `set +e` from finish() would change nothing and the cells below would
# pass for a defect that is still there. (That is exactly what happened on the first attempt;
# the gate's M29 caught it.)
cat > "$FIX10/step.sh" <<STEPSH
set -euo pipefail
export NDTLOG="$FIX10/ndt.log"
source "$COMMON"
NDT="$FIX10/bin/ndt"
RUN="$FIX10/run"; STEP=10_finish; CLAIMED=1; CTRL_PID=""
VERDICT_RC=0; VERDICT_WHY=""
trap finish EXIT INT TERM
exit 0
STEPSH
: > "$FIX10/ndt.log"
OUT10="$(timeout 120 bash "$FIX10/step.sh" 2>&1)"; RC10=$?

check "🔴 a failing 'ndt down' still produces a verdict"  "1" "$RC10"
has   "  the 'ndt down rc=' line is printed"             "ndt down rc=1" "$OUT10"
has   "🔴 its rc is folded into the verdict"             "'ndt down' exited 1" "$OUT10"
has   "  the raw path is printed"                        "raw: " "$OUT10"
check "🔴 and the LAST line is the verdict, as the README promises" "1" \
      "$(printf '%s\n' "$OUT10" | tail -1 | /usr/bin/grep -cE '^(PASS|FAIL) ')"
has   "🔴 'ndt release' still ran -- the lab is not left claimed" "release" "$(cat "$FIX10/ndt.log")"

# 🔴 A RELEASE THAT DID NOT TAKE MUST FAIL THE ROUND. `bad` only prints: the verdict stayed whatever
# it was, so a round whose release failed could end
# PASS -- and the next person to want the lab finds it held by a step that reported success.
cat > "$FIX10/bin/ndt" <<'STUBREL'
#!/usr/bin/env bash
echo "$*" >> "$NDTLOG"
case "${1:-}" in
    release) echo "stub: release did NOT take"; exit 1 ;;
    *)       exit 0 ;;
esac
STUBREL
chmod +x "$FIX10/bin/ndt"
: > "$FIX10/ndt.log"
OUT10="$(timeout 120 bash "$FIX10/step.sh" 2>&1)"; RC10=$?
check "🔴 a failing 'ndt release' fails the round"        "1" "$RC10"
check "🔴 and the LAST line is FAIL, not PASS"            "1" \
      "$(printf '%s\n' "$OUT10" | tail -1 | /usr/bin/grep -c '^FAIL ')"
has   "  saying the lab is still claimed"                "THE LAB IS STILL CLAIMED" "$OUT10"

# 🔴 THE CONTROL: with a `down` that succeeds the verdict is PASS and nothing above is a fluke.
cat > "$FIX10/bin/ndt" <<'STUBOK'
#!/usr/bin/env bash
echo "$*" >> "$NDTLOG"
exit 0
STUBOK
chmod +x "$FIX10/bin/ndt"
: > "$FIX10/ndt.log"
OUT10="$(timeout 120 bash "$FIX10/step.sh" 2>&1)"; RC10=$?
check "  a clean teardown still passes"                  "0" "$RC10"
check "  and its last line is PASS"                      "1" \
      "$(printf '%s\n' "$OUT10" | tail -1 | /usr/bin/grep -c '^PASS ')"
rm -rf "$FIX10"

# =============================================================================================
section "11. 🔴 qos/solution's real numbers: a side branch the sampler cannot see"
# =============================================================================================
# From the first live run. These are the ACTUAL tx deltas of the 2026-09-19T053856Z qos/solution run
# (link_usage/netdev.{before,after}) and the actual twin integrals from its twin_integral.txt -- not
# numbers chosen to make a point:
#
#   s1-eth3  2,162,160 B   twin 22,443,167 bit    <- the flow
#   s2-eth1  2,162,160 B   twin 14,704,115.5 bit  <- the flow
#   s1-eth4     15,120 B   twin 0                 <- TEN datagrams down a side branch
#   s3-eth1     15,120 B   twin 0                 <- the same ten, other end
#   s1-eth2        340 B / s2-eth3 170 / s3-eth2 170 / the rest 0
#
# 10 kB made all four "on-path" and demanded a non-zero integral on each. At 1 sample in 256
# the EXPECTED samples for ten packets is 15120/(1500*256) = 0.04 -- so the twin integrating
# zero on the 15 kB pair was CORRECT, and the cell went red on a twin that was right.
cat > "$FIX/qos.before" <<'NB'
s1-eth1 1000
s1-eth2 1000
s1-eth3 1000
s1-eth4 1000
s2-eth1 1000
s2-eth2 1000
s2-eth3 1000
s2-eth4 1000
s3-eth1 1000
s3-eth2 1000
s3-eth3 1000
NB
cat > "$FIX/qos.after" <<'NA'
s1-eth1 1000
s1-eth2 1340
s1-eth3 2163160
s1-eth4 16120
s2-eth1 2163160
s2-eth2 1000
s2-eth3 1170
s2-eth4 1000
s3-eth1 16120
s3-eth2 1170
s3-eth3 1000
NA
mkint "$FIX/qos.int" "s1-eth1 0.000 host" "s1-eth2 0.000 host" "s1-eth3 22443167.000 switch" \
                     "s1-eth4 0.000 switch" "s2-eth1 14704115.500 host" "s2-eth2 0.000 host" \
                     "s2-eth3 0.000 switch" "s2-eth4 0.000 switch" "s3-eth1 0.000 host" \
                     "s3-eth2 0.000 switch" "s3-eth3 0.000 switch"

OUT="$(drive "onpath_ifaces '$FIX/qos.before' '$FIX/qos.after' > '$FIX/qos.onpath'")"
ONP="$(cat "$FIX/qos.onpath")"
has   "🔴 s1-eth3 is PRIMARY"                            "s1-eth3 P 2162160" "$ONP"
has   "🔴 s2-eth1 is PRIMARY"                            "s2-eth1 P 2162160" "$ONP"
has   "🔴 s1-eth4 is MINOR, not primary"                 "s1-eth4 M 15120" "$ONP"
has   "🔴 s3-eth1 is MINOR, not primary"                 "s3-eth1 M 15120" "$ONP"
hasnt "  and the 340 B interface is not listed at all"   "s1-eth2" "$ONP"
hasnt "  nor the 170 B ones"                             "s2-eth3" "$ONP"

OUT="$(drive "assert_link_usage_follows_path '$FIX/qos.onpath' '$FIX/qos.int' 'qos'")"
check "🔴 the real qos/solution reading PASSES"           "0" "$(rc_of "$OUT")"
has   "  the two primaries are asserted and named"       "on-path  s1-eth3" "$OUT"
has   "🔴 the minor rows are printed, not asserted"      "minor    s1-eth4" "$OUT"
has   "🔴 with the expected sample count beside them"    "expected samples = 15120 / (1500 x 256) = 0.039" "$OUT"
has   "  and said to be NOT asserted"                    "NOT asserted" "$OUT"

# 🔴 THE PRIMARY HALF STILL HAS TEETH: a primary interface the twin never saw is still red.
mkint "$FIX/qos.int0" "s1-eth3 0.000 switch" "s2-eth1 14704115.500 host" "s1-eth4 0.000 switch" \
                      "s3-eth1 0.000 host"
OUT="$(drive "assert_link_usage_follows_path '$FIX/qos.onpath' '$FIX/qos.int0' 'qos0'")"
check "🔴 a PRIMARY interface with a zero integral is still red" "1" "$(rc_of "$OUT")"
has   "  naming it as primary, with its byte count"      "s1-eth3 carried the flow (2162160 B, primary)" "$OUT"

# =============================================================================================
section "12. 🔴 ecn's bottleneck: a window too short for the sampler to see the flow"
# =============================================================================================
# From the final live pass. ecn shapes s1-s2 to 500,000 bit/s, so an 8 s 2 Mbit/s iperf delivers
# ~691 kB -- the REAL numbers from the 2026-09-19T085702Z ecn run (link_usage) are s1-eth3 690,928 B
# (twin 875,000 bit: one sample got through) and s2-eth1 691,131 B with twin 0. At 1 sample in 256
# the expected count per primary link is ~1.8, so P(zero) = e^-1.8 = 16.5% -- the one number this
# repo quotes for it -- and three runs in four read s2-eth1 = 0 and went red on a fabric that
# forwarded every byte.
#
# 🔴 TWO RUNS, AND THE FIXTURE BELOW SAYS WHICH IS WHICH. The off-path 348,002 bit on s1-eth1 is NOT
# from T085702Z -- that run's s1-eth1 integral is 0.000. It is from the 2026-09-19T085056Z run's
# link_usage/twin_integral.txt, the run before it (s1-eth3 692,445 B, twin 500,000 bit). The fixture
# at §12's end is therefore a COMPOSITE of the two, built to exercise both halves of the floor in
# one cell; a reader reconciling it against either run's raw has to be told that, or the numbers
# look like one window that never existed.
mkdir -p "$FIX/ecnpkg/ndtwin"
python3 -c '
import json, sys
json.dump({"links": [{"a": ["h1", 0], "b": ["s1", 1], "bandwidth_bps": 1000000000.0},
                     {"a": ["s1", 3], "b": ["s2", 3], "bandwidth_bps": 500000.0},
                     {"a": ["s2", 1], "b": ["h2", 0], "bandwidth_bps": 1000000000.0}]},
          open(sys.argv[1], "w"))' "$FIX/ecnpkg/package.json"

read -r ECN_T ECN_BPS ECN_AT8 ECN_CARRIED < <(drive "link_usage_window '$FIX/ecnpkg'" | /usr/bin/grep -v '^RC=')
check "🔴 the slowest declared link is the 500 kbit/s bottleneck" "500000" "$ECN_BPS"
# (1.30 = bandwidth x time / (rate x MTU x 8). The ~1.8 quoted above is the same quantity computed
# from the bytes ecn actually delivered -- 691,131 B -- rather than from the shaped rate; both are
# under two samples, which is the point.)
check "🔴 at the old 8 s window only ~1.3 samples were expected" "1.30" "$ECN_AT8"
check "🔴 so the window grows to 62 s"                    "62" "$ECN_T"

# 🔴 AN UNSHAPED PACKAGE IS CAPPED BY WHAT iperf OFFERS, NOT BY THE LINK. A 1 Gbit/s link carries
# only the 2 Mbit/s the sender offers, so the old formula -- which divided by the LINK speed --
# reported "2604 expected samples" for a window that really delivers about five. The window that
# reaches ten samples at 2 Mbit/s is 16 s, not 8.
mkdir -p "$FIX/fastpkg"
python3 -c '
import json, sys
json.dump({"links": [{"a": ["s1", 3], "b": ["s2", 3], "bandwidth_bps": 1000000000.0}]},
          open(sys.argv[1], "w"))' "$FIX/fastpkg/package.json"
read -r F_T F_BPS F_AT8 F_CARRIED < <(drive "link_usage_window '$FIX/fastpkg'" | /usr/bin/grep -v '^RC=')
check "🔴 a 1 Gbit/s path gets 16 s, because iperf offers only 2 Mbit/s" "16" "$F_T"
check "  and the carried rate is the offered one, not the link's" "2000000" "$F_CARRIED"
check "  while ecn's bottleneck is below the offer, so it carries 500 kbit/s" "500000" "$ECN_CARRIED"

# 🔴 ONE SAMPLED FRAME IS THE SMALLEST THING THE SAMPLER CAN REPORT, so the off-path floor
# cannot be below it: a single 170-byte packet is 256 x 170 x 8 = 348 kbit, thirty-five times
# the old 10 kbit floor, and the cell would have gone red on it.
mkint "$FIX/ecn.int" "s1-eth3 875000.000 switch" "s2-eth1 0.000 host" "s1-eth1 348002.000 host"
printf 's1-eth3 P 690928\ns2-eth1 P 691131\n' > "$FIX/ecn.onpath"
FLOOR="$(one "link_usage_floor '$FIX/ecn.onpath' '$FIX/ecn.int'")"
check "🔴 the floor is at least ONE sample's worth of bits" "3072000.000" "$FLOOR"
OUT="$(drive "assert_link_usage_follows_path '$FIX/ecn.onpath' '$FIX/ecn.int' 'ecn'")"
has   "  and the raw says how that number was reached"   "ONE SAMPLE = 256 x 1500 x 8 = 3072000 bit" "$OUT"
# 🔴 THE ABSENCE OF THE VERDICT, NOT THE PRESENCE OF THE NOTE. Every off-path edge's integral is
# printed BEFORE the comparison, so "off-path s1-eth1 ... bit" appears whether the floor cleared it
# or reddened it -- that cell was true either way.
hasnt "🔴 one sampled frame off the path is NOT a failure" "s1-eth1 is a host-facing link off the path" "$OUT"

# ... and a PRIMARY link the twin never saw is still red -- the window is what changes, not
# the assertion.
check "🔴 s2-eth1 with a zero integral is still red"      "1" "$(rc_of "$OUT")"
has   "  naming it as primary"                           "s2-eth1 carried the flow (691131 B, primary)" "$OUT"

# --- 12b. a window longer than the caller will wait for -------------
# 🔴 THIS REFUSAL HAD NEVER BEEN RED. It was written earlier and `mutate_live_p1_common.sh` carried
# it as CONTROL C5 -- "no fixture reaches it yet" -- which is a promise about a branch nobody had
# run. A package whose slowest link is 100,000 bit/s needs ceil(10 x 256 x 1500 x 8 / 100000) =
# ceil(307.2) = 308 s, over the 200 s a caller will wait (`link_usage_cell` runs this under
# timeout=240), so the round must refuse: print the arithmetic, start NO iperf, and return a code of
# its own that no caller can read as a cell that merely failed.
mkdir -p "$FIX/slowpkg/ndtwin"
python3 -c '
import json, sys
json.dump({"nodes": [{"device_name": "zz1", "dpid": 0, "vertex_type": 1, "ip": ["10.9.9.1"]},
                     {"device_name": "zz2", "dpid": 0, "vertex_type": 1, "ip": ["10.9.9.2"]}],
           "edges": [], "links": []}, open(sys.argv[1], "w"))' "$FIX/slowpkg/ndtwin/topology.json"
python3 -c '
import json, sys
json.dump({"links": [{"a": ["zz1", 0], "b": ["s1", 1], "bandwidth_bps": 100000.0},
                     {"a": ["s1", 2], "b": ["zz2", 0], "bandwidth_bps": 1000000000.0}]},
          open(sys.argv[1], "w"))' "$FIX/slowpkg/package.json"
: > "$FIX/iperf.log"
# 🔴 `sudo` AND `iperf` ARE STUBBED SO THAT "NOTHING WAS STARTED" IS A READING AND NOT A HOPE.
# The refusal happens before host_pid, so an empty log is the only evidence that no flow was
# offered; without the stub the cell would be green because this laptop has no fabric up.
OUT="$(bash -c "set -u
source '$COMMON' >/dev/null 2>&1
$STUBS
sudo()  { printf 'sudo %s\n' \"\$*\" >> '$FIX/iperf.log'; }
iperf() { printf 'iperf %s\n' \"\$*\" >> '$FIX/iperf.log'; }
link_usage_round '$FIX/slowpkg' 'too-slow' '$FIX/lur6'
echo \"RC=\$?\"" 2>&1)"
has   "🔴 the window it needs is computed and printed"   "window = max(8, ceil(10 x 256 x 1500 x 8 / 100000)) = 308s" "$OUT"
has   "🔴 and the refusal names both numbers"            "the window this path needs (308s) exceeds the caller's limit (200s)" "$OUT"
has   "  saying why a shorter window would be a lie"     "Measuring for less would report a sampler miss as a routing fault" "$OUT"
has   "  and the summary line says WINDOW-TOO-LONG"      "rc=WINDOW-TOO-LONG" "$OUT"
check "🔴 the over-long window has its own rc, not 1"    "4" "$(rc_of "$OUT")"
check "🔴 and NO iperf was started for it"               "" "$(cat "$FIX/iperf.log")"

# =============================================================================================
section "13. 🔴 p4runtime/flowcache: 273 B everywhere means the flow never moved"
# =============================================================================================
# Both arms read EXACTLY 273 B on every interface: the fabric dropped every 1470-byte datagram
# (advanced_tunnel's 4-byte header pushes 1470+28+4 past the 1500 MTU) while the driver's 64-byte
# pings passed.
cat > "$FIX/flat.before" <<'NB'
s1-eth1 1000
s1-eth2 1000
s1-eth3 1000
s2-eth1 1000
NB
cat > "$FIX/flat.after" <<'NA'
s1-eth1 1273
s1-eth2 1273
s1-eth3 1273
s2-eth1 1273
NA
drive "onpath_ifaces '$FIX/flat.before' '$FIX/flat.after' > '$FIX/flat.onpath'" >/dev/null
check "  273 B on every interface is nobody on the path"  "" "$(cat "$FIX/flat.onpath")"
mkint "$FIX/flat.int" "s1-eth1 0.000 host" "s1-eth3 0.000 switch"
OUT="$(drive "assert_link_usage_follows_path '$FIX/flat.onpath' '$FIX/flat.int' 'flat'")"
check "🔴 the cell refuses rather than measuring nothing" "1" "$(rc_of "$OUT")"
has   "  saying nothing carried the flow"                "nothing measurably carried the flow" "$OUT"
has   "🔴 and NAMING the datagram size it chose"         "iperf -l 1200" "$OUT"

# 🔴 A DEAD CONTROLLER IS 'NOT RUN', NEVER 'PASS'. flowcache's first packet needs the
# controller's packet-in; measuring without it measures the controller's absence.
# 🔴 THE PID IS SET *BEFORE* THE SOURCE, WHICH IS WHAT THE DRIVER DOES. `link_usage_cell` builds
# `CTRL_PID=<pid>` then `source _common.sh` -- so a file that reset CTRL_PID unconditionally at
# source time threw the pid away and the branch was unreachable. Setting it after the source (as an
# earlier version of this cell did) tests the branch but NOT the reachability, and that is exactly
# how the defect survived.
# [Co-developed with claude code -- Adam] The dead pid is one ABOVE pid_max (4194304), and the
# package is PKGZ (09-27): 999999 can be a live process, and then this cell went on to host_pid
# with PKG3's h1..h3 -- the names of a live fabric.
OUT="$(bash -c "set -u
CTRL_PID=4194399
source '$COMMON'
$STUBS
link_usage_round '$PKGZ' 'noctrl' '$FIX/lur3'
echo \"RC=\$?\"" 2>&1)"
has   "🔴 a dead exercise controller makes G1 NOT RUN"   "G1 NOT RUN" "$OUT"
has   "  naming the pid it checked"                      "pid 4194399" "$OUT"
has   "  and the summary line says NOT-RUN"              "rc=NOT-RUN" "$OUT"
# 🔴 AND THE rc IS THE THING. `primary=s...` can never appear -- the LINK_USAGE line prints COUNTS --
# so that cell asserted nothing. NOT RUN has its own code, which is what keeps `link_usage_cell`
# from reading it as a pass.
check "🔴 NOT RUN has its own rc, not 0 and not 2"       "3" "$(rc_of "$OUT")"

# =============================================================================================
section "15. 🔴 a disclosure is repeated right above the last line, PASS or FAIL"
# =============================================================================================
# [Co-developed with claude code -- Adam] 09-27: 08's H1 discloses a cycle over the strict 20 s
# instead of failing on it. `disclose` records the text; finish() prints it as `NOTE <step> --
# <text>` just above the verdict, whatever the verdict is -- so a PASS still carries it, and a FAIL
# does not swallow it. The real finish, with a clean ndt stub.
FIX15="$(mktemp -d "${TMPDIR:-/tmp}/common-disclose-XXXXXX")"
mkdir -p "$FIX15/bin" "$FIX15/run"
printf '#!/usr/bin/env bash\nexit 0\n' > "$FIX15/bin/ndt"; chmod +x "$FIX15/bin/ndt"
step15() {   # step15 <disclose text or -> <fail reason or -> -> the run's output, then "rc=<n>"
    cat > "$FIX15/step.sh" <<STEPSH
set -euo pipefail
source "$COMMON"
NDT="$FIX15/bin/ndt"
RUN="$FIX15/run"; STEP=15_disclose; CLAIMED=1; CTRL_PID=""
VERDICT_RC=0; VERDICT_WHY=""
trap finish EXIT INT TERM
[[ "\$1" == - ]] || disclose "\$1"
[[ "\$2" == - ]] || fail "\$2"
exit 0
STEPSH
    timeout 120 bash "$FIX15/step.sh" "$1" "$2" 2>&1; echo "rc=$?"
}
OUT15="$(step15 "H1: 1 of 3 cycle(s) over the strict 20 s -- H1 cycle 2: detection 20.320 s is OVER" -)"
check "🔴 a disclosure does not fail the run: the last line is PASS" "PASS 15_disclose" "$(tail -2 <<<"$OUT15" | head -1)"
check "🔴 and the line right above it is the disclosure, verbatim"  \
      "NOTE 15_disclose -- H1: 1 of 3 cycle(s) over the strict 20 s -- H1 cycle 2: detection 20.320 s is OVER" \
      "$(tail -3 <<<"$OUT15" | head -1)"
check "  rc 0"                                            "rc=0" "$(tail -1 <<<"$OUT15")"
OUT15="$(step15 "a thing disclosed" "boom")"
check "🔴 with a failure, the last line is still the FAIL"  "FAIL 15_disclose -- boom" "$(tail -2 <<<"$OUT15" | head -1)"
check "  and the disclosure is still right above it"      "NOTE 15_disclose -- a thing disclosed" "$(tail -3 <<<"$OUT15" | head -1)"
OUT15="$(step15 - -)"
check "  the control: nothing disclosed, no NOTE line"   "0" "$(/usr/bin/grep -c '^NOTE ' <<<"$OUT15")"
check "  and it passes"                                  "PASS 15_disclose" "$(tail -2 <<<"$OUT15" | head -1)"
rm -rf "$FIX15"

# =============================================================================================
section "16. 🔴 no default owner: a run with no NDT_OWNER refuses and starts nothing"
# =============================================================================================
# [Co-developed with claude code -- Adam] 09-27. `_common.sh:35` used to be `: "${NDT_OWNER:=live-p1}"`,
# so a run nobody named claimed the lab as `live-p1` -- nobody. start_step is where a run starts; the
# lab-facing checks after it (root, a free lab, the knob snapshots) are stubbed here, so the only
# question asked of the real start_step is whether it goes on without an owner. Its run directory
# is pointed into this suite's temp dir.
FIX16="$(mktemp -d "${TMPDIR:-/tmp}/common-owner-XXXXXX")"
mkdir -p "$FIX16/bin"
printf '#!/usr/bin/env bash\nexit 0\n' > "$FIX16/bin/ndt"; chmod +x "$FIX16/bin/ndt"
cat > "$FIX16/step.sh" <<STEPSH
set -euo pipefail
source "$COMMON"
LIVE_DIR="$FIX16"; NDT="$FIX16/bin/ndt"; PY=/usr/bin/python3; CLAIMED=0
require_root() { :; }; require_free_lab() { :; }; snapshot_knob() { :; }; snapshot_telemetry_knob() { :; }
restore_knob() { :; }; restore_telemetry_knob() { :; }
start_step 16_owner
echo "STARTED as owner [\$NDT_OWNER]"
exit 0
STEPSH
OUT16="$(env -u NDT_OWNER timeout 120 bash "$FIX16/step.sh" 2>&1; echo "rc=$?")"
check "🔴 no NDT_OWNER: start_step refuses with rc 2"      "rc=2" "$(tail -1 <<<"$OUT16")"
check "  and says so on the last line"                   "REFUSED 16_owner -- nothing was started" "$(tail -2 <<<"$OUT16" | head -1)"
has   "  naming what to set"                             "refusing: NDT_OWNER is not set. Run it as NDT_OWNER=<you>" "$OUT16"
hasnt "🔴 it did not go on as a default owner"           "STARTED as owner" "$OUT16"
check "🔴 and made no run directory"                     "0" "$(ls -d "$FIX16"/runs/*_16_owner 2>/dev/null | wc -l)"
check "🔴 sourcing the file does not invent an owner"    "UNSET" \
      "$(env -u NDT_OWNER bash -c 'source "$1" >/dev/null 2>&1; printf "%s" "${NDT_OWNER-UNSET}"' _ "$COMMON")"
OUT16="$(env NDT_OWNER=someone timeout 120 bash "$FIX16/step.sh" 2>&1; echo "rc=$?")"
has   "  the control: with an owner it starts, as that owner" "STARTED as owner [someone]" "$OUT16"
check "  and made its run directory"                     "1" "$(ls -d "$FIX16"/runs/*_16_owner 2>/dev/null | wc -l)"
rm -rf "$FIX16"

# =============================================================================================
section "17. 🔴 every run records the venv fingerprint, and one it could not take is disclosed"
# =============================================================================================
# [Co-developed with claude code -- Adam] 09-27: the proxy's venv moved to protobuf 5 that day, so a
# raw that does not say which stack it ran on cannot be compared with one from before. start_step
# writes 00_venv.txt for the proxy's interpreter ($PY) and the controllers' ($CTRL_PY); a missing
# one is a NOTE above the last line, and the run still passes.
FIX17="$(mktemp -d "${TMPDIR:-/tmp}/common-venv-XXXXXX")"
mkdir -p "$FIX17/bin"
printf '#!/usr/bin/env bash\nexit 0\n' > "$FIX17/bin/ndt"; chmod +x "$FIX17/bin/ndt"
cat > "$FIX17/step.sh" <<STEPSH
set -euo pipefail
source "$COMMON"
LIVE_DIR="$FIX17"; NDT="$FIX17/bin/ndt"; PY=/usr/bin/python3; CLAIMED=0
require_root() { :; }; require_free_lab() { :; }; snapshot_knob() { :; }; snapshot_telemetry_knob() { :; }
restore_knob() { :; }; restore_telemetry_knob() { :; }
start_step 17_venv
exit 0
STEPSH
OUT17="$(env NDT_OWNER=someone CTRL_PY=/usr/bin/python3 timeout 120 bash "$FIX17/step.sh" 2>&1)"
VENV17="$(ls "$FIX17"/runs/*_17_venv/00_venv.txt 2>/dev/null | head -1)"
check "🔴 the raw has 00_venv.txt"                         "yes" "$([[ -s "$VENV17" ]] && echo yes || echo no)"
check "  one block per interpreter (proxy and controllers)" "2" "$(/usr/bin/grep -c '^== interpreter /usr/bin/python3$' "$VENV17" 2>/dev/null)"
has   "🔴 naming protobuf and its implementation"          "api_implementation" "$(cat "$VENV17" 2>/dev/null)"
has   "  and the installed set's sha"                      "sha256 " "$(cat "$VENV17" 2>/dev/null)"
check "  the control: both answered, no NOTE line"         "0" "$(/usr/bin/grep -c '^NOTE ' <<<"$OUT17")"
check "  and the run passes"                               "PASS 17_venv" "$(tail -1 <<<"$OUT17")"
rm -rf "$FIX17"/runs
OUT17="$(env NDT_OWNER=someone CTRL_PY=/nowhere/python timeout 120 bash "$FIX17/step.sh" 2>&1)"
VENV17="$(ls "$FIX17"/runs/*_17_venv/00_venv.txt 2>/dev/null | head -1)"
has   "🔴 a missing interpreter is written down as such"   "NOT RECORDED: not an executable file" "$(cat "$VENV17" 2>/dev/null)"
check "🔴 and disclosed above the last line"               "NOTE 17_venv -- the venv fingerprint was not fully recorded (00_venv.txt says which interpreter did not answer)" "$(tail -2 <<<"$OUT17" | head -1)"
check "  and the run still passes"                         "PASS 17_venv" "$(tail -1 <<<"$OUT17")"
rm -rf "$FIX17"

# =============================================================================================
section "18. 🔴 02's fabric list: the heartbeat watchdog must RUN, not be read to pick a list"
# =============================================================================================
# [Co-developed with claude code -- Adam] 09-27. 02 brings up a foreign, non-external fabric, where
# `ndt up p4 --app` starts the heartbeat; heartbeat_skips_verdict asserts the watchdog runs (naming
# the proxy's heartbeat.error when it does not) and then the two-name list. Three proxy answers:
# running, not_started, and no heartbeat block at all.
FIX18="$(mktemp -d "${TMPDIR:-/tmp}/common-hbskips-XXXXXX")"
REAL_PY=/usr/bin/python3   # the verdict is stdlib only; the venv is not needed to judge a file
W18="['install_initial_routes', 'lldp_discovery']"
st18() {   # st18 <file> <watchdog or -> <error> <skipped python list>
    "$REAL_PY" - "$FIX18/$1" "$2" "$3" "$4" <<'MK'
import ast, json, sys
out, wd, err, sk = sys.argv[1:5]
d = {"control_plane": {"mode": "ndtwin", "skipped": ast.literal_eval(sk)}}
if wd != "-":
    d["heartbeat"] = {"watchdog": wd, "error": None if err == "-" else err}
json.dump(d, open(out, "w"))
MK
}
st18 running.json running - "['lldp_discovery', 'install_initial_routes']"
st18 not_started.json not_started "OSError: no /run" "['lldp_discovery', 'link_watchdog', 'install_initial_routes']"
st18 absent.json - - "['lldp_discovery', 'link_watchdog', 'install_initial_routes']"
st18 running_three.json running - "['lldp_discovery', 'link_watchdog', 'install_initial_routes']"
V18() { ( source "$COMMON" >/dev/null 2>&1; PY="$REAL_PY"; heartbeat_skips_verdict "$FIX18/$1" "$W18" ); }
check "🔴 running, the two names: OK"                        "OK heartbeat.watchdog running, control_plane.skipped $W18" "$(V18 running.json)"
OUT18="$(V18 not_started.json)"
has   "🔴 not_started is a failure, not the other list"      "BAD heartbeat.watchdog is 'not_started', not 'running'" "$OUT18"
has   "  and it names the proxy's own heartbeat.error"      "(heartbeat.error: OSError: no /run)" "$OUT18"
has   "🔴 no heartbeat block is a failure too"               "BAD switch_state has no heartbeat block" "$(V18 absent.json)"
has   "🔴 running with link_watchdog still named: BAD"       "BAD control_plane.skipped is ['install_initial_routes', 'link_watchdog', 'lldp_discovery'], want $W18" "$(V18 running_three.json)"
check "  02 asks this verdict, with the two-name list"      "1" \
      "$(/usr/bin/grep -c '^    V="$(heartbeat_skips_verdict "$SS" "$FABRIC_SKIPS_HB")"$' "$LIVE/02_app_basic.sh")"
# [Co-developed with claude code -- Adam] (09-28) The line that CONSUMES the verdict, right under
# the call -- deleting it used to survive every gate -- and the old selection in any spelling
# (`"$HB_WD" == running`, `== "running"`, `[ ... = running ]`).
check "🔴 and fails the run on anything but OK, on the next line" "    [[ \"\$V\" == OK* ]] || fail \"\${V#BAD }\"" \
      "$(/usr/bin/grep -A1 '^    V="$(heartbeat_skips_verdict "$SS" "$FABRIC_SKIPS_HB")"$' "$LIVE/02_app_basic.sh" | sed -n 2p)"
check "🔴 and 02 no longer picks its list from heartbeat.watchdog" "0" \
      "$(/usr/bin/grep -cE 'HB_WD"? *==? *"?running|running"? *==? *"?\$\{?HB_WD' "$LIVE/02_app_basic.sh")"
# The two-name list with a watchdog that is NOT running -- the cases M50 and M52 would actually let
# through -- and one BAD line, naming the cause, on a capture that is not what the proxy serves or
# is not there.
st18 ns_two.json not_started "OSError: no /run" "['lldp_discovery', 'install_initial_routes']"
st18 absent_two.json - - "['lldp_discovery', 'install_initial_routes']"
has   "🔴 not_started with the two names is still BAD"       "BAD heartbeat.watchdog is 'not_started'" "$(V18 ns_two.json)"
has   "🔴 no heartbeat block with the two names is still BAD" "BAD switch_state has no heartbeat block" "$(V18 absent_two.json)"
printf '[1, 2]' > "$FIX18/list.json"
OUT18="$(V18 list.json)"
check "🔴 a top-level list: exactly one line"               "1" "$(/usr/bin/grep -c '' <<<"$OUT18")"
has   "  a BAD one, naming the cause"                        "BAD switch_state is not what the proxy serves: AttributeError" "$OUT18"
OUT18="$(V18 no_such_file.json)"
check "  a missing capture: exactly one line"               "1" "$(/usr/bin/grep -c '' <<<"$OUT18")"
has   "  a BAD one"                                          "BAD switch_state unreadable: FileNotFoundError" "$OUT18"
# [Co-developed with claude code -- Adam] 09-27, external detect-only: 03/04 ask the same verdict
# with the five names an external control plane skips while the heartbeat drives its watchdog.
W5="['clone_session', 'install_initial_routes', 'lldp_discovery', 'pipeline_push', 'sflow_telemetry']"
st18 ext_running.json running - "['pipeline_push', 'clone_session', 'lldp_discovery', 'install_initial_routes', 'sflow_telemetry']"
st18 ext_six.json running - "['pipeline_push', 'clone_session', 'lldp_discovery', 'link_watchdog', 'install_initial_routes', 'sflow_telemetry']"
V5() { ( source "$COMMON" >/dev/null 2>&1; PY="$REAL_PY"; heartbeat_skips_verdict "$FIX18/$1" "$W5" ); }
check "🔴 external, running, the five names: OK"            "OK heartbeat.watchdog running, control_plane.skipped $W5" "$(V5 ext_running.json)"
has   "🔴 external, running, link_watchdog still named: BAD" "BAD control_plane.skipped is" "$(V5 ext_six.json)"
for step in 03_app_p4runtime 04_diag_p4runtime; do
    # [Co-developed with claude code -- Adam] (09-28) And CONSUMES it on the next line, as 02 does.
    check "🔴 $step fails the run on anything but OK, on the next line" "    [[ \"\$V\" == OK* ]] || fail \"\${V#BAD }\"" \
          "$(/usr/bin/grep -A1 -F "V=\"\$(heartbeat_skips_verdict \"\$SS0\" \"$W5\")\"" "$LIVE/$step.sh" | sed -n 2p)"
    check "  $step asks this verdict, with the five names"  "1" \
          "$(/usr/bin/grep -cF "V=\"\$(heartbeat_skips_verdict \"\$SS0\" \"$W5\")\"" "$LIVE/$step.sh")"
done
rm -rf "$FIX18"

# =============================================================================================
section "19. 🔴 a step stopped by INT or TERM fails with the signal's code (01-05, 07, 08 share it)"
# =============================================================================================
# [Co-developed with claude code -- Adam] (09-28) start_step armed `trap finish EXIT INT TERM`, so a
# TERM while a step waited on a child ran finish with that child's rc 0 and printed PASS. Now
# INT/TERM go through `interrupted`: FAIL, and the step exits 130 / 143. A real start_step (stubs
# for the lab-facing checks, as in section 16), then the step's own wait, with the signal sent to
# the step's shell by pid.
FIX19="$(mktemp -d "${TMPDIR:-/tmp}/common-signal-XXXXXX")"
mkdir -p "$FIX19/bin"
printf '#!/usr/bin/env bash\nexit 0\n' > "$FIX19/bin/ndt"; chmod +x "$FIX19/bin/ndt"
cat > "$FIX19/step.sh" <<STEPSH
set -euo pipefail
source "$COMMON"
LIVE_DIR="$FIX19"; NDT="$FIX19/bin/ndt"; PY=/usr/bin/python3; CLAIMED=0
require_root() { :; }; require_free_lab() { :; }; snapshot_knob() { :; }; snapshot_telemetry_knob() { :; }
restore_knob() { :; }; restore_telemetry_knob() { :; }
start_step 19_signal
if [[ -n "\${SEND:-}" ]]; then ( command sleep 0.4; kill -"\$SEND" \$\$ ) & fi
command sleep 2
echo "the step went on"
exit 0
STEPSH
OUT19="$(env NDT_OWNER=someone SEND=TERM timeout 120 bash "$FIX19/step.sh" 2>&1; echo "rc=$?")"
check "🔴 TERM mid-step: the last verdict line is a FAIL"     "FAIL 19_signal -- interrupted by SIGTERM before the run finished" "$(tail -2 <<<"$OUT19" | head -1)"
check "🔴 and the step exits 143"                          "rc=143" "$(tail -1 <<<"$OUT19")"
hasnt "  and it did not go on"                             "the step went on" "$OUT19"
OUT19="$(env NDT_OWNER=someone SEND=INT timeout 120 bash "$FIX19/step.sh" 2>&1; echo "rc=$?")"
check "🔴 INT mid-step: FAIL"                               "FAIL 19_signal -- interrupted by SIGINT before the run finished" "$(tail -2 <<<"$OUT19" | head -1)"
check "🔴 and the step exits 130"                          "rc=130" "$(tail -1 <<<"$OUT19")"
OUT19="$(env NDT_OWNER=someone timeout 120 bash "$FIX19/step.sh" 2>&1; echo "rc=$?")"
check "  the control: no signal, the same step PASSes"     "PASS 19_signal" "$(tail -2 <<<"$OUT19" | head -1)"
check "  and exits 0"                                      "rc=0" "$(tail -1 <<<"$OUT19")"
rm -rf "$FIX19"

# =============================================================================================
section "14. 🔴 no lab command left this suite (the fake fabric was up throughout)"
# =============================================================================================
# [Co-developed with claude code -- Adam] The guard at the top, and its controls: without them a
# clean calls file would be as true of a guard that was never on PATH, or of a fake fabric
# host_pid could not see, as of a suite that never reached for a host.
check "  the guard's sudo is the one on PATH"            "$NOLAB/bin/sudo" "$(type -P sudo)"
check "  and the fake fabric is what host_pid sees"      "4194392" \
      "$( set +eu; source "$REAL_REPO/tools/test_workflow/ndt" >/dev/null 2>&1; host_pid h2 )"
check "🔴 NOTHING reached for sudo, mnexec or iperf past a stub" "" "$(sort "$NOLAB/calls" | uniq -c | sed 's/^ *//' | paste -sd';' -)"
check "🔴 and no cell reached the shared stubs either (no flow was attempted)" "" \
      "$(sort "$FIX/stub_lab.log" 2>/dev/null | uniq -c | sed 's/^ *//' | paste -sd';' -)"

printf '\n'
if [[ -n "$PROXY_PY_NOTE" ]]; then printf '%s\n' "$PROXY_PY_NOTE"; fi
echo "Ran $((PASS+FAIL)) checks, $FAIL failed"
(( FAIL == 0 ))
