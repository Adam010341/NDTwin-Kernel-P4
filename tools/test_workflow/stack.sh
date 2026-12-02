#!/usr/bin/env bash
#
# Bring the NDTwin stack up and down in the right order, and wait for it to converge.
#
# Why this exists: the components have a strict dependency order, and starting the next
# one too early produces failures that look like bugs. Step 3 -> 4 in particular MUST
# wait -- a lot of "it looks broken" is really "the topology has not converged yet".
#
#   1. control plane   Ryu (OVS) or the P4 proxy agent (P4)
#   2. data plane      Mininet topology
#   3. kernel          ndtwin_kernel
#   4. readers         Visualizer / NSR / Web-GUI
#   5. traffic         NTG
#   6. apps            Energy-Saving / Traffic-Engineering  (these change the network)
#
# This script covers steps 1-3 plus convergence, because those are the ones that must be
# scripted to be reproducible. Steps 4-6 are launched per test scenario.
#
# Mininet needs root, so `up` re-execs the topology under sudo. Everything else runs as
# the invoking user.
#
# Usage:
#   ./stack.sh up ovs           # Ryu   + OVS Mininet   + kernel
#   ./stack.sh up p4            # proxy + bmv2 Mininet  + kernel
#   ./stack.sh wait             # block until the kernel reports a converged topology
#   ./stack.sh status
#   ./stack.sh down
#   ./stack.sh logs
#
# [Co-developed with claude code -- Adam]

set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=components.env
source "$HERE/components.env"
# The ports that block a bring-up, with owner and consequence per row. Same table `ndt` reads
# -- the point of it being a file. [Co-developed with claude code -- Adam]
# shellcheck source=ports.sh
source "$HERE/ports.sh"

if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
    R=$'\033[31m'; G=$'\033[32m'; Y=$'\033[33m'; D=$'\033[2m'; N=$'\033[0m'
else
    R=''; G=''; Y=''; D=''; N=''
fi

mkdir -p "$LOG_DIR" "$PID_DIR"
MODE_FILE="$RUN_DIR/mode"

info() { echo "${D}$*${N}"; }

# The mininet: bash tags, one per host/switch shell. A seam so the wedge guard is testable:
# tests override this to simulate a live or absent Mininet.
#
# [Co-developed with claude code -- Adam]
# 🔴 2026-09-11. This was `ps -eo args | awk '$NF ~ /^mininet:/{c++}'`,
# and the problem is where the pattern LIVES, not the arithmetic: it travels as that awk's own
# argv -- and as the argv of the shell that invoked it -- so it is in the process table for the
# duration of the count. Measured 2026-09-11 on this machine: a substring reader of `ps -eo args=`
# counted 4 `mininet:` with that awk running and 3 without. This function's own last-field rule
# happens not to count those lines (awk's last field is `c+0}`), and "happens not to" is not a
# property to build a fabric-liveness check on: twin_audit.py:153 reads the same signal, the
# wedge guard below branches on this number, and `mn -c` SIGKILLs anything whose command line
# carries the tag. The reading is unchanged (LAST argv field, prefix `mininet:`); it is now done
# in this shell, which puts nothing new in the table.
#
# There is no pidfile to read instead: Mininet is started by hand in another terminal (see
# prompt_for_mininet below), so nothing here ever recorded its pids. The process table is the
# only channel there is, and what this removes is the instrument's own footprint in it.
#
# Split in two for the reason run_layers.sh's fabric_hosts_in gives: the counting is then
# testable against a captured `ps` shape, without a fabric. The tag is assembled at run time
# for the `mn -c` reason above.
mininet_procs_in() {
    local tag="mininet" n=0 line last
    tag="${tag}:"
    while read -r line; do
        last="${line##* }"
        [[ "$last" == "$tag"* ]] && n=$(( n + 1 ))
    done
    echo "$n"
}
count_mininet_procs() { mininet_procs_in < <(ps -eo args= 2>/dev/null); }
ok()   { echo "${G}$*${N}"; }
warn() { echo "${Y}$*${N}"; }
err()  { echo "${R}$*${N}" >&2; }
# relay_warn <text> -- warn(), for a line `ndt up` must pass on to its user. `ndt up` shows only the
# lines of this script's output it recognises, and it sets STACK_RELAY_TAG to a marker this line
# then starts with, so it recognises the line by the marker and not by its wording. Run by hand,
# the marker is empty and the line is exactly warn's. [Co-developed with claude code -- Adam]
relay_warn() { warn "${STACK_RELAY_TAG:-}$*"; }

# prompt_for_mininet <script> -- Mininet needs root and drops into an interactive CLI, so it
# cannot be started from here; ask the operator to run it in another terminal.
prompt_for_mininet() {
    local script="$1"
    if [[ ! -f "$script" ]]; then err "  topology script missing: $script"; return 1; fi
    warn "  Mininet is interactive (it drops into a CLI) and needs root."
    warn "  Start it in a separate terminal:"
    echo
    echo "      sudo python3 $script"
    echo
    read -r -p "  Press Enter once Mininet is up (or Ctrl-C to abort)... " _ || true
}

# countdown <seconds> <what> -- a visible wait, so it does not look like a hang.
countdown() {
    local left="${1:-}" what="$2"
    # Must be a plain integer. `sleep` accepts suffixes and decimals ("60s", "0.5") but bash
    # arithmetic does not, and (( left > 0 )) on such a value fails the *condition* rather than
    # the script -- the loop body never runs, "done" prints, and 0 is returned. That silently
    # skips the whole wait and reports success, which is the failure this wait exists to prevent.
    if [[ ! "$left" =~ ^[0-9]+$ ]]; then
        err "  invalid wait value: '${left}' (want a plain integer number of seconds)"
        return 1
    fi
    if (( left == 0 )); then
        info "  $what: skipped (wait set to 0)"
        return 0
    fi
    # No \r animation when redirected: it just clutters a log file. Matches the [[ -t 1 ]]
    # colour detection above.
    if [[ ! -t 1 ]]; then
        info "  $what (${left}s)"
        sleep "$left"
        return 0
    fi
    while (( left > 0 )); do
        printf '\r  %s: %3ds remaining ' "$what" "$left"
        sleep 1
        left=$(( left - 1 ))
    done
    # Pad over the longest transient suffix (": NNNs remaining ") so none of it is left behind.
    printf '\r  %s: done%*s\n' "$what" 20 ''
}

# --- convergence ------------------------------------------------------------------

# expected_counts <mode> <topo>  ->  "<a> <b>" on stdout
# What the control plane must report once discovery has finished, derived from the topology
# file rather than hardcoded. The path goes in as argv, never interpolated into the source.
expected_counts() {
    local mode="$1" topo="$2"
    python3 -c '
import json, sys
mode, path = sys.argv[1], sys.argv[2]
t = json.load(open(path))
switches = {n["dpid"] for n in t["nodes"] if n.get("vertex_type") == 0}
if mode == "ovs":
    # Ryu reports inter-switch links only, one entry per direction. Host links never appear,
    # and neither do the dpid-0 placeholder endpoints hosts carry.
    links = sum(1 for e in t["edges"]
                if e["src_dpid"] in switches and e["dst_dpid"] in switches
                and e["src_dpid"] and e["dst_dpid"])
    print(len(switches), links)
else:
    # [Co-developed with claude code -- Adam]
    # all_destination_paths is a LIST OF PATHS, one per ordered host pair -- not a map keyed by
    # node. This used to expect len(switches) + hosts, which is a different quantity entirely
    # (14 vs 12 on the 10-switch/4-host topology), so the gate could never be satisfied and
    # every P4 start burned the whole timeout before proceeding with a warning.
    hosts = sum(1 for n in t["nodes"] if n.get("vertex_type") == 1)
    print(hosts * (hosts - 1) if hosts > 1 else 0, 0)
' "$mode" "$topo" 2>/dev/null
}

# observed_counts <mode>  ->  "<a> <b>" on stdout, empty if the control plane cannot be read
observed_counts() {
    local mode="$1"
    if [[ "$mode" == "ovs" ]]; then
        local sw links
        sw="$(curl -s --max-time 3 "$RYU_URL/v1.0/topology/switches" \
              | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))' 2>/dev/null)"
        links="$(curl -s --max-time 3 "$RYU_URL/v1.0/topology/links" \
                 | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))' 2>/dev/null)"
        [[ -n "$sw" && -n "$links" ]] && echo "$sw $links"
    else
        # [Co-developed with claude code -- Adam]
        # Count the paths inside the envelope. `len()` on the whole response counted the
        # envelope's own keys -- {"status": ..., "all_destination_paths": [...]} -- and so
        # reported a constant 2 no matter how discovery was going.
        local paths
        paths="$(curl -s --max-time 3 "$P4_PROXY_URL/ryu_server/all_destination_paths" \
                 | python3 -c 'import json,sys
d = json.load(sys.stdin)
print(len(d["all_destination_paths"] if isinstance(d, dict) else d))' 2>/dev/null)"
        [[ -n "$paths" ]] && echo "$paths 0"
    fi
}

# paths_installed <mode>  ->  0 when the controller has installed all-destination paths
#
# The milestone the user manual actually names ("you will see the 'all-destination paths
# installed' message"), and a different, much later event than LLDP link discovery:
#
#   intelligent_router.py  load_static_topology: _await_host_discovery(), up to NDTWIN_RYU_SETTLE_S s
#   intelligent_router.py  then install_all_pair_paths(...)   <- fills all_destination_paths
#
# That wait was a hard-coded 60s until 2026-08-21; it is now NDTWIN_RYU_SETTLE_S, default 40 s.
# Either way it dominates OVS start-up while link discovery finishes in a couple of seconds, so
# gating on the link counts alone releases the kernel early -- by ~58s then, ~38s now. The gap
# shrank but did not close, which is why both conditions below are still required.
# `all_destination_paths` starts as [] in the Ryu app's __init__ and is only assigned in
# install_all_pair_paths, so a non-empty list is a direct signal that needs no log scraping.
#
# P4 mode needs no separate check here: observed_counts already counts the proxy's installed
# destination paths, so that count *is* this milestone. (An earlier version of this comment
# claimed P4 was correct while observed_counts was in fact counting the response envelope's two
# keys -- see the note there. The claim is true now; it was not then.)
paths_installed() {
    local mode="$1"
    [[ "$mode" != "ovs" ]] && return 0
    local n
    n="$(curl -s --max-time 3 "$RYU_URL/ryu_server/all_destination_paths" \
         | python3 -c 'import json,sys; print(len(json.load(sys.stdin)["all_destination_paths"]))' \
         2>/dev/null)"
    [[ -n "$n" && "$n" -gt 0 ]]
}

