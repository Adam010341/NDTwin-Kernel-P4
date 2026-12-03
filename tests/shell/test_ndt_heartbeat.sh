#!/usr/bin/env bash
#
# `ndt`'s half of the veth heartbeat, driven OFFLINE.
#
# [Co-developed with claude code -- Adam]
#
# The lifecycle: `ndt up p4 --app` on a foreign fabric STARTS the heartbeat, `ndt down` STOPS it,
# `ndt status` SHOWS it, and NDTwin's own pipeline (LLDP) never starts it. The root helper does the
# work (`sudo ndtwin-lab heartbeat start|stop|status`) and is not touched here -- its sha is pinned
# and installed -- so everything asserted here is what `ndt` asks of it, when, and what `ndt` does
# with the answer.
#
# What is asserted, and what each stands against:
#
#   * a foreign package fabric: one `heartbeat start`, AFTER `topo-start` and BEFORE stack.sh
#     starts the proxy, so the proxy's first watchdog pass already has a report to read;
#   * NOT on the baseline fabric, NOT on a package running NDTwin's own pipeline. [Co-developed
#     with claude code -- Adam] Since 09-27 an external control plane on its own pipeline DOES
#     get one, detect only -- the proxy there writes nothing and says so -- and `ndt` says which
#     of the two it started (section 2b);
#   * a heartbeat that does not start does NOT fail the bring-up -- the fabric is up, only
#     detection is off, and the proxy says so -- and rc 3 (no inter-switch link) is not a warning;
#   * `ndt down` stops it before `topo-stop`, and a stop that fails is a failed teardown (rc 1,
#     named in the claim note); with no pidfile nothing is asked at all (the sudo count of every
#     existing teardown cell stays what it was);
#   * a rollback stops it, and so does a bring-up that replaces a running topology;
#   * `ndt status` prints a `heartbeat` row from the report file -- running, stale, stopped,
#     absent, unreadable -- and names a frame that reached a host;
#   * the two paths are the root helper's own.
#
# Everything that would describe THIS machine is stubbed, including the heartbeat's pidfile and
# report: they are fixture paths, never /run/ndtwin-lab.
#
# Run:  bash tests/shell/test_ndt_heartbeat.sh
# Env:  NDT_UNDER_TEST=<path>, HELPER_UNDER_TEST=<path>   (tests/shell/mutate_p4_heartbeat_w.sh
#       points them at copies)
# Exit: 0 every check passed, 1 some check failed
set -uo pipefail
export NO_COLOR=1
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NDT="${NDT_UNDER_TEST:-$HERE/../../tools/test_workflow/ndt}"
REAL_REPO="$(cd "$HERE/../.." && pwd)"
#: The root helper whose paths section 7 pins; HELPER_UNDER_TEST points it at a mutated copy (the
#: helper itself is never written).
HELPER="${HELPER_UNDER_TEST:-$REAL_REPO/tools/test_workflow/ndtwin-lab}"
[[ -r "$NDT" ]] || { echo "  FAILED   no ndt at $NDT"; echo "Ran 1 checks, 1 failed"; exit 1; }

PASS=0; FAIL=0
check() {   # <name> <expected> <actual>
    if [[ "$2" == "$3" ]]; then PASS=$((PASS+1)); printf '  ok       %s\n' "$1"
    else FAIL=$((FAIL+1)); printf '  FAILED   %s\n             expected: [%s]\n             actual:   [%s]\n' "$1" "$2" "$3"; fi
}
has()   { /usr/bin/grep -qF -- "$2" <<<"$3" && { PASS=$((PASS+1)); printf '  ok       %s\n' "$1"; } \
          || { FAIL=$((FAIL+1)); printf '  FAILED   %s\n             no match for: [%s]\n' "$1" "$2"; }; }
hasnt() { /usr/bin/grep -qF -- "$2" <<<"$3" && { FAIL=$((FAIL+1)); printf '  FAILED   %s\n             unexpected: [%s]\n' "$1" "$2"; } \
          || { PASS=$((PASS+1)); printf '  ok       %s\n' "$1"; }; }
section() { printf '\n%s\n' "$1"; }

FIX="$(mktemp -d "${TMPDIR:-/tmp}/ndt-heartbeat-XXXXXX")"
trap 'rm -rf "$FIX"' EXIT INT TERM
mkdir -p "$FIX/.test_run/pids" "$FIX/.test_run/logs" "$FIX/tools/test_workflow" \
         "$FIX/p4_proxy/mininet" "$FIX/setting" "$FIX/etc" "$FIX/run"
