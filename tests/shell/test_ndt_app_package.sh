#!/usr/bin/env bash
#
# `ndt up p4 --app <dir>` and the app-package knob's whole life, driven OFFLINE.
#
# [Co-developed with claude code -- Adam]
#
# WHAT THIS IS. p4_proxy/mininet/app_package_override decides which fabric the next `ndt up
# p4`, the next hand-run p4_testbed_topo.py and the next proxy build. `ndt` is its only writer, so
# every one of its states -- written, cleared, refused, and the present-but-empty one that makes the
# proxy refuse to start -- is reachable only through this command, and none of them can be measured
# on the night grid: they all need a lab.
#
# So the file is driven the way tests/shell/test_ndt_down_claim_guard.sh drives the teardown
# guard: `ndt` returns early when sourced, the functions are then called directly, and every
# reading that would describe THIS machine is answered from a fixture. Nothing here reaches
# root, a port, Mininet or the real lab.
#
# 🔴 WHAT MUST NOT HAPPEN IS HALF THE SUBJECT, twice over:
#   * a REFUSED bring-up must not have moved the knob. `ndt up p4 --app <bad package>` that
#     wrote the file on its way to saying no is the FIXED-ISSUES G-47 defect (a refusal quoting a state
#     only the refusal had created) with a different file in it, so every refusal cell asserts
#     the knob is byte-identical to what it was AND that stack.sh and sudo were never reached.
#   * a knob must never be left PRESENT AND EMPTY. app_package.read_knob refuses that state
#     outright -- it is a half-finished write, not a default -- so the write path
#     is asserted to leave a directive line, and the clear path to leave no file.
#
# 🔴 THE CONTROL that keeps the two above from being sentences the harness always says: the
# proceeding cell asserts the numbers POSITIVELY (`sudo=<n> stack=1`), so a mis-spelled log
# path could not make every "nothing was touched" cell pass over a guard somebody deleted.
#
# Run:  bash tests/shell/test_ndt_app_package.sh
# Env:  NDT_UNDER_TEST=<path>   (tests/shell/mutate_ndt_app_package.sh points it at a copy)
# Exit: 0 every check passed, 1 some check failed
set -uo pipefail
export NO_COLOR=1
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NDT="${NDT_UNDER_TEST:-$HERE/../../tools/test_workflow/ndt}"
REAL_REPO="$(cd "$HERE/../.." && pwd)"
#: stack.sh's own seam, the same shape NDT_UNDER_TEST is: section 18 evaluates the production
#: START_BG_IDENTITY assignment out of this file, and its mutation gate points it at a copy.
STACK="${STACK_UNDER_TEST:-$REAL_REPO/tools/test_workflow/stack.sh}"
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

FIX="$(mktemp -d "${TMPDIR:-/tmp}/ndt-app-pkg-XXXXXX")"
trap 'rm -rf "$FIX"' EXIT INT TERM
mkdir -p "$FIX/.test_run/pids" "$FIX/.test_run/logs" "$FIX/tools/test_workflow" \
         "$FIX/p4_proxy/mininet" "$FIX/setting" "$FIX/etc"
echo '{"switches":[{"dpid":1}]}' > "$FIX/manifest.json"
# The real 4-host model, so the NO-package cells reach the same code the package cells do:
# without it topo_for_hosts's glob branch finds nothing in an empty setting/ and `up_p4 4`
# refuses one screen above the knob, which is the line those cells are about.
cp "$REAL_REPO/setting/StaticNetworkTopologyP4_10Switches_4Hosts.json" "$FIX/setting/" 2>/dev/null
printf 'helper\n' > "$FIX/installed-ndtwin-lab"
KNOB="$FIX/p4_proxy/mininet/app_package_override"

# --- two package fixtures ---------------------------------------------------------------
#
# 🔴 SHAPED LIKE THE REAL ONES AND NOT COPIES OF THEM. The converter's output lives outside
# version control (.test_run/packages/), so a test that read it would be green or absent depending
# on whether somebody had run convert.py that day. What `ndt` reads out of a package is exactly
# three things -- ndtwin/topology.json's host and switch counts, its host addresses, and
# package.json's control_plane.mode -- so those are what these carry, at the two shapes that matter:
# FOUR hosts on FOUR switches under NDTwin's own control plane, and THREE hosts on THREE switches
# under an external one. Three is not a multiple of four, which is the number host_count_buildable
# refuses and the reason exercises/p4runtime needs the package layout to be exempt from it.
mkpkg() {   # mkpkg <dir> <mode> <n-hosts> <n-switches> [<pipeline stem for s1>]
    local d="$1" mode="$2" nh="$3" ns="$4" pipe="${5:-}"
    mkdir -p "$d/ndtwin"
    [[ -n "$pipe" ]] && { mkdir -p "$d/build"; : > "$d/build/$pipe.p4.p4info.txtpb"; echo '{}' > "$d/build/$pipe.json"; }
    python3 - "$d" "$mode" "$nh" "$ns" "$pipe" <<'PY'
import json, os, sys
d, mode, nh, ns = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
pipe = sys.argv[5] if len(sys.argv) > 5 else ""
nodes, edges, hosts = [], [], {}
for i in range(1, ns + 1):
    nodes.append({"device_name": "s%d" % i, "bridge_name": "s%d" % i, "dpid": i,
                  "vertex_type": 0, "device_layer": 2, "ip": ["192.168.123.%d" % (10 + i)],
                  "mac": 0, "ecmp_groups": []})
for i in range(1, nh + 1):
    ip = "10.0.%d.%d" % (i, i)
    nodes.append({"device_name": "h%d" % i, "dpid": 0, "vertex_type": 1,
                  "device_layer": 3, "ip": [ip], "mac": i})
    # 🔴 topo_from_json.mac_str(i, "hN")'s own answer, not a second formula:
    # app_package.load refuses a package whose hosts.hN.mac differs from the model's
    # (static ARP written from one and resolved against the other drops every frame for
    # that host), so a fixture with a prettier MAC is a fixture no reader of this package
    # can load -- which section 14 would then read as "unreadable" for a package that is
    # fine.
    hosts["h%d" % i] = {"ip": ip, "prefix_len": 24,
                        "mac": ":".join("%02x" % ((i >> sh) & 0xFF)
                                        for sh in (40, 32, 24, 16, 8, 0)),
                        "commands": []}
    sw = (i - 1) % ns + 1
    port = (i - 1) // ns + 1            # hosts sharing a switch get their own ports
    edges.append({"src_dpid": 0, "src_interface": 1, "dst_dpid": sw, "dst_interface": port})
    edges.append({"src_dpid": sw, "src_interface": port, "dst_dpid": 0, "dst_interface": 1})
# [Co-developed with claude code -- Adam] The switches are cabled in a chain (ports 100/101):
# app_package.load reads the cabling now, and several switches with no cable between them are a
# fabric of islands, which the reader refuses. This test is about what `ndt` reads out of the
# package, not about its wiring, so the cabling is the plainest one that loads.
for s_dpid in range(1, ns):
    edges.append({"src_dpid": s_dpid, "src_interface": 100, "dst_dpid": s_dpid + 1,
                  "dst_interface": 101})
    edges.append({"src_dpid": s_dpid + 1, "src_interface": 101, "dst_dpid": s_dpid,
                  "dst_interface": 100})
json.dump({"nodes": nodes, "edges": edges, "links": []},
          open(os.path.join(d, "ndtwin", "topology.json"), "w"), indent=2, sort_keys=True)
json.dump({"format": 1, "name": os.path.basename(d), "topology": "ndtwin/topology.json",
           "hosts": hosts,
           "switches": {str(i): {"name": "s%d" % i,
                                 "pipeline": ({"p4info": "build/%s.p4.p4info.txtpb" % pipe,
                                               "bmv2_json": "build/%s.json" % pipe}
                                              if (pipe and i == 1) else None),
                                 "entries": None} for i in range(1, ns + 1)},
           "control_plane": {"mode": mode, "election_id": [0, 65535],
                             "grpc_base": 30050, "device_id": "dpid"},
           "bmv2": {"cpu_port": 255}, "links": []},
          open(os.path.join(d, "package.json"), "w"), indent=2, sort_keys=True)
PY
}
PKG_OK="$FIX/packages/four"        ; mkpkg "$PKG_OK" ndtwin   4 4
PKG_EXT="$FIX/packages/three-ext"  ; mkpkg "$PKG_EXT" external 3 3
PKG_BAD="$FIX/packages/redflag"    ; mkpkg "$PKG_BAD" ndtwin   4 4
# A package that puts somebody else's program on s1 and leaves s2-s4 on NDTwin's. exercises/firewall
# is the shipped shape of exactly this.
PKG_FOREIGN="$FIX/packages/foreign"; mkpkg "$PKG_FOREIGN" ndtwin 4 4 firewall
# [Co-developed with claude code -- Adam] An external control plane on its OWN pipeline --
# exercises/p4runtime's shape, the 3 external arms of live-p1/06.
PKG_EXT_OWN="$FIX/packages/three-ext-own"; mkpkg "$PKG_EXT_OWN" external 3 3 advanced_tunnel
# A package directory whose manifest cannot be read at all. `unreadable` is its own answer and
# is NOT `ndtwin`: rendering an unparsable package as the default pipeline is the silent
# substitution this feature exists to remove.
PKG_UNREADABLE="$FIX/packages/unreadable"; mkdir -p "$PKG_UNREADABLE"
printf 'this is not json\n' > "$PKG_UNREADABLE/package.json"

# 🔴 THE REAL LOADER, over the fixture's paths. app_pipeline_kind answers with
# Package.pipeline_is_ndtwin and imports it from $REPO/p4_proxy/mininet -- which under these stubs
# is $FIX -- so the three modules that answer the question are symlinked in. A stand-in for them
# would be this suite deciding the answer it is checking. link_telemetry.py is in the list because
# `ndt`'s link_emitter_row asks its own read_manifest and process_is_the_emitter about the
# manifest's shape instead of guessing a key. It imports app_package and topo_from_json from beside
# itself, which are here.
for m in app_package.py topo_from_json.py grpc_ports.py link_telemetry.py; do
    ln -sf "$REAL_REPO/p4_proxy/mininet/$m" "$FIX/p4_proxy/mininet/$m"
done

# A recording fake stack.sh. Its log is the evidence for "nothing was built". `2/3` is what
# up_ovs waits for on its stdout before it will go on; $STACK_FAIL switches it to the failing
# half, which is what section 12 drives.
cat > "$FIX/stack.sh" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STACK_LOG"
printf 'TOPO_P4=%s\n' "${TOPO_P4:-}" >> "$STACK_LOG"
if [[ -e "$STACK_FAIL" ]]; then
    echo "  proxy did not open :8081; see .test_run/logs/p4_proxy.log"
    exit 1
fi
echo "[2/3] data plane (Mininet, needs sudo)"
# [Co-developed with claude code -- Adam] The real `stack.sh up` reads one line at its Mininet prompt; `ndt` feeds it (through a pipe for p4,
# once it has seen [2/3] for ovs), so the fake reads it on `up` and only there: no other verb has a stdin that anyone feeds.
[[ "${1:-}" == up ]] && { read -r _ || true; }
echo "started p4_proxy"
echo "started kernel"
exit 0
FAKE
chmod +x "$FIX/stack.sh"
export STACK_FAIL="$FIX/stack-must-fail"

# The OVS-plane model up_ovs's topo_for_hosts globs for. Same shape as the P4 one -- what that
# reader counts is hosts -- but under the OVS family name, because mixing the two families is
# the mistake topo_for_hosts exists to prevent.
cp "$REAL_REPO/setting/StaticNetworkTopologyP4_10Switches_4Hosts.json" \
   "$FIX/setting/StaticNetworkTopologyOVS_10Switches_4Hosts.json" 2>/dev/null

# --- the pre-flight stand-in --------------------------------------------------------------
#
# tools/p4_exercise/preflight.py needs protobuf, which only the proxy's venv has; a suite that
# required it would be a suite that skips on any machine without the venv built, and a skipped
# gate cell is a survivor. So `ndt` is pointed at a stand-in through the two seams it already
# has (P4_PROXY_PY, NDT_APP_PREFLIGHT) and the stand-in's verdict is switched by a file.
# Section 9 asserts separately that the DEFAULTS behind those seams are the real interpreter
# and the real tool, which is the only part of this a stand-in cannot say.
cat > "$FIX/fakepy" <<'FAKE'
#!/usr/bin/env bash
exec bash "$@"
FAKE
chmod +x "$FIX/fakepy"
cat > "$FIX/preflight.sh" <<'FAKE'
#!/usr/bin/env bash
echo "pre-flight: $1"
[[ "${2:-}" == --no-role-suggestion ]] && echo "pre-flight: role suggestion off"
if [[ -e "$PREFLIGHT_FAIL" ]]; then
    echo "  FAIL  entries match p4info         16 problem(s); first: s1 entry 1 is TERNARY"
    echo "FAIL -- 1 check(s) failed; do NOT bring this package up"
    exit 1
fi
echo "  PASS  format                       1"
echo "PASS -- every check passed"
exit 0
FAKE
chmod +x "$FIX/preflight.sh"
export PREFLIGHT_FAIL="$FIX/preflight-must-fail"

# --- the seam -------------------------------------------------------------------------------
# Everything that would describe THIS machine is replaced. The app knob readers and writers,
# set_host_count, up_p4's --app block, verify_p4, cmd_down's and cmd_clean's clear, the status
# row and up_take_app_flag are left REAL -- they are the subject.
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
# [Co-developed with claude code -- Adam] The heartbeat pidfile and report are fixture paths (never
# present), so a heartbeat running on this machine cannot add a `heartbeat stop` to a teardown cell
# or a row to a status cell.
HB_PIDFILE="'"$FIX"'/run/heartbeat.pid"; HB_REPORT="'"$FIX"'/run/heartbeat.json"
export STACK_LOG="'"$FIX"'/stack.log"
export P4_PROXY_PY="'"$FIX"'/fakepy"
export NDT_APP_PREFLIGHT="'"$FIX"'/preflight.sh"
export NDT_PROXY_LOG="'"$FIX"'/.test_run/logs/p4_proxy.log"
export NDT_TOPO_LOG="'"$FIX"'/.test_run/logs/topo.log"
sudo() {
    printf "sudo %s\n" "$*" >> "'"$FIX"'/sudo.log"
    case "$*" in *topo-start*) echo 99 > "'"$FIX"'/bmv2_count" ;; esac
    return 0
}
sleep() { :; }
bmv2_count() { cat "'"$FIX"'/bmv2_count" 2>/dev/null || echo 0; }
mn_count() { echo 0; }
fabric_host_count() { echo 0; }
topo_session() { return 1; }
foreign_claim() { :; }
in_flight() { :; }
guard_no_live_ovs() { return 0; }
stale_pipeline() { return 1; }
preflight() { return 0; }
hb_drop_check_run() { echo "heartbeat drop check (stub): DROPPED"; return 0; }
claim_note_up() { :; }
bmv2_binary() { echo "simple_switch_grpc (stub)"; }
sample_rate() { echo 256; }
rate_label() { echo "1/256"; }
wait_reaped() { return 0; }
app_probe() { APP_STATE=not-running; APP_LIVE_PIDS=(); }
mark_teardown_start() { return 0; }
mark_teardown_end() { return 0; }
lab_subject() { :; }
stack_down_deferrable_ports() { :; }
ndt_port_residue() { :; }
teardown_in_flight() { return 1; }
curl() { return 1; }
git_lines() { :; }
port_open() { return 1; }
# 🔴 THE LINK-TELEMETRY MANIFEST IS A FIXTURE PATH, NOT /tmp. It describes a RUNNING fabric
# and a suite that read the real one would be green or red depending on whether somebody had a
# fabric up on this laptop -- and the cmd_down cells would report a live emitter belonging to
# somebody else as residue of the teardown under test. (No apostrophes in this block: it lives
# inside a single-quoted stub set.)
LINK_TELEMETRY_MANIFEST="'"$FIX"'/ndtwin_link_telemetry.json"
'

# verify_p4 is stubbed for every `up_p4` cell -- what those measure is what reaches it -- and
# left REAL for section 10, which is about the function itself. Two stub sets rather than one
# with an `unset -f`, because unsetting a function does not bring the original back.
STUBS_V="$STUBS"
STUBS="$STUBS"'
verify_p4() { echo "VERIFY_P4 topo=$1 want_paths=$2 mode=${3:-<none>} pipe=${4:-<none>}"; return 0; }
'

_drive() {   # _drive <stub-set> <shell-code> -> its output plus a trailing RC=<n>
    bash -c "source '$NDT' >/dev/null 2>&1
$1
$2
echo \"RC=\$?\"" 2>&1
}
# 🔴 EVERY variable a cell wants `ndt` to see goes INSIDE the driven code, never in front of
# `drive`. `ndt` initialises NDT_APP_DIR="" at source time (it has to, under set -u), so a
# value exported from out here would be wiped by the source and every --app cell would have
# silently measured the no-package branch -- which is exactly what the first draft of this file
# did: 43 red cells, none of them about `ndt`.
drive()   { _drive "$STUBS"   "$1"; }
drive_v() { _drive "$STUBS_V" "$1"; }
rc_of() { sed -n 's/^RC=//p' <<<"$1" | tail -1; }
q() { printf '%q' "$1"; }

reset_fix() {
    rm -f "$FIX/sudo.log" "$FIX/stack.log" "$FIX/bmv2_count" "$PREFLIGHT_FAIL" "$STACK_FAIL" \
          "$KNOB" "$FIX/.test_run/up.target" "$FIX/.test_run/up.unfinished" "$FIX/.test_run/host_count_override.pre-up" \
          "$FIX/.test_run/logs/p4_proxy.log" "$FIX/.test_run/logs/topo.log"
    : > "$FIX/sudo.log"; : > "$FIX/stack.log"
    printf '4\n' > "$FIX/p4_proxy/mininet/host_count_override"
}
count_lines() {
    local n; n="$(/usr/bin/grep -c . "$1" 2>/dev/null)"
    [[ "$n" =~ ^[0-9]+$ ]] || n=0
    printf '%s' "$n"
}
# 🔴 `grep -c .` exits 1 when the count is 0, so `|| echo 0` appends a SECOND zero rather
# than supplying a missing one. count_lines is the shape that does not; this counts stack.sh
# invocations through the same reader. (The note is tests/shell/test_ndt_down_claim_guard.sh's,
# and this file reproduced the bug before reading it.)
stack_ups() {
    local n; n="$(/usr/bin/grep -c '^up p4' "$FIX/stack.log" 2>/dev/null)"
    [[ "$n" =~ ^[0-9]+$ ]] || n=0
    printf '%s' "$n"
}
touched() { printf 'sudo=%s stack=%s' "$(count_lines "$FIX/sudo.log")" "$(stack_ups)"; }
knob_state() {   # absent | empty | <the directory it names>
    [[ -e "$KNOB" ]] || { echo absent; return; }
    local line
    while read -r line; do
        line="${line#"${line%%[![:space:]]*}"}"
        [[ -z "$line" || "$line" == \#* ]] && continue
        printf '%s' "$line"; return
    done < "$KNOB"
    echo empty
}

# =============================================================================================
section "1. --app writes the knob, and writes it the way the proxy's reader demands"
# =============================================================================================
reset_fix
OUT="$(drive "NDT_APP_DIR=$(q "$PKG_OK"); up_p4")"
check "🔴 a package that passes pre-flight comes up"      "0" "$(rc_of "$OUT")"
check "🔴 and the knob names it"                          "$PKG_OK" "$(knob_state)"
has   "  the write is announced"                          "app package set: $PKG_OK" "$OUT"
has   "  the pre-flight table is printed"                 "PASS -- every check passed" "$OUT"
has   "  the banner names the package and its mode"       "app package  $PKG_OK (mode ndtwin, 4 switch(es))" "$OUT"
# 🔴 ABSOLUTE, and the knob's reader refuses anything else: the proxy is started from p4_proxy/
# and the topology script from anywhere, so a relative line would name two directories.
check "🔴 the line is absolute"                           "1" \
      "$(/usr/bin/grep -c '^/' <<<"$(knob_state)")"
has   "  and it carries the note saying who wrote it"     "# written by ndt up p4 --app at" "$(cat "$KNOB")"
check "  the note is a comment, so the reader skips it"   "2" "$(/usr/bin/grep -c . "$KNOB")"

# The model decides the size. Not the command line, and not the value the knob happened to
# hold: `hosts` is what record_up_target writes and what every check downstream compares to.
check "🔴 host_count_override became the MODEL's host count" "4" \
      "$(sed -n '1p' "$FIX/p4_proxy/mininet/host_count_override")"
has   "  the kernel is handed the package's model"        "TOPO_P4=$PKG_OK/ndtwin/topology.json" "$(cat "$FIX/stack.log")"
has   "  and so is verify_p4"                             "VERIFY_P4 topo=$PKG_OK/ndtwin/topology.json" "$OUT"
has   "  which is told the control-plane mode"            "mode=ndtwin" "$OUT"
# 🔴 THE INSTRUMENT'S OWN CONTROL. Every refusal cell below rests on touched() reading
# `sudo=0 stack=0`, and a touched() that could only ever say that -- a mis-spelled log path, a
# counter that lost its input -- would make all of them pass over a guard somebody had deleted.
# The numbers are what a bring-up that really ran reaches: one `sudo -n $LAB topo-start`, one
# `stack.sh up p4`.
check "🔴 and the machine WAS reached -- the instrument can read non-zero" "sudo=1 stack=1" "$(touched)"

# =============================================================================================
section "2. 🔴 three hosts: the layout rule a package replaces"
# =============================================================================================
# exercises/p4runtime is three hosts on three switches. host_count_buildable refuses 3 -- and
# it is right to, for ntg_bmv2_topo.py's four-way splitter, which is the layout a package does
# not use. A package names every host and the port it hangs off.
reset_fix
OUT="$(drive "NDT_APP_DIR=$(q "$PKG_EXT"); up_p4")"
check "🔴 a three-host package is built, not refused"     "0" "$(rc_of "$OUT")"
check "  and the knob names it"                           "$PKG_EXT" "$(knob_state)"
check "🔴 host_count_override is 3, which the splitter rule forbids" "3" \
      "$(sed -n '1p' "$FIX/p4_proxy/mininet/host_count_override")"
has   "  the switch count came from the model too"        "(mode external, 3 switch(es))" "$OUT"
has   "  and the mode reached verify_p4"                  "mode=external" "$OUT"
# The control for that exemption: the splitter path still refuses 3, or the rule would have
# been deleted rather than scoped.
printf '4\n' > "$FIX/p4_proxy/mininet/host_count_override"
OUT="$(drive 'set_host_count 3')"
check "🔴 the SPLITTER path still refuses 3"              "1" "$(rc_of "$OUT")"
has   "  naming the rule"                                 "host count must be a multiple of 4" "$OUT"
printf '4\n' > "$FIX/p4_proxy/mininet/host_count_override"
OUT="$(drive 'set_host_count 3 package')"
check "  and the package path takes it"                   "0" "$(rc_of "$OUT")"

# =============================================================================================
section "3. 🔴 a pre-flight FAIL refuses, and moves nothing"
# =============================================================================================
reset_fix
: > "$PREFLIGHT_FAIL"
OUT="$(drive "NDT_APP_DIR=$(q "$PKG_BAD"); up_p4")"
check "🔴 rc 5 -- a GUARD REFUSED and nothing was built"  "5" "$(rc_of "$OUT")"
has   "  it says so"                                      "refusing to build: the app package did not pass pre-flight" "$OUT"
has   "🔴 and the table is printed VERBATIM"              "FAIL  entries match p4info         16 problem(s); first: s1 entry 1 is TERNARY" "$OUT"
has   "  with the tool's own verdict line"                "FAIL -- 1 check(s) failed; do NOT bring this package up" "$OUT"
check "🔴 the knob was NOT written"                       "absent" "$(knob_state)"
has   "  and the refusal SAYS the knob is unchanged"      "is UNCHANGED at absent" "$OUT"
check "🔴 host_count_override was not moved either"       "4" \
      "$(sed -n '1p' "$FIX/p4_proxy/mininet/host_count_override")"
check "🔴 NOTHING on the machine was reached"             "sudo=0 stack=0" "$(touched)"
check "  and no up.target was recorded"                   "0" \
      "$([[ -e "$FIX/.test_run/up.target" ]] && echo 1 || echo 0)"
rm -f "$PREFLIGHT_FAIL"

# A directory that is not a package at all: refused before pre-flight is even reached, because
# the model file is what the kernel is handed and what the fabric is built from.
reset_fix
mkdir -p "$FIX/packages/empty-dir"
OUT="$(drive "NDT_APP_DIR=$(q "$FIX/packages/empty-dir"); up_p4")"
check "a directory with no ndtwin/topology.json is refused" "5" "$(rc_of "$OUT")"
has   "  saying which file is missing"                    "carries no ndtwin/topology.json" "$OUT"
check "  and wrote nothing"                               "absent" "$(knob_state)"

# =============================================================================================
section "4. 🔴 the knob's other end -- every command that ends a run clears it"
# =============================================================================================
# A knob that outlives its fabric is read by the next `ndt up p4`, the next hand-run
# p4_testbed_topo.py and the next proxy. Leaving one is how a baseline round silently builds
# somebody's exercise while every banner says baseline.
plant_knob() { printf '# written by ndt up p4 --app at 2026-09-17T00:00:00Z\n%s\n' "$PKG_OK" > "$KNOB"; }

reset_fix; plant_knob
OUT="$(drive 'up_p4 4')"
check "🔴 'ndt up p4 4' with no --app clears it"          "absent" "$(knob_state)"
has   "  and names what it removed"                       "app package cleared: $PKG_OK" "$OUT"
has   "  the banner says the fabric is the baseline one"  "app package  none (baseline fabric)" "$OUT"

reset_fix; plant_knob
OUT="$(NDT_OWNER=t drive 'cmd_down')"
# [Co-developed with claude code -- Adam] This suite stubs mark_teardown_start, so this cmd_down runs its verify step
# as a standalone clean would: the clear it reaches is app_knob_settle's, after the readings. The clear a real
# teardown makes first is held by tests/shell/test_ndt_up_down_robust.sh section 38 (rows M410 and D31).
check "🔴 'ndt down' clears it"                           "absent" "$(knob_state)"
has   "  and names what it removed"                       "app package cleared: $PKG_OK" "$OUT"

reset_fix; plant_knob
OUT="$(NDT_OWNER=t drive 'cmd_clean')"
check "🔴 'ndt clean' clears it"                          "absent" "$(knob_state)"
has   "  and names what it removed"                       "app package cleared: $PKG_OK" "$OUT"

# 🔴 THE OVS PLANE TOO, through the real up_ovs. The knob is P4-only in the sense that only P4
# readers act on it -- which is exactly why an OVS round is where a stale one survives
# unnoticed, and the next `ndt up p4 4` in this checkout then builds somebody's exercise under
# a banner reading `app package  none`. up_ovs is driven for real and is expected to fail later
# on (the stubbed fabric has no hosts); what this cell is about is the file the bring-up wrote, so
# the rollback that follows is stubbed out: what a rollback puts back is the cells below.
reset_fix; plant_knob
OUT="$(drive 'rollback_up() { return 0; }
up_ovs 4')"
check "🔴 'ndt up ovs 4' clears it as well"               "absent" "$(knob_state)"
has   "  and names what it removed"                       "app package cleared: $PKG_OK" "$OUT"
has   "  saying it is this plane that does not use one"   "this 'ndt up ovs' does not use one" "$OUT"

# 🔴 The rollback. A bring-up that wrote the knob and then failed must not leave it: the
# fabric it describes has just been taken back down. It goes back to what it was -- here nothing,
# so the file is removed; the next cell has an earlier knob.
reset_fix
OUT="$(drive "refusal_snapshot; app_knob_write $(q "$PKG_OK") >/dev/null; refusal_mark \"\$(app_knob_path)\"; rollback_up 'test'")"
check "🔴 a rolled-back bring-up removes the knob it created" "absent" "$(knob_state)"
has   "  saying why"                                      "removed p4_proxy/mininet/app_package_override: this bring-up was rolled back (this run created it)" "$OUT"
# An earlier knob is put back, not cleared: the run wrote the same file over it.
reset_fix; plant_knob
PKG_OTHER="$FIX/packages/other"; mkdir -p "$PKG_OTHER"
OUT="$(drive "refusal_snapshot; app_knob_write $(q "$PKG_OTHER") >/dev/null; refusal_mark \"\$(app_knob_path)\"; rollback_up 'test'")"
check "🔴 a rolled-back bring-up puts an earlier knob back, it does not clear it" "$PKG_OK" "$(knob_state)"
has   "  saying why"                                      "put back to what it was: this bring-up was rolled back" "$OUT"
# The control: a rollback must not touch a knob this run never wrote. The put-back reads what the
# run left (refusal_mark), so without a record of a write "put back on rollback" would be "change
# whatever is there", which would undo another session's state from a command that failed.
reset_fix; plant_knob
OUT="$(drive 'rollback_up "test"')"
check "🔴 but NOT one this run did not write"             "$PKG_OK" "$(knob_state)"
# ...and not one somebody changed since this run wrote it.
reset_fix
OUT="$(drive "refusal_snapshot; app_knob_write $(q "$PKG_OK") >/dev/null; refusal_mark \"\$(app_knob_path)\"; printf '%s\n' $(q "$PKG_OTHER") > \"\$(app_knob_path)\"; rollback_up 'test'")"
check "🔴 nor one that changed after this run wrote it"   "$PKG_OTHER" "$(knob_state)"
has   "  and says it was left"                            "left as it is: it changed after this run wrote it" "$OUT"

