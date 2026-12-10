#!/usr/bin/env bash
#
# After an app is gone, does anything say what it left ON THE NETWORK?
#
# [Co-developed with claude code -- Adam]
#
# FIXED-ISSUES G-12, measured 2026-09-05 (R6, 1/1, OVS). An app took `graph_lock`, installed a
# rule on s2 (pri 96, ["OUTPUT:2"]), and was killed by pid. Both survived it, and every
# cleanliness verb went green:
#
#     ndt apps orphans      ok  no untracked app processes        rc 0
#     ndt status --check                                          rc 0
#     POST /ndt/acquire_lock graph_lock -> 423 {"held_by_lease": 4, "retry_after_s": 30}
#     s2 still forwarding on pri 96
#
# Neither verb was broken: they answer a question about PROCESSES. Nothing answered the other
# one. So `apps stop` and `apps orphans` must LIST the rules and locks, and must not delete them.
#
# 🔴 FOUR DIRECTIONS, because "print the residue" has wrong answers that look like fixes:
#   * printing every rule buries the one that matters under the fabric's own baseline (5C);
#   * printing nothing when a reading fails reports a clean network nobody looked at -- the
#     same failure G-12 is about, in a new place (5B, 5E, 5F);
#   * deleting what it finds is a decision on the wire that a reporting verb must not take
#     (5D, and the python suite's test_nothing_in_the_residue_path_deletes_anything);
#   * wiring it to `stop` only would miss the measured case entirely, in which `stop` found
#     nothing to stop because the app was ALREADY dead (5G).
#
# Offline. REPO is redirected into a temp dir; the kernel is a stub, so no port is opened, no
# acquire is POSTed and no flow table is read. The lab was in use the night this was written.
#
# Env:  NDT_UNDER_TEST=<path>   (the mutation gate points this at a copy)
# Run:  bash tests/shell/test_apps_residue.sh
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

FIX="$(mktemp -d "${TMPDIR:-/tmp}/ndt-residue-XXXXXX")"
# [Co-developed with claude code -- Adam]
# The decoy app processes of 5P and 5R are listed as <pid>@<argv0> and ended on any exit. A pid
# is ended only while its argv0 is still the decoy's: one that is gone, or that now runs another
# program, is left alone.
DECOYS=""
decoy_is() { [[ "$(tr '\0' '\n' 2>/dev/null < "/proc/$1/cmdline" | head -1)" == "$2" ]]; }   # <pid> <argv0>
decoy_kill() { decoy_is "$1" "$2" && kill -KILL "$1" 2>/dev/null; return 0; }               # <pid> <argv0>
trap 'for _d in $DECOYS; do decoy_kill "${_d%%@*}" "${_d#*@}"; done; rm -rf "$FIX"' EXIT
mkdir -p "$FIX/.test_run/pids" "$FIX/.test_run/logs"

# The flow table, in the shape /ndt/get_switch_openflow_table_entries returns (API doc §5).
# G-12's own rule on s2, plus the baseline `ndt up` installs and which must not drown it.
#
# 🔴 duration_nsec is NON-zero here, and that is load-bearing since W16-3. On a real switch
# OpenFlow's duration is (sec, nsec) since install, so a rule installed under a second ago has
# sec 0 and nsec != 0; BOTH zero is the signature of the P4 proxy's synthesised rows, which
# carry no clock at all. mk_entries_p4_zero below writes that shape.
mk_entries() {   # <app-rule-age-seconds>
    python3 - "$FIX/entries.json" "$1" <<'PY'
import json, sys
p, age = sys.argv[1], int(sys.argv[2])
def row(dur, pri, dpid, acts):
    return {"actions": acts, "byte_count": 0, "cookie": 0, "duration_sec": dur,
            "duration_nsec": 91000000, "flags": 0, "hard_timeout": 0, "idle_timeout": 0,
            "length": 96, "match": {"in_port": 1}, "packet_count": 0,
            "priority": pri, "table_id": 0}
data = [
    {"dpid": 1, "flows": {"1": [row(9000, 10, 1, ["OUTPUT:1"]),
                                row(9000, 0, 1, ["CONTROLLER"]),
                                row(9000, 65535, 1, ["OUTPUT:2"])]}},
    {"dpid": 2, "flows": {"2": [row(age, 96, 2, ["OUTPUT:2"]),
                                row(9000, 10, 2, ["OUTPUT:1"])]}},
]
json.dump(data, open(p, "w"))
PY
}

# W16-3, measured 2026-09-07 (P4 4 hosts, trunk 862c4bf8): a route was installed
# on the P4 plane and the endpoint read twice, +12 s and +32 s later. That entry and every
# pre-existing one answered duration_sec 0, duration_nsec 0, while packet_count moved. This is
# that table.
mk_entries_p4_zero() {
    python3 - "$FIX/entries.json" <<'PY'
import json, sys
def row(pri, acts):
    return {"actions": acts, "byte_count": 4212, "cookie": 0, "duration_sec": 0,
            "duration_nsec": 0, "flags": 0, "hard_timeout": 0, "idle_timeout": 0,
            "length": 96, "match": {"in_port": 1}, "packet_count": 42,
            "priority": pri, "table_id": 0}
json.dump([{"dpid": 1, "flows": {"1": [row(10, ["OUTPUT:1"]), row(0, ["CONTROLLER"])]}},
           {"dpid": 2, "flows": {"2": [row(96, ["OUTPUT:2"])]}}], open(sys.argv[1], "w"))
PY
}
mk_entries 300

# app_started_at reads the pidfile's mtime when the process is gone -- which is G-12's case.
#
# [Co-developed with claude code -- Adam]
# 🔴 2026-09-12: that window now has a RIGHT EDGE, taken from the app's own log, so a fixture for "it
# was running until a moment ago" has to leave that log where app_evidence_log looks for it. Writing
# it is not decoration: every app of this project has one before it forks (app_spawn opens it; the
# helper gives sim a `script -qfa`), and a pidfile with no log anywhere is the state of an app whose
# end nothing can date -- a zero-length window, which is group 12C of
# tests/shell/test_ndt_helper_apps_window.sh and not this helper's.
#
# 🔴 AND THE WINDOWED APP IS te, NOT energy, for the same reason group 5L moved to te on
# 2026-09-07: energy is the one app whose log question has no channel -- `ndtwin-lab
# energy-start` is a bare tmux session with no `script -f`, so there has never been a file on
# any machine that could close its window. Windowing this suite's rules with it would be
# asserting the product's behaviour on a state that only exists in this file.
started_ago() { # <app> <seconds ago>
    : > "$FIX/.test_run/pids/app_$1.pid"
    touch -d "@$(( $(date +%s) - $2 ))" "$FIX/.test_run/pids/app_$1.pid"
    printf 'the app wrote this\n' > "$FIX/.test_run/logs/app_$1.log"
}
no_pidfile() { rm -f "$FIX/.test_run/pids/app_$1.pid"; }

# --- the seam ------------------------------------------------------------------------------
# The kernel is replaced at the two functions that talk to it, so nothing is fetched and no
# acquire is POSTed. residue_report, app_started_at, residue_rule_lines and the window
# comparison itself all run for real. FX_LOCK decides what the lock probe answers.
STUBS='
REPO="'"$FIX"'"
CLAIM="$REPO/.test_run/lab.claim"; HANDOFF="$REPO/.test_run/lab.handoff"
port_open() { [[ "${FX_KERNEL_UP:-1}" == 1 ]]; }
http_get_flow_entries() { [[ "${FX_NO_TABLE:-0}" == 1 ]] || cat "$REPO/entries.json"; }
# W16-3: which plane the table came from. Stubbed rather than read, because the real
# live_dataplane_kind() shells out to ps and to `sudo -n ovs-vsctl` -- this suite must not
# depend on what is running on the machine it is run from, and must not need a grant.
live_dataplane_kind() { echo "${FX_PLANE:-ovs}"; }
# 3-51: the tree `sudo ndtwin-lab` starts sim in, and therefore where sim'"'"'s log is looked for.
# Stubbed for the same reason live_dataplane_kind is: the real one resolves the MAIN CHECKOUT,
# whose .test_run/logs/app_sim.log is a real file left by a real run, and a suite whose exit
# code depends on that is a suite that reports the machine rather than the code. What the
# resolution rule itself does is tests/shell/test_ndt_helper_apps_window.sh group 1.
lab_kernel_dir() { echo "$REPO"; }
# H2 (2026-09-11): `cmd_apps orphans` now also prints a `stack:` line, and stack_state reads
# two ports and two process counts. Answered from the fixture for the same reason
# live_dataplane_kind is -- the real bmv2_count and mn_count shell out to ps, and a suite whose
# output depends on what is running on this machine is a suite that reports the machine.
bmv2_count() { echo "${FX_BMV2:-0}"; }
mn_count() { echo "${FX_MN:-0}"; }
port_open() { case "$1" in 8081) [[ "${FX_PROXY_UP:-0}" == 1 ]] ;; *) [[ "${FX_KERNEL_UP:-1}" == 1 ]] ;; esac; }
'
# [Co-developed with claude code -- Adam]
# On the P4 plane the report reads the proxy's rule clock (GET /p4/rule_clock on :8081) and this
# host's CLOCK_MONOTONIC and boot id. All three come from fixture files and FX_ variables: the
# rule clock from $REPO/rule_clock.json (no file = no answer), the clock from FX_MONO (or, with
# $REPO/mono.k present, a clock that advances 0.8 s per read), the boot id from FX_BOOT. Every
# read of the rule clock is counted in rule_clock.reads, so a case can show it was read. And
# `curl` is a guard: nothing in this suite may reach a port, so every call is logged to
# curl_guard.log and answers nothing, and the last check of the suite fails on any line there.
# [Co-developed with claude code -- Adam] So are the kernel's dispatcher status and the pause of
# `ndt apps stop` on P4: only section 5V answers them, with stubs of its own.
P4_STUBS='
mono_boot_read() {
    local k
    if [[ -f "$REPO/mono.k" ]]; then
        k="$(cat "$REPO/mono.k")"; echo $(( k + 1 )) > "$REPO/mono.k"
        awk -v k="$k" -v b="${FX_BOOT:-boot-a}" '"'"'BEGIN { printf "%.6f %s\n", 1000 + 0.8 * k, b }'"'"'
        echo "$k" >> "$REPO/mono.reads"
    else
        echo "${FX_MONO:-5000.400000} ${FX_BOOT:-boot-a}"
    fi
}
proxy_rule_clock() {
    echo x >> "$REPO/rule_clock.reads"
    [[ -f "$REPO/rule_clock.json" ]] || { printf "\n000"; return 0; }
    cat "$REPO/rule_clock.json"; printf "\n%s" "${FX_CLOCK_CODE:-200}"
}
proxy_switch_state() { cat "$REPO/switch_state.json" 2>/dev/null; }
curl() { echo "curl $*" >> "$REPO/curl_guard.log"; return 7; }
dispatch_status_read() { echo "dispatch_status_read" >> "$REPO/curl_guard.log"; printf "\n000"; }
stop_wait_pause() { echo "stop_wait_pause $*" >> "$REPO/curl_guard.log"; }
'
STUBS="$STUBS$P4_STUBS"
LOCKS_FREE='lock_probe() { echo free; }'
LOCK_HELD='lock_probe() { case "$1" in graph_lock) echo "held 4 30" ;; *) echo free ;; esac; }'
LOCK_BLIND='lock_probe() { echo "unknown :8000 gave no answer"; }'

run_residue() {   # <lock-stub> <apps...>
    local lockstub="$1"; shift
    bash -c "source '$NDT' >/dev/null 2>&1
$STUBS
$lockstub
residue_report $*
echo \"RC=\$?\"" 2>&1
}
rc_of() { sed -n 's/^RC=//p' <<<"$1" | tail -1; }

# ==========================================================================================
section "5A. G-12: the lock the dead app is still holding is named, with its lease"
started_ago te 600
OUT="$(run_residue "$LOCK_HELD" te)"
has   "🔴 the held lock is reported"                     "lock  graph_lock HELD" "$OUT"
has   "  with the lease the kernel answered 423 with"    "held_by_lease=4" "$OUT"
has   "  and the TTL that will free it"                  "frees itself in 30s" "$OUT"
has   "  the locks that are free are said to be free"    "lock  routing_lock free" "$OUT"
has   "🔴 and the lease is not presented as an owner"    "the lease id is not an owner" "$OUT"
check "reporting residue does not fail the command"      "0" "$(rc_of "$OUT")"

section "5B. 🔴 a lock that could not be probed is NOT CHECKED -- never 'free'"
OUT="$(run_residue "$LOCK_BLIND" te)"
has   "it says the lock was not checked"                 "lock  routing_lock NOT CHECKED" "$OUT"
hasnt "🔴 and does not report it as free"                "routing_lock free" "$OUT"

section "5C. G-12's rule is listed, and the baseline it would drown in is not"
OUT="$(run_residue "$LOCKS_FREE" te)"
has   "🔴 the rule installed during the app's window"    "rule  dpid=2" "$OUT"
has   "  named by priority"                              "pri=96" "$OUT"
has   "  and by what it does"                            '"OUTPUT:2"' "$OUT"
has   "  with its age"                                   "installed 5m00s ago" "$OUT"
has   "  counted, dated and undated apart"               "1 rule(s) listed: 1 dated inside the window," "$OUT"
has   "  and labelled SUSPECTED by time only"            "SUSPECTED by time only" "$OUT"
hasnt "🔴 the pri-65535 baseline rule is not listed"     "pri=65535" "$OUT"
hasnt "🔴 nor the pri-0 one"                             "pri=0 " "$OUT"
has   "  and the report says why it can only suspect"    "cookie is 0 everywhere" "$OUT"

mk_entries 9000
OUT="$(run_residue "$LOCKS_FREE" te)"
has   "🔴 a window with nothing new in it says so plainly" "no flow entry arrived during that window" "$OUT"
hasnt "  and claims no rule"                             "SUSPECTED rule(s)" "$OUT"
mk_entries 300

section "5D. 🔴 nothing is deleted, and the report says so and how to do it by hand"
OUT="$(run_residue "$LOCK_HELD" te)"
has   "it says the residue was not deleted"              "NOT deleted, and nothing here deletes them" "$OUT"
has   "  the lock heals on its own"                      "a lock heals" "$OUT"
has   "🔴 the rule does not -- no TTL, no owner"         "no TTL, no owner, no cleanup path" "$OUT"
has   "  and the command to remove one is handed over"   "delete_flow_entry" "$OUT"

section "5E. 🔴 an app with no window is said to have none -- not reported clean"
no_pidfile energy
OUT="$(run_residue "$LOCKS_FREE" energy)"
has   "it says there is no window"                       "no window, so no rule can be dated" "$OUT"
has   "🔴 and refuses to read that as 'left nothing'"    "NOT 'this app left nothing'" "$OUT"
hasnt "  no rule is attributed to it"                    "rule  dpid=2" "$OUT"
started_ago te 600

section "5F. 🔴 a kernel that is down means NOT CHECKED, never 'the lab is clean'"
OUT="$(FX_KERNEL_UP=0 run_residue "$LOCKS_FREE" te)"
has   "it says rules and locks cannot be checked"        "rules and locks CANNOT be checked" "$OUT"
has   "🔴 and says what that does not mean"              "this is not 'the lab is clean'" "$OUT"
OUT="$(FX_NO_TABLE=1 run_residue "$LOCKS_FREE" te)"
has   "an empty flow table is 'NOT checked', not 'none'" "rules NOT checked (not 'none found')" "$OUT"

section "5G. 🔴 the wiring -- and the branch the finding was actually measured in"
# In G-12 the app was killed by pid BEFORE `ndt apps stop` ran, so stop found nothing to stop
# and returned its truthful no-op. A residue report wired only to the "something was stopped"
# branch would have printed nothing in the one case it exists for.
started_ago te 600
STOP_OUT="$(bash -c "source '$NDT' >/dev/null 2>&1
$STUBS
$LOCK_HELD
app_stop() { info \"nothing to stop\"; return 2; }
cmd_apps stop te
echo \"RC=\$?\"" 2>&1)"
check "'apps stop' on an already-dead app is still a no-op" "2" "$(rc_of "$STOP_OUT")"
has   "🔴 and the residue is printed anyway"             "rules-in-window" "$STOP_OUT"
has   "  naming the lock it left"                        "graph_lock HELD" "$STOP_OUT"
has   "  and the rule it left"                           "pri=96" "$STOP_OUT"