echo '{"switches":[{"dpid":1}]}' > "$FIX/manifest.json"
cp "$REAL_REPO/setting/StaticNetworkTopologyP4_10Switches_4Hosts.json" "$FIX/setting/" 2>/dev/null
printf 'helper\n' > "$FIX/installed-ndtwin-lab"
for m in app_package.py topo_from_json.py grpc_ports.py link_telemetry.py; do
    ln -sf "$REAL_REPO/p4_proxy/mininet/$m" "$FIX/p4_proxy/mininet/$m"
done
HB_PID="$FIX/run/heartbeat.pid"
HB_JSON="$FIX/run/heartbeat.json"

# --- package fixtures: pod-topo-sized, FOUR hosts on FOUR switches ---------------------------
# mkpkg <dir> <mode> <pipeline stem or ""> -- every switch on that pipeline (empty: NDTwin's).
mkpkg() {
    local d="$1" mode="$2" pipe="${3:-}"
    mkdir -p "$d/ndtwin"
    [[ -n "$pipe" ]] && { mkdir -p "$d/build"; : > "$d/build/$pipe.p4.p4info.txtpb"; echo '{}' > "$d/build/$pipe.json"; }
    python3 - "$d" "$mode" "$pipe" <<'PY'
import json, os, sys
d, mode, pipe = sys.argv[1], sys.argv[2], sys.argv[3]
nodes, edges, hosts = [], [], {}
for i in range(1, 5):
    nodes.append({"device_name": "s%d" % i, "bridge_name": "s%d" % i, "dpid": i,
                  "vertex_type": 0, "device_layer": 2, "ip": ["192.168.123.%d" % (10 + i)],
                  "mac": 0, "ecmp_groups": []})
for i in range(1, 5):
    ip = "10.0.%d.%d" % (i, i)
    nodes.append({"device_name": "h%d" % i, "dpid": 0, "vertex_type": 1,
                  "device_layer": 3, "ip": [ip], "mac": i})
    hosts["h%d" % i] = {"ip": ip, "prefix_len": 24,
                        "mac": ":".join("%02x" % ((i >> sh) & 0xFF) for sh in (40, 32, 24, 16, 8, 0)),
                        "commands": []}
    edges.append({"src_dpid": 0, "src_interface": 1, "dst_dpid": i, "dst_interface": 1})
    edges.append({"src_dpid": i, "src_interface": 1, "dst_dpid": 0, "dst_interface": 1})
# [Co-developed with claude code -- Adam] The switches are cabled in a chain (ports 100/101):
# app_package.load reads the cabling now, and four switches with no cable between them are a
# fabric of islands, which the reader refuses. What this test reads out of the package is its
# pipeline kind and hosts, so the cabling is the plainest one that loads.
for s_dpid in range(1, 4):
    edges.append({"src_dpid": s_dpid, "src_interface": 100, "dst_dpid": s_dpid + 1,
                  "dst_interface": 101})
    edges.append({"src_dpid": s_dpid + 1, "src_interface": 101, "dst_dpid": s_dpid,
                  "dst_interface": 100})
json.dump({"nodes": nodes, "edges": edges, "links": []},
          open(os.path.join(d, "ndtwin", "topology.json"), "w"), indent=2, sort_keys=True)
pipeline = ({"p4info": "build/%s.p4.p4info.txtpb" % pipe, "bmv2_json": "build/%s.json" % pipe}
            if pipe else None)
json.dump({"format": 1, "name": os.path.basename(d), "topology": "ndtwin/topology.json",
           "hosts": hosts,
           "switches": {str(i): {"name": "s%d" % i, "pipeline": pipeline, "entries": None}
                        for i in range(1, 5)},
           "control_plane": {"mode": mode, "election_id": [0, 65535],
                             "grpc_base": 30050, "device_id": "dpid"},
           "bmv2": {"cpu_port": 255}, "links": []},
          open(os.path.join(d, "package.json"), "w"), indent=2, sort_keys=True)
PY
}
PKG_FOREIGN="$FIX/packages/basic";        mkpkg "$PKG_FOREIGN" ndtwin   basic
PKG_NDTWIN="$FIX/packages/ndtwin-pipe";   mkpkg "$PKG_NDTWIN"  ndtwin   ""
PKG_EXTERNAL="$FIX/packages/p4runtime";   mkpkg "$PKG_EXTERNAL" external advanced_tunnel