# proxy_skipped_steps -> the fabric-wide control-plane steps the P4 proxy says it did not run,
# comma-joined; empty when it has not said.
#
# [Co-developed with claude code -- Adam]
# 🔴 BOUNDED RE-READ, and the bound is what makes it safe. The socket on :8081 is bound and
# listening BEFORE the app can answer anything -- proxy_agent/main.py's claim_listen_socket()
# takes it ahead of Server.run, deliberately, so that a second agent cannot write to the fabric
# and only then discover the port is taken -- while uvicorn awaits the ASGI lifespan (and with it
# `startup()`, which is where `control_plane.skipped` is recorded) before it begins serving on
# that socket. So the port being open is NOT the same event as the answer being ready: a GET in
# that window connects and waits. Every answer that does arrive already carries the final list;
# what can happen is no answer at all, and five one-second attempts is the difference between
# that case falling through to the ordinary wait and it being read as "nothing was skipped".
proxy_skipped_steps() {
    local i out
    for i in 1 2 3 4 5; do
        out="$(curl -s --max-time 3 "$P4_PROXY_URL/p4/switch_state" \
               | python3 -c 'import json,sys
d = json.load(sys.stdin)
cp = d.get("control_plane")
if not isinstance(cp, dict):
    raise SystemExit(1)
skipped = cp.get("skipped")
if skipped is None:
    raise SystemExit(1)
print(",".join(sorted(str(s) for s in skipped)))' 2>/dev/null)" && { printf '%s' "$out"; return 0; }
        sleep 1
    done
    return 1
}

# await_convergence <mode> <topo> <timeout>
#
# Polls the control plane until it reports the whole topology *and* has installed the
# all-destination paths, rather than sleeping a fixed 60s, so that the kernel's first view of
# the fabric is already complete. The kernel keeps re-reading both after it starts (the topology
# at least every 30 s, the destination paths every 60 s), so a kernel started early catches up by
# itself, but until then it shows what was missing as down and has no path for those host pairs.
# [Co-developed with claude code -- Adam]
#
# Both conditions are required because they are different events with very different timings:
# link discovery is LLDP between switches (seconds), while path installation sits behind the
# Ryu app's settle (NDTWIN_RYU_SETTLE_S, default 40s). See paths_installed().
#
# Falls back to sleeping the whole timeout if the endpoint cannot be read at all: proceeding
# immediately on an unreadable control plane would reintroduce the race this replaces.
await_convergence() {
    local mode="$1" topo="$2" timeout="$3"
    # [Co-developed with claude code -- Adam]
    # 🔴 DO NOT WAIT FOR SOMETHING NOBODY IS DOING. The loop below waits for
    # the proxy to report `hosts * (hosts - 1)` destination paths, which it installs after LLDP
    # discovery -- and under an app package carrying its own P4 program, or an external control
    # plane, the proxy sends no LLDP at all and says so in `control_plane.skipped`. Measured live
    # on 2026-09-18: exercises/basic burned the whole CONVERGE_WAIT (300 s) on every bring-up and
    # then proceeded anyway, four driver rounds at 7.5 minutes each, over a fabric that was
    # forwarding the entire time. `03_app_p4runtime` did the same under `external`.
    #
    # 🔴 THE PROXY'S OWN WORD, not this script's guess from the topology or the knob. "I did not
    # look" and "I looked and found nothing" are the two answers this whole disclosure exists to
    # keep apart, and a silent proxy falls through to the wait it would have done anyway.
    if [[ "$mode" != "ovs" ]]; then
        local skipped; skipped="$(proxy_skipped_steps)"
        if [[ ",$skipped," == *,lldp_discovery,* ]]; then
            info "  link discovery: NOT WAITED -- the proxy says it sends no LLDP on this fabric (control_plane.skipped: ${skipped//,/, })"
            return 0
        fi
    fi
    local want; want="$(expected_counts "$mode" "$topo")"
    if [[ -z "$want" ]]; then
        warn "  cannot read expected counts from $topo; falling back to a fixed wait"
        countdown "$timeout" "waiting for link discovery to converge"
        return $?
    fi

    local want_a="${want% *}" want_b="${want#* }"
    if [[ "$mode" == "ovs" ]]; then
        info "  waiting for ${want_a} switches, ${want_b} links, and all-destination paths"
        info "  Ryu settles for ${NDTWIN_RYU_SETTLE_S:-$(grep -m1 -oP 'NDTWIN_RYU_SETTLE_S", "\K[0-9]+' "$RYU_APP" 2>/dev/null || echo '?')}s before installing paths (NDTWIN_RYU_SETTLE_S)"
    else
        info "  waiting for link discovery: want ${want_a} destination paths"
    fi

    local start; start=$(date +%s)
    local last="" got probed=0 paths=0
    while true; do
        got="$(observed_counts "$mode")"
        [[ -n "$got" ]] && probed=1
        # Only re-probe until it flips: installation does not un-happen, and the endpoint logs
        # a line on every request.
        (( paths == 0 )) && { paths_installed "$mode" && paths=1; }
        if [[ -n "$got" && "$got $paths" != "$last" ]]; then
            local a="${got% *}" b="${got#* }"
            if [[ "$mode" == "ovs" ]]; then
                printf '\r    switches=%s links=%s paths=%s%*s' \
                       "$a" "$b" "$( ((paths)) && echo installed || echo pending )" 10 ''
            else
                printf '\r    paths=%s%*s' "$a" 10 ''
            fi
            last="$got $paths"
        fi
        if [[ "$got" == "$want" ]] && (( paths )); then
            # Matching counts mean discovery finished; give it a moment to stop moving.
            sleep 2
            # Blank the whole line, not just return to column 0: the progress line is longer
            # than the message that replaces it, so its tail would survive as visual garbage
            # ("converged after 2s links=32").
            printf '\r%*s\r' 44 ''
            ok "  converged after $(( $(date +%s) - start ))s"
            return 0
        fi
        if (( $(date +%s) - start >= timeout )); then
            # Blank the whole line, not just return to column 0: the progress line is longer
            # than the message that replaces it, so its tail would survive as visual garbage
            # ("converged after 2s links=32").
            printf '\r%*s\r' 44 ''
            # Every line of this warning goes through relay_warn, so `ndt up` shows all of it.
            # [Co-developed with claude code -- Adam]
            if (( probed == 0 )); then
                relay_warn "  control plane never answered; slept ${timeout}s without confirming"
            else
                relay_warn "  did not converge within ${timeout}s (last: ${last:-none}, want: $want 1)"
                (( paths == 0 )) && relay_warn \
                  "  all-destination paths were never installed; check $LOG_DIR/ryu.log"
                relay_warn "  starting the kernel anyway: it keeps reading the control plane and picks"
                relay_warn "  up what is still missing within about a minute of the control plane"
                relay_warn "  reporting it"
            fi
            return 0
        fi
        sleep 2
    done
}

# --- process helpers -------------------------------------------------------------

# The command a running service was started with, recorded beside its pidfile.
#
# [Co-developed with claude code -- Adam]
# Recorded rather than read back from /proc, because /proc shows the process that ended up
# running and every service here is launched through a wrapper that execs away:
#
#     want (argv given to start_bg):  env PYTHONPATH=... bash -c "cd ... && .../python main.py"
#     /proc/<pid>/cmdline:            .../python proxy_agent/main.py
#
# Those never match, so comparing against /proc restarts every service on every `up` while
# reporting it as a changed command -- measured, first run of this check. A sidecar file
# compares like with like: the same string is written at start and read at reuse.
CMD_SUFFIX=".cmd"

recorded_cmd() { cat "$PID_DIR/$1$CMD_SUFFIX" 2>/dev/null; }

# The wrapper that records how a component ended. See supervise.sh; FIXED-ISSUES B-5.
# [Co-developed with claude code -- Adam]
SUPERVISE="$HERE/supervise.sh"

# report_exit <name> -- says how a component ended, from the file supervise.sh left behind.
# Silent when there is nothing to report, loud when the ending was an abort: an exit status that
# is only in a file nobody opens is barely more observable than no exit status at all.
#
# [Co-developed with claude code -- Adam]
# Reporting only: it changes no exit code itself. A FATAL ending is recorded in
# STACK_FATAL_ENDINGS and cmd_down fails on that; any other non-zero status is a warning, because
# 143 (SIGTERM's default action) is still how Ryu and the P4 proxy end on a normal `ndt down`.
# fatal_exit_status <wait-status> -- true when it means the process died of a FAULT.
#
# [Co-developed with claude code -- Adam]
# The line between "it was stopped" and "it crashed", drawn once so both report_exit and
# cmd_down use the same one:
#
#   132 SIGILL   134 SIGABRT   135 SIGBUS   136 SIGFPE   137 SIGKILL   139 SIGSEGV
#
# 143 (SIGTERM) is deliberately NOT here. A kernel that handles SIGTERM runs its orderly shutdown
# and ends 0, but Ryu and the P4 proxy have no handler and end 143 on every normal `ndt down`, and
# so does a kernel binary built before SIGTERM was handled (it had a handler for SIGINT only).
# Calling 143 a failure would turn those teardowns red for a defect nobody has. 130 (SIGINT) is
# out for the same reason -- it is how an operator stops a component by hand.
#
# 137 is in the list on purpose: systemd-oomd on this laptop kills builds and applications
# routinely, a killed process prints nothing about itself, and an OOM-killed kernel would
# otherwise be indistinguishable from a clean stop.
fatal_exit_status() {
    case "$1" in
        132|134|135|136|137|139) return 0 ;;
        *) return 1 ;;
    esac
}

# Set by report_exit, read by cmd_down. Names, not a count, so the message can say which.
STACK_FATAL_ENDINGS=""

# [Co-developed with claude code -- Adam]
# Which endings this run has already delivered, so sweep_orphan_exits below cannot announce one a
# second time. It is needed because report_exit removes only a FATAL record ("delivered once");
# any other record (0, 143, ...) is deliberately left for the next start_bg to clear, so the file is
# still there when the sweep walks the directory a moment later.
STACK_EXITS_REPORTED=""