# =============================================================================================
section "5. 🔴 never a knob that is present and empty"
# =============================================================================================
# app_package.read_knob refuses a file with no directive line outright: it is a half-finished
# write, not a default, and a proxy that answered "baseline" to it would silently run the wrong
# fabric. So the write is a rename over a complete file and the clear removes the file.
reset_fix
OUT="$(drive "NDT_APP_DIR=$(q "$PKG_OK"); up_p4")"
check "after a write the knob names a package"            "$PKG_OK" "$(knob_state)"
check "  and no temp file is left beside it"              "0" \
      "$(find "$FIX/p4_proxy/mininet" -name 'app_package_override.ndt.*' | wc -l | tr -d ' ')"
reset_fix
printf '# a comment and nothing else\n' > "$KNOB"
check "the harness can read the empty state at all"       "empty" "$(knob_state)"
OUT="$(drive 'app_knob_state')"
has   "  and so can ndt"                                  "empty" "$OUT"
OUT="$(NDT_OWNER=t drive 'cmd_down')"
check "🔴 'ndt down' removes an empty knob too"           "absent" "$(knob_state)"
has   "  saying what that state was"                      "the knob existed but named none" "$OUT"

# =============================================================================================
section "6. 🔴 --app is a P4 flag, and the flag parser is its own subject"
# =============================================================================================
OUT="$(drive 'up_take_app_flag p4 --app "'"$PKG_OK"'"; echo "DIR=$NDT_APP_DIR"; echo "LEFT=${NDT_UP_ARGV[*]}"')"
has   "--app <dir> is lifted out of argv"                 "DIR=$PKG_OK" "$OUT"
has   "  and the plane is left behind for resolve_up_target" "LEFT=p4" "$OUT"
OUT="$(drive 'up_take_app_flag p4 --app="'"$PKG_OK"'"; echo "DIR=$NDT_APP_DIR"')"
has   "--app=<dir> means the same thing"                  "DIR=$PKG_OK" "$OUT"
OUT="$(cd / && drive 'up_take_app_flag p4 --app tmp; echo "DIR=$NDT_APP_DIR"')"
has   "🔴 a relative path is made absolute here"          "DIR=/tmp" "$OUT"
OUT="$(drive 'up_take_app_flag p4 --app')"
check "--app with no value is a usage error"              "2" "$(rc_of "$OUT")"
has   "  and says what it wanted"                         "ndt up --app needs a package directory" "$OUT"
OUT="$(drive 'up_take_app_flag p4 --app /no/such/dir')"
check "--app naming no directory is a usage error"        "2" "$(rc_of "$OUT")"
# 🔴 AN EMPTY VALUE IS NOT "NO PACKAGE". `--app=` and `--app ""` both leave NDT_APP_DIR empty,
# and an emptiness test alone reads that as the baseline branch -- so the command would build
# the baseline fabric AND clear p4_proxy/mininet/app_package_override, under an argv that says
# --app. `seen` is tracked apart from the value for exactly this.
OUT="$(drive 'up_take_app_flag p4 --app=')"
check "🔴 --app= with an empty value is a usage error"    "2" "$(rc_of "$OUT")"
has   "  and says why an empty value is not the default"  "an empty value is not 'no package'" "$OUT"
OUT="$(drive 'up_take_app_flag p4 --app ""')"
check "🔴 so is --app with an empty argument"             "2" "$(rc_of "$OUT")"
# The control for it: a knob already there must be untouched by that refusal, because the
# refusal happens in the parser, above everything that writes.
reset_fix; plant_knob
OVSOUT2="$(cd "$FIX" && NDT_OWNER=t bash "$NDT" up p4 --app= 2>&1)"; OVSRC2=$?
check "  the real dispatch refuses it too"                "2" "$OVSRC2"
check "🔴 and the knob that was there is untouched"       "$PKG_OK" "$(knob_state)"
OUT="$(drive 'up_take_app_flag ovs; echo "DIR=[$NDT_APP_DIR]"; echo "LEFT=${NDT_UP_ARGV[*]}"')"
has   "  and argv without the flag is left alone"         "DIR=[]" "$OUT"
has   "  every word of it"                                "LEFT=ovs" "$OUT"

# 🔴 THE PLANE CHECK, through the real dispatch. An accepted-and-ignored --app would build a
# 128-host OVS fabric while the operator believed they were running an exercise.
OVSOUT="$(cd "$FIX" && NDT_OWNER=t bash "$NDT" up ovs --app "$PKG_OK" 2>&1)"; OVSRC=$?
check "🔴 --app on the OVS plane is refused"              "2" "$OVSRC"
has   "  saying it is a P4 flag"                          "--app is a P4 flag" "$OVSOUT"
has   "  and what to type instead"                        "ndt up p4 --app $PKG_OK" "$OVSOUT"
hasnt "  and no OVS bring-up started"                     "[1/4] control plane (Ryu)" "$OVSOUT"

# A package SIZES the fabric, so a host count beside it is two answers to one question.
reset_fix
OUT="$(drive "NDT_APP_DIR=$(q "$PKG_OK"); up_p4 4")"
check "🔴 --app with a host count is a usage error"       "2" "$(rc_of "$OUT")"
has   "  saying why"                                      "takes no host count: the package's model declares its hosts" "$OUT"
check "  and nothing was written"                         "absent" "$(knob_state)"

# =============================================================================================
section "7. 🔴 one model, not two -- NDT_TOPO and the package"
# =============================================================================================
# A package naming one model while an override names another is the 2026-08-21 defect in a new
# costume: one of them builds the fabric, the other is handed to the kernel, and every topology
# view reads correct either way.
reset_fix
OUT="$(drive "NDT_APP_DIR=$(q "$PKG_OK"); NDT_TOPO=$(q "$PKG_EXT/ndtwin/topology.json"); up_p4")"
check "🔴 NDT_TOPO naming another model is refused"       "5" "$(rc_of "$OUT")"
has   "  naming both files"                               "NDT_TOPO=$PKG_EXT/ndtwin/topology.json and the app package's model are two different files" "$OUT"
check "  and nothing was written"                         "absent" "$(knob_state)"
reset_fix
OUT="$(drive "NDT_APP_DIR=$(q "$PKG_OK"); NDTWIN_P4_TOPO_FILE=$(q "$PKG_EXT/ndtwin/topology.json"); up_p4")"
check "🔴 so is NDTWIN_P4_TOPO_FILE -- the proxy's own override" "5" "$(rc_of "$OUT")"
# The control: pointing it AT the package is not a disagreement, or the variable would be
# unusable with a package at all.
reset_fix
OUT="$(drive "NDT_APP_DIR=$(q "$PKG_OK"); NDT_TOPO=$(q "$PKG_OK/ndtwin/topology.json"); up_p4")"
check "  NDT_TOPO pointed at the package is fine"         "0" "$(rc_of "$OUT")"