# A recording fake stack.sh, on the same event log as sudo, so ORDER can be asserted.
cat > "$FIX/stack.sh" <<'FAKE'
#!/usr/bin/env bash
printf 'stack %s\n' "$*" >> "$EVENTS"
if [[ -e "$STACK_FAIL" ]]; then echo "  proxy did not open :8081"; exit 1; fi
# [Co-developed with claude code -- Adam] The real `stack.sh up p4` reads one line at its Mininet prompt, and `ndt` feeds it through a pipe;
# only `up` reads it, since no other verb has a stdin that anyone feeds.
[[ "${1:-}" == up ]] && { read -r _ || true; }
echo "started p4_proxy"
echo "started kernel"
exit 0
FAKE
chmod +x "$FIX/stack.sh"
cat > "$FIX/fakepy" <<'FAKE'
#!/usr/bin/env bash
exec bash "$@"
FAKE
chmod +x "$FIX/fakepy"
cat > "$FIX/preflight.sh" <<'FAKE'
#!/usr/bin/env bash
echo "PASS -- every check passed"
exit 0
FAKE
chmod +x "$FIX/preflight.sh"
export EVENTS="$FIX/events.log" STACK_FAIL="$FIX/stack-must-fail"

# `sudo` records every call on the event log and answers the heartbeat verbs the way the helper
# does: `start` writes the pidfile and answers $HB_START_RC (with the helper's own sentences),
# `stop` removes it and answers $HB_STOP_RC.
STUBS='
REPO="'"$FIX"'"
HERE="'"$FIX"'/tools/test_workflow"
LAB="'"$FIX"'/installed-ndtwin-lab"
STACK="'"$FIX"'/stack.sh"
MANIFEST="'"$FIX"'/manifest.json"
CLAIM="$REPO/.test_run/lab.claim"; HANDOFF="$REPO/.test_run/lab.handoff"
LAB_CONF="'"$FIX"'/etc/ndtwin-lab.conf"
LAB_DEFAULT_KERNEL_DIR="'"$FIX"'"
# [Co-developed with claude code -- Adam] A fresh up_p4 reads the NTG config of the checkout the
# lab uses; it refuses a mode NTG does not know or a hosts file that does not exist. This fixture has
# no NTG checkout (the path is not there), so no real one on this machine can decide these cells.
LAB_DEFAULT_NTG_DIR="'"$FIX"'/no-ntg"
HB_PIDFILE="'"$HB_PID"'"
HB_REPORT="'"$HB_JSON"'"
LINK_TELEMETRY_MANIFEST="'"$FIX"'/ndtwin_link_telemetry.json"
export P4_PROXY_PY="'"$FIX"'/fakepy"
export NDT_APP_PREFLIGHT="'"$FIX"'/preflight.sh"
export NDT_PROXY_LOG="'"$FIX"'/.test_run/logs/p4_proxy.log"
export NDT_TOPO_LOG="'"$FIX"'/.test_run/logs/topo.log"
sudo() {
    printf "sudo %s\n" "$*" >> "$EVENTS"
    case "$*" in
        *topo-start*) echo 99 > "'"$FIX"'/bmv2_count" ;;
        *"heartbeat start"*)
            case "${HB_START_RC:-0}" in
                0) echo 4242 > "'"$HB_PID"'"
                   echo "heartbeat started (pid 4242; report: /run/ndtwin-lab/heartbeat.json, log: /run/ndtwin-lab/heartbeat.log)" ;;
                3) echo "heartbeat plan: 1 switch(es), no inter-switch link" ;;
                *) echo "ndtwin-lab heartbeat: refusing to start: no fabric is running" >&2 ;;
            esac
            return "${HB_START_RC:-0}" ;;
        *"heartbeat stop"*)
            (( ${HB_STOP_RC:-0} == 0 )) && { rm -f "'"$HB_PID"'"; echo "heartbeat stopped (pid 4242)"; }
            (( ${HB_STOP_RC:-0} != 0 )) && echo "ndtwin-lab heartbeat: pid 4242 is STILL the heartbeat daemon after TERM and KILL" >&2
            return "${HB_STOP_RC:-0}" ;;
    esac
    return 0
}
sleep() { :; }
bmv2_count() { cat "'"$FIX"'/bmv2_count" 2>/dev/null || echo 0; }
mn_count() { echo 0; }
fabric_host_count() { cat "'"$FIX"'/fabric_hosts" 2>/dev/null || echo 0; }
topo_session() { [[ -e "'"$FIX"'/topo_session" ]]; }
foreign_claim() { :; }
in_flight() { :; }
guard_no_live_ovs() { return 0; }
stale_pipeline() { return 1; }
preflight() { return 0; }
# [Co-developed with claude code -- Adam] (09-28) The drop check stands in here: it is driven
# for real by tests/shell/test_heartbeat_drop_check.py. On the event log, so ORDER can be asserted.
hb_drop_check_run() {
    printf "hbcheck %s\n" "$1" >> "$EVENTS"
    case "${HB_CHECK_STUB_RC:-0}" in
        0) echo "heartbeat drop check (checked): advanced_tunnel.json (stub): DROPPED -- every injected frame was dropped" ;;
        1) echo "heartbeat drop check (checked): advanced_tunnel.json (stub): NOT_DROPPED -- port 2: PUNTED to the CPU port 255" ;;
        *) echo "heartbeat drop check (checked): advanced_tunnel.json (stub): UNKNOWN -- the switch exited before the check finished" ;;
    esac
    return "${HB_CHECK_STUB_RC:-0}"
}
claim_note_up() { :; }
claim_note_down() { printf "CLAIM_NOTE_DOWN rc=%s unverified=[%s]\n" "$1" "$2"; }
bmv2_binary() { echo "simple_switch_grpc (stub)"; }
sample_rate() { echo 256; }
rate_label() { echo "1/256"; }
wait_reaped() { return 0; }
app_probe() { APP_STATE=not-running; APP_LIVE_PIDS=(); }
mark_teardown_start() { return 0; }
mark_teardown_end() { return 0; }
lab_subject() { echo "4 bmv2 switch(es)"; }
stack_down_deferrable_ports() { :; }
ndt_port_residue() { :; }
teardown_in_flight() { return 1; }
curl() { return 1; }
git_lines() { :; }
port_open() { return 1; }
cmd_clean() { return 0; }
registry_clear_stale() { return 0; }
verify_p4() { echo "VERIFY_P4 pipe=${4:-<none>}"; return 0; }
'