report_exit() {
    # Two statements for the reason spelled out at the top of stop_one: a second assignment on a
    # `local` line cannot read the first one.
    local name="$1"
    local f="$PID_DIR/$name.exit"
    [[ -f "$f" ]] || return 0
    local status reason
    status="$(sed -n 's/^status=//p' "$f" 2>/dev/null)"
    reason="$(sed -n 's/^reason=//p' "$f" 2>/dev/null)"
    [[ -n "$status" ]] || return 0
    STACK_EXITS_REPORTED="${STACK_EXITS_REPORTED:+$STACK_EXITS_REPORTED }$name"
    if fatal_exit_status "$status"; then
        err "  🔴 $name did not stop cleanly: $reason"
        err "     evidence: $f, and the tail of $LOG_DIR/$name.log"
        STACK_FATAL_ENDINGS="${STACK_FATAL_ENDINGS:+$STACK_FATAL_ENDINGS }$name($status)"
        # Delivered once. The durable copy is the appended line in $name.exit.log, which no
        # start and no stop ever rewrites; leaving this file in place would make every later
        # `down` fail again for a crash that has already been reported and acted on.
        rm -f "$f"
    elif [[ "$status" == "0" ]]; then
        info "  $name exit status 0 ($reason)"
    else
        warn "  $name exit status $status ($reason)"
    fi
}

# When a pid started, as an epoch second. Empty if it cannot be determined.
#
# [Co-developed with claude code -- Adam]
# The one property that separates "the process we started" from "a different process that
# happens to hold the same number now": a recycled pid necessarily started AFTER we wrote the
# pidfile. comm and argv cannot do this -- every service here is launched through a wrapper
# that execs away, so what /proc shows never matches what was asked for.
#
# Field 22 of /proc/<pid>/stat is starttime in clock ticks since boot. comm (field 2) may
# contain spaces and parentheses, so everything up to the last ')' is dropped first; the
# remainder starts at field 3, which puts starttime at $20.
#
# [Co-developed with claude code -- Adam]
# 🔴 KNOWN WEAKNESS, not fixed here: btime is read NOW, and the kernel moves it with every step of
# the wall clock, while the pidfile's mtime was stamped under the clock as it was then. A forward
# step of more than the 2 s slack after a component started (an NTP correction after a laptop
# resume) makes that live, legitimate component look as if it started after its own pidfile --
# i.e. "a recycled pid". stop_one then refuses to stop it, and wait_for_port warns (it does not
# refuse; see there). A backward step hides a real recycled pid the same way.
proc_start_epoch() {
    local pid="$1" btime hz ticks
    [[ "$pid" =~ ^[0-9]+$ ]] || return 1
    btime="$(awk '/^btime /{print $2}' /proc/stat 2>/dev/null)"
    hz="$(getconf CLK_TCK 2>/dev/null)"; [[ "$hz" =~ ^[0-9]+$ ]] || hz=100
    ticks="$(sed 's/.*) //' "/proc/$pid/stat" 2>/dev/null | awk '{print $20}')"
    [[ -n "$btime" && "$ticks" =~ ^[0-9]+$ ]] || return 1
    echo $(( btime + ticks / hz ))
}

# Extra identity for services whose behaviour is decided by something that is NOT on their
# command line. Set by the caller immediately before start_bg; recorded alongside argv and
# compared with it.
#
# [Co-developed with claude code -- Adam]
# The P4 proxy takes no arguments at all: it reads host_count_override at import and builds its
# host table from that. So `ndt up` then `ndt up 4` produced two proxies whose argv were
# identical while their views of the network were not, and the second run reused a proxy that
# still believed in 128 hosts. Measured: 4-host fabric, 4-host kernel model, proxy serving 3968
# destination paths and the kernel reporting 0 of 10 switches up. Comparing argv cannot see
# this; the fingerprint can.
START_BG_IDENTITY="${START_BG_IDENTITY:-}"

# rotate_log <path> -- move it aside under its own start time, and keep the newest N.
#
# [Co-developed with claude code -- Adam]
# Two generations (.prev, .prev2) is a depth, and a depth is only ever right for a fixed number
# of restarts. On 2026-09-05 the first arm of a run produced a kernel.log that several later
# fixes were judged on; nothing copied it, and within twenty minutes it was the .prev -- one
# more `ndt up` from being gone. It was rescued by hand at 15:53. Later the same evening another
# arm wrote 151557 lines / 2.78 MB in eleven minutes, so a single rotation would have buried the
# whole load test.
#
# The second half of that finding is why it kept happening: with no up.target, `ndt status`
# advised "bring the lab up from this checkout first: ndt up <target>", and following that
# advice is what rotated the log. The instrument recommended the action that destroyed the
# evidence. That advice is fixed separately; this makes the destruction bounded rather than
# immediate.
#
# 🔴 STAMPED, not numbered. `.prev`/`.prev2` renames every generation on every restart, so a
# path written down in a report ("the failure is in kernel.log.prev") means something different
# an hour later. A start-time suffix is stable for the life of the file: cite it once and the
# citation stays true. It also makes the pruning order the era order without consulting mtime,
# which a grep, a copy or an editor can move.
#
# NDT_LOG_KEEP overrides the depth. A run that is about to produce evidence can raise it; a
# machine short of disk can lower it. It cannot be lowered to zero -- the whole point is that
# one generation was never enough.
#
# 🔴 NOTHING ELSE DELETES THESE. `ndt clean` is the teardown ASSERTION (bmv2 count, host/switch
# count, topo session, manifest, ports) and touches no file under .test_run/logs/; `ndt down
# --deep` adds only a port sweep. That was already true before this change and is left true on
# purpose: a teardown command that silently reaped the previous run's evidence would be the same
# loss with a different trigger. Pruning happens HERE, at rotation, where a new generation is being
# created to replace it -- and only ever on the stamped generations this function writes. Any
# pre-existing .prev/.prev2 is left alone rather than swept up, because deleting a file this
# scheme did not create is not this function's decision to make.
rotate_log() {
    local log="$1" keep stamp n=0 old
    keep="${NDT_LOG_KEEP:-5}"
    [[ "$keep" =~ ^[0-9]+$ ]] && (( keep >= 1 )) || keep=5
    stamp="$(date +%Y%m%d-%H%M%S)"
    # Two starts inside the same second must not overwrite each other's generation.
    while [[ -e "$log.$stamp" ]]; do n=$(( n + 1 )); stamp="$(date +%Y%m%d-%H%M%S)-$n"; done
    mv -f "$log" "$log.$stamp" || return 1
    while IFS= read -r old; do
        [[ -n "$old" ]] && rm -f "$old"
    done < <(ls -1 "$log".[0-9]* 2>/dev/null | LC_ALL=C sort -r | tail -n +$(( keep + 1 )))
    return 0
}

# start_bg <name> <logfile> <command...>
start_bg() {
    local name="$1" log="$2"; shift 2
    if is_running "$name"; then
        # [Co-developed with claude code -- Adam]
        # Reuse only what was started with the SAME command. is_running answers "a pid is
        # registered under this name and it is alive" -- not "it is the thing you are asking
        # for". It checks no mode, no topology, not even that the process is the right program.
        #
        # So switching data planes silently kept the previous plane's kernel: `ndt up ovs` then
        # `ndt up` left a kernel serving the P4 fabric with `--topology ...Mininet_10Switches`
        # and pointing at a Ryu that had already been stopped. Nothing downstream could catch
        # it either -- the OVS and P4 128-host models both declare 10 switches, 128 hosts and
        # 288 edges, so "model matches fabric" was satisfied by the wrong model.
        #
        # Comparing argv is enough to separate every case that matters here, because the
        # topology path and the mode are both on the command line.
        local want have
        want="$(printf '%s\n' "$@"; [[ -n "$START_BG_IDENTITY" ]] && printf '%s\n' "$START_BG_IDENTITY")"
        have="$(recorded_cmd "$name")"
        if [[ -n "$have" && "$have" == "$want" ]]; then
            info "  $name already running (pid $(pidfile_quote "$(cat "$PID_DIR/$name.pid")"), same command)"
            return 0
        fi
        if [[ -z "$have" ]]; then
            warn "  $name is running (pid $(pidfile_quote "$(cat "$PID_DIR/$name.pid")")) but was started before this"
            warn "    check existed, so what it is serving cannot be verified; restarting it."
        else
            warn "  $name is running (pid $(pidfile_quote "$(cat "$PID_DIR/$name.pid")")) with a DIFFERENT command;"
            warn "    restarting it, because reusing it would serve the previous run's topology."
            warn "    was:  $(printf '%s' "$have" | tr '\n' ' ')"
            warn "    want: $(printf '%s' "$want" | tr '\n' ' ')"
        fi
        stop_one "$name"
    fi
    # History, one file per era: '>' alone erased the previous era's log at every restart,
    # which is how the whole P4-era kernel.log vanished during the 2026-08-15 overnight audit
    # (the OVS restart truncated it; the era had to be reconstructed from the proxy's side).
    # Rotating keeps each file single-era and the disk bounded. [Co-developed with claude code -- Adam]
    #
    # Depth was 2 (.prev/.prev2), chosen for "restart, it recurred, restart again" -- the
    # sequence FIXED-ISSUES A-5 names and A-2's workaround produces. That is the right shape
    # for a debugging loop and the wrong one for a long run of experiments: on 2026-09-05 seven
    # `ndt up`s ran in this checkout inside three hours, and the log several fixes were
    # judged on survived only because someone copied it by hand. See rotate_log.
    if [[ -s "$log" ]]; then
        rotate_log "$log"
    fi
    # [Co-developed with claude code -- Adam]
    # FIXED-ISSUES B-5. Launched through supervise.sh so that HOW the component ended is written
    # down. Nothing here waited for these processes and nothing recorded their exit status, so a
    # component that aborted and a component that stopped cleanly left the same evidence: a pid
    # that is no longer there. The kernel had been dying of SIGABRT on every Ctrl-C shutdown, and
    # no log in this repository could have distinguished that from a clean stop.
    #
    # The recorded pid is still the supervisor -- it is the process-group leader, which is what
    # stop_one signals with `kill -TERM -$pid` and what port_owner_verdict compares pgids against,
    # so both keep working unchanged. The pid of the process actually doing the work is written
    # separately, to $name.child.pid.
    #
    # A missing supervisor is a warning, not a refusal: losing the exit status is worse than
    # nothing recorded it before, but it is much better than a stack that will not come up. The
    # warning names exactly what is lost.
    rm -f "$PID_DIR/$name.exit" "$PID_DIR/$name.child.pid"
    if [[ -x "$SUPERVISE" ]]; then
        setsid "$SUPERVISE" "$PID_DIR/$name" "$@" >"$log" 2>&1 &
    else
        warn "  $SUPERVISE is missing or not executable; starting $name unsupervised."
        warn "    Its exit status will NOT be recorded, so an abort on shutdown will look"
        warn "    exactly like a clean stop."
        setsid "$@" >"$log" 2>&1 &
    fi
    echo $! >"$PID_DIR/$name.pid"
    { printf '%s\n' "$@"; [[ -n "$START_BG_IDENTITY" ]] && printf '%s\n' "$START_BG_IDENTITY"; } \
        >"$PID_DIR/$name$CMD_SUFFIX"
    info "  started $name (pid $!) -> $log"
}