# =============================================================================================
section "8. 🔴 'ndt status' names the file, and --check goes red on every broken state"
# =============================================================================================
reset_fix
OUT="$(drive 'app_package_row; echo "PROB=${#STATUS_APP_PROBLEMS[@]}"')"
has   "no knob reads as none"                             "app package    none   (p4_proxy/mininet/app_package_override absent" "$OUT"
has   "  and is not a problem"                            "PROB=0" "$OUT"

printf '# written by ndt\n%s\n' "$PKG_OK" > "$KNOB"
OUT="$(drive 'app_package_row; echo "PROB=${#STATUS_APP_PROBLEMS[@]}"')"
has   "a package reads as itself, with its mode"          "app package    $PKG_OK (mode ndtwin)" "$OUT"
has   "  naming the file that decides the next run"       "it decides the next 'ndt up p4' and the next proxy" "$OUT"
has   "  and a good package is not a problem"             "PROB=0" "$OUT"

printf '%s\n' "$FIX/packages/gone" > "$KNOB"
OUT="$(drive 'app_package_row; echo "PROB=${#STATUS_APP_PROBLEMS[@]}"')"
has   "🔴 a knob naming a directory that is gone says so" "THE DIRECTORY IS NOT THERE" "$OUT"
has   "  and --check has a problem to exit 1 on"          "PROB=1" "$OUT"

printf '# nothing but a comment\n' > "$KNOB"
OUT="$(drive 'app_package_row; echo "PROB=${#STATUS_APP_PROBLEMS[@]}"')"
has   "🔴 an empty knob says the proxy refuses to start"  "the proxy REFUSES to start on that file" "$OUT"
has   "  and is a problem"                                "PROB=1" "$OUT"

mkdir -p "$FIX/packages/nomanifest"
printf '%s\n' "$FIX/packages/nomanifest" > "$KNOB"
OUT="$(drive 'app_package_row; echo "PROB=${#STATUS_APP_PROBLEMS[@]}"')"
has   "🔴 a directory with no readable package.json says so" "package.json UNREADABLE" "$OUT"
has   "  and is a problem"                                "PROB=1" "$OUT"
hasnt "  🔴 and is NOT rendered as the default mode"      "mode ndtwin" "$OUT"
rm -f "$KNOB"

# =============================================================================================
section "9. 🔴 the two defaults a stand-in cannot test"
# =============================================================================================
# Sections 1-8 drive pre-flight through a stand-in, which is the only way this file can run on
# a machine with no venv. What that cannot say is whether the DEFAULTS behind the two seams
# still name the real interpreter and the real tool -- so those are read from the repo here.
# The interpreter is the SFLOW_PORT situation exactly: a constant `ndt` keeps because it does
# not source components.env, and a copy that agrees today and drifts next.
CE_PY="$(cd "$REAL_REPO/tools/test_workflow" && KERNEL_DIR="$REAL_REPO" bash -c '. ./components.env; echo "$P4_PROXY_PY"')"
NDT_PY="$(cd "$REAL_REPO" && REPO="$REAL_REPO" bash -c "source '$NDT' >/dev/null 2>&1; REPO='$REAL_REPO'; unset P4_PROXY_PY; p4_proxy_py")"
check "🔴 ndt's interpreter is components.env's P4_PROXY_PY" "$CE_PY" "$NDT_PY"
NDT_TOOL="$(cd "$REAL_REPO" && bash -c "source '$NDT' >/dev/null 2>&1; REPO='$REAL_REPO'; unset NDT_APP_PREFLIGHT; echo \"\${NDT_APP_PREFLIGHT:-\$REPO/tools/p4_exercise/preflight.py}\"")"
check "🔴 and the tool it runs is the repo's pre-flight"  "1" \
      "$([[ -r "$NDT_TOOL" ]] && echo 1 || echo 0)"

# =============================================================================================
section "10. 🔴 the model decides the ping, and an external plane says what it did NOT check"
# =============================================================================================
# `h1 10.0.0.2` was a literal here. For both baseline models it is what the model says; for
# exercises/basic's pod-topo it is an address no host in that fabric holds, and the ping would
# fail for that reason under a message claiming the fabric is not forwarding.
BASE4="$REAL_REPO/setting/StaticNetworkTopologyP4_10Switches_4Hosts.json"
BASE128="$REAL_REPO/setting/StaticNetworkTopologyP4_10Switches_128Hosts.json"
OUT="$(drive "topo_model_ping_pair '$BASE4'")"
has   "🔴 the 4-host model still gives the old literal"   "h1 10.0.0.2" "$OUT"
OUT="$(drive "topo_model_ping_pair '$BASE128'")"
has   "🔴 and so does the 128-host model"                 "h1 10.0.0.2" "$OUT"
OUT="$(drive "topo_model_ping_pair '$PKG_OK/ndtwin/topology.json'")"
has   "  a package gives ITS second host's address"       "h1 10.0.2.2" "$OUT"
OUT="$(drive "topo_model_switches '$PKG_EXT/ndtwin/topology.json'")"
has   "  and the switch count comes off the model"        "3" "$OUT"

# 🔴 verify_p4_graph's DENOMINATOR, driven for real with the kernel's answer stubbed.
# Live, 2026-09-18: a four-switch package came up correctly -- 4 switches, 4 up, 16 edges, all
# four with entries recorded -- and this printed `kernel: 4 switches, 4 up (want 10/10)` and
# `is_enabled=4/10`, reporting a healthy fabric as two faults. The want came off the global
# SWITCHES, which is the literal 10. It comes off the model this function is handed now.
GRAPH='
curl() { printf %s "$GRAPH_JSON"; }
fabric_host_count() { echo "$GRAPH_HOSTS"; }
'
mkgraph() {   # mkgraph <switches> <hosts>
    python3 - "$1" "$2" <<'PY'
import json, sys
ns, nh = int(sys.argv[1]), int(sys.argv[2])
nodes = [{"vertex_type": 0, "is_up": True, "is_enabled": True} for _ in range(ns)]
nodes += [{"vertex_type": 1} for _ in range(nh)]
print(json.dumps({"nodes": nodes, "edges": [{} for _ in range(ns * 4)]}))
PY
}
# The same graph with every switch DOWN, which is what an external fabric looks like before its
# controller runs. mkgraph's switches are always up, and "0 up" is the whole subject of section 17.
mkgraph_down() {   # mkgraph_down <switches> <hosts>
    python3 - "$1" "$2" <<'PYD'
import json, sys
ns, nh = int(sys.argv[1]), int(sys.argv[2])
nodes = [{"vertex_type": 0, "is_up": False, "is_enabled": False} for _ in range(ns)]
nodes += [{"vertex_type": 1} for _ in range(nh)]
print(json.dumps({"nodes": nodes, "edges": [{} for _ in range(ns * 4)]}))
PYD
}
G4="$(mkgraph 4 4)"
OUT="$(drive_v "$GRAPH"$'\n'"GRAPH_JSON=$(q "$G4"); GRAPH_HOSTS=4; verify_p4_graph '$PKG_OK/ndtwin/topology.json'")"
check "🔴 a 4-switch package makes the want 4, not 10"    "0" "$(rc_of "$OUT")"
has   "  and says so positively"                          "kernel: 4 switches, 4 up" "$OUT"
hasnt "🔴 the literal ten is gone"                        "want 10/10" "$OUT"
hasnt "  and so is is_enabled=4/10"                       "is_enabled=4/10" "$OUT"
# The control that keeps the cell above from passing on any denominator at all.
G3="$(mkgraph 3 4)"
OUT="$(drive_v "$GRAPH"$'\n'"GRAPH_JSON=$(q "$G3"); GRAPH_HOSTS=4; verify_p4_graph '$PKG_OK/ndtwin/topology.json'")"
check "🔴 three switches under a 4-switch model still fails" "1" "$(rc_of "$OUT")"
has   "  naming the model's number as the want"           "want 4/4" "$OUT"
# Baseline: the 10-switch models still want ten.
G10="$(mkgraph 10 4)"
OUT="$(drive_v "$GRAPH"$'\n'"GRAPH_JSON=$(q "$G10"); GRAPH_HOSTS=4; verify_p4_graph '$BASE4'")"
check "🔴 the baseline model still wants ten"             "0" "$(rc_of "$OUT")"
has   "  and says ten"                                    "kernel: 10 switches, 10 up" "$OUT"
OUT="$(drive_v "$GRAPH"$'\n'"GRAPH_JSON=$(q "$G4"); GRAPH_HOSTS=4; verify_p4_graph '$BASE4'")"
check "🔴 four switches under the baseline model fails"   "1" "$(rc_of "$OUT")"
has   "  naming ten as the want"                          "want 10/10" "$OUT"
# Unobtainable is RED, not green -- same rule as the host count beside it.
OUT="$(drive_v "$GRAPH"$'\n'"GRAPH_JSON=$(q "$G4"); GRAPH_HOSTS=4; verify_p4_graph '$FIX/no-such-model.json'")"
check "🔴 an uncountable model is a failure, not a pass"  "1" "$(rc_of "$OUT")"
has   "  and says the check did not run"                  "kernel: UNCHECKED" "$OUT"

# verify_p4 under each mode. The proxy-side checks are driven through the real function with
# the graph half stubbed, so what is measured here is which checks it runs and what it says
# about the ones it does not.
# The external branch has a gate -- every switch the model declares must be in GET /p4/switch_state
# with its probe ANSWERED -- so the stub has to answer that endpoint. The fixture is three switches,
# alive and carrying no program, which is what PKG_EXT's fabric is; section 17 is where the probe
# states themselves are the subject.
SS_EXT3="$FIX/ss_ext3.json"
python3 -c '
import json, sys
json.dump({"status": "success",
           "control_plane": {"mode": "external", "skipped": []},
           "switches": {str(i): {"probe_ok": False, "probe_detail":
               "FAILED_PRECONDITION: No forwarding pipeline config set for this device"}
               for i in (1, 2, 3)}}, open(sys.argv[1], "w"))' "$SS_EXT3"
VSTUB='
verify_p4_graph() { echo "GRAPH CHECKED $1"; return 0; }
verify_dataplane() { echo "PINGED $1 -> $2"; return 0; }
verify_p4_telemetry() { echo "TELEMETRY CHECKED pipe=${1:-<none>}"; return ${TEL_RC:-0}; }
json_len() { echo 12; }
curl() { case "$*" in */p4/switch_state) cat "'"$SS_EXT3"'" ;; *) echo "{}" ;; esac; }
'
OUT="$(drive_v "$VSTUB"$'\n'"verify_p4 '$PKG_OK/ndtwin/topology.json' 12 ndtwin")"
has   "ndtwin mode pings the pair the model names"        "PINGED h1 -> 10.0.2.2" "$OUT"
has   "  and checks the graph"                            "GRAPH CHECKED" "$OUT"
has   "  and ends ready"                                  "up. ready" "$OUT"
OUT="$(drive_v "$VSTUB"$'\n'"verify_p4 '$PKG_EXT/ndtwin/topology.json' 6 external")"
check "🔴 external mode still ends green"                 "0" "$(rc_of "$OUT")"
has   "🔴 and NAMES the path count as not checked"        "proxy: destination paths NOT CHECKED" "$OUT"
has   "🔴 and forwarding as not tested"                   "data plane: forwarding NOT TESTED for the same reason" "$OUT"
has   "  saying what would have to run first"            "run_external_controller.py" "$OUT"
has   "🔴 and names the interpreter that can run it"      "p4_proxy/venv/bin/python tools/p4_exercise/run_external_controller.py" "$OUT"
has   "🔴 and that the fabric is EMPTY, under an unchanged verdict word" "this fabric is up and EMPTY" "$OUT"
hasnt "🔴 it does NOT ping and call the silence a pass"   "PINGED" "$OUT"
has   "  but the graph, model and fabric ARE checked"     "GRAPH CHECKED" "$OUT"

# =============================================================================================
section "11. 🔴 the proxy's own last words when it will not start"
# =============================================================================================
# proxy_agent/main.py raises AT IMPORT when a package will not load. stack.sh can only ever report
# `proxy did not open :8081`, which under a package is true of every possible cause; the traceback
# naming the field is in the log.
printf 'line one\nAppPackageError: hosts h3 is not in the model\n' > "$FIX/.test_run/logs/p4_proxy.log"
OUT="$(drive 'proxy_log_tail 2')"
has   "the proxy log's tail is printed"                   "AppPackageError: hosts h3 is not in the model" "$OUT"
rm -f "$FIX/.test_run/logs/p4_proxy.log"
OUT="$(drive 'proxy_log_tail 2')"
has   "  and its absence is said, not skipped"            "the proxy never got far enough to write one" "$OUT"

# =============================================================================================
section "12. 🔴 when stack.sh cannot bring the proxy up"
# =============================================================================================
# proxy_agent/main.py raises AT IMPORT when a package will not load, and stack.sh can then only say
# `proxy did not open :8081` -- true of every possible cause. The traceback naming the field is in
# the proxy's log, and until this change nothing printed it. The other half of the same path: the
# knob THIS run wrote must not outlive the rollback.
reset_fix
: > "$STACK_FAIL"
printf 'Traceback (most recent call last):\n  ...\nAppPackageError: hosts h3 is not in the model\n' \
    > "$FIX/.test_run/logs/p4_proxy.log"
OUT="$(drive "NDT_APP_DIR=$(q "$PKG_OK"); up_p4")"
check "🔴 a stack.sh that exits 1 fails the bring-up"     "1" "$(rc_of "$OUT")"
has   "  and says so"                                     "stack.sh up p4 exited 1" "$OUT"
has   "🔴 the PROXY's own last words are printed"         "AppPackageError: hosts h3 is not in the model" "$OUT"
has   "  named as the proxy's log"                        "the last 10 line(s) of .test_run/logs/p4_proxy.log" "$OUT"
has   "  and the bring-up was rolled back"                "rollback" "$OUT"
check "🔴 the knob THIS run wrote does not outlive it"    "absent" "$(knob_state)"
has   "  saying why it went"                              "removed p4_proxy/mininet/app_package_override: this bring-up was rolled back (this run created it)" "$OUT"
# The control: with no proxy log there is no traceback to print, and the absence is SAID.
reset_fix
: > "$STACK_FAIL"
OUT="$(drive "NDT_APP_DIR=$(q "$PKG_OK"); up_p4")"
has   "  with no proxy log, the absence is reported"      "the proxy never got far enough to write one" "$OUT"
rm -f "$STACK_FAIL"

# =============================================================================================
section "13. 🔴 when the FABRIC never comes up, the bridge's own last words"
# =============================================================================================
# The 2026-09-18 live round is the whole argument: `ndt up p4 --app` printed `fabric did not come
# up: 0/4 switches, manifest missing` and `look at the pane`, and by then there was no pane --
# ntg_bmv2_topo.py had died of a KeyError and tmux reaps the session when the process goes, so
# `ndtwin-lab topo-out` answers "no topo session". The bridge now tees its output to
# .test_run/logs/topo.log and this branch prints the tail of it.
#
# 🔴 BEFORE the rollback, not after: rollback_up runs `ndtwin-lab cleanup`, and a cause printed
# underneath a screen of recovery is a cause nobody reads. The ordering has its own cell.
reset_fix
TOPO_LOG="$FIX/.test_run/logs/topo.log"
printf 'Traceback (most recent call last):\n  File "ntg_bmv2_topo.py", line 139, in main\n    switches = [net.get(f"s{i}") for i in range(1, 11)]\nKeyError: %s\n' "'s5'" > "$TOPO_LOG"
OUT="$(drive "bmv2_count() { echo 0; }; NDT_APP_DIR=$(q "$PKG_OK"); up_p4")"
check "🔴 a fabric that never came up fails the bring-up" "1" "$(rc_of "$OUT")"
has   "  and says how far it got"                         "fabric did not come up: 0/4 switches" "$OUT"
has   "🔴 the BRIDGE's own last words are printed"        "KeyError: 's5'" "$OUT"
has   "  named as the topology log"                       "the last 30 line(s) of .test_run/logs/topo.log" "$OUT"
has   "  the pane is still offered for the live case"     "sudo -n $FIX/installed-ndtwin-lab topo-out 40" "$OUT"
has   "  and the bring-up was rolled back"                "rollback" "$OUT"
check "🔴 the knob THIS run wrote does not outlive it"    "absent" "$(knob_state)"
# 🔴 THE ORDER. Read as line numbers rather than asserted as prose, because "it was printed"
# and "it was printed where somebody sees it" are the two halves of this whole section.
tail_at="$(/usr/bin/grep -n 'the last 30 line(s) of' <<<"$OUT" | head -1 | cut -d: -f1)"
roll_at="$(/usr/bin/grep -n 'this bring-up started' <<<"$OUT" | head -1 | cut -d: -f1)"
check "🔴 the cause is printed ABOVE the rollback"        "yes" \
      "$( [[ -n "$tail_at" && -n "$roll_at" && "$tail_at" -lt "$roll_at" ]] && echo yes || echo no )"

# The control: with no topology log there is no traceback to print, and the absence is SAID --
# an empty tail must not read the same as a clean bring-up.
reset_fix
OUT="$(drive "bmv2_count() { echo 0; }; NDT_APP_DIR=$(q "$PKG_OK"); up_p4")"
has   "  with no topology log, the absence is reported"   "the bridge never got far enough to write one" "$OUT"
hasnt "  and no tail is invented"                         "the last 30 line(s)" "$OUT"

# And the baseline plane reaches it too: the bridge is what `ndt up p4` starts with or without
# a package, so the diagnosis must not be a --app-only feature.
reset_fix
printf 'Error: no P4 topology model in setting/ has 4 hosts\n' > "$TOPO_LOG"
OUT="$(drive 'bmv2_count() { echo 0; }; up_p4 4')"
has   "🔴 the same tail on a bring-up with NO package"    "no P4 topology model in setting/ has 4 hosts" "$OUT"
rm -f "$TOPO_LOG"

# The OTHER way the fabric step fails: `ndtwin-lab topo-start` itself refuses (a topo session is
# already up, the config is untrusted, ...). The bridge may then never have run, so the log is
# quite possibly the previous round's -- printed anyway, because the other likely cause is a
# bridge that died before tmux could report it, and LABELLED, because a stale traceback read as
# this run's is a wrong diagnosis rather than a missing one.
reset_fix
printf 'KeyError: %s\n' "'s5'" > "$TOPO_LOG"
SUDO_FAIL='sudo() { printf "sudo %s\n" "$*" >> "'"$FIX"'/sudo.log"; case "$*" in *topo-start*) return 1 ;; esac; return 0; }'
OUT="$(drive "$SUDO_FAIL"$'\n'"NDT_APP_DIR=$(q "$PKG_OK"); up_p4")"
check "🔴 a topo-start that refuses fails the bring-up"   "1" "$(rc_of "$OUT")"
has   "  and says so"                                     "topo-start failed" "$OUT"
has   "🔴 the topology log is printed here too"           "KeyError: 's5'" "$OUT"
has   "🔴 labelled as possibly the PREVIOUS round's"      "topo.log may be the PREVIOUS round's" "$OUT"
has   "  and the bring-up was rolled back"                "rollback" "$OUT"
rm -f "$TOPO_LOG"

# =============================================================================================
section "13b. 🔴 a bridge that has already exited is not waited for"
# =============================================================================================
# [Co-developed with claude code -- Adam]
# Seen live on a fresh VM: the bridge exited within a second (its interpreter lacked a module),
# tmux removed the topo session, and `ndt up p4` still polled the full 180 s before printing
# the topo.log line that named the cause -- 186 s for an error known at second one.
#
# The fabric wait now asks topo_session every third second, and two misses in a row end it.
# These cells run that loop on a fake clock: `sleep` advances it, and topo_session and
# bmv2_count answer from it, so "how long did it wait" is the clock's value at the end and
# "how often did it ask" is the number of lines topo_session logged.
#   SESS_FROM / SESS_UNTIL  the session is listed for FROM <= t < UNTIL
#   SESS_GAPS               seconds at which one `status` answer misses a session that is there
#   SESS_FAILS              seconds at which the `status` call itself fails (rc 2), or `all`
#   UP_AT                   the second from which bmv2_count says 4
# Before topo-start there is no session, as on a machine with nothing running.
BRIDGE_CLOCK='
echo 0 > "'"$FIX"'/clock"; : > "'"$FIX"'/session.log"
# [Co-developed with claude code -- Adam] The fake sleep moves bash'"'"'s SECONDS with the clock, so the seconds ndt
# prints (the bridge-exited line, the success line) are checked against elapsed time and not against the
# poll index. SECONDS is unset first: a plain variable does not tick with the wall clock, so the cells
# cannot be off by one when a real second turns over mid-run.
unset SECONDS; SECONDS=0
sleep() { echo $(( $(cat "'"$FIX"'/clock") + 1 )) > "'"$FIX"'/clock"; SECONDS=$(( SECONDS + 1 )); }
topo_session() {
    /usr/bin/grep -q topo-start "'"$FIX"'/sudo.log" || return 1
    local t g; t="$(cat "'"$FIX"'/clock")"; echo "$t" >> "'"$FIX"'/session.log"
    for g in ${SESS_FAILS:-}; do [[ "$t" == "$g" || "$g" == all ]] && return 2; done
    for g in ${SESS_GAPS:-}; do [[ "$t" == "$g" ]] && return 1; done
    (( t >= ${SESS_FROM:-0} && t < ${SESS_UNTIL:-100000} ))
}
bmv2_count() { (( $(cat "'"$FIX"'/clock") >= ${UP_AT:-100000} )) && echo 4 || echo 0; }
'
clock_now() { cat "$FIX/clock" 2>/dev/null; }
asks() { awk -v m="$1" '$1 < m { c++ } END { print c + 0 }' "$FIX/session.log" 2>/dev/null; }   # asks before second <m>
within() { local c; c="$(clock_now)"; [[ "$c" =~ ^[0-9]+$ ]] && (( c <= $1 )) && echo yes || echo "no (${c:-?} s)"; }
atleast() { local c; c="$(clock_now)"; [[ "$c" =~ ^[0-9]+$ ]] && (( c >= $1 )) && echo yes || echo "no (${c:-?} s)"; }

# --- the live shape: the session is gone before the first look, and never comes back --------
reset_fix
printf "Error: this interpreter has no 'nornir', so it is not NTG's Python environment. Set NTG_PY in /etc/ndtwin-lab.conf to that environment's python\n" > "$TOPO_LOG"
OUT="$(drive "$BRIDGE_CLOCK"$'\n'"SESS_UNTIL=0; NDT_APP_DIR=$(q "$PKG_OK"); up_p4")"
check "🔴 a bridge that exited at once fails the bring-up"     "1" "$(rc_of "$OUT")"
check "🔴 and stops waiting within a few seconds, not 180"     "yes" "$(within 6)"
has   "🔴 saying the bridge exited"                            "the bridge exited: its topo session was gone at two checks in a row" "$OUT"
has   "🔴 with the elapsed seconds (5), not the poll index (6)"  "at two checks in a row (5s), before the fabric came up" "$OUT"
has   "  with the same line about how far it got"              "fabric did not come up: 0/4 switches" "$OUT"
has   "  and the bridge's own last words"                      "this interpreter has no 'nornir'" "$OUT"
has   "  and the rollback"                                     "the fabric never came up, and a half-built one holds" "$OUT"
check "  the knob this run wrote does not outlive it"          "absent" "$(knob_state)"
tail_at="$(/usr/bin/grep -n 'the last 30 line(s) of' <<<"$OUT" | head -1 | cut -d: -f1)"
roll_at="$(/usr/bin/grep -n 'this bring-up started' <<<"$OUT" | head -1 | cut -d: -f1)"
check "  the cause is still printed above the rollback"        "yes" \
      "$( [[ -n "$tail_at" && -n "$roll_at" && "$tail_at" -lt "$roll_at" ]] && echo yes || echo no )"
rm -f "$TOPO_LOG"

# --- a bridge that ran for a while and then died ------------------------------------------------
reset_fix
OUT="$(drive "$BRIDGE_CLOCK"$'\n'"SESS_UNTIL=20; NDT_APP_DIR=$(q "$PKG_OK"); up_p4")"
check "🔴 a bridge that died at 20 s fails the bring-up"       "1" "$(rc_of "$OUT")"
check "🔴 within a few seconds of the session going"           "yes" "$(within 26)"
has   "  saying the bridge exited"                             "the bridge exited" "$OUT"
has   "🔴 with the elapsed seconds (23), not the poll index (24)" "at two checks in a row (23s), before the fabric came up" "$OUT"

# --- the controls: a bridge that is still running keeps the whole wait --------------------------
reset_fix
OUT="$(drive "$BRIDGE_CLOCK"$'\n'"UP_AT=40; NDT_APP_DIR=$(q "$PKG_OK"); up_p4")"
check "🔴 a running bridge whose switches come up at 40 s still comes up" "0" "$(rc_of "$OUT")"
has   "🔴 saying the elapsed 40 s, not the 41st poll"          "4 switches up after 40s, manifest written" "$OUT"
hasnt "  and nothing says the bridge exited"                   "the bridge exited" "$OUT"
check "🔴 the session is asked once every 3 s, not every second" "13" "$(asks 40)"

reset_fix
OUT="$(drive "$BRIDGE_CLOCK"$'\n'"SESS_FROM=4; UP_AT=20; NDT_APP_DIR=$(q "$PKG_OK"); up_p4")"
check "🔴 a session that is not listed yet at the first look is not read as exited" "0" "$(rc_of "$OUT")"
hasnt "  and nothing says the bridge exited"                   "the bridge exited" "$OUT"

reset_fix
OUT="$(drive "$BRIDGE_CLOCK"$'\n'"SESS_GAPS='5 11'; UP_AT=30; NDT_APP_DIR=$(q "$PKG_OK"); up_p4")"
check "🔴 two odd answers with a good one between them do not end the wait" "0" "$(rc_of "$OUT")"
hasnt "  and nothing says the bridge exited"                   "the bridge exited" "$OUT"

# --- a bridge that keeps running while its fabric never comes up: the whole budget, as before ---
reset_fix
OUT="$(drive "$BRIDGE_CLOCK"$'\n'"NDT_APP_DIR=$(q "$PKG_OK"); up_p4")"
check "🔴 a running bridge whose fabric never comes up fails the bring-up" "1" "$(rc_of "$OUT")"
check "🔴 after the whole 180 s budget, not before"            "yes" "$(atleast 179)"
has   "  saying how far it got"                                "fabric did not come up: 0/4 switches" "$OUT"
hasnt "🔴 and does NOT say the bridge exited while it was running" "the bridge exited" "$OUT"
check "  asking for the session 60 times over the 180 s"       "60" "$(asks 180)"

# --- a `status` call that fails is no answer: neither a session nor its absence -----------------
# lab_session answers 2 when sudo or the helper fails (ndtwin-lab status exits 0 whenever it runs),
# so a refused or broken status call cannot end a bring-up as "the bridge exited".
reset_fix
OUT="$(drive "$BRIDGE_CLOCK"$'\n'"SESS_FAILS=all; NDT_APP_DIR=$(q "$PKG_OK"); up_p4")"
check "🔴 a status call that fails at every look keeps the whole wait" "yes" "$(atleast 179)"
hasnt "🔴 and is never reported as the bridge exiting"         "the bridge exited" "$OUT"
check "  the bring-up still fails on the fabric, as before"    "1" "$(rc_of "$OUT")"
LS_FAIL="$(drive 'sudo() { return 1; }; lab_session topo; echo "LS=$?"')"
has   "🔴 lab_session answers 2 when the status call fails"    "LS=2" "$LS_FAIL"
LS_UP="$(drive 'sudo() { printf "config: c\nenergy: 1 windows\ntopo: 1 windows\nbmv2: 4  mininet: 0\n"; }; lab_session topo; echo "LS=$?"')"
has   "  0 when the session is listed (after another one)"     "LS=0" "$LS_UP"
LS_NONE="$(drive 'sudo() { printf "config: c\nno lab sessions\nbmv2: 0  mininet: 0\n"; }; lab_session topo; echo "LS=$?"')"
has   "  and 1 when it is not"                                 "LS=1" "$LS_NONE"

# =============================================================================================
section "14. 🔴 a package pipeline has no sampling rate here, and the rate rows say so"
# =============================================================================================
# `sample rate` is decoded from p4_proxy/p4_src/build/ndtwin_switch.json, and a switch running the
# package's own program never loaded that file. Printing 1/256 beside it is the wrong-plane defect
# again: for months `status` said `1/256` on an OVS fabric out of the same artefact, and the two
# numbers had only ever agreed by coincidence (2026-09-06). So the row reads `n/a (package
# pipeline)`, the source row says which dpids and why, and `stale_pipeline` -- a comparison of the
# manifest's mtime with THAT file's -- is not judged at all.
#
# 🔴 app_pipeline_kind's answer comes from Package.pipeline_is_ndtwin, the real loader,
# symlinked in above. A second copy of "is this switch on NDTwin's pipeline" living in `ndt`
# would be two answers to one question.

pipe_kind() {   # pipe_kind [dir] -- app_pipeline_kind's one word, without the driver's RC line
    drive "app_pipeline_kind ${1:-}" | /usr/bin/grep -v '^RC=' | tail -1
}

reset_fix
check "🔴 no package: there is no pipeline question to answer" "none" "$(pipe_kind)"
check "  a package whose switches are all null is ndtwin"      "ndtwin" "$(pipe_kind "$PKG_OK")"
check "🔴 one switch on somebody else's program names the dpid" "foreign:1" \
      "$(pipe_kind "$PKG_FOREIGN")"
check "🔴 a package that will not load is 'unreadable', NOT 'ndtwin'" "unreadable" \
      "$(pipe_kind "$PKG_UNREADABLE")"
check "  a directory that is not there is unreadable too"      "unreadable" \
      "$(pipe_kind "$FIX/packages/gone")"

# Through the knob, which is how cmd_status asks it.
reset_fix
OUT="$(drive "NDT_APP_DIR=$(q "$PKG_FOREIGN"); up_p4")"
check "  a foreign-pipeline package comes up and writes the knob" "$PKG_FOREIGN" "$(knob_state)"
check "🔴 and the pipeline question is then answered off the knob" "foreign:1" "$(pipe_kind)"

# --- the two rows themselves ------------------------------------------------------------------
STALE='stale_pipeline() { return 0; }'
reset_fix
OUT="$(drive "$STALE"$'\n'"status_rate_rows 256 p4 none")"
has   "  a baseline fabric still prints the rate"              "sample rate    1/256" "$OUT"
has   "  and where it came from"                               "P4: p4_proxy/p4_src/build/ndtwin_switch.json" "$OUT"
has   "  and the stale warning when it is stale"               "the running switches predate it" "$OUT"

OUT="$(drive "$STALE"$'\n'"status_rate_rows 256 p4 foreign:1")"
has   "🔴 a package pipeline has no rate here"                 "sample rate    n/a (package pipeline)" "$OUT"
hasnt "🔴 and the built json's number is NOT printed for it"   "1/256" "$OUT"
has   "  the source row names the dpid"                        "foreign pipeline on dpid 1" "$OUT"
has   "  and which file is not what those switches loaded"     "ndtwin_switch.json is NOT what those switches loaded" "$OUT"
hasnt "🔴 stale_pipeline is not judged under a package pipeline" "the running switches predate it" "$OUT"

OUT="$(drive "$STALE"$'\n'"status_rate_rows 256 p4 foreign:2,3")"
has   "  two foreign switches are both named"                  "foreign pipeline on dpid 2,3" "$OUT"

# The predicate the row and the --check problem BOTH read, driven on its own: one answer, so a
# yellow row over a green exit code cannot happen.
OUT="$(drive "$STALE"$'\n'"status_pipeline_is_stale p4 ndtwin")"
check "  an ndtwin package on a stale build IS stale"          "0" "$(rc_of "$OUT")"
OUT="$(drive "$STALE"$'\n'"status_pipeline_is_stale p4 foreign:1")"
check "🔴 a foreign pipeline is never stale"                   "1" "$(rc_of "$OUT")"
OUT="$(drive "$STALE"$'\n'"status_pipeline_is_stale ovs none")"
check "  and the OVS plane is not judged by it either (as before)" "1" "$(rc_of "$OUT")"
OUT="$(drive 'stale_pipeline() { return 1; }'$'\n'"status_pipeline_is_stale p4 none")"
check "  a build older than the fabric is not stale"           "1" "$(rc_of "$OUT")"

# The rate's OWN --check problems, through the same seam: a foreign pipeline raises none of
# them, because each is about ndtwin_switch.json or about an OVS fabric.
probs() { drive "status_rate_problems $1 $2" | /usr/bin/grep -v '^RC=' ; }
has   "  a dead rng is still a problem on the baseline"        "samples nothing" "$(probs 'DISABLED:lo=1' none)"
has   "  and so is an OVS fabric with no sflow record"         "no sFlow record" "$(probs OVS-NOSFLOW none)"
check "🔴 a foreign pipeline raises none of the rate problems" "" "$(probs 'DISABLED:lo=1' foreign:1)"
check "  not even the OVS ones"                                "" "$(probs OVS-NOSFLOW foreign:2,3)"
check "  a healthy rate raises nothing either (the control)"   "" "$(probs 256 none)"

# =============================================================================================
section "15. 🔴 the whole of 'ndt status --check' over a foreign package pipeline"
# =============================================================================================
# Section 14 drives the three new functions one at a time, and that is not enough on its own:
# each of them could be right while `cmd_status` called none of them. This drives the WHOLE
# report with a foreign package knob in place and `stale_pipeline` returning true, and asserts
# the two halves that have to agree --
#   * the printed row says `n/a (package pipeline)` and NOT the built json's rate, and
#   * `--check`'s problem list carries neither the stale-pipeline problem nor any of the four
#     the rate itself raises.
# -- because those are the two halves one mutation at a time can pull apart: with the row's
# early return gone the rate comes back, and with the predicate's exemption gone the problem
# comes back UNDER a row that still says n/a. Each of those is its own mutation in
# mutate_ndt_app_package.sh (M19, M20, M23), and each must be able to redden THIS cell alone.
#
# The stub set is tests/shell/test_ndt_check_sample_rate.sh:171-204's, plus what a package
# fabric needs: the knob is real (cmd_status reads it through app_knob_state) and so is the
# package it names.
STATUS_STUBS="$STUBS"'
claim_line() { echo none; }
claim_prev_row() { :; }
lab_version_report() { :; }
lab_version_problem() { :; }
up_target_field() { :; }
last_kernel_plane() { :; }
kernel_exit_field() { :; }
host_count() { echo 4; }
topo_for_hosts() { echo setting/StaticNetworkTopologyP4_10Switches_4Hosts.json; }
live_dataplane_kind() { echo p4; }
# 🔴 A RATE TOKEN THAT HAS SOMETHING TO SAY. With 256 here the rate raises no --check
# problem at all, and "a foreign pipeline raises none of them" is then true of every possible
# implementation -- a vacuous cell, which is exactly what M23 in mutate_ndt_app_package.sh
# caught when it SURVIVED against the first draft of this section. DISABLED:lo=1 is the
# compiled pipeline that samples nothing (RESTORE-SWEEP 2026-09-02): a problem on a baseline
# fabric, and not one under a package pipeline. rate_label stays stubbed, so the printed row
# is unaffected either way.
# (No apostrophes in this block: it lives inside a single-quoted stub set.)
sample_rate() { echo "DISABLED:lo=1"; }
rate_label() { echo "1/256"; }
stale_pipeline() { return 0; }
source_ahead_of_build() { return 1; }
ovs_bridge_count() { echo 0; }
ovs_daemon_running() { return 1; }
lock_probe() { echo free; }
netem_count() { echo 0; }
ndt_sudo_report() { return 0; }
ndt_sudo_rows() { echo one-row; }
ndt_port_residue() { :; }
http_get_graph() { :; }
http_get_flow_entries() { echo "[]"; }
verify_p4_graph() { :; }
# 🔴 check_up_target, not a value: with no up.target recorded `--check` exits 3 ("could not
# check"), which outranks every verdict below it -- so a cell that left it unstubbed would read
# 3 whatever cmd_status decided about the rate. Stubbed to "compared, and it matched", which is
# the state this cell is about.
check_up_target() { return 0; }
UP_TARGET_PROBLEMS=()
'
run_status() {   # run_status [<cmd_status args>] [<extra stubs appended after STATUS_STUBS>]
    bash -c "source '$NDT' >/dev/null 2>&1
$STATUS_STUBS
${2:-}
cmd_status ${1:-}
echo \"RC=\$?\"" 2>&1
}

reset_fix
OUT="$(drive "NDT_APP_DIR=$(q "$PKG_FOREIGN"); up_p4")"    # writes the knob, as a real round does
check "  the foreign package is the knob cmd_status will read" "$PKG_FOREIGN" "$(knob_state)"
OUT="$(run_status --check)"
has   "🔴 the whole report says the rate is n/a"          "sample rate    n/a (package pipeline)" "$OUT"
hasnt "🔴 and never prints the built json's number"       "sample rate    1/256" "$OUT"
has   "  the source row names the dpid and the file"      "foreign pipeline on dpid 1" "$OUT"
hasnt "🔴 --check does not raise the stale-pipeline problem" "the fabric predates the current build" "$OUT"
hasnt "  nor any problem about the compiled rate"         "the compiled pipeline samples nothing" "$OUT"
check "  and --check exits 0 over a healthy package fabric" "0" "$(rc_of "$OUT")"

# The control: the SAME report with an ndtwin-pipeline package prints the rate and DOES raise
# the stale problem. Without it, "no rate, no problems" is a sentence this harness would say
# whatever cmd_status did.
reset_fix
OUT="$(drive "NDT_APP_DIR=$(q "$PKG_OK"); up_p4")"
OUT="$(run_status --check)"
has   "  an ndtwin-pipeline package still prints the rate" "sample rate    1/256" "$OUT"
hasnt "  and does not claim a package pipeline"           "n/a (package pipeline)" "$OUT"
has   "🔴 and the stale build IS a problem there"         "the fabric predates the current build" "$OUT"
# The other half of M23's evidence: the rate's OWN problem is raised here and suppressed above,
# so "none of them under a foreign pipeline" is a difference this pair can actually see.
has   "🔴 and so is the compiled pipeline that samples nothing" "the compiled pipeline samples nothing" "$OUT"
check "  so --check exits 1 on it"                        "1" "$(rc_of "$OUT")"

# =============================================================================================
section "16. 🔴 verify_p4 under a package pipeline -- paths NOT CHECKED, entries the gate"
# =============================================================================================
# The hole this section closes was found LIVE and could not be found here, because `curl` in this
# file is a stub: on 2026-09-18 `ndt up p4 --app <exercises/basic>` waited the whole CONVERGE_WAIT
# for twelve destination paths, read four, and ended `up, but not verified` over a fabric whose
# twelve ordered pairs all pinged at 0% loss. Four was the DESIGNED answer -- the proxy skips
# lldp_discovery on a foreign pipeline (proxy_agent/main.py FOREIGN_PIPELINE_FABRIC_SKIPS), so its
# graph has no inter-switch links and the only pairs it can path are the ones sharing a switch.
#
# 🔴 THE THREE SEGMENTS ARE THREE DIFFERENT VERDICTS, and that is the whole design:
#   * the path count is NOT CHECKED -- but only once the proxy has SAID it skipped discovery.
#     "I stopped counting because a package named its own pipeline" would print the same
#     sentence over a proxy that really was discovering links and had found four of twelve,
#     which is the fault the count exists to catch wearing this message as a disguise;
#   * the table entries are the GATE, because applying the package's own rules is the one thing
#     NDTwin is responsible for on this fabric;
#   * forwarding is a READING. A skeleton is meant not to forward and source_routing's own
#     solution does not answer a plain ping, so a gate here hands drive_exercise.py an ERROR
#     where it needs a red arm and a green one.

# mkss <file> <control-plane spec> <per-switch spec>... -- a switch_state fixture.
#   control-plane spec:  NOCP            no control_plane object at all
#                        NULL            control_plane present, skipped: null (startup unfinished)
#                        <empty>         skipped: []
#                        a,b,c           skipped: [a, b, c]
#   per-switch spec:     <rec>:<app>:<fail>   or   NOENTRIES (no table_entries block)
mkss() {
    local f="$1" cp="$2"; shift 2
    python3 - "$f" "$cp" "$@" <<'PY'
import json, sys
f, cp = sys.argv[1], sys.argv[2]
d = {"status": "success", "switches": {}}
if cp != "NOCP":
    d["control_plane"] = {"mode": "ndtwin", "package": "/pkg",
                          "skipped": None if cp == "NULL" else ([] if cp == "" else cp.split(","))}
for i, spec in enumerate(sys.argv[3:], start=1):
    s = {"pipeline": {"ndtwin": False, "p4info": "/pkg/build/basic.p4.p4info.txtpb",
                      "p4info_sha256": "9213871cee36bd93",
                      "skipped": ["clone_session", "sflow_telemetry"]}}
    if spec != "NOENTRIES":
        rec, app, fail = (int(x) for x in spec.split(":"))
        s["table_entries"] = {"recorded": rec, "applied": app, "failed": fail,
                              "api_writes": 0, "journaled": False}
    # The default probe is the one every live capture of an external fabric shows -- the bmv2 is
    # alive and talking P4Runtime and has no program. It is here rather than in each cell because it
    # is what these fixtures always MEANT; the probe gate is simply a newer reader of the same
    # fabric. Section 17 builds its own fixtures for the probe cases.
    s["probe_ok"] = False
    s["probe_detail"] = "FAILED_PRECONDITION: No forwarding pipeline config set for this device"
    d["switches"][str(i)] = s
json.dump(d, open(f, "w"), indent=1)
PY
}
SKIPS3=install_initial_routes,link_watchdog,lldp_discovery
SS_GOOD="$FIX/ss_good.json"    ; mkss "$SS_GOOD"    "$SKIPS3" 5:5:0 5:5:0 5:5:0 5:5:0
SS_NOLLDP="$FIX/ss_nolldp.json"; mkss "$SS_NOLLDP"  ""        5:5:0 5:5:0 5:5:0 5:5:0
SS_NOCP="$FIX/ss_nocp.json"    ; mkss "$SS_NOCP"    NOCP      5:5:0 5:5:0 5:5:0 5:5:0
SS_NULL="$FIX/ss_null.json"    ; mkss "$SS_NULL"    NULL      5:5:0 5:5:0 5:5:0 5:5:0
SS_FAILED="$FIX/ss_failed.json"; mkss "$SS_FAILED"  "$SKIPS3" 5:5:0 5:4:1 5:5:0 5:5:0
SS_SHORT="$FIX/ss_short.json"  ; mkss "$SS_SHORT"   "$SKIPS3" 5:5:0 5:5:0 5:3:0 5:5:0
SS_EMPTY="$FIX/ss_empty.json"  ; mkss "$SS_EMPTY"   "$SKIPS3" 0:0:0 0:0:0
SS_MIXED="$FIX/ss_mixed.json"  ; mkss "$SS_MIXED"   "$SKIPS3" 5:5:0 3:3:0
# 🔴 The one shape only the `failed` half can catch: every recorded entry is applied AND the
# proxy still reports refusals. Without it `failed != 0` and `applied != recorded` cover for
# each other -- deleting either leaves the other printing the same sentence about the same
# switch, which is what this fixture was added for after that mutation survived.
SS_FAILONLY="$FIX/ss_failonly.json"; mkss "$SS_FAILONLY" "$SKIPS3" 5:5:0 5:5:2
SS_NOTE="$FIX/ss_noentries.json"; mkss "$SS_NOTE"   "$SKIPS3" 5:5:0 NOENTRIES
SS_JUNK="$FIX/ss_junk.json"    ; printf 'not json at all\n' > "$SS_JUNK"

# 🔴 `verify_dataplane_reading` and `verify_p4_package_entries` are left REAL -- they are the
# subject. What is stubbed is the machine: the endpoint (one `curl`, answering the fixture the
# cell points at), the kernel graph, the ping's own exit code, and `verify_dataplane`, whose
# presence in the output is how a cell proves the READING path was NOT taken.
FSTUB='
verify_p4_graph() { echo "GRAPH CHECKED $1"; return 0; }
# 🔴 STUBBED HERE AND REAL IN SECTION 18, the same split verify_p4_graph has one line up and
# for the same reason: what these cells measure is what REACHES the telemetry gate, and a cell
# that also had to build a whole telemetry disclosure would be measuring two things. The echo
# is what lets a mutation that stops CALLING it be caught here rather than nowhere.
verify_p4_telemetry() { echo "TELEMETRY CHECKED pipe=${1:-<none>}"; return ${TEL_RC:-0}; }
# 🔴 The stub honours DP_RC too, so "a package fabric is not failed for a silent data
# plane" is a claim about the RC and not only about the wording: with the stub always
# returning 0, a mutation that routed the foreign branch back through verify_dataplane
# would keep the bring-up green and only the sentences would change.
verify_dataplane() { echo "PINGED $1 -> $2"; [[ "${DP_RC:-0}" == 1 ]] && return 1; return 0; }
dataplane_ok() { NDT_DATAPLANE_WHY=""; return ${DP_RC:-0}; }
ndt_sudo_explain() { echo "SUDO EXPLAIN $1"; }
lab_entry_points() { echo "ENTRY POINTS $1"; }
json_len() { echo "${PATHS_ANSWER:-4}"; }
curl() { cat "$SS_FILE"; }
sleep() { :; }
'
vp4() {   # vp4 <switch_state file> <mode> <pipe> [<extra shell before the call>]
    drive_v "$FSTUB"$'\n'"SS_FILE=$(q "$1"); ${4:-:}
verify_p4 '$PKG_OK/ndtwin/topology.json' 12 '$2' '$3'"
}

# --- the path count, and the proxy's own word for why ---------------------------------
OUT="$(vp4 "$SS_GOOD" ndtwin foreign:1,2,3,4)"
check "🔴 a package pipeline ends ready, not 'never settled'" "0" "$(rc_of "$OUT")"
# 🔴 A NAME NO OTHER CELL IN THIS FILE HAS. The external section already says "and NAMES the
# path count as not checked" about its own branch, and mutate_ndt_app_package.sh's check_fires
# matches a required red BY THE CELL'S TEXT -- so a mutation aimed at this branch would have
# been satisfied by the external cell going red instead. Two cells with one name are two
# answers to "which check caught it".
has   "🔴 and NAMES the package fabric's path count as not checked" "proxy: destination paths NOT CHECKED" "$OUT"
has   "  naming the dpids the package's program is on"    "runs on dpid" "$OUT"
has   "  and quoting what the proxy said it skipped"      "control_plane.skipped: install_initial_routes, link_watchdog, lldp_discovery" "$OUT"
hasnt "🔴 it does NOT count paths and call four of twelve a failure" "never settled" "$OUT"
hasnt "  nor report a stable count it never took"         "destination paths (stable)" "$OUT"
has   "  the verdict word is the same one"                "up. ready" "$OUT"
has   "  with the entry points under it"                  "ENTRY POINTS p4" "$OUT"
has   "🔴 and the caveat says what NDTwin did not do"     "package pipeline: NDTwin discovered no links" "$OUT"
hasnt "🔴 and it is NOT the external plane's EMPTY paragraph" "this fabric is up and EMPTY" "$OUT"

# 🔴 THE CONTROL WITHOUT WHICH "NOT CHECKED" IS A SENTENCE THIS BRANCH ALWAYS SAYS. A proxy that
# did not skip discovery gets the check it deserves, in red -- an expectation the proxy does not
# confirm is a fault, not a quieter success.
OUT="$(vp4 "$SS_NOLLDP" ndtwin foreign:1,2,3,4)"
check "🔴 a proxy that did NOT skip discovery is red"     "1" "$(rc_of "$OUT")"
has   "  and says the expectation was not confirmed"      "this script expected the proxy to skip discovery for a package pipeline" "$OUT"
has   "  quoting the list that does not name it"          "which does not name lldp_discovery" "$OUT"
has   "  under the unverified verdict"                    "but not verified" "$OUT"
OUT="$(vp4 "$SS_NOCP" ndtwin foreign:1,2,3,4)"
check "🔴 an endpoint with no control_plane is red too"   "1" "$(rc_of "$OUT")"
has   "  and says the proxy gave no skipped list"         "gave no control_plane.skipped" "$OUT"
OUT="$(vp4 "$SS_NULL" ndtwin foreign:1,2,3,4)"
check "🔴 'skipped: null' is NOT 'nothing was skipped'"   "1" "$(rc_of "$OUT")"
OUT="$(vp4 "$SS_JUNK" ndtwin foreign:1,2,3,4)"
check "🔴 an unreadable switch_state is red, not quiet"   "1" "$(rc_of "$OUT")"
# 🔴 AND THE RC ALONE IS NOT ENOUGH HERE. Junk on the wire fails the entries gate below as well,
# so rc 1 is what this cell would read from an implementation that had stopped asking the proxy
# about discovery altogether. The sentence is what says which question went unanswered.
has   "  saying which question went unanswered"           "gave no control_plane.skipped" "$OUT"

# --- the entries are the gate ---------------------------------------------------------
OUT="$(vp4 "$SS_GOOD" ndtwin foreign:1,2,3,4)"
has   "🔴 the entries the proxy applied are reported"     "table entries: 5/5 applied on 4 switch(es), 0 failed" "$OUT"
OUT="$(vp4 "$SS_FAILED" ndtwin foreign:1,2,3,4)"
check "🔴 one refused entry fails the bring-up"           "1" "$(rc_of "$OUT")"
has   "  naming how many, of how many, on which dpid"     "the proxy could not apply 1 of 5 on dpid 2" "$OUT"
hasnt "🔴 and not the counts-disagree sentence, which is a different fault" "neither written nor refused" "$OUT"
OUT="$(vp4 "$SS_FAILONLY" ndtwin foreign:1,2)"
check "🔴 refusals are red even when the counts add up"   "1" "$(rc_of "$OUT")"
has   "  naming the refused count and the dpid"           "could not apply 2 of 5 on dpid 2" "$OUT"
OUT="$(vp4 "$SS_SHORT" ndtwin foreign:1,2,3,4)"
check "🔴 applied < recorded with 0 failed is red too"    "1" "$(rc_of "$OUT")"
has   "  and says the counts themselves disagree"         "neither written nor refused" "$OUT"
OUT="$(vp4 "$SS_NOTE" ndtwin foreign:1,2,3,4)"
check "🔴 a switch that reports no table_entries is red"  "1" "$(rc_of "$OUT")"
has   "  because an unchecked gate is not a passed one"   "an unchecked gate is a failure, not a pass" "$OUT"
OUT="$(vp4 "$SS_EMPTY" ndtwin foreign:1,2)"
check "  a package with no entries at all is NOT red"     "0" "$(rc_of "$OUT")"
has   "  but is told that nothing will forward"           "the package carries no entries" "$OUT"
OUT="$(vp4 "$SS_MIXED" ndtwin foreign:1,2)"
check "  switches carrying different counts still pass"   "0" "$(rc_of "$OUT")"
has   "🔴 and the totals say so in a different word"      "8/8 applied across 2 switch(es)" "$OUT"

# --- forwarding is a reading, not a verdict -------------------------------------------
OUT="$(vp4 "$SS_GOOD" ndtwin foreign:1,2,3,4 'DP_RC=1')"
check "🔴 a silent data plane does NOT fail a package fabric" "0" "$(rc_of "$OUT")"
has   "  it is reported as a reading"                     "a READING, not a verdict" "$OUT"
has   "  naming the program it is a reading of"           "9213871cee36bd93" "$OUT"
has   "  and saying who judges it"                        "The exercise's driver judges it." "$OUT"
hasnt "🔴 and NOT as a verdict about NDTwin's routing"    "fabric is up but not forwarding" "$OUT"
has   "  the verdict is still ready"                      "up. ready" "$OUT"
# 🔴 THE CONTROL. The same dead ping on NDTwin's own pipeline is still a failure -- this is the
# one verdict that changed, and it changed for exactly one fabric.
# 🔴 The two reporters side by side over ONE dead ping, with nothing stubbed but the ping itself:
# same input, same instrument, two verdicts, and the difference is whose program is running.
DPSTUB='dataplane_ok() { NDT_DATAPLANE_WHY=""; return 1; }'
OUT="$(drive_v "$DPSTUB"$'\n'"verify_dataplane_reading h1 10.0.2.2 'sha'")"
has   "  the reading function itself warns rather than errs" "a READING, not a verdict" "$OUT"
check "  and returns 0 whatever the ping did"             "0" "$(rc_of "$OUT")"
OUT="$(drive_v "$DPSTUB"$'\n'"verify_dataplane h1 10.0.2.2 'the hint'")"
has   "🔴 while verify_dataplane still calls it a fault"  "fabric is up but not forwarding" "$OUT"
check "  and still returns 1"                             "1" "$(rc_of "$OUT")"
OUT="$(vp4 "$SS_GOOD" ndtwin foreign:1,2,3,4 'DP_RC=2')"
has   "  an unanswerable ping is still NOT tested"        "forwarding NOT tested" "$OUT"
check "  and does not fail the bring-up either"           "0" "$(rc_of "$OUT")"

# --- every other kind takes today's path, to the byte -----------------------------------
# 🔴 The discriminator: `PINGED` comes from the STUBBED verify_dataplane, so its presence proves
# the old branch ran and its absence proves the reading branch did.
for kind in '' none ndtwin unreadable; do
    OUT="$(vp4 "$SS_GOOD" ndtwin "$kind" 'PATHS_ANSWER=12')"
    has   "  pipeline kind '${kind:-<empty>}' still counts paths" "12/12 destination paths (stable)" "$OUT"
    has   "  and still pings through verify_dataplane"    "PINGED h1 -> 10.0.2.2" "$OUT"
    hasnt "  and says nothing about a package pipeline"   "package pipeline: NDTwin discovered no links" "$OUT"
done
OUT="$(vp4 "$SS_GOOD" external foreign:1,2,3,4)"
check "🔴 external outranks foreign, and is unchanged"    "0" "$(rc_of "$OUT")"
has   "  the external sentence, not the package one"     "this package declares an external control" "$OUT"
has   "  and the EMPTY caveat"                            "this fabric is up and EMPTY" "$OUT"
hasnt "  no entries gate on a plane nothing was pushed to" "table entries:" "$OUT"

# --- up_p4 is what hands verify_p4 the answer -------------------------------------------
reset_fix
OUT="$(drive "NDT_APP_DIR=$(q "$PKG_FOREIGN"); up_p4")"
has   "🔴 up_p4 passes the package's pipeline kind on"    "mode=ndtwin pipe=foreign:1" "$OUT"
reset_fix
OUT="$(drive "NDT_APP_DIR=$(q "$PKG_OK"); up_p4")"
has   "  an all-NDTwin package passes 'ndtwin'"           "mode=ndtwin pipe=ndtwin" "$OUT"
reset_fix
OUT="$(drive "up_p4 4")"
has   "🔴 and a baseline round passes no kind at all"     "mode=<none> pipe=<none>" "$OUT"

# --- 'ndt status' does not want paths it knows nobody installed -------------------------
# The same rule as the sampling rate two sections up, on the other number this report gets out of
# a package fabric. `hosts * (hosts - 1)` is what NDTwin's own control plane installs after LLDP;
# on this fabric there was no LLDP, so the shortfall is about something never attempted.
PROXY_STUBS='
port_open() { [[ "$1" == 8081 ]]; }
curl() { echo "{}"; }
json_len() { echo 4; }
'
reset_fix
OUT="$(drive "NDT_APP_DIR=$(q "$PKG_FOREIGN"); up_p4")"
OUT="$(run_status --check "$PROXY_STUBS")"
has   "🔴 a package fabric is told the count is not a reading"    "4 destination paths reported; not a count of installed routes" "$OUT"
has   "  naming the dpid and the step the proxy skipped"  "the package's program on dpid 1, proxy skipped lldp_discovery" "$OUT"
hasnt "🔴 and the shortfall is NOT a --check problem"     "proxy reports 4 destination paths, want" "$OUT"
check "  so --check still exits 0"                        "0" "$(rc_of "$OUT")"
# [Co-developed with claude code -- Adam] (09-28) An external control plane on its own pipeline
# reports NO path (its forwarding is its controller's), so the row says none is expected there --
# and does not call the number the twin's guess, which it no longer is.
reset_fix
OUT="$(drive "NDT_APP_DIR=$(q "$PKG_EXT_OWN"); up_p4")"
OUT="$(run_status --check "$PROXY_STUBS")"
has   "🔴 an external plane on its own pipeline expects no path" "4 destination paths reported; none expected -- an external control plane on dpid 1" "$OUT"
hasnt "  and does not call its count the twin's guess"   "the twin's guess" "$OUT"
hasnt "  nor a shortfall --check problem"                "proxy reports 4 destination paths, want 12" "$OUT"
# [Co-developed with claude code -- Adam] ...but a count there IS the guess coming back (a
# reported nit): flagged, and a --check problem. Zero is the designed answer, and quiet.
has   "🔴 a nonzero count on an external plane is flagged"  "!! 4 path(s) on an external control plane, where the proxy reports none" "$OUT"
has   "🔴 and is a --check problem"                         "proxy reports 4 destination paths on an external control plane, want 0" "$OUT"
check "  so --check exits 1 on it"                        "1" "$(rc_of "$OUT")"
reset_fix
OUT="$(drive "NDT_APP_DIR=$(q "$PKG_EXT_OWN"); up_p4")"
OUT="$(run_status --check "${PROXY_STUBS/echo 4/echo 0}")"
has   "  zero paths on an external plane: the designed answer" "0 destination paths reported; none expected -- an external control plane" "$OUT"
hasnt "🔴 and not flagged"                                   "path(s) on an external control plane, where the proxy reports none" "$OUT"
reset_fix
OUT="$(drive "NDT_APP_DIR=$(q "$PKG_OK"); up_p4")"
OUT="$(run_status --check "$PROXY_STUBS")"
has   "  an NDTwin-pipeline package still wants twelve"   "4 destination paths (want 12 for 4 hosts)" "$OUT"
has   "🔴 and the shortfall IS a problem there"           "proxy reports 4 destination paths, want 12" "$OUT"
check "  so --check exits 1 on it"                        "1" "$(rc_of "$OUT")"

# =============================================================================================
section "17. 🔴 external: the liveness numbers are a READING and the probe is the gate"
# =============================================================================================
# Live 2026-09-18, live-p1/03 printed `kernel: 3 switches, 3 up` and its OWN `ndt status` one second
# later read `0 up, 3 enabled`. Nothing about the fabric changed in that second: under `mode:
# external` the proxy pushes no pipeline, the liveness probe is a GetForwardingPipelineConfig, a
# bmv2 with no program answers FAILED_PRECONDITION, and the twin's own policy calls such a switch
# Down. The only writer of isUp there is the proxy's inform_switch_entered background retry (30 x 10
# s, and it does not look at read_only), which the kernel's 1 Hz pingWorker undoes a second later.
# `3 up` was one read landing between two races -- so waiting longer only buys another ticket in the
# same lottery.
#
# 🔴 SO THE GATE MOVES TO A QUESTION WITH A MECHANICAL ANSWER: is every switch the model
# declares in the proxy's report, and did its probe get ANSWERED? FAILED_PRECONDITION is an
# answer -- the process is alive and talking P4Runtime and has no program, which is the designed
# state. UNAVAILABLE, a probe that raised, a missing dpid, or a probe that never completes are
# silence, and silence stays red.

# mkprobe <file> <dpid>:<true|false|null>:<detail>... -- a switch_state whose subject is probes.
# `-` for the detail means the key is absent altogether.
mkprobe() {
    local f="$1"; shift
    python3 - "$f" "$@" <<'PYP'
import json, sys
d = {"status": "success", "control_plane": {"mode": "external", "skipped": []}, "switches": {}}
for spec in sys.argv[2:]:
    dpid, word, detail = spec.split(":", 2)
    s = {"probe_ok": {"true": True, "false": False, "null": None}[word]}
    if detail != "-":
        s["probe_detail"] = detail
    d["switches"][dpid] = s
json.dump(d, open(sys.argv[1], "w"), indent=1)
PYP
}
FP="FAILED_PRECONDITION: No forwarding pipeline config set for this device"
P_ALL="$FIX/p_all.json"      ; mkprobe "$P_ALL"   "1:false:$FP" "2:false:$FP" "3:false:$FP"
P_PROG="$FIX/p_prog.json"    ; mkprobe "$P_PROG"  "1:true:answered GetForwardingPipelineConfig" \
                                                  "2:true:answered GetForwardingPipelineConfig" \
                                                  "3:true:answered GetForwardingPipelineConfig"
P_MISS="$FIX/p_miss.json"    ; mkprobe "$P_MISS"  "1:false:$FP" "2:false:$FP"
P_UNAV="$FIX/p_unav.json"    ; mkprobe "$P_UNAV"  "1:false:$FP" \
                                                  "2:false:UNAVAILABLE: failed to connect to all addresses" \
                                                  "3:false:$FP"
P_NULL="$FIX/p_null.json"    ; mkprobe "$P_NULL"  "1:null:-" "2:null:-" "3:null:-"

# 🔴 A SWITCH_STATE THAT CHANGES BETWEEN READS, which is the only way to tell a bounded re-read
# from a single read. `SS_SEQ` is one file per call, the last repeating; the counter is a file
# because every curl runs inside a command substitution.
# 🔴 verify_p4_graph IS LEFT REAL HERE. The first draft stubbed it, and mutate_ndt_app_package's
# M36 -- external judged on `N up` again -- then SURVIVED against the one cell that is supposed
# to be about exactly that: a stub cannot be reddened by a mutation inside the function it
# replaced. The graph now comes off a fixture through the same `curl` stub the probes do.
ESTUB='
verify_dataplane() { echo "PINGED $1 -> $2"; return 0; }
verify_p4_telemetry() { echo "TELEMETRY CHECKED pipe=${1:-<none>}"; return ${TEL_RC:-0}; }
fabric_host_count() { echo 3; }
json_len() { echo 0; }
sleep() { :; }
ss_next() {
    local i seq
    i="$(cat "'"$FIX"'/ss.n" 2>/dev/null)"; i="${i:-0}"
    echo "$(( i + 1 ))" > "'"$FIX"'/ss.n"
    read -r -a seq <<< "$SS_SEQ"
    cat "${seq[i]:-${seq[$(( ${#seq[@]} - 1 ))]}}"
}
curl() { printf "%s\n" "$*" >> "'"$FIX"'/ecurl.log"
         case "$*" in
             */p4/switch_state)  ss_next ;;
             */get_graph_data)   printf %s "$GRAPH_JSON" ;;
             *)                  echo "{}" ;;
         esac; }
