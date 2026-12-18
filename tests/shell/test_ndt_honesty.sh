#!/usr/bin/env bash
#
# Does `ndt` describe the lab it is actually looking at?
#
# [Co-developed with claude code -- Adam]
#
# The subjects are the places where a reading that was NOT TAKEN used to be rendered as a
# statement of fact. Each group names the defect it pins; I-1 and I-4 were found on 2026-09-05, and later groups give their own dates.
#
# I-1, measured 3/3 on 2026-09-05 (15:46:18, 16:20:04, 17:34:09), each time within
# minutes of an OVS fabric being torn down in this very checkout:
#
#     up target
#       record         none -- no 'ndt up' has run in this checkout  (.test_run/up.target)
#     configuration
#       hosts          4   (p4_proxy/mininet/host_count_override -- P4 only; no 'ndt up' recorded here)
#       topology       setting/StaticNetworkTopologyP4_10Switches_4Hosts.json   (the P4 model ...)
#
# The checkout had run `ndt up` at least seven times that evening and every one of them was
# OVS. Both sentences are about HISTORY, and `down` had only removed a record about NOW. The
# second one also changed the PLANE: an earlier script grepped the first `setting/*.json` out of
# `ndt status` and carried the P4 model into an OVS round (an instrument error).
#
# 🔴 THREE DIRECTIONS, because "print something else" has obvious wrong answers:
#   * an implementation that always says "cleared by 'ndt down'" invents a teardown that may
#     never have happened -- group 1C is the case where there is no kernel.exit to say so;
#   * one that hard-codes the plane passes 1B and fails 1D;
#   * one that answers "unknown" to everything passes 1A-1D and fails 1E, where a record IS
#     present and the old, correct output must be unchanged.
# rc 3 and "COULD NOT CHECK" are asserted as UNCHANGED throughout: they were the honest part
# of the old behaviour, and a fix that traded them away would be a different regression.
#
# Offline and fixture-driven. REPO is redirected into a temp dir, so the record, the exit file,
# the models and the knob are all files this suite wrote; every process and privilege probe is
# stubbed. No lab, no sudo, no port, no network -- the lab was in use the night this was
# written and none of it may be touched.
#
# Env:  NDT_UNDER_TEST=<path>   (the mutation gate points this at a copy)
# Run:  bash tests/shell/test_ndt_honesty.sh
set -uo pipefail

export NO_COLOR=1
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NDT="${NDT_UNDER_TEST:-$HERE/../../tools/test_workflow/ndt}"
[[ -r "$NDT" ]] || { echo "no ndt at $NDT"; exit 2; }
# ndt sources two tables from beside itself and exits 2 when either is missing; sourced with
# output discarded that would kill this suite with no message at all.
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

FIX="$(mktemp -d "${TMPDIR:-/tmp}/ndt-honesty-XXXXXX")"
trap 'rm -rf "$FIX"' EXIT
# [Co-developed with claude code -- Adam] 🔴 THIS SUITE'S OWN sudo (2026-09-27): every sudo that
# goes through PATH is recorded and REFUSED rc 1 in sudo's own words, whatever this machine's grants
# or lab -- the ANSWERS are fixed, and nothing it runs reaches root. Not recorded, and not through
# the stub at all: the fixtures below that define a shell
# FUNCTION named sudo -- `sudo() { return 1; }` in three of them, and `sudo() { return 0; }` in the
# one that needs a granted answer -- answer their own subshell's calls and never reach PATH. Its
# PATH through ndt is not fixed either: ps, command -v, the lab ports, curl :8000 and the p4
# manifest still decide which probes it makes (tests/shell/lib_probe_stub.sh, "WHAT THE STUB
# FIXES"). The closing check fails on any call outside the allow-list, and on a sudo on PATH that
# is not this stub.
# (from this file's own directory: a suite that sources ndt first has had its HERE replaced by
# ndt's -- the first version of this line found no lib there and the stub never ran)
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib_probe_stub.sh" \
    || { echo "  FAILED   no tests/shell/lib_probe_stub.sh beside this suite"; echo "Ran 1 checks, 1 failed"; exit 1; }
probe_stub_install "$FIX" -- 'sudo ovs-vsctl list-br'
mkdir -p "$FIX/.test_run/pids" "$FIX/.test_run/logs" "$FIX/setting" "$FIX/p4_proxy/mininet"

# --- fixtures ------------------------------------------------------------------------------
mk_topo() {   # <file> <hosts> <edges>
    python3 - "$FIX/setting/$1" "$2" "$3" <<'PY'
import json, sys
p, h, e = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
nodes = [{"vertex_type": 0, "id": i} for i in range(10)]
nodes += [{"vertex_type": 1, "id": 1000 + i} for i in range(h)]
edges = [{"src": i % 10, "dst": (i + 1) % 10} for i in range(e)]
json.dump({"nodes": nodes, "edges": edges}, open(p, "w"))
PY
}
mk_topo StaticNetworkTopologyOVS_10Switches_4Hosts.json  4 40
mk_topo StaticNetworkTopologyP4_10Switches_4Hosts.json   4 40
OVS4="setting/StaticNetworkTopologyOVS_10Switches_4Hosts.json"

mk_graph() {  # <hosts> <edges>
    python3 - "$FIX/graph.json" "$1" "$2" <<'PY'
import json, sys
p, h, e = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
sw = [{"vertex_type": 0, "is_up": True, "is_enabled": True, "admin_disabled": False, "id": i}
      for i in range(10)]
sw += [{"vertex_type": 1, "id": 1000 + i} for i in range(h)]
ed = [{"is_up": True, "admin_disabled": False, "src": i % 10, "dst": (i + 1) % 10} for i in range(e)]
json.dump({"nodes": sw, "edges": ed}, open(p, "w"))
PY
}

knob() { printf '%s\n' "$1" > "$FIX/p4_proxy/mininet/host_count_override"; }

# The exit record supervise.sh leaves behind, verbatim in its field order and with a real
# kernel command line -- the `--topology` argument is the whole point, since it is the only
# thing in this file that names a plane.
kexit() {   # <plane> [at]
    local plane="$1" at="${2:-2026-09-05T15:45:07+08:00}" model
    case "$plane" in
        ovs)  model="$FIX/setting/StaticNetworkTopologyOVS_10Switches_4Hosts.json" ;;
        p4)   model="$FIX/setting/StaticNetworkTopologyP4_10Switches_4Hosts.json" ;;
        none) model="" ;;
    esac
    { echo "status=0"
      echo "signal=none"
      echo "child_pid=12345"
      echo "supervisor_pid=12344"
      echo "at=$at"
      if [[ -n "$model" ]]; then
          echo "command=bash -c cd '$FIX/build' && exec ./bin/ndtwin_kernel --mode mininet --topology '$model' --no-ai"
      else
          echo "command=bash -c cd '$FIX/build' && exec ./bin/ndtwin_kernel --mode physical --no-ai"
      fi
      echo "reason=stopped on request"
    } > "$FIX/.test_run/pids/kernel.exit"
}
no_kexit() { rm -f "$FIX/.test_run/pids/kernel.exit"; }

record() {    # <plane> <hosts> <topology-relative-path>
    local plane="$1" h="$2" topo="$3" sum counts
    counts="$(python3 -c '
import json,sys; t=json.load(open(sys.argv[1]))
print(sum(1 for n in t["nodes"] if n.get("vertex_type")==1), len(t["edges"]))' "$FIX/$topo")"
    sum="$(sha256sum "$FIX/$topo" | cut -d' ' -f1)"
    printf 'plane=%s\nhosts=%s\ntopology=%s\ntopology_sha256=%s\nmodel_hosts=%s\nmodel_edges=%s\nat=%s\nby=%s\nbuilder=up_%s\n' \
        "$plane" "$h" "$topo" "$sum" "${counts%% *}" "${counts##* }" "$(date +%s)" "fixture" "$plane" \
        > "$FIX/.test_run/up.target"
}
no_record() { rm -f "$FIX/.test_run/up.target"; }

# --- the seam ------------------------------------------------------------------------------
# ndt is sourced (it returns at its own source seam), REPO is redirected at the fixture, and
# every reading that would otherwise describe THIS machine is answered by an FX_ variable.
# kernel_exit_file, last_kernel_plane, check_up_target and the configuration block all run for
# real, against fixture files -- they are the subject.
STUBS='
REPO="'"$FIX"'"
CLAIM="$REPO/.test_run/lab.claim"; HANDOFF="$REPO/.test_run/lab.handoff"
MANIFEST="$REPO/manifest.json"
claim_line() { echo none; }
git_lines() { :; }
in_flight() { :; }
foreign_claim() { :; }
sample_rate() { echo 256; }
bmv2_binary() { echo "fixture-bmv2"; }
stale_pipeline() { return 1; }
source_ahead_of_build() { return 1; }
bmv2_count() { echo "${FX_BMV2:-0}"; }
mn_count() { echo "${FX_MN:-14}"; }
fabric_host_count() { echo "${FX_FABRIC_HOSTS:-4}"; }
ovs_bridge_count() { echo "${FX_BRIDGES:-10}"; }
ovs_daemon_running() { [[ "${FX_BRIDGES:-10}" -gt 0 ]]; }
topo_session() { return 0; }
port_open() { case "$1" in 8000) [[ -s "$REPO/graph.json" ]] ;; *) return 1 ;; esac; }
http_get_graph() { [[ -s "$REPO/graph.json" ]] && cat "$REPO/graph.json"; }
# 09-07: `cmd_status --check` now runs a residue scan. Answered from the fixture so
# this suite never reaches :8000 -- with these unstubbed the result would depend on whether a
# kernel happens to be listening on the machine the suite is run from, which is the kind of
# hidden input that makes a green run mean nothing. Both answer "nothing there", so the exit
# codes below stay about the up-target baseline, which is what this suite is for.
http_get_flow_entries() { echo "[]"; }
lock_probe() { echo free; }
netem_count() { echo 0; }
ndt_sudo_report() { return 0; }
ndt_sudo_rows() { echo one-row; }
# 🔴 Measured 2026-09-11. WITHOUT this line every `--check` group in this file read a file in the
# MAIN checkout: app_evidence_log sim is `$(lab_kernel_dir)/.test_run/logs/app_sim.log` (ndt:3938)
# and lab_kernel_dir’s built-in default is LAB_DEFAULT_KERNEL_DIR, the absolute path of the main
# checkout (ndt, ndtwin-lab) -- a 148717-byte root-owned log on this machine (uid 0, mtime
# 2026-09-10 16:48). Non-empty means "the app ran here and its window is LOST", so every group
# scored a RESIDUE_BLIND and the residue row said NOT CHECKED rather than "none". It stayed GREEN
# only because residue rc 5 is deliberately not red -- the suite’s exit codes were being held up by
# a rule about a different question, and a `sudo truncate` of that file would have changed what this
# suite prints. The same stub had been added to test_apps_residue.sh and
# test_ndt_status_residue_row.sh and did not reach the other two suites.
lab_kernel_dir() { echo "$REPO"; }
app_probe() { APP_STATE=not-running; }
lab_version_verdict() { echo "same fixture-sha fixture-sha"; }
'
run_status() {   # [--check] -> the whole report plus a trailing RC=<n>
    bash -c "source '$NDT' >/dev/null 2>&1
$STUBS
cmd_status ${1:-}
echo \"RC=\$?\"" 2>&1
}
rc_of() { sed -n 's/^RC=//p' <<<"$1" | tail -1; }
# _f9 <shell-code> -- the STUBS shell, for the F9 group at the bottom. Same seam as the runner
# above; separate only because the runner appends its own command.
_f9() {
    bash -c "source '$NDT' >/dev/null 2>&1
$STUBS
$1" 2>&1
}


mk_graph 4 40
knob 4

# ==========================================================================================
section "1A. I-1: after a 'down', --check says what was cleared -- not that nothing ever ran"
no_record
kexit ovs
OUT="$(run_status --check)"
has   "🔴 the record line names the clearing, and when"  "the last 'ndt up' record was cleared by 'ndt down' at 2026-09-05T15:45:07+08:00" "$OUT"
has   "  and where the history is"                       "history is in .test_run/pids/*.exit" "$OUT"
hasnt "🔴 the sentence that was false is gone"           "no 'ndt up' has run in this checkout" "$OUT"
has   "  the run it names is reported as history, not as a baseline" "NOT a baseline, just what ran" "$OUT"
# The honest half of the old behaviour, asserted as unchanged.
check "rc is still 3 -- not 0 and not 1"                 "3" "$(rc_of "$OUT")"
has   "  COULD NOT CHECK is still said"                  "COULD NOT CHECK" "$OUT"
hasnt "  and it is still never 'ok'"                     "check: ok" "$OUT"
has   "  the per-checkout note is still there" "per checkout" "$OUT"
has   "  it still says where the record would be"        ".test_run/up.target" "$OUT"

section "1B. I-1: and the plane does not change to P4"
OUT="$(run_status)"
has   "🔴 topology says unknown and names the plane that ran" "unknown (no up.target); last kernel.exit ran ovs" "$OUT"
hasnt "🔴 no P4 model file is printed -- that path was the carrier" "StaticNetworkTopologyP4" "$OUT"
hasnt "  and the host count is not presented as the fabric's" "hosts          4   (p4_proxy" "$OUT"
has   "  the P4 knob is still shown, named for what it decides" "p4 host knob" "$OUT"
has   "  and the hosts row says it does not know"        "hosts          unknown (no up.target)" "$OUT"

section "1C. 🔴 the other direction: with no kernel.exit it must not invent a teardown"
no_kexit
OUT="$(run_status --check)"
hasnt "🔴 no 'cleared by ndt down' without a record of one" "cleared by 'ndt down'" "$OUT"
has   "  it says the checkout cannot tell"               "there is no .test_run/pids/kernel.exit to say what ran before" "$OUT"
check "  rc is still 3"                                  "3" "$(rc_of "$OUT")"
OUT="$(run_status)"
has   "  and the topology row says the same"             "no kernel.exit either -- this checkout cannot say what ran" "$OUT"
hasnt "  it does not name a plane it was never told"     "last kernel.exit ran" "$OUT"

section "1D. 🔴 the plane is read, not assumed: a P4 exit record reads back as p4"
kexit p4
OUT="$(run_status)"
has   "'last kernel.exit ran p4' after a P4 run"         "last kernel.exit ran p4" "$OUT"
hasnt "  and not ovs"                                    "last kernel.exit ran ovs" "$OUT"
OUT="$(run_status --check)"
has   "  --check names the same plane"                   "that run was p4" "$OUT"

section "1E. 🔴 it does not answer 'unknown' to everything -- 1A-1D would pass if it did"
kexit ovs
record ovs 4 "$OVS4"
OUT="$(run_status)"
has   "with a record, hosts is what 'up' asked for"      "hosts          4   (what the last 'ndt up' asked for: ovs)" "$OUT"
has   "  and topology is the model that was loaded"      "topology       $OVS4" "$OUT"
hasnt "  nothing says 'no up.target'"                    "no up.target" "$OUT"
OUT="$(run_status --check)"
check "  and --check checks: rc 0, not 3"                "0" "$(rc_of "$OUT")"
has   "  it reports a real comparison"                   "check: ok" "$OUT"
hasnt "  and says nothing about a clearing"              "cleared by 'ndt down'" "$OUT"