is_running() {
    local pidfile="$PID_DIR/$1.pid"
    [[ -f "$pidfile" ]] || return 1
    local pid; pid="$(cat "$pidfile")"
    [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null
}

# sweep_orphan_exits -- the endings stop_one structurally cannot report, and the registry files
# that contradict them. Reporting only; the rc it can change is STACK_FATAL_ENDINGS, through
# report_exit, exactly as stop_one does.
#
# [Co-developed with claude code -- Adam]
# 🔴 2026-09-11. stop_one opens with
# `[[ -f "$pidfile" ]] || return 0`, and report_exit sits behind that gate -- so the `.exit` of a
# component whose pidfile has gone is never read by anybody. cmd_down had a sweep of its own for
# the FATAL half, which reimplemented report_exit's fatal branch inline (two writers, one
# message, and they had already drifted: no `reason`, a different evidence line). A component
# that ended with a plain non-zero status -- `exit 7`, the shape of a bind failure -- was
# reported by neither.
#
# 🔴 AND IT CLEARS THE REGISTRY, which is the other half of the same defect: `ryu.pid` and
# `ryu.child.pid` naming a pid that is gone, next to `ryu.exit` saying how it ended (measured
# 02:52:03 and again at 02:52:27, 57 s and 81 s after the event). `.test_run/pids/` is what a
# teardown signals and
# what port_owner_verdict calls "ours", so a dead number in it is the pid-reuse fuse under both;
# `ndt status`'s own row tells the operator to "delete it or run 'ndt down'", and until now
# `ndt down` did not.
#
# 🔴 ONLY WHAT IS PROVABLY DEAD. A component whose pidfile names a LIVE process keeps every one
# of its files and its old record is not reported over it: "clear the stale ones" widening into
# "clear them" would delete the registry out from under a running stack, which is worse than the
# defect. is_running is the same predicate stop_one and cmd_status use.
#
# 🔴 The `.exit` itself is NOT removed here -- report_exit decides that, and it removes only what
# it has delivered once (a fatal ending). The non-fatal records are the run's history and
# start_bg clears them when the component next starts.
sweep_orphan_exits() {
    local f name pid gone
    for f in "$PID_DIR"/*.exit; do
        [[ -e "$f" ]] || continue
        name="$(basename "$f" .exit)"
        # Already delivered in this run, by the stop_one that stopped it.
        case " $STACK_EXITS_REPORTED " in *" $name "*) continue ;; esac
        is_running "$name" && continue
        report_exit "$name"
        # The files that name a pid which is not there. Listed, not just counted: the operator has
        # been told to look in this directory by `ndt status`, so the line has to match what they
        # would have seen there.
        gone=""
        for pid in "$name.pid" "$name.child.pid" "$name$CMD_SUFFIX"; do
            [[ -e "$PID_DIR/$pid" ]] || continue
            rm -f "$PID_DIR/$pid" && gone="${gone:+$gone }$pid"
        done
        [[ -n "$gone" ]] &&
            info "  cleared $name's stale registry files (pid gone): $gone"
    done
    return 0
}

# pidfile_quote <text> [max] -- pidfile content as it may be printed: at most <max> bytes (32),
# every byte that is not printable replaced by '?', and "..." when it was cut. A pidfile is a file
# anyone with write access to $PID_DIR can fill: an escape sequence in it would be replayed on the
# operator's terminal, and a large blob would land whole in every run log.
# [Co-developed with claude code -- Adam]
pidfile_quote() {
    local LC_ALL=C max="${2:-32}" q
    q="$(printf '%s' "$1" | head -c "$max" | tr -c '[:print:]' '?')"
    (( ${#1} > max )) && q="$q..."
    printf '%s' "$q"
}

# pidfile_vouches <pidfile> -- does this pidfile name a process this script started?
#
# [Co-developed with claude code -- Adam]
# The tests stop_one applies before it signals anything, in one place, so that port_owner_verdict
# asks the same question. They used to live inline in stop_one only, and the verdict read the same
# file with `-f` and `cat`: it followed the symlink stop_one refuses and skipped the start-time
# test, so one `down` could call a pid "a different process that reuses the number" and then, a
# few lines later, "a process this script started".
#
#   0  yes: a plain file holding a usable pid whose process (if it is alive) did not start after
#      the file was written       1  no pidfile       2  a symlink, refused
#   3  not a usable pid           4  a different process that reuses the number
#
# Sets PIDFILE_PID (what the file holds, empty for 1 and 2) and, for 4, PIDFILE_LATE (how many
# seconds after the file was written the process started). Globals rather than stdout, because
# a $(...) would drop them.
pidfile_vouches() {
    local pidfile="$1" pf_mtime p_start
    PIDFILE_PID=""
    PIDFILE_LATE=""
    [[ -f "$pidfile" ]] || return 1

    # Refuse to follow a symlink: with a predictable path an attacker could point the
    # pidfile at something else entirely.
    if [[ -L "$pidfile" ]]; then
        return 2
    fi

    PIDFILE_PID="$(cat "$pidfile")"

    # Validate before interpolating into kill. Two real hazards:
    #   * a pidfile containing "1" makes `kill -TERM -1` -- which signals EVERY process the
    #     user is allowed to signal, i.e. their whole session, not just init
    #   * anything non-numeric gets interpolated into the command as-is
    # Require a plain integer of at least 2, since 0 and 1 both have special meanings for
    # kill and no legitimate child of this script can have them.
    # [Co-developed with claude code -- Adam] No leading zero: "0123456" passed `^[0-9]+$`, its
    # /proc entry does not resolve (so the start-time test below was silently skipped), and kill
    # reads it as 123456 -- a different process group, signalled unchecked. "089" also slipped
    # past `-lt 2`, which errors on it as a bad octal number instead of answering.
    if [[ ! "$PIDFILE_PID" =~ ^[1-9][0-9]*$ ]] || [[ "$PIDFILE_PID" -lt 2 ]]; then
        return 3
    fi

    # Prove the pid is still ours before signalling it. Measured 2026-08-21: an unrelated pid
    # written into kernel.pid was killed -- and it is `kill -TERM -$pid`, the whole process
    # GROUP -- after which this reported "stopped kernel", the teardown assertion went five for
    # five, and the exit code was 0. Three wrong answers, all silent.
    #
    # A stale pidfile is not hypothetical: one survives every abnormal exit, and one survived a
    # reboot on this machine while `ndt clean` called the result clean.
    pf_mtime="$(stat -c %Y "$pidfile" 2>/dev/null)"
    p_start="$(proc_start_epoch "$PIDFILE_PID")"
    if [[ -n "$pf_mtime" && -n "$p_start" ]] && (( p_start > pf_mtime + 2 )); then
        PIDFILE_LATE=$(( p_start - pf_mtime ))
        return 4
    fi
    return 0
}

# How long stop_one waits after TERM before it sends KILL, in half-second ticks (20 = 10 s).
# Set STOP_WAIT_TICKS in the environment to change it; a value that is not a whole number of at
# least 1 is refused (stop_wait_ticks_valid) before anything is stopped.
#
# [Co-developed with claude code -- Adam]
# The kernel handles SIGTERM: it stops its subsystems one by one, logs "All subsystems stopped"
# and exits 0, and supervise.sh records that before it exits itself. The wait below covers all of
# it, because the pid polled here is the supervisor's. What bounds the kernel's part:
#   * the topology monitor, the power manager and the sFlow collector cancel their in-flight
#     control-plane requests and wake their sleeping workers (their stop() requests a StopSignal).
#     For the collector that includes its destination-path request (curl --max-time 10), which
#     used to run to its deadline against a controller that accepts and never answers, and its
#     periodic threads, which used to sleep out 1 s slices or a random 0.5-2 s; what is left is
#     its receive thread's 100 ms poll.
# Measured (Debug, VM, no fabric; no controller, or one that never answers), TERM to stop_one done:
# 1.0 to 2.1 s over 25 stops on 2026-11-08, before the collector cancelled anything; 0.55 to 0.56 s
# over 10 stops on 2026-11-09, after (stop_one polls every 0.5 s). The kernel's own shutdown is then
# up to about 0.1 s, its receive poll; those runs logged 9 to 13 ms (and 0.06 s for a TERM to the
# kernel's pid alone, 9.7 s before) because each stopped just before a poll boundary. A component
# still running at the end of the window is killed and reported as a fatal ending.
STOP_WAIT_TICKS="${STOP_WAIT_TICKS:-20}"

# stop_wait_ticks_valid -- true when STOP_WAIT_TICKS is a whole number >= 1. [Co-developed with claude code -- Adam]
stop_wait_ticks_valid() { [[ "$STOP_WAIT_TICKS" =~ ^[1-9][0-9]*$ ]]; }
stop_wait_ticks_refusal() {
    err "STOP_WAIT_TICKS='$STOP_WAIT_TICKS' is not a whole number of half-second ticks of at least 1"
    err "  (the default is 20, which is 10 s). Nothing was stopped; unset it or set e.g. STOP_WAIT_TICKS=40."
}
# stop_wait_seconds -- the window in seconds, for messages: 20 -> 10, 5 -> 2.5.
stop_wait_seconds() { echo "$(( STOP_WAIT_TICKS / 2 ))$( (( STOP_WAIT_TICKS % 2 )) && echo .5)"; }

stop_one() {
    # [Co-developed with claude code -- Adam]
    # Two statements, not one. `local name="$1" pidfile="$PID_DIR/$name.pid"` expands BOTH
    # right-hand sides before the local builtin runs, so `$name` there is whatever `name` held in
    # the CALLER, never the argument on this line. It has always worked only by coincidence: both
    # call sites happen to have a `name` in scope holding the same value (cmd_down's loop
    # variable, start_bg's local), so the wrong reading and the right one agreed. Called from
    # anywhere else it either dies under `set -u` -- which is how this was found, from a test --
    # or, with some other `name` in scope, quietly stops a DIFFERENT component while reporting
    # the one it was asked for.
    local name="$1"
    local pidfile="$PID_DIR/$name.pid"
    # The tests themselves are in pidfile_vouches, shared with port_owner_verdict; what each
    # refusal does (say so, keep or remove the file) stays here.
    local pid vrc
    pidfile_vouches "$pidfile"; vrc=$?
    pid="$PIDFILE_PID"
    case $vrc in
        1) return 0 ;;
        2)
            err "  $pidfile is a symlink; refusing to read it"
            return 1
            ;;
        3)
            err "  $pidfile does not contain a usable pid ($( [[ -n "$pid" ]] && pidfile_quote "$pid" || echo empty)); not killing anything"
            rm -f "$pidfile" "$PID_DIR/$name$CMD_SUFFIX"
            return 1
            ;;
        4)
            err "  refusing to stop $name: pid $pid started ${PIDFILE_LATE}s AFTER"
            err "    $pidfile was written, so it is a different process that reuses the number."
            err "    Leaving it alone and keeping the pidfile. It is now $(cat "/proc/$pid/comm" 2>/dev/null || echo '?')."
            err "    If the stack really is gone, delete the stale pidfile: rm $pidfile"
            return 1
            ;;
    esac

    if kill -0 "$pid" 2>/dev/null; then
        # [Co-developed with claude code -- Adam] Checked before any signal, so a bad override
        # stops nothing rather than turning the wait into zero.
        stop_wait_ticks_valid || { stop_wait_ticks_refusal; return 1; }
        local child
        child="$(cat "$PID_DIR/$name.child.pid" 2>/dev/null)"
        [[ "$child" =~ ^[0-9]+$ ]] || child="unknown"
        # Negative pid targets the whole process group (setsid above), so children die too.
        kill -TERM "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null
        for _ in $(seq 1 "$STOP_WAIT_TICKS"); do
            kill -0 "$pid" 2>/dev/null || break
            sleep 0.5
        done
        if kill -0 "$pid" 2>/dev/null; then
            # [Co-developed with claude code -- Adam]
            # A FATAL ending, not a warning. The KILL goes to the whole group, so supervise.sh
            # dies with the component and writes nothing. This script therefore appends the
            # history line itself, in supervise.sh's format: without it the last line of
            # $name.exit.log is the PREVIOUS run's ending, and that file is where cmd_down sends
            # the reader. A warning here used to let `down` end 0 over it.
            err "  🔴 $name did not stop cleanly: still running $(stop_wait_seconds) s after TERM; sending KILL"
            err "     its own shutdown did not finish; see the tail of $LOG_DIR/$name.log"
            kill -KILL "-$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null
            printf '%s\tstatus=%s\tchild=%s\t%s\n' "$(date -Is)" 137 "$child" \
                "killed by stop_one: still running $(stop_wait_seconds) s after TERM, its own shutdown unfinished" \
                >>"$PID_DIR/$name.exit.log"
            STACK_FATAL_ENDINGS="${STACK_FATAL_ENDINGS:+$STACK_FATAL_ENDINGS }$name(KILL)"
        else
            info "  stopped $name"
        fi
    fi
    # [Co-developed with claude code -- Adam]
    # FIXED-ISSUES B-5. Read after the process is gone, never before: supervise.sh writes the
    # file and then exits, so by the time the kill loop above sees the pid disappear the answer
    # is already on disk. A component that had died on its own before `down` ran is reported here
    # too -- that is the point, since nothing else would ever have said so.
    report_exit "$name"
    # .child.pid names a pid that is now dead. Removed with the pidfile so that nobody signals a
    # recycled number out of a file this script left behind. .exit is evidence and is kept; the
    # next start_bg clears it.
    rm -f "$pidfile" "$PID_DIR/$name$CMD_SUFFIX" "$PID_DIR/$name.child.pid"
}

port_open() {
    # bash /dev/tcp avoids depending on nc/ss being installed.
    (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null && exec 3>&- && return 0
    return 1
}

# port_listener_pids <port> -- pids listening on it, one per line. Empty when unknowable.
# [Co-developed with claude code -- Adam]
port_listener_pids() {
    command -v ss >/dev/null 2>&1 || return 0
    # `:PORT`, the form ss(8) documents and ports.sh uses. A bare number is accepted by the
    # iproute2 on this machine (6.1), but that is not what the man page promises.
    ss -ltnpH "( sport = :$1 )" 2>/dev/null | grep -oE 'pid=[0-9]+' | cut -d= -f2 | sort -u
}

# port_listener_description <port> -- "name (pid N)" for the log, or a plain statement when the
# owner is not visible to this user. [Co-developed with claude code -- Adam]
port_listener_description() {
    local pids; pids="$(port_listener_pids "$1")"
    if [[ -z "$pids" ]]; then
        echo "a process this user cannot see (probably root-owned)"
        return
    fi
    local out=""
    for pid in $pids; do
        local comm; comm="$(cat "/proc/$pid/comm" 2>/dev/null || echo '?')"
        out="${out:+$out, }$comm (pid $pid)"
    done
    echo "$out"
}

# port_owner_verdict <port> <component> [down|up] -> ours | stray | unknown | refused
#
# [Co-developed with claude code -- Adam]
# `ours` means the listening socket belongs to the process this script started, or to one of its
# descendants: start_bg uses setsid, so the recorded pid is the process-group leader and every child
# shares that pgid -- which is the same assumption stop_one already makes when it signals `-$pid`.
#
# And "the process this script started" is decided by pidfile_vouches, the same tests stop_one
# applies, so `ours` here is what stop_one would also call ours:
#   symlink (2)     `refused` -- stop_one will not read it, so neither does this. Callers treat it
#                   as not ours (wait_for_port fails closed on it).
#   no file (1)     `unknown`: the registry vouches for nothing.
#   no usable pid (3)  down: `unknown`. up: `unusable`, and wait_for_port fails closed on it, as on
#                   a symlink -- its liveness fallback is is_running, which accepts any content
#                   `kill -0` takes ("0", "-1", " N"), so `unknown` there adopted any holder.
#   reused number (4)  depends on the caller, which is what the third argument is for:
#     down (default)  `stray`. stop_one has just called that pid a different process, and the
#                     teardown's verdict must not contradict it in the same output.
#     up              compared like a current pidfile, as before this test was shared. The start
#                     time is not trusted to REFUSE a bring-up: proc_start_epoch is fooled by a
#                     wall-clock step, and a refusal there would leave a legitimate component that
#                     stop_one also refuses to stop -- no way down and no way up. wait_for_port
#                     says so out loud instead.
port_owner_verdict() {
    local port="$1" component="$2" mode="${3:-down}"
    local ours vrc
    pidfile_vouches "$PID_DIR/$component.pid"; vrc=$?
    case $vrc in
        0) ours="$PIDFILE_PID" ;;
        4) if [[ "$mode" == up ]]; then ours="$PIDFILE_PID"; else echo stray; return; fi ;;
        2) echo refused; return ;;
        3) if [[ "$mode" == up ]]; then echo unusable; else echo unknown; fi; return ;;
        *) echo unknown; return ;;
    esac

    local listeners; listeners="$(port_listener_pids "$port")"
    if [[ -z "$listeners" ]]; then
        echo unknown
        return
    fi

    for pid in $listeners; do
        if [[ "$pid" == "$ours" ]]; then
            echo ours
            return
        fi
        local pgid; pgid="$(ps -o pgid= -p "$pid" 2>/dev/null | tr -d ' ')"
        if [[ -n "$pgid" && "$pgid" == "$ours" ]]; then
            echo ours
            return
        fi
    done
    echo stray
}

# wait_for_port <port> <label> [timeout] [component]
#
# [Co-developed with claude code -- Adam]
# The optional 4th argument is the component we just started. Pass it, and a port that opens
# because *something else* is already listening no longer counts as success.
#
# That distinction is not theoretical. A stray kernel left running on :8000 outside this
# script's pid tracking made `up p4` report "waiting for kernel API on :8000  up" while the
# kernel it had actually started was already dead of `bind: Address already in use`. The whole
# run then measured the stray process: `stack.sh wait` reported 288 edges and 128 hosts, which
# are the OVS topology's numbers, during what was supposed to be a P4 session. Everything
# downstream of that -- the graph, the flow tables, any baseline captured -- was about the wrong
# network, and nothing said so.
wait_for_port() {
    local port="$1" label="$2" timeout="${3:-30}" component="${4:-}"
    printf '  waiting for %s on :%s ' "$label" "$port"
    for _ in $(seq 1 $((timeout * 2))); do
        if [[ -n "$component" ]] && ! is_running "$component"; then
            echo " ${R}died${N}"
            err "  $component exited while starting; :$port may be held by something else"
            err "  check $LOG_DIR/$component.log, then:  ss -ltnp | grep :$port"
            return 1
        fi
        if port_open "$port"; then
            # The port is open, but is it ours?
            #
            # [Co-developed with claude code -- Adam]
            # This used to re-test `! is_running "$component"` -- textually the same condition as the
            # check at the top of this loop, a few instructions earlier. It could therefore only fire
            # if the process died in between, and the stray-listener case it was written for sailed
            # straight through: a leftover kernel holding :8000 was reported as "up" while the kernel
            # this script started was already dead of `bind: Address already in use`. The
            # guard had never worked.
            #
            # Asking who owns the socket is the only way to answer the question the comment claims to
            # answer.
            if [[ -n "$component" ]]; then
                # [Co-developed with claude code -- Adam]
                # A pidfile older than the process it names is a recycled pid OR a clock step
                # since the component started (proc_start_epoch), and nothing here can tell which.
                # The verdict below still decides by who holds the port, as it did before the
                # start-time test was shared; this names both readings, and says what decides --
                # the holder when ss can see it, the liveness fallback when it cannot.
                if pidfile_vouches "$PID_DIR/$component.pid"; (( $? == 4 )); then
                    warn "  $PID_DIR/$component.pid is older than the process it names (pid $PIDFILE_PID"
                    warn "    started ${PIDFILE_LATE}s after the file was written): either that pid was"
                    warn "    recycled, or the clock stepped since $component started."
                    if [[ -n "$(port_listener_pids "$port")" ]]; then
                        warn "    Deciding by who holds :$port."
                    fi
                fi
                case "$(port_owner_verdict "$port" "$component" up)" in
                    ours)
                        ;;
                    refused)
                        # A symlinked pidfile: stop_one refuses to read it, and is_running (the
                        # fallback below) would follow it. Fail closed, as stop_one does. Only the
                        # link's TARGET PATH is printed, never what that file holds: the link can
                        # point at any file this user can read (a token, a key), and its content
                        # would land on the terminal and in every run log. start_bg wrote its pid
                        # through the link, so that process may still be running, and neither `down`
                        # nor a rollback will stop it (stop_one refuses the link); the target path is
                        # where the operator finds its pid.
                        echo " ${R}not ours${N}"
                        err "  $PID_DIR/$component.pid is a symlink (to $(pidfile_quote "$(readlink "$PID_DIR/$component.pid")" 256));"
                        err "    refusing to read it, so nothing says :$port is held by the $component"
                        err "    this script started. Whatever start_bg launched through it is not stopped by"
                        err "    'down' either -- check the pid in the target file and stop it by hand if it is yours."
                        return 1
                        ;;
                    unusable)
                        # No usable pid (pidfile_vouches code 3). The fallback below would ask
                        # is_running, which takes anything `kill -0` takes -- "0" (this process
                        # group), "-1" (every process), " N" -- and so adopt whatever holds the port.
                        echo " ${R}not ours${N}"
                        err "  $PID_DIR/$component.pid holds no usable pid ('$(pidfile_quote "$(cat "$PID_DIR/$component.pid" 2>/dev/null)")'),"
                        err "    so nothing says :$port is held by the $component this script started"
                        return 1
                        ;;
                    stray)
                        echo " ${R}not ours${N}"
                        err "  :$port is held by $(port_listener_description "$port"), not by the" \
                            "$component this script started"
                        err "  stop it first:  ss -ltnp | grep :$port"
                        return 1
                        ;;
                    unknown)
                        # Cannot see the owner -- no `ss`, or the socket belongs to another user
                        # (the manual instructions start the kernel with `sudo -E`). Fall back to the
                        # weaker check rather than inventing a failure, but say so, because a silent
                        # fallback here is how the original guard went unnoticed.
                        warn "  cannot tell who owns :$port; proceeding on '$component is alive'"
                        if ! is_running "$component"; then
                            echo " ${R}died${N}"
                            return 1
                        fi
                        ;;
                esac
            fi
            echo " ${G}up${N}"
            return 0
        fi
        printf '.'
        sleep 0.5
    done
    echo " ${R}timeout${N}"
    return 1
}

http_get() {
    # --fail so a 4xx/5xx is not mistaken for success.
    curl -sf --max-time 5 "$1" 2>/dev/null
}

# --- convergence -----------------------------------------------------------------

# The important one. Polls get_graph_data until every switch in the topology file is both
# up and enabled, so downstream tests never run against a half-learned graph.
cmd_wait() {
    local timeout="${1:-90}"
    local topo
    topo="$(awk '{print $2}' "$MODE_FILE" 2>/dev/null)"
    [[ -z "$topo" ]] && topo="$TOPO_OVS"

    local expected
    # The path is passed as argv, not interpolated into the source: a topology path
    # containing a quote would otherwise break the script or inject Python.
    expected="$(python3 -c '
import json, sys
t = json.load(open(sys.argv[1]))
print(sum(1 for n in t["nodes"] if n.get("vertex_type") == 0))' "$topo" 2>/dev/null)"
    [[ -z "$expected" ]] && { err "cannot read topology: $topo"; return 2; }

    echo "waiting for topology convergence (expect $expected switches up+enabled, timeout ${timeout}s)"
    local start; start=$(date +%s)
    local last=""
    while true; do
        local body; body="$(http_get "$NDT_URL/ndt/get_graph_data")"
        if [[ -n "$body" ]]; then
            local state
            state="$(printf '%s' "$body" | python3 -c "
import json,sys
try: d=json.load(sys.stdin)
except Exception: print('unparseable'); raise SystemExit
sw=[n for n in d.get('nodes',[]) if n.get('vertex_type')==0]
up=sum(1 for n in sw if n.get('is_up'))
en=sum(1 for n in sw if n.get('is_enabled'))
print(f'{len(sw)} {up} {en} {len(d.get(\"edges\",[]))}')" 2>/dev/null)"
            if [[ "$state" != "$last" ]]; then
                read -r total up en edges <<<"$state" 2>/dev/null || true
                info "  switches=$total up=$up enabled=$en edges=$edges"
                last="$state"
            fi
            read -r total up en _edges <<<"$state" 2>/dev/null || true
            if [[ "${total:-0}" == "$expected" && "${up:-0}" == "$expected" \
                  && "${en:-0}" == "$expected" ]]; then
                ok "converged after $(( $(date +%s) - start ))s"
                return 0
            fi
        fi
        if (( $(date +%s) - start > timeout )); then
            err "did not converge within ${timeout}s (last: ${last:-no response})"
            warn "in P4 mode this is expected until Phase 6: nothing calls"
            warn "/ndt/inform_switch_entered, so is_enabled stays false."
            return 1
        fi
        sleep 2
    done
}

# --- up ---------------------------------------------------------------------------

cmd_up() {
    local mode="${1:-}"
    local force="${2:-}"
    case "$mode" in
        ovs|p4) ;;
        *) err "usage: $0 up {ovs|p4} [--force]"; return 2 ;;
    esac

    # [Co-developed with claude code -- Adam]
    # Starting Ryu while a Mininet is already alive is the known /stats/flow wedge trigger:
    # the switches reconnect to the new Ryu and its flow-stats replies come back empty
    # forever (1.011 s, the ofctl DEFAULT_TIMEOUT) -- root cause unproven, no recovery short
    # of recreating the network. The OVS manual runbook's own rule was "never restart
    # Ryu alone"; the 2026-08-13 overnight round nearly walked into it via this exact
    # command. The check reads the mininet: process tags, the same signal mnexec targets.
    if [[ "$mode" == "ovs" && "$force" != "--force" ]]; then
        local mn_procs
        mn_procs="$(count_mininet_procs)"
        if [[ "$mn_procs" -gt 0 ]]; then
            err "refusing 'up ovs': a Mininet is already running ($mn_procs mininet: processes)."
            err "Starting Ryu under a live Mininet triggers the /stats/flow wedge (empty replies"
            err "forever; no recovery). Exit the Mininet CLI first, then re-run this; start"
            err "Mininet when [2/3] prompts for it. To accept the risk: $0 up ovs --force"
            return 1
        fi
    fi

    local topo script
    if [[ "$mode" == "p4" ]]; then
        topo="$TOPO_P4"; script="$P4_TOPO_SCRIPT"
    else
        topo="$TOPO_OVS"; script="$OVS_TOPO_SCRIPT"
    fi
    echo "Bringing up the $mode stack"
    echo "  topology: $topo"
    echo

    # The two modes start in *opposite* orders, because the direction of the southbound
    # connection is reversed:
    #
    #   OVS: Ryu is the server. Switches dial out to it, so Ryu has to be listening *before*
    #        Mininet starts -- that ordering is the whole requirement, not the port number.
    #        The topology passes RemoteController with no port, so Mininet probes 6653 then
    #        6633 and connects to whichever answers (mininet/node.py:1551-1565
    #        RemoteController.checkListening). ryu-manager with no --ofp-tcp-listen-port
    #        opens *both* 6653 and 6633 (the second for backward compatibility), so the
    #        no-flag invocation below lands on 6653.
    #
    #        If Ryu is not listening yet, checkListening falls through to a 6653 default
    #        (node.py:1564) and the switches dial a dead port -- and no log on either side
    #        ever names the port. That silent failure is why wait_for_port below is not
    #        optional.
    #
    #        Verified live 2026-08-21, 128-host NTG testbed_topo.py, three arms: no flag ->
    #        switches on 6653, 10/10 connected; --ofp-tcp-listen-port 6633 -> switches on
    #        6633, 10/10 connected; the website's verbatim command (with singular
    #        --observe-link) -> 6633, 10 switches / 32 links, paths installed. An earlier
    #        version of this comment claimed the 6633 flag "breaks it silently". It does not.
    #   P4:  bmv2 is the server -- simple_switch_grpc's gRPC server listens on 127.0.0.1:30051-30060 by default -- and the
    #        proxy is a gRPC *client* connecting to each one. So Mininet has to be up first, or
    #        the proxy's first real RPC gets ECONNREFUSED and uvicorn exits before opening :8081.
    #
    # Every port number named above is also a row in ports.sh, with its owner and what a
    # foreign holder costs, and cmd_down/cmd_clean/deep_sweep/preflight read those rows. This
    # comment is kept for the ORDERING argument and the 2026-08-21 three-arm measurement, which
    # no table can hold; it is no longer the only place the numbers exist. If you change a port
    # here, change the row -- a comment that describes moved behaviour sends the next reader
    # looking for something that is not there.
    #
    # Treating both as "control plane first" is what used to break P4 mode.
    if [[ "$mode" == "ovs" ]]; then
        echo "[1/3] control plane (Ryu)"
        if [[ ! -x "$RYU_MANAGER" ]]; then
            err "  ryu-manager not found: $RYU_MANAGER"; return 1
        fi
        # Fail here rather than at wait_for_port. A missing app file makes ryu-manager exit, and
        # the symptom -- :8080 never opening -- reads like a slow controller rather than like a
        # file that is not there. [Co-developed with claude code -- Adam]
        if [[ ! -f "$RYU_TOPOLOGY_APP" ]]; then
            err "  bounded topology app not found: $RYU_TOPOLOGY_APP"
            err "  (it is version-controlled at tools/ryu_apps/rest_topology_bounded.py)"; return 1
        fi
        # intelligent_router.py only serves /ryu_server/all_destination_paths. Every other Ryu
        # REST endpoint the kernel depends on comes from a stock app, and loading neither of
        # these is a silent 404 that surfaces as garbage rather than as an error:
        #
        #   rest_topology -> /v1.0/topology/{switches,hosts,links}
        #     The kernel's *pull* path for switch state. --observe-links alone only loads
        #     ryu.topology.switches, which fires the events the custom app pushes from.
        #     Without the REST app, updateSwitches() feeds the 404's HTML to json::parse,
        #     catches the throw and returns -- so the graph stays down and disabled.
        #
        #     🔴 This is $RYU_TOPOLOGY_APP -- OUR copy (tools/ryu_apps/rest_topology_bounded.py),
        #     not the stock `ryu.app.rest_topology` module, and the stock one must NOT be added
        #     back alongside it: both register the same /v1.0/topology/* routes. FIXED-ISSUES A-2
        #     -- upstream these three handlers block forever in send_request -> reply_q.get(), so
        #     a wedged ryu.topology.switches accepts the kernel's connection and never answers.
        #     The copy bounds each at 3 s and returns 503 with an empty body. See
        #     tools/ryu_apps/README.md for why both of those numbers are what they are.
        #
        #   ofctl_rest -> GET /stats/flow/<dpid>, POST /stats/flowentry/{add,modify,delete,
        #                 delete_strict}
        #     Every flow install/modify/delete and all flow-table polling. Without it the
        #     kernel logs "JSON parsing failed ... last read: '<'" once per poll per switch
        #     (it is parsing a 404 HTML page), get_switch_openflow_table_entries returns
        #     nothing usable, the Classifier stays empty so every flow's path is [], and
        #     install_flow_entry fails with "Ryu controller returned HTTP 404".
        start_bg ryu "$LOG_DIR/ryu.log" \
            bash -c "cd '$KERNEL_DIR' && '$RYU_MANAGER' --observe-links '$RYU_APP' '$RYU_TOPOLOGY_APP' ryu.app.ofctl_rest"
        wait_for_port 8080 "Ryu REST" 40 ryu || {
            err "  Ryu did not open :8080; see $LOG_DIR/ryu.log"; return 1; }

        echo "[2/3] data plane (Mininet, needs sudo)"
        prompt_for_mininet "$script" || return 1
    else
        echo "[1/3] data plane (bmv2 Mininet, needs sudo)"
        warn "  bmv2 must be listening before the proxy starts: the proxy is a gRPC client,"
        warn "  and it exits if it cannot reach the switches."
        prompt_for_mininet "$script" || return 1

        echo "[2/3] control plane (P4 proxy agent)"
        if [[ ! -x "$P4_PROXY_PY" ]]; then
            err "  P4 proxy interpreter not found: $P4_PROXY_PY"
            err "  create it: python3 -m venv p4_proxy/venv && p4_proxy/venv/bin/pip install -r p4_proxy/requirements.txt && p4_proxy/venv/bin/python p4_proxy/regen_p4runtime_pb2.py"
            return 1
        fi
        # The agent must run with p4_proxy as cwd; it resolves p4info/json relative to it.
        # The proxy's host table comes from this file, not from its argv -- see START_BG_IDENTITY.
        #
        # [Co-developed with claude code -- Adam]
        # 🔴 THE APP PACKAGE IS PART OF THE FINGERPRINT for exactly the reason the host count
        # is. Both are files the proxy reads at import, neither is on its command line, and
        # `ndt up p4 --app A` followed by `ndt up p4 --app B` produces two proxies with
        # identical argv and different fabrics -- start_bg would reuse the first. That is the
        # measured 128-vs-4 failure with a different file behind it.
        #
        # 🔴 NDTWIN_TOPO_FILE is the topology this stack is bringing up, handed to the proxy
        # explicitly. sflow_emitter.load_switch_agent_ips (sflow_emitter.py:510) and
        # topology_manager (:468) both read it and both fall back to DEFAULT_TOPO_FILE -- the
        # 4-host model -- when it is unset, so under an app package the proxy was resolving
        # sFlow agent addresses out of a model of a different network while the kernel was
        # handed the package's. The kernel attributes a sample by AgentKey{agentIP, port}, so
        # the telemetry would arrive and be attributed to nothing: no error, an empty twin.
        # On the baseline it changes nothing observable --
        # $topo IS DEFAULT_TOPO_FILE at 4 hosts, and the 4- and 128-host models declare the
        # same ten agent addresses (192.168.123.11-20), checked.
        # [Co-developed with claude code -- Adam]
        # 🔴 AND THE LISTEN ADDRESS (NDTWIN_PROXY_HOST, stripped the way the proxy strips it):
        # it comes from this shell's environment, not from argv, so two proxies started with and
        # without it have identical argv -- and `ndt up p4` after an opt-in to 0.0.0.0 would
        # otherwise reuse the wide-open one ("already running, same command"), and the reverse.
        # The field changes every proxy's recorded command once, so the first `up p4` after it
        # was added restarts a proxy that was already running; later runs reuse it as before.
        # 🔴 AND THE TELEMETRY SOURCE, for exactly the reason the app package is here
        # p4_proxy/mininet/telemetry_override is a third file the proxy reads
        # at import and that is not on its command line: `ndt up p4 --telemetry cooperative`
        # followed by `--telemetry link` produces two proxies with identical argv, one writing
        # clone sessions and registering switches for sFlow and one deliberately doing neither.
        # start_bg would reuse the first, and every link-usage number afterwards would be
        # describing a proxy nobody asked for.
        # [Co-developed with claude code -- Adam]
        # 🔴 AND THE FABRIC IT WAS STARTED OVER. NDT_FABRIC_ID is `<digest>:<nonce>` of the build
        # record the topology script wrote for the fabric that is running (`ndt up p4` exports
        # it after [1/3]). The digest is what the fabric was built from, so a package edited in
        # place changes it; the nonce is fresh per build, so a rebuilt fabric changes it even
        # when the inputs did not. Either way the proxy is restarted and re-reads its package,
        # instead of being kept over a fabric it was not started for. Empty when this script is
        # run by hand, which leaves the fingerprint as it was. The first `ndt up p4` after this
        # field was added restarts a proxy that was already running; later ones reuse it.
        START_BG_IDENTITY="hosts=$(sed -n 's/^[[:space:]]*\([0-9][0-9]*\).*/\1/p' \
            "$KERNEL_DIR/p4_proxy/mininet/host_count_override" 2>/dev/null | head -1) proxy_host=$(printf '%s' "${NDTWIN_PROXY_HOST:-}" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//') app=$(sed -n \
            '/^[[:space:]]*#/d; /^[[:space:]]*$/d; s/^[[:space:]]*//; p; q' \
            "$KERNEL_DIR/p4_proxy/mininet/app_package_override" 2>/dev/null) telemetry=$(sed -n \
            '/^[[:space:]]*#/d; /^[[:space:]]*$/d; s/^[[:space:]]*//; s/[[:space:]].*//; p; q' \
            "$KERNEL_DIR/p4_proxy/mininet/telemetry_override" 2>/dev/null) topo=$topo fabric=${NDT_FABRIC_ID:-}" \
        start_bg p4_proxy "$LOG_DIR/p4_proxy.log" \
            env PYTHONPATH="$KERNEL_DIR/p4_proxy" NDTWIN_TOPO_FILE="$topo" \
            bash -c "cd '$KERNEL_DIR/p4_proxy' && '$P4_PROXY_PY' proxy_agent/main.py"
        wait_for_port 8081 "P4 proxy agent" 30 p4_proxy || {
            err "  proxy did not open :8081; see $LOG_DIR/p4_proxy.log"
            err "  if the log shows ECONNREFUSED to :3005x, bmv2 is not running -- start it first"
            return 1; }
    fi

    # The kernel comes last, and only once the control plane has converged, so its first view is
    # complete. It keeps polling /v1.0/topology/* and the destination paths afterwards (see
    # await_convergence); its switches, hosts and links themselves come from $topo, read once at
    # startup. The user manual requires at least 60s after Mininet for LLDP discovery to
    # converge first. [Co-developed with claude code -- Adam]
    # https://ndtwin.org/docs/ndtwin-user-manual/ndtwin-kernel/operate-an-emulated-software-network/native-linux-excution-environment/
    await_convergence "$mode" "$topo" "$CONVERGE_WAIT" || return 1

    # -- 3. kernel --
    echo "[3/3] kernel"
    if [[ ! -x "$KERNEL_DIR/build/bin/ndtwin_kernel" ]]; then
        err "  kernel binary missing; run tools/test_workflow/l1_unit_tests.sh first"
        return 1
    fi
    # Both dataplanes run under mode=mininet; the topology file is what selects OVS vs bmv2.
    #
    # [Co-developed with claude code -- Adam]
    # `exec` matters: without it this bash stays alive as the kernel's parent, and every number
    # and every exit status anyone recorded for "the kernel" belonged to that shell instead. With
    # it the shell becomes the kernel, so $name.child.pid is the kernel's own pid, /proc/<pid>/comm
    # reads ndtwin_kernel, and the status supervise.sh records is the kernel's own.
    #
    # This changes the recorded command string, so the first `up` after this change restarts a
    # kernel that is already running -- start_bg's own rule, and the reason it is worth naming
    # here rather than being discovered as a surprise.
    #
    # [Co-developed with claude code -- Adam]
    # 🔴 THE KERNEL HAS A FINGERPRINT TOO. Its argv names the model by PATH, so a model edited in
    # place and brought up again looked like "the same command" and the kernel kept the topology
    # it had loaded from the old bytes. `topology_sha256` is the model's content; `fabric` is the
    # build record's `<digest>:<nonce>`. The kernel loaded its model file once, at startup; a
    # fabric rebuilt since changes `fabric`, so that kernel is restarted and loads the file
    # again. The first `up` after this
    # field was added restarts a kernel that was already running.
    START_BG_IDENTITY="topology_sha256=$(sha256sum "$topo" 2>/dev/null | cut -d' ' -f1) fabric=${NDT_FABRIC_ID:-}" \
    start_bg kernel "$LOG_DIR/kernel.log" \
        bash -c "export NDT_LAB_CLAIM_FILE='$KERNEL_DIR/.test_run/lab.claim'; cd '$KERNEL_DIR/build' && exec ./bin/ndtwin_kernel --mode mininet --topology '$topo' --no-ai"
    wait_for_port 8000 "kernel API" 40 kernel || {
        err "  kernel did not open :8000; see $LOG_DIR/kernel.log"; return 1; }

    # Recorded only now that the stack is actually up. Written up-front, a failed start left
    # the mode claiming e.g. p4 while an OVS stack was still running, so 'wait' checked
    # convergence against the wrong topology.
    echo "$mode $topo" >"$MODE_FILE"

    echo
    ok "stack up. next: $0 wait"
}

