#!/usr/bin/env bash
#
# Mutation gate for tests/shell/test_ndt_status_check_baseline.sh.
#
# [Co-developed with claude code -- Adam]
#
# Each mutation puts back one piece of the false-red and false-green defect -- the `ndt status --check` that reported a healthy
# 4-host OVS fabric as "the kernel graph does not match the topology file" because its baseline
# came from a P4-only knob, and that went green comparing an OVS fabric against a P4 model file
# because its whole comparison was (hosts, edges) -- and must turn its named case red. A
# mutation nobody catches means that case proves nothing.
#
# 🔴 Two directions, because "compare more things" has wrong answers that look like fixes. The
# mutations labelled (widening) are the ones that stay GREEN where the suite requires RED: a
# --check that compares nothing at all, one that treats a missing baseline as a pass, one that
# prints every comparison and reports no difference. Each of those satisfies every "did it go
# red on the broken fixture" question a fires-only gate asks, and each would put back exactly
# the property that defect is about -- a check with no discriminating power that looks like a check.
#
# 🔴 THE WIRING IS MUTATED TOO (M6/M7/M8). The record can exist, be readable, and be compared
# correctly while nothing ever writes it; --check then answers "could not check" for ever and
# every case above it still passes. Existence is not wiring, so the calls in up_ovs, up_p4 and
# cmd_down are deleted here and the suite has to notice.
#
# 🔴 Guards its own baseline: mutations are applied to COPIES in a temp dir and the test is
# pointed at them with NDT_UNDER_TEST. tools/test_workflow/ndt is never written -- another
# session may be executing it right now -- and the sha256 lines at the bottom say so.
#
# 🔴 A mutant directory carries ports.sh and sudo_surface.sh too. ndt sources both from beside
# itself, so a copy without them exits 2 at source time and every case goes red for a reason
# that has nothing to do with the mutation.
#
# 🔴 A mutation that will not apply, a non-unique anchor, or the WRONG case going red counts as
# SURVIVOR -- never as skipped.
#
# Exit: 0 every mutation caught, 1 a mutation survived, 2 refused (baseline red / harness),
#       3 the file under test changed while the gate ran.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
NDT="$REPO/tools/test_workflow/ndt"
TEST="$HERE/test_ndt_status_check_baseline.sh"
SURFACE="$REPO/tools/test_workflow/sudo_surface.sh"   # the copy beside each mutant ndt
BK=$(mktemp -d "${TMPDIR:-/tmp}/ndt-checkbase-mutate-XXXXXX")
trap 'rm -rf "$BK"' EXIT
BASE_NDT=$(sha256sum "$NDT" | cut -d' ' -f1)

SURVIVORS=0
MUTATIONS=0

GUIDE="$REPO/doc/2026-11-05_user-guide.md"   # the copy beside each mutant ndt; the suite reads the note quoted in it
run_against() { NDT_UNDER_TEST="$1/ndt" GUIDE_UNDER_TEST="$1/$(basename "$GUIDE")" timeout 600 bash "$TEST" 2>&1; }

report() {   # $1 = mutation name, $2 = mutant dir, $3 = case that must fail
    local out rc
    MUTATIONS=$((MUTATIONS+1))
    out=$(run_against "$2"); rc=$?
    if [[ "$rc" -ne 0 ]] && grep -qF "FAILED   $3" <<<"$out"; then
        printf '  caught   %-58s (%s went red)\n' "$1" "$3"
    else
        SURVIVORS=$((SURVIVORS+1))
        printf '  SURVIVED %-58s (%s stayed green -- that case proves nothing)\n' "$1" "$3"
        grep -E '^  FAILED|^Ran ' <<<"$out" | sed 's/^/             /'
    fi
}

# A mutant is a whole directory: ndt sources ports.sh and sudo_surface.sh from beside itself, so
# they travel with it, unmutated. The anchor must be unique, so a mutation cannot quietly land
# somewhere other than where it is described.
#
# The parameters are NAMED rather than used positionally so tests/shell/check_gate_anchors.py can
# read this gate: it learns which argument is the anchor and which is the file from this
# function's own `local ... file="$2" old="$3"` line. A gate it cannot read is a gate it is not
# checking -- and the shape this file was first written in (the
# mutate_ndt_up_target.sh style, anchors in heredoc files) is one it reports as NO-ANCHORS.
mutant() {   # $1 = label, $2 = file to mutate, $3 = the anchor, $4 = its replacement
    local label="$1" file="$2" old="$3" new="$4"
    local d="$BK/$label"; mkdir -p "$d"
    cp "$NDT" "$d/ndt"; chmod +x "$d/ndt"
    cp "$REPO/tools/test_workflow/ports.sh" "$d/ports.sh"
    cp "$REPO/tools/test_workflow/sudo_surface.sh" "$d/sudo_surface.sh"
    cp "$REPO/tools/test_workflow/components.env" "$d/components.env"
    cp "$GUIDE" "$d/$(basename "$GUIDE")"
    python3 - "$d/$(basename "$file")" "$old" "$new" <<'PY'
import sys
p, a, b = sys.argv[1], sys.argv[2], sys.argv[3]
s = open(p).read()
assert s.count(a) == 1, "anchor not unique (%d hits): %s" % (s.count(a), a[:70])
open(p, "w").write(s.replace(a, b))
PY
    echo "$d"
}