'
evp4() {   # evp4 <SS_SEQ> [<extra shell>] -- verify_p4 over PKG_EXT (3 switches), mode external
    rm -f "$FIX/ss.n"; : > "$FIX/ecurl.log"
    drive_v "$ESTUB"$'\n'"GRAPH_JSON=$(q "$(mkgraph_down 3 3)"); SS_SEQ='$1'; ${2:-:}
verify_p4 '$PKG_EXT/ndtwin/topology.json' 6 external"
}
ss_reads() {
    local n; n="$(/usr/bin/grep -c 'p4/switch_state' "$FIX/ecurl.log" 2>/dev/null)"
    [[ "$n" =~ ^[0-9]+$ ]] || n=0
    printf '%s' "$n"
}

# --- the designed state: three alive switches, none carrying a program ------------------------
OUT="$(evp4 "$P_ALL")"
check "🔴 an external fabric with 0 up is GREEN"         "0" "$(rc_of "$OUT")"
has   "🔴 because the probe is what was gated"           "proxy: 3/3 switches answered the liveness probe" "$OUT"
has   "  and it says why none of them has a pipeline"    "no pipeline loaded on any of them, by design" "$OUT"
has   "  the verdict word is unchanged"                  "up. ready" "$OUT"
hasnt "🔴 and NOTHING calls the fabric broken"           "XX" "$OUT"

# --- the reading, which is the half that made the defect visible ------------------------------
GSTUB='
curl() { printf %s "$GRAPH_JSON"; }
fabric_host_count() { echo 3; }
'
OUT="$(drive_v "$GSTUB"$'\n'"GRAPH_JSON=$(q "$(mkgraph_down 3 3)")
verify_p4_graph '$PKG_EXT/ndtwin/topology.json' external")"
check "🔴 verify_p4_graph under external is green at 0 up" "0" "$(rc_of "$OUT")"
has   "  the switch COUNT is still reported as a gate"   "kernel: 3 switches in the graph" "$OUT"
has   "🔴 and up/enabled are named a READING"            "kernel liveness: 0/3 up, 0/3 enabled -- a READING, not a" "$OUT"
has   "🔴 BOTH numbers, because it took the pair to see it" "0/3 up, 0/3 enabled" "$OUT"
has   "  naming the policy that decides it"              "p4LivenessFor" "$OUT"
has   "  and what would change it"                       "within ~3 s of the controller loading a program" "$OUT"
hasnt "  no second line about the same number"           "is_enabled=0/3" "$OUT"
# The switch COUNT is still a gate on this plane.
OUT="$(drive_v "$GSTUB"$'\n'"GRAPH_JSON=$(q "$(mkgraph_down 2 3)")
verify_p4_graph '$PKG_EXT/ndtwin/topology.json' external")"
check "🔴 two switches under a three-switch model still FAILS" "1" "$(rc_of "$OUT")"
has   "  naming both numbers"                            "kernel: 2 switches in the graph (model declares 3)" "$OUT"
OUT="$(drive_v "$GSTUB"$'\n'"GRAPH_JSON=$(q "$(mkgraph_down 3 3)")
verify_p4_graph '$PKG_EXT/ndtwin/topology.json' external")"
check "  and three under three passes"                   "0" "$(rc_of "$OUT")"

# 🔴 THE CONTROL: the reading is external-only. On NDTwin's own pipeline a fabric with 0 up is
# still a fabric NDTwin failed to bring up, and it is still red with the words it always had.
OUT="$(drive_v "$GSTUB"$'\n'"GRAPH_JSON=$(q "$(mkgraph_down 3 3)")
verify_p4_graph '$PKG_EXT/ndtwin/topology.json'")"
check "🔴 the SAME graph on the baseline path is still red" "1" "$(rc_of "$OUT")"
has   "  in the words it always had"                     "kernel: 3 switches, 0 up (want 3/3)" "$OUT"
hasnt "  and says nothing about a reading"               "a READING, not a" "$OUT"

# --- the probe gate's red cases ---------------------------------------------------------------
OUT="$(evp4 "$P_MISS")"
check "🔴 a dpid the proxy never built a client for is red" "1" "$(rc_of "$OUT")"
has   "  naming the dpid"                                "switch 3 is not in /p4/switch_state at all" "$OUT"
has   "  and the bring-up is not verified"               "but not verified" "$OUT"
OUT="$(evp4 "$P_UNAV")"
check "🔴 a switch that could not be reached is red"     "1" "$(rc_of "$OUT")"
has   "  naming the dpid and what it said"               "switch 2 did not answer the liveness probe: UNAVAILABLE" "$OUT"
hasnt "  and does not report the fabric as answered"     "3/3 switches answered" "$OUT"

# --- the bounded re-read ------------------------------------------------------------------------
OUT="$(evp4 "$P_NULL")"
check "🔴 a probe that never completes is red, not green" "1" "$(rc_of "$OUT")"
has   "  and says which question went unanswered"        "did not answer the liveness probe: no probe yet" "$OUT"
check "🔴 after the bounded re-read, not one look"       "5" "$(ss_reads)"
OUT="$(evp4 "$P_NULL $P_NULL $P_ALL")"
check "🔴 a probe that lands on the third read is GREEN" "0" "$(rc_of "$OUT")"
has   "  and the fabric is reported as answered"         "3/3 switches answered the liveness probe" "$OUT"
check "🔴 which took exactly three reads"                "3" "$(ss_reads)"

# --- "unchecked is not passed", on the two inputs this gate cannot do without -------------------
P_JUNK="$FIX/p_junk.json"; printf 'not json at all\n' > "$P_JUNK"
OUT="$(evp4 "$P_JUNK")"
check "🔴 an unreadable switch_state is RED, not a pass"  "1" "$(rc_of "$OUT")"
has   "  and says the question could not be asked"       "gave no readable switch report" "$OUT"
has   "  and why that is a failure"                      "An unchecked gate is a" "$OUT"
OUT="$(drive_v "$ESTUB"$'\n'"GRAPH_JSON=$(q "$(mkgraph_down 3 3)"); SS_SEQ='$P_ALL'
verify_p4_probes '$FIX/no-such-model.json'")"
check "🔴 a model whose dpids cannot be read is RED too"  "1" "$(rc_of "$OUT")"
has   "  naming what it could not read"                  "cannot read the switch dpids" "$OUT"

# --- a fabric whose controller has already run --------------------------------------------------
OUT="$(evp4 "$P_PROG")"
check "  three switches already carrying a program pass" "0" "$(rc_of "$OUT")"
has   "🔴 and the line says so instead of 'by design'"   "3 of them already carry a pipeline" "$OUT"
hasnt "  not the no-pipeline sentence"                   "no pipeline loaded on any of them" "$OUT"

# --- 'ndt status --check' does not call an external fabric broken --------------------------------
# ndt:5594 raised `N switch(es) are down` for any g_up < g_sw. Between `ndt up` and the
# exercise's controller that is every reading of this report, about a fabric behaving exactly as
# its package asked.
DOWN_STUBS='
http_get_graph() { echo "{}"; }
graph_summary() { echo "3 0 0 0 3 12 0 0"; }
port_open() { [[ "$1" == 8000 ]]; }
'
reset_fix
OUT="$(drive "NDT_APP_DIR=$(q "$PKG_EXT"); up_p4")"
OUT="$(run_status --check "$DOWN_STUBS")"
has   "  the report still prints the numbers"            "switches       0 up, 0 enabled" "$OUT"
has   "🔴 and says they are a reading"                   "up/enabled above is a READING, not a verdict" "$OUT"
hasnt "🔴 and --check does NOT call the fabric broken"   "switch(es) are down" "$OUT"
reset_fix
OUT="$(drive "NDT_APP_DIR=$(q "$PKG_OK"); up_p4")"
OUT="$(run_status --check "$DOWN_STUBS")"
has   "🔴 while an NDTwin-pipeline fabric with 0 up IS a problem" "3 switch(es) are down" "$OUT"
hasnt "  and gets no reading line"                       "up/enabled above is a READING" "$OUT"
reset_fix
OUT="$(run_status --check "$DOWN_STUBS")"
has   "  and so is the baseline fabric with no package"  "3 switch(es) are down" "$OUT"