_drive() {
    bash -c "source '$NDT' >/dev/null 2>&1
$1
$2
echo \"RC=\$?\"" 2>&1
}
drive() { _drive "$STUBS" "$1"; }
rc_of() { sed -n 's/^RC=//p' <<<"$1" | tail -1; }
q() { printf '%q' "$1"; }
reset_fix() {
    rm -f "$EVENTS" "$FIX/bmv2_count" "$FIX/fabric_hosts" "$FIX/topo_session" "$STACK_FAIL" \
          "$HB_PID" "$HB_JSON" "$FIX/p4_proxy/mininet/app_package_override" \
          "$FIX/.test_run/up.target" "$FIX/.test_run/host_count_override.pre-up" \
          "$FIX/.test_run/heartbeat.withheld"
    : > "$EVENTS"
    printf '4\n' > "$FIX/p4_proxy/mininet/host_count_override"
}
events() { cat "$EVENTS"; }
# 🔴 THE HELPER'S VERB, not the word: this fixture's own directory is named ndt-heartbeat-*, so
# every sudo line carries "heartbeat" in its path. (The first draft counted the word, and every
# negative cell read the fixture's name.)
hb_calls() { count_of 'ndtwin-lab heartbeat'; }
count_of() { local n; n="$(/usr/bin/grep -cF -- "$1" "$EVENTS" 2>/dev/null)"; [[ "$n" =~ ^[0-9]+$ ]] || n=0; printf '%s' "$n"; }
# line_of <text> -- the line number of its first occurrence in the event log, or 0.
line_of() { local n; n="$(/usr/bin/grep -nF -- "$1" "$EVENTS" | head -1 | cut -d: -f1)"; printf '%s' "${n:-0}"; }
before() { local a b; a="$(line_of "$1")"; b="$(line_of "$2")"; (( a > 0 && b > 0 && a < b )) && echo yes || echo "no ($1 at $a, $2 at $b)"; }

# =============================================================================================
section "1. a foreign package fabric starts the heartbeat -- after the fabric, before the proxy"
# =============================================================================================
reset_fix
OUT="$(drive "NDT_APP_DIR=$(q "$PKG_FOREIGN"); up_p4")"
check "🔴 the bring-up succeeds"                                 "0" "$(rc_of "$OUT")"
check "🔴 exactly one 'heartbeat start'"                         "1" "$(count_of 'ndtwin-lab heartbeat start')"
check "🔴 after topo-start"                                      "yes" "$(before 'topo-start' 'ndtwin-lab heartbeat start')"
check "🔴 before stack.sh starts the proxy"                      "yes" "$(before 'ndtwin-lab heartbeat start' 'stack up p4')"
has   "  the helper's answer is printed"                         "heartbeat started (pid 4242" "$OUT"
has   "  and ndt says what it is for"                            "heartbeat running" "$OUT"
check "  nothing was stopped on the way up"                      "0" "$(count_of 'ndtwin-lab heartbeat stop')"

