#!/usr/bin/env bash
#
# Does `ndt status --check` say what is left on the NETWORK, and does it go red on it?
#
# [Co-developed with claude code -- Adam]
#
# FIXED-ISSUES G-12, measured 2026-09-05 (R6, 1/1, OVS). An app took `graph_lock`, installed a
# rule on s2 (pri 96) and was killed by pid. Both survived, and:
#
#     ndt apps orphans      ok  no untracked app processes        rc 0
#     ndt status --check                                          rc 0
#
# `--check` compares the running lab against the last `ndt up` target -- data plane, host count,
# kernel graph, topology sha256. None of those is a flow table, so it was right and silent. Decision
# 09-06 (AGAINST leaving --check alone): it prints a residue row and residue makes it red.
#
# 🔴 FOUR DIRECTIONS, because "make --check see residue" has three wrong answers that look
# like fixes:
#   * always red -- group 2's clean fabric must stay rc 0, or the gate is ignored inside a day;
#   * red on every "could not check" -- groups 8 and 9: a question nobody could answer (a lost
#     window, an unanswered lock probe, an unreadable table) stays rc 0, said in words. What IS
#     red is narrower and was decided on 2026-12-07: a rule ndt could not date (group 4 on P4,
#     9.10 on OVS) is a problem, rc 1 with a baseline; [Co-developed with claude code -- Adam]
#   * silent on "could not check" -- group 4 again, from the other side: it must SAY it did not
#     check, in words, and must never be printed as clean;
#   * scanning on plain `ndt status` too -- group 5: the scan is a flow-table GET plus three
#     acquire POSTs, and plain `status` is read dozens of times an hour.
#
# Offline: REPO is redirected into a temp dir, the kernel is a stub, no port is opened, no
# acquire is POSTed and no flow table is fetched.
#
# Env:  NDT_UNDER_TEST=<path>   (the mutation gate points this at a copy)
# Run:  bash tests/shell/test_ndt_status_residue_row.sh
set -uo pipefail

export NO_COLOR=1
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NDT="${NDT_UNDER_TEST:-$HERE/../../tools/test_workflow/ndt}"
[[ -r "$NDT" ]] || { echo "no ndt at $NDT"; exit 2; }
for sib in ports.sh sudo_surface.sh; do
    [[ -r "$(dirname "$NDT")/$sib" ]] || { echo "ndt needs $sib beside it; not at $(dirname "$NDT")/$sib"; exit 2; }
done

PASS=0; FAIL=0
t_ok()  { PASS=$((PASS+1)); printf '  ok       %s\n' "$1"; }
t_bad() { FAIL=$((FAIL+1)); printf '  FAILED   %s\n             %s\n' "$1" "$2"; }
check() { [[ "$2" == "$3" ]] && t_ok "$1" || t_bad "$1" "expected: [$2]  actual: [$3]"; }
has()   { grep -qF -- "$2" <<<"$3" && t_ok "$1" || t_bad "$1" "no match for '$2'"; }
hasnt() { grep -qF -- "$2" <<<"$3" && t_bad "$1" "unexpected '$2' in the output" || t_ok "$1"; }
section() { printf '\n%s\n' "$1"; }

FIX="$(mktemp -d "${TMPDIR:-/tmp}/ndt-residue-row-XXXXXX")"
trap 'rm -rf "$FIX"' EXIT
mkdir -p "$FIX/.test_run/pids" "$FIX/.test_run/logs" "$FIX/setting" "$FIX/p4_proxy/mininet"
printf '4\n' > "$FIX/p4_proxy/mininet/host_count_override"

# --- fixtures: a healthy 4-host OVS fabric that --check has every reason to pass -----------
mk_topo() {   # <file> <hosts> <edges>
    python3 - "$FIX/setting/$1" "$2" "$3" <<'PY'
import json, sys
p, h, e = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
nodes = [{"vertex_type": 0, "id": i} for i in range(10)]
nodes += [{"vertex_type": 1, "id": 1000 + i} for i in range(h)]
json.dump({"nodes": nodes, "edges": [{"src": i % 10, "dst": (i + 1) % 10} for i in range(e)]},
          open(p, "w"))
PY
}
mk_topo StaticNetworkTopologyOVS_10Switches_4Hosts.json 4 40
mk_topo StaticNetworkTopologyP4_10Switches_4Hosts.json  4 40
OVS4="setting/StaticNetworkTopologyOVS_10Switches_4Hosts.json"
P4_4="setting/StaticNetworkTopologyP4_10Switches_4Hosts.json"

python3 - "$FIX/graph.json" <<'PY'
import json, sys
sw = [{"vertex_type": 0, "is_up": True, "is_enabled": True, "admin_disabled": False, "id": i}
      for i in range(10)]
sw += [{"vertex_type": 1, "id": 1000 + i} for i in range(4)]
ed = [{"is_up": True, "admin_disabled": False, "src": i % 10, "dst": (i + 1) % 10}
      for i in range(40)]
json.dump({"nodes": sw, "edges": ed}, open(sys.argv[1], "w"))
PY

# The `ndt up` record --check compares against. `record p4` is what makes group 4's P4 cases
# a HEALTHY P4 fabric rather than an OVS record with a bmv2 plane under it: without it the
# dataplane row mismatches and the rc 0 those cases assert would be about the wrong thing.
record() {   # <plane>
    local topo="$OVS4"; [[ "$1" == p4 ]] && topo="$P4_4"
    printf 'plane=%s\nhosts=4\ntopology=%s\ntopology_sha256=%s\nmodel_hosts=4\nmodel_edges=40\nat=%s\nby=fixture\nbuilder=up_%s\n' \
        "$1" "$topo" "$(sha256sum "$FIX/$topo" | cut -d' ' -f1)" "$(date +%s)" "$1" \
        > "$FIX/.test_run/up.target"
}
record ovs

# The flow table. `age` dates the app's own pri-96 rule; the rest is the fabric's baseline.
mk_entries() {   # <app-rule-age-seconds>
    python3 - "$FIX/entries.json" "$1" <<'PY'
import json, sys
p, age = sys.argv[1], int(sys.argv[2])
def row(dur, pri, acts):
    return {"actions": acts, "byte_count": 0, "cookie": 0, "duration_sec": dur,
            "duration_nsec": 91000000, "flags": 0, "hard_timeout": 0, "idle_timeout": 0,
            "length": 96, "match": {"in_port": 1}, "packet_count": 0,
            "priority": pri, "table_id": 0}
json.dump([{"dpid": 1, "flows": {"1": [row(9000, 10, ["OUTPUT:1"])]}},
           {"dpid": 2, "flows": {"2": [row(age, 96, ["OUTPUT:2"])]}}], open(p, "w"))
PY
}
mk_entries 9000

# [Co-developed with claude code -- Adam]
# 🔴 2026-09-12. The window a dead pid's pidfile opens is now CLOSED at the app's own log mtime, so
# the fixture leaves that log behind -- and windows with te rather than energy, because energy is
# the one app of the five with no log channel on any machine (`ndtwin-lab energy-start` is a bare
# tmux session, no `script -f`). An energy pidfile therefore seals to a ZERO-LENGTH window, which is
# the right answer for it and the wrong fixture for a suite about a rule that IS inside a window.
# Same move group 5L of tests/shell/test_apps_residue.sh made on 2026-09-07, for the same reason.
started_ago() { : > "$FIX/.test_run/pids/app_$1.pid"
                touch -d "@$(( $(date +%s) - $2 ))" "$FIX/.test_run/pids/app_$1.pid"
                printf 'the app wrote this\n' > "$FIX/.test_run/logs/app_$1.log"; }
started_ago te 600