echo "baseline (must be green before any mutation):"
base="$BK/base"; mkdir -p "$base"
cp "$NDT" "$base/ndt"; chmod +x "$base/ndt"
cp "$REPO/tools/test_workflow/ports.sh" "$base/ports.sh"
cp "$REPO/tools/test_workflow/sudo_surface.sh" "$base/sudo_surface.sh"
cp "$REPO/tools/test_workflow/components.env" "$base/components.env"
cp "$GUIDE" "$base/$(basename "$GUIDE")"
run_against "$base" | tail -1
run_against "$base" >/dev/null 2>&1 || { echo "  baseline is RED -- fix that first, mutations prove nothing on a red baseline"; exit 2; }
echo

# --- the defect itself ---------------------------------------------------------------------

# That defect exactly: the baseline goes back to being derived from p4_proxy/mininet/host_count_override,
# a P4-only knob that `ndt up ovs4` never writes. On a healthy ovs4 that is the false red.
m=$(mutant m1 "$NDT" \
    '    plane="$(up_target_field plane)";       hosts="$(up_target_field hosts)"' \
    '    plane="$(up_target_field plane)";       hosts="$(host_count)"')
report "M1: the host baseline comes from the P4 knob again" "$m" \
       "a healthy ovs4 exits 0"

# The second half of that defect, and the reason a "which file" fix alone is not one: the data plane kind
# is printed but not compared, so the comparison is (hosts, edges) again -- a pair that the P4
# and OVS 4-host models share, and therefore a pair that cannot tell the two planes apart.
m=$(mutant m2 "$NDT" \
    '        *)       _ut_row "dataplane" "$kind" "$plane" ;;' \
    '        *)       printf "  %-14s %s\n" "dataplane" "$kind" ;;')
report "M2: the data plane is shown but not compared" "$m" \
       "🔴 a P4 fabric under an ovs4 record is not ok"