# =============================================================================================
section "18. 🔴 --telemetry, and the knob ndt is the only writer of"
# =============================================================================================
# p4_proxy/mininet/telemetry_override carries one of `auto none cooperative link` and decides
# where a bmv2 switch's sFlow samples come from. Three readers act on it -- the topology script,
# the proxy and this script -- so a bring-up that wrote one word while its proxy read another is
# the 2026-08-21 two-trees defect with a new file in it.
#
# 🔴 THE THREE THINGS THAT MUST NOT HAPPEN, and they are what this section is:
#   * a REFUSED bring-up must not have chosen a telemetry source on its way out;
#   * omitting --telemetry must not be read as `auto`: it means "whatever the package declares",
#     and writing `auto` over a package that asked for `link` would overrule it silently;
#   * a word this script does not know must not fall back to anything. The proxy refuses to
#     start on it, so a bring-up that quietly wrote `auto` instead would build a fabric the
#     operator did not ask for.
TELKNOB="$FIX/p4_proxy/mininet/telemetry_override"
# one_of <shell> -- the first line a driven expression printed. The resolver functions answer
# with exactly one word, and the RC= line drive() appends is not part of the answer.
one_of() { drive "$1" | /usr/bin/grep -v '^RC=' | head -1; }
tel_state() {   # absent | <the word it names>
    [[ -e "$TELKNOB" ]] || { echo absent; return; }
    local line
    while read -r line; do
        line="${line#"${line%%[![:space:]]*}"}"
        [[ -z "$line" || "$line" == \#* ]] && continue
        printf '%s' "${line%%[[:space:]]*}"; return
    done < "$TELKNOB"
    echo empty
}
# [Co-developed with claude code -- Adam] tel_check is `check` for a cell that reads the knob after a
# bring-up. When it fails it also prints what the cell saw: the word tel_state returned, the knob file
# itself, and what the bring-up printed, so a failure in the log can be read without rerunning it.
# The verdict and the counters are check's own; the extra lines are printed only on a failure.
tel_check() {   # <name> <expected> <the bring-up's captured output>
    local before=$FAIL got
    got="$(tel_state)"
    check "$1" "$2" "$got"
    (( FAIL > before )) || return 0
    printf '             tel_state returned: [%s]\n' "$got"
    if [[ -e "$TELKNOB" ]]; then
        printf '             knob file %s:\n' "$TELKNOB"; sed 's/^/               | /' "$TELKNOB"
    else
        printf '             knob file %s: absent\n' "$TELKNOB"
    fi
    printf '             bring-up output:\n'; sed 's/^/               | /' <<<"$3"
}
# A package that declares its own telemetry source, and one that declares a word nobody knows.
mkpkg "$FIX/packages/tel-link" ndtwin 4 4
python3 - "$FIX/packages/tel-link/package.json" link <<'PYT'
import json, sys
d = json.load(open(sys.argv[1])); d["telemetry"] = {"source": sys.argv[2]}
json.dump(d, open(sys.argv[1], "w"), indent=2, sort_keys=True)
PYT
PKG_TEL="$FIX/packages/tel-link"
mkpkg "$FIX/packages/tel-junk" ndtwin 4 4
python3 - "$FIX/packages/tel-junk/package.json" sideways <<'PYT'
import json, sys
d = json.load(open(sys.argv[1])); d["telemetry"] = {"source": sys.argv[2]}
json.dump(d, open(sys.argv[1], "w"), indent=2, sort_keys=True)
PYT
PKG_TELJUNK="$FIX/packages/tel-junk"

# --- the flag parser ---------------------------------------------------------------------
OUT="$(drive 'up_take_app_flag p4 --telemetry link; echo "TEL=$NDT_TELEMETRY"; echo "LEFT=${NDT_UP_ARGV[*]}"')"
has   "--telemetry <word> is lifted out of argv"          "TEL=link" "$OUT"
has   "  and the plane is left behind for resolve_up_target" "LEFT=p4" "$OUT"
OUT="$(drive 'up_take_app_flag p4 --telemetry=none; echo "TEL=$NDT_TELEMETRY"')"
has   "--telemetry=<word> means the same thing"           "TEL=none" "$OUT"
OUT="$(drive 'up_take_app_flag p4; echo "TEL=[$NDT_TELEMETRY]"')"
has   "🔴 no flag leaves it EMPTY, which is not 'auto'"   "TEL=[]" "$OUT"
OUT="$(drive 'up_take_app_flag p4 --telemetry')"
check "--telemetry with no value is a usage error"        "2" "$(rc_of "$OUT")"
has   "  and says what it wanted"                         "ndt up --telemetry needs one of" "$OUT"
OUT="$(drive 'up_take_app_flag p4 --telemetry=')"
check "🔴 an EMPTY value is a usage error, not the default" "2" "$(rc_of "$OUT")"
has   "  saying why an empty value is not 'no flag'"      "an empty value is not 'no flag'" "$OUT"
OUT="$(drive 'up_take_app_flag p4 --telemetry sideways')"
check "🔴 a word that is not a source is a usage error"   "2" "$(rc_of "$OUT")"
has   "  naming the four it accepts"                      "auto none cooperative link" "$OUT"
OUT="$(drive "up_take_app_flag p4 --app $(q "$PKG_OK") --telemetry link; echo \"DIR=\$NDT_APP_DIR\"; echo \"TEL=\$NDT_TELEMETRY\"")"
has   "  both flags together: the package"                "DIR=$PKG_OK" "$OUT"
has   "  and the source"                                  "TEL=link" "$OUT"

# 🔴 THE PLANE CHECK, through the real dispatch. The OVS plane samples on its bridges and reads
# nothing from this file, so an accepted-and-ignored --telemetry would build a 128-host OVS
# fabric while the operator believed they had chosen a telemetry source for it.
OVSOUT3="$(cd "$FIX" && NDT_OWNER=t bash "$NDT" up ovs --telemetry link 2>&1)"; OVSRC3=$?
check "🔴 --telemetry on the OVS plane is refused"        "2" "$OVSRC3"
has   "  saying it is a P4 flag"                          "--telemetry is a P4 flag" "$OVSOUT3"
has   "  and what to type instead"                        "ndt up p4 --telemetry link" "$OVSOUT3"

# --- what the bring-up writes -------------------------------------------------------------
reset_fix; rm -f "$TELKNOB"
OUT="$(drive "NDT_TELEMETRY=link; NDT_APP_DIR=$(q "$PKG_OK"); up_p4")"
tel_check "🔴 the flag is what lands in the knob"             "link" "$OUT"
has   "  and the bring-up says so on its own banner"      "telemetry    link" "$OUT"

reset_fix; rm -f "$TELKNOB"
OUT="$(drive "NDT_APP_DIR=$(q "$PKG_TEL"); up_p4")"
tel_check "🔴 with no flag the PACKAGE decides"               "link" "$OUT"

reset_fix; rm -f "$TELKNOB"
OUT="$(drive "NDT_TELEMETRY=none; NDT_APP_DIR=$(q "$PKG_TEL"); up_p4")"
tel_check "🔴 and the flag outranks the package"              "none" "$OUT"

# 🔴 `auto` IS THE ABSENT FILE, so applying it REMOVES one rather than writing the word into
# it. telemetry_knob_word answers `absent` for a missing file and the resolver turns that into
# `auto`, so a file containing `auto` says exactly what its own absence already said -- and
# `ndt` already works this way one knob over: app_knob_clear removes app_package_override for a
# baseline bring-up instead of writing "none" into it.
reset_fix; rm -f "$TELKNOB"
OUT="$(drive "NDT_APP_DIR=$(q "$PKG_OK"); up_p4")"
tel_check "  a package that declares nothing leaves no knob"  "absent" "$OUT"
has   "  and the banner says which state that is"         "telemetry    auto" "$OUT"

reset_fix; rm -f "$TELKNOB"
OUT="$(drive 'up_p4 4')"
tel_check "  and so does the baseline fabric"                 "absent" "$OUT"

# 🔴 THE WORD IS APPLIED EVERY TIME, AND FOR `auto` THAT IS A REMOVAL. The alternative -- leave
# the file alone when nothing was asked for -- makes this bring-up inherit the last one's choice
# with nothing on screen saying so, which is the failure mode host_count_override has a banner
# row for.
reset_fix
printf 'link\n' > "$TELKNOB"
OUT="$(drive 'up_p4 4')"
tel_check "🔴 a stale knob does NOT survive a bring-up that asked for nothing" "absent" "$OUT"
has   "  and the removal is said out loud"                "cleared p4_proxy/mininet/telemetry_override" "$OUT"

reset_fix
printf 'link\n' > "$TELKNOB"
OUT="$(drive 'NDT_TELEMETRY=auto; up_p4 4')"
tel_check "  --telemetry auto clears it too"                  "absent" "$OUT"

# 🔴 A DECLARED WORD THAT IS NOT A SOURCE IS A REFUSAL, not a fall back to auto.
reset_fix; rm -f "$TELKNOB"
OUT="$(drive "NDT_APP_DIR=$(q "$PKG_TELJUNK"); up_p4")"
check "🔴 a package declaring a word nobody knows refuses" "1" "$(rc_of "$OUT")"
has   "  naming the word and the four it accepts"         "telemetry.source 'sideways', which is not one of" "$OUT"
tel_check "🔴 and nothing was written"                        "absent" "$OUT"
check "  and no fabric was started"                       "sudo=0 stack=0" "$(touched)"
# [Co-developed with claude code -- Adam] "Nothing was written" has to hold for the other files
# this bring-up had already moved when it refused: the app knob it pointed at the package, and
# up.target. With a knob and a target from an earlier bring-up in place, both are put back.
check "🔴 the app knob this run wrote is not left behind"  "absent" "$(knob_state)"
check "🔴 and neither is an up.target"                      "absent" "$([[ -e "$FIX/.test_run/up.target" ]] && echo present || echo absent)"
reset_fix; rm -f "$TELKNOB"; plant_knob
printf 'plane=ovs\nhosts=4\nby=an-earlier-bring-up\n' > "$FIX/.test_run/up.target"
UT_SEED="$(sha256sum < "$FIX/.test_run/up.target")"
OUT="$(drive "NDT_APP_DIR=$(q "$PKG_TELJUNK"); up_p4")"
check "  refused again over an earlier bring-up's files"  "1" "$(rc_of "$OUT")"
check "🔴 the earlier app knob is back"                    "$PKG_OK" "$(knob_state)"
check "🔴 and the earlier up.target is back, byte for byte" "$UT_SEED" "$(sha256sum < "$FIX/.test_run/up.target" 2>/dev/null)"
has   "  and the put-back names its reason"               "the package's telemetry source is not one this script knows" "$OUT"
# ...and when the app knob write itself fails: up.target is back and the earlier knob is not lost.
reset_fix; rm -f "$TELKNOB"; plant_knob
printf 'plane=ovs\nhosts=4\nby=an-earlier-bring-up\n' > "$FIX/.test_run/up.target"
KNOB_SEED="$(sha256sum < "$KNOB")"
OUT="$(drive "app_knob_write() { return 1; }; NDT_APP_DIR=$(q "$PKG_OK"); up_p4")"
check "  an app knob that cannot be written refuses"      "1" "$(rc_of "$OUT")"
check "🔴 the earlier up.target is back, byte for byte"    "$UT_SEED" "$(sha256sum < "$FIX/.test_run/up.target" 2>/dev/null)"
check "🔴 and the earlier app knob is untouched"           "$KNOB_SEED" "$(sha256sum < "$KNOB" 2>/dev/null)"
has   "  and the put-back names its reason"               "the app package knob could not be written" "$OUT"
# ...and when the real writer moves the new knob into place and then fails its read-back (the stub
# makes app_knob_dir disagree): the new file is already there, and the earlier one comes back.
reset_fix; rm -f "$TELKNOB"
printf '# written by ndt up p4 --app at 2026-10-30T00:00:00Z\n%s\n' "$PKG_TELJUNK" > "$KNOB"
printf 'plane=ovs\nhosts=4\nby=an-earlier-bring-up\n' > "$FIX/.test_run/up.target"
KNOB_SEED="$(sha256sum < "$KNOB")"
OUT="$(drive "app_knob_dir() { echo not-the-package; }; NDT_APP_DIR=$(q "$PKG_OK"); up_p4")"
check "  an app knob that fails its read-back refuses"    "1" "$(rc_of "$OUT")"
has   "  by the writer's own message"                      "did NOT take" "$OUT"
check "🔴 the earlier app knob is back, byte for byte"     "$KNOB_SEED" "$(sha256sum < "$KNOB" 2>/dev/null)"
check "🔴 and the earlier up.target is back too"            "$UT_SEED" "$(sha256sum < "$FIX/.test_run/up.target" 2>/dev/null)"

# 🔴 A REFUSED BRING-UP MUST NOT HAVE CHOSEN A SOURCE. The pre-flight refusal is above every
# write, and this is the same assertion section 3 makes about the app knob.
reset_fix; rm -f "$TELKNOB"
touch "$PREFLIGHT_FAIL"
OUT="$(drive "NDT_TELEMETRY=link; NDT_APP_DIR=$(q "$PKG_BAD"); up_p4")"
tel_check "🔴 a FAILED pre-flight leaves the telemetry knob alone" "absent" "$OUT"
rm -f "$PREFLIGHT_FAIL"

# --- `ndt down` and `ndt clean` remove it once the fabric is gone ---------------------------
# [Co-developed with claude code -- Adam]
# The knob describes the fabric an `ndt up p4` built, so it goes on the readings that clear
# .test_run/up.target: none of the fabric left (this fixture has no bmv2, no Mininet process and
# no topo session). Every `ndt up p4` writes the word it resolves, so no bring-up relied on the
# file outliving a teardown. A fabric still running keeps it: tests/shell/test_ndt_up_down_robust.sh
# section 37 has those cells.
reset_fix
printf 'link\n' > "$TELKNOB"
OUT="$(NDT_OWNER=t drive 'cmd_down')"
tel_check "🔴 'ndt down' removes the telemetry knob once the fabric is gone" "absent" "$OUT"
printf 'link\n' > "$TELKNOB"
OUT="$(NDT_OWNER=t drive 'cmd_clean')"
tel_check "  and 'ndt clean' removes it too"                  "absent" "$OUT"
rm -f "$TELKNOB"

# --- stack.sh's start_bg fingerprint ----------------------------------------------------------
#
# 🔴 THE PROXY READS THREE FILES AT IMPORT AND NONE OF THEM IS ON ITS COMMAND LINE. `ndt up p4
# --telemetry cooperative` and then `--telemetry link` produce two proxies with identical argv,
# one writing clone sessions and registering switches for sFlow and one deliberately doing
# neither -- and start_bg would reuse the first. Every link-usage number afterwards would then
# be describing a proxy nobody asked for, which is the measured 128-vs-4 failure with a third
# file behind it.
#
# 🔴 THE PRODUCTION EXPRESSION IS EVALUATED, not a copy of it. The assignment is lifted out of
# stack.sh by its own text and run with KERNEL_DIR pointed at the fixture, so a cell here cannot
# agree with a fingerprint stack.sh no longer builds.
stack_identity() {   # stack_identity <tree> -- START_BG_IDENTITY as stack.sh builds it
    local assign
    assign="$(sed -n '/START_BG_IDENTITY="hosts=/,/topo=\$topo[^"]*" \\$/p' "$STACK")"
    assign="${assign%\\}"
    [[ -n "$assign" ]] || { echo "NO-ASSIGNMENT-IN-stack.sh"; return; }
    bash -c "KERNEL_DIR=$(q "$1"); topo=/model.json
$assign
printf '%s\n' \"\$START_BG_IDENTITY\""
}
reset_fix; rm -f "$TELKNOB"
OUT="$(drive "NDT_TELEMETRY=link; NDT_APP_DIR=$(q "$PKG_OK"); up_p4")"
IDENT="$(stack_identity "$FIX")"
has   "🔴 the start_bg fingerprint carries the telemetry source" "telemetry=link" "$IDENT"
has   "  beside the host count"                           "hosts=4" "$IDENT"
has   "  and the app package"                             "app=$PKG_OK" "$IDENT"
has   "  and the model"                                   "topo=/model.json" "$IDENT"
reset_fix; rm -f "$TELKNOB"
IDENT="$(stack_identity "$FIX")"
has   "  an absent knob leaves the field empty, not missing" "telemetry= topo=" "$IDENT"

# 🔴 AND THE PROXY'S LISTEN ADDRESS. NDTWIN_PROXY_HOST reaches the proxy through the environment,
# not argv, so two proxies started with and without it have identical argv: after an opt-in to
# 0.0.0.0 a plain `ndt up p4` would reuse the wide-open one ("already running, same command"),
# and the reverse. The fingerprint is what tells them apart. [Co-developed with claude code -- Adam]
IDENT_DEFAULT="$(unset NDTWIN_PROXY_HOST; stack_identity "$FIX")"
IDENT_WIDE="$(export NDTWIN_PROXY_HOST=0.0.0.0; stack_identity "$FIX")"
IDENT_PAD="$(export NDTWIN_PROXY_HOST='  0.0.0.0 '; stack_identity "$FIX")"
has   "🔴 the start_bg fingerprint carries the listen address"  "proxy_host=0.0.0.0 " "$IDENT_WIDE"
has   "  an unset variable leaves the field empty, not missing" "proxy_host= app=" "$IDENT_DEFAULT"
check "🔴 a changed value is a different fingerprint, so start_bg restarts the proxy" "differs" \
      "$([[ "$IDENT_DEFAULT" != "$IDENT_WIDE" ]] && echo differs || echo SAME)"
check "  the value is stripped as the proxy strips it, so padding is not a restart" "$IDENT_WIDE" "$IDENT_PAD"

# 🔴 AND THE FABRIC IT WAS STARTED OVER. `ndt up p4` exports NDT_FABRIC_ID, the `<digest>:<nonce>`
# of the build record of the fabric that is running, and both fingerprints carry it: a package
# edited in place changes the digest, and a fabric rebuilt from the same inputs changes the nonce,
# so in both cases the proxy and the kernel are restarted over the fabric that is there now
# instead of being kept "because the command is the same". Run by hand there is no id, and the
# field is empty rather than missing. [Co-developed with claude code -- Adam]
kernel_identity() {   # kernel_identity <model file> -- the kernel's START_BG_IDENTITY as stack.sh builds it
    local assign
    assign="$(grep -F 'START_BG_IDENTITY="topology_sha256=' "$STACK")"
    assign="${assign%\\}"
    [[ -n "$assign" ]] || { echo "NO-ASSIGNMENT-IN-stack.sh"; return; }
    bash -c "topo=$(q "$1")
$assign
printf '%s\n' \"\$START_BG_IDENTITY\""
}
IDENT_A="$(export NDT_FABRIC_ID=aaaa:1111; stack_identity "$FIX")"
IDENT_B="$(export NDT_FABRIC_ID=aaaa:2222; stack_identity "$FIX")"
IDENT_NOID="$(unset NDT_FABRIC_ID; stack_identity "$FIX")"
has   "🔴 the proxy's start_bg fingerprint carries the fabric id"     "fabric=aaaa:1111" "$IDENT_A"
has   "  after the model, which it still carries"                     "topo=/model.json fabric=aaaa:1111" "$IDENT_A"
check "  with no id (stack.sh run by hand) the field is empty, not missing" "fabric=" "${IDENT_NOID##* }"
check "🔴 a rebuilt fabric (same digest, new nonce) is a different fingerprint, so the proxy restarts" "differs" \
      "$([[ "$IDENT_A" != "$IDENT_B" ]] && echo differs || echo SAME)"
MODEL_ONE="$FIX/kernel_model_one.json"; MODEL_COPY="$FIX/kernel_model_copy.json"
printf '{"nodes": []}\n' > "$MODEL_ONE"; cp "$MODEL_ONE" "$MODEL_COPY"
KID_ONE="$(export NDT_FABRIC_ID=aaaa:1111; kernel_identity "$MODEL_ONE")"
KID_COPY="$(export NDT_FABRIC_ID=aaaa:1111; kernel_identity "$MODEL_COPY")"
printf '{"nodes": [1]}\n' > "$MODEL_ONE"            # the SAME path, new bytes
KID_EDITED="$(export NDT_FABRIC_ID=aaaa:1111; kernel_identity "$MODEL_ONE")"
printf '{"nodes": []}\n' > "$MODEL_ONE"
KID_REBUILT="$(export NDT_FABRIC_ID=aaaa:2222; kernel_identity "$MODEL_ONE")"
KID_NOID="$(unset NDT_FABRIC_ID; kernel_identity "$MODEL_ONE")"
has   "🔴 the kernel's start_bg fingerprint carries the model's content hash" "topology_sha256=$(sha256sum "$MODEL_ONE" | cut -d' ' -f1)" "$KID_ONE"
has   "  and the fabric id"                                           "fabric=aaaa:1111" "$KID_ONE"
check "🔴 a model edited in place (same path, new bytes) is a different fingerprint, so the kernel restarts" "differs" \
      "$([[ "$KID_ONE" != "$KID_EDITED" ]] && echo differs || echo SAME)"
check "  a copy of the model (new path, same bytes) is the same fingerprint" "$KID_ONE" "$KID_COPY"
check "🔴 a rebuilt fabric is a different fingerprint, so the kernel restarts and pulls the topology again" "differs" \
      "$([[ "$KID_ONE" != "$KID_REBUILT" ]] && echo differs || echo SAME)"
check "  with no id the kernel's field is empty, not missing"         "fabric=" "${KID_NOID##* }"

# --- the resolver ---------------------------------------------------------------------------
# 🔴 THE KNOB WINS FOR "WHAT IS IN FORCE" AND LOSES FOR "WHAT SHOULD THIS BRING-UP WRITE", and
# they are two functions on purpose. One function for both would make every round inherit the
# previous round's choice while the operator read the package's declaration off package.json.
printf 'none\n' > "$TELKNOB"
check "  in force: the knob outranks the package"         "none" "$(one_of "telemetry_source_word $(q "$PKG_TEL")")"
check "🔴 for the WRITE it does not"                      "link" "$(one_of "telemetry_word_for_bring_up $(q "$PKG_TEL")")"
printf 'auto\n' > "$TELKNOB"
check "  a knob reading 'auto' defers to the package"     "link" "$(one_of "telemetry_source_word $(q "$PKG_TEL")")"
rm -f "$TELKNOB"
check "  an absent knob defers to the package too"        "link" "$(one_of "telemetry_source_word $(q "$PKG_TEL")")"
check "  and to 'auto' when the package says nothing"     "auto" "$(one_of "telemetry_source_word $(q "$PKG_OK")")"

# --- `auto` is PER SWITCH, and the split is app_pipeline_kind's ------------------------------
# 🔴 NOT A SECOND READING OF package.json. `foreign:<dpids>` already names exactly the switches
# running somebody else's program (Package.pipeline_is_ndtwin), which is the predicate `auto`
# is defined on. A second implementation here would be a second answer to one question.
check "  auto over NDTwin's own pipeline: all cooperative" "ALL cooperative" "$(one_of "telemetry_resolved_rows auto ndtwin")"
check "  a named word applies to every switch"            "ALL link" "$(one_of "telemetry_resolved_rows link foreign:1,2")"
reset_fix
OUT="$(drive "NDT_APP_DIR=$(q "$PKG_FOREIGN"); up_p4")"
OUT="$(drive 'telemetry_resolved_rows auto foreign:1 | paste -sd, -')"
has   "🔴 auto over a mixed package splits switch by switch" "1 link,2 cooperative,3 cooperative,4 cooperative" "$OUT"
OUT="$(drive 'telemetry_resolved_rows auto unreadable')"
has   "🔴 an unreadable package resolves to NOTHING, not to a default" "ALL unresolved" "$OUT"

# =============================================================================================
section "19. 🔴 'ndt status' names the telemetry source, the emitter and the shaped links"
# =============================================================================================
# mkmanifest <pid> [<switches>] [<rate>] -- the link-telemetry manifest, AS B'S OWN WRITER
# WRITES IT.
#
# 🔴 NOT A HAND-WRITTEN DICT. An earlier version wrote the key `emitter_pid`;
# link_telemetry.manifest_document writes `pid` (link_telemetry.py:402-405), and its switches are a
# LIST, not a dict. All 391 cells were green over an `ndt` reader that would have answered
# `unreadable` for every real fabric: verify_p4_telemetry requires a `link` switch's emitter to be
# alive, so [3/3] would have failed on every `--telemetry link` and on `auto` over a foreign
# pipeline, `status --check` would have carried an extra problem and `down` would have reported
# residue -- on all thirteen driver arms. A fixture nobody generates from the writer is a fixture
# that agrees with whatever the reader guessed.
mkmanifest() {   # mkmanifest <pid> [<switches>] [<rate>] [<start-time skew>]
    python3 - "$FIX/ndtwin_link_telemetry.json" "$1" "${2:-2}" "${3:-256}" "$REAL_REPO" "${4:-0}" <<'PYM'
import sys, os, json
f, pid, nsw, rate, repo, skew = (sys.argv[1], sys.argv[2], int(sys.argv[3]),
                                 int(sys.argv[4]), sys.argv[5], int(sys.argv[6]))
sys.path.insert(0, os.path.join(repo, "p4_proxy", "mininet"))
import link_telemetry as lt


class _Port:                  # what manifest_document reads off a planned port
    def __init__(self, port):
        self.port, self.ifname, self.ifindex = port, "s1-eth%d" % port, 100 + port
        self.key, self.ingress, self.egress = (100 + port) & 0xFFFF, True, False


class _Switch:
    def __init__(self, dpid):
        self.dpid, self.name = dpid, "s%d" % dpid
        self.agent_ip = "192.168.123.%d" % (10 + dpid)
        self.ports = [_Port(1)]


class _Plan:
    rate, flow_watch, trunc, group, ifindex_width = rate, lt.LINK_FLOW_WATCH, 128, 1, 16
    collector, sub_agent_id, commands = ("127.0.0.1", 6343), 1, []
    switches = [_Switch(i) for i in range(1, nsw + 1)]


# 🔴 AND THE IDENTITY THE BRING-UP RECORDS BESIDE THE PID (2026-09-27): the argv the emitter was
# started with and its start time, which `ndt` now reads the pid WITH
# (link_telemetry.emitter_is_running). Read off the live pid the way the launcher would have
# recorded it; a pid that is not there gets none, as a manifest older than that has none.
# <start-time skew> is added to the start time recorded: a manifest naming this very pid, with a
# start it never had, is what pid reuse looks like -- and the one thing the shape alone cannot tell
# apart (the fixture emitter is in the launcher's four-word shape, since nothing else may ever read
# alive).
# 🔴 AND 0644, as B's write_manifest leaves it: this user's umask is 0002, and B's reader refuses
# a group-writable manifest outright -- a fixture at the umask's mode would read `unreadable` for
# a reason these cells are not about. [Co-developed with claude code -- Adam]
identity = None
if pid != "-" and os.path.isdir("/proc/%d" % int(pid)):
    with open("/proc/%d/cmdline" % int(pid), "rb") as fh:
        argv = [os.fsdecode(w) for w in fh.read().split(b"\0")[:-1]]
    identity = {"argv": argv, "start_time": lt.process_start_time(int(pid)) + skew}
json.dump(lt.manifest_document(_Plan(), None if pid == "-" else int(pid), identity=identity),
          open(f, "w"), indent=2)
os.chmod(f, 0o644)
PYM
}
reset_fix; rm -f "$FIX/ndtwin_link_telemetry.json" "$TELKNOB"

OUT="$(run_status)"
has   "  an absent knob prints the word and where it is not" "telemetry      auto   (p4_proxy/mininet/telemetry_override absent" "$OUT"
has   "  and the baseline fabric resolves to cooperative"    "every switch: cooperative" "$OUT"
has   "  with no emitter, which is the ordinary state"       "link emitter: none" "$OUT"
has   "  and no shaping"                                     "link shaping   off (no package link asks for one)" "$OUT"
# 🔴 THE PROBLEM LINE, NOT THE RC. STATUS_STUBS carries a stale pipeline and a rate token that
# samples nothing (section 15's note), so `--check` is rc 1 here for reasons this section is not
# about; a cell on the rc would be green or red for the wrong question.
hasnt "  and raises no telemetry problem"                 "- the link-telemetry emitter" "$(run_status --check)"

printf 'link\n' > "$TELKNOB"
OUT="$(run_status)"
has   "  a knob that names one prints it"                 "telemetry      link   (p4_proxy/mininet/telemetry_override)" "$OUT"

# 🔴 A LIVE EMITTER IS A ROW; A DEAD ONE IS A --check PROBLEM. `$$` is this shell, which is
# alive by construction; pid 1 is init, so a pid that CANNOT be alive has to be manufactured.
# 🔴 `alive` IS link_telemetry.process_is_the_emitter, NOT "/proc/<pid> exists": a pid recorded at
# bring-up is not evidence that the same process holds it now, because Linux recycles pids and this
# teardown runs as root. So the live fixture is a real process whose cmdline really names the
# emitter -- a sleeping python started from a file called psample_sflow_emitter.py -- and not merely
# some pid that happens to exist.
EMIT_DIR="$FIX/emitter"; mkdir -p "$EMIT_DIR"
printf 'import time\ntime.sleep(600)\n' > "$EMIT_DIR/psample_sflow_emitter.py"
# The launcher's own four-word shape, `<python> <.../psample_sflow_emitter.py> --manifest <path>`:
# once the emitter is in the launcher's shape no other process can ever read alive, whatever its
# manifest records.
python3 "$EMIT_DIR/psample_sflow_emitter.py" --manifest "$FIX/ndtwin_link_telemetry.json" & EMIT_PID=$!
trap 'kill "$EMIT_PID" 2>/dev/null; rm -rf "$FIX"' EXIT INT TERM
# 🔴 UNTIL ITS exec LANDS, THE CHILD IS A COPY OF THIS SHELL, with this shell's cmdline -- and
# mkmanifest now records the cmdline it reads (2026-09-27). Wait for the emitter's own, bounded, so
# the identity recorded is the python's and not bash's. [Co-developed with claude code -- Adam]
for _ in $(seq 1 200); do
    tr '\0' ' ' < "/proc/$EMIT_PID/cmdline" 2>/dev/null | /usr/bin/grep -q 'psample_sflow_emitter\.py' && break
    sleep 0.05
done
mkmanifest "$EMIT_PID" 3 256
OUT="$(run_status --check)"
has   "  an emitter that is running is named with its pid" "link emitter: alive pid $EMIT_PID, 3 switch(es), rate 256" "$OUT"
hasnt "  and is not a problem"                             "- the link-telemetry emitter" "$OUT"
# 🔴 THE SAME LIVE, EMITTER-SHAPED PID, WITH A START TIME IT NEVER HAD: that is a manifest whose pid
# now belongs to some other process, and `ndt` must read it with the identity recorded, as the root
# teardown does -- by the pid and the shape alone it is alive.
mkmanifest "$EMIT_PID" 3 256 1
OUT="$(run_status --check)"
has   "🔴 its own pid with a start it never had is DEAD, not alive" "link emitter: DEAD" "$OUT"

# A pid that is not there: the highest pid the kernel will hand out, plus one.
DEADPID="$(( $(cat /proc/sys/kernel/pid_max 2>/dev/null || echo 4194304) - 1 ))"
while [[ -d "/proc/$DEADPID" ]]; do DEADPID=$(( DEADPID - 1 )); done
mkmanifest "$DEADPID" 3 256
OUT="$(run_status --check)"
has   "🔴 an emitter whose pid is GONE says so"           "link emitter: DEAD" "$OUT"
has   "  and says what that costs"                        "sampling into a group nobody reads" "$OUT"
has   "🔴 and it is a --check problem"                    "- the link-telemetry emitter is DEAD" "$OUT"
# 🔴 THE CONTROL: no manifest is NOT a problem. Every cooperative fabric has none, so a check
# that treated absence as a fault would be red on the baseline lab for ever.
rm -f "$FIX/ndtwin_link_telemetry.json"
hasnt "🔴 and NO manifest is not a problem at all"        "- the link-telemetry emitter" "$(run_status --check)"
printf 'not json\n' > "$FIX/ndtwin_link_telemetry.json"
OUT="$(run_status --check)"
has   "🔴 a manifest that cannot be read is neither alive nor absent" "cannot be read" "$OUT"
has   "  and unchecked is not clean"                      "cannot be parsed" "$OUT"
rm -f "$FIX/ndtwin_link_telemetry.json"

printf 'sideways\n' > "$TELKNOB"
OUT="$(run_status --check)"
has   "🔴 a knob naming a word nobody knows is a problem" "which is not a telemetry source" "$OUT"
has   "  and --check lists it as a problem"               "- the telemetry knob" "$OUT"
rm -f "$TELKNOB"

# --- link shaping disclosure -----------------------------------------------------------------
mkpkg "$FIX/packages/shaped" ndtwin 4 4
# 🔴 THE PACKAGE'S OWN LINK FORMAT, which is `["s1", 3]` pairs and not `"s1:3"` strings
# (app_package._endpoint). The first version of `ndt`'s local reader invented the string form and agreed
# with this fixture about it; app_package.shaped_links -- the function build_net passes
# link=TCLink on -- would have raised on both.
python3 - "$FIX/packages/shaped/package.json" <<'PYS'
import json, sys
d = json.load(open(sys.argv[1]))
d["links"] = [{"a": ["s1", 3], "b": ["s2", 3], "bandwidth_bps": 500000.0},
              {"a": ["h1", 0], "b": ["s1", 1], "bandwidth_bps": 1000000000.0},
              {"a": ["s2", 4], "b": ["s3", 2], "bandwidth_bps": 1000000000.0, "delay_ms": 5}]
json.dump(d, open(sys.argv[1], "w"), indent=2, sort_keys=True)
PYS
reset_fix
OUT="$(drive "NDT_APP_DIR=$(q "$FIX/packages/shaped"); up_p4")"
OUT="$(run_status)"
has   "🔴 only the links that ask for shaping are listed" "s1:3<->s2:3 0.5 Mbit/s" "$OUT"
has   "  including one that asks only for delay"          "s2:4<->s3:2 5ms" "$OUT"
hasnt "🔴 and the plain 1 Gbit/s links are NOT"           "h1:0<->s1:1" "$OUT"
reset_fix
OUT="$(run_status)"
has   "  a fabric with no package says shaping is off"    "link shaping   off" "$OUT"

# =============================================================================================
section "20. 🔴 verify_p4_telemetry: the proxy has to agree, switch by switch"
# =============================================================================================
# `ndt` resolves each switch's source from the knob, the package and app_pipeline_kind; the proxy
# resolves it again from the same three inputs and DISCLOSES the result. The useful thing is not
# either answer -- it is that they agree, because one of them built the fabric and the other is
# sampling it.
#
# 🔴 A PROXY THAT DISCLOSES NOTHING IS RED. `telemetry` absent from a switch's report is not
# "cooperative, as usual": it is a proxy that cannot say what it is doing.
mktel() {   # mktel <file> <dpid>:<source>:<clone>:<reg>... ; NOTEL for a switch with no object
    local f="$1"; shift
    python3 - "$f" "$@" <<'PYE'
import json, sys
d = {"status": "success", "switches": {}}
for spec in sys.argv[2:]:
    parts = spec.split(":")
    dpid = parts[0]
    if parts[1] == "NOTEL":
        d["switches"][dpid] = {}
        continue
    src, clone, reg = parts[1], parts[2] == "true", parts[3] == "true"
    d["switches"][dpid] = {"telemetry": {"source": src, "clone_session": clone,
                                         "sflow_registered": reg}}
json.dump(d, open(sys.argv[1], "w"), indent=1)
PYE
}
vtel() {   # vtel <switch_state file> <pipe> [<extra shell>]
    drive_v 'curl() { cat "$SS_FILE"; }'$'\n'"SS_FILE=$(q "$1"); ${3:-:}
verify_p4_telemetry '$2' \"\$(cat $(q "$1"))\""
}
reset_fix; rm -f "$TELKNOB" "$FIX/ndtwin_link_telemetry.json"

T_COOP="$FIX/t_coop.json"; mktel "$T_COOP" 1:cooperative:true:true 2:cooperative:true:true
check "  a cooperative fabric the proxy agrees about is green" "0" \
      "$(rc_of "$(vtel "$T_COOP" ndtwin)")"
OUT="$(vtel "$T_COOP" ndtwin)"
has   "  and it says how many of each"                    "2 cooperative, 0 link, 0 none" "$OUT"

T_NOCLONE="$FIX/t_noclone.json"; mktel "$T_NOCLONE" 1:cooperative:true:true 2:cooperative:false:true
OUT="$(vtel "$T_NOCLONE" ndtwin)"
check "🔴 a cooperative switch with no clone session is red" "1" "$(rc_of "$OUT")"
has   "  saying it samples nothing"                       "nothing is being cloned to the CPU port" "$OUT"

T_NOTEL="$FIX/t_notel.json"; mktel "$T_NOTEL" 1:cooperative:true:true 2:NOTEL
OUT="$(vtel "$T_NOTEL" ndtwin)"
check "🔴 a switch with no telemetry object at all is red" "1" "$(rc_of "$OUT")"
has   "  and 'it did not say' is not 'as usual'"          "not 'cooperative, as usual'" "$OUT"

T_DISAGREE="$FIX/t_dis.json"; mktel "$T_DISAGREE" 1:link:false:false 2:cooperative:true:true
OUT="$(vtel "$T_DISAGREE" ndtwin)"
check "🔴 a proxy that resolved a different source is red" "1" "$(rc_of "$OUT")"
has   "  naming both answers"                             "resolved 'cooperative' and the proxy reports" "$OUT"

# --- the `link` half, which is where the emitter comes in --------------------------------
printf 'link\n' > "$TELKNOB"
T_LINK="$FIX/t_link.json"; mktel "$T_LINK" 1:link:false:false 2:link:false:false
OUT="$(vtel "$T_LINK" ndtwin)"
check "🔴 a link fabric with no emitter behind it is red" "1" "$(rc_of "$OUT")"
has   "  saying where the samples go"                     "tc filters sample into a group nobody reads" "$OUT"
mkmanifest "$EMIT_PID" 2 256
check "🔴 and green once the emitter is alive"            "0" "$(rc_of "$(vtel "$T_LINK" ndtwin)")"
T_BOTH="$FIX/t_both.json"; mktel "$T_BOTH" 1:link:true:false 2:link:false:false
OUT="$(vtel "$T_BOTH" ndtwin)"
check "🔴 a link switch that ALSO has a clone session is red" "1" "$(rc_of "$OUT")"
has   "  because both at once counts every frame twice"   "the two sources are exclusive" "$OUT"
rm -f "$FIX/ndtwin_link_telemetry.json"

# --- the `none` control group ------------------------------------------------------------
printf 'none\n' > "$TELKNOB"
T_NONE="$FIX/t_none.json"; mktel "$T_NONE" 1:none:false:false 2:none:false:false
check "  a 'none' fabric with nothing sampling is green"  "0" "$(rc_of "$(vtel "$T_NONE" ndtwin)")"
T_NONEBAD="$FIX/t_nonebad.json"; mktel "$T_NONEBAD" 1:none:false:false 2:none:false:true
OUT="$(vtel "$T_NONEBAD" ndtwin)"
check "🔴 a 'none' switch still registered for sFlow is red" "1" "$(rc_of "$OUT")"
has   "  saying something is still sampling it"           "something is still sampling it" "$OUT"
rm -f "$TELKNOB"

T_JUNK="$FIX/t_junk.json"; printf 'not json\n' > "$T_JUNK"
OUT="$(vtel "$T_JUNK" ndtwin)"
check "🔴 an unreadable switch_state is red, not a pass"  "1" "$(rc_of "$OUT")"
has   "  because an unchecked gate is not a passed one"   "An unchecked gate is not" "$OUT"

# 🔴 AND verify_p4 HAS TO CALL IT. The function can be perfect and unreachable -- the P1-A M19
# shape -- so the stubbed cells above assert the call site by its echo.
OUT="$(vp4 "$SS_GOOD" ndtwin foreign:1,2,3,4)"
has   "🔴 verify_p4 runs the telemetry gate"              "TELEMETRY CHECKED pipe=foreign:1,2,3,4" "$OUT"
OUT="$(drive_v "$VSTUB"$'\n'"verify_p4 '$PKG_EXT/ndtwin/topology.json' 6 external")"
has   "  on the external plane too"                       "TELEMETRY CHECKED" "$OUT"
OUT="$(vp4 "$SS_GOOD" ndtwin foreign:1,2,3,4 "TEL_RC=1")"
check "🔴 and its verdict reaches the bring-up's rc"      "1" "$(rc_of "$OUT")"
has   "  under the unverified verdict"                    "but not verified" "$OUT"

# =============================================================================================
section "21. 🔴 'ndt down' REPORTS the link-telemetry emitter and does not kill it"
# =============================================================================================
# The emitter's lifetime belongs to p4_testbed_topo.tear_down, which SIGTERMs the pid its own
# manifest names and then removes the manifest. So an emitter still alive after a teardown means
# that path did not run or did not finish -- a python process holding a psample netlink group while
# the fabric under it is gone, invisible to every other row `ndt down` prints.
#
# 🔴 NAMED, NOT SWEPT. The only safe way to stop it is by the pid its manifest names, and that
# is the other command's job; a teardown that started killing processes it did not start is how
# `ndt down` begins killing the next round's.
reset_fix; rm -f "$FIX/ndtwin_link_telemetry.json"
mv "$FIX/manifest.json" "$FIX/manifest.json.aside" 2>/dev/null
OUT="$(NDT_OWNER=t drive 'cmd_down')"
#: The rc this fixture produces with NO link manifest at all. It is not 0 -- there is no fabric
#: here, so `cmd_down` correctly answers 3, "nothing was up to tear down". The stale-manifest
#: cell below compares against THIS, because the claim is "removing a stale manifest does not
#: change the verdict", not "the verdict is 0".
NOMANIFEST_RC="$(rc_of "$OUT")"
mv "$FIX/manifest.json.aside" "$FIX/manifest.json" 2>/dev/null
hasnt "  no manifest: 'ndt down' says nothing about it"   "link-telemetry emitter" "$OUT"

# 🔴 A LIVE EMITTER IS RESIDUE, AND THE FILE STAYS. `ndt` does not kill it: the only safe way
# is by the pid its manifest names, which is `ndtwin-lab topo-stop`'s job.
mkmanifest "$EMIT_PID" 2 256
OUT="$(NDT_OWNER=t drive 'cmd_down')"; DOWN_RC="$(rc_of "$OUT")"
has   "🔴 an emitter that outlived the teardown is residue" "residue: the link-telemetry emitter is still running -- pid $EMIT_PID" "$OUT"
has   "  and the command says whose job stopping it is"   "ndtwin-lab topo-stop" "$OUT"
hasnt "🔴 and this command does NOT kill it"              "pkill" "$OUT"
check "  the manifest is left exactly where it was"       "1" "$([[ -e "$FIX/ndtwin_link_telemetry.json" ]] && echo 1 || echo 0)"
check "🔴 and a LIVE emitter still makes 'ndt down' non-zero" "1" "$([[ "$DOWN_RC" -ne 0 ]] && echo 1 || echo 0)"

# 🔴 A DEAD PID IS A FILE THIS COMMAND CAN PROVE IS STALE, SO IT REMOVES IT -- AND THAT IS NOT
# A FAILED TEARDOWN (found by the first live run). Live 02/03/05 all ended here: `topo-stop`'s
# SIGHUP killed the pane's process group before tear_down could run, so the fabric was down, the
# emitter was gone, and the only thing wrong was a file whose next reader would be told about an
# emitter that does not exist. Reporting that as residue and exiting non-zero did the reporting half
# of a teardown and skipped the doing.
# 🔴 THE ONLY RESIDUE IN THIS CELL IS THE ONE UNDER TEST. The fixture also carries a switch
# manifest, which `cmd_down` reports separately and which would make the rc 1 for a reason that
# has nothing to do with the link manifest -- and then "rc 0 after the removal" could never be
# observed. Moved aside for this cell and put back after it.
mv "$FIX/manifest.json" "$FIX/manifest.json.aside" 2>/dev/null
mkmanifest "$DEADPID" 2 256
OUT="$(NDT_OWNER=t drive 'cmd_down')"; DOWN_RC="$(rc_of "$OUT")"
has   "🔴 a stale manifest is REMOVED, not reported"      "stale link manifest removed (pid $DEADPID gone)" "$OUT"
check "🔴 and the file really is gone"                    "0" "$([[ -e "$FIX/ndtwin_link_telemetry.json" ]] && echo 1 || echo 0)"
check "🔴 and the verdict is the same as with no manifest at all" "$NOMANIFEST_RC" "$DOWN_RC"
check "🔴 in particular it is NOT 1 ('this ran and something was wrong')" "0" \
      "$([[ "$DOWN_RC" == 1 ]] && echo 1 || echo 0)"
# 🔴 THE OLD SENTENCE'S OWN WORDS, BECAUSE THE PREVIOUS ONE COULD NOT GO RED. It looked for
# "a stale ... survived this teardown", which only `not_verified` -> `claim_note_down` prints --
# and this fixture holds no valid claim, so `set_claim_note` skips it. The cell was green even
# against the report-only copy in the seen-red log: it asserted nothing. `the pid it names` is
# what the report-only branch actually prints, so its absence is a real difference.
hasnt "🔴 and the old residue sentence is gone with it"    "the pid it names" "$OUT"
mv "$FIX/manifest.json.aside" "$FIX/manifest.json" 2>/dev/null
rm -f "$FIX/ndtwin_link_telemetry.json"

# =============================================================================================
section "22. 🔴 --app <exercise dir>: converted first, then brought up as a package"
# =============================================================================================
# [Co-developed with claude code -- Adam]
# What `ndt` owns of the one-step path is the wiring: which directories go to the converter, the
# flags it is handed, the package it then brings up, and that a refused or malformed conversion
# moves nothing. What the converter decides (topology, program, role, where the package goes) is
# tools/p4_exercise/tests/test_one_step.py's subject, against the real convert.py. So here the
# converter is a stand-in, reached through the same two seams the pre-flight stand-in uses
# (P4_PROXY_PY and an NDT_APP_* tool path): it records its argv, writes PKG_OK's shape as the
# generated package and names it, and exits with the rc in a file. It writes the package and its
# path WHATEVER that rc is, so the refusal cells show the rc is what refuses, not a missing path.
cat > "$FIX/one_step.sh" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$ONE_STEP_ARGV"
run="" emit="" prev=""
for a in "$@"; do
    case "$prev" in --run-dir) run="$a" ;; --emit-path) emit="$a" ;; esac
    prev="$a"