orphans_with() {   # <lock-stub> [extra shell] -> cmd_apps orphans output + RC=
    bash -c "source '$NDT' >/dev/null 2>&1
$STUBS
$1
apps_orphans() { ok \"no untracked app processes\"; return ${FX_ORC:-0}; }
${2:-}
cmd_apps orphans
echo \"RC=\$?\"" 2>&1
}
ORPH_OUT="$(orphans_with "$LOCK_HELD")"
has   "'apps orphans' prints the residue too"            "rules-in-window" "$ORPH_OUT"
has   "  naming the rule"                                "pri=96" "$ORPH_OUT"
has   "🔴 orphans' own answer about PROCESSES is unchanged" "no untracked app processes" "$ORPH_OUT"

# ==========================================================================================
section "5I. the exit code: residue must be RED"
# 🔴 The alternative was to leave orphans' rc meaning "processes", so `arm_up.sh` and the other gates
# kept working. It was rejected (09-06), and the reason is G-12 itself: the finding IS "every
# existing check went green over it". A residue report whose exit code cannot fail is one more check
# that goes green.
check "🔴 a held lock and a rule in the window -> rc 4, not 0" "4" "$(rc_of "$ORPH_OUT")"
has   "  and it says what 4 means"                       "RULES-IN-WINDOW: the processes are gone and the network is not clean" "$ORPH_OUT"
has   "🔴 and that 4 is not 1 -- nothing is running to stop" "rc 4 is NOT rc 1" "$ORPH_OUT"

mk_entries 9000                       # no rule in the window; locks free
OUT2="$(orphans_with "$LOCKS_FREE")"
check "🔴 a clean network -> rc 0 (the codes are not always red)" "0" "$(rc_of "$OUT2")"
hasnt "  and nothing claims residue"                     "RULES-IN-WINDOW:" "$OUT2"

OUT2="$(orphans_with "$LOCK_HELD")"
check "🔴 a held lock ALONE is still residue -> rc 4"    "4" "$(rc_of "$OUT2")"

OUT2="$(orphans_with "$LOCK_BLIND")"
check "🔴 a lock that could not be probed -> rc 5, NOT 0" "5" "$(rc_of "$OUT2")"
has   "  and 5 says it is not 'clean'"                   "this is not 'the network is clean'" "$OUT2"

OUT2="$(FX_KERNEL_UP=0 orphans_with "$LOCKS_FREE")"
check "🔴 a kernel that is down -> rc 5, NOT 0"          "5" "$(rc_of "$OUT2")"

# 🔴 The process answer still wins. A live untracked process needs `ndt apps stop`; a leftover
# rule needs a delete by hand. A caller that cannot tell them apart cannot act on either.
OUT2="$(FX_ORC=1 orphans_with "$LOCK_HELD")"
check "🔴 untracked PROCESSES still win the code: rc 1"  "1" "$(rc_of "$OUT2")"
has   "  and the residue is still named beside it"       "the network is not clean either" "$OUT2"
mk_entries 300

section "5J. P4: rules are dated from the proxy's rule clock, never from duration_sec"
# [Co-developed with claude code -- Adam]
# Until the proxy reported when it wrote each rule, every P4 rule was age=UNKNOWN (measured
# 2026-09-07: duration 0/0 on every row). duration_sec on P4 now counts from a rule's FIRST write,
# and an app's route for a host rewrites the bring-up entry in place, so it would date the app's
# route as old as the fabric. The report reads GET /p4/rule_clock instead. The kernel's rows here
# are 9000 s old: any rule dated below was dated by the rule clock.
#
# The window is a stop's record with its clock record (mono 4400..4990, boot-a, tail pending);
# this host's clock reads 5000.4 and the proxy's 5000.2, in boot-a. No pidfile and no process,
# so nothing but the record dates te.
P4_NO_SCAN='app_ps_snapshot() { :; }'
P4_FREE="$LOCKS_FREE
$P4_NO_SCAN"
rec_window() {   # <app> <mono-start> <mono-end> [tail] [boot] [start_src] -- a stop's two records
    local now; now="$(date +%s)"
    rm -f "$FIX/.test_run/pids/app_$1.pid" "$FIX/.test_run/logs/app_$1.log"
    mkdir -p "$FIX/.test_run/apps"
    printf 'start=%s\nend=%s\nby=fixture\n' "$(( now - 600 ))" "$(( now - 10 ))" > "$FIX/.test_run/apps/$1.window"
    printf 'wall_start=%s\nwall_end=%s\nstart_src=%s\nmono_start=%s\nmono_seen=%s\nmono_end=%s\ntail=%s\nboot_id=%s\n' \
        "$(( now - 600 ))" "$(( now - 10 ))" "${6:-etimes}" "$2" "$3" "$3" "${4:-pending}" "${5:-boot-a}" \
        > "$FIX/.test_run/apps/$1.window.clock"
}
no_window() { rm -f "$FIX/.test_run/apps/$1.window" "$FIX/.test_run/apps/$1.window.clock" \
                    "$FIX/.test_run/pids/app_$1.pid" "$FIX/.test_run/logs/app_$1.log"; }
# mk_p4 <state> -- the kernel's table and the proxy's rule clock for one P4 state. Switch 1 and 2
# run NDTwin's pipeline; every bring-up route is the control plane's.
mk_p4() {
    rm -f "$FIX/rule_clock.json"
    python3 - "$FIX" "$1" <<'PY'
import json, sys
fix, state = sys.argv[1], sys.argv[2]
def entry(dst, first, writer, content=None, table="MyIngress.ipv4_lpm", pri=0, out=2):
    return {"table": table, "priority": pri,
            "match": {"hdr.ipv4.dstAddr": {"type": "lpm", "value": dst, "prefix_len": 32}},
            "shown": {"priority": pri, "match": {"dl_type": 2048, "nw_dst": dst},
                      "actions": ["OUTPUT:%d" % out]},
            "first_at": first, "content_at": content, "writer": writer}
def sw(*ents, **kw):
    s = {"pipeline_ndtwin": True, "read_ok": True, "read_error": None, "read_mono": 5000.1,
         "complete": True, "complete_why": None, "replay_restored": None,
         "unrendered_entries": 0, "undated_rows": 0, "entries": list(ents)}
    s.update(kw)
    return s
s1 = [entry("10.0.0.1", 1000.0, "control_plane", out=1), entry("10.0.0.2", 1000.0, "control_plane")]
s2 = [entry("10.0.0.1", 1000.0, "control_plane", out=3)]
extra_rows = []
code_ok = True
if state == "api_inside":       # an app's new key, written inside the window: dated
    s1.append(entry("10.0.0.9", 4700.0, "api", out=4))
elif state == "api_before":     # the same, written before the window: excluded
    s1.append(entry("10.0.0.9", 3000.0, "api", out=4))
elif state == "rewrite":        # an app's route for a host: the bring-up entry, rewritten
    s1[1] = entry("10.0.0.2", 1000.0, "api", content=4700.0, out=3)
elif state == "two_tables":     # two entries that print alike, in two tables, both inside
    s1.append(entry("10.0.0.9", 4700.0, "api", content=4800.0, out=4))
    s1.append(entry("10.0.0.9", 4700.0, "api", content=4800.0, out=4, table="MyIngress.ipv4_host"))
elif state == "after_a":        # inside window A (4400..4990), after window B (4000..4300)
    s1.append(entry("10.0.0.9", 4700.0, "api", out=4))
elif state == "gone_row":       # the kernel lists a row the proxy no longer reads
    extra_rows.append((1, 0, "10.0.0.7", 2))
elif state == "incomplete":     # rule 4 on switch 2: a delete left in doubt
    s2[0] = entry("10.0.0.1", 3000.0, "api", out=3)
switches = {"1": sw(*s1), "2": sw(*s2)}
if state == "incomplete":
    switches["2"]["complete"] = False
    switches["2"]["complete_why"] = "a delete left the entry in doubt"
def row(d, pri, dst, out):
    return {"actions": ["OUTPUT:%d" % out], "byte_count": 0, "cookie": 0, "duration_sec": 9000,
            "duration_nsec": 91000000, "flags": 0, "hard_timeout": 0, "idle_timeout": 0,
            "length": 96, "match": {"dl_type": 2048, "nw_dst": dst}, "packet_count": 0,
            "priority": pri, "table_id": 0}
kernel = []
for d, s in sorted(switches.items()):
    rows = [row(int(d), e["shown"]["priority"], e["shown"]["match"]["nw_dst"],
                int(e["shown"]["actions"][0].split(":")[1])) for e in s["entries"]]
    rows += [row(*r) for r in extra_rows if str(r[0]) == d]
    kernel.append({"dpid": int(d), "flows": {d: rows}})
json.dump(kernel, open(fix + "/entries.json", "w"))
if state != "no_clock":
    json.dump({"v": 1, "host_boot_id": "boot-a", "proxy_boot_id": "proxy-1", "boot_mono": 900.0,
               "mono_now": 5000.2, "api_writes_in_flight": 0, "switches": switches},
              open(fix + "/rule_clock.json", "w"))
PY
}
clock_reads() { if [[ -f "$FIX/rule_clock.reads" ]]; then wc -l < "$FIX/rule_clock.reads" | tr -d ' '; else echo 0; fi; }

no_pidfile te; no_window nsr; rec_window te 4400 4990
mk_p4 healthy; rm -f "$FIX/rule_clock.reads"
OUT="$(FX_PLANE=p4 run_residue "$P4_FREE" te)"
check "  premise: the fixture rule clock was read, once" "1" "$(clock_reads)"
has   "  premise: te's window is its stop's record"       "te     window" "$OUT"
hasnt "🔴 healthy P4: no CANNOT WINDOW"                   "CANNOT WINDOW" "$OUT"
has   "🔴 healthy P4: the twin's own routes are not listed" "no flow entry arrived during that window" "$OUT"
hasnt "  healthy P4: no rule line"                        "rule  dpid=" "$OUT"
OUT2="$(FX_PLANE=p4 orphans_with "$P4_FREE")"
check "🔴 healthy P4: 'apps orphans' rc 0"                "0" "$(rc_of "$OUT2")"
check "  healthy P4: the tally is all zero" \
      "0 dated rule(s) in a window, 0 lock(s) held, 0 rule(s) that could not be dated, 0 question(s) not answerable" \
      "$(sed -n 's/.*tally: \(.*\)/\1/p' <<<"$OUT2" | tail -1)"

mk_p4 api_inside
OUT="$(FX_PLANE=p4 run_residue "$P4_FREE" te)"
has   "🔴 an app's new rule inside its window is DATED by the rule clock" \
      'rule  dpid=1 table=MyIngress.ipv4_lpm pri=0 match={"dl_type": 2048, "nw_dst": "10.0.0.9"} actions=["OUTPUT:4"]  installed 5m00s ago' "$OUT"
hasnt "  and not by the kernel's 9000 s duration"         "installed 2h30m ago" "$OUT"
has   "  counted as dated"                                "1 rule(s) listed: 1 dated inside the window," "$OUT"
check "🔴 an api rule inside the window: 'apps orphans' rc 4" "4" "$(rc_of "$(FX_PLANE=p4 orphans_with "$P4_FREE")")"
mk_p4 api_before
check "  the same rule written before the window: rc 0"   "0" "$(rc_of "$(FX_PLANE=p4 orphans_with "$P4_FREE")")"

mk_p4 rewrite
OUT="$(FX_PLANE=p4 run_residue "$P4_FREE" te)"
has   "🔴 a route rewritten in place inside the window is listed" \
      'rule  dpid=1 table=MyIngress.ipv4_lpm pri=0 match={"dl_type": 2048, "nw_dst": "10.0.0.2"}' "$OUT"
has   "🔴 but with age UNKNOWN, not an age"               "age=UNKNOWN (P4: rewritten in place inside this window" "$OUT"
hasnt "  and it is not dated at its first write"          "installed" "$(grep 'rule  dpid' <<<"$OUT")"
OUT2="$(FX_PLANE=p4 orphans_with "$P4_FREE")"
check "🔴 undatable is rc 5 (NOT CHECKED), never rc 4 (residue)" "5" "$(rc_of "$OUT2")"
has   "  and it says so in words"                        "NOT CHECKED: the rules-in-window question could not be answered" "$OUT2"

# Rules 2 and 3: no usable rule clock -- every kernel row UNKNOWN, one question, said once.
mk_p4 no_clock
OUT="$(FX_PLANE=p4 run_residue "$P4_FREE" te)"
has   "🔴 no rule clock: it says the table cannot be windowed" "CANNOT WINDOW -- the proxy's rule clock (GET /p4/rule_clock on :8081) gave no answer." "$OUT"
has   "  and what the list below it is"                  "this is the kernel's whole flow table, not a rules-in-window list" "$OUT"
has   "  and the question, once"                         "P4: the proxy's rule clock (GET /p4/rule_clock on :8081) gave no answer -- so no P4 rule can be dated. NOT CHECKED" "$OUT"
has   "🔴 the baseline rows are listed too, since none can be excluded" "age=UNKNOWN (P4: not dated: see CANNOT WINDOW above)" "$OUT"
has   "  every kernel row, counted"                      "3 rule(s) listed: 0 dated inside the window," "$OUT"
check "  no rule clock: the tally" \
      "0 dated rule(s) in a window, 0 lock(s) held, 3 rule(s) that could not be dated, 1 question(s) not answerable" \
      "$(sed -n 's/.*tally: \(.*\)/\1/p' <<<"$OUT" | tail -1)"
mk_p4 healthy
OUT="$(FX_CLOCK_CODE=500 FX_PLANE=p4 run_residue "$P4_FREE" te)"
has   "🔴 an HTTP 500 is no rule clock either"            "CANNOT WINDOW -- the proxy's rule clock answered HTTP 500." "$OUT"
OUT="$(FX_BOOT=boot-b FX_PLANE=p4 run_residue "$P4_FREE" te)"
has   "🔴 another boot: CANNOT WINDOW"                    "its boot id differs" "$OUT"
check "  another boot: 'apps orphans' rc 5"              "5" "$(rc_of "$(FX_BOOT=boot-b FX_PLANE=p4 orphans_with "$P4_FREE")")"
OUT="$(FX_MONO=5010.0 FX_PLANE=p4 run_residue "$P4_FREE" te)"
has   "🔴 a clock that does not agree: CANNOT WINDOW"     "the proxy's clock does not agree with ndt's" "$OUT"

# Rule 4: one switch the proxy cannot answer for. Its rows are UNKNOWN; switch 1 is answered.
mk_p4 incomplete
OUT="$(FX_PLANE=p4 run_residue "$P4_FREE" te)"
has   "🔴 an incomplete record is one question"           "P4: switch 2 has an incomplete record at the proxy (a delete left the entry in doubt) -- so its rules cannot be dated. NOT CHECKED" "$OUT"
has   "  its entry is UNKNOWN"                           "rule  dpid=2 table=MyIngress.ipv4_lpm" "$OUT"
hasnt "  and switch 1 is still answered"                 "rule  dpid=1" "$OUT"
check "  rule 4: the tally" \
      "0 dated rule(s) in a window, 0 lock(s) held, 1 rule(s) that could not be dated, 1 question(s) not answerable" \
      "$(sed -n 's/.*tally: \(.*\)/\1/p' <<<"$OUT" | tail -1)"

# Rule 9: a kernel row the proxy did not read is printed and not counted.
mk_p4 gone_row
OUT="$(FX_PLANE=p4 run_residue "$P4_FREE" te)"
has   "🔴 rule 9: the kernel's row is printed"            "not on the switch at the proxy's read (not counted)" "$OUT"
check "  rule 9: and not counted" \
      "0 dated rule(s) in a window, 0 lock(s) held, 0 rule(s) that could not be dated, 0 question(s) not answerable" \
      "$(sed -n 's/.*tally: \(.*\)/\1/p' <<<"$OUT" | tail -1)"

# [Co-developed with claude code -- Adam]
# The report's own P4 questions come from one python call; when it prints nothing (no python ran,
# or it could not finish), the report says it could not evaluate the rule clock and counts that.
mk_p4 healthy
EMPTY_PREMISE='eval "residue_seam_rrl() $(declare -f residue_rule_lines | tail -n +2)"
residue_rule_lines() { if [[ "${5:-}" == PREMISE ]]; then cat >/dev/null; return 0; fi; residue_seam_rrl "$@"; }'
OUT="$(FX_PLANE=p4 run_residue "$P4_FREE
$EMPTY_PREMISE" te)"
has   "🔴 a premise that printed nothing: it says so"     "P4: ndt could not evaluate the proxy's rule clock -- no P4 rule is dated. NOT CHECKED" "$OUT"
check "🔴 a premise that printed nothing: one question" \
      "0 dated rule(s) in a window, 0 lock(s) held, 0 rule(s) that could not be dated, 1 question(s) not answerable" \
      "$(sed -n 's/.*tally: \(.*\)/\1/p' <<<"$OUT" | tail -1)"
check "  a premise that printed nothing: 'apps orphans' rc 5" "5" \
      "$(rc_of "$(FX_PLANE=p4 orphans_with "$P4_FREE" "$EMPTY_PREMISE")")"

# With no app window nothing is asked, as on every other plane -- not even about a
# rule clock that did not answer.
no_window te; mk_p4 no_clock
OUT="$(FX_PLANE=p4 orphans_with "$P4_FREE")"
check "🔴 no window and no rule clock: rc 0, nothing asked" "0" "$(rc_of "$OUT")"
hasnt "  and no P4 question is printed"                   "P4: the proxy's rule clock" "$OUT"

# Rule 5: windows ndt did not record on its own clock are NOT CHECKED, one question each, and
# nothing is attributed to them -- here over a rule that is inside every one of them.
mk_p4 api_inside
nc_case() {   # <name> <expected reason>
    local o; o="$(FX_PLANE=p4 run_residue "$P4_FREE" te)"
    has   "🔴 $1: NOT CHECKED on P4"                     "NOT CHECKED on P4: $2" "$o"
    hasnt "  $1: nothing is attributed to it"             "rule  dpid=" "$o"
    check "  $1: one question" \
          "0 dated rule(s) in a window, 0 lock(s) held, 0 rule(s) that could not be dated, 1 question(s) not answerable" \
          "$(sed -n 's/.*tally: \(.*\)/\1/p' <<<"$o" | tail -1)"
}
rec_window te 4400 4990; rm -f "$FIX/.test_run/apps/te.window.clock"
nc_case "a record with no clock record (an older ndt)" "it has no clock record"
rec_window te 4400 4990 pending boot-a other
nc_case "a start read from a file time" "its start was read from a file time"
rec_window te 4400 4990 pending -
nc_case "a record whose boot could not be read" "the boot it was recorded in could not be read"
rec_window te 4400 4990; sed -i 's/^wall_end=.*/wall_end=1/' "$FIX/.test_run/apps/te.window.clock"
nc_case "a clock record of another stop" "its clock record belongs to another stop"
no_window te; started_ago te 600
nc_case "an app that ended by itself (a sealed edge)" "it ended by itself or was stopped outside ndt, so its end is a file time"
check "  an app that ended by itself: 'apps orphans' says rc 5"                "5" "$(rc_of "$(FX_PLANE=p4 orphans_with "$P4_FREE")")"

# Rule 6: a record from another boot is never compared -- 4700 is inside 4400..4990 by number.
rec_window te 4400 4990 pending boot-z
OUT="$(FX_PLANE=p4 run_residue "$P4_FREE" te)"
hasnt "🔴 rule 6: an api write is not dated against another boot's window" "rule  dpid=" "$OUT"
check "  rule 6: rc 0"                                    "0" "$(rc_of "$(FX_PLANE=p4 orphans_with "$P4_FREE")")"

# Rule 1: OVS never reads the rule clock or the monotonic clock, and its report does not depend
# on what they would answer.
no_window te; started_ago te 600; mk_entries 300; rm -f "$FIX/rule_clock.reads"
OVS_A="$(FX_PLANE=ovs run_residue "$LOCKS_FREE" te)"
mk_p4 healthy; mk_entries 300
OVS_B="$(FX_PLANE=ovs FX_CLOCK_CODE=500 FX_BOOT=- run_residue "$LOCKS_FREE
mono_boot_read() { echo \"MONO READ\" >&2; echo \"- -\"; }" te)"
check "🔴 rule 1: OVS does not read the rule clock"        "0" "$(clock_reads)"
hasnt "  rule 1: nor the monotonic clock"                  "MONO READ" "$OVS_B"
check "  rule 1: and the OVS report is the same whatever they would answer" \
      "$(tr -d '0-9' <<<"$OVS_A")" "$(tr -d '0-9' <<<"$OVS_B")"
rm -f "$FIX/rule_clock.json"; no_window te; no_window nsr
started_ago te 600; mk_entries 300

section "5K. W16-3: duration 0/0 is the synthetic signature, whatever the plane says it is"
# The same table read through a path that did not name the plane. `0` here is not "now": a
# switch that really installed a rule this second reports duration_nsec != 0.
mk_entries_p4_zero
OUT="$(FX_PLANE=unknown run_residue "$LOCKS_FREE" te)"
has   "🔴 it refuses to window a table with no clock in it" "CANNOT WINDOW" "$OUT"
has   "  naming the field pair"                          "duration_sec=0 AND duration_nsec=0" "$OUT"
has   "🔴 every rule is age=UNKNOWN"                     "age=UNKNOWN (duration_sec=0 AND duration_nsec=0" "$OUT"
hasnt "🔴 and none is dated to right now"                "installed 0s ago" "$OUT"
mk_entries 300
# 🔴 The other direction: a REAL sub-second install (sec 0, nsec set) is still dated. Without
# this case a rule that answered "everything with duration 0 is unknown" would pass 5K.
python3 - "$FIX/entries.json" <<'PY'
import json, sys
json.dump([{"dpid": 5, "flows": {"5": [
    {"actions": ["OUTPUT:9"], "byte_count": 0, "cookie": 0, "duration_sec": 0,
     "duration_nsec": 4000000, "flags": 0, "hard_timeout": 0, "idle_timeout": 0,
     "length": 96, "match": {"in_port": 1}, "packet_count": 0,
     "priority": 96, "table_id": 0}]}}], open(sys.argv[1], "w"))
PY
# 🔴 A LIVE pid, not the dead one every other group here uses, and RESIDUE-1 is why. A rule
# installed THIS SECOND is only inside a window whose right edge is now, and since 2026-09-12 a
# pidfile whose process is gone is closed at its app's last log write -- which happened earlier
# in this run, so the dead-pid fixture excluded the rule by a second or two of wall clock. The
# app that just installed a rule is the app that is still running; the fixture now says so, and
# /proc is the witness. Killed immediately afterwards, by pid, never by name.
#
# [Co-developed with claude code -- Adam]
# 🔴 A YOUNG pid, on purpose. This fixture is well under a second old when the report dates it,
# which is the case that failed CI (run 36373153486 and others): residue_report used to read
# `now` once and app_started_at read the clock again, so a second boundary between the two put
# the window's left edge one second after `now` and dropped the rule installed at `now`
# (`-> now (-1s)`, the two "dated" checks red, "-> now" green). ndt now dates the app against
# the report's own `now`, so this is deterministic at any age -- and making the fixture wait until
# it is older would hide exactly that regression. 5N below puts a boundary between the two reads
# on purpose; this group keeps the ordinary young case.
#
# The argv IS waited for, on the condition itself, and asserted: the wait this replaced gave up
# after one second and carried on, so a fixture that never became the app failed four lines
# further down with nothing naming why.
LIVE_TE_ARGV="/nonexistent/NDT-TEST-FIXTURE/Traffic-engineering-App.py"
( exec -a "$LIVE_TE_ARGV" sleep 120 ) >/dev/null 2>&1 </dev/null &
LIVE_TE=$!
live_argv0=""
for _i in {1..300}; do                  # up to 30 s for the exec to land
    live_argv0="$(tr '\0' '\n' 2>/dev/null < "/proc/$LIVE_TE/cmdline" | head -1)"
    [[ "$live_argv0" == "$LIVE_TE_ARGV" ]] && break
    sleep 0.1
done
check "🔴 premise: /proc shows the live fixture's argv, so ndt can recognise the pid" \
      "$LIVE_TE_ARGV" "$live_argv0"
echo "$LIVE_TE" > "$FIX/.test_run/pids/app_te.pid"
OUT="$(FX_PLANE=ovs run_residue "$LOCKS_FREE" te)"
has   "🔴 sec=0 with nsec set is a real just-installed rule, and is DATED" "installed 0s ago" "$OUT"
hasnt "  no rule line says UNKNOWN"                      "age=UNKNOWN (" "$OUT"
has   "  and it is counted as dated"                     "1 rule(s) listed: 1 dated inside the window," "$OUT"
hasnt "  and the plane is not called blind"              "CANNOT WINDOW" "$OUT"
has   "🔴 and a live pid's window still runs to now"     "-> now" "$OUT"
kill -KILL "$LIVE_TE" 2>/dev/null
started_ago te 600
mk_entries 300

section "5N. one clock per report: an app's age and a rule's age are read against the same 'now'"
# [Co-developed with claude code -- Adam]
# 🔴 Before the fix residue_report read `now` once and app_started_at read the clock again for a
# live app, so a second boundary between the two reads dated the app one second late. An app
# younger than a second then had a window that started AFTER `now`, and the rule it had just
# installed was reported as "no flow entry arrived during that window"; an app two seconds old
# lost the rules of its first second the same way. 5K above is the case CI hit.
#
# Nothing in the dating is stubbed: residue_report, app_started_at and residue_rule_lines run for
# real, against real processes. What stands in for the kernel is chosen to make each race CERTAIN
# instead of likely:
#   * a fake switch answers duration_sec/nsec from the instant its rule was "installed". The real
#     kernel serves a table it polled up to ~10 s earlier; answering at the fetch is the tightest
#     case, and the one where a late window edge loses a rule soonest;
#   * `ps`, on its first `etimes` query in a case, waits for the wall clock to enter the next
#     second and then runs the real ps. That query is the app's dating, so a boundary falls
#     between the report's `now` and the dating on every run.
# The three live cases assert that their race really was set up -- one boundary, at the age the
# case needs, with the fork where the case put it -- and retry when it was not (at most 5 tries
# and 30 s of wall clock each): a stall can move the fork into another second, and a case that
# ran without its race would pass on the code it is here to catch. The try count is printed.
# The early-window and dead-app cases need no retry: their set-up does not depend on where in a
# second anything lands.
cat > "$FIX/fake_switch.py" <<'PY'
# The switch for 5N: one rule installed at the instant in argv[1]'s file, one baseline rule. When
# argv[2] exists it answers only after the wall clock has entered the next second, plus 50 ms --
# a fetch that straddles a boundary -- and writes "<second called> <second answered>" into it.
import json, os, sys, time
at = float(open(sys.argv[1]).read())
if os.path.exists(sys.argv[2]):
    s0 = int(time.time())
    while int(time.time()) == s0:
        time.sleep(0.005)
    time.sleep(0.05)
    open(sys.argv[2], "w").write("%d %d\n" % (s0, int(time.time())))
el = max(0.0, time.time() - at)
sec = int(el)
nsec = int((el - sec) * 1e9) or 1
def row(dur, ns, pri, acts):
    return {"actions": acts, "byte_count": 0, "cookie": 0, "duration_sec": dur,
            "duration_nsec": ns, "flags": 0, "hard_timeout": 0, "idle_timeout": 0,
            "length": 96, "match": {"in_port": 1}, "packet_count": 0,
            "priority": pri, "table_id": 0}
json.dump([{"dpid": 5, "flows": {"5": [row(sec, nsec, 96, ["OUTPUT:9"]),
                                       row(9000, 91000000, 10, ["OUTPUT:1"])]}}], sys.stdout)
PY
CLOCK_STUBS='
http_get_flow_entries() { python3 "$REPO/fake_switch.py" "$REPO/.test_run/rule_at" "$REPO/.test_run/fetch_straddles"; }
ps() {
    local s0 s1 _w
    case " $* " in
        *" etimes= "*)
            if [[ -e "$REPO/.test_run/ps_waits" ]]; then
                rm -f "$REPO/.test_run/ps_waits"
                s0=${EPOCHREALTIME%.*}; s1=$s0
                for _w in {1..400}; do s1=${EPOCHREALTIME%.*}; (( s1 > s0 )) && break; sleep 0.005; done
                echo "$s0 $s1" > "$REPO/.test_run/tick"
            fi ;;
    esac
    command ps "$@"
}
lock_probe() {
    if [[ -e "$REPO/.test_run/probes_slow" ]]; then
        sleep 1.2
        echo x >> "$REPO/.test_run/probes_slept"
    fi
    echo free
}'
wait_phase() {   # <lo-us> <hi-us> -- until the wall clock's fraction of a second is in [lo, hi)
    local _w t
    for _w in {1..3000}; do
        t=$EPOCHREALTIME
        (( 10#${t#*.} >= $1 && 10#${t#*.} < $2 )) && return 0
        sleep 0.001
    done
    return 1
}
wait_until() {   # <second> <fraction-us> -- until that instant (a few seconds ahead at most)
    local _w t
    for _w in {1..5000}; do
        t=$EPOCHREALTIME
        (( ${t%.*} > $1 || ( ${t%.*} == $1 && 10#${t#*.} >= $2 ) )) && return 0
        sleep 0.002
    done
    return 1
}
# clock_case <young|old|scan> -> CLOCK_OUT; rc 1 and CLOCK_WHY when the race was not set up.
#   young  a pidfile'd app under a second old, its rule installed once it was running
#   old    a pidfile'd app 2 s old, its rule installed 0.1 s after the fork
#   scan   young, with NO pidfile: found by the scan, in this suite's REPO so it is claimed
CLOCK_OUT=""; CLOCK_WHY=""
clock_case() {
    local kind="$1" pid t k us a0 _i s0 s1 et want_s0 want_et
    CLOCK_OUT=""; CLOCK_WHY=""
    rm -f "$FIX/.test_run/tick" "$FIX/.test_run/fetch_straddles" "$FIX/.test_run/pids/app_te.pid"
    wait_phase 400000 430000 || { CLOCK_WHY="the clock never showed .40-.43 of a second"; return 1; }
    if [[ "$kind" == scan ]]; then
        ( cd "$FIX" && exec -a "$LIVE_TE_ARGV" sleep 120 ) >/dev/null 2>&1 </dev/null &
    else
        ( exec -a "$LIVE_TE_ARGV" sleep 120 ) >/dev/null 2>&1 </dev/null &
    fi
    pid=$!; t=$EPOCHREALTIME; k=${t%.*}
    a0=""
    for _i in {1..300}; do
        a0="$(tr '\0' '\n' 2>/dev/null < "/proc/$pid/cmdline" | head -1)"
        [[ "$a0" == "$LIVE_TE_ARGV" ]] && break
        sleep 0.01
    done
    if [[ "$a0" != "$LIVE_TE_ARGV" ]]; then
        kill -KILL "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
        CLOCK_WHY="the fixture never took its argv"; return 1
    fi
    if (( 10#${t#*.} >= 430000 )); then
        kill -KILL "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
        CLOCK_WHY="the fork returned at .${t#*.}, after .43"; return 1
    fi
    if [[ "$kind" == old ]]; then
        us=$(( k * 1000000 + 10#${t#*.} + 100000 ))
        want_s0=$(( k + 2 )); want_et=2
    else
        t=$EPOCHREALTIME; us=$(( ${t%.*} * 1000000 + 10#${t#*.} ))
        want_s0=$k; want_et=0
    fi
    printf '%d.%06d\n' $(( us / 1000000 )) $(( us % 1000000 )) > "$FIX/.test_run/rule_at"
    [[ "$kind" == scan ]] || echo "$pid" > "$FIX/.test_run/pids/app_te.pid"
    [[ "$kind" == old ]] && wait_until "$(( k + 2 ))" 580000
    : > "$FIX/.test_run/ps_waits"
    CLOCK_OUT="$(FX_PLANE=ovs run_residue "$CLOCK_STUBS" te)"
    et="$(command ps -o etimes= -p "$pid" 2>/dev/null | tr -d ' ')"
    kill -KILL "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
    rm -f "$FIX/.test_run/pids/app_te.pid" "$FIX/.test_run/ps_waits"
    read -r s0 s1 2>/dev/null < "$FIX/.test_run/tick" || { CLOCK_WHY="the app was never dated"; return 1; }
    (( s1 == s0 + 1 )) || { CLOCK_WHY="the dating did not see exactly one second boundary ($s0 -> $s1)"; return 1; }
    (( s0 == want_s0 )) || { CLOCK_WHY="the report's now was in second $s0, not $want_s0 (a stall?)"; return 1; }
    [[ "$et" == "$want_et" ]] || { CLOCK_WHY="the app was ${et:-?}s old after the report, not $want_et"; return 1; }
    return 0
}
CLOCK_R=""
clock_try() {   # <kind> -> CLOCK_R "yes, try N of 5 (Ms)" or why not. Not in $(...): CLOCK_OUT must survive.
    local _try t0=${EPOCHREALTIME%.*}
    for _try in 1 2 3 4 5; do
        if clock_case "$1"; then CLOCK_R="yes, try $_try of 5 ($(( ${EPOCHREALTIME%.*} - t0 ))s)"; return; fi
        (( ${EPOCHREALTIME%.*} - t0 >= 30 )) && break
    done
    CLOCK_R="no after $_try tries and $(( ${EPOCHREALTIME%.*} - t0 ))s: $CLOCK_WHY"
}

clock_try young
check "🔴 premise (young): one second boundary between the report's now and the dating, app < 1s old" "yes" "${CLOCK_R%%,*}"
printf '             (young: %s)\n' "$CLOCK_R"
has   "🔴 young app: its rule is DATED, 0s old, across a boundary between now and the dating" "installed 0s ago" "$CLOCK_OUT"
has   "  young app: its window starts at the report's now, not a second after it" "-> now (0s)" "$CLOCK_OUT"

clock_try old
check "🔴 premise (old): one second boundary between the report's now and the dating, app 2s old" "yes" "${CLOCK_R%%,*}"
printf '             (old: %s)\n' "$CLOCK_R"
has   "🔴 2s-old app: the rule from its first second is DATED, 2s old, across the boundary" "installed 2s ago" "$CLOCK_OUT"
has   "  2s-old app: its window opens where it started, two seconds back" "-> now (2s)" "$CLOCK_OUT"

clock_try scan
check "🔴 premise (scan): one second boundary between the report's now and the dating, app < 1s old" "yes" "${CLOCK_R%%,*}"
printf '             (scan: %s)\n' "$CLOCK_R"
has   "🔴 an app found by the scan, no pidfile: its young rule is DATED, 0s old" "installed 0s ago" "$CLOCK_OUT"

# An app dated AFTER slow lock probes: three acquire POSTs, 1.2 s each here, stand between the
# report's `now` and the rest of the report. A rule installed 2 s before the app forked is the
# fabric's, not the app's. Dated right after `now`, the window opens where the app started and
# that rule is outside it; dated after the probes, `now - etimes` opens the window ~3.6 s early
# and swallows it. No retry: this holds wherever in a second the fork lands.
rm -f "$FIX/.test_run/tick" "$FIX/.test_run/fetch_straddles" "$FIX/.test_run/probes_slept" "$FIX/.test_run/ps_waits"
t=$EPOCHREALTIME; us=$(( ${t%.*} * 1000000 + 10#${t#*.} - 2000000 ))
printf '%d.%06d\n' $(( us / 1000000 )) $(( us % 1000000 )) > "$FIX/.test_run/rule_at"
( exec -a "$LIVE_TE_ARGV" sleep 120 ) >/dev/null 2>&1 </dev/null &
EARLY_TE=$!
for _i in {1..300}; do
    [[ "$(tr '\0' '\n' 2>/dev/null < "/proc/$EARLY_TE/cmdline" | head -1)" == "$LIVE_TE_ARGV" ]] && break
    sleep 0.01
done
echo "$EARLY_TE" > "$FIX/.test_run/pids/app_te.pid"
: > "$FIX/.test_run/probes_slow"
OUT="$(FX_PLANE=ovs run_residue "$CLOCK_STUBS" te)"
kill -KILL "$EARLY_TE" 2>/dev/null; wait "$EARLY_TE" 2>/dev/null
rm -f "$FIX/.test_run/probes_slow" "$FIX/.test_run/pids/app_te.pid"
check "🔴 premise (early): the three lock probes each took 1.2s" "3" "$(wc -l 2>/dev/null < "$FIX/.test_run/probes_slept" | tr -d ' ')"
hasnt "🔴 early window: a rule from 2s before the app started is NOT in its window" "rule  dpid=5 table=0 pri=96" "$OUT"
EARLY_AGE="$(grep -oE -- '-> now \((-?[0-9]+)s\)' <<<"$OUT" | head -1 | grep -oE -- '-?[0-9]+')"
check "  early window: the window's age is the app's, not the app's plus the probes'" "yes" \
      "$([[ "$EARLY_AGE" =~ ^[0-9]+$ ]] && (( EARLY_AGE < 3 )) && echo yes || echo "no, (${EARLY_AGE:-?}s)")"

# A DEAD app, dated by its pidfile's mtime, whose first rule went in during that same second --
# and a fetch that straddles a boundary. `now - duration_sec` is never earlier than the rule's
# own second only if `now` is read after the table; read before it, this rule is dated a second
# before the pidfile and falls out of a window that plainly contains it. Against the real kernel
# this needs a poll to land between the report's `now` and its fetch, so it is in principle only
# there (the table is cached); here the switch answers at the fetch, which makes it certain.
# No retry: the straddle is built in, not waited for.
t=$EPOCHREALTIME; k=$(( ${t%.*} - 5 ))
: > "$FIX/.test_run/pids/app_te.pid";  touch -d "@$k.005" "$FIX/.test_run/pids/app_te.pid"
printf 'the app wrote this\n' > "$FIX/.test_run/logs/app_te.log"; touch -d "@$(( k + 2 ))" "$FIX/.test_run/logs/app_te.log"
printf '%d.020000\n' "$k" > "$FIX/.test_run/rule_at"
: > "$FIX/.test_run/fetch_straddles"; rm -f "$FIX/.test_run/ps_waits" "$FIX/.test_run/tick"
OUT="$(FX_PLANE=ovs run_residue "$CLOCK_STUBS" te)"
s0=""; s1=""; read -r s0 s1 2>/dev/null < "$FIX/.test_run/fetch_straddles"
check "🔴 premise (dead): the flow-table fetch straddled a second boundary" "yes" \
      "$([[ "$s0" =~ ^[0-9]+$ && "$s1" =~ ^[0-9]+$ ]] && (( s1 == s0 + 1 )) && echo yes || echo "no: [$s0] [$s1]")"
has   "🔴 dead app: a rule from its pidfile's own second is DATED across a straddling fetch" "rule  dpid=5 table=0 pri=96" "$OUT"
rm -f "$FIX/.test_run/rule_at" "$FIX/.test_run/fetch_straddles" "$FIX/.test_run/tick" "$FIX/.test_run/ps_waits" "$FIX/.test_run/probes_slept"
started_ago te 600
mk_entries 300

section "5L. an app with no window: a LOST record counts against the code, an absent one does not"
# 🔴 Five apps have no pidfile on a machine where nobody started them. Counting that as "could
# not check" would make `ndt apps orphans` answer 5 on every clean machine, and a gate that can
# never pass is a gate nobody reads -- which is how G-12's own green checks stopped being read.
# The log is the discriminator: app_spawn creates it, so a non-empty one is evidence it ran.
#
# 🔴 te and not energy since the G-14 fix (2026-09-07). This group needs an app whose log question CAN
# be answered, and energy is exactly the app whose cannot be: the lab helper starts it with no
# `script -f` and it has no disk log on any machine. Driving it here asserted that an absent
# file means "never ran" for an app where the file never exists -- true by construction, and
# the same sentence live printed about a sim that had run four minutes earlier. energy's own
# behaviour is group 5M below and tests/shell/test_ndt_helper_apps_window.sh group 7.
no_pidfile te
no_pidfile energy
: > "$FIX/.test_run/logs/app_te.log"
OUT="$(run_residue "$LOCKS_FREE" te)"
has   "an empty log reads as 'never ran here'"           "no sign it ever ran here" "$OUT"
check "  and does not make the verb red"                 "0" "$(rc_of "$(orphans_with "$LOCKS_FREE")")"
echo "something was logged" > "$FIX/.test_run/logs/app_te.log"
OUT="$(run_residue "$LOCKS_FREE" te)"
has   "🔴 a non-empty log means it RAN and the window is lost" "the window is LOST" "$OUT"
check "🔴 and that is rc 5 -- not checked, not clean"    "5" "$(rc_of "$(orphans_with "$LOCKS_FREE")")"
rm -f "$FIX/.test_run/logs/app_te.log"

section "5M. 3-51: an app nobody can ask is not an app that was asked"
# 🔴 energy has no disk log anywhere -- `ndtwin-lab energy-start` is a bare tmux session. Until
# 09-07 the report said "no sign it ever ran here" about it, which is a claim about a channel
# that does not exist. The rule: "could not look" may be non-red, "did not look" may not look like
# "looked, nothing there".
no_pidfile energy
OUT="$(run_residue "$LOCKS_FREE" energy)"
has   "🔴 it says the question cannot be asked"          "CANNOT BE ASKED" "$OUT"
hasnt "🔴 and does not claim it never ran"               "no sign it ever ran here" "$OUT"
check "  and it is not red on its own"                   "0" "$(rc_of "$(orphans_with "$LOCKS_FREE")")"
started_ago te 600

section "5H. lock_probe itself: what the kernel answered, and what it did not"
# 🔴 Groups 5A-5G stub lock_probe out, so nothing above this line looks at how a 423 is read.
# The mutation gate found that gap: a lock_probe that answered "free" to every 423 survived
# every case in this file. This drives the real function with a stubbed curl.
lock_says() {   # <http-code> <body>
    bash -c "source '$NDT' >/dev/null 2>&1
curl() { printf '%s\n%s' '$2' '$1'; }
lock_probe graph_lock" 2>&1
}
check "🔴 a 423 is a HELD lock, with the lease it named"  "held 4 30" \
      "$(lock_says 423 '{"detail":"lock is held","error":"Lock acquisition failed","held_by_lease":4,"retry_after_s":30}')"
check "  a 200 is a free lock"                            "free" \
      "$(lock_says 200 '{"status":"locked","type":"graph_lock","lease":41}')"
check "🔴 any other code is NOT CHECKED, never free"      "unknown http 500" \
      "$(lock_says 500 '{"error":"Internal server error"}')"
check "🔴 a 423 whose body cannot be read still says HELD" "held ? ?" \
      "$(lock_says 423 'not json at all')"
check "🔴 no answer at all is not a free lock"            "unknown :8000 gave no answer" \
      "$(bash -c "source '$NDT' >/dev/null 2>&1
curl() { :; }
lock_probe graph_lock" 2>&1)"

# ==========================================================================================
section "H2. 'apps orphans' says what of the STACK is up -- the reading it never had"
# ==========================================================================================
# Measured live 2026-09-11: orphans_verdict.sh printed
# CLEAN three times over a machine whose stack was half up -- 10 bmv2 + 14 mininet with the
# kernel down (cycle-07), 15 mininet + a topo session (cycle-12), and a kernel serving a
# 14-node graph with 0 bmv2 and 0 mininet (cycle-13). Every verdict was correct about what it
# had been given: nothing in this report mentioned the kernel, the fabric or the proxy.
#
# Report only. ndt's 0/1/2/4/5 rc table is the spec (ndt help) and is NOT touched by this
# group -- the rc assertions below are the proof of that.

# cycle-13: a control plane with nothing under it.
OUT="$(FX_KERNEL_UP=1 FX_BMV2=0 FX_MN=0 FX_PROXY_UP=1 orphans_with "$LOCKS_FREE")"
has   "🔴 the stack line is printed"                     "stack: kernel=up dataplane=none" "$OUT"
has   "  with the counts beside the word"                "bmv2=0 mininet=0" "$OUT"
has   "  and the proxy"                                  "proxy=up" "$OUT"
has   "🔴 and the verdict word a reader can parse"       "verdict=HALF" "$OUT"
has   "  with the sentence that says what it means"      "HALF A STACK" "$OUT"
has   "  and the remedy"                                 "take it down:  ndt down" "$OUT"
has   "  and the physical-mode caveat, not guessed at"   "--mode physical" "$OUT"
has   "  🔴 it says what the verb does not answer, and stops there" "it does not answer about the stack. a kernel with no" "$OUT"
hasnt "  🔴 with no internal label"                      "(H2)" "$OUT"
hasnt "  🔴 and no internal date"                        "on 09-11" "$OUT"
# The two needles above are the exact words that were taken out; a label or a date put back in
# another form passes them. So the note itself -- from `HALF A STACK` to its last `!!` line --
# carries no label of that shape and no date of any form. Only the note: the window lines of the
# same output print today's date.
HALF_NOTE="$(awk '/HALF A STACK/ {f=1} f && !/^[[:space:]]*!!/ {exit} f' <<<"$OUT")"
check "  🔴 the HALF note is cut out whole, to its caveat" "yes" \
      "$(tail -1 <<<"$HALF_NOTE" | grep -qF "'ndt up' cannot build one.)" && echo yes || echo no)"
check "  🔴 the note carries no (H<n>)-shaped label"      "no" \
      "$(grep -qE '\(H[0-9]' <<<"$HALF_NOTE" && echo yes || echo no)"
check "  🔴 and no date of any form"                      "no" \
      "$(grep -qE '[0-9]{2}-[0-9]{2}' <<<"$HALF_NOTE" && echo yes || echo no)"

# cycle-07: a data plane with nothing recording it.
OUT="$(FX_KERNEL_UP=0 FX_BMV2=10 FX_MN=14 orphans_with "$LOCKS_FREE")"
has   "🔴 a fabric with no kernel is HALF too"           "verdict=HALF" "$OUT"
has   "  and the plane is named from the count"          "dataplane=p4" "$OUT"
has   "  with both counts"                               "bmv2=10 mininet=14" "$OUT"
# cycle-12: mininet processes, no bmv2 -- the OVS shape of the same state.
OUT="$(FX_KERNEL_UP=0 FX_BMV2=0 FX_MN=15 orphans_with "$LOCKS_FREE")"
has   "  and an OVS fabric reads as mininet"             "dataplane=mininet bmv2=0 mininet=15" "$OUT"
has   "  still HALF"                                     "verdict=HALF" "$OUT"

# 🔴 THE CONTROLS. "Anything up is a finding" would satisfy every cell above and make every
# mid-round 'apps orphans' a failure -- arm_up.sh asks this verb at the START of a round.
OUT="$(FX_KERNEL_UP=1 FX_BMV2=10 FX_MN=14 orphans_with "$LOCKS_FREE")"
has   "🔴 a healthy P4 fabric is whole-up, not HALF"     "verdict=whole-up" "$OUT"
hasnt "  and no HALF sentence is printed"                "HALF A STACK" "$OUT"
has   "  it says why that is not residue"                "not residue" "$OUT"
OUT="$(FX_KERNEL_UP=1 FX_BMV2=0 FX_MN=14 orphans_with "$LOCKS_FREE")"
has   "  a healthy OVS fabric too"                       "verdict=whole-up" "$OUT"
OUT="$(FX_KERNEL_UP=0 FX_BMV2=0 FX_MN=0 orphans_with "$LOCKS_FREE")"
has   "🔴 and a finished round is whole-down"            "verdict=whole-down" "$OUT"
hasnt "  with no HALF sentence"                          "HALF A STACK" "$OUT"
has   "  and it says what that means"                    "nothing of the stack is up" "$OUT"

# 🔴 The rc table is the spec (ndt help), so the stack word must not move it. Asserted as a
# PAIR over the same residue state: the only difference between the two runs is what the stack
# looks like, so an rc that changed would be the stack line leaking into the exit code. An
# absolute expectation here would have been a test of this suite's entries.json instead.
check "🔴 HALF and whole-up give the same rc (kernel up, locks free)" \
      "$(rc_of "$(FX_KERNEL_UP=1 FX_BMV2=10 FX_MN=14 orphans_with "$LOCKS_FREE")")" \
      "$(rc_of "$(FX_KERNEL_UP=1 FX_BMV2=0  FX_MN=0  orphans_with "$LOCKS_FREE")")"
check "🔴 and with a HELD lock, which is the rc 4 case" \
      "$(rc_of "$(FX_KERNEL_UP=1 FX_BMV2=10 FX_MN=14 orphans_with "$LOCK_HELD")")" \
      "$(rc_of "$(FX_KERNEL_UP=1 FX_BMV2=0  FX_MN=0  orphans_with "$LOCK_HELD")")"
check "🔴 a HALF stack with a held lock is still 4, not a new code" "4" \
      "$(rc_of "$(FX_KERNEL_UP=1 FX_BMV2=0 FX_MN=0 orphans_with "$LOCK_HELD")")"
# And the kernel-down pair, where the residue half answers 5 on its own account.
check "🔴 HALF and whole-down give the same rc (kernel down)" \
      "$(rc_of "$(FX_KERNEL_UP=0 FX_BMV2=10 FX_MN=14 orphans_with "$LOCKS_FREE")")" \
      "$(rc_of "$(FX_KERNEL_UP=0 FX_BMV2=0  FX_MN=0  orphans_with "$LOCKS_FREE")")"

# A count that cannot be read is 0 rather than a word inside an arithmetic test -- ps can fail.
OUT="$(FX_KERNEL_UP=1 orphans_with "$LOCKS_FREE" 'bmv2_count() { echo "cannot tell"; }')"
has   "an unreadable bmv2 count does not break the line" "bmv2=0" "$OUT"

# ==========================================================================================
section "G-55. an EMPTY flow table says so -- a window over one frames nothing"
# ==========================================================================================
# [Co-developed with claude code -- Adam]
# Measured live 2026-09-12 15:00:47 (CELLS-2 cell 1). `ndt up ovs 4` had converged --
# paths=installed, h1 -> 10.0.0.2 forwards, sFlow recording 10 samples -- and the kernel's
# /ndt/get_switch_openflow_table_entries still answered `[]`; the same cell polled it at +0 s,
# +5 s and +10 s and read 0, 0, 61. Every window over that table framed 0 rules and this report
# printed `no flow entry arrived during that window`, which is WORD FOR WORD what it prints
# about a window that really did exclude the rules that were on the wire. Only the cell's own
# premise assertion (`stale_premise_flow_table_not_empty`) kept four green checks from being a
# report about an instrument that had stopped looking.
#
# 🔴 THIS IS NOT THE SAME CASE AS 5F's `FX_NO_TABLE=1`, and the pair below is what keeps them
# apart. There the kernel gave NO answer (empty string) and the report says `rules NOT checked`
# and counts a blind question; here the kernel ANSWERED and its answer is that the plane is
# empty. Both print a sentence; only one of them is a failure to look.
#
# 🔴 AND THE EXIT CODE DOES NOT MOVE. An empty table is the normal state of every idle lab with
# a kernel up and no fabric, so counting it as BLIND would make `ndt status --check` answer NOT
# CHECKED on every clean machine -- a gate that can never pass is a gate nobody reads, which is
# how G-12's own green checks stopped being read. The rc pair at the end of this group is the
# assertion that it did not move; whether an empty table should read NOT CHECKED is undecided.
started_ago te 600
printf '[]' > "$FIX/entries.json"
EMPTY_OUT="$(run_residue "$LOCKS_FREE" te)"
has   "🔴 an empty table is named as empty"              "flow table read empty" "$EMPTY_OUT"
has   "  and what that does to a window"                 "a window over an empty table frames nothing" "$EMPTY_OUT"
has   "  it says the line below discriminates nothing"   "discriminates NOTHING" "$EMPTY_OUT"
has   "  and refuses to read it as 'they left nothing'"  "NOT 'these apps left nothing'" "$EMPTY_OUT"
has   "  it names the issue"                             "FIXED-ISSUES G-55" "$EMPTY_OUT"
has   "  and the reading that produced it"               "+10s 61" "$EMPTY_OUT"
# 🔴 THE THREE NEEDLES tools/test_workflow/live_cells/
# stale_app_pidfile_does_not_frame_the_fabric.sh greps for do NOT move, and its judge reads the
# line IMMEDIATELY AFTER the window line (`nxt`). A caveat wedged between the two would make the
# report's own shape depend on which branch this took, which is why the sentence goes at the top.
has   "  the window line is unchanged"                   "window closed" "$EMPTY_OUT"
has   "  and its answer is still the next line"          "no flow entry arrived during that window" "$EMPTY_OUT"
has   "🔴 and the answer is ADJACENT to the window line" "no flow entry arrived during that window" \
      "$(grep -A1 -m1 -E '^  te +window ' <<<"$EMPTY_OUT" | tail -1)"

# 🔴 THE DISCRIMINATOR. A table WITH rules in it, none of them inside this app's window: the
# same `no flow entry arrived during that window`, and NO empty-table sentence. Without this
# cell "always print the caveat" would pass every check above and the report would carry a
# sentence that is false of most of the runs it appears in.
mk_entries 9000
FULL_OUT="$(run_residue "$LOCKS_FREE" te)"
has   "the control still frames nothing"                 "no flow entry arrived during that window" "$FULL_OUT"
hasnt "🔴 but a table WITH rules is not called empty"    "flow table read empty" "$FULL_OUT"

# The other two ways the table can fail to be a list of rules. Neither is "empty".
OUT="$(FX_NO_TABLE=1 run_residue "$LOCKS_FREE" te)"
has   "no answer at all is still 'NOT checked'"          "rules NOT checked (not 'none found')" "$OUT"
hasnt "🔴 and is NOT reported as an empty table"         "flow table read empty" "$OUT"
OUT="$(FX_KERNEL_UP=0 run_residue "$LOCKS_FREE" te)"
hasnt "🔴 a kernel that is down is not an empty table"   "flow table read empty" "$OUT"
printf 'not json at all' > "$FIX/entries.json"
OUT="$(run_residue "$LOCKS_FREE" te)"
hasnt "🔴 nor is a table that will not parse"            "flow table read empty" "$OUT"
has   "  that one is still the JSON failure"             "was not valid JSON" "$OUT"

# `ndt status --check`'s one row about the network, driven directly. The row is where the 15:00
# reading was read off: `none -- 0 rule(s) in any app window` over a fabric whose table had not
# been programmed yet.
check_row() {   # <extra shell> -> status_residue_row's output
    bash -c "source '$NDT' >/dev/null 2>&1
$STUBS
$LOCKS_FREE
APP_NAMES='te'
$1
status_residue_row
printf 'PROBLEMS=%s\n' \"\${#STATUS_RESIDUE_PROBLEMS[@]}\"" 2>&1
}
printf '[]' > "$FIX/entries.json"
ROW_EMPTY="$(check_row '')"
has   "🔴 --check's row says the table was empty too"    "flow table read empty" "$ROW_EMPTY"
has   "  with what it does to the row above it"          "did not exclude anything" "$ROW_EMPTY"
has   "  and the row itself is unchanged"                "none -- 0 rule(s) in any app window" "$ROW_EMPTY"
# 🔴 `listed by:` is printed on the RED branch only, and a live cell reads its ABSENCE as this
# fix holding. A caveat that carried it would turn that cell green-for-nothing.
hasnt "🔴 and it carries no 'listed by:' line"           "listed by:" "$ROW_EMPTY"
check "  and raises no problem entry"                    "PROBLEMS=0" "$(grep -o 'PROBLEMS=[0-9]*' <<<"$ROW_EMPTY")"
mk_entries 9000
ROW_FULL="$(check_row '')"
hasnt "  the control row is not called empty"            "flow table read empty" "$ROW_FULL"

# 🔴 THE RC PAIR. The only difference between these two runs is what the table holds, so an rc
# that moved would be the new sentence leaking into the exit code -- and on an idle lab (kernel
# up, no fabric) the empty table is the NORMAL reading, so that leak would be red every night.
printf '[]' > "$FIX/entries.json"
EMPTY_RC="$(rc_of "$(orphans_with "$LOCKS_FREE")")"
mk_entries 9000
FULL_RC="$(rc_of "$(orphans_with "$LOCKS_FREE")")"
check "🔴 an empty table gives the same rc as a full one" "$FULL_RC" "$EMPTY_RC"
check "  and that rc is still 0"                         "0" "$EMPTY_RC"

# flow_table_rows on its own: the counter the sentence rests on. Driven directly, because a
# counter that answered 0 to everything would make the sentence appear on every report and a
# counter that answered UNREADABLE to everything would make it appear on none -- and the cells
# above cannot tell either of those from the real thing.
rows_of() { bash -c "source '$NDT' >/dev/null 2>&1; printf '%s' '$1' | flow_table_rows" 2>&1; }
check "flow_table_rows: an empty list is 0"              "0"  "$(rows_of '[]')"
check "  a switch with an empty flows map is 0"          "0"  "$(rows_of '[{"dpid":1,"flows":{}}]')"
check "  a table with one row is 1"                      "1"  "$(rows_of '[{"dpid":1,"flows":{"0":[{"priority":1}]}}]')"
check "  rows are summed over switches and tables"       "3"  \
      "$(rows_of '[{"dpid":1,"flows":{"0":[{"priority":1}],"1":[{"priority":2}]}},{"dpid":2,"flows":{"0":[{"priority":3}]}}]')"
check "🔴 and a table that will not parse is UNREADABLE, never 0" "UNREADABLE" "$(rows_of 'not json')"
mk_entries 300
started_ago te 600

# ==========================================================================================
section "5P. a rule that could not be dated is counted once, however many windows list it"
# ==========================================================================================
# [Co-developed with claude code -- Adam]
# A table whose rows all read duration 0/0 (a proxy's synthesised rows, read through a plane that
# was not named P4) lists the whole flow table as age=UNKNOWN under every app window. With two
# apps that had run, the same rows were listed under both windows -- and the tally added them up
# per window, printing twice as many undatable rules as the table held. Each window still lists
# what it lists; only the count of distinct rules changes. These cases count by the listed line,
# as every plane but P4 does; P4 counts by the rule clock's identity (the cases after them).
# A gate that runs a copy of this suite outside the repository points this at the real reader.
V="${ORPHANS_VERDICT_UNDER_TEST:-$HERE/../../tools/test_workflow/orphans_verdict.sh}"
check "  premise: the verdict reader is readable"         "yes" "$([[ -r "$V" ]] && echo yes || echo "no: $V")"
mk_entries_p4_rows() {   # five distinct rows over two switches, duration 0/0 like the proxy's
    python3 - "$FIX/entries.json" <<'PY'
import json, sys
def row(pri, dst, out):
    return {"actions": ["OUTPUT:%d" % out], "byte_count": 0, "cookie": 0, "duration_sec": 0,
            "duration_nsec": 0, "flags": 0, "hard_timeout": 0, "idle_timeout": 0,
            "length": 96, "match": {"dl_type": 2048, "nw_dst": dst}, "packet_count": 0,
            "priority": pri, "table_id": 0}
json.dump([{"dpid": 1, "flows": {"1": [row(0, "10.0.0.1", 3), row(0, "10.0.0.2", 2),
                                       row(0, "10.0.0.3", 2)]}},
           {"dpid": 2, "flows": {"2": [row(0, "10.0.0.1", 1), row(0, "10.0.0.2", 3)]}}],
          open(sys.argv[1], "w"))
PY
}
tally_of() { sed -n 's/.*tally: \(.*\)/\1/p' <<<"$1" | tail -1; }
mk_entries_p4_rows
no_pidfile nsr
started_ago te 600
ONE="$(FX_PLANE=ovs run_residue "$LOCKS_FREE" te)"
check "one window over a 5-row table: 5 rule(s) that could not be dated" \
      "0 dated rule(s) in a window, 0 lock(s) held, 5 rule(s) that could not be dated, 0 question(s) not answerable" \
      "$(tally_of "$ONE")"
started_ago nsr 600
TWO="$(FX_PLANE=ovs run_residue "$LOCKS_FREE" nsr te)"
check "  premise: both windows list the whole table" \
      "2" "$(grep -c '5 rule(s) listed: 0 dated inside the window,' <<<"$TWO")"
check "  premise: ten rule lines are printed, five under each window" \
      "10" "$(grep -c 'rule  dpid=' <<<"$TWO")"
check "🔴 two windows over the same 5 rows: the tally says 5, not 10" \
      "0 dated rule(s) in a window, 0 lock(s) held, 5 rule(s) that could not be dated, 0 question(s) not answerable" \
      "$(tally_of "$TWO")"
# [Co-developed with claude code -- Adam]
# The one-window state has no nsr log either: a log left behind would make nsr's window LOST, a
# question not answerable, and rc 5 would then hold for any count of undatable rules.
no_pidfile nsr; rm -f "$FIX/.test_run/logs/app_nsr.log"
# [Co-developed with claude code -- Adam]
# An app with no pidfile is looked for by the process scan, so what runs on the machine could
# give nsr a window here. The scan's seam answers "no process" in this state, and a decoy nsr
# that this checkout's real scan does claim runs beside it, so a scan that went around the seam
# would open a second window and fail the window count below.
NO_SCAN='app_ps_snapshot() { :; }'
DECOY_TE_ARGV="/nonexistent/NDT-TEST-FIXTURE/Traffic-engineering-App.py"
DECOY_NSR_ARGV="/nonexistent/NDT-TEST-FIXTURE/network_state_recorder.py"
decoy_start() {   # <app> <argv0> -> DECOY_PID: a sleeping process with that argv, its cwd in REPO
    local _i
    ( cd "$FIX" && exec -a "$2" sleep 120 ) >/dev/null 2>&1 </dev/null &
    DECOY_PID=$!
    DECOYS="$DECOYS $DECOY_PID@$2"
    for _i in {1..300}; do              # up to 30 s for the exec to land
        decoy_is "$DECOY_PID" "$2" && break
        sleep 0.1
    done
    check "  premise: the decoy $1 runs with its argv" "yes" \
          "$(decoy_is "$DECOY_PID" "$2" && echo yes || echo "no: pid $DECOY_PID never took $2")"
}
decoy_alive() { decoy_is "$1" "$2" && echo yes || echo "no: pid $1 is not $2"; }   # <pid> <argv0>
decoy_stop() {   # <pid> <argv0> -- ended if it is still the decoy, reaped, dropped from the trap's list
    local d keep=""
    decoy_kill "$1" "$2"; wait "$1" 2>/dev/null
    for d in $DECOYS; do [[ "${d%%@*}" == "$1" ]] || keep="$keep $d"; done
    DECOYS="$keep"
    return 0
}
scan_claims() {   # <app> <pid> -> yes when the real scan, run from this suite's REPO, claims that pid
    local found
    found="$(bash -c "source '$NDT' >/dev/null 2>&1
$STUBS
app_scan_here $1
echo \" \${APP_SCAN_HERE[*]} \"" 2>/dev/null)"
    [[ "$found" == *" $2 "* ]] && echo yes || echo "no: [$found]"
}
window_lines() { grep -cE '^  [a-z]+ +window ' <<<"$1"; }
decoy_start nsr "$DECOY_NSR_ARGV"; NSR_DECOY=$DECOY_PID
check "  premise: the real scan claims the decoy nsr" "yes" "$(scan_claims nsr "$NSR_DECOY")"
ORPH_ONE="$(FX_PLANE=ovs orphans_with "$LOCKS_FREE" "$NO_SCAN")"
check "  premise: one window only, te's, with a decoy nsr running" "1" "$(window_lines "$ORPH_ONE")"
check "  premise: one window and no LOST one, so the rc comes from the 5 undatable rules alone" \
      "0 dated rule(s) in a window, 0 lock(s) held, 5 rule(s) that could not be dated, 0 question(s) not answerable" \
      "$(tally_of "$ORPH_ONE")"
started_ago nsr 600
ORPH_TWO="$(FX_PLANE=ovs orphans_with "$LOCKS_FREE" "$NO_SCAN")"
check "  premise: the decoy nsr was alive to the end of the one-window state" "yes" \
      "$(decoy_alive "$NSR_DECOY" "$DECOY_NSR_ARGV")"
decoy_stop "$NSR_DECOY" "$DECOY_NSR_ARGV"
check "  'apps orphans' with two windows: still rc 5 (not checked)" "5" "$(rc_of "$ORPH_TWO")"
check "  the same rc as with one window"                 "$(rc_of "$ORPH_ONE")" "$(rc_of "$ORPH_TWO")"
VERD_ONE="$(printf '%s\n' "$ORPH_ONE" | bash "$V" - 2>&1; echo "VRC=$?")"
VERD_TWO="$(printf '%s\n' "$ORPH_TWO" | bash "$V" - 2>&1; echo "VRC=$?")"
has   "  the one-window verdict reads not_answerable=0"  "not_answerable=0" "$VERD_ONE"
has   "🔴 the verdict's note carries the same 5"          "NOTE: 5 rule(s) could not be dated" "$VERD_TWO"
hasnt "  and not 10"                                     "NOTE: 10 rule(s)" "$VERD_TWO"
has   "  and its network field says 0/0/5"               "network=0/0/5" "$VERD_TWO"
check "  the verdict's own rc is the one-window rc"      \
      "$(sed -n 's/^VRC=//p' <<<"$VERD_ONE")" "$(sed -n 's/^VRC=//p' <<<"$VERD_TWO")"

# OVS: a row with no usable duration cannot be dated there either, in every window that is open.
python3 - "$FIX/entries.json" <<'PY'
import json, sys
def row(pri, acts, dur):
    r = {"actions": acts, "byte_count": 0, "cookie": 0, "duration_nsec": 91000000, "flags": 0,
         "hard_timeout": 0, "idle_timeout": 0, "length": 96, "match": {"in_port": 1},
         "packet_count": 0, "priority": pri, "table_id": 0}
    if dur is not None:
        r["duration_sec"] = dur
    return r
json.dump([{"dpid": 1, "flows": {"1": [row(10, ["OUTPUT:1"], 9000), row(20, ["OUTPUT:2"], None)]}},
           {"dpid": 2, "flows": {"2": [row(30, ["OUTPUT:3"], None), row(10, ["OUTPUT:1"], 9000)]}}],
          open(sys.argv[1], "w"))
PY
OUT="$(FX_PLANE=ovs run_residue "$LOCKS_FREE" nsr te)"
check "  premise (OVS): each window lists the two undatable rows" \
      "2" "$(grep -c '2 rule(s) listed: 0 dated inside the window,' <<<"$OUT")"
check "🔴 OVS, two windows over 2 undatable rows: the tally says 2, not 4" \
      "0 dated rule(s) in a window, 0 lock(s) held, 2 rule(s) that could not be dated, 0 question(s) not answerable" \
      "$(tally_of "$OUT")"

# Two rows that print identically in one reading are still two rows: one window counts both.
python3 - "$FIX/entries.json" <<'PY'
import json, sys
r = {"actions": ["OUTPUT:2"], "byte_count": 0, "cookie": 0, "duration_sec": 0,
     "duration_nsec": 0, "flags": 0, "hard_timeout": 0, "idle_timeout": 0, "length": 96,
     "match": {"in_port": 1}, "packet_count": 0, "priority": 7, "table_id": 0}
json.dump([{"dpid": 1, "flows": {"1": [r, dict(r)], "2": [dict(r, priority=8)]}}],
          open(sys.argv[1], "w"))
PY
OUT="$(FX_PLANE=ovs run_residue "$LOCKS_FREE" te)"
check "  one window over two identical rows and one other: 3" \
      "0 dated rule(s) in a window, 0 lock(s) held, 3 rule(s) that could not be dated, 0 question(s) not answerable" \
      "$(tally_of "$OUT")"
OUT="$(FX_PLANE=ovs run_residue "$LOCKS_FREE" nsr te)"
check "  and two windows over the same three rows: still 3" \
      "0 dated rule(s) in a window, 0 lock(s) held, 3 rule(s) that could not be dated, 0 question(s) not answerable" \
      "$(tally_of "$OUT")"

# Windows that list DIFFERENT undatable rows count their union. One table reading gives every
# window the same undatable rows, so this needs the listing itself stubbed: nsr's window lists
# A and B, te's lists B and C.
# [Co-developed with claude code -- Adam]
# The stub tells the windows apart by age, so both are dated right before the run: te's age must
# not depend on how long the cases above took.
started_ago te 600
started_ago nsr 900
UNION_STUB='residue_rule_lines() {
    local a="dpid=1 table=0 pri=1 match={} actions=[]  age=UNKNOWN (stub)"
    local b="dpid=1 table=0 pri=2 match={} actions=[]  age=UNKNOWN (stub)"
    local c="dpid=2 table=0 pri=1 match={} actions=[]  age=UNKNOWN (stub)"
    cat >/dev/null
    if (( $2 - $1 > 750 )); then printf "%s\n" "$a" "$b"; else printf "%s\n" "$b" "$c"; fi
}'
OUT="$(FX_PLANE=ovs run_residue "$LOCKS_FREE
$UNION_STUB" nsr te)"
check "  premise (union): each window lists two rows" \
      "2" "$(grep -c '2 rule(s) listed: 0 dated inside the window,' <<<"$OUT")"
check "🔴 windows listing {A,B} and {B,C} count 3, not 4" \
      "0 dated rule(s) in a window, 0 lock(s) held, 3 rule(s) that could not be dated, 0 question(s) not answerable" \
      "$(tally_of "$OUT")"
no_pidfile nsr
rm -f "$FIX/.test_run/logs/app_nsr.log"

# [Co-developed with claude code -- Adam]
# P4 counts a rule by the rule clock's identity -- switch, table, priority and match -- not by its
# printed line: one rule's age=UNKNOWN reason can differ from window to window, so its lines do.
# Dated under any window counts it once as dated; UNKNOWN wherever it is listed, once as undatable.
no_pidfile te; rec_window te 4400 4990; rec_window nsr 4400 4990
mk_p4 rewrite
OUT="$(FX_PLANE=p4 run_residue "$P4_FREE" nsr te)"
check "  premise (P4): both windows list the rewritten route" \
      "2" "$(grep -c '1 rule(s) listed: 0 dated inside the window,' <<<"$OUT")"
check "🔴 P4, two windows over one rewritten route: the tally says 1, not 2" \
      "0 dated rule(s) in a window, 0 lock(s) held, 1 rule(s) that could not be dated, 0 question(s) not answerable" \
      "$(tally_of "$OUT")"
# Dated in te's window (4400..4990), UNKNOWN in nsr's (4000..4300, tail pending: a write after it
# may still have been nsr's).
rec_window nsr 4000 4300
mk_p4 after_a
OUT="$(FX_PLANE=p4 run_residue "$P4_FREE" nsr te)"
check "  premise (P4): nsr's window lists it as UNKNOWN" \
      "1" "$(grep -c 'did not see the app'\''s last writes finish' <<<"$OUT")"
check "  premise (P4): te's window lists it as dated" "1" "$(grep -c 'installed 5m00s ago' <<<"$OUT")"
check "🔴 P4, dated in one window and UNKNOWN in another: 1 dated, 0 undatable" \
      "1 dated rule(s) in a window, 0 lock(s) held, 0 rule(s) that could not be dated, 0 question(s) not answerable" \
      "$(tally_of "$OUT")"
check "  and 'apps orphans' says rc 4"                    "4" "$(rc_of "$(FX_PLANE=p4 orphans_with "$P4_FREE")")"
# Two entries that print alike, in two tables: two rules.
rec_window nsr 4400 4990
mk_p4 two_tables
OUT="$(FX_PLANE=p4 run_residue "$P4_FREE" nsr te)"
check "  premise (P4): each window lists both entries" \
      "2" "$(grep -c '2 rule(s) listed: 0 dated inside the window,' <<<"$OUT")"
check "🔴 P4, two entries alike in two tables, under two windows: 2, not 1 and not 4" \
      "0 dated rule(s) in a window, 0 lock(s) held, 2 rule(s) that could not be dated, 0 question(s) not answerable" \
      "$(tally_of "$OUT")"
no_window te; no_window nsr; rm -f "$FIX/rule_clock.json"
mk_entries 300
started_ago te 600

# ==========================================================================================
section "5Q. a dated rule listed under two windows is counted once"
# ==========================================================================================
# [Co-developed with claude code -- Adam]
# A rule that has an install time is listed under every window that covers it. Two apps whose
# windows overlap therefore list the same rule twice, and the tally used to add the windows up and
# print twice as many dated rules as the table held. Each window still lists what it lists; only
# the count of distinct rules changes, and every verdict and exit code stays what it was.
# OVS, one pri-96 rule installed 300 s ago; te and nsr both opened their windows 600 s ago.
mk_entries 300
no_pidfile nsr; rm -f "$FIX/.test_run/logs/app_nsr.log"
started_ago te 600
ORPH_ONE="$(FX_MN=14 FX_PLANE=ovs orphans_with "$LOCKS_FREE")"
started_ago nsr 600
OUT="$(FX_PLANE=ovs run_residue "$LOCKS_FREE" nsr te)"
check "  premise: both windows list the dated rule" \
      "2" "$(grep -c '1 rule(s) listed: 1 dated inside the window,' <<<"$OUT")"
check "  premise: and they list it on the same line" \
      "1" "$(grep 'rule  dpid=2' <<<"$OUT" | sort -u | wc -l)"
check "🔴 two windows over one dated rule: the tally says 1, not 2" \
      "1 dated rule(s) in a window, 0 lock(s) held, 0 rule(s) that could not be dated, 0 question(s) not answerable" \
      "$(tally_of "$OUT")"
ORPH_TWO="$(FX_MN=14 FX_PLANE=ovs orphans_with "$LOCKS_FREE")"
check "  'apps orphans' with two windows: the rc is the one-window rc" "$(rc_of "$ORPH_ONE")" "$(rc_of "$ORPH_TWO")"
VERD_TWO="$(printf '%s\n' "$ORPH_TWO" | bash "$V" - 2>&1)"
has   "🔴 the verdict's network field says 1/0/0"        "network=1/0/0" "$VERD_TWO"
has   "  and its reason names 1 rule"                     "NOT CLEAN -- 1 dated rule(s) in a window" "$VERD_TWO"

# Two dated rows that print identically in one reading are two rows. (Synthetic: OpenFlow does
# not keep two entries with the same table, priority and match on one switch.)
python3 - "$FIX/entries.json" <<'PY'
import json, sys
r = {"actions": ["OUTPUT:2"], "byte_count": 0, "cookie": 0, "duration_sec": 300,
     "duration_nsec": 91000000, "flags": 0, "hard_timeout": 0, "idle_timeout": 0, "length": 96,
     "match": {"in_port": 1}, "packet_count": 0, "priority": 7, "table_id": 0}
json.dump([{"dpid": 1, "flows": {"1": [r, dict(r)], "2": [dict(r, priority=8)]}}],
          open(sys.argv[1], "w"))
PY
OUT="$(FX_PLANE=ovs run_residue "$LOCKS_FREE" nsr te)"
check "  two windows over two identical dated rows and one other: 3" \
      "3 dated rule(s) in a window, 0 lock(s) held, 0 rule(s) that could not be dated, 0 question(s) not answerable" \
      "$(tally_of "$OUT")"

# Windows that list DIFFERENT dated rows count their union. A real table could give the two windows
# different rows too, if their edges differed; the listing is stubbed instead so that which rows
# each window lists is fixed by the case, not by window edges and the wall clock: nsr's window
# lists A and B, te's lists B and C. Both windows are re-dated right before the run, so the case
# does not depend on how long the earlier sections took.
started_ago te 600
started_ago nsr 900
DATED_UNION_STUB='residue_rule_lines() {
    local a="dpid=1 table=0 pri=1 match={} actions=[]  installed 5m00s ago"
    local b="dpid=1 table=0 pri=2 match={} actions=[]  installed 5m00s ago"
    local c="dpid=2 table=0 pri=1 match={} actions=[]  installed 5m00s ago"
    cat >/dev/null
    if (( $2 - $1 > 750 )); then printf "%s\n" "$a" "$b"; else printf "%s\n" "$b" "$c"; fi
}'
OUT="$(FX_PLANE=ovs run_residue "$LOCKS_FREE
$DATED_UNION_STUB" nsr te)"
check "  premise (union): each window lists two dated rows" \
      "2" "$(grep -c '2 rule(s) listed: 2 dated inside the window,' <<<"$OUT")"
check "🔴 windows listing dated {A,B} and {B,C} count 3, not 4" \
      "3 dated rule(s) in a window, 0 lock(s) held, 0 rule(s) that could not be dated, 0 question(s) not answerable" \
      "$(tally_of "$OUT")"
no_pidfile nsr
rm -f "$FIX/.test_run/logs/app_nsr.log"
mk_entries 300
started_ago te 600

# ==========================================================================================
section "5R. a flow table that could not be read is one unanswered question, never 'clean'"
# ==========================================================================================
# [Co-developed with claude code -- Adam]
# A table the kernel did not give is one question per report, said once at the top. A table it
# gave that would not parse used to be counted once per app WINDOW instead: 0 on a report with no
# window, where `apps orphans` then answered rc 0, and 2 with two windows. And a table of valid
# JSON in another shape (`[1]`, `{"a": 1}`, `"x"`) printed a Python traceback, `no flow entry
# arrived during that window`, an all-zero tally and rc 0. All of these are now one question per
# report, rc 5, said once at the top; what a READ table gives is unchanged (the controls at the end).
set_windows() {   # <0|1|2> -- how many of the five apps have a window: none, te, or nsr and te
    no_pidfile te; no_pidfile nsr
    rm -f "$FIX/.test_run/logs/app_te.log" "$FIX/.test_run/logs/app_nsr.log"
    (( $1 >= 1 )) && started_ago te 600
    (( $1 >= 2 )) && started_ago nsr 600
    return 0
}
UNREAD_TOP="the flow table on :8000 was not valid JSON, or not in a flow table's shape"
ONE_Q="0 dated rule(s) in a window, 0 lock(s) held, 0 rule(s) that could not be dated, 1 question(s) not answerable"
# [Co-developed with claude code -- Adam]
# Every report in this section asks the process scan about the apps with no pidfile, so the
# section answers "no process" at the scan's seam: the window counts must not depend on a te or
# an nsr running on the machine. A decoy te and a decoy nsr that the real scan claims run through
# the whole section, so a report that reached the scan some other way would open their windows.
FREE_NO_SCAN="$LOCKS_FREE
$NO_SCAN"
decoy_start te "$DECOY_TE_ARGV"; TE_DECOY=$DECOY_PID
decoy_start nsr "$DECOY_NSR_ARGV"; NSR_DECOY=$DECOY_PID
check "  premise: the real scan claims the decoy te and the decoy nsr" "yes yes" \
      "$(scan_claims te "$TE_DECOY") $(scan_claims nsr "$NSR_DECOY")"
for n in 0 1 2; do
    set_windows "$n"
    check "  premise: $n window(s) are open" "$n" \
          "$(grep -cE '^  (te|nsr) +window ' <<<"$(run_residue "$FREE_NO_SCAN" nsr te)")"
    printf 'not json at all' > "$FIX/entries.json"
    OUT="$(FX_MN=14 orphans_with "$FREE_NO_SCAN")"
    check "🔴 a table that is not JSON, $n window(s): the tally counts 1 question" "$ONE_Q" "$(tally_of "$OUT")"
    check "🔴 a table that is not JSON, $n window(s): 'apps orphans' rc 5" "5" "$(rc_of "$OUT")"
    check "  a table that is not JSON, $n window(s): said once, at the top" "1" "$(grep -cF "$UNREAD_TOP" <<<"$OUT")"
    hasnt "  a table that is not JSON, $n window(s): no window reads as empty" "no flow entry arrived" "$OUT"
    OUT="$(FX_MN=14 FX_NO_TABLE=1 orphans_with "$FREE_NO_SCAN")"
    check "  no table at all, $n window(s): the tally counts 1 question" "$ONE_Q" "$(tally_of "$OUT")"
    check "  no table at all, $n window(s): 'apps orphans' rc 5" "5" "$(rc_of "$OUT")"
done
mk_entries 300

# The named cells the mutation gate turns red (two windows, and none).
set_windows 2
printf 'not json at all' > "$FIX/entries.json"
OUT="$(run_residue "$FREE_NO_SCAN" nsr te)"
check "🔴 an unreadable table under two windows: 1 question, not 2" "$ONE_Q" "$(tally_of "$OUT")"
check "🔴 the unreadable table is said once, at the top" "1" "$(grep -cF "$UNREAD_TOP" <<<"$OUT")"
check "  and above the first window line" "yes" \
      "$(awk -v t="$UNREAD_TOP" 'index($0, t) {s=NR} /^  (te|nsr) +window / && !w {w=NR} END {print (s && w && s < w) ? "yes" : "no"}' <<<"$OUT")"
check "  each window says it was not checked, without counting it" "2" \
      "$(grep -cF 'the flow table could not be read (see above)' <<<"$OUT")"
VERD="$(printf '%s\n' "$(FX_MN=14 orphans_with "$FREE_NO_SCAN")" | bash "$V" - 2>&1)"
has   "🔴 the verdict reads not_answerable=1 for two windows" "not_answerable=1" "$VERD"
check "  and quotes the reason once"                     "1" "$(grep -c '^NOTE-WHY: .*was not valid JSON' <<<"$VERD")"
set_windows 0
OUT="$(run_residue "$FREE_NO_SCAN" nsr te)"
check "🔴 an unreadable table with no app window still counts 1 question" "$ONE_Q" "$(tally_of "$OUT")"
has   "  and says so although no window follows"         "$UNREAD_TOP" "$OUT"

# Valid JSON of the wrong shape: the same one question, and no traceback reaches the user.
set_windows 1
for body in '[1]' '{"a": 1}' '"x"'; do
    printf '%s' "$body" > "$FIX/entries.json"
    OUT="$(FX_MN=14 orphans_with "$FREE_NO_SCAN")"
    hasnt "🔴 wrong shape $body: no Python traceback"     "Traceback" "$OUT"
    check "🔴 wrong shape $body: the tally counts 1 question" "$ONE_Q" "$(tally_of "$OUT")"
    check "  wrong shape $body: 'apps orphans' rc 5"     "5" "$(rc_of "$OUT")"
    hasnt "🔴 wrong shape $body: the window does not read as empty" "no flow entry arrived" "$OUT"
    has   "  wrong shape $body: said at the top"         "$UNREAD_TOP" "$OUT"
done

# [Co-developed with claude code -- Adam]
# The P4 plane over a table that is not JSON. The plane cannot be windowed, but that is not what
# this report says: no table was read, so there is no "whole flow table" to announce.
set_windows 1
printf 'not json at all' > "$FIX/entries.json"
OUT="$(FX_MN=14 FX_PLANE=p4 orphans_with "$FREE_NO_SCAN")"
check "  premise (P4, not JSON): te's window is open"  "1" "$(grep -cE '^  te +window ' <<<"$OUT")"
check "  premise (P4, not JSON): and no other window, with a decoy nsr running" "1" "$(window_lines "$OUT")"
check "🔴 P4, a table that is not JSON: the tally counts 1 question" "$ONE_Q" "$(tally_of "$OUT")"
check "🔴 P4, a table that is not JSON: 'apps orphans' rc 5" "5" "$(rc_of "$OUT")"
hasnt "🔴 P4, a table that is not JSON: no CANNOT WINDOW line" "CANNOT WINDOW" "$OUT"
hasnt "🔴 P4, a table that is not JSON: no window reads as empty" "no flow entry arrived" "$OUT"

# [Co-developed with claude code -- Adam]
# The table WAS read, and the per-window reader still answers UNREADABLE. The two readers share
# one definition, so with the current readers this cannot happen; the fallback for it is driven
# here with the reader stubbed. It is still one unread table: counted once, said in full under
# the first window and by the short line under the second.
mk_entries 300
set_windows 2
FALLBACK_STUB='residue_rule_lines() { cat >/dev/null; echo UNREADABLE; }'
OUT="$(run_residue "$FREE_NO_SCAN
$FALLBACK_STUB" nsr te)"
after_window() { grep -A1 -m1 -E "^  $1 +window " <<<"$2" | tail -n +2; }   # <app> <output>
check "  premise (fallback): both windows are open"     "2" "$(grep -cE '^  (te|nsr) +window ' <<<"$OUT")"
check "🔴 a reader that answers UNREADABLE over a read table, two windows: 1 question" \
      "$ONE_Q" "$(tally_of "$OUT")"
check "🔴 the first window prints the unreadable line" "yes" \
      "$(grep -qF "$UNREAD_TOP" <<<"$(after_window nsr "$OUT")" && echo yes || echo "no: $(after_window nsr "$OUT")")"
check "🔴 the second window prints the short 'see above' line" "yes" \
      "$(grep -qF 'the flow table could not be read (see above)' <<<"$(after_window te "$OUT")" && echo yes || echo "no: $(after_window te "$OUT")")"
check "  and the unreadable line is printed once"        "1" "$(grep -cF "$UNREAD_TOP" <<<"$OUT")"

# One definition: flow_table_rows and residue_rule_lines call the same bodies unreadable, and
# residue_rule_lines never lets a traceback through -- on P4 either, where it does not walk the
# table to find the plane blind.
rl_of() {   # <body> <plane> -> residue_rule_lines over a 0..100 window
    printf '%s' "$1" > "$FIX/rl_body"
    # [Co-developed with claude code -- Adam]
    # p4c: the P4 reader with a usable rule clock and a live window (the argv residue_report
    # passes on P4), so it is the rule-clock path that has to agree, not only its fallback.
    if [[ "$2" == p4c ]]; then
        cp "$FIX/entries.json" "$FIX/rl_entries.keep"; mk_p4 healthy; mv "$FIX/rl_entries.keep" "$FIX/entries.json"
        bash -c "source '$NDT' >/dev/null 2>&1
RESIDUE_P4_CLOCK=\"\$(cat '$FIX/rule_clock.json')\"
residue_rule_lines 0 100 p4 '' 'live 4400.0' '200 5000.0 5000.4 boot-a' < '$FIX/rl_body'" 2>&1
        rm -f "$FIX/rule_clock.json"
        return
    fi
    bash -c "source '$NDT' >/dev/null 2>&1; residue_rule_lines 0 100 '$2' < '$FIX/rl_body'" 2>&1
}
rows_said() { local r; r="$(printf '%s' "$1" > "$FIX/rl_body"; bash -c "source '$NDT' >/dev/null 2>&1; flow_table_rows < '$FIX/rl_body'" 2>&1)"
              [[ "$r" == UNREADABLE ]] && echo UNREADABLE || echo read; }
lines_said() { local r; r="$(rl_of "$1" "$2")"
               if grep -q Traceback <<<"$r"; then echo traceback
               elif [[ "$r" == UNREADABLE ]]; then echo UNREADABLE
               elif grep -qx UNREADABLE <<<"$r"; then echo "UNREADABLE-after-lines"
               else echo read; fi; }
check "🔴 residue_rule_lines: [1] is UNREADABLE, as flow_table_rows says" "UNREADABLE UNREADABLE" \
      "$(lines_said '[1]' ovs) $(rows_said '[1]')"
check "🔴 flow_table_rows: a row that is not an object is UNREADABLE" "UNREADABLE" \
      "$(rows_said '[{"dpid":1,"flows":{"0":[1]}}]')"
for body in 'not json' '[1]' '{"a": 1}' '"x"' '[null]' 'true' '5' '[{"dpid":1,"flows":[1]}]' \
            '[{"dpid":1,"flows":{"0":[1]}}]' '[{"dpid":1,"flows":{"0":"ab"}}]' \
            '[{"dpid":1,"flows":{"0":{"k":1}}}]'; do
    for plane in ovs p4 p4c; do
        check "  unreadable $body ($plane): both readers say UNREADABLE" "UNREADABLE UNREADABLE" \
              "$(lines_said "$body" "$plane") $(rows_said "$body")"
    done
done
for body in '[]' 'null' '[{"dpid":1,"flows":{}}]' '[{"dpid":1,"flows":{"0":null}}]' \
            '[{"dpid":1,"flows":{"0":[{"priority":"x","duration_sec":10,"duration_nsec":5}]}}]'; do
    check "  readable $body: both readers read it" "read read" "$(lines_said "$body" ovs) $(rows_said "$body")"
    check "  readable $body (P4, rule clock): both readers read it" "read read" \
          "$(lines_said "$body" p4c) $(rows_said "$body")"
done
# [Co-developed with claude code -- Adam]
# The P4 reader's argv as residue_report passes it, read back: a healthy rule clock, a live
# window, every entry the control plane's -- nothing listed, no CANNOT WINDOW. The same table with
# the readings missing is the fallback: CANNOT WINDOW, every row UNKNOWN.
check "🔴 residue_rule_lines on P4 with the report's argv: the rule clock is used" "" \
      "$(rl_of '[{"dpid":1,"flows":{}}]' p4c)"
has   "  and without them it is the fallback"            "CANNOTWINDOW the proxy's rule clock" \
      "$(rl_of '[{"dpid":1,"flows":{}}]' p4)"
has   "🔴 a priority that is not a number is listed, not a traceback" "pri=x match=" \
      "$(rl_of '[{"dpid":1,"flows":{"0":[{"priority":"x","duration_sec":10,"duration_nsec":5}]}}]' ovs)"
rm -f "$FIX/rl_body"

# 🔴 THE CONTROLS: a table that WAS read gives what it always gave, and a LOST window beside an
# unreadable table is still its own question.
mk_entries 300
set_windows 0
OUT="$(FX_MN=14 orphans_with "$FREE_NO_SCAN")"
check "  control: a read table, no window: tally all zero" \
      "0 dated rule(s) in a window, 0 lock(s) held, 0 rule(s) that could not be dated, 0 question(s) not answerable" "$(tally_of "$OUT")"
check "  control: a read table, no window: rc 0"      "0" "$(rc_of "$OUT")"
hasnt "  control: and no unreadable-table line"       "$UNREAD_TOP" "$OUT"
for n in 1 2; do
    set_windows "$n"
    OUT="$(FX_MN=14 orphans_with "$FREE_NO_SCAN")"
    check "  control: a read table, $n window(s): 1 dated rule" \
          "1 dated rule(s) in a window, 0 lock(s) held, 0 rule(s) that could not be dated, 0 question(s) not answerable" "$(tally_of "$OUT")"
    check "  control: a read table, $n window(s): rc 4" "4" "$(rc_of "$OUT")"
    hasnt "  control: a read table, $n window(s): no unreadable-table line" "$UNREAD_TOP" "$OUT"
done
mk_entries 9000
set_windows 1
OUT="$(FX_MN=14 orphans_with "$FREE_NO_SCAN")"
check "  control: a read table with nothing in the window: rc 0" "0" "$(rc_of "$OUT")"
has   "  control: and the window still says nothing arrived" "no flow entry arrived during that window" "$OUT"
set_windows 0
echo "something was logged" > "$FIX/.test_run/logs/app_te.log"
printf 'not json at all' > "$FIX/entries.json"
OUT="$(FX_MN=14 orphans_with "$FREE_NO_SCAN")"
has   "  premise: te's window is LOST"                   "the window is LOST" "$OUT"
check "🔴 a LOST window and an unreadable table: 2 questions, one each" \
      "0 dated rule(s) in a window, 0 lock(s) held, 0 rule(s) that could not be dated, 2 question(s) not answerable" "$(tally_of "$OUT")"
rm -f "$FIX/.test_run/logs/app_te.log"
check "  premise: the decoy te and the decoy nsr were alive to the end of the section" "yes yes" \
      "$(decoy_alive "$TE_DECOY" "$DECOY_TE_ARGV") $(decoy_alive "$NSR_DECOY" "$DECOY_NSR_ARGV")"
decoy_stop "$TE_DECOY" "$DECOY_TE_ARGV"; decoy_stop "$NSR_DECOY" "$DECOY_NSR_ARGV"
set_windows 0
mk_entries 300
started_ago te 600

# ==========================================================================================
section "5S. 'ndt apps stop' over two apps: each rule and each unread table is counted once"
# ==========================================================================================
# [Co-developed with claude code -- Adam]
# `apps stop` dates its targets before it stops them and hands those windows to the report, so
# its tally comes from a path `apps orphans` does not take. Two apps whose processes are gone and
# whose windows are open; the stub removes the pidfile the way a verified stop does. The stop's
# exit code is about stopping, so it must be the code the same stop gives over an empty table.
stop_two() {   # -> `ndt apps stop nsr te` output + RC=
    set_windows 2
    bash -c "source '$NDT' >/dev/null 2>&1
$STUBS
$LOCKS_FREE
app_stop() { rm -f \"\$(app_pidfile \"\$1\")\"; info \"stopped \$1\"; return 0; }
cmd_apps stop nsr te
echo \"RC=\$?\"" 2>&1
}
printf '[]' > "$FIX/entries.json"
OUT="$(stop_two)"
STOP_EMPTY_RC="$(rc_of "$OUT")"
# [Co-developed with claude code -- Adam]
# Both apps are stopped (the stub returns 0 for each) and none fails, so cmd_apps returns 0. The
# checks below compare the other stops with this one; this makes the number itself a check.
check "🔴 stop over an empty table: the rc is 0 (both apps stopped, none failed)" "0" "$STOP_EMPTY_RC"
check "  premise (stop): over an empty table both windows are dated and the tally is all zero" "2 yes" \
      "$(grep -cE '^  (te|nsr) +window .*-> now' <<<"$OUT") $([[ "$(tally_of "$OUT")" == "0 dated rule(s) in a window, 0 lock(s) held, 0 rule(s) that could not be dated, 0 question(s) not answerable" ]] && echo yes || echo no)"
python3 - "$FIX/entries.json" <<'PY'
import json, sys
def row(pri, acts, dur):
    r = {"actions": acts, "byte_count": 0, "cookie": 0, "duration_nsec": 91000000, "flags": 0,
         "hard_timeout": 0, "idle_timeout": 0, "length": 96, "match": {"in_port": 1},
         "packet_count": 0, "priority": pri, "table_id": 0}
    if dur is not None:
        r["duration_sec"] = dur
    return r
json.dump([{"dpid": 1, "flows": {"1": [row(20, ["OUTPUT:2"], None), row(10, ["OUTPUT:1"], 9000)]}}],
          open(sys.argv[1], "w"))
PY
OUT="$(stop_two)"
check "  premise (stop): each window lists the one undatable rule" \
      "2" "$(grep -c '1 rule(s) listed: 0 dated inside the window,' <<<"$OUT")"
check "🔴 stop, two windows over one undatable rule: the tally says 1" \
      "0 dated rule(s) in a window, 0 lock(s) held, 1 rule(s) that could not be dated, 0 question(s) not answerable" \
      "$(tally_of "$OUT")"
check "  stop, one undatable rule: the rc of the same stop over an empty table" "$STOP_EMPTY_RC" "$(rc_of "$OUT")"
mk_entries 300
OUT="$(stop_two)"
check "  premise (stop): each window lists the one dated rule" \
      "2" "$(grep -c '1 rule(s) listed: 1 dated inside the window,' <<<"$OUT")"
check "🔴 stop, two overlapping windows over one dated rule: the tally says 1" \
      "1 dated rule(s) in a window, 0 lock(s) held, 0 rule(s) that could not be dated, 0 question(s) not answerable" \
      "$(tally_of "$OUT")"
check "  stop, one dated rule: the rc of the same stop over an empty table" "$STOP_EMPTY_RC" "$(rc_of "$OUT")"
for body in 'not json at all' '[1]'; do
    printf '%s' "$body" > "$FIX/entries.json"
    OUT="$(stop_two)"
    check "  premise (stop, $body): both windows are dated" "2" "$(grep -cE '^  (te|nsr) +window ' <<<"$OUT")"
    check "🔴 stop, two windows over the unreadable table $body: the tally says 1 question" \
          "$ONE_Q" "$(tally_of "$OUT")"
    check "🔴 stop, unreadable $body: the unreadable table is said once" "1" "$(grep -cF "$UNREAD_TOP" <<<"$OUT")"
    check "  stop, unreadable $body: above the first window line" "yes" \
          "$(awk -v t="$UNREAD_TOP" 'index($0, t) {s=NR} /^  (te|nsr) +window / && !w {w=NR} END {print (s && w && s < w) ? "yes" : "no"}' <<<"$OUT")"
    check "  stop, unreadable $body: the rc of the same stop over an empty table" "$STOP_EMPTY_RC" "$(rc_of "$OUT")"
done
set_windows 0
mk_entries 300
started_ago te 600

# ==========================================================================================
section "5T. an app process that ends during the scan is not an app that is running"
# ==========================================================================================
# [Co-developed with claude code -- Adam]
# Found by reading the code, not seen on a live fabric. An app with no pidfile is looked for by the
# process scan. A process that had ended by the time the scan asked whose it was read as "could not
# tell" and was counted, so the report said `running as pid(s) N ... its start time could not be
# read` about a pid that was gone, and `ndt apps orphans` exited 5. The first stage of the scan
# hands over the pid of a child that has already been reaped; the rest of the path is the real one.
# The control is a live te that cannot be looked inside and cannot be dated: that one stays a
# question nobody answered.
set_windows 0
ALL_ZERO="0 dated rule(s) in a window, 0 lock(s) held, 0 rule(s) that could not be dated, 0 question(s) not answerable"
ENDED_TE='true & ENDED=$!; wait $ENDED
app_scan_pids() { [[ "$1" == te ]] && echo "$ENDED"; return 0; }'
OUT="$(orphans_with "$FREE_NO_SCAN")"
check "  premise: the same state with no process at all: rc 0"  "0" "$(rc_of "$OUT")"
OUT="$(run_residue "$LOCKS_FREE
$ENDED_TE" te)"
hasnt "🔴 a te that ended during the scan is not reported as running" "te: running as pid(s)" "$OUT"
has   "  it reads as no live process"                    "te: no pidfile and no live process" "$OUT"
OUT="$(orphans_with "$LOCKS_FREE" "$ENDED_TE")"
check "🔴 'apps orphans' over it: no question is left open" "$ALL_ZERO" "$(tally_of "$OUT")"
check "🔴 'apps orphans' over it: rc 0, as with no process" "0" "$(rc_of "$OUT")"
decoy_start te "$DECOY_TE_ARGV"; TE_DECOY=$DECOY_PID
BLIND_TE="app_scan_pids() { [[ \"\$1\" == te ]] && echo $TE_DECOY; return 0; }
proc_cwd_link() { return 1; }; proc_fd_links() { return 2; }; ps() { return 1; }"
OUT="$(orphans_with "$LOCKS_FREE" "$BLIND_TE")"
has   "🔴 control: a live te that cannot be looked inside or dated is reported as running" \
      "te: running as pid(s) $TE_DECOY but no pidfile" "$OUT"
check "🔴 control: and it is one open question"          "$ONE_Q" "$(tally_of "$OUT")"
check "🔴 control: rc 5"                                 "5" "$(rc_of "$OUT")"
check "  premise: the decoy te was alive to the end of the section" "yes" \
      "$(decoy_alive "$TE_DECOY" "$DECOY_TE_ARGV")"
decoy_stop "$TE_DECOY" "$DECOY_TE_ARGV"
started_ago te 600

# ==========================================================================================
section "5U. P4: an app's start on CLOCK_MONOTONIC is read clock first, then etimes, minus 1 s"
# ==========================================================================================
# [Co-developed with claude code -- Adam]
# `ps etimes` is whole seconds, truncated, and it is read after the clock: a process etimes old
# when ps asked started after (that moment - etimes - 1). The clock read first is at or before
# that moment, so (clock - etimes - 1) never lands after the start. Read after ps, or without
# the 1 s, it can -- and a rule the app wrote in its first second falls in front of its window.
#
# The clock here advances 0.8 s per read (1000.0, 1000.8, ...) and ps answers etimes from that
# same clock for a live decoy whose true start is in $REPO/true_start. Each site is checked with
# a rule 0.5 s BEFORE (clock read first - etimes): inside the window as built, outside it with
# the clock read after ps or without the 1 s. Three sites: the report dating a live app, `ndt
# apps stop` dating what it is about to stop, and app_stop's clock record.
WIDEN_STUBS='
ps() {
    case " $* " in
        *" etimes= "*)
            if [[ -f "$REPO/true_start" ]]; then
                local k; k="$(cat "$REPO/mono.k")"
                echo "$k" >> "$REPO/ps.asks"
                awk -v k="$k" -v s="$(cat "$REPO/true_start")" '"'"'BEGIN { printf "%d\n", int(1000 + 0.8 * k - s) }'"'"'
                return 0
            fi ;;
    esac
    command ps "$@"
}'
widen_clock() {   # <mono_now> <rule first_at> -- the rule clock: one api write at that time
    python3 - "$FIX" "$1" "$2" <<'PY'
import json, sys
fix, mono, first = sys.argv[1], float(sys.argv[2]), float(sys.argv[3])
e = {"table": "MyIngress.ipv4_lpm", "priority": 0,
     "match": {"hdr.ipv4.dstAddr": {"type": "lpm", "value": "10.0.0.9", "prefix_len": 32}},
     "shown": {"priority": 0, "match": {"dl_type": 2048, "nw_dst": "10.0.0.9"}, "actions": ["OUTPUT:4"]},
     "first_at": first, "content_at": None, "writer": "api"}
sw = {"pipeline_ndtwin": True, "read_ok": True, "read_error": None, "read_mono": mono,
      "complete": True, "complete_why": None, "replay_restored": None, "unrendered_entries": 0,
      "undated_rows": 0, "entries": [e]}
json.dump({"v": 1, "host_boot_id": "boot-a", "proxy_boot_id": "p", "boot_mono": 900.0,
           "mono_now": mono, "api_writes_in_flight": 0, "switches": {"1": sw}},
          open(fix + "/rule_clock.json", "w"))
json.dump([{"dpid": 1, "flows": {"1": []}}], open(fix + "/entries.json", "w"))
PY
}
widen_decoy() {   # <app> <argv0> -> WIDEN_PID, written to the app's pidfile
    local _i
    ( exec -a "$2" sleep 120 ) >/dev/null 2>&1 </dev/null &
    WIDEN_PID=$!
    DECOYS="$DECOYS $WIDEN_PID@$2"
    for _i in {1..300}; do decoy_is "$WIDEN_PID" "$2" && break; sleep 0.1; done
    echo "$WIDEN_PID" > "$FIX/.test_run/pids/app_$1.pid"
}
widen_reset() { rm -f "$FIX/mono.reads" "$FIX/ps.asks"; echo 0 > "$FIX/mono.k"; }
no_window te; no_window nsr; no_window sim

# Site 1: the report. m0 = 1000.0, m1 = 1000.8, then etimes at 1001.6: 11 for a start at 990.1.
# m1 - 11 - 1 = 988.8 <= 989.3 = m1 - 11 - 0.5.
widen_reset; echo 990.1 > "$FIX/true_start"; widen_clock 1000.5 989.3
widen_decoy te "$LIVE_TE_ARGV"
OUT="$(FX_PLANE=p4 run_residue "$P4_FREE
$WIDEN_STUBS" te)"
decoy_stop "$WIDEN_PID" "$LIVE_TE_ARGV"; rm -f "$FIX/.test_run/pids/app_te.pid"
check "  premise (report): the clock was read at 1000.0 and 1000.8, then etimes at 1001.6" "0 1|2 2" \
      "$(tr '\n' ' ' < "$FIX/mono.reads" | sed 's/ $//')|$(tr '\n' ' ' < "$FIX/ps.asks" | sed 's/ $//')"
has   "🔴 report: a rule 0.5 s before (clock - etimes) is inside the live window" \
      'match={"dl_type": 2048, "nw_dst": "10.0.0.9"} actions=["OUTPUT:4"]  installed' "$OUT"

# Site 2: `ndt apps stop`. The clock at 1000.0, etimes at 1000.8: 11 for a start at 989.3.
# 1000.0 - 11 - 1 = 988.0 <= 988.5. The report after the stop reads 1000.8 and 1001.6.
widen_reset; echo 989.3 > "$FIX/true_start"; widen_clock 1001.0 988.5
widen_decoy te "$LIVE_TE_ARGV"
OUT="$(bash -c "source '$NDT' >/dev/null 2>&1
$STUBS
$P4_FREE
$WIDEN_STUBS
app_stop() { rm -f \"\$(app_pidfile \"\$1\")\"; info \"stopped \$1\"; return 0; }
FX_PLANE=p4
cmd_apps stop te
echo \"RC=\$?\"" 2>&1)"
decoy_stop "$WIDEN_PID" "$LIVE_TE_ARGV"; rm -f "$FIX/.test_run/pids/app_te.pid"
check "  premise (stop): the clock was read at 1000.0, then etimes at 1000.8" "0|1 1" \
      "$(head -1 "$FIX/mono.reads")|$(tr '\n' ' ' < "$FIX/ps.asks" | sed 's/ $//')"
has   "🔴 stop: a rule 0.5 s before (clock - etimes) is inside the window it dated" \
      'match={"dl_type": 2048, "nw_dst": "10.0.0.9"} actions=["OUTPUT:4"]  installed' "$OUT"

# Site 3: app_stop's clock record (the helper's sim, stopped through its tmux session). The clock
# at 1000.0, etimes at 1000.8: 11 for a start at 989.3; the stop is verified, then the clock reads
# 1000.8 for mono_seen.
widen_reset; echo 989.3 > "$FIX/true_start"
widen_decoy sim "/nonexistent/NDT-TEST-FIXTURE/simulation_platform_manager"
OUT="$(bash -c "source '$NDT' >/dev/null 2>&1
$STUBS
$WIDEN_STUBS
pid_is_app() { return 0; }
app_probe() { APP_STATE=running; APP_LIVE_PIDS=($WIDEN_PID); APP_SESSION_WITHOUT_PROCESS=0; }
sudo() { return 0; }
app_wait_stopped() { echo waited >> \"\$REPO/mono.reads\"; return 0; }
app_stop sim
echo \"RC=\$?\"" 2>&1)"
decoy_stop "$WIDEN_PID" "/nonexistent/NDT-TEST-FIXTURE/simulation_platform_manager"
CLK="$FIX/.test_run/apps/sim.window.clock"
clk() { sed -n "s/^$1=//p" "$CLK" 2>/dev/null; }
check "  premise (app_stop): the stop is verified, rc 0"  "0" "$(rc_of "$OUT")"
check "  premise (app_stop): clock at 1000.0, etimes at 1000.8, the wait, then the clock at 1000.8" \
      "0 waited 1|1 1" "$(tr '\n' ' ' < "$FIX/mono.reads" | sed 's/ $//')|$(tr '\n' ' ' < "$FIX/ps.asks" | sed 's/ $//')"
check "🔴 app_stop: a rule 0.5 s before (clock - etimes) is inside its recorded window" "yes" \
      "$(awk -v s="$(clk mono_start)" 'BEGIN { print (s != "" && s + 0 <= 988.5) ? "yes" : "no: mono_start=" s }')"
check "🔴 app_stop: the window's end is read once the stop is verified" "1000.800000 1000.800000" \
      "$(clk mono_seen) $(clk mono_end)"
check "  app_stop: the record is etimes-sourced, pending, in this boot" "etimes pending boot-a" \
      "$(clk start_src) $(clk tail) $(clk boot_id)"
rm -f "$FIX/true_start" "$FIX/mono.k" "$FIX/mono.reads" "$FIX/ps.asks" "$FIX/rule_clock.json"
no_window sim; no_window te
mk_entries 300; started_ago te 600

# ==========================================================================================
section "5V. P4: 'ndt apps stop' waits for the stopped apps' last writes, then records what it saw"
# ==========================================================================================
# [Co-developed with claude code -- Adam]
# After stopping apps on P4, `ndt apps stop` reads the kernel's flow dispatcher status twice, 10 s
# apart, then the proxy's rule clock; when both are idle it rewrites each stopped app's clock
# record to tail=closed with mono_end = its clock read after the rule clock answered, otherwise to
# tail=open. Nothing here waits or reaches a port: the clock is $REPO/w.clock, which only the
# pause stub (by its argument) and the FX_*_COST of a read move; the status reads answer from
# $REPO/w.status and the rule clock from $REPO/w.proxy, one line per read, the last one repeated;
# every call is logged to $REPO/w.log; `sleep` is a stub that logs to $REPO/w.sleep, which must
# stay empty (the real pause is never reached).
cat > "$FIX/w_rc.py" <<'PY'
import json, sys
repo, spec = sys.argv[1], sys.argv[2].split()
code, val = spec[0], spec[1]
clock = float(open(repo + "/w.clock").read())
try:
    b = json.load(open(repo + "/rule_clock.json"))
except Exception:
    b = {"v": 1, "host_boot_id": "boot-a", "proxy_boot_id": "p", "boot_mono": 900.0, "switches": {}}
b["mono_now"] = clock
if val == "absent":
    b.pop("api_writes_in_flight", None)
else:
    b["api_writes_in_flight"] = json.loads(val)
for kv in spec[2:]:
    k, v = kv.split("=", 1)
    if k == "v":
        b["v"] = json.loads(v)
    elif k == "host":
        b["host_boot_id"] = v
    elif k == "mono":
        b["mono_now"] = clock + float(v)
# A write the proxy has not made yet is not in its answer.
for s in b.get("switches", {}).values():
    s["entries"] = [e for e in s.get("entries", [])
                    if (e.get("first_at") or 0) <= clock and (e.get("content_at") or 0) <= clock]
sys.stdout.write(json.dumps(b) + "\n" + code)
PY
WAIT_STUBS='
wadd() { awk -v c="$(cat "$REPO/w.clock")" -v d="$1" '"'"'BEGIN { printf "%.6f\n", c + d }'"'"' > "$REPO/w.clock.n"; mv "$REPO/w.clock.n" "$REPO/w.clock"; }
wpop() { local f="$REPO/$1" l; [[ -s "$f" ]] || return 1; l="$(head -1 "$f")"; (( $(wc -l < "$f") > 1 )) && sed -i 1d "$f"; echo "$l"; }
mono_boot_read() {
    local n; n=$(( $(cat "$REPO/w.monon" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$REPO/w.monon"
    [[ "${FX_MONO_DASH_AT:-}" == "$n" ]] && { echo "- -"; return 0; }
    echo "$(cat "$REPO/w.clocktext" 2>/dev/null || cat "$REPO/w.clock") $(cat "$REPO/w.boot" 2>/dev/null || echo boot-a)"
}
eval "wait_seam_pst() $(declare -f proc_start_ticks | tail -n +2)"
proc_start_ticks() { if [[ -f "$REPO/w.ticks" ]]; then cat "$REPO/w.ticks"; else wait_seam_pst "$@"; fi; }
eval "wait_seam_stk() $(declare -f stop_tail_key | tail -n +2)"
stop_tail_key() { wait_seam_stk "$@"; [[ -n "${FX_ON_KEY:-}" ]] && eval "$FX_ON_KEY"; return 0; }
sleep() { echo "sleep $*" >> "$REPO/w.sleep"; }
stop_wait_pause() {
    echo "pause $1" >> "$REPO/w.log"; wadd "${FX_PAUSE_ADV:-$1}"
    [[ -n "${FX_ON_PAUSE:-}" ]] && eval "$FX_ON_PAUSE"
    [[ "${FX_PAUSE_TERM:-0}" == 1 ]] && kill -TERM $$
    return "${FX_PAUSE_RC:-0}"
}
dispatch_status_read() {
    local l; l="$(wpop w.status)" || l="000 -"
    echo "status $(cat "$REPO/w.clock")" >> "$REPO/w.log"
    [[ -n "${FX_ON_STATUS:-}" ]] && eval "$FX_ON_STATUS"
    wadd "${FX_STATUS_COST:-0}"
    printf "%s\n%s" "${l#* }" "${l%% *}"
}
proxy_rule_clock() {
    local l; l="$(wpop w.proxy)" || l="200 0"
    echo "rc ${1:-default} $(cat "$REPO/w.clock")" >> "$REPO/w.log"
    [[ -n "${FX_ON_RC:-}" ]] && eval "$FX_ON_RC"
    python3 "$REPO/w_rc.py" "$REPO" "$l"
    wadd "${FX_RC_COST:-0}"
}
'
# app_stop stand-in: te and nsr stop (rc 0) and leave the records a verified stop leaves, read on
# the clock above; any other app was not running (rc 2). FX_BLIND=<app>: that stop was blind.
# FX_NOREC=<app>: that stop wrote no record (an older one may be there).
WAIT_APPSTOP='
app_stop() {
    local now; now="$(date +%s)"
    APP_SURVIVOR_BLIND=""
    case "$1" in
        te|nsr)
            if [[ "${FX_NOREC:-}" != "$1" ]]; then
                app_window_record "$1" "$(( now - 600 ))" "$now"
                app_window_clock_record "$1" "$(( now - 600 ))" \
                    "$(awk -v c="$(cat "$REPO/w.clock")" '"'"'BEGIN { printf "%.6f", c - 600 }'"'"')" etimes \
                    "$(cat "$REPO/w.boot" 2>/dev/null || echo boot-a)" "$(cat "$REPO/w.clock")"
            fi
            [[ "${FX_BLIND:-}" == "$1" ]] && APP_SURVIVOR_BLIND="log writers: a stand-in channel that could not look"
            info "stopped $1"; return 0 ;;
        *) info "$1 not running"; return 2 ;;
    esac
}'
wait_reset() {   # fresh clock at 5000, no records, a live kernel pid
    rm -f "$FIX/w.log" "$FIX/w.sleep" "$FIX/w.status" "$FIX/w.proxy" "$FIX/w.boot" "$FIX/te.at_pause" \
          "$FIX/w.clocktext" "$FIX/w.ticks" "$FIX/key.n" "$FIX/te.swapped" "$FIX/w.monon" "$FIX/w.pausen"
    echo 5000.000000 > "$FIX/w.clock"
    no_window te; no_window nsr; no_window sim
    echo "$$" > "$FIX/.test_run/pids/kernel.pid"
    mk_p4 healthy
}
wstatus() {   # one line per read: N (dispatched N), stopped, none, nojson, bool, nokey
    local x; : > "$FIX/w.status"
    for x in "$@"; do
        case "$x" in
            stopped) echo '200 {"dispatcher_running": false, "counters": {"dispatched": 0}}' ;;
            none)    echo '000 -' ;;
            nojson)  echo '200 not json' ;;
            bool)    echo '200 {"dispatcher_running": true, "counters": {"dispatched": true}}' ;;
            nokey)   echo '200 {"dispatcher_running": true, "counters": {}}' ;;
            *)       echo '200 {"dispatcher_running": true, "counters": {"dispatched": '"$x"'}}' ;;
        esac
    done >> "$FIX/w.status"
}
wproxy() { printf '%s\n' "$@" > "$FIX/w.proxy"; }   # one line per read: "<code> <in-flight> [v=|host=|mono=]"
wait_stop() {   # <apps...> -> the stop's output + RC=
    bash -c "source '$NDT' >/dev/null 2>&1
$STUBS
$P4_FREE
$WAIT_STUBS
$WAIT_APPSTOP
cmd_apps stop $*
echo \"RC=\$?\"" 2>&1
}
wclk() { sed -n "s/^$2=//p" "$FIX/.test_run/apps/$1.window.clock" 2>/dev/null; }      # <app> <key>
wtail() { echo "$(wclk "$1" tail) $(wclk "$1" mono_end)"; }                            # <app>
wpauses() { sed -n 's/^pause //p' "$FIX/w.log" 2>/dev/null | tr '\n' ' ' | sed 's/ $//'; }
wcalls() { awk '{print $1}' "$FIX/w.log" 2>/dev/null | tr '\n' ' ' | sed 's/ $//'; }
WREACHED="the stopped app's last writes have finished"
WCOULD="could not see the last writes of te finish"

# All idle. The rule clock takes 2.5 s, so ndt's clock reads 5010.0 before it and 5012.5 after.
# A write the proxy stamps at 5005.0, during the pause, is in the rule clock the report reads.
wait_reset; wstatus 7 7; wproxy "200 0"
python3 - "$FIX/rule_clock.json" <<'PY'
import json, sys
b = json.load(open(sys.argv[1]))
b["switches"]["1"]["entries"].append({"table": "MyIngress.ipv4_lpm", "priority": 0,
    "match": {"hdr.ipv4.dstAddr": {"type": "lpm", "value": "10.0.0.9", "prefix_len": 32}},
    "shown": {"priority": 0, "match": {"dl_type": 2048, "nw_dst": "10.0.0.9"}, "actions": ["OUTPUT:4"]},
    "first_at": 5005.0, "content_at": None, "writer": "api"})
json.dump(b, open(sys.argv[1], "w"))
PY
OUT="$(FX_PLANE=p4 FX_RC_COST=2.5 FX_ON_PAUSE='cp "$REPO/.test_run/apps/te.window.clock" "$REPO/te.at_pause"' wait_stop te)"
check "  premise (idle): status, the pause, status, the rule clock, then the report's rule clock" \
      "status pause status rc rc" "$(wcalls)"
check "🔴 idle: the second status read comes before the rule clock" "status pause status rc" \
      "$(wcalls | cut -d' ' -f1-4)"
check "🔴 idle: one pause, of 10 s"                         "10" "$(wpauses)"
check "🔴 idle: the real pause is never reached (sleep log empty, pause stub called)" "|10" \
      "$(cat "$FIX/w.sleep" 2>/dev/null)|$(wpauses)"
has   "  idle: the wait is announced, with its bound"     "waiting at most 35 s for the kernel and the proxy to finish the stopped apps' writes" "$OUT"
has   "🔴 idle: it says it saw the writes finish"          "$WREACHED" "$OUT"
hasnt "  idle: and not that it could not"                   "$WCOULD" "$OUT"
check "🔴 all idle: tail closed"                            "closed" "$(wclk te tail)"
check "🔴 all idle: mono_end is ndt's clock read after the rule clock answered" "5012.500000" "$(wclk te mono_end)"
check "🔴 all idle: the other six fields are byte for byte as the stop wrote them" "same 8" \
      "$( [[ "$(grep -v '^mono_end=\|^tail=' "$FIX/te.at_pause")" == "$(grep -v '^mono_end=\|^tail=' "$FIX/.test_run/apps/te.window.clock")" ]] && echo same || echo differ) $(wc -l < "$FIX/.test_run/apps/te.window.clock" | tr -d ' ')"
check "  premise (idle): before the wait the record was pending, ended at the stop" "pending 5000.000000" \
      "$(sed -n 's/^tail=//p' "$FIX/te.at_pause") $(sed -n 's/^mono_end=//p' "$FIX/te.at_pause")"
check "  idle: the wait comes before the stop's own report" "yes" \
      "$(awk -v r="$WREACHED" 'index($0, r) {s=NR} /rules-in-window/ && !w {w=NR} END {print (s && w && s < w) ? "yes" : "no"}' <<<"$OUT")"
has   "🔴 a write stamped during the wait is listed in the stop's own report" \
      'match={"dl_type": 2048, "nw_dst": "10.0.0.9"} actions=["OUTPUT:4"]  installed' "$OUT"
check "🔴 idle: the stop's exit code is unchanged (0)"     "0" "$(rc_of "$OUT")"
# End to end: a write after the closed tail is not the app's (orphans rc 0); after a pending one it
# reads UNKNOWN (rc 5).
python3 - "$FIX/rule_clock.json" <<'PY'
import json, sys
b = json.load(open(sys.argv[1]))
for e in b["switches"]["1"]["entries"]:
    if e["match"]["hdr.ipv4.dstAddr"]["value"] == "10.0.0.9":
        e["first_at"] = 5100.0
json.dump(b, open(sys.argv[1], "w"))
PY
echo 5200.000000 > "$FIX/w.clock"; rm -f "$FIX/w.proxy"
check "🔴 end to end: an API write after a closed tail is not the stopped app's (orphans rc 0)" "0" \
      "$(rc_of "$(FX_PLANE=p4 orphans_with "$P4_FREE" "$WAIT_STUBS")")"
sed -i 's/^tail=closed$/tail=pending/' "$FIX/.test_run/apps/te.window.clock"
OUT2="$(FX_PLANE=p4 orphans_with "$P4_FREE" "$WAIT_STUBS")"
check "  end to end, control: after a pending tail the same write reads UNKNOWN (orphans rc 5)" "5" "$(rc_of "$OUT2")"
has   "  end to end, control: with the reason"            "did not see the app's last writes finish" "$OUT2"

# Busy, then idle: the dispatcher moved over the first pair and not over the second.
wait_reset; wstatus 1 2 2; wproxy "200 0"
OUT="$(FX_PLANE=p4 wait_stop te)"
check "🔴 busy then idle: closed on the second attempt"   "closed 5020.000000" "$(wtail te)"
check "  busy then idle: two pauses of 10 s"               "10 10" "$(wpauses)"
has   "  busy then idle: it says it saw them finish"      "$WREACHED" "$OUT"

# The dispatcher moves over every pair: three attempts fit in 35 s, then the tail is open.
wait_reset; wstatus 1 2 3 4 5 6
OUT="$(FX_PLANE=p4 wait_stop te)"
check "🔴 dispatched moving on every pair: open"           "open 5030.000000" "$(wtail te)"
check "🔴 dispatched moving: three pauses of 10 s"         "10 10 10" "$(wpauses)"
has   "  dispatched moving: it says why"                  "$WCOULD (the kernel's flow dispatcher was still sending writes when the 35 s ran out): rules written through the API after this stop read NOT CHECKED until its next start" "$OUT"
hasnt "  dispatched moving: and not that they finished"   "$WREACHED" "$OUT"
check "🔴 dispatched moving: the stop's exit code is unchanged (0)" "0" "$(rc_of "$OUT")"

# Slow status reads (4 s each): the third attempt would end after 35 s, so it is not started.
wait_reset; wstatus 1 2 3 4 5 6
OUT="$(FX_PLANE=p4 FX_STATUS_COST=4 wait_stop te)"
check "🔴 an attempt that cannot finish inside the budget is not started" "10 10" "$(wpauses)"
check "  slow reads: open"                                 "open" "$(wclk te tail)"

# The proxy has a write in progress every time, and each rule clock read takes 6 s: it gets 15 s,
# then what is left (9 s), and no third attempt fits.
wait_reset; wstatus 7; wproxy "200 1"
OUT="$(FX_PLANE=p4 FX_RC_COST=6 wait_stop te)"
check "🔴 in flight 1 every time: open"                    "open 5032.000000" "$(wtail te)"
check "🔴 the rule clock gets what is left of the budget, at most 15 s" "15 9" \
      "$(awk '$1 == "rc" {print $2}' "$FIX/w.log" | head -2 | tr '\n' ' ' | sed 's/ $//')"
has   "  in flight: it says why"                          "(the proxy still had 1 write(s) in progress when the 35 s ran out)" "$OUT"

# An in-flight count that cannot be used: open at once, after one attempt.
for v in absent true -1 '"0"'; do
    wait_reset; wstatus 7; wproxy "200 $v"
    OUT="$(FX_PLANE=p4 wait_stop te)"
    check "🔴 in flight $v: open"                            "open|10" "$(wclk te tail)|$(wpauses)"
    has   "  in flight $v: it says why"                     "the proxy's rule clock does not say how many writes it has in progress" "$OUT"
done
# The dispatcher not running, in either read.
wait_reset; wstatus 7 stopped; wproxy "200 0"
OUT="$(FX_PLANE=p4 wait_stop te)"
check "🔴 dispatcher_running false in the second read: open" "open|10" "$(wclk te tail)|$(wpauses)"
has   "  dispatcher stopped: it says so"                  "the kernel's flow dispatcher is not running" "$OUT"
wait_reset; wstatus stopped 7; wproxy "200 0"
OUT="$(FX_PLANE=p4 wait_stop te)"
check "🔴 dispatcher_running false in the first read: open, no pause" "open|" "$(wclk te tail)|$(wpauses)"
# A status that cannot be read.
for x in none nojson bool nokey; do
    wait_reset; wstatus "$x"; wproxy "200 0"
    OUT="$(FX_PLANE=p4 wait_stop te)"
    check "🔴 status $x: open, no pause"                    "open|" "$(wclk te tail)|$(wpauses)"
done
has   "  status unreadable: it says so"                   "the kernel's flow dispatcher status could not be read" "$OUT"
# The kernel's port closed: open at once, nothing read.
wait_reset; wstatus 7 7; wproxy "200 0"
OUT="$(FX_PLANE=p4 FX_KERNEL_UP=0 wait_stop te)"
check "🔴 :8000 closed: open, no pause and no read"        "open|" "$(wclk te tail)|$(wcalls)"
has   "  :8000 closed: it says why"                       "$WCOULD (the kernel is not up (:8000 closed))" "$OUT"
# Kernel identity: equal counts across a changed pid, or the same pid with another start time; and a pid
# file that is missing, names a process that has ended, or holds no pid.
wait_reset; wstatus 7 7; wproxy "200 0"
OUT="$(FX_PLANE=p4 FX_ON_STATUS='(( $(grep -c ^status "$REPO/w.log") == 2 )) && echo $$ > "$REPO/.test_run/pids/kernel.pid"' wait_stop te)"
check "🔴 equal counts across a changed kernel pid: open" "open" "$(wclk te tail)"
has   "  changed kernel pid: it says so"                  "the kernel's process changed or ended during the wait" "$OUT"
wait_reset; wstatus 7 7; wproxy "200 0"; rm -f "$FIX/.test_run/pids/kernel.pid"
OUT="$(FX_PLANE=p4 wait_stop te)"
check "🔴 no kernel pid file: open, no pause"              "open|" "$(wclk te tail)|$(wpauses)"
true & DEADPID=$!; wait "$DEADPID"
for content in "$DEADPID" "not-a-pid"; do
    wait_reset; wstatus 7 7; wproxy "200 0"; echo "$content" > "$FIX/.test_run/pids/kernel.pid"
    OUT="$(FX_PLANE=p4 wait_stop te)"
    check "🔴 a kernel pid file naming ${content/$DEADPID/a process that has ended}: open, no pause" "open|" \
          "$(wclk te tail)|$(wpauses)"
done
wait_reset; wstatus 7 7; wproxy "200 0"
OUT="$(FX_PLANE=p4 FX_ON_STATUS='(( $(grep -c ^status "$REPO/w.log") == 2 )) && echo 12345 > "$REPO/w.ticks"' wait_stop te)"
check "🔴 the same kernel pid with another start time: open" "open" "$(wclk te tail)"
has   "  another start time: it says so"                 "the kernel's process changed or ended during the wait" "$OUT"
# The gap is measured: a pause that returns early, or fails, ends the wait open, before the rule clock.
for how in "FX_PAUSE_ADV=4" "FX_PAUSE_RC=1"; do
    wait_reset; wstatus 7 7; wproxy "200 0"
    OUT="$(export "$how"; FX_PLANE=p4 wait_stop te)"
    check "🔴 a pause cut short ($how): open, and no rule clock read in the wait" "open|" \
          "$(wclk te tail)|$(awk '$1 == "rc" && $2 != "default"' "$FIX/w.log")"
    has   "  a pause cut short ($how): it says so"         "the pause between two reads was cut short" "$OUT"
done
# A clock reading around the pause that is not a number: open (read as 0, it would pass the gap test).
# The reading just before the pause is the one the pause stub sees counted.
wait_reset; wstatus 7 7; wproxy "200 0"
OUT="$(FX_PLANE=p4 FX_ON_PAUSE='cp "$REPO/w.monon" "$REPO/w.pausen"' wait_stop te)"
PAUSEN="$(cat "$FIX/w.pausen" 2>/dev/null)"
check "  premise (clock): the idle stop closes, and the reading before the pause is counted" "closed yes" \
      "$(wclk te tail) $([[ "$PAUSEN" =~ ^[0-9]+$ ]] && echo yes || echo no)"
for at in before after; do
    wait_reset; wstatus 7 7; wproxy "200 0"
    OUT="$(FX_PLANE=p4 FX_MONO_DASH_AT="$(( PAUSEN + $([[ $at == after ]] && echo 1 || echo 0) ))" wait_stop te)"
    check "🔴 a clock reading $at the pause that is not a number: open, no rule clock read in the wait" "open|" \
          "$(wclk te tail)|$(awk '$1 == "rc" && $2 != "default"' "$FIX/w.log")"
    has   "  a clock reading $at the pause that is not a number: it says so" "ndt could not read its own clock" "$OUT"
done
# Closed needs its end: a clock reading python accepts and ndt's own check does not.
wait_reset; wstatus 7 7; wproxy "200 0"
OUT="$(FX_PLANE=p4 FX_ON_RC='echo 1e4 > "$REPO/w.clocktext"' wait_stop te)"
check "🔴 an end that is not ndt's clock reading: open"   "open" "$(wclk te tail)"
has   "  an unreadable end: it says so"                   "ndt could not read its own clock" "$OUT"
# The record rewritten is the record checked: replaced between the key check and the rewrite.
wait_reset; wstatus 7 7; wproxy "200 0"
OUT="$(FX_PLANE=p4 FX_ON_KEY='if [[ "$1" == */te.window.clock ]]; then n=$(( $(cat "$REPO/key.n" 2>/dev/null || echo 0) + 1 )); echo $n > "$REPO/key.n"; (( n == 2 )) && sed -i "s/^mono_seen=.*/mono_seen=5000.500000/" "$1" && cp "$1" "$REPO/te.swapped"; fi' wait_stop te)"
check "  premise (swap): the record was replaced at the rewrite's key check" "2" "$(cat "$FIX/key.n" 2>/dev/null)"
check "🔴 a record replaced between the key check and the rewrite is left byte for byte" "same" \
      "$(cmp -s "$FIX/te.swapped" "$FIX/.test_run/apps/te.window.clock" && echo same || echo changed)"
has   "  replaced at the rewrite: it says so"             "the clock record of te could not be rewritten, or changed during the wait" "$OUT"
check "  replaced at the rewrite: no file is left beside it" "" \
      "$(ls "$FIX/.test_run/apps/" | grep -v '\.window$\|\.window\.clock$')"
# A rule-clock limit below 1 s never reaches curl (curl reads --max-time 0 as no limit).
LIMIT_OUT="$(bash -c "source '$NDT' >/dev/null 2>&1
curl() { echo \"curl \$*\" >> '$FIX/rule_clock_limit.curl'; return 7; }
for l in 0 00 -1 1.5 x; do r=\"\$(proxy_rule_clock \$l)\"; printf '%s=%s ' \"\$l\" \"\${r//\$'\\n'/}\"; done
proxy_rule_clock 2 >/dev/null" 2>&1)"
check "🔴 a rule-clock limit below 1 s or not whole is no answer" "0=000 00=000 -1=000 1.5=000 x=000" "$(sed 's/ $//' <<<"$LIMIT_OUT")"
check "🔴 and never reaches curl; a limit of 2 does"      "1 --max-time 2" \
      "$(wc -l < "$FIX/rule_clock_limit.curl" | tr -d ' ') $(grep -o -- '--max-time [0-9]*' "$FIX/rule_clock_limit.curl")"
rm -f "$FIX/rule_clock_limit.curl"
# The rule clock unusable (rule 3 of the report): open at once.
for spec in "503 0|answered HTTP 503" "200 0 v=2|of a version ndt does not read" \
            "200 0 host=boot-b|the proxy is not on this host in this boot" \
            "200 0 mono=+5|the proxy's clock does not agree with ndt's" \
            "200 0 mono=-5|the proxy's clock does not agree with ndt's"; do
    wait_reset; wstatus 7 7; wproxy "${spec%%|*}"
    OUT="$(FX_PLANE=p4 wait_stop te)"
    check "🔴 rule clock ${spec%%|*}: open"                 "open" "$(wclk te tail)"
    has   "  rule clock ${spec%%|*}: it says why"           "${spec#*|}" "$OUT"
done
wait_reset; wstatus 7 7; wproxy "200 0 host=boot-b"
OUT="$(FX_PLANE=p4 wait_stop te)"
check "🔴 rule clock from another boot: open"              "open" "$(wclk te tail)"
wait_reset; wstatus 7 7; wproxy "200 0"
OUT="$(FX_PLANE=p4 FX_ON_RC='echo - > "$REPO/w.boot"' wait_stop te)"
check "🔴 ndt's boot id unreadable at the rule clock: open" "open" "$(wclk te tail)"
has   "  boot id unreadable: it says so"                  "ndt could not read this host's boot id" "$OUT"
# A blind stop: te's channel could not look, nsr's could. The wait saw both idle.
wait_reset; wstatus 7 7; wproxy "200 0"
OUT="$(FX_PLANE=p4 FX_BLIND=te wait_stop nsr te)"
check "🔴 a blind stop: its tail is open"                  "open closed" "$(wclk te tail) $(wclk nsr tail)"
has   "  a blind stop: the others' writes are said to have finished" "the last writes of nsr have finished" "$OUT"
has   "  a blind stop: and why te's are not"              "could not tell that te had stopped writing (not every channel could look for its processes): rules written through the API after this stop read NOT CHECKED until its next start" "$OUT"

# Only this stop's own pending records are rewritten.
old_record() {   # <app> <mono_seen> -- a pending record of an earlier stop, in this boot
    local now; now="$(date +%s)"
    mkdir -p "$FIX/.test_run/apps"
    printf 'start=%s\nend=%s\nby=fixture\n' "$(( now - 900 ))" "$(( now - 800 ))" > "$FIX/.test_run/apps/$1.window"
    printf 'wall_start=%s\nwall_end=%s\nstart_src=etimes\nmono_start=%s\nmono_seen=%s\nmono_end=%s\ntail=pending\nboot_id=boot-a\n' \
        "$(( now - 900 ))" "$(( now - 800 ))" 4000.000000 "$2" "$2" > "$FIX/.test_run/apps/$1.window.clock"
}
wait_reset; old_record sim 4100.000000; cp "$FIX/.test_run/apps/sim.window.clock" "$FIX/sim.before"
wstatus 7 7; wproxy "200 0"
OUT="$(FX_PLANE=p4 wait_stop te sim)"
check "  premise (te sim): te's record is closed"          "closed" "$(wclk te tail)"
check "🔴 an app that was not running keeps its old pending record" "same" \
      "$(cmp -s "$FIX/sim.before" "$FIX/.test_run/apps/sim.window.clock" && echo same || echo changed)"
wait_reset; old_record te 4990.000000; cp "$FIX/.test_run/apps/te.window.clock" "$FIX/te.before"
wstatus 7 7; wproxy "200 0"
OUT="$(FX_PLANE=p4 FX_NOREC=te wait_stop te nsr)"
check "  premise (older record): nsr's record is closed"   "closed" "$(wclk nsr tail)"
check "🔴 an older pending record of an app whose stop wrote none is left as it is" "same" \
      "$(cmp -s "$FIX/te.before" "$FIX/.test_run/apps/te.window.clock" && echo same || echo changed)"
wait_reset; wstatus 7 7; wproxy "200 0"
OUT="$(FX_PLANE=p4 FX_ON_PAUSE='sed -i "s/^mono_seen=.*/mono_seen=5000.500000/" "$REPO/.test_run/apps/te.window.clock"' wait_stop te)"
check "🔴 a record replaced during the wait is left as it is" "pending 5000.000000 5000.500000" \
      "$(wtail te) $(wclk te mono_seen)"
has   "  a record replaced during the wait: it says so"   "the clock record of te could not be rewritten, or changed during the wait, so it was left as it is" "$OUT"
# The same record whose tail another stop's wait rewrote meanwhile (same mono_seen, wall pair and boot):
# only the first key check sees it, since awk would write this stop's tail over it.
wait_reset; wstatus 7 7; wproxy "200 0"
OUT="$(FX_PLANE=p4 FX_ON_PAUSE='sed -i -e "s/^tail=.*/tail=open/" -e "s/^mono_end=.*/mono_end=5003.000000/" "$REPO/.test_run/apps/te.window.clock"; cp "$REPO/.test_run/apps/te.window.clock" "$REPO/te.swapped"' wait_stop te)"
check "🔴 a record whose tail was rewritten during the wait is left byte for byte" "same open" \
      "$(cmp -s "$FIX/te.swapped" "$FIX/.test_run/apps/te.window.clock" && echo same || echo changed) $(wclk te tail)"
wait_reset; wstatus 7 7; wproxy "200 0"
OUT="$(FX_PLANE=p4 FX_ON_PAUSE='rm -f "$REPO/.test_run/apps/te.window.clock"' wait_stop te)"
check "🔴 a record removed during the wait is not recreated" "absent" \
      "$([[ -e "$FIX/.test_run/apps/te.window.clock" ]] && echo there || echo absent)"
check "  and no file is left beside it"                    "" \
      "$(ls "$FIX/.test_run/apps/" | grep -v '\.window$\|\.window\.clock$')"
# Interrupted: TERM during the pause leaves the record as the stop wrote it.
wait_reset; wstatus 7 7; wproxy "200 0"
OUT="$(FX_PLANE=p4 FX_PAUSE_TERM=1 wait_stop te nsr)"
check "  premise (TERM): the stop ended in the pause"     "status pause" "$(wcalls)"
check "🔴 TERM during the pause: every record stays pending" "pending 5000.000000 pending 5000.000000" \
      "$(wtail te) $(wtail nsr)"

# Off P4, and when nothing was stopped: no wait, no line, the record as the stop wrote it.
for plane in ovs none; do
    wait_reset; wstatus 7 7; wproxy "200 0"
    OUT="$(FX_PLANE=$plane wait_stop te)"
    check "🔴 $plane: no wait (no read, no pause, no line)" "|no" \
          "$(wcalls)|$(grep -q 'waiting at most\|last writes' <<<"$OUT" && echo yes || echo no)"
    check "  $plane: the record stays pending"             "pending 5000.000000" "$(wtail te)"
done
wait_reset; old_record sim 4100.000000; wstatus 7 7; wproxy "200 0"
OUT="$(FX_PLANE=p4 wait_stop sim)"
check "🔴 nothing stopped: no wait"                         "0|no|2" \
      "$(grep -c '^status\|^pause' "$FIX/w.log" 2>/dev/null || true)|$(grep -q 'waiting at most' <<<"$OUT" && echo yes || echo no)|$(rc_of "$OUT")"
# The numbers the help gives are the constants.
HELPTXT="$(bash "$NDT" help 2>&1 | tr '\n' ' ' | tr -s ' ')"
check "  the constants: 35 s in all, 10 s between reads, 3 s per status read" "35 10 3" \
      "$(bash -c "source '$NDT' >/dev/null 2>&1; echo \$STOP_WAIT_BUDGET \$STOP_WAIT_GAP \$DISPATCH_STATUS_MAX_TIME")"
has   "  the help gives the bound"                         "it waits at most 35 s" "$HELPTXT"
has   "  and the gap"                                      "takes at least 10 s longer" "$HELPTXT"
check "  the real pause was never reached in this section" "" "$(cat "$FIX/w.sleep" 2>/dev/null)"
no_window te; no_window nsr; no_window sim
rm -f "$FIX/.test_run/pids/kernel.pid" "$FIX/rule_clock.json" "$FIX/w.clock" "$FIX/w.log" "$FIX/w.status" \
      "$FIX/w.proxy" "$FIX/w.boot" "$FIX/te.at_pause" "$FIX/te.before" "$FIX/sim.before" "$FIX/w.clocktext" \
      "$FIX/w.ticks" "$FIX/key.n" "$FIX/te.swapped" "$FIX/w.monon" "$FIX/w.pausen"
mk_entries 300; started_ago te 600

# [Co-developed with claude code -- Adam]
# The guard: no case above reached a port. Every curl the suite's stubs did not replace is here.
check "🔴 no case in this suite reached a port (curl guard log is empty)" "" \
      "$(cat "$FIX/curl_guard.log" 2>/dev/null)"

# --- done ---------------------------------------------------------------------------------
printf '\nRan %d checks, %d failed\n' "$((PASS+FAIL))" "$FAIL"
[[ "$FAIL" -eq 0 ]] || exit 1
exit 0