# --- status / down / logs ---------------------------------------------------------

cmd_status() {
    local mode; mode="$(cat "$MODE_FILE" 2>/dev/null || echo 'unknown')"
    echo "mode: $mode"
    echo
    printf '  %-14s %-10s %s\n' COMPONENT PROCESS ENDPOINT
    for name in ryu p4_proxy kernel; do
        local proc="-"
        is_running "$name" && proc="running"
        printf '  %-14s %-10s' "$name" "$proc"
        case "$name" in
            ryu)      port_open 8080 && echo " :8080 open" || echo " :8080 closed" ;;
            p4_proxy) port_open 8081 && echo " :8081 open" || echo " :8081 closed" ;;
            kernel)   port_open 8000 && echo " :8000 open" || echo " :8000 closed" ;;
        esac
    done
    echo
    if port_open 8000; then
        local body; body="$(http_get "$NDT_URL/ndt/get_graph_data")"
        if [[ -n "$body" ]]; then
            printf '%s' "$body" | python3 -c "
import json,sys
d=json.load(sys.stdin)
sw=[n for n in d.get('nodes',[]) if n.get('vertex_type')==0]
print('  graph: %d switches (%d up, %d enabled), %d hosts, %d edges' % (
    len(sw), sum(1 for n in sw if n.get('is_up')),
    sum(1 for n in sw if n.get('is_enabled')),
    sum(1 for n in d.get('nodes',[]) if n.get('vertex_type')==1),
    len(d.get('edges',[]))))" 2>/dev/null || echo "  graph: unparseable response"
        else
            echo "  graph: no response from get_graph_data"
        fi
    fi
}