done
rc="$(cat "$ONE_STEP_RC" 2>/dev/null || echo 0)"
echo "  route role    : (stand-in)"
d="$run/packages/generated/stub-0000"
rm -rf "$d"; mkdir -p "$d"; cp -r "$PKG_OK_SRC"/. "$d"/
[[ -e "$ONE_STEP_NO_PATH" ]] || printf '%s\n' "$d" > "$emit"
exit "$rc"
FAKE
chmod +x "$FIX/one_step.sh"
export ONE_STEP_ARGV="$FIX/one_step.argv" ONE_STEP_RC="$FIX/one_step.rc" PKG_OK_SRC="$PKG_OK"
export ONE_STEP_NO_PATH="$FIX/one_step.no-path"
EX="$FIX/exercises/basic"; mkdir -p "$EX/pod-topo"; echo '{}' > "$EX/pod-topo/topology.json"
GEN="$FIX/.test_run/packages/generated/stub-0000"
ONE='export NDT_APP_ONE_STEP="'"$FIX"'/one_step.sh"; '
reset_one() { reset_fix; rm -f "$ONE_STEP_ARGV" "$ONE_STEP_RC" "$ONE_STEP_NO_PATH"; rm -rf "$GEN"; }
argv_has() { /usr/bin/grep -qxF -- "$1" "$ONE_STEP_ARGV" 2>/dev/null && echo yes || echo no; }
# argv_pair <flag> <value>: yes when <value> is the word right after <flag>. Compared line by line,
# not with `grep -zF`: a newline in a -F pattern splits it into several patterns, and the empty
# one after the last newline matches anything.
argv_pair() {
    [[ -r "$ONE_STEP_ARGV" ]] || { echo no; return; }
    awk -v f="$1" -v v="$2" 'p == f && $0 == v { hit = 1 } { p = $0 } END { print (hit ? "yes" : "no") }' "$ONE_STEP_ARGV"
}

reset_one
OUT="$(drive "$ONE"'up_take_app_flag p4 --app '"$(q "$EX")"' --topology pod-topo/topology.json --table-owner ndtwin && NDT_APP_DIR='"$(q "$EX")"' && up_p4')"
check "🔴 an exercise directory comes up"                 "0" "$(rc_of "$OUT")"
check "🔴 the knob names the GENERATED package, not the exercise" "$GEN" "$(knob_state)"
has   "  the conversion is its own step on screen"        "exercise -> app package" "$OUT"
has   "  the converter's report is printed"               "route role    : (stand-in)" "$OUT"
has   "  and pre-flight then runs on the generated package" "pre-flight: $GEN" "$OUT"
has   "  the banner names the generated package"          "app package  $GEN (mode ndtwin, 4 switch(es))" "$OUT"
check "  the converter is handed the exercise"            "yes" "$(argv_has "$EX")"
check "🔴 and this checkout's run directory"              "yes" "$(argv_has "$FIX/.test_run")"
check "🔴 --topology reaches it with its value"           "yes" \
      "$(argv_pair --topology pod-topo/topology.json)"
check "🔴 --table-owner reaches it with its value"        "yes" \
      "$(argv_pair --table-owner ndtwin)"
has   "🔴 its pre-flight prints no role suggestion"       "pre-flight: role suggestion off" "$OUT"
check "  and the machine was reached, once"               "sudo=1 stack=1" "$(touched)"

# The flag parser: the exercise flags are lifted out of argv like --app and --telemetry, in both
# spellings, and nothing of them is left for resolve_up_target.
OUT="$(drive 'up_take_app_flag p4 --app '"$(q "$EX")"' --p4=basic.p4 --role-ipv4-route table=t,match_field=f,action=a,dst_mac=m,port=p --no-roles; printf "X=%s\n" "${NDT_APP_EXERCISE_ARGV[@]}"; echo "LEFT=[${NDT_UP_ARGV[*]}]"')"
has   "--p4=<rel> is lifted out as one word"              "X=--p4=basic.p4" "$OUT"
has   "--role-ipv4-route <spec> keeps its value"          "X=table=t,match_field=f,action=a,dst_mac=m,port=p" "$OUT"
has   "--no-roles is lifted out"                          "X=--no-roles" "$OUT"
has   "🔴 and only the plane is left for resolve_up_target" "LEFT=[p4]" "$OUT"
OUT="$(drive 'up_take_app_flag p4 --topology pod-topo/topology.json')"
check "🔴 an exercise flag without --app is a usage error" "2" "$(rc_of "$OUT")"
has   "  naming the flag that wanted it"                  "--topology converts a p4lang-tutorials exercise and needs --app" "$OUT"
OUT="$(drive 'up_take_app_flag p4 --app '"$(q "$EX")"' --table-owner')"
check "an exercise flag with no value is a usage error"   "2" "$(rc_of "$OUT")"
has   "  and says so"                                     "ndt up --table-owner needs a value" "$OUT"
NLDIR="$FIX/exercises/two"$'\n'"lines"; mkdir -p "$NLDIR/pod-topo"
OUT="$(drive 'up_take_app_flag p4 --app '"$(q "$NLDIR")")"
check "🔴 a path with a line break in it is a usage error" "2" "$(rc_of "$OUT")"
has   "  saying why"                                      "a line break in it" "$OUT"
rm -rf "$NLDIR"
NLDIR="$FIX/exercises/two"$'\n'"lines"; mkdir -p "$NLDIR/pod-topo"; ln -sfn "$NLDIR" "$FIX/exercises/plain-name"
OUT="$(drive 'up_take_app_flag p4 --app '"$(q "$FIX/exercises/plain-name")")"
check "🔴 so is a path that resolves to one with a line break" "2" "$(rc_of "$OUT")"
has   "  saying why"                                      "resolves to one with, a line break in it" "$OUT"
rm -rf "$NLDIR" "$FIX/exercises/plain-name"
# [Co-developed with claude code -- Adam] The two a check of the resolved path alone misses.
# (a) a link whose own NAME has the line break: `cd ... && pwd` keeps that name, readlink drops it.
reset_fix
NLLINK="$FIX/packages/a"$'\n'"b"; rm -f "$NLLINK"; ln -s "$PKG_OK" "$NLLINK"
OUT="$(drive 'up_take_app_flag p4 --app '"$(q "$NLLINK")"' && up_p4')"
# Unmarked: the typed-path check and the logical-path check below it each refuse this one, so
# no single mutation reddens it.
check "  a link whose name has a line break is a usage error" "2" "$(rc_of "$OUT")"
check "  the knob was not written"                        "absent" "$(knob_state)"
check "  no up.target was recorded"                       "0" "$([[ -e "$FIX/.test_run/up.target" ]] && echo 1 || echo 0)"
check "  and nothing was touched"                         "sudo=0 stack=0" "$(touched)"
rm -f "$NLLINK"
# (b) a directory whose name ENDS in a line break: `$(... pwd)` strips it, naming another path.
reset_fix
NLEND="$FIX/packages/trail"$'\n'; rm -rf "$NLEND"; cp -r "$PKG_OK" "$NLEND"
OUT="$(drive 'up_take_app_flag p4 --app '"$(q "$NLEND")"' && up_p4')"
check "🔴 a directory whose name ends in a line break is a usage error" "2" "$(rc_of "$OUT")"
check "  the knob was not written"                        "absent" "$(knob_state)"
rm -rf "$NLEND"
# (c) a relative path typed from a directory reached through a link with a line break in its
# name: the typed path and the resolved one are clean, the logical one is not.
reset_fix
NLCWD="$FIX/l"$'\n'"k"; rm -f "$NLCWD"; ln -s "$FIX/packages" "$NLCWD"
OUT="$(cd "$NLCWD" && drive 'up_take_app_flag p4 --app four && up_p4')"
check "🔴 a logical path with a line break is a usage error" "2" "$(rc_of "$OUT")"
check "  the knob was not written"                        "absent" "$(knob_state)"
rm -f "$NLCWD"
OUT="$(drive 'up_take_app_flag p4 --app '"$(q "$EX")"' --topology')"
check "  so is a trailing --topology"                     "2" "$(rc_of "$OUT")"

# 🔴 BESIDE A PACKAGE THE FLAGS ARE REFUSED, NOT IGNORED: a package already says its topology,
# program and roles, and accepting --role-ipv4-route there would build it without the role the
# operator just typed.
reset_one
OUT="$(drive "$ONE"'NDT_APP_DIR='"$(q "$PKG_OK")"'; NDT_APP_EXERCISE_ARGV=(--no-roles); up_p4')"
check "🔴 an exercise flag beside a package is a usage error" "2" "$(rc_of "$OUT")"
has   "  saying why"                                      "is already an app package (it has package.json)" "$OUT"
check "🔴 the converter was not run"                     "absent" "$([[ -e "$ONE_STEP_ARGV" ]] && echo present || echo absent)"
check "  and nothing was touched"                         "sudo=0 stack=0" "$(touched)"
# ... and a package without the flags never reaches the converter at all (section 1 is that
# case; this is its control on the stand-in's log).
reset_one
OUT="$(drive "$ONE"'NDT_APP_DIR='"$(q "$PKG_OK")"'; up_p4')"
check "🔴 a package with no exercise flags is today's path" "0" "$(rc_of "$OUT")"
check "🔴 and never reaches the converter"                "absent" "$([[ -e "$ONE_STEP_ARGV" ]] && echo present || echo absent)"
hasnt "🔴 and its pre-flight is not told to drop the suggestion" "pre-flight: role suggestion off" "$OUT"
# [Co-developed with claude code -- Adam] A generated package given by its own path, as one_step.py
# prints it, is still a generated package: its package.json is the next conversion's to replace.
reset_one
HAND="$FIX/.test_run/packages/generated/handmade-0000"; rm -rf "$HAND"; mkdir -p "$(dirname "$HAND")"
cp -r "$PKG_OK" "$HAND"
OUT="$(drive "$ONE"'NDT_APP_DIR='"$(q "$HAND")"'; up_p4')"
check "  a generated package given by its path comes up"  "0" "$(rc_of "$OUT")"
has   "🔴 and its pre-flight prints no role suggestion either" "pre-flight: role suggestion off" "$OUT"
check "  without the converter"                           "absent" "$([[ -e "$ONE_STEP_ARGV" ]] && echo present || echo absent)"
reset_one
HLINK="$FIX/packages/link-to-generated"; rm -f "$HLINK"; ln -s "$HAND" "$HLINK"
OUT="$(drive "$ONE"'NDT_APP_DIR='"$(q "$HLINK")"'; up_p4')"
has   "🔴 so is one reached through a symlink"            "pre-flight: role suggestion off" "$OUT"
rm -rf "$HAND" "$HLINK"

# 🔴 A PACKAGE THAT LOST ITS package.json IS NOT AN EXERCISE. Its ndtwin/topology.json is NDTwin's
# model; converting the directory again would treat a generated package as somebody's source.
reset_one
LOST="$FIX/packages/lost-manifest"; rm -rf "$LOST"; cp -r "$PKG_OK" "$LOST"; rm -f "$LOST/package.json"
mkdir -p "$LOST/pod-topo"; echo '{}' > "$LOST/pod-topo/topology.json"
OUT="$(drive "$ONE"'NDT_APP_DIR='"$(q "$LOST")"'; up_p4')"
check "🔴 a package without its package.json is refused (5)" "5" "$(rc_of "$OUT")"
has   "  as a package that lost its manifest"             "an app package that lost its manifest" "$OUT"
check "🔴 and is not converted again"                     "absent" "$([[ -e "$ONE_STEP_ARGV" ]] && echo present || echo absent)"
rm -rf "$LOST"
# build/, logs/ and pcaps/ hold no exercise topology (one_step.py skips the same three).
reset_one
BUILT="$FIX/exercises/only-build"; mkdir -p "$BUILT/build"; echo '{}' > "$BUILT/build/topology.json"
OUT="$(drive "$ONE"'NDT_APP_DIR='"$(q "$BUILT")"'; up_p4')"
check "🔴 a topology.json under build/ does not make an exercise" "absent" \
      "$([[ -e "$ONE_STEP_ARGV" ]] && echo present || echo absent)"
has   "  the directory gets today's refusal"              "This is neither an app package nor a" "$OUT"
rm -rf "$BUILT"

# A pre-flight refusal on the exercise path: the generated package WAS written, and is named.
reset_one; : > "$PREFLIGHT_FAIL"
OUT="$(drive "$ONE"'NDT_APP_DIR='"$(q "$EX")"'; up_p4')"
check "🔴 a generated package that fails pre-flight is refused (5)" "5" "$(rc_of "$OUT")"
has   "🔴 and the refusal says the generated package was written" "The generated package was written ($GEN)" "$OUT"
hasnt "🔴 not that nothing was written"                   "nothing was started and nothing was written" "$OUT"
check "  the knob was not written"                        "absent" "$(knob_state)"
rm -f "$PREFLIGHT_FAIL"

# A refusal from the converter is a refusal here: rc 5, the knob unchanged, nothing reached.
for crc in 5 1; do
    reset_one; plant_knob; printf '%s\n' "$crc" > "$ONE_STEP_RC"
    OUT="$(drive "$ONE"'NDT_APP_DIR='"$(q "$EX")"'; up_p4')"
    check "🔴 the converter's rc $crc is a refusal (5)"   "5" "$(rc_of "$OUT")"
    has   "  saying the exercise was not converted"       "was not converted into an app package" "$OUT"
    check "🔴 the knob that was there is untouched"       "$PKG_OK" "$(knob_state)"
    check "  and nothing was touched"                     "sudo=0 stack=0" "$(touched)"
done
check "🔴 the knob's package is handed over as --in-use"  "yes" \
      "$(argv_pair --in-use "$PKG_OK")"
reset_one; printf '2\n' > "$ONE_STEP_RC"
OUT="$(drive "$ONE"'NDT_APP_DIR='"$(q "$EX")"'; NDT_APP_EXERCISE_ARGV=(--no-roles --table-owner ndtwin); up_p4')"
check "🔴 the converter's usage error stays a usage error (2)" "2" "$(rc_of "$OUT")"
check "🔴 and the knob was not written"                   "absent" "$(knob_state)"
reset_one; : > "$ONE_STEP_NO_PATH"
OUT="$(drive "$ONE"'NDT_APP_DIR='"$(q "$EX")"'; up_p4')"
has   "🔴 rc 0 with no package path named is refused by the converter step" \
      "was not converted into an app package" "$OUT"
# Controls, unmarked: the model check further down refuses an empty path too, so no single
# mutation of the converter step can redden these -- they hold the file's rule that every
# refusal leaves the knob and the machine alone.
check "  a refusal (5)"                                   "5" "$(rc_of "$OUT")"
check "  the knob was not written"                        "absent" "$(knob_state)"
check "  and nothing was touched"                         "sudo=0 stack=0" "$(touched)"

# The default behind the seam, which the stand-in cannot say: the real converter, in this
# checkout. Under these stubs REPO is the fixture, which has no tools/p4_exercise, so the
# function names the path it would have run.
reset_one
OUT="$(drive 'unset NDT_APP_ONE_STEP; NDT_APP_DIR='"$(q "$EX")"'; up_p4')"
check "🔴 a missing converter is a refusal (5)"           "5" "$(rc_of "$OUT")"
has   "  named by its path in this checkout"              "no exercise converter at $FIX/tools/p4_exercise/one_step.py" "$OUT"
rm -rf "$FIX/exercises" "$GEN"

# =============================================================================================
section "23. 🔴 end to end: the REAL one_step.py and the REAL pre-flight, the bring-up stubbed"
# =============================================================================================
# [Co-developed with claude code -- Adam]
# Section 22 drives ndt against a stand-in converter; this one hands ndt the real
# tools/p4_exercise/one_step.py and preflight.py (through the same two seams, pointed at this
# checkout) and the proxy's venv interpreter, over a copy of tools/p4_exercise/tests/fixtures/basic
# laid out like exercises/basic (a Makefile with TOPO, basic.p4 at the top, two topologies). The
# machine is still the stand-in's. It runs once with no knob, then with the knob naming the
# package that first run built: the same result is reused, a different one is refused.
E2E_PY=""
for c in "${PROXY_PY:-}" "$REAL_REPO/p4_proxy/venv/bin/python" \
         "$(git -C "$REAL_REPO" worktree list --porcelain 2>/dev/null | awk '/^worktree /{print $2; exit}')/p4_proxy/venv/bin/python"; do
    [[ -n "$c" && -x "$c" ]] || continue
    "$c" -c 'from p4.config.v1 import p4info_pb2' >/dev/null 2>&1 || continue
    E2E_PY="$c"; break
done
check "🔴 the proxy's venv interpreter is there (a missing one is a FAIL here, not a skip)" \
      "yes" "$([[ -n "$E2E_PY" ]] && echo yes || echo no)"
E2E_EX="$FIX/exercises/e2e/basic"
rm -rf "$E2E_EX"; mkdir -p "$(dirname "$E2E_EX")"
cp -r "$REAL_REPO/tools/p4_exercise/tests/fixtures/basic" "$E2E_EX"
cp "$E2E_EX/solution/basic.p4" "$E2E_EX/basic.p4"
printf 'BMV2_SWITCH_EXE = simple_switch_grpc\nTOPO = pod-topo/topology.json\n\ninclude ../../utils/Makefile\n' \
    > "$E2E_EX/Makefile"
# [Co-developed with claude code -- Adam]
# Pre-flight compares the program it compiles with the exercise's build/ (the row `build matches
# source`) where p4c is installed. The fixture's build/ is the SKELETON's compile and this copy's
# basic.p4 is the solution, so build the copy the way `make build` would; with no p4c there is
# no compile and nothing to compare.
HAVE_P4C="$(command -v p4c-bm2-ss >/dev/null 2>&1 && echo yes || echo no)"
e2e_build() {   # e2e_build <exercise dir> -- p4c into <dir>/build, as `make build` does
    p4c-bm2-ss --p4v 16 --p4runtime-files "$1/build/basic.p4.p4info.txtpb" \
        -o "$1/build/basic.json" "$1/basic.p4" >/dev/null 2>&1
}
if [[ "$HAVE_P4C" == yes ]]; then
    e2e_build "$E2E_EX"
    check "🔴 the exercise copy was built with p4c, so its build/ is its program's" "0" "$?"
fi
REAL='export P4_PROXY_PY='"$(q "$E2E_PY")"'; export NDT_APP_ONE_STEP='"$(q "$REAL_REPO/tools/p4_exercise/one_step.py")"'; export NDT_APP_PREFLIGHT='"$(q "$REAL_REPO/tools/p4_exercise/preflight.py")"'; '
e2e() {   # e2e <label> <exercise> [exercise flags...] -> OUT; the output is kept when E2E_LOG_DIR is set
    local label="$1" ex="$2"; shift 2
    local flags; flags="$(printf '%q ' "$@")"
    OUT="$(drive "$REAL"'up_take_app_flag p4 --app '"$(q "$ex")"' '"$flags"' && up_p4')"
    [[ -n "${E2E_LOG_DIR:-}" ]] && printf '%s\n' "$OUT" > "$E2E_LOG_DIR/e2e_$label.txt"
}
e2e_gen() { sed -n 's/^  package       : \(.*\)   (.*)$/\1/p' <<<"$OUT" | tail -1; }
tree_sum() { (cd "$1" 2>/dev/null && find . -type f -print0 | sort -z | xargs -0 sha256sum | sha256sum | cut -c1-16); }

