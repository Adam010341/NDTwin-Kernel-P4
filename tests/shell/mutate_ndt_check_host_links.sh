#!/usr/bin/env bash
#
# Mutation gate for tests/python/test_ndt_check_host_links.py.
#
# [Co-developed with claude code -- Adam]
#
# `ndt check` prints one line per host-facing interface that carried traffic. Each mutation puts
# back one way that line can say something untrue -- judging the twin by one read instead of the
# window, calling a zero a gap when sampling could not have shown the link, or dividing by a rate
# that is not the one the switches sample at -- and must turn its NAMED case red.
#
# Guards its own baseline: mutations are applied to COPIES in a temp dir and the suite is pointed
# at them with NDT_UNDER_TEST. tools/test_workflow/ndt is never written.
#
# A mutant directory carries ports.sh, sudo_surface.sh and components.env: ndt sources them from
# beside itself and exits 2 without them, so every case would go red for the wrong reason.
#
# A mutation that will not apply, a non-unique anchor, or the WRONG case going red counts as
# SURVIVOR -- never as skipped.
#
# Exit: 0 every mutation caught, 1 a mutation survived, 2 refused (baseline red / harness),
#       3 the file under test changed while the gate ran.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
NDT="$REPO/tools/test_workflow/ndt"
PY_TEST="$REPO/tests/python/test_ndt_check_host_links.py"
BK=$(mktemp -d "${TMPDIR:-/tmp}/host-links-mutate-XXXXXX")
trap 'rm -rf "$BK"' EXIT
BASE_NDT=$(sha256sum "$NDT" | cut -d' ' -f1)

SURVIVORS=0
MUTATIONS=0

run_py() { NDT_UNDER_TEST="$1/ndt" PYTHONDONTWRITEBYTECODE=1 timeout 600 python3 "$PY_TEST" -v 2>&1; }

report() {   # $1 = mutation name, $2 = mutant dir, $3 = test that must fail
    local out rc
    MUTATIONS=$((MUTATIONS+1))
    out=$(run_py "$2"); rc=$?
    if [[ "$rc" -ne 0 ]] && grep -qE "^$3 \(.*\) \.\.\. (FAIL|ERROR)$" <<<"$out"; then
        printf '  caught   %-58s (%s went red)\n' "$1" "$3"
    else
        SURVIVORS=$((SURVIVORS+1))
        printf '  SURVIVED %-58s (%s stayed green -- that case proves nothing)\n' "$1" "$3"
        grep -E ' \.\.\. (FAIL|ERROR)$|^Ran ' <<<"$out" | sed 's/^/             /'
    fi
}

# The parameters are NAMED rather than used positionally so tests/shell/check_gate_anchors.py can
# read this gate: it learns which argument is the anchor and which is the file from this
# function's own `local ... file="$2" old="$3"` line.
mutant() {   # $1 = label, $2 = file to mutate, $3 = the anchor, $4 = its replacement
    local label="$1" file="$2" old="$3" new="$4"
    local d="$BK/$label"; mkdir -p "$d"
    cp "$NDT" "$d/ndt"; chmod +x "$d/ndt"
    cp "$REPO/tools/test_workflow/ports.sh" "$d/ports.sh"
    cp "$REPO/tools/test_workflow/sudo_surface.sh" "$d/sudo_surface.sh"
    cp "$REPO/tools/test_workflow/components.env" "$d/components.env"
    python3 - "$d/$(basename "$file")" "$old" "$new" <<'PY'
import sys
p, a, b = sys.argv[1], sys.argv[2], sys.argv[3]
s = open(p).read()
assert s.count(a) == 1, "anchor not unique (%d hits): %s" % (s.count(a), a[:70])
open(p, "w").write(s.replace(a, b))
PY
    echo "$d"
}

echo "baseline (the suite must be green before any mutation):"
base="$BK/base"; mkdir -p "$base"
cp "$NDT" "$base/ndt"; chmod +x "$base/ndt"
cp "$REPO/tools/test_workflow/ports.sh" "$base/ports.sh"
cp "$REPO/tools/test_workflow/sudo_surface.sh" "$base/sudo_surface.sh"
cp "$REPO/tools/test_workflow/components.env" "$base/components.env"
run_py "$base" | tail -1
run_py "$base" >/dev/null 2>&1 || { echo "  baseline is RED -- mutations prove nothing"; exit 2; }
echo