# "Could not check" collapses back into "checked, and it does not match" -- the two answers this
# fix separates. A reader who sees the mismatch sentence believes a comparison happened.
m=$(mutant m3 "$NDT" \
    '        return 3
    fi
    local plane hosts topo sum m_hosts m_edges at by' \
    '        return 1
    fi
    local plane hosts topo sum m_hosts m_edges at by')
report "M3: no record is reported as a mismatch" "$m" \
       "🔴 no baseline exits 3, not 0 and not 1"

# A reading that failed is reported as a value rather than as a failure: 0 host namespaces
# becomes "the fabric has 0 hosts". Same shape verify_p4 was fixed for on 08-30 -- the branch
# that let an unverifiable check print a verdict.
# 🔴 The anchor carries the comment line above it because the two lines below are BYTE
# IDENTICAL to verify_p4s own fabric-side assertion -- check_gate_anchors.py caught the
# duplicate, which is what it is for.
m=$(mutant m4 "$NDT" \
    '    #    (same rule as the model/fabric assertion in verify_p4).
    local live_hosts; live_hosts="$(fabric_host_count)"
    if [[ ! "$live_hosts" =~ ^[0-9]+$ ]] || [[ "$live_hosts" -eq 0 ]]; then' \
    '    #    (same rule as the model/fabric assertion in verify_p4).
    local live_hosts; live_hosts="$(fabric_host_count)"
    if [[ ! "$live_hosts" =~ ^[0-9]+$ ]]; then')
report "M4: a failed fabric reading becomes a host count of 0" "$m" \
       "  named as not compared, not as agreement"

# The model file can be edited under a running kernel and nothing says so. The kernel reads
# that file once, at startup, so this is invisible in every other field.
m=$(mutant m5 "$NDT" \
    '            UP_TARGET_PROBLEMS+=("topology file: $topo has been edited since the ndt up that loaded it; the kernel read it once, at startup, and does not see the edit until it is restarted: ndt down, then the same ndt up")
            bad=1' \
    '            :')
report "M5: a model file edited since up is not reported" "$m" \
       "the model file edited under a running kernel is red"

# --- the wiring: the record exists and nothing writes it -------------------------------------

m=$(mutant m6 "$NDT" \
    '    record_up_target ovs "$ovs_hosts" "$ovs_topo"' \
    '    :')
report "M6: ndt up ovs stops recording its target" "$m" \
       "'ndt up ovs4' records its target"

m=$(mutant m7 "$NDT" \
    '    record_up_target p4 "$hosts" "$topo"' \
    '    :')
report "M7: ndt up p4 stops recording its target" "$m" \
       "'ndt up p4' records its target too"

# [Co-developed with claude code -- Adam] Repointed 2026-11-06: the call moved below `verify clean`, which
# now decides it (kept only while the fabric itself is still found); the suite's down stubs cmd_clean.
m=$(mutant m8 "$NDT" \
    '    if [[ -z "$CLEAN_FABRIC_LEFT" ]]; then
        clear_up_target' \
    '    if [[ -z "$CLEAN_FABRIC_LEFT" ]]; then
        :')
report "M8: ndt down leaves a stale baseline behind" "$m" \
       "'ndt down' drops the record"

# The unknown-read-as-known conflation, inside the new code: a refused `sudo -n ovs-vsctl` read as "there is
# no OVS here". That answer is indistinguishable from a live P4 fabric, so a check built on it
# reports a plane the machine never told it.
m=$(mutant m9 "$NDT" \
    '    (( brc != 0 )) && { echo unknown; return 0; }' \
    '    (( brc != 0 )) && { echo none; return 0; }')
report "M9: a refused ovs-vsctl becomes no OVS here" "$m" \
       "🔴 a refused ovs-vsctl is 'unknown', not 'none'"

# --- widenings: mutants that stay GREEN where the suite requires RED --------------------------

# N1, the control: --check compares nothing at all and calls every lab healthy. It passes every
# fires-side case above, because a check that never fails cannot fail on the wrong fixture.
m=$(mutant n1 "$NDT" \
    '    UP_TARGET_PROBLEMS=()
    local f; f="$(up_target_file)"' \
    '    UP_TARGET_PROBLEMS=()
    return 0
    local f; f="$(up_target_file)"')
report "N1 (control, always green): --check compares nothing" "$m" \
       "🔴 a P4 fabric under an ovs4 record is not ok"

# N2: no baseline is silently a pass -- "could not check" reported as "checked and matched",
# which is the confusion the third exit code exists to prevent.
m=$(mutant n2 "$NDT" \
    '        return 3
    fi
    local plane hosts topo sum m_hosts m_edges at by' \
    '        return 0
    fi
    local plane hosts topo sum m_hosts m_edges at by')
report "N2 (widening, green): no baseline is a pass" "$m" \
       "🔴 no baseline exits 3, not 0 and not 1"

# N3: every field is compared, every difference is printed, and none is ever reported. The
# output is indistinguishable from a working check -- printing a comparison is not making one.
m=$(mutant n3 "$NDT" \
    '            _ut_differs "$field" "$live" "$want"' \
    '            :')
report "N3 (widening, green): differences printed, never reported" "$m" \
       "a 128-host graph under a 4-host record is red"

# --- F9: the suite reads its own tree ------------------------------------------------------

# The sim evidence log stops being derived from the tree the LAB acts in and is pinned to the
# main checkout (ndt's built-in default, whatever a config says), which is what this suite was
# reading until 2026-09-11 -- a 148717-byte root-owned file. The F9 cells exist to make that a
# red rather than a hidden input, and this is the mutation that asks them to prove it.
m=$(mutant m10 "$NDT" \
    '        sim)    printf '"'"'%s/.test_run/logs/app_sim.log'"'"' "$(lab_kernel_dir)" ;;' \
    '        sim)    printf '"'"'%s/.test_run/logs/app_sim.log'"'"' "$LAB_DEFAULT_KERNEL_DIR" ;;')
report "M10: sim's evidence log is pinned to ndt's built-in default (F9)" "$m" \
       "  🔴 sim's evidence log is inside the fixture"


# --- .test_run/pids/ contradicting itself, and no interface saying so -----------------
#
# Measured 2026-09-11 02:52:03 and again 02:52:27: ryu.pid=20717 and
# ryu.child.pid=20722 both naming pids that /proc did not have, ryu.exit in the same directory
# already recording status=143 SIGTERM, ten OVS bridges up with no control-plane process, and
# `ndt status` printing `fabric hosts 4 == 4 ok` and exiting 0 with not a word about any of it.
m=$(mutant mi1 "$NDT" \
    '    stack_pidfile_row
    (( ${#STACK_PIDFILE_PROBLEMS[@]} > 0 )) && problems+=("${STACK_PIDFILE_PROBLEMS[@]}")' \
    '    :')
report 'MI1: the row is defined and nothing calls it (existence is not wiring)' "$m" \
       '🔴 the row names the file and calls it stale'


# 🔴 The half-fix that reads like a fix. R7's whole complaint was an rc 0 over a self-contradicting
# registry: a row nobody's exit code depends on is read by the people already reading the output.
m=$(mutant mi2 "$NDT" \
    '    (( ${#STACK_PIDFILE_PROBLEMS[@]} > 0 )) && problems+=("${STACK_PIDFILE_PROBLEMS[@]}")' \
    '    :')
report 'MI2: it is printed but is not a --check problem -- rc stays 0, as R7 measured' "$m" \
       '🔴 and --check goes red on it -- R7 measured rc 0'


# The `kill -0` shaped hole, one layer up: a pid that looks like a pid is treated as alive. This is
# what pid_is_app's own header names as the second of the two directions kill -0 fails in.
m=$(mutant mi3 "$NDT" \
    'pid_alive() { [[ "$1" =~ ^[0-9]+$ ]] && (( $1 > 1 )) && [[ -d "/proc/$1" ]]; }' \
    'pid_alive() { [[ "$1" =~ ^[0-9]+$ ]] && (( $1 > 1 )); }')
report 'MI3: liveness is not asked of /proc -- a number is taken for a process' "$m" \
       '🔴 the row names the file and calls it stale'


# 🔴 The other direction, and the one that would get this row ignored: a live stack is the ordinary
# state of .test_run/pids/, so a row that reddens it is read for a week and then skipped.
m=$(mutant mi4 "$NDT" \
    '        if pid_alive "$pid"; then
            live+=("$base=$pid alive")' \
    '        if false; then
            live+=("$base=$pid alive")')
report 'MI4 (widening): every pidfile is stale, including a running stack'"'"'s' "$m" \
       'a pidfile naming a live pid is NOT stale'


# Two instruments over one file. The apps block has three states and an identity test this row
# cannot make (the argv signature), so the two would eventually disagree in public.
m=$(mutant mi5 "$NDT" \
    '        [[ "$base" == app_* ]] && continue' \
    '        :')
report 'MI5: the app pidfiles are claimed by this row as well as by the apps block' "$m" \
       '🔴 an app pidfile is not claimed by this row'


# The contradiction is the defect, not the stale file on its own: the evidence for how that pid
# ended was already on disk, one filename over, and nothing put the two side by side.
m=$(mutant mi6 "$NDT" \
    '        if [[ -n "$ev_at" || -n "$ev_st" ]]; then
            bad+=("$base: stale pidfile (pid $pid gone; $name.exit says status=${ev_st:-?} at ${ev_at:-?} -- $(exit_record_field "$name" reason))")' \
    '        if false; then
            bad+=("$base: stale pidfile (pid $pid gone; $name.exit says status=${ev_st:-?} at ${ev_at:-?} -- $(exit_record_field "$name" reason))")')
report 'MI6: the .exit record that already knew is not quoted' "$m" \
       '🔴 quoting the .exit that already knew'


# stack.sh's stop_one refuses on this and says so; `ndt status` would have said nothing, and "I
# could not read it" is a third answer, not silently the same as "there is nothing there".
m=$(mutant mi7 "$NDT" \
    '        if [[ ! "$pid" =~ ^[0-9]+$ ]] || (( pid < 2 )); then
            bad+=("$base: unusable -- it holds '"'"'${pid:-<empty>}'"'"', which is not a pid. '"'"'ndt down'"'"' reads these files.")
            continue' \
    '        if [[ ! "$pid" =~ ^[0-9]+$ ]] || (( pid < 2 )); then
            continue')
report 'MI7: a pidfile that is not a pid at all is passed over in silence' "$m" \
       '🔴 an unusable pidfile is named as unusable'



# --- the sudo grants arm (2026-09-28): each problem line taken out ---------------------------------
# [Co-developed with claude code -- Adam] The "sudo grants" row is printed in every arm, so only the
# problem each arm adds makes --check exit 1; take either out and its case must go red by name.
m=$(mutant s1 "$NDT" \
    '           problems+=("a sudo grant ndt needs is refused; see the sudo grants block above") ;;' \
    '           : ;;')
report "S1: a refused sudo grant no longer counts as a --check problem" "$m" \
       "a refused sudo grant (report rc 1) makes --check exit 1"
m=$(mutant s2 "$NDT" \
    '           problems+=("a sudo grant ndt needs could not be tested on this machine") ;;' \
    '           : ;;')
report "S2: an untested sudo grant no longer counts as a --check problem" "$m" \
       "a grant that could not be tested (report rc 2) makes --check exit 1"
# ... and the measured case, through the real report: sudo_surface.sh stops reading a "sudo:" line
# it does not know, so the nolab wording reads as granted again
m=$(mutant s3 "$SURFACE" \
    '    ndt_sudo_unread && return 2' \
    '    : ndt_sudo_unread')
report "S3: sudo_surface.sh reads an unknown sudo: refusal as granted again" "$m" \
       "measured: sudo refusing in words ndt does not know makes --check exit 1"
m=$(mutant s4 "$NDT" \
    '        *) printf '"'"'  %-14s %s\n'"'"' "sudo grants" "${Y}could not be tested${N}"' \
    '        *) :')
report "S4: the grants row stops saying it could not be tested" "$m" \
       "  the grants row says it could not be tested"

# --- [Co-developed with claude code -- Adam] a failed `ndtwin-lab status` call is "unknown" (group T) -------------
m=$(mutant t1 "$NDT" \
    '        *) tsess="unknown (ndtwin-lab status failed)"
           problems+=("the topo session could not be checked: the '"'"'ndtwin-lab status'"'"' call failed") ;;' \
    '        *) tsess=absent ;;')
report "T1: a status call that failed is printed as an absent session again" "$m" \
       "🔴 a status call that failed is printed as unknown"

m=$(mutant t2 "$NDT" \
    '           problems+=("the topo session could not be checked: the '"'"'ndtwin-lab status'"'"' call failed") ;;' \
    '           : ;;')
report "T2: an unknown topo session is not a --check problem" "$m" \
       "  naming the cause as a problem"

m=$(mutant t3 "$NDT" \
    '        1) tsess=absent ;;' \
    '        1) tsess="unknown (ndtwin-lab status failed)" ;;')
report "T3 (control): a session that is not listed is printed as unknown too" "$m" \
       "control: a session that is not listed is printed as absent"

# --- the CPU note (the older wording put back) ---------------------------------------------------

# [Co-developed with claude code -- Adam]
# C1: the note row calls the CPU endpoint's MININET answer fabricated again, when the kernel answers
# -1 (not measured).
m=$(mutant c1 "$NDT" \
    '"/ndt/get_cpu_utilization answers -1 (not measured) in MININET mode; use cpu_probe.py"' \
    '"/ndt/get_cpu_utilization is fabricated in MININET mode; use cpu_probe.py"')
report "C1: the status note calls the CPU answer fabricated again" "$m" \
       "the CPU note says the endpoint answers -1"

# C2: the user guide quotes a note that `ndt status` no longer prints.
m=$(mutant c2 "$GUIDE" \
    '`/ndt/get_cpu_utilization answers -1 (not measured) in MININET mode; use cpu_probe.py`' \
    '`/ndt/get_cpu_utilization is fabricated in MININET mode`')
report "C2: the guide quotes the old status note" "$m" \
       "  and the user guide quotes it exactly"

# C3: the note row loses its label, so the row the guide quotes cannot be found in the output at all;
# neither the row check nor the guide-quote check may pass on an empty extraction.
m=$(mutant c3 "$NDT" \
    '"note" "/ndt/get_cpu_utilization answers -1 (not measured) in MININET mode; use cpu_probe.py"' \
    '"cpu note" "/ndt/get_cpu_utilization answers -1 (not measured) in MININET mode; use cpu_probe.py"')
report "C3: the note row is not found in the output" "$m" \
       "  the note row was found in the output"

echo
NOW_NDT=$(sha256sum "$NDT" | cut -d' ' -f1)
if [[ "$NOW_NDT" != "$BASE_NDT" ]]; then
    echo "🔴 baseline CHANGED during the gate -- tools/test_workflow/ndt was written"
    echo "   before: $BASE_NDT"
    echo "   after:  $NOW_NDT"
    exit 3
fi
echo "baseline byte-identical: yes  tools/test_workflow/ndt  sha256 $BASE_NDT"
echo "mutation gate: $MUTATIONS mutations, $SURVIVORS survived"
[[ "$SURVIVORS" -eq 0 ]]