cmd_down() {
    echo "Shutting down (reverse order)"
    # Kernel first so it stops polling a controller that is going away.
    for name in kernel p4_proxy ryu; do stop_one "$name"; done
    warn "Mininet was started manually; clean it up with:  sudo mn -c"
    rm -f "$MODE_FILE"

    # [Co-developed with claude code -- Adam]
    # stop_one only knows what this script started. A process launched by hand -- during
    # debugging, say -- survives `down` and then poisons the next `up`, because wait_for_port sees
    # an open port and reports success while the kernel it actually started is dead of
    # `bind: Address already in use`. That happened: a whole P4 session measured a stray OVS
    # kernel and reported 288 edges and 128 hosts, and nothing said so. wait_for_port now catches
    # it, but saying it here means the operator learns at teardown rather than mid-run.
    # The message used to assert "not something this script started" without checking. :8000 and
    # :8080 are two of the most commonly occupied ports on a developer machine, so an unrelated
    # listener made every `down` exit non-zero while claiming something it had not established.
    # port_owner_verdict answers it properly, using the same `ss -ltnp` the advice below names.
    #
    # The set of ports is now ports.sh's table, not three literals here. The literals were the
    # ports that are easy to name; the table is the ports that block the next bring-up, and it
    # carries the consequence of each, which is what turns a leftover into an actionable line.
    local leftovers=0 unchecked="" spec proto rowplane rowowner consequence port
    while IFS='|' read -r spec proto rowplane rowowner consequence; do
      [[ -z "$spec" ]] && continue
      for port in $(ndt_port_expand "$spec"); do
        # [Co-developed with claude code -- Adam]
        # rc 2 is "cannot tell" (ports.sh: a UDP row on a machine with no ss), and it used to fall
        # into `|| continue` with "closed", so `down` called :6343 clear without having looked.
        # Now it is named, and the closing line says the check was incomplete instead of "done".
        # It does not change the exit status: this command's non-zero means "something is still
        # listening or crashed", and `ndt down` reads it that way (a status it cannot account for
        # is blamed on the kernel/proxy/Ryu half). The machine-wide port verdict is cmd_clean's,
        # which already fails on "cannot tell". Same choice as wait_for_port's `unknown`: warn,
        # do not invent a failure.
        ndt_port_open "$port" "$proto"
        case $? in
            0) ;;
            2)
                warn "  :$port ($proto) could NOT be checked: $(ndt_port_blind_why) -- not reported clear"
                unchecked="${unchecked:+$unchecked }:$port/$proto"
                continue
                ;;
            *) continue ;;
        esac
        (( leftovers++ ))
        local owner; owner="$(ndt_port_holder "$port" "$proto")"
        # port_owner_verdict reads TCP listeners only, so a UDP row can never come back
        # `ours`. That is correct rather than convenient: :6343's holder is not in $PID_DIR
        # either, and claiming ownership we cannot establish is the shape this file's own
        # comment at cmd_down already warns about.
        err "  -> $consequence"
        case "$(port_owner_verdict "$port" kernel)$(port_owner_verdict "$port" p4_proxy)$(port_owner_verdict "$port" ryu)" in
            *ours*)
                # A component this script started is still holding the port: teardown really failed.
                # Its pidfile passes the same tests stop_one applies (pidfile_vouches), and stop_one
                # removes every pidfile it accepts -- so this one was registered after stop_one
                # ran (an `up` racing this `down`), or stop_one could not remove it.
                err "  :$port is still held by a process this script started ($owner) -- its pidfile"
                err "    is current, so it was registered while this 'down' ran, or stop_one could"
                err "    not remove it"
                ;;
            *)
                err "  :$port is still listening, held by $owner"
                err "    This script did not start it. The next 'up' would find the port open and"
                err "    measure the wrong process, so this is reported rather than ignored."
                ;;
        esac
      done
    done < <(ndt_port_rows all)
    # [Co-developed with claude code -- Adam]
    # FIXED-ISSUES B-5. A component that ended on a fatal signal fails this command and is named
    # in the failure. Until now a crash on shutdown was not merely unreported -- it was
    # unreportable, because nothing recorded an exit status at all, and `down` said "done".
    #
    # Scanned as well as accumulated: report_exit fires from stop_one, which returns early when
    # there is no pidfile, so a component that crashed and whose pidfile someone removed would
    # otherwise be missed by the very check that exists for it.
    #
    # 🔴 2026-09-11. This scan used to be written out here, inline, and it read
    # only the fatal half -- a second copy of report_exit's fatal branch, already drifted from it
    # (no `reason`, a different evidence line), with nothing at all for a component that ended
    # `exit 7`. It is now sweep_orphan_exits, one writer for both halves, and it also clears the
    # registry files that name a pid which is gone. See the block comment on it.
    sweep_orphan_exits

    if (( leftovers > 0 )); then
        # [Co-developed with claude code -- Adam]
        # 🔴 2026-09-11. The third line here used to be
        # `pgrep -ax ndtwin_kernel`, and advice printed at an operator spreads further than a
        # lookup in code: it gets pasted into shells, runbooks and other scripts by people who
        # never read this file, and `-a` prints a command line that the next reader greps. What
        # the operator actually needs is the pid HOLDING THE PORT, which the line above already
        # gives, and this registry, which says which of them this stack started.
        err "  find and stop it, or the next 'up' will report on it:"
        err "    ss -ltnp   # tcp rows;  ss -lunp   # the udp one (:6343) -- see ports.sh"
        err "    cat $PID_DIR/*.pid   # what this stack started; check each against /proc/<pid>"
        return 1
    fi

    if [[ -n "$STACK_FATAL_ENDINGS" ]]; then
        # [Co-developed with claude code -- Adam] <name>(KILL) is a component stop_one had to
        # kill after the stop window, not a crash; stop_one appends its line to .exit.log too.
        err "  teardown itself worked, but something crashed or had to be killed rather than stopping:"
        err "    $STACK_FATAL_ENDINGS"
        err "  Reported once -- the durable record is $PID_DIR/<component>.exit.log."
        return 1
    fi

    if [[ -n "$unchecked" ]]; then
        warn "done, but the port check is INCOMPLETE -- not checked: $unchecked"
        return 0
    fi
    ok "done"
}