section "1F. an exit record naming no model is not turned into a plane"
no_record
kexit none
OUT="$(run_status)"
has   "it says the command names no model it can classify" "names no model this script can classify" "$OUT"
hasnt "  rather than picking one"                        "last kernel.exit ran" "$OUT"

# ==========================================================================================
# I-4, measured 2026-09-05 17:21:57 -- one `ndt status`, two rows apart:
#
#     note       arm r4p4 finished 17:17; lab free, night claim kept
#     measuring  iperf3 -c 10.0.0.33 -p 5511 -t 200 -P 4 -i 0    + 7 more process(es)
#
# 16 iperf3 processes over a 128-host fabric with ten bridges up, while the note said the
# machine was free. The note's only writers were the arm_*.sh wrappers around `ndt`, so any
# `ndt up` that did not go through one of them left the previous wrapper's sentence standing.
#
# 🔴 THREE DIRECTIONS. A writer that rewrites the whole claim passes every "the note is right"
# case and fails 2A/2C (it is the lease-extension defect: correcting a sentence silently extended a lease by
# three hours). A writer that never refuses passes 2A and fails 2B. A note written only where
# it is defined and never called passes everything except 2C/2D/2E, which drive `up` and `down`
# for real -- existence is not wiring.

# HANDOFF is redirected as well as CLAIM: cmd_claim renames the handoff note aside, and with the
# real path still in scope that rename would land in the checkout this suite is testing.
lib() { bash -c "source '$NDT' >/dev/null 2>&1
REPO='$FIX'
CLAIM=\"\$REPO/.test_run/lab.claim\"
HANDOFF=\"\$REPO/.test_run/lab.handoff\"
$1" 2>&1; }

claim_file() { echo "$FIX/.test_run/lab.claim"; }
mk_claim() {  # <owner> <seconds-from-now> <note>
    printf 'owner=%s\nexpires=%s\nnote=%s\nexclusive_cpu=yes\n' \
        "$1" "$(( $(date +%s) + $2 ))" "$3" > "$(claim_file)"
}
no_claim() { rm -f "$(claim_file)"; }
cf() { sed -n "s/^$1=//p" "$(claim_file)" | head -1; }

# The wiring harness, the same shape group 8 of test_ndt_status_check_baseline.sh uses: the two
# builders are driven far enough to reach the call and no further -- STACK points at nothing, so
# the step after it fails immediately and no lab is touched.
up_run() {   # <the up call> -- runs it against the fixture; the claim file is the observation
    bash -c "source '$NDT' >/dev/null 2>&1
REPO='$FIX'
CLAIM=\"\$REPO/.test_run/lab.claim\"
STACK='$FIX/no-such-stack.sh'
LAB='$FIX/no-such-lab'
sudo() { return 1; }
preflight() { return 0; }
foreign_claim() { :; }
in_flight() { :; }
mn_count() { echo 0; }
bmv2_count() { echo 10; }
fabric_host_count() { echo 4; }
topo_session() { return 0; }
stale_pipeline() { return 1; }
guard_no_live_ovs() { return 0; }
sample_rate() { echo 256; }
verify_sflow() { return 0; }
# The step after the note fails here on purpose, and the cells read what the bring-up WROTE; the
# rollback that follows would put the note back, which is test_ndt_up_down_robust.sh section 33's subject.
rollback_up() { return 0; }
$1 >/dev/null 2>&1" >/dev/null 2>&1
}

I4_NOTE="arm r4p4 finished 17:17; lab free, night claim kept"
export NDT_OWNER=fixture-owner

section "2A. I-4: the note can be corrected without moving the lease"
mk_claim fixture-owner 3600 "$I4_NOTE"
EXP_BEFORE="$(cf expires)"
OUT="$(lib 'set_claim_note "hello there"; echo "RC=$?"')"
check "set_claim_note succeeds on our own live claim"    "RC=0" "$(grep -o 'RC=[0-9]*' <<<"$OUT")"
check "  the note is the new one"                        "hello there" "$(cf note)"
check "🔴 expires is byte-identical -- not pushed out"   "$EXP_BEFORE" "$(cf expires)"
check "  owner is untouched"                             "fixture-owner" "$(cf owner)"
check "  and so is exclusive_cpu"                        "yes" "$(cf exclusive_cpu)"

section "2B. 🔴 a session that does not hold the lab must not narrate it"
mk_claim someone-else 3600 "$I4_NOTE"
OUT="$(lib 'set_claim_note "not mine"; echo "RC=$?"')"
check "someone else's claim is refused"                  "RC=1" "$(grep -o 'RC=[0-9]*' <<<"$OUT")"
check "  and the note is unchanged"                      "$I4_NOTE" "$(cf note)"
mk_claim fixture-owner -60 "$I4_NOTE"
OUT="$(lib 'set_claim_note "expired"; echo "RC=$?"')"
check "an expired claim is refused"                      "RC=1" "$(grep -o 'RC=[0-9]*' <<<"$OUT")"
check "  and the note is unchanged"                      "$I4_NOTE" "$(cf note)"
no_claim
OUT="$(lib 'set_claim_note "no claim"; echo "RC=$?"')"
check "no claim at all is refused"                       "RC=1" "$(grep -o 'RC=[0-9]*' <<<"$OUT")"
check "  and no claim file is invented"                  "gone" "$( [[ -f "$(claim_file)" ]] && echo present || echo gone )"

section "2C. 🔴 the wiring: 'ndt up ovs4' really rewrites the note"
knob 4
no_record
mk_claim fixture-owner 3600 "$I4_NOTE"
EXP_BEFORE="$(cf expires)"
up_run 'up_ovs 4'
has   "the note says the lab is in use"                  "in use: ndt up ovs 4" "$(cf note)"
has   "  and names who is using it"                      "by fixture-owner" "$(cf note)"
hasnt "🔴 the 'lab free' sentence is gone"               "lab free" "$(cf note)"
check "🔴 and the lease did not move"                    "$EXP_BEFORE" "$(cf expires)"

section "2D. and 'ndt up p4' does too -- one builder wired is not both"
no_record
mk_claim fixture-owner 3600 "$I4_NOTE"
up_run 'up_p4'
has   "the note names the P4 target"                     "in use: ndt up p4 4" "$(cf note)"
hasnt "  and not the OVS one"                            "ndt up ovs" "$(cf note)"

section "2E. 🔴 and 'ndt down' takes it back -- a stale 'in use' is the same defect, flipped"
mk_claim fixture-owner 3600 "in use: ndt up ovs 4 at 2026-09-05 17:21:11 by fixture-owner"
EXP_BEFORE="$(cf expires)"
OUT="$(bash -c "source '$NDT' >/dev/null 2>&1
REPO='$FIX'
CLAIM=\"\$REPO/.test_run/lab.claim\"
STACK='$FIX/no-such-stack.sh'; LAB='$FIX/no-such-lab'
sudo() { return 1; }; foreign_claim() { :; }; in_flight() { :; }
app_probe() { APP_STATE=not-running; }
cmd_clean() { return 0; }
cmd_down >/dev/null 2>&1" 2>&1)"
has   "the note says the lab came down"                  "down at " "$(cf note)"
has   "  and that the claim was kept, not released"      "claim kept" "$(cf note)"
hasnt "🔴 it no longer says the lab is in use"           "in use" "$(cf note)"
check "  the lease still did not move"                   "$EXP_BEFORE" "$(cf expires)"

# 🔴 The direction that matters most on a teardown: "down" and "down, and something survived"
# are different statements, and the second is the one a reader must not act on as the first.
mk_claim fixture-owner 3600 "in use: ndt up ovs 4 at 2026-09-05 17:21:11 by fixture-owner"
bash -c "source '$NDT' >/dev/null 2>&1
REPO='$FIX'
CLAIM=\"\$REPO/.test_run/lab.claim\"
STACK='$FIX/no-such-stack.sh'; LAB='$FIX/no-such-lab'
sudo() { return 1; }; foreign_claim() { :; }; in_flight() { :; }
app_probe() { APP_STATE=not-running; }
cmd_clean() { return 1; }
cmd_down >/dev/null 2>&1" >/dev/null 2>&1
has   "🔴 a teardown that did not verify says so"        "did NOT verify clean" "$(cf note)"

no_claim
unset NDT_OWNER

# ==========================================================================================
section "3G. O-4: teardown asserts, and asserting is not deleting"
# The other half of the kernel.log question. Bounding the generations belongs to stack.sh's
# rotate_log, at the moment a new one replaces an old one; `ndt clean` and `ndt down --deep`
# must leave them alone. This is the state of the code before this change as well as after --
# the point of pinning it is that "it happens not to delete them" and "it must not delete them"
# are different facts, and only the second one survives someone tidying up.
mkdir -p "$FIX/.test_run/logs"
: > "$FIX/.test_run/logs/kernel.log"
for s in 20260905-153726 20260905-154246 20260905-155230; do
    printf 'era %s\n' "$s" > "$FIX/.test_run/logs/kernel.log.$s"
done
printf 'old scheme\n' > "$FIX/.test_run/logs/kernel.log.prev"
CLEAN_OUT="$(bash -c "source '$NDT' >/dev/null 2>&1
REPO='$FIX'
MANIFEST=\"\$REPO/manifest.json\"
bmv2_count() { echo 0; }
mn_count() { echo 0; }
topo_session() { return 1; }
ndt_port_residue() { return 0; }
ndt_port_label() { echo none; }
cmd_clean
echo \"RC=\$?\"" 2>&1)"
# 🔴 3, not 0, since 2026-09-12: this fixture has no fabric, no registry entry and no held
# port, so the assertion measured NOTHING and says so. What this cell is
# about is unchanged -- the generations below must survive it -- and the rc is pinned here so
# that a later edit cannot turn "nothing to judge" back into a bill of health unnoticed.
check "the assertion itself judged nothing on this fixture" "3" "$(sed -n 's/^RC=//p' <<<"$CLEAN_OUT" | tail -1)"
check "🔴 every rotated generation is still there"       "3" \
      "$(ls -1 "$FIX/.test_run/logs/kernel.log".[0-9]* 2>/dev/null | wc -l)"
check "🔴 and so is the live log"                        "present" \
      "$( [[ -e "$FIX/.test_run/logs/kernel.log" ]] && echo present || echo gone )"
check "🔴 and a .prev from the old scheme"               "old scheme" \
      "$(cat "$FIX/.test_run/logs/kernel.log.prev" 2>/dev/null)"

# ==========================================================================================
# 2026-09-05, 100% reproducible on 128 hosts: `ndt check` prints "run this while traffic
# is flowing" when idle, and refuses with rc 1 as soon as traffic exists, because it treated any
# iperf3 CLIENT as a measurement in flight. The only configuration that produced a meaningful
# ratio was the one the tool itself labelled "accept the contamination".
#
# And, the same evening: against a ground truth stable to 0.27%, the ratio ranged 0.85-0.97 --
# 12/12 low, a 13% spread -- and printed `ok` every time, because the band is 0.5-1.5.
#
# 🔴 THE DIRECTION THAT MATTERS: a `check` that never refuses passes 4B and fails 4A, and it
# would put back the hazard the guard exists for -- a sampling-rate poll-off cell silently
# refilled by this 4 Hz poll. And in_flight must NOT be weakened: 4D asserts `ndt status` still
# renders the observed processes, because that row is what caught I-4.
#
# python3 is stubbed throughout this group. The real block opens :8000 and polls it at 4 Hz for
# eight seconds; running that from a test would perturb whatever is on the machine, which is the
# exact hazard the group is about.

CHECK_STUBS='
REPO="'"$FIX"'"
CLAIM="$REPO/.test_run/lab.claim"; HANDOFF="$REPO/.test_run/lab.handoff"
port_open() { [[ "$1" == 8000 ]]; }
python3() { cat >/dev/null; echo "PYTHON-WOULD-RUN"; }
'
IPERF_LINES='in_flight() { echo "iperf3 -c 10.0.0.33 -p 5511 -t 200 -P 4 -i 0"; echo "iperf3 -c 10.0.0.34 -p 5512 -t 200 -P 4 -i 0"; }'
NO_IPERF='in_flight() { :; }'
FX_INFLIGHT="$NO_IPERF"
run_ndt_check() {   # [--force]
    bash -c "source '$NDT' >/dev/null 2>&1
$CHECK_STUBS
$FX_INFLIGHT
cmd_check ${1:-}
echo \"RC=\$?\"" 2>&1
}

export NDT_OWNER=fixture-owner

section "4A. it refuses on a DECLARED measurement -- the guard still guards"
printf 'owner=fixture-owner\nexpires=%s\nnote=n\nexclusive_cpu=no\nmeasuring=%s\n' \
    "$(( $(date +%s) + 3600 ))" "sampling matrix, poll-off cell 3/8" > "$(claim_file)"
FX_INFLIGHT="$IPERF_LINES"
OUT="$(run_ndt_check)"
check "a declared measurement is refused, rc 1"          "1" "$(rc_of "$OUT")"
has   "  and the declaration is quoted back"             "sampling matrix, poll-off cell 3/8" "$OUT"
has   "  named as a declaration, not as a guess"         "declared in .test_run/lab.claim (measuring=), not guessed from the process table." "$OUT"
hasnt "🔴 it stopped before sampling anything"           "PYTHON-WOULD-RUN" "$OUT"
OUT="$(run_ndt_check --force)"
has   "  --force still gets past it"                     "PYTHON-WOULD-RUN" "$OUT"

section "4B. 🔴 the defect itself: traffic alone no longer refuses -- traffic is the precondition"
printf 'owner=fixture-owner\nexpires=%s\nnote=n\nexclusive_cpu=no\nmeasuring=\n' \
    "$(( $(date +%s) + 3600 ))" > "$(claim_file)"
OUT="$(run_ndt_check)"
check "🔴 iperf3 clients with nothing declared: rc 0"    "0" "$(rc_of "$OUT")"
has   "🔴 and it actually samples"                       "PYTHON-WOULD-RUN" "$OUT"
hasnt "  nothing is refused"                             "refusing" "$OUT"
has   "  the traffic is still shown, as the precondition" "iperf3 -c 10.0.0.33" "$OUT"
has   "  and it says how to make it a protected measurement" "NDT_MEASURING=" "$OUT"

section "4C. the declaration is written by 'ndt claim', and expires with it"
no_claim
OUT="$(lib 'NDT_OWNER=fixture-owner NDT_MEASURING="matrix cell 3/8" cmd_claim 30 "a note" >/dev/null 2>&1; cat "$CLAIM"')"
has   "NDT_MEASURING lands in the claim file"            "measuring=matrix cell 3/8" "$OUT"
has   "  beside the note it was given"                   "note=a note" "$OUT"
OUT="$(lib 'NDT_OWNER=fixture-owner cmd_claim 30 "a note" >/dev/null 2>&1; cat "$CLAIM"')"
has   "  and is empty when nothing was declared"         "measuring=" "$OUT"
check "🔴 an expired claim declares nothing"             "" \
      "$(printf 'owner=fixture-owner\nexpires=1\nnote=n\nexclusive_cpu=no\nmeasuring=still here\n' > "$(claim_file)"; lib 'measuring_declared')"
check "  and a live one declares what it says"           "still here" \
      "$(printf 'owner=fixture-owner\nexpires=%s\nnote=n\nexclusive_cpu=no\nmeasuring=still here\n' "$(( $(date +%s) + 3600 ))" > "$(claim_file)"; lib 'measuring_declared')"
check "🔴 rewriting the note does not drop the declaration" "still here" \
      "$(lib 'set_claim_note "down at now; claim kept" >/dev/null; measuring_declared')"