# The same fabric already up (the reuse branch): start is asked again, and the helper's own
# "already running" is what makes that harmless -- ndt does not keep a second copy of that rule.
reset_fix
echo 4 > "$FIX/bmv2_count"; echo 4 > "$FIX/fabric_hosts"; : > "$FIX/topo_session"
OUT="$(drive "NDT_APP_DIR=$(q "$PKG_FOREIGN"); up_p4")"
check "  a reused fabric: rc 0"                                  "0" "$(rc_of "$OUT")"
has   "  (it did take the reuse branch)"                         "already up" "$OUT"
check "🔴 a reused foreign fabric asks for the heartbeat too"    "1" "$(count_of 'ndtwin-lab heartbeat start')"

# =============================================================================================
section "2. 🔴 NOT on NDTwin's own pipeline, NOT on the baseline"
# =============================================================================================
reset_fix
OUT="$(drive "NDT_APP_DIR=$(q "$PKG_NDTWIN"); up_p4")"
check "  a package on NDTwin's pipeline comes up"                "0" "$(rc_of "$OUT")"
has   "  (the pipeline kind was read as ndtwin)"                 "VERIFY_P4 pipe=ndtwin" "$OUT"
check "🔴 and never asks for a heartbeat (it has LLDP)"          "0" "$(hb_calls)"

reset_fix
OUT="$(drive 'up_p4 4')"
check "  the baseline fabric comes up"                           "0" "$(rc_of "$OUT")"
check "🔴 and never asks for a heartbeat"                        "0" "$(hb_calls)"

# =============================================================================================
section "2b. 🔴 an external control plane on its own pipeline: started, detect only (09-27)"
# =============================================================================================
# [Co-developed with claude code -- Adam] Was "NOT on an external plane" until 09-27. The helper
# is asked exactly as on any foreign fabric; what differs is what ndt says the heartbeat is for.
reset_fix
OUT="$(drive "NDT_APP_DIR=$(q "$PKG_EXTERNAL"); up_p4")"
check "  an external package comes up"                           "0" "$(rc_of "$OUT")"
has   "  (the pipeline kind was read as foreign)"                "VERIFY_P4 pipe=foreign:" "$OUT"
check "🔴 exactly one 'heartbeat start' on an external plane"    "1" "$(count_of 'ndtwin-lab heartbeat start')"
check "🔴 after topo-start, before the proxy, as anywhere"       "yes" "$(before 'ndtwin-lab heartbeat start' 'stack up p4')"
has   "🔴 and ndt says it detects only"                          "detect only: a cut link is told to the twin and nothing is rerouted" "$OUT"
hasnt "🔴 and not that it routes around"                         "routed around where NDTwin owns" "$OUT"

reset_fix
OUT="$(drive "NDT_APP_DIR=$(q "$PKG_FOREIGN"); up_p4")"
hasnt "🔴 a non-external foreign fabric is not called detect-only" "detect only" "$OUT"

# [Co-developed with claude code -- Adam] (09-28) When the heartbeat does not start on an external
# plane, the reason ndt names is the one the proxy serves there.
reset_fix
OUT="$(drive "export HB_START_RC=1; NDT_APP_DIR=$(q "$PKG_EXTERNAL"); up_p4")"
has   "🔴 a failed start on an external plane names external_control_plane" "the proxy reports reroute.reason external_control_plane" "$OUT"
hasnt "  and not the reason a foreign fabric serves"        "reroute.reason heartbeat_not_running." "$OUT"

# =============================================================================================
section "2c. 🔴 external: started ONLY when the drop check proves its program drops the frame (09-28)"
# =============================================================================================
# [Co-developed with claude code -- Adam] Default-safe on an external control plane. The check runs
# in the package pre-flight (before the machine is touched), and the heartbeat starts only on its rc
# 0 -- not dropped and could-not-tell both withhold it, and say why.
withheld() { cat "$FIX/.test_run/heartbeat.withheld" 2>/dev/null || echo "<no record>"; }
reset_fix
OUT="$(drive "NDT_APP_DIR=$(q "$PKG_EXTERNAL"); up_p4")"
check "🔴 the check ran once, on the package"                    "1" "$(count_of "hbcheck $PKG_EXTERNAL")"
check "🔴 before anything touched the machine"                   "yes" "$(before 'hbcheck ' 'topo-start')"
check "🔴 proven dropped: the heartbeat starts"                  "1" "$(count_of 'ndtwin-lab heartbeat start')"
has   "  the check's answer is said, in one line"             "heartbeat drop check: every program drops its frame (advanced_tunnel.json checked) -- the declared program's default actions only; entries, a pipeline or a default action its controller sets later are not covered (.test_run/logs/heartbeat_drop_check." "$OUT"
# [Co-developed with claude code -- Adam] One log per bring-up, named on the line (S-5).
hblog() { local f; f="$(sed -n -E 's/.*\((\.test_run\/logs\/heartbeat_drop_check\.[0-9TZ]+\.[0-9]+\.log)\).*/\1/p' <<<"$1" | head -1)"; printf '%s' "${f:+$FIX/$f}"; }
LOG1="$(hblog "$OUT")"
check "  and the whole of it is kept, in the log the line names"  "1" "$(/usr/bin/grep -cF 'DROPPED -- every injected frame was dropped' "${LOG1:-/nonexistent}" 2>/dev/null || echo 0)"
check "  and nothing is recorded as withheld"                    "<no record>" "$(withheld)"