# --- the twin's figure: the whole window, not one read --------------------------------------

m=$(mutant h1 "$NDT" \
    'HOST_BPS = {k: host_integral.get(k, 0.0) / window for k in host_seen}' \
    'HOST_BPS = {k: (edge_usage(g0).get(k) or 0) for k in host_seen}')
report "H1: the figure is the one read taken before the window" "$m" \
       "test_a_zero_first_read_with_a_sample_later_is_averaged_and_not_flagged"

m=$(mutant h2 "$NDT" \
    'HOST_BPS = {k: host_integral.get(k, 0.0) / window for k in host_seen}' \
    'HOST_BPS = {k: (prev_h.get(k) or 0) for k in host_seen}')
report "H2: the figure is the last read of the window" "$m" \
       "test_a_zero_first_read_with_a_sample_later_is_averaged_and_not_flagged"

m=$(mutant h21 "$NDT" \
    '        host_integral[k] = host_integral.get(k, 0.0) + u * (t1 - prev_t)' \
    '        pass')
report "H21: the last poll's share of the window is dropped" "$m" \
       "test_a_figure_only_at_the_last_poll_is_counted"

m=$(mutant h22 "$NDT" \
    '    host_seen.update(hv)' \
    '    pass')
report "H22: an edge that appears mid-window is called missing" "$m" \
       "test_an_edge_that_appears_mid_window_is_counted"

m=$(mutant h24 "$NDT" \
    '    if not read_in_window:' \
    '    if False:')
report "H24: a window with no read is judged as a zero" "$m" \
       "test_no_read_in_the_window_says_the_twin_was_not_read"

m=$(mutant h25 "$NDT" \
    '    polled = True' \
    '    polled = polled')
report "H25: a successful read is never recorded" "$m" \
       "test_zero_with_fifty_samples_expected_reports_zero"

# --- when a zero is a gap -------------------------------------------------------------------

m=$(mutant h26 "$NDT" \
    '    if tx_packets < 0:' \
    '    if False:')
report "H26: a packet counter that went backwards is divided anyway" "$m" \
       "test_a_packet_counter_that_went_backwards_is_not_judged"

m=$(mutant h3 "$NDT" \
    '    if expected >= MIN_EXPECTED_SAMPLES:' \
    '    if expected < MIN_EXPECTED_SAMPLES:')
report "H3: the threshold comparison is inverted" "$m" \
       "test_zero_with_fifty_samples_expected_reports_zero"

m=$(mutant h4 "$NDT" \
    '    if expected >= MIN_EXPECTED_SAMPLES:' \
    '    if expected > MIN_EXPECTED_SAMPLES:')
report "H4: exactly five expected samples is not enough" "$m" \
       "test_exactly_five_samples_expected_is_enough"

m=$(mutant h5 "$NDT" \
    '    expected = tx_packets / rate' \
    '    expected = tx_packets')
report "H5: the packet count is not divided by the rate" "$m" \
       "test_zero_with_two_samples_expected_says_too_few_packets"

m=$(mutant h6 "$NDT" \
    'MIN_EXPECTED_SAMPLES = 5' \
    'MIN_EXPECTED_SAMPLES = 1')
report "H6: one expected sample is called enough" "$m" \
       "test_zero_with_two_samples_expected_says_too_few_packets"

m=$(mutant h19 "$NDT" \
    '    tenths = tx_packets * 10 // rate' \
    '    tenths = round(tx_packets * 10 / rate)')
report "H19: the expected count is rounded, so 4.96 reads 5.0" "$m" \
       "test_just_under_five_expected_never_prints_five"

m=$(mutant h20 "$NDT" \
    'host_seen = {k for k in edge_usage(g0) if k in EXCLUDED}' \
    'host_seen = set(EXCLUDED)')
report "H20: an interface with no twin edge is read as an edge at 0" "$m" \
       "test_an_interface_with_no_twin_edge_says_so"

m=$(mutant h7 "$NDT" \
    '            d[name] = int(rest.split()[9])' \
    '            d[name] = int(rest.split()[1])')
report "H7: the packets are read from the receive column" "$m" \
       "test_the_line_says_what_the_interface_moved_beside_it"