# --- the seam ------------------------------------------------------------------------------
# Everything that would describe THIS machine is answered by an FX_ variable; check_up_target,
# the residue scan, residue_verdict and status_residue_row itself all run for real.
STUBS='
REPO="'"$FIX"'"
CLAIM="$REPO/.test_run/lab.claim"; HANDOFF="$REPO/.test_run/lab.handoff"
MANIFEST="$REPO/manifest.json"
claim_line() { echo none; }
git_lines() { :; }
in_flight() { :; }
foreign_claim() { :; }
sample_rate() { echo 256; }
rate_source() { echo "fixture"; }
bmv2_binary() { echo "fixture-bmv2"; }
stale_pipeline() { return 1; }
source_ahead_of_build() { return 1; }
bmv2_count() { echo 0; }
mn_count() { echo 14; }
fabric_host_count() { echo 4; }
ovs_bridge_count() { echo 10; }
ovs_daemon_running() { return 0; }
topo_session() { return 0; }
live_dataplane_kind() { echo "${FX_PLANE:-ovs}"; }
# 3-51: where the lab helper starts sim, and therefore where sim'"'"'s log is looked for. Stubbed
# for the same reason as the rest of this seam: the real one resolves the MAIN CHECKOUT, whose
# .test_run/logs/app_sim.log is a real file left by a real run, and group 2'"'"'s "a clean fabric
# is still GREEN" must not depend on what is in another tree. The rule itself is group 1 of
# tests/shell/test_ndt_helper_apps_window.sh.
lab_kernel_dir() { echo "$REPO"; }
port_open() { case "$1" in
                8000) if [[ -n "${FX_OPEN_ASKS:-}" ]]; then
                          # [Co-developed with claude code -- Adam]
                          # open for the first FX_OPEN_ASKS asks of :8000, closed after; the asks come
                          # from different subshells, so they are counted in a file
                          local n; n=$(( $(cat "$REPO/port8000.asks" 2>/dev/null || echo 0) + 1 ))
                          echo "$n" > "$REPO/port8000.asks"
                          (( n <= FX_OPEN_ASKS )) && return 0
                          # the asks it answered "closed" are counted in a second file
                          echo $(( $(cat "$REPO/port8000.refused" 2>/dev/null || echo 0) + 1 )) > "$REPO/port8000.refused"
                          return 1
                      else [[ "${FX_KERNEL_UP:-1}" == 1 ]]; fi ;;
                *) return 1 ;; esac; }
http_get_graph() { cat "$REPO/graph.json"; }
http_get_flow_entries() { [[ "${FX_NO_TABLE:-0}" == 1 ]] || cat "$REPO/entries.json"; }
lock_probe() { case "${FX_LOCKS:-free}" in
                 held) [[ "$1" == graph_lock ]] && echo "held 4 30" || echo free ;;
                 blind) echo "unknown :8000 gave no answer" ;;
                 # [Co-developed with claude code -- Adam]
                 # exactly one lock, the one FX_BLIND_LOCK names, gets no answer; the others answer free
                 partial) [[ "$1" == "${FX_BLIND_LOCK:-}" ]] && echo "unknown :8000 gave no answer" || echo free ;;
                 # [Co-developed with claude code -- Adam]
                 # graph_lock is held, the lock FX_BLIND_LOCK names gets no answer, the rest answer free
                 held_partial) if [[ "$1" == graph_lock ]]; then echo "held 4 30"
                               elif [[ "$1" == "${FX_BLIND_LOCK:-}" ]]; then echo "unknown :8000 gave no answer"
                               else echo free; fi ;;
                 *) echo free ;; esac; }
netem_count() { echo 0; }
ndt_sudo_report() { return 0; }
ndt_sudo_rows() { echo one-row; }
app_probe() { APP_STATE=not-running; }
lab_version_verdict() { echo "same fixture-sha fixture-sha"; }
'
# [Co-developed with claude code -- Adam]
# On the P4 plane the report reads the proxy's rule clock (GET /p4/rule_clock on :8081) and this
# host's CLOCK_MONOTONIC and boot id: from $REPO/rule_clock.json (no file = no answer), FX_MONO
# and FX_BOOT. The scan finds no process, so a window is a stop's record (rec_window below). And
# `curl` is a guard: every call is logged to curl_guard.log, answers nothing, and the last check
# of the suite fails on any line there.
STUBS="$STUBS"'
mono_boot_read() { echo "${FX_MONO:-5000.400000} ${FX_BOOT:-boot-a}"; }
proxy_rule_clock() {
    echo x >> "$REPO/rule_clock.reads"
    [[ -f "$REPO/rule_clock.json" ]] || { printf "\n000"; return 0; }
    cat "$REPO/rule_clock.json"; printf "\n%s" "${FX_CLOCK_CODE:-200}"
}
proxy_switch_state() { cat "$REPO/switch_state.json" 2>/dev/null; }
app_ps_snapshot() { :; }
curl() { echo "curl $*" >> "$REPO/curl_guard.log"; return 7; }
# [Co-developed with claude code -- Adam] On P4, ndt apps stop reads the status of the kernel
# dispatcher and pauses between two reads; neither may happen in this suite: both log to the guard.
dispatch_status_read() { echo "dispatch_status_read" >> "$REPO/curl_guard.log"; printf "\n000"; }
stop_wait_pause() { echo "stop_wait_pause $*" >> "$REPO/curl_guard.log"; }
'
# A stop's two records for <app>: its wall-clock window and, beside it, the same window on
# CLOCK_MONOTONIC (mono 4400..4990, boot-a, tail pending), with no pidfile.
rec_window() {
    local now; now="$(date +%s)"
    rm -f "$FIX/.test_run/pids/app_$1.pid" "$FIX/.test_run/logs/app_$1.log"
    mkdir -p "$FIX/.test_run/apps"
    printf 'start=%s\nend=%s\nby=fixture\n' "$(( now - 600 ))" "$(( now - 10 ))" > "$FIX/.test_run/apps/$1.window"
    printf 'wall_start=%s\nwall_end=%s\nstart_src=etimes\nmono_start=4400\nmono_seen=4990\nmono_end=4990\ntail=pending\nboot_id=boot-a\n' \
        "$(( now - 600 ))" "$(( now - 10 ))" > "$FIX/.test_run/apps/$1.window.clock"
}
no_window() { rm -f "$FIX/.test_run/apps/$1.window" "$FIX/.test_run/apps/$1.window.clock"; }
# mk_p4 <healthy|rewrite> -- the kernel's table (rows 9000 s old) and the proxy's rule clock for a
# 2-switch P4 fabric on NDTwin's pipeline. healthy: every route the control plane's. rewrite: the
# routes to 10.0.0.2 on both switches rewritten in place by an app inside the window.
mk_p4() {
    python3 - "$FIX" "$1" <<'PY'
import json, sys
fix, state = sys.argv[1], sys.argv[2]
def entry(dst, writer, content=None, out=2):
    return {"table": "MyIngress.ipv4_lpm", "priority": 0,
            "match": {"hdr.ipv4.dstAddr": {"type": "lpm", "value": dst, "prefix_len": 32}},
            "shown": {"priority": 0, "match": {"dl_type": 2048, "nw_dst": dst}, "actions": ["OUTPUT:%d" % out]},
            "first_at": 1000.0, "content_at": content, "writer": writer}
def sw(*ents):
    return {"pipeline_ndtwin": True, "read_ok": True, "read_error": None, "read_mono": 5000.1,
            "complete": True, "complete_why": None, "replay_restored": None,
            "unrendered_entries": 0, "undated_rows": 0, "entries": list(ents)}
rw = state == "rewrite"
switches = {"1": sw(entry("10.0.0.1", "control_plane", out=1),
                    entry("10.0.0.2", "api" if rw else "control_plane", 4700.0 if rw else None)),
            "2": sw(entry("10.0.0.2", "api" if rw else "control_plane", 4700.0 if rw else None, out=1))}
def row(dst, out):
    return {"actions": ["OUTPUT:%d" % out], "byte_count": 0, "cookie": 0, "duration_sec": 9000,
            "duration_nsec": 91000000, "flags": 0, "hard_timeout": 0, "idle_timeout": 0,
            "length": 96, "match": {"dl_type": 2048, "nw_dst": dst}, "packet_count": 0,
            "priority": 0, "table_id": 0}
json.dump([{"dpid": int(d), "flows": {d: [row(e["shown"]["match"]["nw_dst"],
                                              int(e["shown"]["actions"][0].split(":")[1]))
                                          for e in s["entries"]]}}
           for d, s in sorted(switches.items())], open(fix + "/entries.json", "w"))
json.dump({"v": 1, "host_boot_id": "boot-a", "proxy_boot_id": "proxy-1", "boot_mono": 900.0,
           "mono_now": 5000.2, "api_writes_in_flight": 0, "switches": switches},
          open(fix + "/rule_clock.json", "w"))
PY
}
# The P4 state every P4 case starts from: te's window from its stop's record, routes rewritten.
p4_state() {   # <healthy|rewrite> [windows: 1|2]
    rm -f "$FIX/.test_run/pids/app_te.pid" "$FIX/.test_run/pids/app_nsr.pid" \
          "$FIX/.test_run/logs/app_te.log" "$FIX/.test_run/logs/app_nsr.log"
    no_window te; no_window nsr
    rec_window te; [[ "${2:-1}" == 2 ]] && rec_window nsr
    mk_p4 "$1"
}
p4_clear() { no_window te; no_window nsr; rm -f "$FIX/rule_clock.json"; }
run_status() {   # [--check] -> the whole report plus a trailing RC=<n>
    bash -c "source '$NDT' >/dev/null 2>&1
$STUBS
cmd_status ${1:-}
echo \"RC=\$?\"" 2>&1
}
rc_of() { sed -n 's/^RC=//p' <<<"$1" | tail -1; }