reset_fix
OUT="$(drive "export HB_CHECK_STUB_RC=1; NDT_APP_DIR=$(q "$PKG_EXTERNAL"); up_p4")"
check "🔴 NOT dropped: the bring-up still succeeds"              "0" "$(rc_of "$OUT")"
check "🔴 and the heartbeat is NOT started"                      "0" "$(count_of 'ndtwin-lab heartbeat start')"
has   "🔴 saying so"                                             "heartbeat NOT started on this external control plane" "$OUT"
has   "  with the check's own reason"                            "PUNTED to the CPU port 255" "$OUT"
check "  the proxy and kernel were still started"                "1" "$(count_of 'stack up p4')"
has   "🔴 and the record names it for 'ndt status'"              "PUNTED to the CPU port 255" "$(withheld)"

reset_fix
OUT="$(drive "export HB_CHECK_STUB_RC=2; NDT_APP_DIR=$(q "$PKG_EXTERNAL"); up_p4")"
check "🔴 could not tell: NOT started either (unknown is not a drop)" "0" "$(count_of 'ndtwin-lab heartbeat start')"
LOG2="$(hblog "$OUT")"
check "🔴 a second bring-up keeps its own log: the first one's is still there" "1" "$(/usr/bin/grep -cF 'DROPPED -- every injected frame was dropped' "${LOG1:-/nonexistent}" 2>/dev/null || echo 0)"
check "  and this one's says what this check said"           "1" "$(/usr/bin/grep -cF 'UNKNOWN -- the switch exited' "${LOG2:-/nonexistent}" 2>/dev/null || echo 0)"
check "  in another file"                                    "yes" "$([[ -n "$LOG1" && -n "$LOG2" && "$LOG1" != "$LOG2" ]] && echo yes || echo "no ($LOG1 / $LOG2)")"
has   "  saying it could not tell"                               "heartbeat drop check could not tell (rc 2)" "$OUT"
has   "  and why"                                                "the switch exited before the check finished" "$(withheld)"

reset_fix
OUT="$(drive "heartbeat_up_step foreign:1 external")"
check "🔴 a check that never ran is not proof: NOT started"      "0" "$(count_of 'ndtwin-lab heartbeat start')"
has   "  saying so"                                              "the drop check did not run" "$OUT"

reset_fix
OUT="$(drive "NDT_APP_DIR=$(q "$PKG_FOREIGN"); up_p4")"
check "🔴 a foreign fabric that is not external: no check"       "0" "$(count_of 'hbcheck ')"
check "  and its heartbeat starts as before"                     "1" "$(count_of 'ndtwin-lab heartbeat start')"
reset_fix
OUT="$(drive "NDT_APP_DIR=$(q "$PKG_NDTWIN"); up_p4")"
check "  NDTwin's own pipeline: no check either"                 "0" "$(count_of 'hbcheck ')"

# The record is the last bring-up's: a later bring-up that starts it clears it, and so does down.
reset_fix
printf 'withheld 1 an older reason\n' > "$FIX/.test_run/heartbeat.withheld"
OUT="$(drive "NDT_APP_DIR=$(q "$PKG_EXTERNAL"); up_p4")"
check "🔴 a later bring-up that starts it clears the record"     "<no record>" "$(withheld)"
printf 'withheld 1 an older reason\n' > "$FIX/.test_run/heartbeat.withheld"
OUT="$(NDT_OWNER=t drive 'cmd_down')"
check "🔴 'ndt down' clears it with the fabric"                   "<no record>" "$(withheld)"

# =============================================================================================
section "3. 🔴 a heartbeat that does not start does not fail the bring-up"
# =============================================================================================
reset_fix
OUT="$(drive "export HB_START_RC=1; NDT_APP_DIR=$(q "$PKG_FOREIGN"); up_p4")"
check "🔴 rc 0 -- the fabric IS up"                              "0" "$(rc_of "$OUT")"
check "  the proxy and kernel were still started"                "1" "$(count_of 'stack up p4')"
has   "🔴 and it says detection is off"                          "heartbeat did NOT start (rc 1)" "$OUT"
has   "  with the helper's reason"                               "refusing to start: no fabric is running" "$OUT"
check "  and no rollback happened"                               "0" "$(count_of 'topo-stop')"