reset_fix
e2e no_knob "$E2E_EX"
E2E_GEN="$(e2e_gen)"
check "🔴 with no knob, the exercise comes up through the real converter" "0" "$(rc_of "$OUT")"
check "🔴 the knob names the package it generated"        "$E2E_GEN" "$(knob_state)"
check "  which is under .test_run/packages/generated/"    "$FIX/.test_run/packages/generated" "$(dirname "$E2E_GEN")"
has   "  the Makefile's TOPO chose the topology"          "pod-topo/topology.json   (the Makefile's TOPO)" "$OUT"
has   "  the role was auto-filled"                        "auto-filled from the p4info -- its one (table, action) candidate" "$OUT"
has   "🔴 the real pre-flight passed the generated package" "PASS -- every check passed" "$OUT"
has   "🔴 and resolved the auto-filled role, owner package" "MyIngress.ipv4_forward(dstAddr, port bit<9>), owner package" "$OUT"
# topo-start and, a real package having inter-switch links, the heartbeat: two sudo calls.
check "  the machine was reached: one bring-up"           "stack=1" "$(touched | sed 's/^sudo=[0-9]* //')"
E2E_SUM="$(tree_sum "$E2E_GEN")"

# The knob now names that package. The same conversion is reused...
reset_fix; printf '# written by ndt up p4 --app at 2026-10-29T00:00:00Z\n%s\n' "$E2E_GEN" > "$KNOB"
e2e knob_same "$E2E_EX"
check "🔴 with the knob naming it, the same result comes up again" "0" "$(rc_of "$OUT")"
has   "  reusing the package"                             "$E2E_GEN   (unchanged)" "$OUT"
# ... and a different one is refused, leaving the package and the knob as they were.
reset_fix; printf '# written by ndt up p4 --app at 2026-10-29T00:00:00Z\n%s\n' "$E2E_GEN" > "$KNOB"
e2e knob_changed "$E2E_EX" --table-owner ndtwin
check "🔴 with the knob naming it, a different result is refused (5)" "5" "$(rc_of "$OUT")"
has   "  telling the user to take the fabric down"        "Take it down first:  ndt down" "$OUT"
check "🔴 the package that fabric runs is untouched"      "$E2E_SUM" "$(tree_sum "$E2E_GEN")"
check "🔴 the knob is untouched"                          "$E2E_GEN" "$(knob_state)"
check "  and nothing was reached"                         "sudo=0 stack=0" "$(touched)"
# Without the knob the different result replaces it, and says what owner ndtwin stripped.
reset_fix
e2e table_owner_ndtwin "$E2E_EX" --table-owner ndtwin
check "🔴 without the knob, the different result comes up" "0" "$(rc_of "$OUT")"
has   "  replacing the package"                           "$E2E_GEN   (replaced)" "$OUT"
has   "🔴 and saying how many entries it stripped"         "stripped      : 16 match entries of MyIngress.ipv4_lpm" "$OUT"
# The three outputs a reader of the one-step path must not see contradict each other: several
# candidates, --no-roles, and an external control plane. Pre-flight prints no suggestion in any.
reset_fix
E2E_TWO="$FIX/exercises/e2e/basic_two"; rm -rf "$E2E_TWO"; cp -r "$E2E_EX" "$E2E_TWO"
if [[ "$HAVE_P4C" == yes ]]; then
    # A second route-shaped table in the PROGRAM, then compiled for real: build/ stays what the
    # source compiles to, which is what pre-flight's `build matches source` holds it to.
    "$E2E_PY" - "$E2E_TWO/basic.p4" <<'PY'
import re, sys
path = sys.argv[1]
text = open(path).read()
table = re.search(r"    table ipv4_lpm \{.*?\n    \}\n", text, re.S).group(0)
twin = table.replace("ipv4_lpm", "ipv4_lpm_backup")
text = text.replace("    apply {\n        if (hdr.ipv4.isValid()) {\n            ipv4_lpm.apply();",
                    twin + "\n    apply {\n        if (hdr.ipv4.isValid()) {\n            ipv4_lpm.apply();"
                    "\n            ipv4_lpm_backup.apply();", 1)
open(path, "w").write(text)
PY
    e2e_build "$E2E_TWO"
    check "🔴 the two-table copy was built with p4c" "0" "$?"
else
# A second route-shaped table, in the p4info AND the bmv2 json, so the two stay one compile.
"$E2E_PY" - "$E2E_TWO/build/basic.p4.p4info.txtpb" "$E2E_TWO/build/basic.json" "$REAL_REPO/tools" <<'PY'
import copy, json, sys
sys.path.insert(0, sys.argv[3])
from google.protobuf import text_format
from p4_exercise import preflight
index = preflight.P4InfoIndex.parse(sys.argv[1])
twin = index.p4info.tables.add(); twin.CopyFrom(index.table("MyIngress.ipv4_lpm"))
twin.preamble.id = max(t.preamble.id for t in index.p4info.tables) + 1
twin.preamble.name = "MyIngress.ipv4_lpm_backup"; twin.preamble.alias = "ipv4_lpm_backup"
open(sys.argv[1], "w").write(text_format.MessageToString(index.p4info))
bmv2 = json.load(open(sys.argv[2]))
for pipe in bmv2["pipelines"]:
    for t in list(pipe["tables"]):
        if t["name"] == "MyIngress.ipv4_lpm":
            c = copy.deepcopy(t); c["name"] = "MyIngress.ipv4_lpm_backup"
            c["id"] = max(x["id"] for x in pipe["tables"]) + 1
            pipe["tables"].append(c)
json.dump(bmv2, open(sys.argv[2], "w"))
PY
fi
e2e several "$E2E_TWO"
has   "🔴 several candidates: the warning"                "the twin will compute no flow paths (computed_path) for this fabric" "$OUT"
has   "  and the ndt flag line for each"                  "--role-ipv4-route table=MyIngress.ipv4_lpm_backup," "$OUT"
hasnt "🔴 and no package.json suggestion beside them"     "roles suggestion" "$OUT"
has   "  and pre-flight passes the package"               "PASS -- every check passed" "$OUT"
reset_fix
e2e no_roles "$E2E_EX" --no-roles
has   "🔴 --no-roles: says none was asked for"            "route role    : none -- --no-roles was given" "$OUT"
hasnt "🔴 and pre-flight does not suggest one anyway"     "roles suggestion" "$OUT"
reset_fix
E2E_EXT="$FIX/exercises/e2e/p4runtime"; rm -rf "$E2E_EXT"
cp -r "$REAL_REPO/tools/p4_exercise/tests/fixtures/p4runtime" "$E2E_EXT"
e2e external "$E2E_EXT"
has   "🔴 external: says why there is no role"            "the control plane is external" "$OUT"
hasnt "🔴 and pre-flight does not suggest one"            "roles suggestion" "$OUT"
# [Co-developed with claude code -- Adam]
# The refusals pre-flight gained: a build/ that is not what the program compiles to, a CPU port
# that is also a cabled port, and a cable on a port bmv2 cannot have. Each must stop `ndt up p4
# --app <exercise>` with rc 5 BEFORE anything is started or the knob is touched, and say which
# row refused. The exercise is a copy of the good one, edited the way an author would.
knob_files() {   # the two files `up` writes late, as bytes: the app knob and the host count
    local f
    for f in "$KNOB" "$FIX/p4_proxy/mininet/host_count_override"; do
        if [[ -e "$f" ]]; then sha256sum "$f" | cut -c1-16; else echo absent; fi
    done | tr '\n' ' '
}
e2e_refused() {   # e2e_refused <label> <exercise> <the row that refuses> <what the row names>
    local label="$1" ex="$2" row="$3" names="$4" before after row_line
    reset_fix
    # [Co-developed with claude code -- Adam]
    # A host count ndt would never write for this exercise (reset_fix's 4 is the exercise's own
    # host count, which a bring-up that wrote it early would leave looking untouched).
    printf '7\n' > "$FIX/p4_proxy/mininet/host_count_override"
    before="$(knob_files)"
    e2e "refused_$label" "$ex"; after="$(knob_files)"
    row_line="$(/usr/bin/grep -F -- "FAIL  $row" <<<"$OUT" | head -n 1)"
    check "🔴 $label: the bring-up is refused (5)"           "5" "$(rc_of "$OUT")"
    has   "  and the table says which row refused"         "FAIL  $row" "$OUT"
    has   "  and that row names what it found"              "$names" "$row_line"
    has   "  and that nothing was started"                  "nothing was started" "$OUT"
    check "🔴 $label: the app knob and the host count are byte for byte as they were" "$before" "$after"
    check "🔴 $label: nothing was reached (no sudo, no stack)" "sudo=0 stack=0" "$(touched)"
}
if [[ "$HAVE_P4C" == yes ]]; then
    E2E_STALE="$FIX/exercises/e2e/basic_stale"; rm -rf "$E2E_STALE"; cp -r "$E2E_EX" "$E2E_STALE"
    sed -i 's/ipv4_lpm.apply();/mark_to_drop(standard_metadata);/' "$E2E_STALE/basic.p4"
    e2e_refused stale_build "$E2E_STALE" "build matches source" "Rebuild with \`make build\` in $E2E_STALE"
else
    printf '  note     no p4c here: the stale-build refusal needs the compiler, so its case is not run\n'
fi
E2E_CPU="$FIX/exercises/e2e/basic_cpu"; rm -rf "$E2E_CPU"; cp -r "$E2E_EX" "$E2E_CPU"
"$E2E_PY" - "$E2E_CPU/pod-topo/topology.json" <<'PY'
import json, sys
path = sys.argv[1]
data = json.load(open(path))
data["switches"]["s1"]["cpu_port"] = "1"
json.dump(data, open(path, "w"), indent=4)
PY
e2e_refused cpu_port_on_a_cable "$E2E_CPU" "cpu port not cabled" "cpu_port 1"
E2E_PORT="$FIX/exercises/e2e/basic_port"; rm -rf "$E2E_PORT"; cp -r "$E2E_EX" "$E2E_PORT"
"$E2E_PY" - "$E2E_PORT/pod-topo/topology.json" <<'PY'
import json, sys
path = sys.argv[1]
data = json.load(open(path))
data["links"][2] = ["s1-p600", "s3-p1"]
json.dump(data, open(path, "w"), indent=4)
PY
e2e_refused port_above_510 "$E2E_PORT" "bmv2 port range" "port 600"
# [Co-developed with claude code -- Adam]
# A telemetry word the package's program cannot do. `--telemetry cooperative` over a package whose
# switches carry their own program with no controller header used to pass pre-flight, build the
# whole fabric and fail at the proxy. The real pre-flight is handed the word now, so it is refused
# with rc 5 before any file is written: the host count, the app knob, the telemetry knob,
# up.target, the claim file and the claim note are each as they were, and nothing is started.
E2E_COOP="$FIX/exercises/e2e/pkg_basic"; rm -rf "$E2E_COOP"; mkdir -p "$(dirname "$E2E_COOP")"
reset_fix
e2e coop_package_source "$E2E_EX"
cp -r "$(e2e_gen)" "$E2E_COOP"
refused_state() {   # the six things a refused bring-up must not have moved, as bytes
    local f
    for f in "$FIX/p4_proxy/mininet/host_count_override" "$KNOB" "$TELKNOB" \
             "$FIX/.test_run/up.target" "$FIX/.test_run/lab.claim" "$FIX/claim_note.calls"; do
        if [[ -e "$f" ]]; then sha256sum "$f" | cut -c1-16; else echo absent; fi
    done | tr '\n' ' '
}
refused_drive() {   # refused_drive <telemetry word> -> OUT; the claim note is recorded, not written
    OUT="$(drive "$REAL"'claim_note_up() { echo "$*" >> '"$FIX"'/claim_note.calls; }; NDT_TELEMETRY='"$1"'; NDT_APP_DIR='"$(q "$E2E_COOP")"'; up_p4')"
}
reset_fix; rm -f "$FIX/claim_note.calls" "$FIX/.test_run/lab.claim"
printf '7\n' > "$FIX/p4_proxy/mininet/host_count_override"
printf '# written by ndt up p4 --app at 2026-10-29T00:00:00Z\n%s\n' "$PKG_OK" > "$KNOB"
printf 'link\n' > "$TELKNOB"
printf 'plane=ovs\nhosts=4\nby=an-earlier-bring-up\n' > "$FIX/.test_run/up.target"
printf 'owner=someone-else\n' > "$FIX/.test_run/lab.claim"
REFUSED_BEFORE="$(refused_state)"
refused_drive cooperative
check "🔴 --telemetry cooperative on a program that cannot do it is refused (5)" "5" "$(rc_of "$OUT")"
has   "  and the table says which row refused"           "FAIL  telemetry cooperative is possible" "$OUT"
has   "🔴 and that row names the flag the user gave"     "asked for with --telemetry cooperative" "$OUT"
has   "  and that nothing was started"                    "nothing was started" "$OUT"
check "🔴 host count, app knob, telemetry knob, up.target, claim file and claim note are as they were" "$REFUSED_BEFORE" "$(refused_state)"
check "🔴 nothing was reached (no sudo, no stack)"        "sudo=0 stack=0" "$(touched)"
hasnt "  and no topology was started"                     "topo-start" "$(cat "$FIX/sudo.log")"
# The control: the same package under a word it can do goes through, so the refusal above is the
# word and not the package.
reset_fix; rm -f "$FIX/claim_note.calls" "$FIX/.test_run/lab.claim"
refused_drive link
check "  the same package asked for --telemetry link comes up" "0" "$(rc_of "$OUT")"
check "  and that is the bring-up reaching the machine"   "stack=1" "$(touched | sed 's/^sudo=[0-9]* //')"
rm -rf "$FIX/exercises/e2e" "$FIX/.test_run/packages" "$FIX/.test_run/packages-staging"

# =============================================================================================
section "24. 🔴 what an --app bring-up leaves behind, and what it says it did"
# =============================================================================================
# [Co-developed with claude code -- Adam]
# (a) The round's knob. `--app` sizes the fabric from the package and writes that count through
# host_count_override; `ndt release` refuses while the knob differs from the round's start. The
# whole sequence -- claim, up --app, down, release -- must need no hand-written number.
LCLAIM="$FIX/.test_run/lab.claim"
reset_fix; rm -f "$LCLAIM" "$LCLAIM.prev" "$FIX/.test_run/round.baseline" "$FIX/.test_run/round.baseline.prev" \
                 "$FIX/.test_run/host_count_override.app" "$FIX/.test_run/host_count_override.app.before"
OUT="$(drive 'export NDT_OWNER=t; cmd_claim 60 "app round" >/dev/null 2>&1
claim_note_up() { echo "NOTE_ARG=$1"; }
NDT_APP_DIR='"$(q "$PKG_EXT")"'; up_p4 2>&1 | grep NOTE_ARG; echo "KNOB_UP=$(host_count)"
cmd_down; echo "KNOB_DOWN=$(host_count)"; cmd_release')"
has   "  the --app bring-up moved the knob to the package's count" "KNOB_UP=3" "$OUT"
has   "🔴 the claim note names the app, not a host count"  "NOTE_ARG=p4 --app $PKG_EXT" "$OUT"
has   "🔴 'ndt down' puts the knob back"                  "KNOB_DOWN=4" "$OUT"
has   "  and says so"                                     "host_count_override put back: 3 -> 4" "$OUT"
check "🔴 and 'ndt release' then succeeds with no hand-written number" "0" "$(rc_of "$OUT")"
hasnt "  without the knob refusal"                        "refusing: the P4 host knob" "$OUT"
# A knob the user changed after the bring-up is theirs: left alone, and said so.
reset_fix; rm -f "$LCLAIM" "$FIX/.test_run/round.baseline" "$FIX/.test_run/host_count_override.app"*
OUT="$(drive 'export NDT_OWNER=t; cmd_claim 60 "app round" >/dev/null 2>&1
NDT_APP_DIR='"$(q "$PKG_EXT")"'; up_p4 >/dev/null 2>&1; printf "8\n" > "$(knob_path)"
cmd_down; echo "KNOB_DOWN=$(host_count)"')"
has   "🔴 a knob changed after the bring-up is left as it is" "KNOB_DOWN=8" "$OUT"
has   "  and the teardown says why"                       "host_count_override left as it is" "$OUT"
# A count the user typed afterwards replaces the record: the next down does not undo it.
reset_fix; rm -f "$LCLAIM" "$FIX/.test_run/round.baseline" "$FIX/.test_run/host_count_override.app"*
OUT="$(drive 'NDT_APP_DIR='"$(q "$PKG_EXT")"'; up_p4 >/dev/null 2>&1; NDT_APP_DIR=""; unset NDT_TOPO; up_p4 4 >/dev/null 2>&1
echo "REC=$([[ -e "$REPO/.test_run/host_count_override.app" ]] && echo present || echo absent)"')"
has   "🔴 'ndt up p4 4' after an --app bring-up forgets the app's record" "REC=absent" "$OUT"
rm -f "$LCLAIM" "$LCLAIM.prev" "$FIX/.test_run/round.baseline"* "$FIX/.test_run/host_count_override.app"*

# (b) --mode reaches the converter, like the other exercise flags.
reset_one; mkdir -p "$EX/pod-topo"; echo '{}' > "$EX/pod-topo/topology.json"
OUT="$(drive "$ONE"'up_take_app_flag p4 --app '"$(q "$EX")"' --mode ndtwin && NDT_APP_DIR='"$(q "$EX")"' && up_p4')"
check "🔴 --mode reaches the converter with its value"    "yes" "$(argv_pair --mode ndtwin)"
OUT="$(drive 'up_take_app_flag p4 --app '"$(q "$EX")"' --mode=external; printf "X=%s\n" "${NDT_APP_EXERCISE_ARGV[@]}"')"
has   "  --mode=<word> is lifted out as one word"         "X=--mode=external" "$OUT"
rm -rf "$FIX/exercises" "$GEN"

# (c) The header's sample rate on a package pipeline agrees with the footer: none there.
reset_fix
OUT="$(drive 'NDT_APP_DIR='"$(q "$PKG_FOREIGN")"'; up_p4')"
has   "🔴 a package pipeline's header quotes no rate for the package's switches" \
      "sample rate  none on dpid 1 (the package's own program)" "$OUT"
hasnt "  and does not say the package runs NDTwin's compiled rate" \
      "sample rate  1/256     (compiled into ndtwin_switch.json)" "$OUT"
reset_fix
OUT="$(drive 'NDT_APP_DIR='"$(q "$PKG_OK")"'; up_p4')"
has   "  a package on NDTwin's own pipeline keeps the compiled rate" \
      "sample rate  1/256     (compiled into ndtwin_switch.json)" "$OUT"

# (d) What the proxy installed. With roles.ipv4_route owner ndtwin the proxy does NOT skip
# install_initial_routes, and writes NDTwin's routes into the package's own table.
SS_OWNED="$FIX/ss_owned.json"; mkss "$SS_OWNED" link_watchdog,lldp_discovery 5:5:0 5:5:0 5:5:0 5:5:0
OUT="$(vp4 "$SS_OWNED" ndtwin foreign:1,2,3,4)"
check "  an owned route table fabric still ends ready"    "0" "$(rc_of "$OUT")"
has   "🔴 the path line says the proxy was set to install the routes" "and was set to install NDTwin's routes" "$OUT"
has   "  and where the proxy says how many went in"       "is in .test_run/logs/p4_proxy.log" "$OUT"
has   "🔴 so does the caveat under ready"                 "the proxy was set to install" "$OUT"
hasnt "🔴 and neither says no routes were installed"      "installed no routes" "$OUT"
OUT="$(vp4 "$SS_GOOD" ndtwin foreign:1,2,3,4)"
has   "  with install_initial_routes skipped it still says none were" "installed no routes on this" "$OUT"
hasnt "  and not that they were"                          "was set to install" "$OUT"


# (e) [Co-developed with claude code -- Adam] The record is part of the knob's state.
# A claim taken while the knob holds the package's count starts the round from the value BEFORE
# the package -- the value the teardown puts back -- whoever takes it.
for who in t u; do
    reset_fix; rm -f "$LCLAIM" "$FIX/.test_run/round.baseline"* "$FIX/.test_run/host_count_override.app"*
    OUT="$(drive 'export NDT_OWNER=t; cmd_claim 60 "app round" >/dev/null 2>&1
NDT_APP_DIR='"$(q "$PKG_EXT")"'; up_p4 >/dev/null 2>&1
export NDT_OWNER='"$who"'; cmd_claim 60 "again" >/dev/null 2>&1
echo "BASE=$(sed -n "s/^host_count=//p" "$REPO/.test_run/round.baseline")"
cmd_down >/dev/null 2>&1; echo "KNOB_DOWN=$(host_count)"; cmd_release')"
    has   "🔴 a re-claim by $who after --app records the round as starting before it" "BASE=4" "$OUT"
    check "🔴 and claim, --app, re-claim by $who, down, release needs no hand-written number" "0" "$(rc_of "$OUT")"
    has   "  with the knob back where it started"         "KNOB_DOWN=4" "$OUT"
done
# A bring-up that is rolled back leaves the record as it found it.
reset_fix; rm -f "$LCLAIM" "$FIX/.test_run/round.baseline"* "$FIX/.test_run/host_count_override.app"*
KNOB_BEFORE="$(sha256sum "$FIX/p4_proxy/mininet/host_count_override" | cut -c1-16)"
: > "$STACK_FAIL"
OUT="$(drive 'NDT_APP_DIR='"$(q "$PKG_EXT")"'; up_p4 >/dev/null 2>&1; echo "UP_RC=$?"
echo "REC=$([[ -e "$REPO/.test_run/host_count_override.app" ]] && echo present || echo absent)"
rm -f "$STACK_FAIL"; cmd_down 2>&1')"
rm -f "$STACK_FAIL"
has   "  the first --app bring-up failed"                 "UP_RC=1" "$OUT"
has   "🔴 a failed first --app leaves no record"           "REC=absent" "$OUT"
hasnt "🔴 so the next down says nothing about a knob --app never moved" "host_count_override left" "$OUT"
check "  and the knob is byte for byte what it was"       "$KNOB_BEFORE" "$(sha256sum "$FIX/p4_proxy/mininet/host_count_override" | cut -c1-16)"
# A failed second --app on top of a live first round: the first one's record survives it.
reset_fix; rm -f "$LCLAIM" "$FIX/.test_run/round.baseline"* "$FIX/.test_run/host_count_override.app"*
OUT="$(drive 'export NDT_OWNER=t; cmd_claim 60 "app round" >/dev/null 2>&1
NDT_APP_DIR='"$(q "$PKG_EXT")"'; up_p4 >/dev/null 2>&1; echo "KNOB_FIRST=$(host_count)"
: > "$STACK_FAIL"; unset NDT_TOPO; NDT_APP_DIR='"$(q "$PKG_OK")"'; up_p4 >/dev/null 2>&1; echo "UP2_RC=$?"
rm -f "$STACK_FAIL"; echo "KNOB_ROLLED=$(host_count)"
cmd_down >/dev/null 2>&1; echo "KNOB_DOWN=$(host_count)"; cmd_release')"
rm -f "$STACK_FAIL"
has   "  the first --app moved the knob"                  "KNOB_FIRST=3" "$OUT"
has   "  the second --app failed and was rolled back"     "KNOB_ROLLED=3" "$OUT"
has   "🔴 down then puts the knob back to before the FIRST --app" "KNOB_DOWN=4" "$OUT"
check "🔴 and release needs no hand-written number"        "0" "$(rc_of "$OUT")"
# Bytes, not the number: a knob deleted, or annotated by hand, after the bring-up is the user's.
reset_fix; rm -f "$FIX/.test_run/host_count_override.app"*; printf '8\n' > "$FIX/p4_proxy/mininet/host_count_override"
OUT="$(drive 'NDT_APP_DIR='"$(q "$PKG_OK")"'; up_p4 >/dev/null 2>&1; echo "KNOB_UP=$(host_count)"
rm -f "$(knob_path)"; cmd_down >/dev/null 2>&1
echo "KNOB_FILE=$([[ -e "$(knob_path)" ]] && echo present || echo absent)"')"
has   "  a 4-host package moved the knob 8 -> 4"          "KNOB_UP=4" "$OUT"
has   "🔴 a knob deleted after it (whose default is the package's 4) stays deleted" "KNOB_FILE=absent" "$OUT"
reset_fix; rm -f "$FIX/.test_run/host_count_override.app"*
OUT="$(drive 'NDT_APP_DIR='"$(q "$PKG_EXT")"'; up_p4 >/dev/null 2>&1
printf "# mine, keep\n3\n" > "$(knob_path)"; cmd_down >/dev/null 2>&1; echo "KNOB_HEAD=$(head -1 "$(knob_path)")"')"
has   "🔴 a knob annotated by hand with the same number is left as it is" "KNOB_HEAD=# mine, keep" "$OUT"
rm -f "$LCLAIM" "$LCLAIM.prev" "$FIX/.test_run/round.baseline"* "$FIX/.test_run/host_count_override.app"*