# ==========================================================================================
section "1. G-12: a rule left inside an app's window makes --check RED"
mk_entries 300
OUT="$(run_status --check)"
has   "🔴 --check prints a rules-in-window row"          "rules-in-window" "$OUT"
has   "  naming what it found"                           "1 rule(s) inside an app window" "$OUT"
has   "  and where the detail is"                        "ndt apps orphans" "$OUT"
has   "🔴 it is listed as a problem"                     "- rules-in-window:" "$OUT"
check "🔴 and --check exits 1 (it exited 0 over this on 09-05)" "1" "$(rc_of "$OUT")"
hasnt "  and does not also say ok"                       "check: ok" "$OUT"

section "2. 🔴 the other direction: a clean fabric is still GREEN"
# Without this the whole change is satisfied by a --check that is always red, and a gate that
# is always red is a gate nobody reads -- which is how G-12's own green checks stopped being
# read from the other end.
mk_entries 9000
OUT="$(run_status --check)"
has   "it says the network was asked and is clean"       "rules-in-window none" "$OUT"
has   "  and that it asked rather than assumed"          "asked, not assumed" "$OUT"
check "🔴 rc 0"                                          "0" "$(rc_of "$OUT")"
has   "  check: ok"                                      "check: ok" "$OUT"

section "3. a held lock is residue too, with no rule anywhere"
OUT="$(FX_LOCKS=held run_status --check)"
has   "the lock is counted"                              "1 lock(s) HELD" "$OUT"
check "🔴 and --check is red on it"                      "1" "$(rc_of "$OUT")"

section "4. 🔴 'could not check' is said in words; a rule that could not be dated is a problem"
# [Co-developed with claude code -- Adam]
# On P4 ndt dates rules from the proxy's rule clock. A route an app rewrote in place inside its
# window (every route an app sets for a host) cannot be dated: its first write is the bring-up's.
# Decided 2026-12-07: a rule ndt could not date is a --check problem (rc 1 with a baseline), on
# every plane. The row still says NOT CHECKED and never 'none'.
record p4
p4_state rewrite; rm -f "$FIX/rule_clock.reads"
OUT="$(FX_PLANE=p4 run_status --check)"
check "  premise: the fixture rule clock was read"         "yes" "$([[ -s "$FIX/rule_clock.reads" ]] && echo yes || echo no)"
has   "it says NOT CHECKED"                              "rules-in-window NOT CHECKED" "$OUT"
has   "🔴 and says what that does not mean"              "this is not 'the network is clean'" "$OUT"
has   "  naming what ndt could not do on P4"             "on P4, some rules could not be dated from the proxy's rule clock." "$OUT"
has   "🔴 and says the locks WERE checked"               "the locks WERE checked" "$OUT"
check "🔴 a P4 rule that could not be dated is a problem: rc 1" "1" "$(rc_of "$OUT")"
has   "🔴 and it is listed as a problem, with its count" \
      "- rules-in-window: 2 rule(s) could not be dated -- 'ndt apps orphans' lists each with its reason" "$OUT"
hasnt "  and it is not called rules inside a window"     "rule(s) installed inside an app's window" "$OUT"
hasnt "  and does not also say ok"                       "check: ok" "$OUT"

# [Co-developed with claude code -- Adam]
# Without a baseline the whole report is rc 3, and the problem is listed under what it could still
# check, as for a rule found (the help on --check says so).
rm -f "$FIX/.test_run/up.target"
OUT="$(FX_PLANE=p4 run_status --check)"
check "  no baseline: rc 3, as for any problem without one" "3" "$(rc_of "$OUT")"
has   "  no baseline: the problem is still listed"       "rules-in-window: 2 rule(s) could not be dated" "$OUT"
record p4

# ...and a held lock on P4 IS still residue: locks are kernel state, not flow stats.
OUT="$(FX_PLANE=p4 FX_LOCKS=held run_status --check)"
check "🔴 a held lock on P4 is still rc 1"               "1" "$(rc_of "$OUT")"

# [Co-developed with claude code -- Adam]
# 🔴 A P4 fabric whose rules the twin's own control plane wrote: the row is `none`, as on OVS.
p4_state healthy
OUT="$(FX_PLANE=p4 run_status --check)"
has   "🔴 healthy P4: the row is 'none ... (asked, not assumed)'" \
      "rules-in-window none -- 0 rule(s) in any app window, 0 lock(s) held (asked, not assumed)" "$OUT"
check "  healthy P4: rc 0"                               "0" "$(rc_of "$OUT")"
p4_clear
record ovs

OUT="$(FX_KERNEL_UP=0 run_status --check)"
has   "a kernel that is down says NOT CHECKED"           "NOT CHECKED -- :8000 is closed" "$OUT"
has   "🔴 and not 'clean'"                               "this is not 'the network is clean'" "$OUT"

OUT="$(FX_NO_TABLE=1 run_status --check)"
has   "an unreadable flow table says NOT CHECKED"        "rules-in-window NOT CHECKED" "$OUT"
hasnt "🔴 and never 'none'"                              "rules-in-window none" "$OUT"