reset_fix
OUT="$(drive "export HB_START_RC=3; NDT_APP_DIR=$(q "$PKG_FOREIGN"); up_p4")"
check "  rc 3 (no inter-switch link): rc 0"                      "0" "$(rc_of "$OUT")"
has   "  said as what it is, in ndt's own words"                 "nothing to watch -- this fabric has no inter-switch link" "$OUT"
hasnt "🔴 and not as a failure"                                  "did NOT start" "$OUT"

# =============================================================================================
section "4. 🔴 'ndt down' stops it before the topology, and a stop that fails is a failed teardown"
# =============================================================================================
reset_fix
echo 4242 > "$HB_PID"
OUT="$(NDT_OWNER=t drive 'cmd_down')"
check "  the teardown succeeds"                                  "0" "$(rc_of "$OUT")"
check "🔴 one 'heartbeat stop'"                                  "1" "$(count_of 'ndtwin-lab heartbeat stop')"
check "🔴 before topo-stop"                                      "yes" "$(before 'ndtwin-lab heartbeat stop' 'topo-stop')"
check "  after stack.sh down (the proxy reading it is gone first)" "yes" "$(before 'stack down' 'ndtwin-lab heartbeat stop')"
has   "  the helper's stop answer is printed"                    "heartbeat stopped (pid 4242)" "$OUT"

reset_fix
OUT="$(NDT_OWNER=t drive 'cmd_down')"
check "🔴 no pidfile: the helper is not asked at all"            "0" "$(hb_calls)"
check "  and the teardown's own two sudo calls are the only ones" "2" "$(count_of 'sudo ')"

reset_fix
echo 4242 > "$HB_PID"
OUT="$(NDT_OWNER=t drive 'export HB_STOP_RC=1; cmd_down')"
check "🔴 a stop that failed: rc 1"                              "1" "$(rc_of "$OUT")"
has   "  it says so"                                             "heartbeat stop exited 1" "$OUT"
has   "🔴 and the claim note says what was not verified"         "unverified=[the heartbeat daemon" "$OUT"
check "  and the teardown still went on to the topology"         "1" "$(count_of 'topo-stop')"

# =============================================================================================
section "5. 🔴 a rollback stops it, and so does replacing a running topology"
# =============================================================================================
reset_fix
: > "$STACK_FAIL"
OUT="$(drive "NDT_APP_DIR=$(q "$PKG_FOREIGN"); up_p4")"
check "  a proxy that never came up: rc 1"                       "1" "$(rc_of "$OUT")"
check "🔴 the rollback stopped the heartbeat"                    "1" "$(count_of 'ndtwin-lab heartbeat stop')"
check "🔴 before it stopped the topology"                        "yes" "$(before 'ndtwin-lab heartbeat stop' 'topo-stop')"
check "  and after the stack"                                    "yes" "$(before 'stack down' 'ndtwin-lab heartbeat stop')"

# A running topology of the wrong size is replaced: its heartbeat goes first, or the new
# bring-up's `start` answers "already running" for the OLD fabric's daemon, which then exits
# when its fabric disappears and leaves the new one with none.
reset_fix
echo 4 > "$FIX/bmv2_count"; echo 2 > "$FIX/fabric_hosts"; : > "$FIX/topo_session"
echo 4242 > "$HB_PID"
OUT="$(drive "NDT_APP_DIR=$(q "$PKG_FOREIGN"); up_p4")"
check "  the replacement comes up"                               "0" "$(rc_of "$OUT")"
check "🔴 the old heartbeat was stopped before the old topology" "yes" "$(before 'ndtwin-lab heartbeat stop' 'topo-stop')"
check "  and a new one started after the new topology"           "yes" "$(before 'topo-start' 'ndtwin-lab heartbeat start')"

# =============================================================================================
section "6. 'ndt status' shows it, from the report file (no sudo)"
# =============================================================================================
report() {   # report <status> <written seconds ago> [forwarded_to_hosts] [period]
    python3 - "$HB_JSON" "$1" "$2" "${3:-0}" "${4:-5}" <<'PY'
import json, sys, time
path, status, ago, hosts, period = sys.argv[1], sys.argv[2], float(sys.argv[3]), int(sys.argv[4]), float(sys.argv[5])
now = time.time()
json.dump({"format": 1, "source": "heartbeat", "status": status, "pid": 4242,
           "session": "7cdb12ddde5e2a2c", "period_s": period,
           "stop_reason": None if status == "running" else "stopped by SIGTERM",
           "written_wall": now - ago, "started_wall": now - 600,
           "directions": [{"id": i} for i in range(8)],
           "side_effects": {"forwarded_to_hosts": hosts, "forwarded_between_switches": 0,
                            "misdelivered": 0, "foreign_frames": 0}}, open(path, "w"))
PY
}
row() { drive 'heartbeat_row' | /usr/bin/grep -v '^RC='; }