# (f) [Co-developed with claude code -- Adam] The record against status, a second --app, clean,
# and the branches the cells above never reach.
APP_REC="$FIX/.test_run/host_count_override.app"
base_of() { echo 'echo "BASE=$(sed -n "s/^host_count=//p" "$REPO/.test_run/round.baseline")"'; }
# A claim over a live --app fabric is a round in progress, not a knob nobody put back.
reset_fix; rm -rf "$LCLAIM" "$FIX/.test_run/round.baseline"* "$APP_REC"*
OUT="$(drive 'export NDT_OWNER=t; cmd_claim 60 "app round" >/dev/null 2>&1
NDT_APP_DIR='"$(q "$PKG_EXT")"'; up_p4 >/dev/null 2>&1; cmd_claim 60 "again" >/dev/null 2>&1
echo "KNOB_UP=$(host_count)"')"
has   "  claim, --app, claim: the knob holds the package's count" "KNOB_UP=3" "$OUT"
# git_lines is stubbed for every cell (FIX is no git repo); here it runs the real knob_row, the
# row this cell is about, so the knob reaches cmd_status the way it does on a real checkout.
OUT="$(run_status --check 'host_count() { host_count_in "$REPO"; }
git_lines() { knob_row; }
stale_pipeline() { return 1; }
sample_rate() { echo 256; }')"
check "🔴 claim, --app, claim: 'ndt status --check' exits 0" "0" "$(rc_of "$OUT")"
hasnt "🔴 and does not call the knob NOT RESTORED"         "NOT RESTORED" "$OUT"
has   "  it says 'ndt down' puts it back"                 "written by 'ndt up p4 --app'; the round started at 4 -- 'ndt down' puts it back" "$OUT"
# A knob changed by hand between two --app bring-ups is the user's: down puts back THAT value.
reset_fix; rm -rf "$LCLAIM" "$FIX/.test_run/round.baseline"* "$APP_REC"*
OUT="$(drive 'NDT_APP_DIR='"$(q "$PKG_EXT")"'; up_p4 >/dev/null 2>&1; printf "8\n" > "$(knob_path)"
unset NDT_TOPO; NDT_APP_DIR='"$(q "$PKG_OK")"'; up_p4 >/dev/null 2>&1; echo "KNOB_B=$(host_count)"
cmd_down >/dev/null 2>&1; echo "KNOB_DOWN=$(host_count)"')"
has   "  the second --app moved the hand-set 8 to 4"      "KNOB_B=4" "$OUT"
has   "🔴 down puts back the value from just before the second --app" "KNOB_DOWN=8" "$OUT"
reset_fix; rm -rf "$LCLAIM" "$FIX/.test_run/round.baseline"* "$APP_REC"*
OUT="$(drive 'NDT_APP_DIR='"$(q "$PKG_EXT")"'; up_p4 >/dev/null 2>&1; printf "8\n" > "$(knob_path)"
unset NDT_TOPO; NDT_APP_DIR='"$(q "$PKG_OK")"'; up_p4 >/dev/null 2>&1
export NDT_OWNER=t; cmd_claim 60 "after the second" >/dev/null 2>&1; '"$(base_of)"'
cmd_down >/dev/null 2>&1; echo "KNOB_DOWN=$(host_count)"; cmd_release')"
has   "🔴 a claim after it starts the round from the hand-set value" "BASE=8" "$OUT"
has   "🔴 and down puts that value back"                  "KNOB_DOWN=8" "$OUT"
check "  and release needs no hand-written number"        "0" "$(rc_of "$OUT")"
# 'ndt clean' is an assertion: on a live --app fabric it leaves the knob and the record alone.
reset_fix; rm -rf "$LCLAIM" "$FIX/.test_run/round.baseline"* "$APP_REC"*
OUT="$(drive 'NDT_APP_DIR='"$(q "$PKG_EXT")"'; up_p4 >/dev/null 2>&1; echo "BMV2=$(bmv2_count)"
sums() { cat "$(knob_path)" "$REPO/.test_run/host_count_override.app" "$REPO/.test_run/host_count_override.app.before" "$REPO/.test_run/host_count_override.app.wrote" 2>&1 | sha256sum | cut -c1-16; }
S1="$(sums)"; echo "REC=$([[ -e "$REPO/.test_run/host_count_override.app" ]] && echo present || echo absent)"
cmd_clean >/dev/null 2>&1; echo "SAME=$([[ "$(sums)" == "$S1" ]] && echo yes || echo no)"; echo "KNOB_CLEAN=$(host_count)"
cmd_down >/dev/null 2>&1; echo "KNOB_DOWN=$(host_count)"')"
has   "  the fabric is up and the record is there"        "BMV2=99" "$OUT"
has   "  (the record exists)"                             "REC=present" "$OUT"
has   "🔴 a standalone 'ndt clean' leaves the knob and the record byte for byte" "SAME=yes" "$OUT"
has   "🔴 so the knob still holds the package's count"     "KNOB_CLEAN=3" "$OUT"
has   "  and the later down still puts it back"           "KNOB_DOWN=4" "$OUT"
# No knob file before --app: the claim starts from the default and down removes the file again.
reset_fix; rm -rf "$LCLAIM" "$FIX/.test_run/round.baseline"* "$APP_REC"* "$FIX/p4_proxy/mininet/host_count_override"
OUT="$(drive 'NDT_APP_DIR='"$(q "$PKG_EXT")"'; up_p4 >/dev/null 2>&1
echo "REC_BEFORE=$(sed -n "s/^before=//p" "$REPO/.test_run/host_count_override.app")"
export NDT_OWNER=t; cmd_claim 60 "no knob file" >/dev/null 2>&1; '"$(base_of)"'
cmd_down >/dev/null 2>&1; echo "KNOB_FILE=$([[ -e "$(knob_path)" ]] && echo present || echo absent)"; cmd_release')"
has   "  the record says there was no knob file"          "REC_BEFORE=absent" "$OUT"
has   "🔴 a claim over it starts the round from the default" "BASE=4" "$OUT"
has   "🔴 and down removes the file --app created"         "KNOB_FILE=absent" "$OUT"
check "  and release needs no hand-written number"        "0" "$(rc_of "$OUT")"
# The copy of the old knob gone: down leaves the knob, says why, and drops the record.
reset_fix; rm -rf "$LCLAIM" "$FIX/.test_run/round.baseline"* "$APP_REC"*
OUT="$(drive 'NDT_APP_DIR='"$(q "$PKG_EXT")"'; up_p4 >/dev/null 2>&1; rm -f "$REPO/.test_run/host_count_override.app.before"
cmd_down 2>&1; echo "KNOB_DOWN=$(host_count)"
echo "REC=$([[ -e "$REPO/.test_run/host_count_override.app" ]] && echo present || echo absent)"')"
has   "🔴 with .before gone, down leaves the knob at the package's count" "KNOB_DOWN=3" "$OUT"
has   "  and says the copy is gone"                       "is gone (.test_run/host_count_override.app.before), so there is nothing to put back" "$OUT"
has   "  and drops the record"                            "REC=absent" "$OUT"
# A claim over a record the knob has left starts the round from the knob.
reset_fix; rm -rf "$LCLAIM" "$FIX/.test_run/round.baseline"* "$APP_REC"*
OUT="$(drive 'NDT_APP_DIR='"$(q "$PKG_EXT")"'; up_p4 >/dev/null 2>&1; printf "8\n" > "$(knob_path)"
echo "START=$(round_start_host_count)"
export NDT_OWNER=t; cmd_claim 60 "after a hand edit" >/dev/null 2>&1; '"$(base_of)"'')"
# Asked of round_start_host_count itself too: since a claim forgets such a record first, the
# claim alone can no longer show whether the function would trust it.
has   "🔴 with a record the knob has left, a round would start from the knob" "START=8" "$OUT"
has   "🔴 a claim over a record that no longer holds starts from the knob" "BASE=8" "$OUT"
rm -rf "$LCLAIM" "$LCLAIM.prev" "$FIX/.test_run/round.baseline"* "$APP_REC"*

# (g) [Co-developed with claude code -- Adam] A record that stopped holding must not come back
# when a hand edit happens to write the package's bytes again, and it ends with the round.
STATUS_KNOB='host_count() { host_count_in "$REPO"; }
git_lines() { knob_row; }
stale_pipeline() { return 1; }
sample_rate() { echo 256; }'
knob_set() { printf '%s\n' "$1" > "$FIX/p4_proxy/mininet/host_count_override"; }
# Claim at 8, a 4-host --app, no down: release points at down, the one command that puts 8 back.
reset_fix; rm -rf "$LCLAIM" "$LCLAIM.prev" "$FIX/.test_run/round.baseline"* "$APP_REC"*; knob_set 8
OUT="$(drive 'export NDT_OWNER=t; cmd_claim 60 "at 8" >/dev/null 2>&1
NDT_APP_DIR='"$(q "$PKG_OK")"'; up_p4 >/dev/null 2>&1; echo "KNOB_UP=$(host_count)"
cmd_release 2>&1; echo "REL1_RC=$?"')"
has   "  claim at 8, then a 4-host --app: the knob is 4"  "KNOB_UP=4" "$OUT"
has   "  release refuses"                                 "REL1_RC=1" "$OUT"
has   "🔴 and points at 'ndt down', which puts the 8 back" "ndt down      # 'ndt up p4 --app' wrote 4; the teardown puts 8 back" "$OUT"
hasnt "🔴 not at writing 8 by hand"                       "echo 8 > p4_proxy/mininet/host_count_override" "$OUT"
# The user writes 8 by hand anyway and releases; the next round starts at 8 and they choose 4.
OUT="$(drive 'export NDT_OWNER=t; printf "8\n" > "$(knob_path)"; cmd_release >/dev/null 2>&1; echo "REL2_RC=$?"
echo "REC=$([[ -e "$REPO/.test_run/host_count_override.app" ]] && echo present || echo absent)"
cmd_claim 60 "next round" >/dev/null 2>&1; '"$(base_of)"'
printf "4\n" > "$(knob_path)"')"
has   "  with 8 written back by hand, release succeeds"   "REL2_RC=0" "$OUT"
has   "🔴 and forgets the --app record"                    "REC=absent" "$OUT"
has   "  the next round starts at 8"                      "BASE=8" "$OUT"
OUT="$(run_status --check "$STATUS_KNOB")"
check "🔴 a hand-written 4 in the next round: 'ndt status --check' exits 1" "1" "$(rc_of "$OUT")"
has   "🔴 and calls the knob NOT RESTORED"                 "4 -- this round started at 8" "$OUT"
hasnt "  not 'written by ndt up p4 --app'"                "written by 'ndt up p4 --app'" "$OUT"
OUT="$(drive 'cmd_release 2>&1; echo "REL3_RC=$?"; cmd_down >/dev/null 2>&1; echo "KNOB_DOWN=$(host_count)"')"
has   "  release refuses the hand-written 4"              "REL3_RC=1" "$OUT"
has   "  with the echo advice, since down would not put it back" "echo 8 > p4_proxy/mininet/host_count_override" "$OUT"
has   "🔴 and 'ndt down' leaves the deliberate 4"          "KNOB_DOWN=4" "$OUT"
# That hint followed through: down puts the 8 back, and then the release goes through.
reset_fix; rm -rf "$LCLAIM" "$LCLAIM.prev" "$FIX/.test_run/round.baseline"* "$APP_REC"*; knob_set 8
OUT="$(drive 'export NDT_OWNER=t; cmd_claim 60 "at 8" >/dev/null 2>&1
NDT_APP_DIR='"$(q "$PKG_OK")"'; up_p4 >/dev/null 2>&1
cmd_release 2>&1; echo "REL1_RC=$?"
cmd_down >/dev/null 2>&1; echo "KNOB_DOWN=$(host_count)"
cmd_release 2>&1; echo "REL2_RC=$?"')"
has   "  release over the 4-host --app knob is refused"    "REL1_RC=1" "$OUT"
has   "  and names 'ndt down'"                             "ndt down      # 'ndt up p4 --app' wrote 4; the teardown puts 8 back" "$OUT"
has   "🔴 the refused release keeps the record: down puts the 8 back" "KNOB_DOWN=8" "$OUT"
has   "🔴 and the release after that exits 0"              "REL2_RC=0" "$OUT"
# --force over a holding record: the next round starts from the value released, and keeps it.
reset_fix; rm -rf "$LCLAIM" "$LCLAIM.prev" "$FIX/.test_run/round.baseline"* "$APP_REC"*; knob_set 8
OUT="$(drive 'export NDT_OWNER=t; cmd_claim 60 "at 8" >/dev/null 2>&1
NDT_APP_DIR='"$(q "$PKG_OK")"'; up_p4 >/dev/null 2>&1
cmd_release --force 2>&1; echo "REL_RC=$?"
cmd_claim 60 "next round" >/dev/null 2>&1; '"$(base_of)"'
cmd_down >/dev/null 2>&1; echo "KNOB_DOWN=$(host_count)"')"
has   "  release --force over the --app knob succeeds"    "REL_RC=0" "$OUT"
has   "  and says down will no longer put it back"        "'ndt down' will now leave host_count_override at 4" "$OUT"
has   "🔴 after release --force the next round starts at the released 4" "BASE=4" "$OUT"
has   "🔴 and its down leaves that 4"                      "KNOB_DOWN=4" "$OUT"
# A plain release with the knob at the round's start, over a record whose before is a mid-round 8.
reset_fix; rm -rf "$LCLAIM" "$LCLAIM.prev" "$FIX/.test_run/round.baseline"* "$APP_REC"*
OUT="$(drive 'export NDT_OWNER=t; cmd_claim 60 "at 4" >/dev/null 2>&1; printf "8\n" > "$(knob_path)"
NDT_APP_DIR='"$(q "$PKG_OK")"'; up_p4 >/dev/null 2>&1; echo "KNOB_UP=$(host_count)"
cmd_release >/dev/null 2>&1; echo "REL_RC=$?"
cmd_claim 60 "next round" >/dev/null 2>&1; '"$(base_of)"'
cmd_down >/dev/null 2>&1; echo "KNOB_DOWN=$(host_count)"')"
has   "  claim at 4, a hand-set 8, then a 4-host --app"   "KNOB_UP=4" "$OUT"
has   "  release at the round's 4 succeeds"               "REL_RC=0" "$OUT"
has   "🔴 a plain release forgets the record: the next round starts at 4" "BASE=4" "$OUT"
has   "🔴 and its down does not put the mid-round 8 back"  "KNOB_DOWN=4" "$OUT"
# No claim between: --app 4 -> 3, a hand-set 8, a claim, then a hand-set 3 (the package's bytes).
reset_fix; rm -rf "$LCLAIM" "$LCLAIM.prev" "$FIX/.test_run/round.baseline"* "$APP_REC"*
OUT="$(drive 'NDT_APP_DIR='"$(q "$PKG_EXT")"'; up_p4 >/dev/null 2>&1; printf "8\n" > "$(knob_path)"
export NDT_OWNER=t; cmd_claim 60 "at 8" >/dev/null 2>&1; '"$(base_of)"'
echo "REC=$([[ -e "$REPO/.test_run/host_count_override.app" ]] && echo present || echo absent)"
printf "3\n" > "$(knob_path)"')"
has   "  the claim starts the round at the hand-set 8"    "BASE=8" "$OUT"
has   "🔴 and forgets the record the knob had left"        "REC=absent" "$OUT"
OUT="$(run_status --check "$STATUS_KNOB")"
check "🔴 a hand-set 3 after it: 'ndt status --check' exits 1" "1" "$(rc_of "$OUT")"
has   "  and calls the knob NOT RESTORED"                 "3 -- this round started at 8" "$OUT"
OUT="$(drive 'cmd_down >/dev/null 2>&1; echo "KNOB_DOWN=$(host_count)"')"
has   "🔴 and 'ndt down' leaves the hand-set 3"            "KNOB_DOWN=3" "$OUT"
# The record holds but its before no longer gives the round's start (the copy is gone): no
# up_wrote line excuses the knob, so it is NOT RESTORED, and release does not point at down.
reset_fix; rm -rf "$LCLAIM" "$LCLAIM.prev" "$FIX/.test_run/round.baseline"* "$APP_REC"*
OUT="$(drive 'NDT_APP_DIR='"$(q "$PKG_EXT")"'; up_p4 >/dev/null 2>&1
export NDT_OWNER=t; cmd_claim 60 "over --app" >/dev/null 2>&1; '"$(base_of)"'
rm -f "$REPO/.test_run/host_count_override.app.before"
echo "UPW=$(sed -n "s/^up_wrote=//p" "$REPO/.test_run/round.baseline")"
echo "HOLDS=$(app_knob_count_holds && echo yes || echo no)"')"
has   "  a claim over --app 4 -> 3 starts at 4"           "BASE=4" "$OUT"
has   "  the record still holds the knob"                 "HOLDS=yes" "$OUT"
check "  and the baseline has no up_wrote line"           "UPW=" "$(/usr/bin/grep '^UPW=' <<<"$OUT")"
OUT="$(run_status --check "$STATUS_KNOB")"
check "🔴 with the record's before missing: --check exits 1" "1" "$(rc_of "$OUT")"
has   "🔴 and the knob is NOT RESTORED"                    "3 -- this round started at 4" "$OUT"
hasnt "  not 'ndt down' puts it back"                     "'ndt down' puts it back" "$OUT"
OUT="$(drive 'cmd_release 2>&1')"
has   "🔴 release gives the echo advice"                   "echo 4 > p4_proxy/mininet/host_count_override" "$OUT"
hasnt "  and does not point at 'ndt down'"                "the teardown puts 4 back" "$OUT"
# The same refusal where the before is there but is not the round's start (a hand-set 8 before the
# package): up_wrote excuses the knob during the round, 'ndt down' would put 8 back, not the 4.
reset_fix; rm -rf "$LCLAIM" "$LCLAIM.prev" "$FIX/.test_run/round.baseline"* "$APP_REC"*
OUT="$(drive 'export NDT_OWNER=t; cmd_claim 60 "at 4" >/dev/null 2>&1; printf "8\n" > "$(knob_path)"
NDT_APP_DIR='"$(q "$PKG_EXT")"'; up_p4 >/dev/null 2>&1; echo "KNOB_UP=$(host_count)"
echo "UPW=$(sed -n "s/^up_wrote=//p" "$REPO/.test_run/round.baseline")"
echo "HOLDS=$(app_knob_count_holds && echo yes || echo no)"; '"$(base_of)"'')"
has   "  claim at 4, a hand-set 8, then a 3-host --app"    "KNOB_UP=3" "$OUT"
has   "  the record holds the knob"                        "HOLDS=yes" "$OUT"
has   "  the round started at 4, and ndt wrote the 3"      "BASE=4" "$OUT"
has   "  up_wrote is the package's 3"                      "UPW=3" "$OUT"
OUT="$(run_status --check "$STATUS_KNOB")"
check "  the record's before is 8, so --check still exits 0" "0" "$(rc_of "$OUT")"
# [Co-developed with claude code -- Adam] The row names the command that wrote the 3 -- the
# --app bring-up -- and not an `ndt up p4 3` built from the knob's value, which nobody typed.
has   "🔴 and shows the yellow line naming the --app bring-up that wrote it" "3, written by 'ndt up p4 --app $PKG_EXT' at" "$OUT"
hasnt "🔴 not an 'ndt up p4 3' nobody typed"               "written by 'ndt up p4 3'" "$OUT"
hasnt "🔴 not 'ndt down' puts it back"                     "'ndt down' puts it back" "$OUT"
OUT="$(drive 'cmd_release 2>&1; echo "REL_RC=$?"')"
has   "  release refuses"                                  "REL_RC=1" "$OUT"
has   "🔴 and gives the echo advice, not the down hint"    "echo 4 > p4_proxy/mininet/host_count_override" "$OUT"
hasnt "🔴 not 'ndt down'"                                   "the teardown puts 4 back" "$OUT"
OUT="$(drive 'cmd_down >/dev/null 2>&1; echo "KNOB_DOWN=$(host_count)"')"
has   "  and 'ndt down' puts the hand-set 8 back"          "KNOB_DOWN=8" "$OUT"
rm -rf "$LCLAIM" "$LCLAIM.prev" "$FIX/.test_run/round.baseline"* "$APP_REC"*
# [Co-developed with claude code -- Adam] Claim at 8, a 4-host --app, `ndt down` puts the 8 back,
# and then the user writes 4 by hand. That 4 equals what the --app bring-up wrote, but the write
# it was is gone: it is a hand edit, NOT RESTORED, and --check fails.
reset_fix; rm -rf "$LCLAIM" "$LCLAIM.prev" "$FIX/.test_run/round.baseline"* "$APP_REC"*; knob_set 8
OUT="$(drive 'export NDT_OWNER=t; cmd_claim 60 "at 8" >/dev/null 2>&1
NDT_APP_DIR='"$(q "$PKG_OK")"'; up_p4 >/dev/null 2>&1; echo "KNOB_UP=$(host_count)"
cmd_down >/dev/null 2>&1; echo "KNOB_DOWN=$(host_count)"
echo "UPW_LINES=$(grep -c "^up_wrote" "$REPO/.test_run/round.baseline")"')"
has   "  claim at 8, then a 4-host --app: the knob is 4"  "KNOB_UP=4" "$OUT"
has   "  'ndt down' puts the 8 back"                      "KNOB_DOWN=8" "$OUT"
has   "🔴 and forgets the note of the write it undid"      "UPW_LINES=0" "$OUT"
knob_set 4
OUT="$(run_status --check "$STATUS_KNOB")"
check "🔴 a hand-written 4 after that: 'ndt status --check' exits 1" "1" "$(rc_of "$OUT")"
has   "🔴 and calls the knob NOT RESTORED"                 "4 -- this round started at 8" "$OUT"
hasnt "🔴 not excused as a write by 'ndt up p4'"           "4, written by" "$OUT"
rm -rf "$LCLAIM" "$LCLAIM.prev" "$FIX/.test_run/round.baseline"* "$APP_REC"*
# [Co-developed with claude code -- Adam] Claim at 8, a 4-host --app, then the user writes 8 back
# and 4 again by hand, with no `ndt down` between: the file holds the package's bytes but is not
# the file the package wrote, so the --app row no longer excuses it. A second --app of the same
# package writes nothing and does not excuse it either; `ndt down` still puts the 8 back.
reset_fix; rm -rf "$LCLAIM" "$LCLAIM.prev" "$FIX/.test_run/round.baseline"* "$APP_REC"*; knob_set 8
OUT="$(drive 'export NDT_OWNER=t; cmd_claim 60 "at 8" >/dev/null 2>&1
NDT_APP_DIR='"$(q "$PKG_OK")"'; up_p4 >/dev/null 2>&1; echo "KNOB_UP=$(host_count)"')"
has   "  (claim at 8, then a 4-host --app: the knob is 4)" "KNOB_UP=4" "$OUT"
OUT="$(run_status --check "$STATUS_KNOB")"
has   "🔴 the package's own write is the --app warning"   "4, written by 'ndt up p4 --app'; the round started at 8" "$OUT"
sleep 0.02; knob_set 8; knob_set 4
OUT="$(run_status --check "$STATUS_KNOB")"
check "🔴 8 and then 4 by hand: 'ndt status --check' exits 1" "1" "$(rc_of "$OUT")"
has   "🔴 and calls the knob NOT RESTORED"                 "4 -- this round started at 8" "$OUT"
hasnt "🔴 not the --app warning"                           "'ndt down' puts it back" "$OUT"
has   "🔴 and says the --app bring-up wrote 4 and the file changed since" \
      "'ndt up p4 --app $PKG_OK' wrote 4 at" "$OUT"
OUT="$(drive 'NDT_APP_DIR='"$(q "$PKG_OK")"'; up_p4 >/dev/null 2>&1; echo "UP_RC=$?"')"
has   "  (a second --app of the same package comes up)"   "UP_RC=0" "$OUT"
OUT="$(run_status --check "$STATUS_KNOB")"
check "🔴 does not excuse the hand-written 4: --check exits 1" "1" "$(rc_of "$OUT")"
OUT="$(drive 'cmd_down >/dev/null 2>&1; echo "KNOB_DOWN=$(host_count)"')"
has   "🔴 'ndt down' still puts the 8 back over the byte-identical copy" "KNOB_DOWN=8" "$OUT"
rm -rf "$LCLAIM" "$LCLAIM.prev" "$FIX/.test_run/round.baseline"* "$APP_REC"*
# The put-back itself fails: down exits 1 and the claim note names it. The switch manifest and
# the stand-in switch count go after the bring-up (section 21's move), so no residue makes the rc 1.
reset_fix
OUT="$(drive 'export NDT_OWNER=t; cmd_claim 60 "app round" >/dev/null 2>&1
NDT_APP_DIR='"$(q "$PKG_EXT")"'; up_p4 >/dev/null 2>&1; mv "$MANIFEST" "$MANIFEST.aside"; rm -f "$REPO/bmv2_count"
cp() { [[ "${@: -1}" == "$(knob_path)" ]] && return 1; command cp "$@"; }
cmd_down 2>&1; echo "DOWN_RC=$?"; echo "KNOB_DOWN=$(host_count)"')"
mv "$FIX/manifest.json.aside" "$FIX/manifest.json"
has   "  the put-back fails and says so"                  "could NOT put p4_proxy/mininet/host_count_override back: it reads 3" "$OUT"
has   "🔴 'ndt down' exits 1"                              "DOWN_RC=1" "$OUT"
has   "🔴 and the claim note names the step"               "claim note now says the teardown did not verify clean: putting host_count_override back" "$OUT"
has   "  the knob is still the package's 3"               "KNOB_DOWN=3" "$OUT"
rm -rf "$LCLAIM" "$LCLAIM.prev" "$FIX/.test_run/round.baseline"* "$APP_REC"*
# The header on a fabric where every switch runs the package's own program names no rate at all.
PKG_ONE="$FIX/packages/one-foreign"; mkpkg "$PKG_ONE" ndtwin 1 1 firewall
reset_fix
OUT="$(drive 'NDT_APP_DIR='"$(q "$PKG_ONE")"'; up_p4')"
has   "🔴 an all-foreign fabric's header says no switch has a compiled rate" \
      "sample rate  none: every switch runs the package's own program" "$OUT"
hasnt "  and does not name a rate only where ndtwin_switch.json runs" "only where ndtwin_switch.json runs" "$OUT"

# =============================================================================================
section "25. 🔴 an NTG mode NTG does not know, with --app: refused, and the app knob does not move"
# =============================================================================================
# [Co-developed with claude code -- Adam]
# up_p4 refuses a fresh fabric when the NTG config the P4 bridge will hand NTG names a mode NTG does
# not know (tests/shell/test_ndt_up_down_robust.sh, section 28, is where the refusal itself is
# measured). What is added here is the --app side: the knob this command writes is the one an
# earlier package left, and a refusal that moved it would leave the next hand-run bridge building
# somebody else's fabric. Both ways in are driven -- a package, and an exercise directory that is
# converted first -- each beside a control over a mode NTG knows, so "nothing moved" is read from
# an instrument that can be seen moving.
# The NTG checkout is a fixture of this section's own, and so is the module that reads it: the
# stubs above point LAB_DEFAULT_NTG_DIR at a path with nothing in it (so no real checkout decides
# the cells before this one), and the mutation gate runs a copy of ndt with no p4_proxy/ beside it.
NTGP="$FIX/ntg-prompt"; mkdir -p "$NTGP/setting"
printf -- '---\ninventory:\n  plugin: SimpleInventory\n  options:\n    host_file: "./setting/Mininet.yaml"\n' > "$NTGP/NTG.yaml"
ntg_mode() { printf -- '---\nMininet_Testbed:\n  data:\n    mode: "%s" \n' "$1" > "$NTGP/setting/Mininet.yaml"; }
NTGSEAM='LAB_DEFAULT_NTG_DIR='"$(q "$NTGP")"'; NTG_CONFIG_MODULE='"$(q "$REAL_REPO/p4_proxy/mininet/ntg_config.py")"'; '

# --- a package ----------------------------------------------------------------------------
reset_fix; plant_knob; ntg_mode prompt
KNOB_SEED="$(sha256sum < "$KNOB")"
OUT="$(drive "$NTGSEAM"'NDT_APP_DIR='"$(q "$PKG_EXT")"'; up_p4')"
check "🔴 --app <package> over a mode NTG does not know is refused (5)" "5" "$(rc_of "$OUT")"
has   "  naming the mode"                                  'NTG does not know mode "prompt"' "$OUT"
has   "  and the command that sets one NTG knows"          "ndt ntg custom_command" "$OUT"
check "🔴 the app knob an earlier package left is byte-identical" "$KNOB_SEED" "$(sha256sum < "$KNOB" 2>/dev/null)"
check "  and does not name the package that was refused"    "$PKG_OK" "$(knob_state)"
check "  host_count_override was not moved (the package has 3 hosts)" "4" \
      "$(sed -n '1p' "$FIX/p4_proxy/mininet/host_count_override")"
check "🔴 NOTHING on the machine was reached"               "sudo=0 stack=0" "$(touched)"
check "  and no up.target was recorded"                     "0" "$([[ -e "$FIX/.test_run/up.target" ]] && echo 1 || echo 0)"
reset_fix; plant_knob; ntg_mode cli
OUT="$(drive "$NTGSEAM"'NDT_APP_DIR='"$(q "$PKG_EXT")"'; up_p4')"
check "🔴 control: the same package over a mode NTG knows comes up" "0" "$(rc_of "$OUT")"
check "  and the knob now names it"                         "$PKG_EXT" "$(knob_state)"
check "  and the machine WAS reached -- the instrument moves" "sudo=1 stack=1" "$(touched)"

# --- an exercise directory, converted first ---------------------------------------------------
# [Co-developed with claude code -- Adam] The generated package has 4 hosts, so the host-count knob is
# started at 8 here: a knob left at 4 would read the same whether or not anything wrote it.
reset_one; plant_knob; ntg_mode prompt
printf '8\n' > "$FIX/p4_proxy/mininet/host_count_override"
mkdir -p "$EX/pod-topo"; echo '{}' > "$EX/pod-topo/topology.json"
KNOB_SEED="$(sha256sum < "$KNOB")"
OUT="$(drive "$ONE$NTGSEAM"'NDT_APP_DIR='"$(q "$EX")"'; up_p4')"
check "🔴 --app <exercise> over a mode NTG does not know is refused (5)" "5" "$(rc_of "$OUT")"
has   "  naming the mode"                                  'NTG does not know mode "prompt"' "$OUT"
check "🔴 the app knob an earlier package left is byte-identical" "$KNOB_SEED" "$(sha256sum < "$KNOB" 2>/dev/null)"
check "  and does not name the generated package"           "$PKG_OK" "$(knob_state)"
check "🔴 host_count_override was not moved (8, not the generated package's 4)" "8" \
      "$(sed -n '1p' "$FIX/p4_proxy/mininet/host_count_override")"
check "🔴 NOTHING on the machine was reached"               "sudo=0 stack=0" "$(touched)"
check "  and no up.target was recorded"                     "0" "$([[ -e "$FIX/.test_run/up.target" ]] && echo 1 || echo 0)"
reset_one; plant_knob; ntg_mode cli
printf '8\n' > "$FIX/p4_proxy/mininet/host_count_override"
mkdir -p "$EX/pod-topo"; echo '{}' > "$EX/pod-topo/topology.json"
OUT="$(drive "$ONE$NTGSEAM"'NDT_APP_DIR='"$(q "$EX")"'; up_p4')"
check "🔴 control: the same exercise over a mode NTG knows comes up" "0" "$(rc_of "$OUT")"
check "  and the knob names the generated package"          "$GEN" "$(knob_state)"
check "  and the host-count knob moved to the package's 4 -- the instrument moves" "4" \
      "$(sed -n '1p' "$FIX/p4_proxy/mininet/host_count_override")"
check "  and the machine WAS reached -- the instrument moves" "sudo=1 stack=1" "$(touched)"
rm -rf "$FIX/exercises" "$GEN"

printf '\n'
echo "Ran $((PASS+FAIL)) checks, $FAIL failed"
(( FAIL == 0 ))