# [Co-developed with claude code -- Adam]
# cmd_stop <name>... -- stop the named components and no others. `down` stops all three and then
# asserts that the port table is clear; a caller that started only some of them (a failed `ndt up` over a
# stack that was already running) needs to stop what it started and leave the rest, and must not be told
# the machine is dirty because a component it never touched still holds its port. So: stop_one for each
# name (its refusals carry over: a symlinked pidfile, a pidfile older than its process, a pid that is
# not a number), the sweep of the endings stop_one cannot reach, and no port check.
#
# A name that is not a component is refused, rc 2, before anything is stopped. rc 1: stop_one refused, or
# a component ended on a fatal signal; the same line `down` draws.
cmd_stop() {
    local name rc=0
    if (( $# == 0 )); then
        err "usage: stack.sh stop <name>...   (kernel, p4_proxy, ryu)"
        return 2
    fi
    for name in "$@"; do
        case "$name" in
            kernel|p4_proxy|ryu) ;;
            *) err "stop: $name is not a component this script starts (kernel, p4_proxy, ryu); nothing was stopped"
               return 2 ;;
        esac
    done
    for name in "$@"; do stop_one "$name" || rc=1; done
    sweep_orphan_exits
    if [[ -n "$STACK_FATAL_ENDINGS" ]]; then
        err "  a component the command stopped crashed or had to be killed rather than stopping: $STACK_FATAL_ENDINGS"
        rc=1
    fi
    return $rc
}