reset_fix
check "  no report at all"                                       "no report" "$(row | /usr/bin/grep -oF 'no report')"
report running 1.5
has   "🔴 a fresh running report reads running, with its pid"    "running (pid 4242" "$(row)"
has   "  and its directions"                                     "8 direction(s)" "$(row)"
report running 40
has   "🔴 a running report nobody rewrote reads STALE"           "STALE" "$(row)"
report stopped 3600
has   "  a stopped report reads stopped, with why"               "stopped (stopped by SIGTERM)" "$(row)"
report running 1 2
has   "🔴 a frame that reached a host is named"                  "2 heartbeat frame(s) reached a host" "$(row)"
printf '{not json' > "$HB_JSON"
has   "  an unreadable report says so"                           "unreadable" "$(row)"
# [Co-developed with claude code -- Adam] (09-28) A withheld heartbeat is said under the row:
# the report above it can be an older run's.
printf 'withheld %s port 2: PUNTED to the CPU port 255\n' "$(date +%s)" > "$FIX/.test_run/heartbeat.withheld"
has   "🔴 a heartbeat the last bring-up withheld is said, with why" "NOT started by the last 'ndt up'" "$(row)"
has   "  and why"                                                "PUNTED to the CPU port 255" "$(row)"
rm -f "$FIX/.test_run/heartbeat.withheld"
hasnt "  and not when there is no record"                        "NOT started by the last" "$(row)"
check "🔴 reading it needs no sudo"                              "0" "$(count_of 'sudo')"

# The wiring: cmd_status prints that row in its `running` block.
STATUS_STUBS='
claim_line() { echo none; }; claim_prev_row() { :; }; claim_override_row() { :; }
lab_version_report() { :; }; lab_version_problem() { :; }; up_target_field() { :; }
last_kernel_plane() { :; }; kernel_exit_field() { :; }; host_count() { echo 4; }
topo_for_hosts() { echo setting/StaticNetworkTopologyP4_10Switches_4Hosts.json; }
live_dataplane_kind() { echo p4; }; source_ahead_of_build() { return 1; }
ovs_bridge_count() { echo 0; }; ovs_daemon_running() { return 1; }; lock_probe() { echo free; }
netem_count() { echo 0; }; ndt_sudo_report() { return 0; }; ndt_sudo_rows() { echo one-row; }
http_get_graph() { :; }; http_get_flow_entries() { echo "[]"; }; verify_p4_graph() { :; }
check_up_target() { return 0; }; UP_TARGET_PROBLEMS=(); app_pidfile_stale_row() { :; }
stack_pidfile_row() { STACK_PIDFILE_PROBLEMS=(); }; status_residue_row() { STATUS_RESIDUE_PROBLEMS=(); }
heartbeat_row() { echo "HEARTBEAT-ROW-SENTINEL"; }
'
OUT="$(_drive "$STUBS$STATUS_STUBS" 'cmd_status')"
has   "🔴 cmd_status prints the heartbeat row"                   "HEARTBEAT-ROW-SENTINEL" "$OUT"

# =============================================================================================
section "7. the paths are the root helper's own"
# =============================================================================================
# The daemon's own definition: its RUN_DIR, and the one tuple naming the three files in it
# (the helper's embedded program, `run_files`). The bash half's HB_RUN_DIR is the helper's own
# business to keep equal; this pins what the daemon WRITES.
helper_dir="$(sed -n 's/^RUN_DIR = "\(.*\)"$/\1/p' "$HELPER")"
files_line="$(/usr/bin/grep -F '"heartbeat.lock"' "$HELPER" | head -1)"
ndt_pid="$(sed -n 's/^HB_PIDFILE=//p' "$NDT")"
ndt_rep="$(sed -n 's/^HB_REPORT=//p' "$NDT")"
check "🔴 ndt's pidfile is the helper's HB_PIDFILE"              "$helper_dir/heartbeat.pid" "$ndt_pid"
has   "  (which the helper spells that way)"                     '"heartbeat.pid"' "$files_line"
check "🔴 ndt's report is the file the helper's daemon writes"   "$helper_dir/heartbeat.json" "$ndt_rep"
has   "  (which the helper names that way)"                      '"heartbeat.json"' "$files_line"

echo
echo "Ran $((PASS+FAIL)) checks, $FAIL failed"
[[ "$FAIL" -eq 0 ]] || exit 1