m=$(mutant h8 "$NDT" \
    'HOST_RATE = int(RATE_ARG) if RATE_ARG.isdigit() and int(RATE_ARG) > 0 else None' \
    'HOST_RATE = int(RATE_ARG) if RATE_ARG.isdigit() and int(RATE_ARG) > 0 else 256')
report "H8: an unknown rate is replaced by 1/256" "$m" \
       "test_with_no_known_rate_a_zero_is_not_judged"

# --- which rate the program is given --------------------------------------------------------

m=$(mutant h9 "$NDT" \
    '    python3 - "${NDT_CHECK_SECS:-8}" "$hrate" <<'\''PY'\''' \
    '    python3 - "${NDT_CHECK_SECS:-8}" <<'\''PY'\''')
report "H9: cmd_check does not hand the program a rate" "$m" \
       "test_the_rate_in_force_is_the_programs_second_argument"

m=$(mutant h10 "$NDT" \
    '            foreign:*) echo "the app package runs its own pipeline on some switches"; return 0 ;;' \
    '            foreign:*) ;;')
report "H10: a package pipeline is given NDTwin's compiled rate" "$m" \
       "test_a_package_pipeline_has_no_rate"

m=$(mutant h11 "$NDT" \
    '            *)         echo "the app package could not be read"; return 0 ;;' \
    '            *)         ;;')
report "H11: an unreadable package is given the compiled rate" "$m" \
       "test_an_unreadable_package_has_no_rate"

m=$(mutant h12 "$NDT" \
    '        if [[ "$telem" != "ALL cooperative" ]]; then' \
    '        if false; then')
report "H12: link telemetry is given the compiled rate" "$m" \
       "test_link_telemetry_has_no_rate"

m=$(mutant h13 "$NDT" \
    '        if [[ "$stale" == yes ]]; then' \
    '        if false; then')
report "H13: a fabric older than the build is given its rate" "$m" \
       "test_a_fabric_older_than_the_build_has_no_rate"

m=$(mutant h23 "$NDT" \
    '    if [[ "$plane" == p4 ]]; then' \
    '    if true; then')
report "H23: the OVS plane is judged by P4-only arguments" "$m" \
       "test_ovs_ignores_the_p4_only_arguments"

m=$(mutant h14 "$NDT" \
    '        *) echo "no running fabric was identified"; return 0 ;;' \
    '        *) ;;')
report "H14: no identified fabric is given the compiled rate" "$m" \
       "test_no_fabric_has_no_rate"

m=$(mutant h15 "$NDT" \
    '    if [[ "$rate" =~ ^[1-9][0-9]*$ ]]; then' \
    '    if true; then')
report "H15: a token that is not a rate is passed on as one" "$m" \
       "test_a_token_that_is_not_a_rate_is_not_one"

m=$(mutant h16 "$NDT" \
    '    hpipe="$(app_pipeline_kind)"' \
    '    hpipe=none')
report "H16: cmd_check does not ask about the app package" "$m" \
       "test_a_package_pipeline_reaches_the_program_as_a_reason"

m=$(mutant h17 "$NDT" \
    '    status_pipeline_is_stale "$cplane" "$hpipe" && hstale=yes' \
    '    :')
report "H17: cmd_check does not ask whether the fabric is stale" "$m" \
       "test_a_fabric_older_than_the_build_reaches_the_program_as_a_reason"

m=$(mutant h18 "$NDT" \
    '        "$(telemetry_resolved_rows "$(telemetry_source_word)" "$hpipe")" "$hstale")"' \
    '        "ALL cooperative" "$hstale")"')
report "H18: cmd_check does not ask which telemetry is in force" "$m" \
       "test_link_telemetry_reaches_the_program_as_a_reason"

echo
NOW_NDT=$(sha256sum "$NDT" | cut -d' ' -f1)
if [[ "$NOW_NDT" != "$BASE_NDT" ]]; then
    echo "baseline CHANGED during the gate -- tools/test_workflow/ndt was written"
    echo "   before: $BASE_NDT"
    echo "   after:  $NOW_NDT"
    exit 3
fi
echo "baseline byte-identical: yes  tools/test_workflow/ndt  sha256 $BASE_NDT"
echo "mutation gate: $MUTATIONS mutations, $SURVIVORS survived"
[[ "$SURVIVORS" -eq 0 ]]