cmd_logs() {
    echo "logs in $LOG_DIR:"
    ls -1t "$LOG_DIR" 2>/dev/null | sed 's/^/  /' || echo "  (none)"
    echo
    echo "check the kernel log against the allowlist:"
    echo "  $CONTRACT_DIR/check_logs.py $LOG_DIR/kernel.log"
}

# Sourced rather than run: define the functions and stop, so they can be driven from a test.
#
# [Co-developed with claude code -- Adam]
# Added because wait_for_port's stray-listener guard shipped broken -- the "is it ours?" branch was
# textually the same condition as the liveness check a few lines above it, so it was unreachable and
# the leftover-kernel case it exists for reported success. A false PASS in this script is worse than
# a bug in the kernel, because everything downstream is then measuring the wrong network. That is
# only testable if the real function can be called.
if [[ "${BASH_SOURCE[0]}" != "${0}" ]]; then
    return 0
fi

# [Co-developed with claude code -- Adam] Before any command: up restarts components through
# stop_one too, and a refusal half-way through a teardown would be worse than one at the start.
if ! stop_wait_ticks_valid; then
    stop_wait_ticks_refusal
    exit 2
fi

case "${1:-}" in
    up)     shift; cmd_up "$@" ;;
    wait)   shift; cmd_wait "$@" ;;
    status) cmd_status ;;
    down)   cmd_down ;;
    stop)   shift; cmd_stop "$@" ;;
    logs)   cmd_logs ;;
    *)
        cat <<EOF
usage: $0 <command>

  up {ovs|p4}   bring the stack up in the order that mode requires, then the kernel
                  ovs: Ryu -> Mininet -> wait -> kernel   (switches dial out to Ryu)
                  p4:  Mininet -> proxy -> wait -> kernel  (proxy dials out to bmv2)
  wait [secs]   block until every switch is up AND enabled (default 90s)
  status        show process/port/graph state
  down          stop kernel, proxy/Ryu (Mininet needs 'sudo mn -c')
  stop <name>...  stop only the named components (kernel, p4_proxy, ryu); reads no port
  logs          list logs and show the log-check command

run artefacts: $RUN_DIR
EOF
        exit 2 ;;
esac