section "4D. 🔴 in_flight is not weakened: 'ndt status' still renders the process table"
mk_graph 4 40
knob 4
record ovs 4 "$OVS4"
kexit ovs
printf 'owner=fixture-owner\nexpires=%s\nnote=n\nexclusive_cpu=no\nmeasuring=%s\n' \
    "$(( $(date +%s) + 3600 ))" "sampling matrix, poll-off cell 3/8" > "$(claim_file)"
STATUS_OUT="$(bash -c "source '$NDT' >/dev/null 2>&1
$STUBS
CLAIM=\"\$REPO/.test_run/lab.claim\"
claim_line() { echo \"yours -- 60m left\"; }
$IPERF_LINES
cmd_status" 2>&1)"
has   "the declared measurement gets its own row"        "declared" "$STATUS_OUT"
has   "  naming what it is"                              "sampling matrix, poll-off cell 3/8" "$STATUS_OUT"
has   "🔴 and the OBSERVED processes are still printed"  "measuring" "$STATUS_OUT"
has   "🔴 with the process line I-4 was caught by"       "iperf3 -c 10.0.0.33" "$STATUS_OUT"
printf 'owner=fixture-owner\nexpires=%s\nnote=n\nexclusive_cpu=no\nmeasuring=\n' \
    "$(( $(date +%s) + 3600 ))" > "$(claim_file)"
STATUS_OUT="$(bash -c "source '$NDT' >/dev/null 2>&1
$STUBS
CLAIM=\"\$REPO/.test_run/lab.claim\"
claim_line() { echo \"yours -- 60m left\"; }
$IPERF_LINES
cmd_status" 2>&1)"
has   "🔴 undeclared traffic is still reported by status" "iperf3 -c 10.0.0.33" "$STATUS_OUT"
hasnt "  and no empty 'declared' row is printed"         "declared       " "$STATUS_OUT"

section "4E. the verdict says how big the gap is, and what 'ok' does not mean"
# verdict_lines is pure and is extracted verbatim from ndt's embedded python block. The rest of
# that block needs a kernel, a fabric and traffic; this function needs none of them.
VL="$(python3 - "$NDT" <<'PY'
import re, sys
s = open(sys.argv[1]).read()
m = re.search(r"# --- BEGIN verdict_lines.*?\n(.*?)# --- END verdict_lines ---", s, re.S)
if not m:
    print("EXTRACT-FAILED"); sys.exit(0)
ns = {}
exec(m.group(1), ns)
for tw, tr in ((3240.1e6, 3829.7e6), (2.0e6, 1.0e6), (0.6e6, 1.0e6)):
    for line in ns["verdict_lines"](tw, tr):
        print(line)
PY
)"
hasnt "verdict_lines was found and ran"                  "EXTRACT-FAILED" "$VL"
has   "the measured numbers: the ratio is printed as a value" "ratio=0.846" "$VL"
has   "  with both sides of it"                          "(twin 3240.1 / ground truth 3829.7 Mbit/s)" "$VL"
has   "🔴 and the size of the gap in words"              "twin under-reports by 15%" "$VL"
has   "🔴 saying what ok does not mean"                  "accuracy is NOT" "$VL"
has   "🔴 the band did not move: 0.85 is still ok"       "0.85   ok" "$VL"
has   "  and 0.6 is still ok too"                        "0.60   ok" "$VL"
has   "  the +/-50% band is named"                       "within the +/-50% double-count band" "$VL"
has   "🔴 a doubling is still called out"                "DOUBLE-COUNTING" "$VL"
has   "  and named as outside the band"                  "OUTSIDE the +/-50% double-count band" "$VL"
has   "  over-reporting is not called under-reporting"   "twin over-reports by 100%" "$VL"

# 🔴 WIRING, and it is a TEXT check, not a driven one -- naming that rather than hiding it.
# The call site sits inside a block that needs a live kernel on :8000, a fabric and real traffic;
# this suite refuses to run it (see the python3 stub above). What is asserted here is that the
# pure function is the only thing producing those lines. The live path is on the "needs live
# verification" list, not on this one.
check "verdict_lines is called exactly once from the block" "1" \
      "$(grep -c 'for line in verdict_lines(twin_bps, truth_bps, shape):' "$NDT")"
check "🔴 and the window shape really reaches it"          "1" \
      "$(grep -c 'shape = window_shape(subs)' "$NDT")"
check "  and the lines it returns exist nowhere else"      "1" \
      "$(grep -c 'double-count band; accuracy is NOT' "$NDT")"

section "4F. 🔴 a ratio over the band is not self-evidently a stack of clone replicas"
# Measured live 2026-09-11 (a link-failure positive control).
# ONE `tc netem loss 100%` on s1-eth2, injected two seconds into the eight-second window, with
# the injection asserted twice (the qdisc read back, and the interface moved 0.48 MB in the next
# 2s against 85 MB/2s before) -- and the tripwire printed, verbatim:
#
#     twin  (integrated)   438.5 Mbit/s
#     /proc/net/dev        273.7 Mbit/s
#     ratio                1.60   DOUBLE-COUNTING -- clone replicas stacked
#     check rc=0
#
# There were no clone replicas. The twin publishes its last sampled rate, the ground truth
# collapsed under it, and the tripwire read a LAG as a STACK -- with the mechanism written into
# the verdict string. The same round's L3 control installed one rule fifty times (all HTTP 200,
# accepted_by_switch=1) and the ratio did not move at all, so "install the same rule twice" is
# not this tripwire's positive control either.
#
# Fed here with the measured numbers, through the same extraction 4E uses.
VL2="$(python3 - "$NDT" <<'VLPY'
import re, sys
s = open(sys.argv[1]).read()
m = re.search(r"# --- BEGIN verdict_lines.*?\n(.*?)# --- END verdict_lines ---", s, re.S)
if not m:
    print("EXTRACT-FAILED"); sys.exit(0)
ns = {}
exec(m.group(1), ns)
# The link failure: 3 of 8 sub-windows hot, ground truth fell 1346 -> 82 Mbit/s
print("== LAG ==")
for line in ns["verdict_lines"](438.5e6, 273.7e6,
                                {"hot": 3, "subs": 8, "truth_lo": 82.0, "truth_hi": 1346.1}):
    print(line)
# the shape the tripwire was built for: a constant factor over a steady ground truth
print("== STACK ==")
for line in ns["verdict_lines"](2.0e6, 1.0e6,
                                {"hot": 8, "subs": 8, "truth_lo": 1300.0, "truth_hi": 1346.1}):
    print(line)
print("== NO SHAPE ==")
for line in ns["verdict_lines"](2.0e6, 1.0e6):
    print(line)
print("== OK ==")
for line in ns["verdict_lines"](1.0e6, 1.0e6,
                                {"hot": 0, "subs": 8, "truth_lo": 1300.0, "truth_hi": 1346.1}):
    print(line)
VLPY
)"
hasnt "verdict_lines still extracts and runs"             "EXTRACT-FAILED" "$VL2"
LAGBLK="$(sed -n '/^== LAG ==/,/^== STACK ==/p' <<<"$VL2")"
STKBLK="$(sed -n '/^== STACK ==/,/^== NO SHAPE ==/p' <<<"$VL2")"
NOSHAPE="$(sed -n '/^== NO SHAPE ==/,/^== OK ==/p' <<<"$VL2")"
OKBLK="$(sed -n '/^== OK ==/,$p' <<<"$VL2")"
has   "🔴 the measured 1.60 is still over the band"      "1.60   DOUBLE-COUNTING" "$LAGBLK"
hasnt "🔴 but it does NOT name clone replicas as the cause" \
      "DOUBLE-COUNTING -- clone replicas stacked" "$LAGBLK"
has   "🔴 it names the twin lagging the truth as a cause" "lagging" "$LAGBLK"
has   "  and stacking as the other one"                   "clone replicas" "$LAGBLK"
has   "🔴 with the evidence that separates them"          "3 of the 8 sub-windows" "$LAGBLK"
has   "  the ground truth range inside the window"        "1346" "$LAGBLK"
has   "  and when that reading was taken"                 "2026-09-11" "$LAGBLK"
# The other direction: the shape the tripwire was built for must still be CALLED that. A verdict
# that only ever says "two things could have done this" is not a tripwire.
has   "🔴 a constant factor over a steady truth IS the stack shape" "every" "$STKBLK"
has   "  and it says so"                                  "clone replicas" "$STKBLK"
hasnt "  and does not call the lag the leading cause"     "the leading cause is" "$STKBLK"
has   "  while still saying what the lag would have looked like" \
      "produces some hot sub-windows and not all of them" "$STKBLK"
# And with no sub-window evidence at all, neither cause is named as the explanation.
has   "🔴 no shape: the two causes are printed side by side" "lagging" "$NOSHAPE"
has   "  saying the window could not tell them apart"     "cannot" "$NOSHAPE"
has   "  and when the second cause was measured"          "2026-09-11 measured the second one" "$NOSHAPE"
# The band itself did not move, and a healthy ratio says nothing about either cause.
has   "control: 1.00 is still ok"                         "1.00   ok" "$OKBLK"
hasnt "  and prints no cause discussion"                  "lagging" "$OKBLK"