section "5. 🔴 plain 'ndt status' does not pay for the scan"
mk_entries 300
OUT="$(run_status)"
hasnt "no rules-in-window row without --check"           "rules-in-window" "$OUT"
check "  and plain status still exits 0"                 "0" "$(rc_of "$OUT")"
# 🔴 The seam that proves it is the SCAN that is skipped and not merely the printing. The
# marker is a FILE, not a message: status_residue_row runs residue_report with its output
# redirected to /dev/null, so anything the stub writes to stdout or stderr is swallowed and a
# case built on that would pass whether or not the fetch happened.
fetch_marker() {   # <status args...> -> "yes"/"no", did anything read the flow table?
    rm -f "$FIX/fetched.marker"
    bash -c "source '$NDT' >/dev/null 2>&1
$STUBS
http_get_flow_entries() { : > \"\$REPO/fetched.marker\"; cat \"\$REPO/entries.json\"; }
cmd_status ${1:-}" >/dev/null 2>&1
    [[ -e "$FIX/fetched.marker" ]] && echo yes || echo no
}
check "🔴 and the flow table is not fetched at all"      "no"  "$(fetch_marker)"
check "  while --check does fetch it (the marker works)" "yes" "$(fetch_marker --check)"

section "6. 🔴 a rule listed under two app windows is one rule in the row"
# [Co-developed with claude code -- Adam]
# A rule that could not be dated is listed under every window it may fall in. Two apps that had run
# used to make the row count each such rule twice; it counts distinct rules, and the rc does not
# move. On P4 a rule is the rule clock's (switch, table, priority, match); here two routes rewritten
# in place, under one window and then two.
record p4
p4_state rewrite 1
OUT="$(FX_PLANE=p4 run_status --check)"
has   "one window over 2 rewritten routes: 2 rule(s)"    "NOT CHECKED: 2 rule(s) could not be dated" "$OUT"
ONE_RC="$(rc_of "$OUT")"
p4_state rewrite 2
OUT="$(FX_PLANE=p4 run_status --check)"
has   "🔴 two windows over the same 2 rows: still 2"     "NOT CHECKED: 2 rule(s) could not be dated" "$OUT"
hasnt "  and not 4"                                      "NOT CHECKED: 4 rule(s)" "$OUT"
check "  and the rc is the one-window rc"                "$ONE_RC" "$(rc_of "$OUT")"
check "  which is 1: a rule that could not be dated is a problem" "1" "$(rc_of "$OUT")"
p4_clear; mk_entries 9000; started_ago te 600
# [Co-developed with claude code -- Adam]
# The same count off P4, by the listed line: two windows over the same two rows with no duration.
python3 - "$FIX/entries.json" <<'PY2'
import json, sys
def row(pri):
    return {"actions": ["OUTPUT:2"], "byte_count": 0, "cookie": 0, "duration_nsec": 91000000,
            "flags": 0, "hard_timeout": 0, "idle_timeout": 0, "length": 96,
            "match": {"in_port": 1}, "packet_count": 0, "priority": pri, "table_id": 0}
json.dump([{"dpid": 1, "flows": {"1": [row(10)]}}, {"dpid": 2, "flows": {"2": [row(96)]}}],
          open(sys.argv[1], "w"))
PY2
record ovs
OUT="$(run_status --check)"
has   "OVS, one window over 2 rows with no duration: 2"  "NOT CHECKED: 2 rule(s) could not be dated" "$OUT"
started_ago nsr 600
OUT="$(run_status --check)"
has   "🔴 two windows over the same 2 rows: still 2 (OVS)" "NOT CHECKED: 2 rule(s) could not be dated" "$OUT"
hasnt "  and not 4 (OVS)"                                "NOT CHECKED: 4 rule(s)" "$OUT"
rm -f "$FIX/.test_run/pids/app_nsr.pid" "$FIX/.test_run/logs/app_nsr.log"
mk_entries 9000

section "7. 🔴 a dated rule listed under two app windows is one rule in the row"
# [Co-developed with claude code -- Adam]
# A rule with an install time is listed under every window that covers it. Two apps whose windows
# overlap used to make the row count that one rule twice; it counts distinct rules, and the rc
# does not move.
# [Co-developed with claude code -- Adam]
# te is re-dated here: its window closes when it is dated, and the 300 s-old rule is inside it
# only while the section starts within 300 s of that.
record ovs
started_ago te 600
mk_entries 300
OUT="$(run_status --check)"
has   "one window over one dated rule: 1 rule(s)"         "1 rule(s) inside an app window" "$OUT"
ONE_RC="$(rc_of "$OUT")"
started_ago nsr 600
OUT="$(run_status --check)"
has   "🔴 two windows over the same dated rule: still 1"  "1 rule(s) inside an app window" "$OUT"
hasnt "  and not 2"                                       "2 rule(s) inside an app window" "$OUT"
has   "  and the problem entry says 1 too"                "rules-in-window: 1 rule(s) installed inside an app's window" "$OUT"
check "  and the rc is the one-window rc"                 "$ONE_RC" "$(rc_of "$OUT")"
rm -f "$FIX/.test_run/pids/app_nsr.pid" "$FIX/.test_run/logs/app_nsr.log"
mk_entries 9000

section "8. 🔴 a flow table that could not be read is NOT CHECKED with 1 question -- never 'none'"
# [Co-developed with claude code -- Adam]
# A table that would not parse used to be counted once per app window, so with no window the row
# printed `none ... (asked, not assumed)` over a table nobody had read, and with two windows it
# counted 2. A table that is not there at all was already 1. The rc of --check stays 0 for this
# row in every case: a question alone is said in words and is not the verdict; only a rule that
# could not be dated is a problem (group 4). [Co-developed with claude code -- Adam]
set_windows() {   # <0|1|2> -- none, te, or nsr and te
    rm -f "$FIX/.test_run/pids/app_te.pid" "$FIX/.test_run/pids/app_nsr.pid" \
          "$FIX/.test_run/logs/app_te.log" "$FIX/.test_run/logs/app_nsr.log"
    (( $1 >= 1 )) && started_ago te 600
    (( $1 >= 2 )) && started_ago nsr 600
    return 0
}
record ovs
ROW_ONE_Q="rules-in-window NOT CHECKED: 0 rule(s) could not be dated, 1 question(s) unanswerable"
for n in 0 1 2; do
    set_windows "$n"
    printf 'not json at all' > "$FIX/entries.json"
    OUT="$(run_status --check)"
    has   "🔴 a table that is not JSON, $n window(s): the row says NOT CHECKED, 1 question" "$ROW_ONE_Q" "$OUT"
    hasnt "🔴 a table that is not JSON, $n window(s): never 'asked, not assumed'" "asked, not assumed" "$OUT"
    check "  a table that is not JSON, $n window(s): --check rc 0" "0" "$(rc_of "$OUT")"
    OUT="$(FX_NO_TABLE=1 run_status --check)"
    has   "  no table at all, $n window(s): the row says NOT CHECKED, 1 question" "$ROW_ONE_Q" "$OUT"
    hasnt "  no table at all, $n window(s): never 'asked, not assumed'" "asked, not assumed" "$OUT"
    check "  no table at all, $n window(s): --check rc 0" "0" "$(rc_of "$OUT")"
done
set_windows 2
printf 'not json at all' > "$FIX/entries.json"
OUT="$(run_status --check)"
has   "🔴 two windows over an unreadable table: the row says 1 question, once per report" "$ROW_ONE_Q" "$OUT"
hasnt "  and the row does not say 2"                    "2 question(s) unanswerable" "$OUT"
# [Co-developed with claude code -- Adam]
# The row discards the report's own output, so a traceback could never be seen here; group 5R of
# tests/shell/test_apps_residue.sh asserts there is none, through `ndt apps orphans`.
for body in '[1]' '{"a": 1}' '"x"'; do
    printf '%s' "$body" > "$FIX/entries.json"
    OUT="$(run_status --check)"
    has   "🔴 wrong shape $body: the row says NOT CHECKED, 1 question" "$ROW_ONE_Q" "$OUT"
    hasnt "  wrong shape $body: never 'asked, not assumed'" "asked, not assumed" "$OUT"
    check "  wrong shape $body: --check rc 0"            "0" "$(rc_of "$OUT")"
done
# The controls: a table that was read gives the row it gave before.
mk_entries 9000
set_windows 0
OUT="$(run_status --check)"
has   "  control: a read table, no window: 'none ... (asked, not assumed)'" \
      "rules-in-window none -- 0 rule(s) in any app window, 0 lock(s) held (asked, not assumed)" "$OUT"
check "  control: rc 0"                                  "0" "$(rc_of "$OUT")"
mk_entries 300
for n in 1 2; do
    set_windows "$n"
    OUT="$(run_status --check)"
    has   "  control: a read table, $n window(s): 1 rule inside a window" "rules-in-window 1 rule(s) inside an app window, 0 lock(s) HELD" "$OUT"
    check "  control: a read table, $n window(s): rc 1" "1" "$(rc_of "$OUT")"
done
set_windows 1
mk_entries 9000

section "9. 🔴 the NOT CHECKED row gives the P4 explanation and the lock state only when true"
# [Co-developed with claude code -- Adam]
# The row used to print, under every NOT CHECKED, a statement about the P4 plane and that the
# locks WERE checked. An OVS fabric with an unreadable table or a lost window is not a P4
# fabric, and a lock probe that got no answer is not a lock that was checked. Whole lines are
# compared: a substring of a longer line would pass for the wrong text.
has_line() {   # <name> <first column> <text> <output> -- one whole line of the row
    local want; want="$(printf '  %-14s %s' "$2" "$3")"
    grep -qxF -- "$want" <<<"$4" && t_ok "$1" || t_bad "$1" "no whole line [$want]"
}
# [Co-developed with claude code -- Adam]
row_of() {   # <output> -- the rules-in-window row alone: its first line and its continuation lines
    awk '/^  rules-in-window /{p=1; print; next}
         p && /^                 /{print; next} {p=0}' <<<"$1"
}
show_row() {   # <output> -- the rules-in-window row as printed, for the log
    row_of "$1" | sed 's/^/    row| /'
}
# [Co-developed with claude code -- Adam] the P4 lines name the rule clock and where the reasons are
L_PLANE1="this is not 'the network is clean': on P4, some rules could not be dated from the proxy's rule clock."
L_PLANE2="which rules, and why each one:  ndt apps orphans"
L_OTHER="this is not 'the network is clean'. what was not checked, and why:  ndt apps orphans"
L_LOCKS_OK="the locks WERE checked: 0 held.  details:  ndt apps orphans"
L_LOCKS_NO="3 of 3 lock(s) could NOT be checked.  details:  ndt apps orphans"
L_LOCKS_ONE="1 of 3 lock(s) could NOT be checked.  details:  ndt apps orphans"
# [Co-developed with claude code -- Adam] the lines the red row prints below its two lines
L_R2="the flow table could NOT be read -- rules NOT checked (not 'none found')."
ROW_FIRST="rules-in-window"
Q1="NOT CHECKED: 0 rule(s) could not be dated, 1 question(s) unanswerable"

# 9.1 OVS, a table that is not JSON
record ovs; set_windows 1
printf 'not json at all' > "$FIX/entries.json"
OUT="$(run_status --check)"; show_row "$OUT"
has_line "9.1 OVS, unreadable table: first line unchanged"  "$ROW_FIRST" "$Q1" "$OUT"
has_line "🔴 9.1 OVS, unreadable table: the single line"      "" "$L_OTHER" "$OUT"
hasnt "🔴 9.1 OVS, unreadable table: the P4 lines are not printed" "some rules could not be dated from the proxy's rule clock" "$OUT"
hasnt "🔴 9.1 OVS, unreadable table: nothing about P4"        "on P4" "$(row_of "$OUT")"
has_line "9.1 OVS, unreadable table: every lock answered"   "" "$L_LOCKS_OK" "$OUT"
check "  9.1 OVS, unreadable table: rc 0, as before"        "0" "$(rc_of "$OUT")"

# 9.2 OVS, a readable table and an app whose window is LOST (a log, no pidfile)
set_windows 0
printf 'the app wrote this\n' > "$FIX/.test_run/logs/app_te.log"
mk_entries 9000
OUT="$(run_status --check)"; show_row "$OUT"
has_line "9.2 OVS, a LOST window: first line (1 question)"  "$ROW_FIRST" "$Q1" "$OUT"
has_line "🔴 9.2 OVS, a LOST window: the single line"         "" "$L_OTHER" "$OUT"
hasnt "🔴 9.2 OVS, a LOST window: the P4 lines are not printed"    "some rules could not be dated from the proxy's rule clock" "$OUT"
hasnt "🔴 9.2 OVS, a LOST window: nothing about P4"           "on P4" "$(row_of "$OUT")"
has_line "9.2 OVS, a LOST window: every lock answered"      "" "$L_LOCKS_OK" "$OUT"
check "  9.2 OVS, a LOST window: rc 0, as before"           "0" "$(rc_of "$OUT")"
# [Co-developed with claude code -- Adam]
# The decision of 2026-12-07 makes a rule that could not be dated a problem. A question nobody could
# answer, with no such rule, is not one: it stays NOT CHECKED in words, rc 0.
check "🔴 9.2 OVS, a LOST window: a question alone is not a problem" "" \
      "$(grep -F -- '- rules-in-window:' <<<"$OUT")"

# 9.3 P4 with an app window over a readable table: the P4 lines, and not the single line
record p4; p4_state rewrite
OUT="$(FX_PLANE=p4 run_status --check)"; show_row "$OUT"
has_line "9.3 P4: first line"                               "$ROW_FIRST" "NOT CHECKED: 2 rule(s) could not be dated, 0 question(s) unanswerable" "$OUT"
has_line "🔴 9.3 P4: the first P4 line"                          "" "$L_PLANE1" "$OUT"
has_line "🔴 9.3 P4: the second P4 line"                     "" "$L_PLANE2" "$OUT"
hasnt "🔴 9.3 P4: not the single line"                        "what was not checked, and why" "$OUT"
hasnt "  9.3 P4: not the old sentence"                        "ndt cannot tell when a rule was installed" "$OUT"
has_line "9.3 P4: every lock answered"                      "" "$L_LOCKS_OK" "$OUT"
check "🔴 9.3 P4: rc 1 (2 rules could not be dated)"       "1" "$(rc_of "$OUT")"

# 9.4 OVS, a readable table, and lock probes that get no answer
record ovs; set_windows 1; mk_entries 9000
OUT="$(FX_LOCKS=blind run_status --check)"; show_row "$OUT"
has_line "9.4 OVS, locks unanswered: first line says 3"     "$ROW_FIRST" "NOT CHECKED: 0 rule(s) could not be dated, 3 question(s) unanswerable" "$OUT"
has_line "🔴 9.4 OVS, locks unanswered: 3 of 3 NOT checked"   "" "$L_LOCKS_NO" "$OUT"
hasnt "🔴 9.4 OVS, locks unanswered: never 'WERE checked'"    "the locks WERE checked" "$OUT"
has_line "9.4 OVS, locks unanswered: the single line"       "" "$L_OTHER" "$OUT"
hasnt "  9.4 OVS, locks unanswered: nothing about P4"       "on P4" "$(row_of "$OUT")"
check "  9.4 OVS, locks unanswered: rc 0"                   "0" "$(rc_of "$OUT")"

# 9.5 P4 and lock probes that get no answer: both explanations together
record p4; p4_state rewrite
OUT="$(FX_PLANE=p4 FX_LOCKS=blind run_status --check)"; show_row "$OUT"
has_line "9.5 P4, locks unanswered: first line"             "$ROW_FIRST" "NOT CHECKED: 2 rule(s) could not be dated, 3 question(s) unanswerable" "$OUT"
has_line "🔴 9.5 P4, locks unanswered: the first P4 line"        "" "$L_PLANE1" "$OUT"
has_line "🔴 9.5 P4, locks unanswered: the second P4 line"   "" "$L_PLANE2" "$OUT"
has_line "🔴 9.5 P4, locks unanswered: 3 of 3 NOT checked"    "" "$L_LOCKS_NO" "$OUT"
hasnt "🔴 9.5 P4, locks unanswered: never 'WERE checked'"     "the locks WERE checked" "$OUT"
check "  9.5 P4, locks unanswered: rc 1 (2 rules could not be dated)" "1" "$(rc_of "$OUT")"
p4_clear; set_windows 1
record ovs

# 9.6 controls: a row that is not NOT CHECKED prints none of the explanation lines
mk_entries 300; set_windows 1
OUT="$(run_status --check)"; show_row "$OUT"
has   "  9.6 control: the rc-4 row is the red one"          "1 rule(s) inside an app window" "$OUT"
for what in "some rules could not be dated from the proxy's rule clock" "which rules, and why each one" "what was not checked, and why" \
            "the locks WERE checked" "could NOT be checked" "also NOT CHECKED" "rules NOT checked"; do
    hasnt "🔴 9.6 control: the rc-4 row does not print '$what'" "$what" "$(row_of "$OUT")"
done
mk_entries 9000; set_windows 0
OUT="$(run_status --check)"; show_row "$OUT"
has   "  9.6 control: the 'none' row is the clean one"      "rules-in-window none" "$OUT"
for what in "some rules could not be dated from the proxy's rule clock" "which rules, and why each one" "what was not checked, and why" \
            "the locks WERE checked" "could NOT be checked" "also NOT CHECKED" "rules NOT checked"; do
    hasnt "🔴 9.6 control: the 'none' row does not print '$what'" "$what" "$(row_of "$OUT")"
done
set_windows 1
mk_entries 9000

section "9.7 🔴 a kernel port that closes after the row's own check: the locks were not asked"
# [Co-developed with claude code -- Adam]
# The row sees :8000 open and the report, a moment later, sees it closed and returns before it reads
# the plane or probes a lock. No lock was asked, so the row must not say the locks WERE checked.
# `ndt status --check` asks :8000 three times before the report's own ask: two rows of the status
# report and the row's own check (counted by logging the caller of each ask of the stub). The stub
# is therefore open for 3 asks and closed from the 4th, which is the report's.
record ovs; set_windows 1; mk_entries 9000
rm -f "$FIX/port8000.asks" "$FIX/port8000.refused"
OUT="$(FX_OPEN_ASKS=3 run_status --check)"; show_row "$OUT"
ASKS_SEEN="$(cat "$FIX/port8000.asks" 2>/dev/null || echo 0)"
# [Co-developed with claude code -- Adam]
# The stub also counts the asks it answered "closed". With the constant set too high no ask is
# refused, and this premise fails instead of the checks on the row's content.
REFUSED_SEEN="$(cat "$FIX/port8000.refused" 2>/dev/null || echo 0)"
rm -f "$FIX/port8000.asks" "$FIX/port8000.refused"
check "🔴 9.7 premise: :8000 was asked exactly 4 times (fixture drift if not)" "4" "$ASKS_SEEN"
check "🔴 9.7 premise: exactly 1 ask was answered closed, the report's own (stub constant if not)" "1" "$REFUSED_SEEN"
hasnt "🔴 9.7 premise: the row's own closed-port line is NOT printed (else this cell is not driving the case)" \
      "NOT CHECKED -- :8000 is closed" "$OUT"
has_line "9.7 closed mid-report: first line (1 question)"     "$ROW_FIRST" "$Q1" "$OUT"
has_line "🔴 9.7 closed mid-report: the single line"            "" "$L_OTHER" "$OUT"
has_line "🔴 9.7 closed mid-report: 3 of 3 NOT checked"         "" "$L_LOCKS_NO" "$OUT"
hasnt "🔴 9.7 closed mid-report: never 'WERE checked'"          "the locks WERE checked" "$OUT"
check "  9.7 closed mid-report: rc 0"                         "0" "$(rc_of "$OUT")"
set_windows 1
mk_entries 9000

section "9.8 🔴 the P4 lines are printed only for a rule that could not be dated"
# [Co-developed with claude code -- Adam]
# On P4 an undatable rule is one the proxy's rule clock could not date (the cases KNOWN-ISSUES
# documents). A P4 report that found no rule it could not date was blind for another reason, and
# the row must not give the rule clock as the reason.
record p4; set_windows 1
printf 'not json at all' > "$FIX/entries.json"
OUT="$(FX_PLANE=p4 run_status --check)"; show_row "$OUT"
has_line "9.8 P4, unreadable table: first line (1 question)"  "$ROW_FIRST" "$Q1" "$OUT"
has_line "🔴 9.8 P4, unreadable table: the single line"        "" "$L_OTHER" "$OUT"
hasnt "🔴 9.8 P4, unreadable table: the P4 lines are not printed"   "some rules could not be dated from the proxy's rule clock" "$OUT"
hasnt "🔴 9.8 P4, unreadable table: nothing about P4"          "which rules, and why each one" "$(row_of "$OUT")"
check "  9.8 P4, unreadable table: rc 0"                      "0" "$(rc_of "$OUT")"

# 9.9 P4, no app window, lock probes that get no answer
set_windows 0; mk_entries 9000
OUT="$(FX_PLANE=p4 FX_LOCKS=blind run_status --check)"; show_row "$OUT"
has_line "9.9 P4, no window, locks unanswered: first line"     "$ROW_FIRST" "NOT CHECKED: 0 rule(s) could not be dated, 3 question(s) unanswerable" "$OUT"
has_line "🔴 9.9 P4, no window, locks unanswered: the single line" "" "$L_OTHER" "$OUT"
hasnt "🔴 9.9 P4, no window, locks unanswered: the P4 lines are not printed" "some rules could not be dated from the proxy's rule clock" "$OUT"
hasnt "🔴 9.9 P4, no window, locks unanswered: nothing about P4" "which rules, and why each one" "$(row_of "$OUT")"
has_line "🔴 9.9 P4, no window, locks unanswered: 3 of 3 NOT checked" "" "$L_LOCKS_NO" "$OUT"
check "  9.9 P4, no window, locks unanswered: rc 0"           "0" "$(rc_of "$OUT")"
record ovs

# 9.10 OVS, one rule with no duration_sec and nothing else wrong: a rule that could not be dated,
# no question unanswered, and the plane is not the reason
set_windows 1
python3 - "$FIX/entries.json" <<'PY2'
import json, sys
def row(dur, pri, acts):
    r = {"actions": acts, "byte_count": 0, "cookie": 0, "duration_nsec": 91000000, "flags": 0,
         "hard_timeout": 0, "idle_timeout": 0, "length": 96, "match": {"in_port": 1},
         "packet_count": 0, "priority": pri, "table_id": 0}
    if dur is not None: r["duration_sec"] = dur
    return r
json.dump([{"dpid": 1, "flows": {"1": [row(9000, 10, ["OUTPUT:1"])]}},
           {"dpid": 2, "flows": {"2": [row(None, 96, ["OUTPUT:2"])]}}], open(sys.argv[1], "w"))
PY2
OUT="$(run_status --check)"; show_row "$OUT"
has_line "9.10 OVS, a rule with no duration_sec: first line"   "$ROW_FIRST" "NOT CHECKED: 1 rule(s) could not be dated, 0 question(s) unanswerable" "$OUT"
has_line "🔴 9.10 OVS, a rule with no duration_sec: the single line" "" "$L_OTHER" "$OUT"
hasnt "🔴 9.10 OVS, a rule with no duration_sec: the P4 lines are not printed" "some rules could not be dated from the proxy's rule clock" "$OUT"
hasnt "🔴 9.10 OVS, a rule with no duration_sec: nothing about P4" "which rules, and why each one" "$(row_of "$OUT")"
has_line "9.10 OVS, a rule with no duration_sec: every lock answered" "" "$L_LOCKS_OK" "$OUT"
check "🔴 9.10 OVS, a rule with no duration_sec: rc 1, a problem as on P4" "1" "$(rc_of "$OUT")"
has   "🔴 9.10 OVS, a rule with no duration_sec: listed as a problem" \
      "- rules-in-window: 1 rule(s) could not be dated -- 'ndt apps orphans' lists each with its reason" "$OUT"
set_windows 1
mk_entries 9000

# [Co-developed with claude code -- Adam]
# 9.11 OVS, a readable table whose only rule is outside the app window, and ONE lock probe that
# gets no answer: the row counts one question and says 1 of 3, not 3 of 3.
record ovs; set_windows 1; mk_entries 9000
OUT="$(FX_LOCKS=partial FX_BLIND_LOCK=power_lock run_status --check)"; show_row "$OUT"
has_line "9.11 OVS, one lock unanswered: first line says 1"  "$ROW_FIRST" "NOT CHECKED: 0 rule(s) could not be dated, 1 question(s) unanswerable" "$OUT"
has_line "🔴 9.11 OVS, one lock unanswered: 1 of 3 NOT checked" "" "$L_LOCKS_ONE" "$OUT"
hasnt "🔴 9.11 OVS, one lock unanswered: never 'WERE checked'" "the locks WERE checked" "$OUT"
has_line "9.11 OVS, one lock unanswered: the single line"    "" "$L_OTHER" "$OUT"
check "  9.11 OVS, one lock unanswered: rc 0"                "0" "$(rc_of "$OUT")"

# 9.12 P4, an app window, a readable table, one lock held: the row is the red one and prints
# none of the NOT CHECKED lines
record p4; p4_state healthy
OUT="$(FX_PLANE=p4 FX_LOCKS=held run_status --check)"; show_row "$OUT"
has_line "9.12 P4, one lock held: the red row's first line"   "$ROW_FIRST" "0 rule(s) inside an app window, 1 lock(s) HELD" "$OUT"
has_line "  9.12 P4, one lock held: where the detail is"        "" "listed by:  ndt apps orphans      (nothing deletes them)" "$OUT"
for what in "NOT CHECKED" "some rules could not be dated from the proxy's rule clock" "which rules, and why each one" "what was not checked, and why" \
            "the locks WERE checked" "could NOT be checked" "also NOT CHECKED" "rules NOT checked"; do
    hasnt "🔴 9.12 P4, one lock held: the row does not print '$what'" "$what" "$(row_of "$OUT")"
done
check "🔴 9.12 P4, one lock held: rc 1, as for a held lock on any plane" "1" "$(rc_of "$OUT")"
check "  9.12 premise: the fixture rule clock was read" "yes" "$([[ -s "$FIX/rule_clock.reads" ]] && echo yes || echo no)"
p4_clear
record ovs
set_windows 1
mk_entries 9000

# [Co-developed with claude code -- Adam]
# 9.13 Something found beside a rule that could not be dated: the row is the red one, and the list
# of problems carries both lines, so the undated rule is not hidden behind the finding.
record ovs; set_windows 1
python3 - "$FIX/entries.json" <<'PY2'
import json, sys
def row(dur, pri, acts):
    r = {"actions": acts, "byte_count": 0, "cookie": 0, "duration_nsec": 91000000, "flags": 0,
         "hard_timeout": 0, "idle_timeout": 0, "length": 96, "match": {"in_port": 1},
         "packet_count": 0, "priority": pri, "table_id": 0}
    if dur is not None: r["duration_sec"] = dur
    return r
json.dump([{"dpid": 1, "flows": {"1": [row(300, 97, ["OUTPUT:1"])]}},
           {"dpid": 2, "flows": {"2": [row(None, 96, ["OUTPUT:2"])]}}], open(sys.argv[1], "w"))
PY2
OUT="$(run_status --check)"; show_row "$OUT"
has_line "9.13 OVS, a dated rule and an undated one: the red row" "$ROW_FIRST" "1 rule(s) inside an app window, 0 lock(s) HELD" "$OUT"
has   "  9.13 OVS: the dated rule is a problem"           "- rules-in-window: 1 rule(s) installed inside an app's window and 0 held lock(s)" "$OUT"
has   "🔴 9.13 OVS: and the undated rule is a problem too" \
      "- rules-in-window: 1 rule(s) could not be dated -- 'ndt apps orphans' lists each with its reason" "$OUT"
# [Co-developed with claude code -- Adam] and the red row says, below its two lines, the rule it could not date
has_line "🔴 9.13 OVS: the red row says what it could not date" "" \
         "also NOT CHECKED: 1 rule(s) could not be dated, 0 question(s) unanswerable" "$OUT"
hasnt "  9.13 OVS: nothing about the table" "$L_R2" "$(row_of "$OUT")"
hasnt "  9.13 OVS: nothing about the locks" "could NOT be checked" "$(row_of "$OUT")"
check "  9.13 OVS: rc 1"                                  "1" "$(rc_of "$OUT")"
record p4; p4_state rewrite
OUT="$(FX_PLANE=p4 FX_LOCKS=held run_status --check)"; show_row "$OUT"
has_line "9.13 P4, a held lock and 2 rewritten routes: the red row" "$ROW_FIRST" "0 rule(s) inside an app window, 1 lock(s) HELD" "$OUT"
has   "  9.13 P4: the held lock is a problem"             "- rules-in-window: 0 rule(s) installed inside an app's window and 1 held lock(s)" "$OUT"
has   "🔴 9.13 P4: and the 2 undated rules are a problem too" \
      "- rules-in-window: 2 rule(s) could not be dated -- 'ndt apps orphans' lists each with its reason" "$OUT"
has_line "🔴 9.13 P4: the red row says what it could not date" "" \
         "also NOT CHECKED: 2 rule(s) could not be dated, 0 question(s) unanswerable" "$OUT"
hasnt "  9.13 P4: nothing about the table" "$L_R2" "$(row_of "$OUT")"
hasnt "  9.13 P4: nothing about the locks" "could NOT be checked" "$(row_of "$OUT")"
check "  9.13 P4: rc 1"                                   "1" "$(rc_of "$OUT")"
p4_clear
record ovs
set_windows 1
mk_entries 9000

section "9.14 to 9.17 🔴 the red row says, below its two lines, what it could not read"
# [Co-developed with claude code -- Adam]
# The red row (a dated rule or a held lock) used to stop after `listed by:`, however much the
# report had not been able to read. It now adds up to three lines, each only when true: what could
# not be dated or answered, a flow table that was not read, and how many of the three locks got no
# answer. The first two lines are unchanged (whole-line checks above and in 9.6, 9.12, 9.13).
R1_NONE_THREE="also NOT CHECKED: 0 rule(s) could not be dated, 3 question(s) unanswerable"
R1_NONE_ONE="also NOT CHECKED: 0 rule(s) could not be dated, 1 question(s) unanswerable"
count_of() { grep -cF -- "$1" <<<"$2" || true; }   # <text> <output> -- lines containing the text

# 9.14 OVS, a rule found inside the window, and every lock probe unanswered
record ovs; set_windows 1; mk_entries 300
OUT="$(FX_LOCKS=blind run_status --check)"; show_row "$OUT"
has_line "9.14 OVS, a rule found, locks unanswered: the red row"  "$ROW_FIRST" "1 rule(s) inside an app window, 0 lock(s) HELD" "$OUT"
has_line "🔴 9.14 OVS, a rule found, locks unanswered: 3 questions" "" "$R1_NONE_THREE" "$OUT"
has_line "🔴 9.14 OVS, a rule found, locks unanswered: 3 of 3 NOT checked" "" "$L_LOCKS_NO" "$OUT"
hasnt "🔴 9.14 OVS, a rule found, locks unanswered: never 'WERE checked'" "the locks WERE checked" "$OUT"
hasnt "🔴 9.14 OVS, a rule found, locks unanswered: the table was read" "$L_R2" "$(row_of "$OUT")"
check "  9.14 OVS, a rule found, locks unanswered: rc 1"        "1" "$(rc_of "$OUT")"

# 9.15 a lock HELD beside one probe that got no answer, no rule anywhere (OVS, then P4)
set_windows 1; mk_entries 9000
OUT="$(FX_LOCKS=held_partial FX_BLIND_LOCK=power_lock run_status --check)"; show_row "$OUT"
has_line "9.15 OVS, one held, one unanswered: the red row"      "$ROW_FIRST" "0 rule(s) inside an app window, 1 lock(s) HELD" "$OUT"
has_line "🔴 9.15 OVS, one held, one unanswered: 1 question"      "" "$R1_NONE_ONE" "$OUT"
has_line "🔴 9.15 OVS, one held, one unanswered: 1 of 3 NOT checked" "" "$L_LOCKS_ONE" "$OUT"
hasnt "🔴 9.15 OVS, one held, one unanswered: the table was read" "$L_R2" "$(row_of "$OUT")"
check "  9.15 OVS, one held, one unanswered: rc 1"              "1" "$(rc_of "$OUT")"
record p4; p4_state healthy
OUT="$(FX_PLANE=p4 FX_LOCKS=held_partial FX_BLIND_LOCK=power_lock run_status --check)"; show_row "$OUT"
has_line "9.15 P4, one held, one unanswered: the red row"       "$ROW_FIRST" "0 rule(s) inside an app window, 1 lock(s) HELD" "$OUT"
has_line "🔴 9.15 P4, one held, one unanswered: 1 question"       "" "$R1_NONE_ONE" "$OUT"
has_line "🔴 9.15 P4, one held, one unanswered: 1 of 3 NOT checked" "" "$L_LOCKS_ONE" "$OUT"
check "  9.15 P4, one held, one unanswered: rc 1"               "1" "$(rc_of "$OUT")"
p4_clear; record ovs; set_windows 1; mk_entries 9000

# 9.16 a held lock beside a flow table that was not read: OVS not JSON, OVS no table, P4 not JSON
set_windows 1
printf 'not json at all' > "$FIX/entries.json"
OUT="$(FX_LOCKS=held run_status --check)"; show_row "$OUT"
has_line "9.16 OVS, not JSON, a lock held: the red row"        "$ROW_FIRST" "0 rule(s) inside an app window, 1 lock(s) HELD" "$OUT"
has_line "🔴 9.16 OVS, not JSON, a lock held: 1 question"         "" "$R1_NONE_ONE" "$OUT"
has_line "🔴 9.16 OVS, not JSON, a lock held: the table was not read" "" "$L_R2" "$OUT"
hasnt "  9.16 OVS, not JSON, a lock held: every lock answered" "could NOT be checked" "$(row_of "$OUT")"
check "  9.16 OVS, not JSON, a lock held: one problem line, once" "1" "$(count_of '- rules-in-window:' "$OUT")"
check "  9.16 OVS, not JSON, a lock held: rc 1"               "1" "$(rc_of "$OUT")"
mk_entries 9000
OUT="$(FX_NO_TABLE=1 FX_LOCKS=held run_status --check)"; show_row "$OUT"
has_line "9.16 OVS, no table, a lock held: the red row"        "$ROW_FIRST" "0 rule(s) inside an app window, 1 lock(s) HELD" "$OUT"
has_line "🔴 9.16 OVS, no table, a lock held: 1 question"         "" "$R1_NONE_ONE" "$OUT"
has_line "🔴 9.16 OVS, no table, a lock held: the table was not read" "" "$L_R2" "$OUT"
hasnt "  9.16 OVS, no table, a lock held: every lock answered" "could NOT be checked" "$(row_of "$OUT")"
check "  9.16 OVS, no table, a lock held: rc 1"               "1" "$(rc_of "$OUT")"
# the same, and one more lock probe that got no answer: both lines, and 2 questions
printf 'not json at all' > "$FIX/entries.json"
OUT="$(FX_LOCKS=held_partial FX_BLIND_LOCK=power_lock run_status --check)"; show_row "$OUT"
has_line "9.16 OVS, not JSON, a lock held and one unanswered: the red row" "$ROW_FIRST" "0 rule(s) inside an app window, 1 lock(s) HELD" "$OUT"
has_line "🔴 9.16 OVS, not JSON, a lock held and one unanswered: 2 questions" "" \
         "also NOT CHECKED: 0 rule(s) could not be dated, 2 question(s) unanswerable" "$OUT"
has_line "🔴 9.16 OVS, not JSON, a lock held and one unanswered: the table was not read" "" "$L_R2" "$OUT"
has_line "🔴 9.16 OVS, not JSON, a lock held and one unanswered: 1 of 3 NOT checked" "" "$L_LOCKS_ONE" "$OUT"
check "  9.16 OVS, not JSON, a lock held and one unanswered: rc 1" "1" "$(rc_of "$OUT")"
record p4; p4_state healthy
printf 'not json at all' > "$FIX/entries.json"
OUT="$(FX_PLANE=p4 FX_LOCKS=held run_status --check)"; show_row "$OUT"
has_line "9.16 P4, not JSON, a lock held: the red row"         "$ROW_FIRST" "0 rule(s) inside an app window, 1 lock(s) HELD" "$OUT"
has_line "🔴 9.16 P4, not JSON, a lock held: 1 question"          "" "$R1_NONE_ONE" "$OUT"
has_line "🔴 9.16 P4, not JSON, a lock held: the table was not read" "" "$L_R2" "$OUT"
hasnt "  9.16 P4, not JSON, a lock held: every lock answered"  "could NOT be checked" "$(row_of "$OUT")"
check "  9.16 P4, not JSON, a lock held: rc 1"                "1" "$(rc_of "$OUT")"
p4_clear; record ovs; set_windows 1; mk_entries 9000

# 9.17 a window that was lost beside a rule found in another: the table was read, the locks answered
set_windows 1; mk_entries 300
printf 'the app wrote this\n' > "$FIX/.test_run/logs/app_nsr.log"
OUT="$(run_status --check)"; show_row "$OUT"
has_line "9.17 OVS, a rule found, a window lost: the red row"   "$ROW_FIRST" "1 rule(s) inside an app window, 0 lock(s) HELD" "$OUT"
has_line "🔴 9.17 OVS, a rule found, a window lost: 1 question"   "" "$R1_NONE_ONE" "$OUT"
hasnt "🔴 9.17 OVS, a rule found, a window lost: the table was read" "$L_R2" "$(row_of "$OUT")"
hasnt "🔴 9.17 OVS, a rule found, a window lost: every lock answered" "could NOT be checked" "$(row_of "$OUT")"
check "  9.17 OVS, a rule found, a window lost: rc 1"          "1" "$(rc_of "$OUT")"
set_windows 1; mk_entries 9000

# [Co-developed with claude code -- Adam]
check "🔴 no case in this suite reached a port (curl guard log is empty)" "" \
      "$(cat "$FIX/curl_guard.log" 2>/dev/null)"

# --- done ---------------------------------------------------------------------------------
# 🔴 `echo`, not printf: tests/shell/test_l1_shell_scoring.sh group C reads the LAST
# `echo "..."` out of every suite's SOURCE and requires it to render a count the scorer in
# tools/ can read. A summary printed with printf is invisible to it.
echo
echo "Ran $((PASS+FAIL)) checks, $FAIL failed"
[[ "$FAIL" -eq 0 ]] || exit 1
exit 0