section "4G. 🔴 the verdict reaches the exit code"
# `cmd_check` ended on `info`, so it exited 0 whatever it printed -- measured live at 02:22:24 with
# `DOUBLE-COUNTING` on the screen and `check rc=0` in the same log. "It did not go red" was not
# observable to any script, and this command's output is a screen of prose no driver can read.
#
# 🔴 The python block is the thing that decides, and it needs a kernel, a fabric and traffic;
# what is driven here is the PROPAGATION, with the block replaced by a stub that exits with the
# code the real one would. Named as a seam rather than presented as a live reading -- the live
# path is on the "needs live verification" list.
check_run() {   # <rc the block exits with> -> output + RC=
    bash -c "source '$NDT' >/dev/null 2>&1
$STUBS
port_open() { [[ \"\$1\" == 8000 ]]; }
in_flight() { :; }
measuring_declared() { :; }
sample_rate() { echo 256; }
rate_source() { echo 'fixture'; }
python3() { return $1; }
cmd_check
echo \"RC=\$?\"" 2>&1
}
OUT="$(check_run 4)"
check "🔴 a DOUBLE-COUNTING verdict reaches the caller as rc 4" "4" "$(rc_of "$OUT")"
has   "  and the rc says where to read the verdict"      "read the ratio block above" "$OUT"
has   "  while the rate context still prints under it"   "sample rate" "$OUT"
hasnt "🔴 it is not reported as the check failing to run" "nothing to check" "$OUT"
check "  an ok verdict is still rc 0"                    "0" "$(rc_of "$(check_run 0)")"
# [Co-developed with claude code -- Adam]
# The CPU line of `ndt check` says what the kernel answers, not that the value is made up.
CPUOUT="$(check_run 0)"
has   "the CPU line says the endpoint answers -1"        "CPU: /ndt/get_cpu_utilization answers -1 (not measured) for every switch in MININET mode." "$CPUOUT"
has   "  and still says how to measure it"               "python3 tools/test_workflow/cpu_probe.py <secs> <hz> <out.jsonl>" "$CPUOUT"
hasnt "  and no longer calls the value made up"          "hash(ip)" "$CPUOUT"
hasnt "  nor says it is displayed as if real"            "as if it were real" "$CPUOUT"
check "  and 'could not read the twin' is rc 1"          "1" "$(rc_of "$(check_run 1)")"
# The source half of the same statement: the block exits 4 on the verdict it printed. A text
# check, said out loud, because the condition lives inside a python heredoc that needs the lab.
check "🔴 the block exits 4 when the ratio is over the band" "1" \
      "$(grep -c 'sys.exit(4)' "$NDT")"

no_claim
unset NDT_OWNER FX_INFLIGHT

# ==========================================================================================
section "1G. F10: the DEFAULT round's model is a Mininet_* file, and it reads as ovs"
# ==========================================================================================
# This group has a positive control. `ndt up` with no arguments is `up_ovs 128`
# (resolve_up_target), setting/ has no OVS 128-host model -- OVS has 4/8/16/32/64 -- and
# topo_for_hosts's OVS glob includes StaticNetworkTopologyMininet_*.json, so the model the
# DEFAULT round loads is setting/StaticNetworkTopologyMininet_10Switches.json, which declares
# 128 hosts. last_kernel_plane matched only OVS_* and P4_*, so after `ndt up; ndt down` the
# most common round on this machine could not be classified: `--check` printed `names no model
# this script can classify`, byte-identical to a physical-mode run, while the same report's
# `rate source` row said OVS.
MINI="$FIX/setting/StaticNetworkTopologyMininet_10Switches.json"
mk_topo StaticNetworkTopologyMininet_10Switches.json 128 288
_lkp() {   # <topology argument> -> "<plane> rc=<n>"
    bash -c "source '$NDT' >/dev/null 2>&1
$STUBS
kernel_exit_field() { [[ \"\$1\" == command ]] && echo \"bash -c cd build && exec ./bin/ndtwin_kernel --mode mininet --topology '$1' --no-ai\"; }
out=\"\$(last_kernel_plane)\"; echo \"[\$out] rc=\$?\"" 2>&1
}
check "  🔴 a Mininet_* model reads as ovs"              "[ovs] rc=0" "$(_lkp "$MINI")"
# The positive control from the report: an OVS_* model was already classified, so this cell
# cannot pass merely because everything answers ovs.
check "  the OVS_* control still reads as ovs"          "[ovs] rc=0" \
      "$(_lkp "$FIX/setting/StaticNetworkTopologyOVS_10Switches_4Hosts.json")"
check "  🔴 and P4 is NOT swallowed by the new pattern" "[p4] rc=0" \
      "$(_lkp "$FIX/setting/StaticNetworkTopologyP4_10Switches_4Hosts.json")"
# 🔴 The direction this must not go: a command naming no model at all is still unclassifiable.
# That is 1F's property and the reason the whole block exists -- "I could not tell" and "it was
# ovs" are different answers.
check "  🔴 a physical-mode command is still rc 1"      "[] rc=1" "$(bash -c "source '$NDT' >/dev/null 2>&1
$STUBS
kernel_exit_field() { [[ \"\$1\" == command ]] && echo 'bash -c cd build && exec ./bin/ndtwin_kernel --mode physical --no-ai'; }
out=\"\$(last_kernel_plane)\"; echo \"[\$out] rc=\$?\"" 2>&1)"
check "  and no record at all is still rc 1"            "[] rc=1" "$(bash -c "source '$NDT' >/dev/null 2>&1
$STUBS
kernel_exit_field() { :; }
out=\"\$(last_kernel_plane)\"; echo \"[\$out] rc=\$?\"" 2>&1)"

# ==========================================================================================
# 5. `ndt help` -- the prose is an output too, and nothing was reading it
# ==========================================================================================
# 🔴 Measured 2026-09-11: two claims that the code had already
# stopped making, and one of them the code's own comment calls false, were still being printed
# by `ndt help` -- with no test anywhere in the tree looking at that output. `grep -rn` over
# tests/ found the sentences only in four 09-02 manual-test transcripts. A suite that drives
# `--check` until every row is honest and never reads the paragraph that tells an operator what
# `--check`'s exit codes mean is checking half the statement.
#
# The dispatch is executed, not sourced: help lives in the `*)` arm of the case block at the
# bottom of the file (ndt:6075), below the source seam. It is the one command that touches
# nothing -- a heredoc and `exit 2` -- so it is safe to run here, where the lab must not be.
run_help() { bash "$NDT" help 2>&1; }
HELP="$(run_help)"

section "5A. F12: help no longer claims what check_up_target deliberately stopped claiming"
check "  ndt help runs offline and exits 2"              "2" \
      "$(bash "$NDT" help >/dev/null 2>&1; echo $?)"
has   "  and it is the help"                             "usage: ndt <command>" "$HELP"
# check_up_target:2974-2977 removed this sentence from the OUTPUT and says why in its own
# comment: "is a statement about history and is false after every ordinary up->down". The help
# went on printing it, in capitals, as the definition of rc 3.
hasnt "  🔴 the sentence removed from the output is gone from the help too" \
      "has run in THIS checkout" "$HELP"
check "  🔴 and from the file in that spelling -- the help was its last home" "0" \
      "$(grep -c 'has run in THIS checkout' "$NDT")"
has   "  rc 3 is explained by the baseline, not by history" "no baseline RIGHT NOW" "$HELP"
has   "  and it names 'absent' as one cause"             "is absent" "$HELP"
has   "  🔴 and 'unreadable' as the other -- rc 3 has two return sites" "or unreadable" "$HELP"
has   "  and says an ordinary up->down clears it"        "ordinary up->down clears it" "$HELP"
has   "  3 is still never 'checked and matched'"          'never "checked and matched"' "$HELP"
has   "  and it says what 3 is NOT"                      "it is NOT \"no 'ndt up'" "$HELP"
# The claim the corrected sentence makes about the report has to be true of the report. 1A
# above drives exactly this: with a kernel.exit present, the record row names the last run.
has   "  and points at the file the report reads instead" ".test_run/pids/kernel.exit" "$HELP"

section "5B. B10: help scopes the host_count_override claim to what the code enforces"
# The 09-05 run recorded this sentence as REFUTED. It was not: read literally it only
# ever claimed that FORGETTING an environment variable cannot cause the mistake, and that run's own
# note says what it did -- it was done by setting one environment variable. What was false is the impression the
# sentence leaves, so what changes is its SCOPE, and the help now carries both halves.
hasnt "  🔴 the blanket 'cannot be made' claim is gone"  "mistake cannot be made by forgetting an" "$HELP"
has   "  the claim that survives is scoped to P4"        "On P4, 'ndt up' derives" "$HELP"
has   "  and to the failure mode it really covers"       "because an environment variable was forgotten" "$HELP"
has   "  🔴 the two-checkout form is named as refused"   "refused before anything is built" "$HELP"
has   "  and by what"                                    "acts in ONE tree" "$HELP"
has   "  🔴 and what the knob does NOT prevent is said"  "does NOT make the" "$HELP"
has   "  with the 09-05 counter-example"                 "setting it built exactly that pair." "$HELP"
has   "  and 'ndt up p4 N' named as the other writer"    "p4 N' rewrites it" "$HELP"
has   "  OVS is excluded, because it has no such knob"   "OVS has no such knob" "$HELP"
# 🔴 WIRING, a text check and named as one: the refusal the help now points at is a real
# function called before up_p4/up_ovs build anything (ndt:1457). Its behaviour belongs to
# tests/shell/test_ndt_up_down_robust.sh; what is asserted here is only that the help is not
# pointing at a mechanism nobody calls -- which is what F8 turned out to be, one file over.
check "  the refusal the help points at is called from 'ndt up'" "1" \
      "$(grep -c 'guard_lab_acts_in_this_tree || bad=1' "$NDT")"


section "5C. F2/F4: the help's two rc tables stop saying things the code does not do"
# Both sentences were true of a state the tool is rarely in and false of the
# state a round ENDS in, and neither had a test.
#
# F2: `residue FOUND is a problem (rc 1)`. cmd_status --check folds residue and knob problems
# into `problems` (ndt:3313-3316, :3153) but returns 3 when there is no up.target (ndt:2991),
# printing them under "everything else this report could still check". `ndt down` clears the
# baseline (clear_up_target), so utrc==3 is exactly the end-of-round state -- when a rule is
# most likely to be on the wire with no process left to attribute it to.
has   "  🔴 rc 1 is scoped to 'while there is a baseline'" "it is rc 1 ONLY while there is a" "$HELP"
has   "  and says what happens without one"              "the whole report is rc 3" "$HELP"
has   "  naming where they are printed instead"          "everything else this" "$HELP"
has   "  and that 'ndt down' puts you there"             "clears the baseline" "$HELP"
has   "  with what to read instead"                      "Read the rules-in-window ROW, not the" "$HELP"
#
# F4: the `apps orphans` table calls itself disjoint. The PROCESS answer wins whenever it is
# non-zero (cmd_apps orphans: `if (( orc != 0 )); then ... return "$orc"`), and rc 2 is the
# ordinary answer here because /proc/<pid>/fd of a root process cannot be read and every app the
# lab helper starts is root -- so the documented rc 4 is unreachable in the state it describes.
has   "  🔴 the rc table says it is not disjoint"        "THE CODES ARE NOT DISJOINT IN PRACTICE" "$HELP"
has   "  naming which answer wins"                       "PROCESS answer" "$HELP"
has   "  and why 2 is the ordinary answer here"          "cannot be read and every app the" "$HELP"
has   "  🔴 and that 4 can be true and unreachable"      "true and unreachable at the same time" "$HELP"
has   "  with the sentence the tool prints when it is"   "rules-in-window rc" "$HELP"
has   "  and the reader to use instead"                  "orphans_verdict.sh" "$HELP"
# 🔴 The claims are checked against the code, not just against themselves: both sentences
# describe control flow, and a text-only assertion would go on passing if the flow changed.
check "  the no-baseline branch still returns 3" "1" \
      "$(grep -c 'there is no baseline, so --check did NOT check' "$NDT")"
check "  and the process answer still wins in cmd_apps orphans" "1" \
      "$(grep -c 'if (( orc != 0 )); then' "$NDT")"

section "5D. 'down' has an rc table, and it names the red that comes from an earlier round"
# 🔴 The teardown gained an exit code it did not have (`stack.sh down` non-zero is now `ndt down`
# non-zero, 2026-09-12), and one of the three things behind it is read from a `.exit` record ON
# DISK. So the first `ndt down` after a round in which something was SIGKILLed -- systemd-oomd does
# that on this laptop -- exits 1 for an ending that already happened. An operator who is not told
# that reads it as "this teardown failed" and goes looking for a fabric that is gone; the one after
# it is green again, which makes it look intermittent as well.
has   "  🔴 down has an rc table at all"                 "exit 0 the teardown finished" "$HELP"
has   "  naming the stack half as one cause of 1"        "stack.sh's half exited non-zero" "$HELP"
has   "  🔴 and that rc 1 can be an ENDING FROM AN EARLIER ROUND" "ENDING FROM AN EARLIER ROUND" "$HELP"
has   "  naming the signals that produce it"             "SIGKILL" "$HELP"
has   "  and the file it is read out of"                 ".test_run/pids/<name>.exit" "$HELP"
has   "  🔴 and that it is delivered once, so the next down is green" "delivered once" "$HELP"
has   "  with the two statements kept apart"             "are not the same statement" "$HELP"
EARLIER="$(sed -n '/rc 1 CAN BE AN ENDING FROM AN EARLIER ROUND/,/A PORT HELD AT \[1\/3\]/p' <<<"$HELP")"
has   "  dated, in that note itself, so it can be revisited" "(2026-09-12)" "$EARLIER"
# 🔴 Checked against the code, not against itself: a text-only assertion would go on passing if
# the rc stopped being carried.
check "  the rc the table describes is really carried"   "1" \
      "$(grep -c 'the kernel/proxy/Ryu half did not end cleanly' "$NDT")"

section "5E. the help says what 'ndt check' rc 0 is worth when there was no traffic"
# G-33's second zero-discrimination (2026-09-12): the rc STAYS 0 -- 3 would make every `ndt check`
# on an idle lab non-zero -- and the help has to carry what that 0 is worth. Under 1 Mbit/s of
# ground truth the command prints no ratio and no verdict at all and exits 0, which is
# byte-identical, to a script, to "inside the band". A rule-frequency study with no iperf3 running
# collects that answer for twenty minutes.
has   "  🔴 rc 0 is named as 'nothing was compared'"     "rc 0 ALSO MEANS" "$HELP"
has   "  with the floor that triggers it"                "under 1 Mbit/s of ground truth" "$HELP"
has   "  🔴 and that it is not the fabric being healthy" "NOT the fabric being healthy" "$HELP"
has   "  it says what to read instead of the code"       "read the ratio block" "$HELP"
has   "  and that 0 is deliberate, not an oversight"     "kept at 0 deliberately" "$HELP"
has   "  attributed, so it can be revisited"             "G-33" "$HELP"
# 🔴 Against the code: the branch the sentence describes, and the fact that it does not exit.
check "  the floor the help names is the floor the code uses" "1" \
      "$(grep -c '^if truth_bps < 1e6:' "$NDT")"
check "  🔴 and that branch still reaches no sys.exit"   "1" \
      "$(grep -c 'sys.exit(4)' "$NDT")"

section "5F. the 'down' rc table says a port held at [1/3] is not by itself a failure"
# The other side of the rc A1-b connected. It was measured 7 times out of 7 on 2026-09-12:
# every `ndt down` over a LIVE P4 fabric exits 1 because stack.sh's port assertion runs in step
# [1/3], before the bmv2 sweep in [3/3], and therefore names the twenty ports of the fabric this
# very teardown is about to remove -- while the same log prints `ok ports closed: ...` four
# steps later. An operator told only "exit 1" reads that as a teardown that failed. The rc now
# follows a re-read taken after the sweep, and the table has to say so, or the next reader
# reconciles a 0 against seven nights of 1s with nothing to explain the change.
# 🔴 THE HEADLINE, added 03:30 because the gate asked for it: MD1 rewrote this line into its
# opposite ("A port still held anywhere in the teardown is a failed teardown") and every cell
# below stayed green -- the paragraph's own claim was the one sentence nothing read. A table
# whose heading contradicts the body it heads is worse than a table with no paragraph.
has   "  🔴 the paragraph says its claim in its own heading" \
      "A PORT HELD AT [1/3] IS NOT BY ITSELF A FAILED TEARDOWN" "$HELP"
has   "  🔴 the table names the ordering that produces it" "[1/3] runs before" "$HELP"
has   "  and that it is the live fabric accusing itself"   "the fabric this teardown is about to remove" "$HELP"
has   "  with the measurement behind it"                   "7 of 7" "$HELP"
has   "  🔴 and that those ports are RE-READ after the sweep" "re-read after 'verify clean'" "$HELP"
has   "  naming both outcomes of that second reading"      "still held -> rc 1" "$HELP"
has   "  🔴 and that the other two halves are unchanged"   "are red whatever the sweep does" "$HELP"
DOWNHELP="$(sed -n '/^  down \[--deep\]/,/^  status \[/p' <<<"$HELP")"
has   "  dated, in the down table itself, so it can be revisited" "measured 7 of 7 on 2026-09-12" "$DOWNHELP"
has   "  and the halves sentence keeps its date"       "are red whatever the sweep does. (2026-09-12)" "$DOWNHELP"
STATUSHELP="$(sed -n '/^  status \[--check | --measuring\]/,/^  clean  /p' <<<"$HELP")"
has   "  and the status table's --measuring note keeps its date" "measurement is running, 2026-10-01)" "$STATUSHELP"
# 🔴 Against the code. A text-only cell here would go on passing after the re-read had been
# deleted, which is the exact state the table would then be lying about.
check "  the re-read the table describes is really taken"  "1" \
      "$(grep -c "were closed by the teardown" "$NDT")"
check "  🔴 and it is pinned to stack.sh's return site, not to a word list" "1" \
      "$(grep -c '^STACK_DOWN_RETURNED_ON_PORTS=' "$NDT")"

section "5G. the help says 'clean' refuses while a teardown is running"
# `ndt clean` is the command the manual tells a first-time reader to run to verify a lab, and
# on 2026-09-12 02:08:24 it answered a live teardown by listing that teardown's own fabric as
# residue and advising `ndt down --deep`. The refusal is new behaviour on a documented command,
# so the documented rc table is where it has to appear -- a guard nobody is told about is read
# as a malfunction the first time it fires.
has   "  🔴 the refusal is documented at all"        "it REFUSES while an 'ndt down'" "$HELP"
has   "  and that it is rc 5, not a quiet skip"      "that refusal is rc 5" "$HELP"
has   "  naming what it would otherwise have listed" "middle of killing" "$HELP"
has   "  🔴 and whose processes the old advice would have taken" "the operator's own" "$HELP"
has   "  with the pid to wait for named in the block" "names the pid to wait for" "$HELP"
has   "  and a stale marker not refusing"            "removed and does not" "$HELP"
CLEANHELP="$(sed -n '/^  clean  /,/^  check  /p' <<<"$HELP")"
has   "  dated, in the clean table itself, so it can be revisited" "removed and does not refuse. (2026-09-12)" "$CLEANHELP"
# 🔴 Against the code: the refusal is in cmd_clean, it goes through the one shared opening the
# bring-up refusal uses, and it is scoped to somebody ELSE's teardown -- `ndt down` calls
# cmd_clean as its own verify step, under its own marker.
check "  the refusal the help describes is in cmd_clean" "1" \
      "$(grep -c 'teardown_in_flight_refusal "judge this lab"' "$NDT")"
check "  🔴 and it is scoped to another process's marker" "1" \
      "$(grep -c 'if tif="$(teardown_in_flight_peek)" && \[\[ "${tif%% \*}" != "$\$" \]\]; then' "$NDT")"

section "5H. the help's --deep line quotes ports.sh's table, not three ports"
# The help said `--deep also kills whatever still holds :8000/:8080/:8081`. deep_sweep has read
# ports.sh's table since the table existed -- nine rules, 27 ports once the two per-device
# ranges are expanded -- so the sentence understated by 24 the set of processes that verb can
# kill, in the one place an operator is told what --deep does before running it. The manual was
# corrected on 09-12 (commit c395da50); this is the copy inside the tool.
#
# 🔴 The number is GENERATED from the table, not typed next to it. A number typed here is the
# same artefact one edit later: a hand count on the machine on 2026-09-12 said 25 and the table says 27.
hasnt "  🔴 --deep no longer names three ports"       ":8000/:8080/:8081" "$HELP"
has   "  it names the table instead"                  "ANY port in ports.sh's table" "$HELP"
has   "  🔴 with the size read out of the table"      "9 rule(s), 27 port(s)" "$HELP"
has   "  and the specs themselves, ranges and all"    "30051-30060/9091-9100" "$HELP"
has   "  saying what it used to claim"                "used to name only the three ports" "$HELP"
has   "  dated"                                       "corrected the same day. (2026-09-12)" "$HELP"
# 🔴 Against the code, and this is the cell that matters: the two numbers above are printed by
# a function reading NDT_PORT_TABLE. Typing `27` back into the prose passes every cell above
# and puts the defect back the day somebody adds a row.
check "  the size in the help is computed, not typed" "1" \
      "$(grep -c 'ndt_port_table_size all' "$NDT")"
check "  and so is the list of specs"                 "1" \
      "$(grep -c 'the ports --deep sweeps, from the table' "$NDT")"

section "5I. 'up' has an rc table, and it is the SAME three words as down and clean"
# 2026-09-12. Until today `up` had no rc table at all: the three commands an operator drives a round
# with answered with three private vocabularies, and the one that never said anything was the one
# whose refusals an automated round most needs to tell from its failures. A refused bring-up and a
# bring-up that found a stray on :8000 both exited 1, so no script could tell "wait for the
# teardown" from "go and look at the machine".
has   "  🔴 up has an rc table at all"                   "exit 0 the fabric came up and verified" "$HELP"
has   "  🔴 and 5 is named as a refusal that built nothing" "5 a GUARD REFUSED and nothing was built" "$HELP"
has   "  naming the four things that refuse"             "claimed by somebody else" "$HELP"
has   "  including the teardown overlap"                 "from this checkout is still running, or NDT_TOPO" "$HELP"
has   "  🔴 and 1 is scoped to a reading, not to failure in general" "1 says this command looked at the" "$HELP"
# 🔴 The needle starts INSIDE the line, not at the sentence: `has` is a line-wise grep -F and
# the help wraps "-- the / answer is 5". Two earlier changes each took this same red once.
has   "  🔴 with the precedence when both are true"      "answer is 5, because the one action" "$HELP"
has   "  and that the dirty reading is still printed"    "Both are still printed" "$HELP"
has   "  🔴 and why 3 cannot appear under 'up'"          "cannot arise here" "$HELP"
has   "  dated, so it can be revisited"                  "whatever it found. (2026-09-12)" "$HELP"
# 🔴 Against the code, not against itself. A table is prose; these three are the return sites it
# describes. Without them the whole section goes on passing over an `ndt` that flattened every
# refusal back to 1 -- which is the state this table would then be lying about.
check "  the refusal code preflight answers with is really there" "1" \
      "$(grep -c 'bad=1; refused=5' "$NDT")"
check "  🔴 and up_p4 passes it out instead of flattening it"     "1" \
      "$(grep -c 'preflight p4 || return \$?' "$NDT")"
check "  🔴 and up_ovs reads it BEFORE its own housekeeping"      "1" \
      "$(grep -c 'preflight ovs; pf_rc=\$?' "$NDT")"

section "5J. the 'clean' table carries rc 3, and says what 3 is not"
# 2026-09-12. Two changes to a documented command, on the command the manual sends a first-time
# reader to in order to VERIFY a lab: the refusal is 5 (5G reads that half), and an assertion that
# measured NOTHING answers 3 instead of printing `clean`. The second one is the contract change --
# every script in this repo that reads this rc has to know that 0 now means "there was something
# here and it is accounted for".
has   "  🔴 3 is in the clean table"                 "3 THERE WAS NOTHING TO JUDGE" "$HELP"
has   "  naming the three populations"               "no port in ports.sh's table held" "$HELP"
has   "  🔴 and 3 is not read as a clean bill"       "3 IS NOT A CLEAN BILL OF HEALTH" "$HELP"
has   "  with what it used to answer instead"        "answered 0 in that state" "$HELP"
has   "  🔴 and why a teardown still says clean"     "teardown measured BEFORE it acted" "$HELP"
has   "  0 is scoped to having had a subject"        "it had something to be about" "$HELP"
has   "  and 'could not read' is still not clean"    "unknown is never clean" "$HELP"
has   "  dated, in the clean table itself, so it can be revisited" "not an absent subject. (2026-09-12)" "$CLEANHELP"
# 🔴 Against the code. The seam the paragraph describes is a parameter, and the registry half is
# one function used by both readers -- a text-only cell here would go on passing over a
# cmd_clean that had gone back to printing `clean` at the end of every run.
check "  the clean-table 3 is really returned"        "1" \
      "$(grep -c 'say "${Y}nothing to judge${N}"' "$NDT")"
check "  🔴 and it is gated on the caller's subject"   "1" \
      "$(grep -c 'if \[\[ -z "$subject_known" && -z "$(pid_registry_entries)" \]\]; then' "$NDT")"
check "  🔴 and 'ndt down' supplies one it MEASURED"   "1" \
      "$(grep -c 'DOWN_SUBJECT="$(lab_subject)"' "$NDT")"

section "5K. the 'down' table carries 3 and 5, so all three tables say one thing"
# 2026-09-12. The third of the three. `ndt down` on an already-down lab printed its four steps,
# verified an empty machine and exited 0 -- and a measured table has the pair that costs: "two live
# OVS teardowns and one already-down lab" all reading 0.
has   "  🔴 3 is in the down table"                   "3 THERE WAS NOTHING TO TEAR DOWN" "$HELP"
has   "  naming when the reading is taken"            "this command started" "$HELP"
has   "  🔴 and that the steps ran anyway"            "Every step still ran" "$HELP"
has   "  with the direction that would be worse"      "would be the reading" "$HELP"
has   "  🔴 and the two statements kept apart"        "which is not the statement" "$HELP"
has   "  with the measurement behind it"              "one already-down lab" "$HELP"
has   "  🔴 5 is in the table, for the four refusals" "5 A GUARD REFUSED and nothing was torn down" "$HELP"
has   "  naming the declared-measurement one"         "DECLARES a measurement in progress" "$HELP"
has   "  🔴 and which of them --force answers"        "past the first three" "$HELP"
# 🔴 Against the code: the verdict this table describes is computed from a subject read at the
# TOP of the teardown, and the note that outlives the round follows it.
check "  the down-table 3 is really returned"         "1" \
      "$(grep -c 'say "${Y}nothing was up to tear down${N}"' "$NDT")"
check "  🔴 and it is decided by the subject, not by the sweep" "1" \
      "$(grep -c 'if (( down_rc == 0 )) && \[\[ -z "$DOWN_SUBJECT" \]\]; then' "$NDT")"
check "  🔴 and the claim note has its own sentence for it"     "1" \
      "$(grep -c 'if \[\[ -z "$unverified" && -z "$subject" \]\]; then' "$NDT")"

section "5L. one word named two findings, and only one of them moved"
# 🔴 2026-09-12. `ndt clean` prints `XX residue: ndtwin_kernel pid 2511227 holding :8000` -- a
# PROCESS holding a port, which `ndt down` removes -- and `ndt status --check` printed `residue N
# rule(s)` about FLOW RULES, which nothing in this tool deletes and whose only remedy is a
# delete_flow_entry by hand. A report quoted both, one after the other, and they read as one finding
# twice. The network half is renamed; the process half keeps the word.
#
# 🔴 THIS GROUP IS THE ONE THAT FAILS A BLANKET RENAME, in either direction: a
# `s/residue/rules-in-window/g` passes every needle above and fails the second half here, and
# leaving the row alone fails the first half. Both halves are read out of ONE `ndt help`, so
# they are two claims about the same text and cannot be satisfied separately.
has   "🔴 the --check row is named rules-in-window"      "'rules-in-window' row" "$HELP"
hasnt "  and is not called residue any more"            "prints a 'residue' row" "$HELP"
has   "  the help says which two things the word meant"  "two findings" "$HELP"
has   "  naming the process half by its printed line"    "residue: <proc> holding" "$HELP"
has   "🔴 and 'clean' still calls a held port residue"   "none of it is residue" "$HELP"
has   "  and the teardown refusal still does too"        "listed here as residue" "$HELP"
# The same pair in the product rather than in its help: the row label and the port line come
# from different functions, and a rename that reached the wrong one would show up here.
check "  all four --check row branches carry the new label" "4" \
      "$(grep -c '"rules-in-window"' "$NDT")"
check "🔴 and ports.sh still prints the process one" "1" \
      "$(grep -c "residue: %s holding :%s" "$(dirname "$NDT")/ports.sh")"

# ==========================================================================================
section "F9. this suite reads its OWN tree, and not the main checkout"
# ==========================================================================================
# Two of the four `--check` suites had no lab_kernel_dir stub, so
# app_evidence_log answered with a path in the main checkout -- a 148717-byte root-owned file this
# suite cannot write, cannot trim and does not own. Asserted on the PATH rather than on what the
# path happened to contain: "the residue row said none" would depend on whether somebody had
# truncated that file, which is the hidden input the stub removes.
check "  lab_kernel_dir answers the fixture tree"        "$FIX" "$(_f9 'lab_kernel_dir')"
check "  🔴 sim's evidence log is inside the fixture"    "$FIX/.test_run/logs/app_sim.log" \
      "$(_f9 'app_evidence_log sim')"
check "  and so is an ordinary app's log"                "$FIX/.test_run/logs/app_nsr.log" \
      "$(_f9 'app_logfile nsr')"
# [Co-developed with claude code -- Adam] The main checkout is what ndt's own lab_kernel_dir answers
# with no stub in place (the config's KERNEL_DIR, else ndt's built-in default), read here rather
# than spelled out, so the needle is the tree an unstubbed reading reaches on the machine the suite
# runs on. Were that reading empty, the needle would be "/.test_run", which the fixture's own
# paths contain, so the check goes red rather than empty. Since 2026-12-14 ndt has no built-in tree,
# so with no config file in force the unstubbed reading IS empty; it is then taken with a fixture
# path standing in for the built-in default, which the stub below must not answer either.
MAIN_READING="$(bash -c "source '$NDT' >/dev/null 2>&1; LAB_DEFAULT_KERNEL_DIR=/nonexistent/NDT-TEST-FIXTURE/main-checkout; lab_kernel_dir" 2>/dev/null)"
hasnt "  🔴 and no reading of it names the main checkout" "$MAIN_READING/.test_run" \
      "$(_f9 'app_evidence_log sim; echo; app_logfile nsr; echo; lab_kernel_dir')"
# energy has no channel at all, and that has to stay a different answer from "a path".
check "  energy still has no evidence log (rc 1)"        "1" \
      "$(_f9 'app_evidence_log energy >/dev/null 2>&1; echo $?')"

# ==========================================================================================
# 6. G-28: the claim is a check-then-write, and two sessions could both win it
# ==========================================================================================
# 🔴 Measured 2026-09-11 01:53:36 and 01:54:21 (a race sweep at offset 0.00 s, and its first
# repetition). Two owners firing `ndt claim` in the same second
# BOTH got rc 0 and both were told "ok lab claimed by <themselves>"; the file kept only the last
# writer. 2 of 16 same-second pairs; every pair offset by 50 ms or more refused correctly, so this
# is a window and not a missing check. The loser had no channel at all -- its own rc 0 was not
# evidence, and only a later `ndt status` disagreed with it.
#
# 🔴 THREE DIRECTIONS. A lock alone leaves 6F false for the writer this tool's own header
# invites ("any script may write .test_run/lab.claim"): that writer takes no lock, so the write
# is also read back. A refusal that says the same thing either way (6D) sends the loser of a
# millisecond race to "wait for it to lapse" about a claim one second old. And an overwrite that
# keeps no copy (6B) is the lost-copy case -- lab.claim was the one state file with no .prev, so a claim that
# changed hands mid-round left no trace in any interface.

cprev() { sed -n "s/^$1=//p" "$(claim_file).prev" 2>/dev/null | head -1; }

# claim_run <extra-stubs> <call> -- the claim harness with room for one more stub. Same seam as
# lib() above; separate because these cases are about what cmd_claim READS, and the reading is
# what the stub replaces.
claim_run() {
    bash -c "source '$NDT' >/dev/null 2>&1
REPO='$FIX'
CLAIM=\"\$REPO/.test_run/lab.claim\"
HANDOFF=\"\$REPO/.test_run/lab.handoff\"
$1
$2
echo \"RC=\$?\"" 2>&1
}

rm -f "$(claim_file).prev" "$(claim_file).lock"

section "6A. a free lab: the claim is taken, and the five fields are in the documented order"
no_claim
rm -f "$(claim_file).prev"
OUT="$(claim_run '' 'NDT_OWNER=fixture-owner NDT_MEASURING="cell 3/8" cmd_claim 5 "note A"')"
check "claim on a free lab succeeds"                     "RC=0" "$(grep -o 'RC=[0-9]*' <<<"$OUT")"
check "  and the file says we hold it"                   "fixture-owner" "$(cf owner)"
check "  the header's field order, in the header's order" "owner expires note exclusive_cpu measuring" \
      "$(sed 's/=.*//' "$(claim_file)" | tr '\n' ' ' | sed 's/ $//')"
check "  nothing was kept aside -- there was nothing to keep" "gone" \
      "$( [[ -f "$(claim_file).prev" ]] && echo present || echo gone )"

section "6B. 🔴 the claim an overwrite replaces is kept as .prev"
mk_claim old-owner -60 "the round that ended"
OLD_EXP="$(cf expires)"
rm -f "$(claim_file).prev"
OUT="$(claim_run '' 'NDT_OWNER=fixture-owner cmd_claim 5 "note B"')"
check "an expired claim is claimable"                    "RC=0" "$(grep -o 'RC=[0-9]*' <<<"$OUT")"
check "🔴 and the claim it replaced is still readable"   "old-owner" "$(cprev owner)"
check "  with the expires nothing else can reconstruct"  "$OLD_EXP" "$(cprev expires)"
check "  and its note"                                   "the round that ended" "$(cprev note)"

section "6C. 🔴 the loser of the race: free before the lock, held inside it"
# The window measured on 2026-09-11, made deterministic. foreign_claim answers "free" the first time
# and "taken" the second; the two readings are the subject -- one before the lock, one inside it.
no_claim
rm -f "$FIX/fc.n"
RACE_STUB='
foreign_claim() {
    local n=0; [[ -f "'"$FIX"'/fc.n" ]] && n="$(cat "'"$FIX"'/fc.n")"
    echo $(( n + 1 )) > "'"$FIX"'/fc.n"
    (( n == 0 )) && return 0
    echo "other-session (until 03:00:00, their round)"
}'
OUT="$(claim_run "$RACE_STUB" 'NDT_OWNER=fixture-owner cmd_claim 5 "note C"')"
check "🔴 the loser is refused"                          "RC=1" "$(grep -o 'RC=[0-9]*' <<<"$OUT")"
has   "  told it was beaten, not that the lab was busy"  "beaten to it" "$OUT"
has   "  and who took it"                                "other-session" "$OUT"
check "🔴 and it did not write over them"                "gone" \
      "$( [[ -f "$(claim_file)" ]] && echo present || echo gone )"
check "  the reading was taken twice, not once"          "2" "$(cat "$FIX/fc.n" 2>/dev/null)"

section "6D. the ordinary refusal keeps the ordinary sentence"
mk_claim someone-else 3600 "their round"
OUT="$(claim_run '' 'NDT_OWNER=fixture-owner cmd_claim 5 "note D"')"
check "a live foreign claim refuses"                     "RC=1" "$(grep -o 'RC=[0-9]*' <<<"$OUT")"
has   "  and says it is already claimed"                 "already claimed by someone-else" "$OUT"
hasnt "🔴 not 'beaten to it' -- that points the reader at the wrong minute" "beaten to it" "$OUT"

section "6E. 🔴 the lock is real: nothing is written while another writer holds it"
no_claim
rm -f "$FIX/lock.taken"
( flock -x 9 && : > "$FIX/lock.taken" && sleep 5 ) 9>>"$(claim_file).lock" &
LOCK_HOLDER=$!
for _ in $(seq 1 100); do [[ -f "$FIX/lock.taken" ]] && break; sleep 0.05; done
OUT="$(claim_run '' 'NDT_CLAIM_LOCK_WAIT=1 NDT_OWNER=fixture-owner cmd_claim 5 "note E"')"
check "🔴 it gives up rather than writing"               "RC=1" "$(grep -o 'RC=[0-9]*' <<<"$OUT")"
check "  and wrote nothing"                              "gone" \
      "$( [[ -f "$(claim_file)" ]] && echo present || echo gone )"
has   "  naming what it waited for"                      "lab.claim.lock" "$OUT"
kill "$LOCK_HOLDER" 2>/dev/null; wait "$LOCK_HOLDER" 2>/dev/null

section "6F. 🔴 the readback: the lock only reaches sessions that use this tool"
no_claim
OUT="$(claim_run 'claim_readback_owner() { echo direct-writer; }' \
      'NDT_OWNER=fixture-owner cmd_claim 5 "note F"')"
check "a claim that is not ours after the write is refused" "RC=1" "$(grep -o 'RC=[0-9]*' <<<"$OUT")"
has   "  and says whose it is now"                       "direct-writer" "$OUT"
hasnt "🔴 and does not report success"                   "lab claimed by fixture-owner" "$OUT"

section "6G. three real claims in one instant: exactly one is told it won"
# The end-to-end shape of the 2026-09-11 sweep, with no stub in it. It is 2/16 red before the lock and
# deterministic after it, so it is the confirmation and 6C/6E/6F are the discriminating cells.
no_claim
rm -f "$FIX"/race.*
for i in 1 2 3; do
    ( claim_run '' "NDT_OWNER=racer-$i cmd_claim 5 'note G'" > "$FIX/race.$i" 2>&1 ) &
done
wait
check "🔴 exactly one of the three is told it holds the lab" "1" \
      "$(grep -lF "lab claimed by racer-" "$FIX"/race.* 2>/dev/null | wc -l)"
WINNER="$(cf owner)"
check "  and that one is the owner the file names"       "1" \
      "$(grep -cF "lab claimed by $WINNER" "$FIX/race.${WINNER#racer-}" 2>/dev/null)"

section "6H. 🔴 'ndt release' keeps the claim it removed, as .prev"
# `ndt claim` keeps one generation (6B above); `release` DELETED,
# and the two neighbours it was modelled on -- lab.handoff and round.baseline -- both rename. The
# objection to keeping it is that `.prev` could make a reader think somebody still holds the
# lab; it cannot, because `ndt status` reads the LIVE claim for that question and answers "none"
# after a release. What `.prev` answers is a different question -- who held it, and until when --
# which is asked after the fact more often than during.
rm -f "$(claim_file).prev"
mk_claim fixture-owner 3600 "the round that is ending"
OLD_EXP="$(cf expires)"
OUT="$(claim_run '' 'NDT_OWNER=fixture-owner cmd_release')"
check "release succeeds"                                 "RC=0" "$(grep -o 'RC=[0-9]*' <<<"$OUT")"
check "  the live claim is gone"                         "gone" \
      "$( [[ -f "$(claim_file)" ]] && echo present || echo gone )"
check "🔴 and it was kept, not deleted"                  "fixture-owner" "$(cprev owner)"
check "  with the expires nothing else can reconstruct"  "$OLD_EXP" "$(cprev expires)"
check "  and its note"                                   "the round that is ending" "$(cprev note)"
has   "  and release says where it went"                 "lab.claim.prev" "$OUT"
# --force takes the same path: it is the override for whose claim it is, not for keeping a copy.
rm -f "$(claim_file).prev"
mk_claim someone-else 3600 "their round"
OUT="$(claim_run '' 'NDT_OWNER=fixture-owner cmd_release --force')"
check "release --force succeeds"                         "RC=0" "$(grep -o 'RC=[0-9]*' <<<"$OUT")"
check "🔴 and keeps the claim it overrode"               "someone-else" "$(cprev owner)"
# 🔴 The other direction: with no claim held there is nothing to keep, and a no-op must not
# manufacture a `.prev` -- a reader would see a handover that never happened. Same reasoning as
# the round-baseline case in test_ndt_round_baseline.sh group 12: releasing a claim you never
# took says nothing about whose round is running.
no_claim
rm -f "$(claim_file).prev"
OUT="$(claim_run '' 'NDT_OWNER=fixture-owner cmd_release')"
has   "release with no claim says so"                    "no claim to release" "$OUT"
check "🔴 and writes no .prev"                           "gone" \
      "$( [[ -f "$(claim_file).prev" ]] && echo present || echo gone )"
no_claim
rm -f "$(claim_file).prev"

section "6I. 🔴 'ndt status' says the claim changed hands"
# The acceptance run of this fix (2026-09-11 04:29:25): condition 1 PASSED
# -- `.prev` really is the claim that was replaced, checked field by field against the
# independent 118-point sampling record -- and CONDITION 2 FAILED. That run grepped the WHOLE of
# `ndt status` for prev|changed hands|took|handover|previous|was held: 0 hits. So the evidence
# was being kept and no interface mentioned it; a session arriving at 04:29 still could not see
# that the claim had been rewritten two minutes earlier without knowing to cat a file.
#
# 🔴 The row is printed whether or not a claim is live, because the person who needs it is the
# one who arrives AFTER the change. claim_line is stubbed to `none` in run_status, so nothing
# below can be coming from the live-claim row.
rm -f "$(claim_file).prev"
mk_claim first-owner 3600 "the round that ended"
OUT="$(claim_run '' 'NDT_OWNER=second-owner cmd_claim 5 "the next round"')"
check "a new owner claims an expired-or-free lab"        "RC=1" "$(grep -o 'RC=[0-9]*' <<<"$OUT")"
# A LIVE foreign claim is refused (6D), so the handover this row is about is the one that
# happens through the file: the previous claim expires or is released, and the next owner takes
# it. Written here in the two steps the machine really takes.
mk_claim first-owner -60 "the round that ended"
OLD_EXP="$(cf expires)"
OUT="$(claim_run '' 'NDT_OWNER=second-owner cmd_claim 5 "the next round"')"
check "  once it has lapsed, the next owner takes it"    "RC=0" "$(grep -o 'RC=[0-9]*' <<<"$OUT")"
check "  and the replaced claim is kept"                 "first-owner" "$(cprev owner)"
OUT="$(run_status)"
has   "🔴 status discloses the claim that was replaced"  "prev claim" "$OUT"
has   "  naming who held it"                             "first-owner" "$OUT"
has   "  and the file a reader can check for themselves" "lab.claim.prev" "$OUT"
has   "🔴 and that it CHANGED HANDS, with both names"    "changed hands: first-owner -> second-owner" "$OUT"
has   "  and when, from the record's own timestamp"      "prev claim" "$OUT"
# 🔴 The other direction, and it is what stops this row from being noise: the SAME owner
# re-claiming is a rewrite, not a handover. The lease-extension defect is a note corrected by
# re-claiming, which moved `expires` three hours out -- that is worth disclosing as a rewrite
# and calling it a handover would teach the reader to skip the row.
rm -f "$(claim_file).prev"
mk_claim same-owner -60 "a round"
OUT="$(claim_run '' 'NDT_OWNER=same-owner cmd_claim 5 "same owner again"')"
OUT="$(run_status)"
has   "the same owner re-claiming is still disclosed"    "prev claim" "$OUT"
hasnt "🔴 but it is NOT called changed hands"            "changed hands" "$OUT"
has   "  it is called a rewrite by the same owner"       "same owner" "$OUT"
# With no .prev at all there is no row: a machine nobody has claimed twice has nothing to say.
no_claim
rm -f "$(claim_file).prev"
OUT="$(run_status)"
hasnt "no .prev -> no handover row at all"               "prev claim" "$OUT"

section "6J. 🔴 one writer for the claim file, so the field order cannot be a function of who wrote"
# Noticed in passing: `lab.claim` and `lab.claim.prev` carried the five fields in
# DIFFERENT orders -- owner/expires/note/exclusive_cpu/measuring against
# owner/expires/exclusive_cpu/measuring/note -- because they came from two different writers.
# Harmless that night (the comparison was field by field), and it makes `diff lab.claim lab.claim.prev`
# or a hash comparison report a change forever, for two files that mean the same thing.
#
# claim_rewrite fixed the order for the note path (8C). This is the other writer: claim_take's
# own printf. There is now ONE, and the assertion is on the SOURCE -- a text check, said out
# loud, because two printfs that agree today are exactly what that run found and what drifts next.
check "🔴 exactly one place writes the five fields"      "1" \
      "$(grep -c "printf 'owner=%s" "$NDT")"
# ...and both paths still produce the documented order, driven rather than read.
no_claim
rm -f "$(claim_file).prev"
OUT="$(claim_run '' 'NDT_OWNER=fixture-owner NDT_MEASURING="cell 3/8" cmd_claim 5 "a note"')"
check "claim writes the header's order"                  "owner expires note exclusive_cpu measuring" \
      "$(sed 's/=.*//' "$(claim_file)" | tr '\n' ' ' | sed 's/ $//')"
claim_run '' 'NDT_OWNER=fixture-owner set_claim_note "corrected"' >/dev/null 2>&1
check "  and a note rewrite keeps it"                    "owner expires note exclusive_cpu measuring" \
      "$(sed 's/=.*//' "$(claim_file)" | tr '\n' ' ' | sed 's/ $//')"
check "  the declaration survived both"                  "cell 3/8" "$(cf measuring)"
# 🔴 And the copy kept for the next reader is BYTE-IDENTICAL, which is the check that run could not
# make that night: with two writers, comparing the files was guaranteed to report a difference.
# The same owner re-claiming, because a LIVE foreign claim is refused (6D) and this check is
# about the copy, not about who may take the lab.
BEFORE_SUM="$(sha256sum "$(claim_file)" | cut -d' ' -f1)"
OUT="$(claim_run '' 'NDT_OWNER=fixture-owner cmd_claim 5 "a second window"')"
check "  the re-claim succeeded"                         "RC=0" "$(grep -o 'RC=[0-9]*' <<<"$OUT")"
check "🔴 .prev is byte-identical to the claim it replaced" "$BEFORE_SUM" \
      "$(sha256sum "$(claim_file).prev" 2>/dev/null | cut -d' ' -f1)"
no_claim
rm -f "$(claim_file).prev"

# ==========================================================================================
# 7. measuring= was a declaration nothing enforced, and the refusal printed a
#    command that could not be pasted
# ==========================================================================================
# 🔴 The owner's own teardown, measured 2026-09-11 01:57:27-01:57:54. The claim
# said `measuring=reader nsr, do not tear down` (a work label left out of this and the quote
# below). The owner's own `ndt down` tore the fabric out, printed `clean`, exited 0, killed the
# declared reader, and never mentioned the field -- which then OUTLIVED the teardown that had
# killed the thing it described. cmd_down read
# foreign_claim and in_flight (iperf3 client, matrix.sh, measure.sh, cpu_probe.py) and nothing
# else, so the one channel a session has for "you cannot see what I am measuring" was read by
# `ndt check` alone.
#
# 🔴 The foreign refusal, measured 2026-09-11 01:56:53. It was right and its rescue line
# could not be used:
#     NDT_OWNER=overnight-0905 (until 02:36:24, reader running) ndt down
# `$held` is a DESCRIPTION, and bash reads `(until ...)` as a subshell. The same message never
# quoted the measuring= the claim declared, so the operator being refused could not see why.
#
# 🔴 THE DIRECTION THAT MATTERS: --force is the override and --deep is not one. A guard that
# any second flag turns off protects nothing, and `--deep` is the flag an operator reaches for
# when a teardown did not reach clean -- i.e. exactly when a declared measurement is most likely
# to still be running.

mk_claim_m() {  # <owner> <seconds-from-now> <note> <measuring>
    printf 'owner=%s\nexpires=%s\nnote=%s\nexclusive_cpu=no\nmeasuring=%s\n' \
        "$1" "$(( $(date +%s) + $2 ))" "$3" "$4" > "$(claim_file)"
}

# down_run [args] -- cmd_down against the fixture with the CLAIM READING REAL. The 2E runner
# above stubs foreign_claim out, which is right for the note and wrong here: who holds the lab
# and what they declared are what these cases are about.
#
# 🔴 Two things in here are load-bearing and were both wrong in the first draft of this block,
# each producing a rc 1 that looked like the refusal under test:
#   * NDT_OWNER is SET. Without it every claim is foreign (the safe default), so 7A's refusal
#     came from the foreign-claim guard and the declaration was never reached -- a green cell
#     over an unexercised branch.
#   * sudo returns 0. The real cmd_down reads the sweep's rc, so a sudo stub that
#     refuses makes down_rc 1 on every path and "the teardown runs" can never be observed.
#   * 🔴 STACK exists and succeeds (A1-b, 2026-09-12). cmd_down now reads `stack.sh down`'s exit
#     status too, and a STACK that is not there is bash's 127 -- a true red, because the first
#     step of the teardown did not run. Four cells here went red on that and every one of them
#     is about the CLAIM, not about the stack; a fixture that cannot reach "the teardown runs"
#     proves nothing about the declaration guard. That the failed stack half IS red is asserted
#     where it belongs: tests/shell/test_ndt_up_down_robust.sh section 13.
printf '#!/usr/bin/env bash\necho "  stopped kernel"\nexit 0\n' > "$FIX/stack-ok.sh"
chmod +x "$FIX/stack-ok.sh"
down_run() {
    bash -c "source '$NDT' >/dev/null 2>&1
REPO='$FIX'
CLAIM=\"\$REPO/.test_run/lab.claim\"
STACK='$FIX/stack-ok.sh'; LAB='$FIX/no-such-lab'
export NDT_OWNER=fixture-owner
sudo() { return 0; }
in_flight() { :; }
app_probe() { APP_STATE=not-running; }
cmd_clean() { return 0; }
wait_reaped() { return 0; }
# 🔴 THE PREMISE, stubbed 2026-09-12: cmd_down now reads what it is ABOUT before it
# acts, and none of bmv2_count / mn_count / topo_session / MANIFEST / the port table is redirected
# in this fixture -- so without this line these cells would ask THIS MACHINE whether a lab is up,
# and every rc below would depend on what somebody else left running. This group is about claims
# and declarations, so the premise it needs is: there was a lab here.
# (Double quotes are avoided in this block on purpose -- it is inside a bash -c "..." string.)
lab_subject() { echo 'the fixture fabric this teardown is about'; }
clear_up_target() { :; }
mark_teardown_start() { :; }
mark_teardown_end() { :; }
deep_sweep() { echo 'the deep sweep ran'; }
cmd_down $1
echo \"RC=\$?\"" 2>&1
}

section "7A. 🔴 the owner's own teardown honours the declaration"
mk_claim_m fixture-owner 3600 "teardown round" "reader nsr, do not tear down"
OUT="$(down_run '')"
check "a declared measurement refuses the teardown, rc 5" "RC=5" "$(grep -o 'RC=[0-9]*' <<<"$OUT")"
has   "  and the refusal reads the declaration back"     "reader nsr, do not tear down" "$OUT"
has   "  naming the field it came from"                  "measuring=" "$OUT"
hasnt "🔴 and the teardown never started"                "[1/3]" "$OUT"
check "  the declaration is still there to be read"      "reader nsr, do not tear down" "$(cf measuring)"

section "7B. 🔴 --deep is not an override; --force is"
OUT="$(down_run '--deep')"
check "🔴 --deep does not override a declaration"        "RC=5" "$(grep -o 'RC=[0-9]*' <<<"$OUT")"
hasnt "  and no deep sweep ran"                          "the deep sweep ran" "$OUT"
mk_claim_m fixture-owner 3600 "teardown round" "reader nsr, do not tear down"
OUT="$(down_run '--force')"
check "--force tears down anyway"                        "RC=0" "$(grep -o 'RC=[0-9]*' <<<"$OUT")"
has   "  and says what it went through"                  "declared" "$OUT"

section "7C. an empty declaration declares nothing, and an expired claim declares nothing"
mk_claim_m fixture-owner 3600 "control" ""
OUT="$(down_run '')"
check "🔴 nothing declared: the teardown runs"           "RC=0" "$(grep -o 'RC=[0-9]*' <<<"$OUT")"
hasnt "  and no declaration is discussed"                "measuring=" "$OUT"
mk_claim_m fixture-owner -60 "expired" "a run that is over"
OUT="$(down_run '')"
check "🔴 an expired claim holds nothing, so it declares nothing" "RC=0" "$(grep -o 'RC=[0-9]*' <<<"$OUT")"

section "7D. 🔴 the rescue command the refusal prints has to parse"
mk_claim_m other-session 3600 "their round" "their matrix, cell 3/8"
OUT="$(down_run '')"
check "a foreign claim refuses the teardown"             "RC=5" "$(grep -o 'RC=[0-9]*' <<<"$OUT")"
RESCUE="$(grep -F 'NDT_OWNER=' <<<"$OUT" | head -1 | sed 's/^[[:space:]]*XX[[:space:]]*//;s/^[[:space:]]*//')"
check "🔴 that line parses as shell -- it is printed to be pasted" "0" \
      "$(bash -n -c "$RESCUE" 2>/dev/null; echo $?)"
check "  it is the command and only the command"         "NDT_OWNER=other-session ndt down" "$RESCUE"
check "🔴 no NDT_OWNER= line carries the description"    "0" \
      "$(grep -F 'NDT_OWNER=' <<<"$OUT" | grep -cF '(until')"
has   "  which is printed on its own line instead"       "until " "$OUT"
has   "🔴 and the foreign refusal quotes the declaration" "their matrix, cell 3/8" "$OUT"

# 🔴 The direction a smaller fix would miss: deleting the "(until ...)" from that line leaves it
# unpasteable for any owner name with a space in it, and owner is free text by design.
mk_claim_m 'weird (owner) name' 3600 "their round" ""
OUT="$(down_run '')"
RESCUE="$(grep -F 'NDT_OWNER=' <<<"$OUT" | head -1 | sed 's/^[[:space:]]*XX[[:space:]]*//;s/^[[:space:]]*//')"
check "🔴 an owner name with spaces and parens still parses" "0" \
      "$(bash -n -c "$RESCUE" 2>/dev/null; echo $?)"

# ==========================================================================================
# 8. the note that failed silently (G-31), the declaration that outlived its teardown, and the
#    field that moved to the end of the file
# ==========================================================================================
# 🔴 G-31, measured 2026-09-11 01:55:07 against 01:59:53 (an `ndt up ovs 4` run and the
# claim's timeline). The same `ndt up ovs 4`, twice: run by the owner it rewrote the note
# to "in use: ..."; run with NDT_OWNER UNSET it changed nothing and said nothing, because
# set_claim_note returns 1 for a claim that is not yours and claim_note_up threw that away
# (`return 0`, no warn). So the note went on describing the previous round while a fabric was
# being built -- I-4 again, in the two arms where the note matters most.

section "8A. 🔴 an 'ndt up' that could not write the note says so"
mk_claim fixture-owner 3600 "$I4_NOTE"
OUT="$(claim_run '' 'NDT_OWNER=fixture-owner claim_note_up "ovs 4"')"
hasnt "our own live claim: written, and nothing is warned" "NOT updated" "$OUT"
mk_claim other-session 3600 "$I4_NOTE"
OUT="$(claim_run '' 'NDT_OWNER=fixture-owner claim_note_up "ovs 4"')"
has   "🔴 a live claim we do not hold: warned, not swallowed" "NOT updated" "$OUT"
has   "  quoting the sentence that is still standing"    "$I4_NOTE" "$OUT"
has   "  and naming who holds the lab"                   "other-session" "$OUT"
check "  the note itself is unchanged"                   "$I4_NOTE" "$(cf note)"
OUT="$(claim_run '' 'unset NDT_OWNER; claim_note_up "ovs 4"')"
has   "🔴 NDT_OWNER unset -- the 01:55 arm -- is warned too" "NOT updated" "$OUT"
no_claim
OUT="$(claim_run '' 'NDT_OWNER=fixture-owner claim_note_up "ovs 4"')"
hasnt "🔴 no claim at all: silent, there is nothing to narrate" "NOT updated" "$OUT"
mk_claim fixture-owner -60 "$I4_NOTE"
OUT="$(claim_run '' 'NDT_OWNER=fixture-owner claim_note_up "ovs 4"')"
hasnt "  and an expired claim holds nothing, so it says nothing" "NOT updated" "$OUT"

section "8B. 🔴 the teardown clears the declaration it tore down"
mk_claim_m fixture-owner 3600 "in use: ndt up ovs 4" "reader nsr"
OUT="$(down_run '--force')"
check "the forced teardown succeeds"                     "RC=0" "$(grep -o 'RC=[0-9]*' <<<"$OUT")"
check "🔴 measuring= is empty afterwards"                "" "$(cf measuring)"
has   "  and the note records that this down cleared it" "cleared measuring" "$(cf note)"
has   "  while still saying the lab came down"           "down at " "$(cf note)"
has   "  and that the claim was kept"                    "claim kept" "$(cf note)"

section "8C. 🔴 the field order is fixed, whoever writes"
mk_claim_m fixture-owner 3600 "first note" "a run"
claim_run '' 'NDT_OWNER=fixture-owner set_claim_note "second note"' >/dev/null 2>&1
check "the note was rewritten"                           "second note" "$(cf note)"
check "🔴 and note did not migrate to the last line"     "owner expires note exclusive_cpu measuring" \
      "$(sed 's/=.*//' "$(claim_file)" | tr '\n' ' ' | sed 's/ $//')"
check "  the declaration survived the rewrite"           "a run" "$(cf measuring)"
check "  and so did exclusive_cpu"                       "no" "$(cf exclusive_cpu)"
# 🔴 A rewrite that knows only five fields DROPS what another script wrote -- and this tool's
# own header invites that writer ("any script may write the file directly").
printf 'x_extra=kept by another writer\n' >> "$(claim_file)"
claim_run '' 'NDT_OWNER=fixture-owner set_claim_note "third note"' >/dev/null 2>&1
check "  a field another script wrote is carried through" "kept by another writer" "$(cf x_extra)"

no_claim
rm -f "$(claim_file).prev" "$(claim_file).lock" "$FIX/fc.n" "$FIX"/race.*

# ==========================================================================================
# 9. Two sentences that describe the tool wrongly
# ==========================================================================================

section "9A. 'these survive ndt down' was disproved by the same round's ndt down"
# Measured 2026-09-11 01:56:27-01:57:54. Two `ndt apps nsr` in the same second left two processes and two
# pidfiles naming different ones; `ndt status` printed "these survive 'ndt down'", and the
# `ndt down` in that SAME round printed "nsr is running untracked (pid 2666802 2666801) --
# stopping it by pid" and killed both (`ps` counted 0 afterwards).
# cmd_down's [0/3] gate is app_probe, not app_running, so an untracked app is precisely the one
# it does stop -- and that was a deliberate change (G-6).
status_untracked() {
    bash -c "source '$NDT' >/dev/null 2>&1
$STUBS
app_probe() { APP_STATE=pidfile-lost-but-alive; APP_LIVE_PIDS=(2666802 2666801); }
cmd_status
echo \"RC=\$?\"" 2>&1
}
OUT="$(status_untracked)"
has   "the untracked row is still printed"               "no pidfile names them" "$OUT"
hasnt "🔴 the sentence that round's teardown disproved is gone" "these survive 'ndt down'" "$OUT"
has   "🔴 and it says what a teardown really does to them" "'ndt down' does stop these" "$OUT"
has   "  with the reason it can"                         "scans" "$OUT"
has   "  and why to stop them now anyway"                "keep polling" "$OUT"
hasnt "  and makes no exception for an app it can look inside" "cannot be looked inside" "$OUT"
# [Co-developed with claude code -- Adam] An app nobody can look inside is counted, and not signalled.
OUT="$(bash -c "source '$NDT' >/dev/null 2>&1
$STUBS
app_probe() { APP_STATE=pidfile-lost-but-alive; APP_LIVE_PIDS=(2666802)
              [[ \$1 != nsr ]] || APP_ATTRIB_BLIND=\"\${APP_ATTRIB_BLIND:+\$APP_ATTRIB_BLIND; }nsr pid 2666802: cannot read /proc/2666802/cwd\"; }
cmd_status" 2>&1)"
has   "🔴 an app that cannot be looked inside is excepted" "not nsr: it cannot be looked inside, so neither command signals it" "$OUT"
hasnt "  and only that one"                              "not te: it cannot be looked inside" "$OUT"
# 🔴 The sentence is checked against the code, not only against itself: a text-only assertion
# would go on passing if cmd_down went back to the pidfile.
check "  cmd_down still stops an untracked app by pid"   "1" \
      "$(grep -c 'warn "\$a is running untracked' "$NDT")"

section "9B. G-32: the help says what a claim blocks, and that the API reports it"
# [Co-developed with claude code -- Adam] G-32. A claim blocks only the `ndt` verbs; the northbound API
# does not refuse a write because of it (a loop calling install_flow_entry got http 200 through its
# own claim's expiry and through another owner taking the claim, measured 2026-09-11). Since G-32
# the API does report it: the reply of each flow, group, meter and link-injection write carries a
# lab_claim object, and POST /ndt/p4/table_entry carries it in the X-NDTwin-Lab-Claim header. The help used to say the API
# caller gets no signal at all; what it must not do now is say that, or leave a reader believing
# a claim blocks the API.
has   "  the help scopes the claim to this tool's own verbs" "claim only blocks the 'ndt'" "$HELP"
# The help wraps its lines, so the claim about refusing is read from the help flattened to one
# line: read line by line, a needle that starts after the "not" cannot see the "not".
HELP_FLAT="$(tr -s ' \n' '  ' <<<"$HELP")"
has   "🔴 and says the API does not refuse because of it"  "the northbound API does not refuse a write because of it" "$HELP_FLAT"
has   "🔴 and that the API reports the claim in a lab_claim object" "carries a lab_claim object" "$HELP"
has   "  with the header the P4 write carries it in"      "X-NDTwin-Lab-Claim" "$HELP"
has   "  and that reading it is the caller's job"          "Reading it is the caller's job" "$HELP_FLAT"
has   "🔴 and that only an active claim naming the caller is a lab it holds" "unless it says active and names you, do not count the lab as yours" "$HELP_FLAT"
hasnt "🔴 the help no longer says the API caller gets no signal" "no signal at all" "$HELP_FLAT"
hasnt "🔴 nor that nothing will tell the reader"           "nothing will tell you" "$HELP_FLAT"
# The user guide carries the same fact. Asserted here rather than nowhere; note that the mutation
# gate copies only ndt, so these cells are not mutation-protected.
GUIDE="${GUIDE_UNDER_TEST:-$HERE/../../doc/2026-11-05_user-guide.md}"
check "  the user guide is readable from here"          "yes" \
      "$( [[ -r "$GUIDE" ]] && echo yes || echo no )"
# The guide wraps its lines too; the reading rule is read from it flattened, as the help is above.
GUIDE_FLAT="$(tr -s ' \n' '  ' < "$GUIDE" 2>/dev/null)"
has   "🔴 and the user guide's claim section says the API reports it" "carries a \`lab_claim\` object" "$(cat "$GUIDE" 2>/dev/null)"
has   "  and that it does not refuse a write"             "does not refuse a write because of it" "$(cat "$GUIDE" 2>/dev/null)"
has   "🔴 and the guide's reading rule names the state, and what not to assume" \
      "Unless the object says \`active\` and names you, do not count the lab as yours" "$GUIDE_FLAT"
has   "  and leaves what to do then to the caller"       "do not count the lab as yours. What to do then is the caller's job." "$GUIDE_FLAT"
hasnt "🔴 and the guide no longer says nothing signals a lapse" "Nothing signals a lapse" "$(cat "$GUIDE" 2>/dev/null)"
# Text checks against the kernel source, not behaviour checks: they catch a rename of the two names
# the help quotes (the header and the reply key). That the kernel really adds the key to a write
# reply is tests/test_HttpSessionRouting.cpp's and mutate_lab_claim_on_writes.sh's to show.
# SRC can be pointed at a copy by a caller that wants to see these cells red.
SRC="${HTTPSESSION_UNDER_TEST:-$HERE/../../src/ndt_core/http/HttpSession.cpp}"
check "  the kernel source is readable from here"        "yes" \
      "$( [[ -r "$SRC" ]] && echo yes || echo no )"
check "  (text check) the kernel source still names the key the help quotes, lab_claim" "yes" \
      "$( (( $(grep -cF '["lab_claim"]' "$SRC" 2>/dev/null) >= 1 )) && echo yes || echo no )"
check "  (text check) and still names the header the help quotes, X-NDTwin-Lab-Claim" "yes" \
      "$( (( $(grep -cF '"X-NDTwin-Lab-Claim"' "$SRC" 2>/dev/null) >= 1 )) && echo yes || echo no )"

section "9C. the help names what the parsers accept, and says it as they do"
# [Co-developed with claude code -- Adam] The help told users any size works with 'ndt up p4 N',
# quoted a sampling rate and shortfall the code no longer runs at, and left out flags and variables
# the parsers read. Each sentence below is read from the help flattened to one line (it wraps).
HELP_FLAT="$(tr -s ' \n' '  ' <<<"$HELP")"
# 'ndt up p4 N': host_count_buildable takes a multiple of 4, at least 4. Driven, not grepped.
hcb() { bash -c "source '$NDT' >/dev/null 2>&1; host_count_buildable $1 >/dev/null 2>&1; echo \$?"; }
check "  the parser takes 8 hosts"                       "0" "$(hcb 8)"
check "  and refuses 6, 2 and 0"                         "1 1 1" "$(hcb 6) $(hcb 2) $(hcb 0)"
hasnt "🔴 the help no longer says any other size works"  "For any other size, name the plane: 'ndt up p4 N'." "$HELP_FLAT"
has   "🔴 it says N is a multiple of 4, at least 4"      "'ndt up p4 N', where N is a multiple of 4 and at least 4" "$HELP_FLAT"
# [Co-developed with claude code -- Adam] The second condition: after the size rule, up_p4 refuses a size
# setting/ holds no P4 model of ("no P4 topology model in setting/ has <n> hosts."). Driven: 8 passes the
# size rule and finds no model; the sizes that ship are read from setting/ by the code's own lister.
# ndt takes REPO from its own location, and the mutation gate runs this suite against a copy of ndt
# outside the checkout; so REPO is pointed at this checkout's tree after the source, the way the
# fixture cells point it at $FIX.
TREE="$(cd "$HERE/../.." && pwd)"
tfh() { env -u NDT_TOPO bash -c "source '$NDT' >/dev/null 2>&1; REPO='$TREE'; t=\$(topo_for_hosts $1 p4 2>/dev/null); echo \${t##*/}"; }
check "  setting/ holds a P4 model of 4 hosts"           "StaticNetworkTopologyP4_10Switches_4Hosts.json" "$(tfh 4)"
check "  🔴 and none of 8, which the size rule takes"    "" "$(tfh 8)"
check "  the P4 models that ship are 4 and 128"          "4, 128" \
      "$(bash -c "source '$NDT' >/dev/null 2>&1; REPO='$TREE'; model_sizes p4")"
check "  (text check) the refusal that follows it is still there" "1" \
      "$(grep -cF 'err "no P4 topology model in setting/ has $hosts hosts."' "$NDT")"
# Its advice, driven: 8 has an OVS model in setting/ (the exact file name the advice derives from), 12
# has none, so only 8 gets the derive command.
nma() { bash -c "source '$NDT' >/dev/null 2>&1; REPO='$TREE'; no_p4_model_advice $1" 2>&1; }
NMA8="$(nma 8)"; NMA12="$(nma 12)"
has   "  the advice for 8 prints the derive command"     "python3 tools/test_workflow/derive_p4_topology_json.py" "$NMA8"
has   "  from the OVS model of that size"                "setting/StaticNetworkTopologyOVS_10Switches_8Hosts.json" "$NMA8"
hasnt "  🔴 the advice for 12 has no derive command"     "derive_p4_topology_json.py" "$NMA12"
has   "  and says there is nothing to derive from"       "so there is nothing to derive one from" "$NMA12"
hasnt "🔴 the help no longer gives the size rule as the whole condition" \
      "(the hosts split over s1-s4); any other N is refused before anything is built." "$HELP_FLAT"
has   "🔴 it names the model condition, and what ships"  "(the hosts split over s1-s4) and setting/ holds a P4 model of N hosts (4 and 128 ship; when setting/ has an OVS model of that size, the refusal prints the command that derives the P4 one)." "$HELP_FLAT"
has   "  and that any other N is refused"                "derives the P4 one). Any other N is refused before anything is built." "$HELP_FLAT"
# The usage error of 'ndt up', through the dispatch. The path from `up` to that `exit 2` is
# up_take_app_flag and resolve_up_target, both pure: no claim, no run marker, no sudo, no write. It runs
# from a copy of ndt and its tables inside $FIX, so ndt's REPO is $FIX and not a checkout.
mkdir -p "$FIX/tools/test_workflow"
for f in "$(dirname "$NDT")"/{ports.sh,sudo_surface.sh,components.env}; do
    [[ -e "$f" ]] && cp "$f" "$FIX/tools/test_workflow/"
done
cp "$NDT" "$FIX/tools/test_workflow/ndt"
UP6="$(cd "$FIX" && NDT_OWNER=fixture-owner bash "$FIX/tools/test_workflow/ndt" up 6 2>&1; echo "RC=$?")"
check "  'ndt up 6' is a usage error"                    "RC=2" "$(tail -1 <<<"$UP6")"
has   "🔴 it tells the user to name the plane with N"    "For any other size, name the plane: ndt up p4 N," "$UP6"
has   "  and what N may be, both conditions"             "where N is a multiple of 4, at least 4, and setting/ holds a P4 model of N hosts." "$UP6"
hasnt "🔴 and no longer echoes the size it was given"    "p4 6" "$UP6"
hasnt "  nor gives the size rule alone"                  "where N is a multiple of 4 and at least 4." "$UP6"
has   "  it names --telemetry, P4 only"                  "[--telemetry auto|none|cooperative|link]   (p4 only)" "$UP6"
check "  🔴 and it wrote nothing under its REPO's .test_run" "" \
      "$(cd "$FIX/.test_run" && find . -newer "$FIX/tools/test_workflow/ndt" -print 2>/dev/null | grep -v '^\.$')"
# --telemetry: the words come from the code's own list.
TWORDS="$(bash -c "source '$NDT' >/dev/null 2>&1; echo \"\$TELEMETRY_WORDS\"" | tr ' ' '|')"
check "  the code's telemetry words"                     "auto|none|cooperative|link" "$TWORDS"
has   "🔴 the up entry names --telemetry and its words"  "ndt up p4 ... --telemetry $TWORDS" "$HELP"
has   "  and says what it chooses"                       "where each bmv2 switch's sFlow samples come from" "$HELP_FLAT"
has   "  and its default"                                "(default: what the package declares, else auto)" "$HELP_FLAT"
has   "  and that the OVS plane refuses it"              "else auto). A P4 flag, like --app: on the OVS plane it is a usage error (2)" "$HELP_FLAT"
# 'ndt check': both planes sample 1 in 256; the help quoted 1/1024 and the shortfall measured there.
hasnt "🔴 the check entry no longer quotes 1/1024"       "1/1024" "$HELP"
hasnt "🔴 nor the shortfall measured at it"              "24.8%" "$HELP"
has   "  it still says why under-counting stays 0"       "sampling under-reports on a healthy fabric" "$HELP_FLAT"
has   "  and where the rate in force is printed"         "the lines under the ratio name the rate in force and, where it was measured, the shortfall to expect at it" "$HELP_FLAT"
# Driven: a measured rate gets its shortfall, a rate that was not measured gets none.
crl() { bash -c "source '$NDT' >/dev/null 2>&1; check_rate_lines $1 ovs" 2>&1; }
has   "  at 1/256 the rate lines give the shortfall"     "at 1/256 the twin under-reports by" "$(crl 256)"
has   "  at a rate nobody measured they give none"       "no reference measurement for this rate" "$(crl 100)"
# [Co-developed with claude code -- Adam] On a fabric whose switches run an app package's own
# pipeline the expectation above is not applied; the help says so.
has   "🔴 the check entry says a package pipeline gets no calibration expectation" "On a fabric brought up from an app package that runs its own pipeline on at least one switch ('package pipeline' in 'ndt status') the sample rate line reads n/a (package pipeline), and one line under it says the calibration expectation was not measured with this fabric's pipeline and is not applied there." "$HELP_FLAT"
has   "  check [--force] and NDT_CHECK_SECS"             "check [--force]" "$HELP"
has   "  --force runs it over a declared measurement"    "--force runs it over a measurement the claim declares (measuring=), which it otherwise refuses (1)." "$HELP_FLAT"
has   "  NDT_CHECK_SECS changes the window"              "NDT_CHECK_SECS=<s> changes how long it samples (default 8 s)" "$HELP_FLAT"
check "  (text check) cmd_check reads NDT_CHECK_SECS with a default of 8" "yes" \
      "$( (( $(grep -cF '${NDT_CHECK_SECS:-8}' "$NDT") >= 1 )) && echo yes || echo no )"
# down / release --force
has   "🔴 the down entry names --force"                  "down [--deep] [--force]" "$HELP"
has   "  and what it goes past"                          "--force goes past somebody else's claim, a declared measurement and a measurement in flight (see 5, below)." "$HELP_FLAT"
has   "🔴 the release entry names --force"               "release [--force]" "$HELP"
has   "  and what it releases past"                      "--force: release it even when the claim is somebody else's, or the P4 host knob is not where this round started" "$HELP_FLAT"
check "  (text check) cmd_down's parser takes --force"   "1" \
      "$(grep -cF -- '--force) force=--force ;;' "$NDT")"
# apps status, and the rc of 'apps stop'
has   "🔴 the apps entry names 'ndt apps status'"        "ndt apps status -- what is running; starts nothing, exit 0 (a bare 'ndt apps' that is not on a terminal is the same)" "$HELP_FLAT"
has   "🔴 and the rc of 'apps stop'"                     "ndt apps stop: exit 0 at least one was running and is now stopped; 1 one could not be stopped; 2 none of them was running" "$HELP_FLAT"
# The claim's two declarations, and the claim file's fields
has   "🔴 the claim entry names NDT_MEASURING"           "NDT_MEASURING='<what>' ndt claim ... declares a measurement" "$HELP_FLAT"
has   "  and who reads it"                               "'ndt check' and 'ndt down' refuse while it is declared (--force goes past), 'ndt status' shows it, and a teardown by the claim's owner that goes through clears it." "$HELP_FLAT"
hasnt "🔴 not every teardown clears it"                  "and a teardown that goes through clears it" "$HELP_FLAT"
has   "🔴 and NDT_EXCLUSIVE_CPU"                         "NDT_EXCLUSIVE_CPU=1 ndt claim ... declares that no heavy local job may overlap the claim" "$HELP_FLAT"
has   "  and that nothing enforces it"                   "nothing enforces it: 'ndt status' shows it beside load1, and 'ndt status --check' counts a load1 over 1.5 per core as a problem." "$HELP_FLAT"
has   "🔴 the claim-file line carries exclusive_cpu= and measuring=" "exclusive_cpu=<optional: yes|no>   measuring=<optional>" "$HELP"
# A program started by hand from examples/
has   "🔴 the down entry says a hand-run program is not stopped" "A program started by hand from examples/ has no pidfile, so 'ndt down' does not stop it and its exit code does not count it" "$HELP_FLAT"
has   "  and quotes how it is named"                     "'hand-run: still running, not started by ndt, NOT stopped', with its pid) and acts on the next fabric; stop it with 'kill <pid>'." "$HELP_FLAT"
check "  (text check) the sentence it quotes is the one hand_run_warn prints" "1" \
      "$(grep -cF 'warn "hand-run: still running, not started by ndt, NOT stopped' "$NDT")"
hasnt "🔴 the help no longer says 'ndt up' names it the same way" "names one the same way" "$HELP_FLAT"
has   "  'ndt up' warns about it in its own words"       "'ndt up' warns about one before it builds ('hand-run: pid <pid> ...', and does not stop it either), and 'ndt status' shows it in a 'hand-run' row." "$HELP_FLAT"
check "  (text check) the words it quotes are the ones 'ndt up' prints" "1" \
      "$(grep -cF 'warn "hand-run: pid $pid  ${e#* }"' "$NDT")"

section "9D. the help points at the user guide for what was run on a live fabric"
# [Co-developed with claude code -- Adam] Two help passages ended with "Not yet verified on a live
# fabric" after the user guide recorded live runs of what they describe: the wait of 'ndt apps
# stop' (with te, not with energy or sim; section 4.8) and the dating of rules against an app's
# window (some cases; section 4.5 says which). Each passage now points at its section. Read
# flattened, as the help wraps; the sentence before each note is pinned so the rest stays as it was.
HELP_FLAT="$(tr -s ' \n' '  ' <<<"$HELP")"
hasnt "🔴 apps stop: the help no longer says its wait was not run live" \
      "The exit code does not change. Not yet verified on a live fabric." "$HELP_FLAT"
has   "🔴 apps stop: it says the wait ran live with te, not energy or sim, and points at 4.8" \
      "Run on a live fabric with te, not with energy or sim (user guide, section 4.8)." "$HELP_FLAT"
has   "  apps stop: the sentences before the note are unchanged" \
      "such a stop takes at least 10 s longer, also on an idle fabric. The exit code does not change. Run on" "$HELP_FLAT"
hasnt "🔴 window dating: the help no longer says none of it was run live" \
      "With no app window nothing is asked. Not yet verified on a live fabric." "$HELP_FLAT"
has   "🔴 window dating: it points at section 4.5 for what ran live" \
      "With no app window nothing is asked. The user guide, section 4.5, says what was run on a live fabric." "$HELP_FLAT"
has   "  window dating: the sentence before the note is unchanged" \
      "or has no boot id. With no app window nothing is asked. The user guide" "$HELP_FLAT"

section "9E. the help of status --check and of the verdict script points at the user guide too"
# [Co-developed with claude code -- Adam] Two more help passages ended with "Not yet verified on a
# live fabric" after the user guide recorded live runs of what they describe: the rule that
# 'ndt status --check' found and could not date (section 4.5) and the verdict script
# orphans_verdict.sh (section 4.8). Each now points at its section. The pointer cells carry the
# sentence before the note, because the pointer of the window dating passage ("section 4.5") is
# already in the help and a bare match could pass for the wrong reason.
hasnt "🔴 status --check: the help no longer says its undated-rule paragraph was not run live" \
      "with no such rule, is not a problem. Not yet verified on a live fabric." "$HELP_FLAT"
has   "🔴 status --check: it points at section 4.5 for what was run live" \
      "with no such rule, is not a problem. The user guide, section 4.5, says what was run on a live fabric." "$HELP_FLAT"
has   "  status --check: the sentence before the note is unchanged" \
      "a question it could not answer, with no such rule, is not a problem. The user guide" "$HELP_FLAT"
hasnt "🔴 verdict script: the help no longer says it was not run live" \
      "when a dated rule or a held lock was found too. Not yet verified on a live fabric." "$HELP_FLAT"
has   "🔴 verdict script: it points at section 4.8 for what was run live" \
      "when a dated rule or a held lock was found too. The user guide, section 4.8, says what was run on a live fabric." "$HELP_FLAT"
has   "  verdict script: the sentence before the note is unchanged" \
      "NOT CLEAN (its code 1) when a dated rule or a held lock was found too. The user guide" "$HELP_FLAT"

section "9F. the help says it is the computed path the twin lacks when a package has no route role"
# [Co-developed with claude code -- Adam] The paragraph on --role-ipv4-route said the twin "will
# show no flow paths" for a fabric whose forwarding table NDTwin cannot follow. What NDTwin cannot
# do there is compute them (`computed_path`); `path` can still show the links a flow was sampled
# on. The cells carry the words before the sentence, so the match is this paragraph's.
hasnt "🔴 up --app: the help no longer says the twin will show no flow paths" \
      "none or several the package has no role, and the twin will show no flow paths" "$HELP_FLAT"
has   "🔴 up --app: it says the twin will compute no flow paths (computed_path)" \
      "none or several the package has no role, and the twin will compute no flow paths (computed_path) for this fabric unless its forwarding table uses NDTwin's own names or you name a route" "$HELP_FLAT"

section "9G. the help follows a live run on 2026-12-18"
# [Co-developed with claude code -- Adam] Three help passages ended with a note that what they
# describe was not verified on a live fabric: the package-pipeline lines of 'ndt check', the
# telemetry knob that 'ndt down' removes, and the 'kept the app package knob' line of a standalone
# 'ndt clean'. A run on 2026-12-18 showed all of the first, so its note is gone. It showed only some
# cases of the other two, so their notes point at the user guide, section 4.9, which says what was
# run and what was not (as 9D/9E). Each cell joins the last words of its passage to what now follows
# them, so it passes only for that passage, whatever the rest of the help says; the pointer is the
# same for both, so a bare match on it could pass for the wrong passage.
has   "🔴 check: the help no longer says its package-pipeline lines were not seen live" \
      "the calibration expectation was not measured with this fabric's pipeline and is not applied there. 🔴 rc 0 ALSO MEANS" "$HELP_FLAT"
has   "🔴 down: the telemetry knob passage points at section 4.9 for what was run live" \
      "A knob it cannot remove is said, and does not change the exit code. The user guide, section 4.9, says what was run on a live fabric." "$HELP_FLAT"
has   "🔴 up --app: the kept app package knob passage points at section 4.9 for what was run live" \
      "prints one line that begins 'kept the app package knob'. The user guide, section 4.9, says what was run on a live fabric. A rolled-back" "$HELP_FLAT"

# [Co-developed with claude code -- Adam] the stub's closing check (lib_probe_stub.sh)
check "🔴 every sudo went to this suite's stub and was an allow-listed read-only probe" "" "$(probe_stub_outside 2>&1 | sort | uniq -c | sed 's/^ *//' | paste -sd';' -)"
# --- done ---------------------------------------------------------------------------------
printf '\nRan %d checks, %d failed\n' "$((PASS+FAIL))" "$FAIL"
[[ "$FAIL" -eq 0 ]] || exit 1
exit 0
