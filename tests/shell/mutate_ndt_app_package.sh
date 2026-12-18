#!/usr/bin/env bash
#
# Mutation gate for tests/shell/test_ndt_app_package.sh -- the offline drive of
# `ndt up p4 --app <dir>` and the app-package knob's life.
#
# [Co-developed with claude code -- Adam]
#
# 🔴 THREE DIRECTIONS, and this gate needs all three.
#   * FIRES: the feature stops doing its job. M1 accepts a package the pre-flight failed; M3
#     and M4 stop clearing the knob, which is how a baseline round silently builds somebody
#     else's exercise; M6 leaves SWITCHES at 10 under a four-switch package; M7 puts the
#     `h1 10.0.0.2` literal back; M8 makes an external package's empty fabric report a routing
#     failure; M10 lets a package and NDT_TOPO name two different models.
#   * WIDENS: M9 makes a rolled-back bring-up delete a knob it never wrote -- every "the knob
#     is gone" cell passes and another session's state is destroyed by a command that failed.
#     M2 removes the exemption a package needs and refuses three-host fabrics.
#   * THE INSTRUMENT: M5 takes away the one `sudo` call a proceeding bring-up makes. Nothing in
#     the refusal half notices -- `sudo=0 stack=0` is what those want -- so what catches it is
#     the positive reading on the proceeding path, which is there precisely so "nothing was
#     touched" cannot be a sentence this harness always says.
#
# 🔴 A mutation that will not apply, a non-unique anchor, a mutant that does not PARSE, or the
# WRONG check going red counts as SURVIVOR -- never as skipped. A control that goes red makes
# the whole round void: a harness that reports red for any edit says nothing when it reports
# red for a mutation.
#
# 🔴 `bash -n` ON EVERY MUTANT, before it is run. `ndt` is sourced by the suite with its output
# discarded, so a mutant with a syntax error defines no functions at all and EVERY cell goes
# red -- which looks exactly like a mutation the suite caught, and would let a badly written
# anchor be scored as evidence. The compile-fail rule the mutation-gate convention already
# carries for the python gates, applied to the one language this gate mutates.
#
# Bare, not wrapped: nothing here compiles anything. tools/test_workflow/ndt is never written
# -- mutants are whole copies in a temp dir, reached through NDT_UNDER_TEST -- and the sha256
# line at the end says so.
#
# Run:  bash tests/shell/mutate_ndt_app_package.sh
# Exit: 0 every mutation caught and the controls survived; 1 a mutation survived or a control
#       went red; 2 refused (baseline red, or the harness could not set up); 3 ndt changed
#       under it; 4 `sudo` did not resolve to the shim for some suite run (that run was not
#       started; for the baseline the gate stops at once with 4, for a mutant or control it
#       finishes and exits 4 at the end).
#
# 🔴 NO MUTANT MAY REACH THE REAL sudo. The suite drives `ndt` mostly through stubs, but three
# cells run the real dispatch unsourced (`bash "$NDT" up ...`), which is expected to refuse in the
# argument parser. Nothing on PATH used to stand between such a run and the real `sudo`, so a
# mutant that got a command past a refusal could have called it. (A mutant copy resolves its
# own tree to the temp directory, so it is expected to stop at "no ... topology model" before any
# sudo. The shim does not rely on that.) Every suite run
# this gate makes -- the baseline and each mutant -- therefore gets a `sudo` shim first on PATH,
# whatever the layout: it refuses with sudo's own wording and appends its argv to a log in the
# gate's temp dir. Before each run the gate checks that `sudo` resolves to the shim, as a file,
# in the environment the run is given.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
NDT="$REPO/tools/test_workflow/ndt"
TEST="$HERE/test_ndt_app_package.sh"
[[ -r "$NDT" && -r "$TEST" ]] || { echo "refused: ndt or test missing"; exit 2; }

BK="$(mktemp -d "${TMPDIR:-/tmp}/ndt-app-pkg-mutate-XXXXXX")"
# [Co-developed with claude code -- Adam] Absolute, whatever TMPDIR was: the shim's PATH entry
# lives under it, and the suite changes directory before its unsourced dispatch cells.
BK="$(cd "$BK" && pwd)"
trap 'rm -rf "$BK"' EXIT
A="$BK/anchors"; mkdir -p "$A"

# [Co-developed with claude code -- Adam] The refusing `sudo`. Its log path is written into the
# script rather than read from a variable, so the shim logs wherever it is called from.
SHIM_DIR="$BK/sudo-shim"; SHIM_LOG="$BK/sudo-shim.log"; SHIM_PROBES="$BK/sudo-shim.probes"
mkdir -p "$SHIM_DIR"; : > "$SHIM_LOG"; : > "$SHIM_PROBES"
cat > "$SHIM_DIR/sudo" <<SHIM
#!/usr/bin/env bash
printf '%s\n' "sudo \$*" >> '$SHIM_LOG'
echo "sudo: a password is required" >&2
exit 1
SHIM
chmod +x "$SHIM_DIR/sudo"
BASE_SUM="$(sha256sum "$NDT" | cut -d' ' -f1)"

# mutant <name> -- a copy of ndt with A/<name>.old replaced by A/<name>.new. The anchors travel
# as FILES so that a shell word never has to survive two levels of quoting; the applier refuses
# a non-unique anchor, which is how check_gate_anchors.py's DUP verdict is enforced at run time.
#
# 🔴 ndt sources ports.sh and sudo_surface.sh from BESIDE ITSELF, so a copy without them exits
# at source time -- silently, because the suite sources it with output discarded -- and every
# case then goes red for a reason that has nothing to do with the mutation.
mutant() {
    local name="$1" d="$BK/$name"
    mkdir -p "$d"
    cp "$NDT" "$d/ndt"
    cp "$REPO/tools/test_workflow/ports.sh" "$REPO/tools/test_workflow/sudo_surface.sh" "$d/"
    [[ -r "$REPO/tools/test_workflow/components.env" ]] &&
        cp "$REPO/tools/test_workflow/components.env" "$d/"
    python3 - "$d/ndt" "$A/$name.old" "$A/$name.new" <<'PY'
import sys, io
target, oldf, newf = sys.argv[1], sys.argv[2], sys.argv[3]
s = io.open(target, encoding='utf-8').read()
o = io.open(oldf, encoding='utf-8').read()
n = io.open(newf, encoding='utf-8').read()
c = s.count(o)
if c != 1:
    print("ANCHOR:%d" % c); sys.exit(0)
io.open(target, 'w', encoding='utf-8').write(s.replace(o, n, 1))
print(target)
PY
}

# [Co-developed with claude code -- Adam] Every suite run goes through here. The probe is a bash
# started with the very environment the run gets (PATH with the shim first, no other change), and
# what it prints is what an unsourced `bash "$NDT"` in the suite would resolve `sudo` to: a file
# (`type -t`, so a `sudo` function exported by the caller does not pass for it) at the shim's
# path (`type -P`). A run whose `sudo` is anything else is not started: it returns 97 with no
# "Ran N checks" line, which every caller already reads as "the run did not finish" (a survivor,
# a red control) -- never as a catch -- and the baseline stops the gate with exit 4.
run_test() {
    local resolved
    resolved="$(PATH="$SHIM_DIR:$PATH" NDT_UNDER_TEST="$1" bash -c 'printf "%s %s" "$(type -t sudo)" "$(type -P sudo)"' 2>/dev/null)"
    if [[ "$resolved" != "file $SHIM_DIR/sudo" ]]; then
        echo "BYPASS $resolved" >> "$SHIM_PROBES"
        echo "refused: sudo resolves to [$resolved], not the shim -- this run was not started"
        return 97
    fi
    echo "ok" >> "$SHIM_PROBES"
    PATH="$SHIM_DIR:$PATH" NDT_UNDER_TEST="$1" timeout 600 bash "$TEST" 2>&1
}

# [Co-developed with claude code -- Adam]
# The FAILED lines of one suite run (its output on stdin), each followed by what the suite printed
# under it, and the `Ran N checks, M failed` line; every line indented 13 spaces. The suite's
# `check` prints two detail lines under a FAILED line (expected, actual), `has`/`hasnt` one, and
# `tel_check` adds what the cell read, the knob file and the bring-up's output; a value read can
# itself span lines. So a check's detail is every line after its FAILED line up to the next `ok` or
# `FAILED` line, a blank line or the summary line, at most 20 lines; a cut says how many lines were
# left out. With an argument N, only the first N FAILED checks are printed, and one line before the
# summary line (or at the end) says how many more were left out.
failed_detail() {   # [<max FAILED checks>]
    awk -v cap=20 -v maxf="${1:-0}" '
        function close_check() {
            if (left > 0) printf "  ... %d more line(s) of this check left out\n", left
            inside = 0; shown = 0; left = 0
        }
        function say_dropped() {
            if (dropped > 0) printf "  ... %d more failed check(s) left out (cap %d)\n", dropped, maxf
            dropped = 0
        }
        /^  FAILED/ {
            close_check()
            if (maxf > 0 && nf >= maxf) { dropped++; next }
            nf++; print; inside = 1; next
        }
        /^Ran [0-9]+ checks/         { close_check(); say_dropped(); print; next }
        /^  (ok|skip|SKIP) / || /^$/ { close_check(); next }
        inside                       { if (shown < cap) { print; shown++ } else left++ }
        END                          { close_check(); say_dropped() }
    ' | sed 's/^/             /'
}

echo "baseline (must be green before any mutation):"
BASE_OUT="$(run_test "$NDT")"; BASE_RC=$?
BASE_RAN="$(/usr/bin/grep -oE 'Ran [0-9]+ checks' <<<"$BASE_OUT" | tail -1)"
tail -1 <<<"$BASE_OUT" | sed 's/^/  /'
(( BASE_RC == 97 )) && { echo "refused: the baseline run could have reached the real sudo -- nothing was run"; exit 4; }
# [Co-developed with claude code -- Adam] A red baseline's first 40 FAILED checks, with their detail, come before the refusal.
[[ $BASE_RC -eq 0 ]] || { failed_detail 40 <<<"$BASE_OUT"; echo "refused: baseline is not green -- mutations would prove nothing"; exit 2; }
echo

CAUGHT=0; SURVIVED=0; CONTROLS=0; CONTROLS_RED=0

check_fires() {   # <label> <name> <check text that MUST go red> [<more check texts>...]
    #
    # 🔴 MORE THAN ONE `want` WHERE ONE WOULD NOT DO. M19, M20 and M23 each break a rule that
    # is asserted twice: once on the function that decides it (section 14) and once on the
    # whole `cmd_status --check` report (section 15). A mutation that reddened only the unit
    # cell would leave "and cmd_status actually calls it" untested, and the two halves of the
    # package-pipeline rule cover for each other -- with the row's early return gone the rate
    # comes back, with the predicate's exemption gone the PROBLEM comes back under a row that
    # still says n/a. Both named, both required.
    local label="$1" name="$2"; shift 2
    local wants=("$@") want missing=() d out rc ran
    d="$(mutant "$name")"
    if [[ "$d" == ANCHOR:* ]]; then
        printf '  SURVIVED %-56s (anchor occurrences: %s, expected 1)\n' "$label" "${d#ANCHOR:}"
        SURVIVED=$((SURVIVED+1)); return
    fi
    if ! bash -n "$d" 2>/dev/null; then
        printf '  SURVIVED %-56s (the mutant does not PARSE -- a bash -n failure is not a catch)\n' "$label"
        SURVIVED=$((SURVIVED+1)); return
    fi
    out="$(run_test "$d")"; rc=$?
    # 🔴 "the named check went red" is not enough by itself: a mutation that made the suite
    # ABORT after that check would look identical. The trailing count is the only evidence the
    # run reached the end, and it must match the baseline or the mutation removed checks
    # instead of failing them.
    ran="$(/usr/bin/grep -oE 'Ran [0-9]+ checks' <<<"$out" | tail -1)"
    if [[ "$ran" != "$BASE_RAN" ]]; then
        printf '  SURVIVED %-56s (the run did not finish: "%s" vs baseline "%s")\n' "$label" "$ran" "$BASE_RAN"
        SURVIVED=$((SURVIVED+1)); return
    fi
    if [[ $rc -eq 0 ]]; then
        printf '  SURVIVED %-56s (suite still green)\n' "$label"; SURVIVED=$((SURVIVED+1)); return
    fi
    for want in "${wants[@]}"; do
        /usr/bin/grep -qF "FAILED   $want" <<<"$out" || missing+=("$want")
    done
    if (( ${#missing[@]} == 0 )); then
        printf '  caught   %-56s (%d named check(s) went red)\n' "$label" "${#wants[@]}"
        printf '             red: %s\n' "${wants[@]}"
        # Every OTHER cell this mutation reddened, so "which test kills which mutation" can be
        # rebuilt from the log rather than from memory -- mutate_drive_exercise.sh's own line,
        # for the same reason.
        /usr/bin/grep '^  FAILED' <<<"$out" | sed 's/^  FAILED   /             also red: /'
        CAUGHT=$((CAUGHT+1))
    else
        printf '  SURVIVED %-56s (red, but NOT on every named check)\n' "$label"
        printf '             still green: %s\n' "${missing[@]}"
        # 🔴 `^  FAILED`, ANCHORED. A bare `grep FAILED` also matches cells that PASSED and
        # merely have the word in their label -- "🔴 a FAILED pre-flight leaves the telemetry
        # knob alone" is one, and on 2026-09-19 it was printed under a SURVIVED verdict and
        # read as the named check that stayed green. The line that names
        # that check is the `still green:` one above; this one is context, and context that
        # shows passing cells as failures is worse than no context.
        # [Co-developed with claude code -- Adam] failed_detail anchors the same way; the first 3
        # FAILED checks are printed, each with its detail.
        failed_detail 3 <<<"$out"
        SURVIVED=$((SURVIVED+1))
    fi
}

# [Co-developed with claude code -- Adam]
# A control that goes red counts once in CONTROLS_RED, and its `🔴 CONTROL` line is printed as soon
# as the first run ends, with the first run's FAILED checks and their detail under it. The suite is
# then run once more on the same mutant; the second run's checks and one closing line follow, still
# under that line: `red twice: ...` or `red once of two runs: ...`, or, when the second run's `sudo`
# did not resolve to the shim (exit 97), a line saying it was not started. A first run that exits 97
# is not run again. A control that exits 0 stays green only when its last `Ran N checks` line equals
# the baseline's, the comparison check_fires makes; otherwise it is a red control and is not run again.
# A control whose anchor is not unique, or which does not parse, is not run.
check_control() {   # <label> <name> -- a behaviour-preserving edit; the suite must stay GREEN
    local label="$1" name="$2" d out rc out2 rc2 ran
    CONTROLS=$((CONTROLS+1))
    d="$(mutant "$name")"
    if [[ "$d" == ANCHOR:* ]]; then
        printf '  🔴 CONTROL %-53s (anchor occurrences: %s, expected 1)\n' "$label" "${d#ANCHOR:}"
        CONTROLS_RED=$((CONTROLS_RED+1)); return
    fi
    if ! bash -n "$d" 2>/dev/null; then
        printf '  🔴 CONTROL %-53s (the control does not PARSE -- it is not behaviour-preserving)\n' "$label"
        CONTROLS_RED=$((CONTROLS_RED+1)); return
    fi
    out="$(run_test "$d")"; rc=$?
    ran="$(/usr/bin/grep -oE 'Ran [0-9]+ checks' <<<"$out" | tail -1)"
    if [[ $rc -eq 0 && "$ran" == "$BASE_RAN" ]]; then
        printf '  control  %-56s (stayed green, as it must)\n' "$label"
    elif [[ $rc -eq 0 ]]; then
        printf '  🔴 CONTROL %-53s (the run did not finish: "%s" vs baseline "%s")\n' "$label" "$ran" "$BASE_RAN"
        CONTROLS_RED=$((CONTROLS_RED+1))
    elif [[ $rc -ne 97 ]]; then
        CONTROLS_RED=$((CONTROLS_RED+1))
        printf '  🔴 CONTROL %-53s (went RED on its first run, exit %s; the suite is run once more)\n' "$label" "$rc"
        printf '             run 1 of 2: exit %s\n' "$rc"
        failed_detail 40 <<<"$out"
        out2="$(run_test "$d")"; rc2=$?
        printf '             run 2 of 2: exit %s\n' "$rc2"
        if [[ $rc2 -eq 97 ]]; then
            printf '             the second run was not started: sudo did not resolve to the shim\n'
        else
            failed_detail 40 <<<"$out2"
            if [[ $rc2 -ne 0 ]]; then
                printf '             red twice: both suite runs failed\n'
            else
                printf '             red once of two runs: the second was green; still a red control\n'
            fi
        fi
    else
        printf '  🔴 CONTROL %-53s (its run was not started: sudo did not resolve to the shim)\n' "$label"
        CONTROLS_RED=$((CONTROLS_RED+1))
    fi
}

# --- M1: a package the pre-flight failed is built anyway ----------------------------------
# The whole point of running somebody else's package through preflight.py is that a red row
# means nothing is built. This is that guard turned off, and its cost is the knob: the file
# that points the next proxy at a package now points it at one that does not parse.
cat > "$A/m1.old" <<'EOF'
        if ! app_preflight "$app_dir"; then
EOF
cat > "$A/m1.new" <<'EOF'
        if app_preflight "$app_dir"; false; then
EOF
check_fires "M1: a FAILED pre-flight is built anyway" m1 "🔴 the knob was NOT written"

# --- M2 (widening): the layout rule a package replaces is applied to it -------------------
# host_count_buildable is a statement about ntg_bmv2_topo.py's four-way splitter. Applied to a
# package, it refuses exercises/p4runtime -- three hosts on three switches -- for violating a
# layout rule that fabric does not use. Every four-host cell in the suite stays green.
cat > "$A/m2.old" <<'EOF'
    [[ "$layout" == package ]] || host_count_buildable "$n" || return 1
EOF
cat > "$A/m2.new" <<'EOF'
    host_count_buildable "$n" || return 1
EOF
check_fires "M2 (widening): the splitter rule is applied to packages" m2 \
            "🔴 a three-host package is built, not refused"

# --- M3: `ndt up` without --app stops clearing the knob -----------------------------------
# The quiet half of the feature. A knob left over from an earlier `--app` run is read by the
# proxy and by p4_testbed_topo.py, so `ndt up p4 4` would build the exercise fabric under a
# banner that says baseline -- and every topology view would read correct.
# [Co-developed with claude code -- Adam] The failure branch now unwinds before it returns, so the
# anchor is the opening of that branch; `: || {` keeps the text valid and never clears the knob.
cat > "$A/m3.old" <<'EOF'
        app_knob_clear "this 'ndt up' asked for the baseline fabric" || {
EOF
cat > "$A/m3.new" <<'EOF'
        : || {
EOF
check_fires "M3: a baseline 'ndt up p4' keeps somebody's package" m3 \
            "🔴 'ndt up p4 4' with no --app clears it"

# --- M4: the teardown side stops clearing it ------------------------------------------------
# 🔴 THIS MUTATION FOUND A REAL DEFECT AND THE FIX IS IN `ndt`, NOT HERE. The first draft
# cleared the knob in BOTH cmd_down (before the teardown) and cmd_clean (`verify clean`, its
# last step). M4 deleted cmd_down's call and the whole suite stayed green -- cmd_clean was
# doing the same job, and there is no path between the teardown starting and that call that
# returns early. Two guards over one fact, where deleting either is invisible: an M19 in another gate's
# startup(), the same week. cmd_down's call is gone.
# [Co-developed with claude code -- Adam] Since 2026-12-14 cmd_clean has two clears: the one `ndt down`'s
# verify step makes first (run_owned 0), and app_knob_settle's in a standalone clean once its readings find
# none of the fabric. This suite stubs mark_teardown_start, so a cmd_down driven here reaches its verify step
# as a standalone clean would: the settle's clear is the one both verbs' cells exercise, and it is the one
# mutated here. The down-step clear has its own rows in mutate_ndt_up_down_robust.sh (M410, D31).
cat > "$A/m4.old" <<'EOF'
    app_knob_clear "$who found no bmv2 switch, no Mininet host or switch process and no topo session"
EOF
cat > "$A/m4.new" <<'EOF'
    :
EOF
check_fires "M4: the clear this suite's 'ndt down' and 'ndt clean' both reach (a standalone clean's) leaves the knob behind" m4 "🔴 'ndt down' clears it" "🔴 'ndt clean' clears it"

# --- M5: the instrument ---------------------------------------------------------------------
# 🔴 INVISIBLE TO EVERY REFUSAL CELL. It takes away the one `sudo -n $LAB topo-start` a
# proceeding bring-up makes, and a refusal wants `sudo=0`. It exists to prove touched() reads
# the machine rather than printing a constant -- which is what would make every
# `sudo=0 stack=0` cell pass over a guard somebody had deleted.
cat > "$A/m5.old" <<'EOF'
        tsout="$(sudo -n "$LAB" topo-start 2>&1)"; tsrc=$?
EOF
cat > "$A/m5.new" <<'EOF'
        tsout=""; tsrc=0
EOF
check_fires "M5: the bring-up stops calling sudo (the instrument)" m5 \
            "🔴 and the machine WAS reached -- the instrument can read non-zero"

# --- M6: SWITCHES stays at the literal 10 under a package ---------------------------------
# Every topology in setting/ has ten switches, which is why 10 could be a constant.
# exercises/basic's pod-topo has four: with this line gone, `[1/3]` waits 180 s for six
# switches that are never coming and then calls the fabric dead.
cat > "$A/m6.old" <<'EOF'
        SWITCHES="$app_sw"
EOF
cat > "$A/m6.new" <<'EOF'
        :
EOF
check_fires "M6: the switch count stays at the literal 10" m6 \
            "  the switch count came from the model too"

# --- M7: the `h1 10.0.0.2` literal, put back ----------------------------------------------
# It is true of the two baseline models and of nothing else. Under exercises/basic it names an
# address no host in that fabric holds, and the ping fails for that reason under a message
# claiming the fabric is up but not forwarding -- a specific claim about routing, manufactured
# from a wrong destination. Exactly the shape verify_dataplane's own header warns about.
cat > "$A/m7.old" <<'EOF'
        verify_dataplane "$src" "$dst" \
EOF
cat > "$A/m7.new" <<'EOF'
        verify_dataplane h1 10.0.0.2 \
EOF
check_fires "M7: the hardcoded ping pair comes back" m7 \
            "ndtwin mode pings the pair the model names"

# --- M8: an external control plane's empty fabric is reported as a fault -------------------
# `mode: external` means the proxy installs no routes: 0 destination paths and no forwarding
# are the DESIGN, not readings. Reporting them as failures makes every p4runtime bring-up end
# `up, but not verified`, and the operator's next move is to debug a fabric that is correct.
cat > "$A/m8.old" <<'EOF'
    if [[ "$mode" == external ]]; then
        warn "proxy: destination paths NOT CHECKED -- this package declares an external control"
EOF
cat > "$A/m8.new" <<'EOF'
    if false; then
        warn "proxy: destination paths NOT CHECKED -- this package declares an external control"
EOF
check_fires "M8: external mode is judged by NDTwin's own routes" m8 \
            "🔴 and NAMES the path count as not checked"

# --- M9 (widening): a rollback deletes a knob it never wrote -------------------------------
# Every "the knob is gone" cell passes, and a bring-up that failed has destroyed a file that
# belongs to whatever is still running. The put-back reads what this run wrote (refusal_mark) and
# leaves anything else alone; only the control cell for it can see this.
cat > "$A/m9.old" <<'EOF'
    refusal_put_back "$(app_knob_path)" "this bring-up was rolled back" || rc=1
EOF
cat > "$A/m9.new" <<'EOF'
    app_knob_clear "this bring-up was rolled back" || rc=1
EOF
check_fires "M9 (widening): rollback clears any knob it finds" m9 \
            "🔴 but NOT one this run did not write"

# --- M10: a package and NDT_TOPO may name two different models -----------------------------
# One of them builds the fabric, the other is handed to the kernel, and every topology view
# reads correct either way. That is the 2026-08-21 defect; this is the check for it removed.
cat > "$A/m10.old" <<'EOF'
            if [[ "$(readlink -f "$cur" 2>/dev/null)" != "$(readlink -f "$app_model" 2>/dev/null)" ]]; then
EOF
cat > "$A/m10.new" <<'EOF'
            if false; then
EOF
check_fires "M10: NDT_TOPO may disagree with the package" m10 \
            "🔴 NDT_TOPO naming another model is refused"

# --- M11: `status --check` stops going red on a knob whose package is gone -----------------
# The row still prints. Only the problem list -- the thing `--check` exits on, and the thing an
# end-of-round script reads -- goes quiet, which is the "red text with a green exit code" shape
# that was decided against on 2026-09-07.
cat > "$A/m11.old" <<'EOF'
        STATUS_APP_PROBLEMS+=("the app package knob ($rel) names $state, which does not exist -- the next 'ndt up p4' cannot start its proxy")
EOF
cat > "$A/m11.new" <<'EOF'
        :
EOF
check_fires "M11: a missing package directory is no longer a problem" m11 \
            "  and --check has a problem to exit 1 on"

# --- M12: the OVS plane stops clearing the knob ----------------------------------------------
# The quiet half of M3, on the plane where a stale knob is least likely to be noticed: nothing
# on an OVS fabric reads it, so it survives the whole round and decides the NEXT `ndt up p4`.
# up_ovs's own rollback cannot cover for this -- APP_KNOB_WRITTEN is empty on this plane.
cat > "$A/m12.old" <<'EOF'
    app_knob_clear "this 'ndt up ovs' does not use one" || { rm -f "$fifo" "$out"; return 1; }
EOF
cat > "$A/m12.new" <<'EOF'
    :
EOF
check_fires "M12: 'ndt up ovs 4' keeps somebody's package" m12 \
            "🔴 'ndt up ovs 4' clears it as well"

# --- M13: --app with an empty value falls through to the baseline -----------------------------
# `--app=` and `--app ""` both leave NDT_APP_DIR empty. Read as "no package", the command builds
# the BASELINE fabric and CLEARS the knob -- under an argv that says --app. A flag given with no
# value is a typo, not a request for the default.
cat > "$A/m13.old" <<'EOF'
    if (( seen )) && [[ -z "$NDT_APP_DIR" ]]; then
EOF
cat > "$A/m13.new" <<'EOF'
    if false; then
EOF
check_fires "M13: an empty --app value silently means baseline" m13 \
            "🔴 --app= with an empty value is a usage error"

# --- M14: a proxy that will not start says nothing about why ----------------------------------
# proxy_agent/main.py raises AT IMPORT when a package will not load, and
# stack.sh can then only report `proxy did not open :8081`, which under a package is true of
# every possible cause. This puts the silence back.
cat > "$A/m14.old" <<'EOF'
        proxy_log_tail 10
EOF
cat > "$A/m14.new" <<'EOF'
        :
EOF
check_fires "M14: the proxy's own last words are not printed" m14 \
            "🔴 the PROXY's own last words are printed"

# --- M15: a fabric that never came up says nothing about why ---------------------
# The 2026-09-18 live round: `0/4 switches, manifest missing`, `look at the pane` -- and no
# pane, because the bridge had already exited and tmux reaps the session with the process. This
# puts that silence back.
# 🔴 The anchor carries the line BELOW it, and that is not decoration: `topo_log_tail 30` now
# appears twice in `ndt` (this branch and the topo-start-failed one, M17), so the bare call is
# no longer unique and the mutation would land in whichever copy came first.
# tests/shell/check_gate_anchors.py is what said so -- `count : 2 (want 1)` -- which is the
# whole reason that instrument exists.
cat > "$A/m15.old" <<'EOF'
            topo_log_tail 30
            rollback_up "the fabric never came up, and a half-built one holds :3005x/:909x"
EOF
cat > "$A/m15.new" <<'EOF'
            :
            rollback_up "the fabric never came up, and a half-built one holds :3005x/:909x"
EOF
check_fires "M15: the bridge's own last words are not printed" m15 \
            "🔴 the BRIDGE's own last words are printed"

# --- M16: they are printed, but underneath the rollback ---------------------------------------
# 🔴 A DIFFERENT DEFECT FROM M15 AND THE ONE THAT SURVIVES REVIEW. rollback_up runs `ndtwin-lab
# cleanup` and prints a screen of its own; a cause underneath that is a cause nobody reads, and
# "the tail is printed" would be satisfied either way.
cat > "$A/m16.old" <<'EOF'
            topo_log_tail 30
            rollback_up "the fabric never came up, and a half-built one holds :3005x/:909x"
EOF
cat > "$A/m16.new" <<'EOF'
            rollback_up "the fabric never came up, and a half-built one holds :3005x/:909x"
            topo_log_tail 30
EOF
check_fires "M16: the cause is printed underneath the rollback" m16 \
            "🔴 the cause is printed ABOVE the rollback"

# --- M17: the OTHER way the fabric step fails says nothing ------------------------------------
# `ndtwin-lab topo-start` can refuse on its own (a topo session already up, an untrusted config).
# The bridge may then never have run -- which is exactly why the tail is LABELLED as possibly the
# previous round's rather than dropped: the other likely cause is a bridge that died before tmux
# could report it, and for that one this is the only record there is.
cat > "$A/m17.old" <<'EOF'
            err "topo.log may be the PREVIOUS round's -- the bridge may not have started:"
            topo_log_tail 30
EOF
cat > "$A/m17.new" <<'EOF'
            :
EOF
check_fires "M17: a refused topo-start says nothing about the bridge" m17 \
            "🔴 the topology log is printed here too"

# --- M18: the verdict's denominator goes back to the global ten -------------------------------
# Exactly the live red of 2026-09-18: a four-switch package came up correctly and verify_p4_graph
# printed `kernel: 4 switches, 4 up (want 10/10)` and `is_enabled=4/10`, reporting a healthy
# fabric as two faults, because the want came off SWITCHES -- the literal 10 -- rather than off
# the model it was handed.
cat > "$A/m18.old" <<'EOF'
    local want_sw; want_sw="$(topo_model_switches "$topo")"
EOF
cat > "$A/m18.new" <<'EOF'
    local want_sw; want_sw="$SWITCHES"
EOF
check_fires "M18: the switch count comes off the global ten again" m18 \
            "🔴 a 4-switch package makes the want 4, not 10"

# --- M19-M23: the package pipeline and the sampling rate ---------------------
#
# The whole family is one shape: a number decoded from p4_proxy/p4_src/build/ndtwin_switch.json
# printed for a fabric that never loaded that file. That is X-2 with a different plane in it --
# for months `status` printed `1/256` on an OVS fabric out of the same artefact and the two
# agreed only by coincidence -- and the package pipeline is the third way to reach it.

# M19: the rate rows stop having a foreign branch, so the built json's number is printed for a
# switch running the exercise's own program.
cat > "$A/m19.old" <<'EOF'
        foreign:*)
            printf '  %-14s %s\n' "sample rate" "n/a (package pipeline)"
EOF
cat > "$A/m19.new" <<'EOF'
        never-taken:*)
            printf '  %-14s %s\n' "sample rate" "n/a (package pipeline)"
EOF
check_fires "M19: a package pipeline is given the built json's rate" m19 \
            "🔴 a package pipeline has no rate here" \
            "🔴 the whole report says the rate is n/a"

# M20: the predicate the ROW and the --check problem both read stops exempting a foreign
# pipeline. The row still says n/a (it returns before the stale branch), so what this costs is
# a `--check` that exits 1 over a file this fabric never read, with the row beside it saying so -- a yellow
# problem under a green row: the row and the exit code disagree, the mirror image of the red-row-over-rc-0 case test_ndt_round_baseline.sh section 8 pins.
cat > "$A/m20.old" <<'EOF'
    case "$kind" in foreign:*) return 1 ;; esac
EOF
cat > "$A/m20.new" <<'EOF'
    :
EOF
check_fires "M20: a foreign pipeline is judged stale after all" m20 \
            "🔴 a foreign pipeline is never stale" \
            "🔴 --check does not raise the stale-pipeline problem"

# M21: a package that will not load is reported as NDTwin's pipeline. The silent substitution
# app_package_row exists to remove, one row further down.
cat > "$A/m21.old" <<'EOF'
except Exception:
    print("unreadable")
EOF
cat > "$A/m21.new" <<'EOF'
except Exception:
    print("ndtwin")
EOF
check_fires "M21: an unparsable package reads as NDTwin's own pipeline" m21 \
            "🔴 a package that will not load is 'unreadable', NOT 'ndtwin'"

# M22: the per-switch pipelines are never consulted, so every package looks like NDTwin's --
# exactly what `ndt` said before G4 landed, and now a wrong answer rather than an old one.
cat > "$A/m22.old" <<'EOF'
    foreign = [s.dpid for s in pkg.switches if not pkg.pipeline_is_ndtwin(s.dpid, base)]
EOF
cat > "$A/m22.new" <<'EOF'
    foreign = []
EOF
check_fires "M22: per-switch pipelines are not consulted at all" m22 \
            "🔴 one switch on somebody else's program names the dpid"

# M23: the rate's own --check problems come back under a foreign pipeline.
cat > "$A/m23.old" <<'EOF'
    case "$kind" in foreign:*) return 0 ;; esac
EOF
cat > "$A/m23.new" <<'EOF'
    :
EOF
check_fires "M23: a foreign pipeline raises the built json's rate problems" m23 \
            "🔴 a foreign pipeline raises none of the rate problems" \
            "  nor any problem about the compiled rate"

# --- M24-M33: `verify_p4` over a fabric running the package's own program --------
#
# The family this time is one live defect and the three ways of over-correcting it. On
# 2026-09-18 `ndt up p4 --app <exercises/basic>` waited out CONVERGE_WAIT for twelve destination
# paths, read four, and ended `up, but not verified` over a fabric whose twelve ordered pairs all
# pinged at 0% loss -- because the proxy skips LLDP on a foreign pipeline by design. The
# over-corrections are: stop counting without checking that the proxy really did skip it (M24),
# stop gating on the entries too (M25, M30, M31), and turn the forwarding verdict into silence
# (M27) or keep it as a gate (M26).

# M24: the path count is abandoned on the strength of the KNOB, without reading what the proxy
# says -- the endpoint is not consulted and the answer is assumed. The same sentence would then
# be printed over a proxy that WAS discovering links and had found four of twelve, which is the
# fault the count exists to catch wearing this message as a disguise.
cat > "$A/m24.old" <<'EOF'
        skipped="$(switch_state_skipped <<<"$state")"; sk_rc=$?
EOF
cat > "$A/m24.new" <<'EOF'
        skipped="lldp_discovery"; sk_rc=0
EOF
check_fires "M24: 'NOT CHECKED' without asking the proxy at all" m24 \
            "🔴 a proxy that did NOT skip discovery is red" \
            "🔴 an endpoint with no control_plane is red too" \
            "🔴 'skipped: null' is NOT 'nothing was skipped'" \
            "  saying which question went unanswered"

# M24c: the unreadable case borrows the readable one's sentence. Still red -- the empty list has
# no lldp_discovery in it either -- but the report now says `control_plane.skipped is []`, i.e.
# quotes an answer as if the proxy had given one. "I could not ask" and "it answered nothing" are
# the two states this whole disclosure exists to keep apart, one layer up from the endpoint.
cat > "$A/m24c.old" <<'EOF'
        if (( sk_rc != 0 )); then
EOF
cat > "$A/m24c.new" <<'EOF'
        if false; then
EOF
check_fires "M24c: an unanswerable endpoint is quoted as having answered" m24c \
            "  and says the proxy gave no skipped list"

# M24b: the membership test goes, so ANY skip list satisfies it. A proxy reporting that it
# skipped `sflow_telemetry` while beaconing normally would have its path count dropped.
cat > "$A/m24b.old" <<'EOF'
        elif [[ ",$skipped," != *,lldp_discovery,* ]]; then
EOF
cat > "$A/m24b.new" <<'EOF'
        elif false; then
EOF
check_fires "M24b (widening): any skip list at all is enough" m24b \
            "🔴 a proxy that did NOT skip discovery is red"

# M25: a refused table entry stops failing the bring-up. That is the one thing NDTwin IS
# responsible for on this fabric -- the pipeline and the rules are both the package's, and
# applying them is the whole of NDTwin's job -- so `up. ready` over refused writes is a fabric
# reported healthy while carrying a hole the operator's next ping will find.
cat > "$A/m25.old" <<'EOF'
        if (( fail != 0 )); then
EOF
cat > "$A/m25.new" <<'EOF'
        if false; then
EOF
# 🔴 The named check is the fixture where the counts ADD UP and the proxy still reports refusals:
# with `applied != recorded` still in place, a 5-recorded/4-applied/1-failed switch is caught by
# the other branch printing word for word the same sentence, so the first draft of this mutation
# left the whole suite green. Two guards over one fact, where deleting either is invisible --
# That startup() M19 again, and the fixture is the fix.
check_fires "M25: refused table entries no longer fail the bring-up" m25 \
            "🔴 refusals are red even when the counts add up" \
            "🔴 and not the counts-disagree sentence, which is a different fault"

# M26: forwarding is a gate again. `ndt up` then exits 1 on every skeleton arm and on
# source_routing's solution (whose own answer to a plain ping is silence;
# that arm was measured with send.py/receive.py and a ttl), so drive_exercise.py never sees a red
# arm or a green one, only ERROR for both. This is the exact shape that was decided
# against, restored.
cat > "$A/m26.old" <<'EOF'
            verify_dataplane_reading "$src" "$dst" "$(switch_state_p4info_shas <<<"$state")"
EOF
cat > "$A/m26.new" <<'EOF'
            verify_dataplane "$src" "$dst" "the package's own program" || rc=1
EOF
check_fires "M26: a package fabric is failed for not forwarding" m26 \
            "🔴 a silent data plane does NOT fail a package fabric"

# M27: a package pipeline falls into the external branch. Both print `destination paths NOT
# CHECKED`, so the headline survives -- what is lost is the dpids, the proxy's own reason, and
# the entries gate entirely. An external plane has nothing on it; this one has the package's
# rules on it, and they are the thing worth checking.
cat > "$A/m27.old" <<'EOF'
    if [[ "$mode" == external ]]; then
        warn "proxy: destination paths NOT CHECKED -- this package declares an external control"
EOF
cat > "$A/m27.new" <<'EOF'
    if [[ "$mode" == external || -n "$foreign" ]]; then
        warn "proxy: destination paths NOT CHECKED -- this package declares an external control"
EOF
check_fires "M27: a package pipeline is reported as an external plane" m27 \
            "  naming the dpids the package's program is on" \
            "🔴 the entries the proxy applied are reported"

# M28: `ndt status --check` goes back to wanting `hosts * (hosts - 1)` destination paths on a
# fabric where nobody installed any. Every reading of the report on a package fabric exits 1,
# and the operator's next move is to debug a control plane that is behaving as designed.
cat > "$A/m28.old" <<'EOF'
            foreign:*)
                if [[ "$pkgmode" == external ]]; then
EOF
cat > "$A/m28.new" <<'EOF'
            never-taken:*)
                if [[ "$pkgmode" == external ]]; then
EOF
check_fires "M28: status wants paths nobody was ever going to install" m28 \
            "🔴 a package fabric is told the count is not a reading" \
            "🔴 and the shortfall is NOT a --check problem"

# [Co-developed with claude code -- Adam] M28b (09-28): the status row's external
# branch is never taken, so an external control plane on its own pipeline is told its count is
# the twin's guess over the declared links -- the guess the proxy no longer makes there.
cat > "$A/m28b.old" <<'EOF'
                if [[ "$pkgmode" == external ]]; then
EOF
cat > "$A/m28b.new" <<'EOF'
                if [[ "$pkgmode" == never-external ]]; then
EOF
check_fires "M28b: an external plane's no-path row is read as a guess" m28b \
            "🔴 an external plane on its own pipeline expects no path"

# [Co-developed with claude code -- Adam] M28c: a count of paths on an
# external control plane -- the guess coming back -- is never flagged.
cat > "$A/m28c.old" <<'EOF'
                    if [[ "$paths" =~ ^[0-9]+$ ]] && (( paths > 0 )); then
EOF
cat > "$A/m28c.new" <<'EOF'
                    if false; then
EOF
check_fires "M28c: a path count on an external plane is not flagged" m28c \
            "🔴 a nonzero count on an external plane is flagged" "🔴 and is a --check problem"

# M29: `up_p4` stops telling verify_p4 whose program is on the switches. Every branch above is
# then unreachable from the command that matters, while the functions themselves stay perfect --
# the startup() M19 shape (a decision that is right and never consulted).
cat > "$A/m29.old" <<'EOF'
    verify_p4 "$topo" "$want_paths" "$app_mode" "$app_pipe"
EOF
cat > "$A/m29.new" <<'EOF'
    verify_p4 "$topo" "$want_paths" "$app_mode"
EOF
check_fires "M29: the bring-up stops passing the pipeline kind on" m29 \
            "🔴 up_p4 passes the package's pipeline kind on"

# M30: applied < recorded with nothing reported as failed is accepted. "The proxy wrote four of
# five and called none of them a failure" is a count that disagrees with itself, and reading it
# as success is the "report zero rather than report an error" shape this project keeps finding.
cat > "$A/m30.old" <<'EOF'
        elif (( app != rec )); then
EOF
cat > "$A/m30.new" <<'EOF'
        elif false; then
EOF
check_fires "M30: entries that vanished between recorded and applied are fine" m30 \
            "🔴 applied < recorded with 0 failed is red too"

# M31: a switch that reports no `table_entries` at all is read as zero entries. An ABSENT count
# is not a zero -- the gate then passes every fabric whose proxy forgot to report, which is an
# unchecked gate printing `ok`.
cat > "$A/m31.old" <<'EOF'
    te = (sw[dpid] or {}).get("table_entries")
    if not isinstance(te, dict):
        raise SystemExit(1)
EOF
cat > "$A/m31.new" <<'EOF'
    te = (sw[dpid] or {}).get("table_entries") or {"recorded": 0, "applied": 0, "failed": 0}
EOF
check_fires "M31: a missing entry count is read as zero entries" m31 \
            "🔴 a switch that reports no table_entries is red"

# M32: the caveat under `ready` goes. The verdict word is unchanged and correct; what is lost is
# the paragraph saying NDTwin discovered no links, installed no routes, and quotes no sample
# rate for this fabric -- so `ready` means two different things depending on the package and
# nothing on the screen says which.
cat > "$A/m32.old" <<'EOF'
            warn "package pipeline: NDTwin discovered no links and installed no routes on this"
EOF
cat > "$A/m32.new" <<'EOF'
            warn "package pipeline:"
EOF
check_fires "M32: the ready line loses the paragraph that qualifies it" m32 \
            "🔴 and the caveat says what NDTwin did not do"

# M33: `unreadable` is treated as a foreign pipeline. A package this script could not parse is
# not evidence that the pipeline moved -- and this way round the consequence is worse than M21's,
# because an unparsable package would have its path count and its forwarding verdict both
# withdrawn on the strength of a file nobody could read.
cat > "$A/m33.old" <<'EOF'
    if [[ "$mode" != external && "$pipe" == foreign:* ]]; then
EOF
cat > "$A/m33.new" <<'EOF'
    if [[ "$mode" != external && "$pipe" != ndtwin && -n "$pipe" ]]; then
EOF
check_fires "M33: an unreadable package is treated as somebody else's pipeline" m33 \
            "  pipeline kind 'unreadable' still counts paths"

# --- M34: THE LIVE DEFECT ITSELF, in the form it shipped in ----------------------------------
#
# 🔴 THE ONE MUTATION THIS WHOLE GATE IS ABOUT, and the first version did not have it. Every
# other mutation here attacks a piece of the new branch; this one deletes the branch and puts
# `365c60e1` back. A foreign fabric falls into the counting loop, polls forty times for twelve
# destination paths the proxy has said it will never install, reads four, and ends
# `up, but not verified -- do not measure on this` -- which is exactly what
# `live-p1/runs/2026-09-18T095025Z_02_app_basic/20_up.txt` says, over a fabric whose twelve
# ordered pairs then pinged at 0% loss. The entries gate goes with it (it lives in the same
# branch), so the one thing NDTwin IS responsible for on that fabric stops being checked at the
# same moment the thing it is not responsible for starts failing the bring-up.
#
# 🔴 THE ANCHOR CARRIES THE LINE ABOVE IT. `    elif [[ -n "$foreign" ]]; then` occurs three
# times in verify_p4 -- the paths branch, the data-plane branch and the caveat -- so the elif
# alone would be a DUP and this mutation would be scored as a survivor rather than applied.
# The external branch's last warn is unique, and it is the line this elif hangs off.
# 🔴 THE ANCHOR MOVED LATER: the external-liveness change put the external plane's own probe gate between
# that warn and this elif, so the old pair no longer occurs and the mutation scored ANCHOR:0 --
# a survivor, correctly, because a mutation that cannot be applied has proved nothing. The line
# above the elif is now the probes call, which is equally unique.
cat > "$A/m34.old" <<'EOF'
        verify_p4_probes "$topo" || rc=1
    elif [[ -n "$foreign" ]]; then
EOF
cat > "$A/m34.new" <<'EOF'
        verify_p4_probes "$topo" || rc=1
    elif false; then
EOF
check_fires "M34: the live defect -- a package fabric is counted after all" m34 \
            "🔴 a package pipeline ends ready, not 'never settled'" \
            "🔴 it does NOT count paths and call four of twelve a failure" \
            "🔴 and NAMES the package fabric's path count as not checked" \
            "🔴 the entries the proxy applied are reported"

# --- M35: the entries gate runs and its answer is thrown away ---------------------------------
# The `ok` and the three `err` lines still print, the dpid is still named, and the bring-up
# still ends `up. ready`. A gate whose verdict nobody reads is a gate that is not there -- and
# this is the shape that survives a reading of the output, because the output is right.
cat > "$A/m35.old" <<'EOF'
        verify_p4_package_entries "$state" || rc=1
EOF
cat > "$A/m35.new" <<'EOF'
        verify_p4_package_entries "$state"
EOF
check_fires "M35: the entries gate's verdict is ignored" m35 \
            "🔴 one refused entry fails the bring-up" \
            "🔴 applied < recorded with 0 failed is red too" \
            "🔴 a switch that reports no table_entries is red" \
            "🔴 refusals are red even when the counts add up"

# --- M36-M42: external liveness is a reading and the probe is the gate ----------
#
# The family is one live measurement: live-p1/03 printed `kernel: 3 switches, 3 up` and its own
# `ndt status` one second later read `0 up, 3 enabled`. Nothing about the fabric changed in that
# second -- `3 up` was one read landing between two races (a background retry that writes isUp
# true, a 1 Hz pingWorker that writes it back false), over a fabric where no pipeline is loaded
# and the twin's own policy therefore calls every switch Down. So `up` stops being the gate and
# a question with a mechanical answer takes its place.

# M36: `up` is a gate on the external plane again -- the round-1 lottery restored. Every
# external bring-up is then green or red depending on which second `ndt` read the graph in.
cat > "$A/m36.old" <<'EOF'
    elif [[ "$mode" == external ]]; then
        # 🔴 THE SWITCH COUNT IS STILL A GATE; `up` AND `enabled` ARE A READING.
EOF
cat > "$A/m36.new" <<'EOF'
    elif false; then
        # 🔴 THE SWITCH COUNT IS STILL A GATE; `up` AND `enabled` ARE A READING.
EOF
check_fires "M36: external is judged on 'N up' again (the lottery)" m36 \
            "🔴 an external fabric with 0 up is GREEN" \
            "🔴 verify_p4_graph under external is green at 0 up" \
            "🔴 and up/enabled are named a READING"

# M37: the check that REPLACED it is not a gate -- the errors still print, the bring-up is still
# green. A switch nobody could reach is then reported and passed in the same breath, which is
# strictly worse than the state before this fix: it looks like it was checked.
cat > "$A/m37.old" <<'EOF'
        verify_p4_probes "$topo" || rc=1
EOF
cat > "$A/m37.new" <<'EOF'
        verify_p4_probes "$topo" || true
EOF
check_fires "M37: the probe gate's verdict is ignored" m37 \
            "🔴 a switch that could not be reached is red" \
            "🔴 a dpid the proxy never built a client for is red" \
            "🔴 a probe that never completes is red, not green"

# M38: FAILED_PRECONDITION is treated as silence. It is the designed answer of every switch on
# an external fabric, so this makes the ONLY state that plane is ever in a failure -- `ndt up`
# would never again report an external package as ready.
cat > "$A/m38.old" <<'EOF'
                if [[ "$detail" == FAILED_PRECONDITION* ]]; then
EOF
cat > "$A/m38.new" <<'EOF'
                if false; then
EOF
check_fires "M38: a switch with no program counts as unreachable" m38 \
            "🔴 an external fabric with 0 up is GREEN" \
            "🔴 because the probe is what was gated"

# M39 (widening): the switch COUNT stops being a gate on the external plane too. Then nothing at
# all about the kernel graph is asserted there -- a graph with two of three switches in it reads
# exactly like a healthy one, which is what "up is a reading" must not be allowed to become.
cat > "$A/m39.old" <<'EOF'
        if [[ "$total" == "$want_sw" ]]; then
EOF
cat > "$A/m39.new" <<'EOF'
        if true; then
EOF
check_fires "M39 (widening): external asserts nothing about the graph" m39 \
            "🔴 two switches under a three-switch model still FAILS"

# M40: the bounded re-read collapses to one look. `probe_ok: null` is "no probe has completed
# yet", which on a fabric one second old is the ordinary case -- so every external bring-up
# would race the proxy's first probe and lose about a fifth of the time.
cat > "$A/m40.old" <<'EOF'
    for i in 1 2 3 4 5; do
        state="$(proxy_switch_state)"
EOF
cat > "$A/m40.new" <<'EOF'
    for i in 1; do
        state="$(proxy_switch_state)"
EOF
check_fires "M40: the probe is read once, not up to five times" m40 \
            "🔴 a probe that lands on the third read is GREEN" \
            "🔴 which took exactly three reads"

# M41 (widening): a probe that never completed counts as answered. "Nobody has asked yet" and
# "it answered" become the same reading -- the exact substitution proxy_agent keeps `probe_ok`
# nullable to prevent, reproduced one layer up.
cat > "$A/m41.old" <<'EOF'
            *)
                err "proxy: switch $dpid did not answer the liveness probe: ${detail:-no probe yet}"
                rc=1 ;;
EOF
cat > "$A/m41.new" <<'EOF'
            *)
                answered=$(( answered + 1 )) ;;
EOF
check_fires "M41 (widening): an unanswered probe counts as answered" m41 \
            "🔴 a probe that never completes is red, not green" \
            "  and says which question went unanswered"

# M42: `ndt status --check` calls an external fabric broken again. Every reading of the report
# between `ndt up` and the exercise's controller exits 1 over "3 switch(es) are down", about a
# fabric doing exactly what its package asked for.
cat > "$A/m42.old" <<'EOF'
        if [[ "$statmode" == external ]]; then
EOF
cat > "$A/m42.new" <<'EOF'
        if false; then
EOF
check_fires "M42: --check reports an external fabric as down" m42 \
            "🔴 and --check does NOT call the fabric broken" \
            "🔴 and says they are a reading"

# --- M43-M47: the other direction of each external-liveness conditional, and the two unchecked-is-not-passed
#     paths. Every new `if` had been mutated ONE way only, so the cells that
#     say "this is external-ONLY" had never gone red for anything.

# M43 (widening): EVERY plane gets the external reading. `up` stops being a gate on NDTwin's own
# pipeline and on the baseline too -- a fabric NDTwin genuinely failed to bring up is then
# reported `ready` with its liveness printed as a reading. That is far worse than the defect
# this fix addresses: it is the same silence, applied where the numbers really are a verdict.
cat > "$A/m43.old" <<'EOF'
    elif [[ "$mode" == external ]]; then
        # 🔴 THE SWITCH COUNT IS STILL A GATE; `up` AND `enabled` ARE A READING.
EOF
cat > "$A/m43.new" <<'EOF'
    elif true; then
        # 🔴 THE SWITCH COUNT IS STILL A GATE; `up` AND `enabled` ARE A READING.
EOF
check_fires "M43 (widening): every plane gets the liveness reading" m43 \
            "🔴 the SAME graph on the baseline path is still red" \
            "  in the words it always had"

# M44 (widening): `--check` stops calling ANY fabric's switches down. The baseline and the
# NDTwin-pipeline package lose the one problem that says the fabric is not running, and the
# report exits 0 over a dead lab.
cat > "$A/m44.old" <<'EOF'
        if [[ "$statmode" == external ]]; then
EOF
cat > "$A/m44.new" <<'EOF'
        if true; then
EOF
check_fires "M44 (widening): no fabric is ever reported as down" m44 \
            "🔴 while an NDTwin-pipeline fabric with 0 up IS a problem" \
            "  and gets no reading line" \
            "  and so is the baseline fabric with no package"

# M45: an unreadable switch_state passes the probe gate. "I could not ask" becomes "they all
# answered" -- the substitution this gate was written to remove, on the gate itself.
cat > "$A/m45.old" <<'EOF'
        err "  failure, not a pass."
        return 1
EOF
cat > "$A/m45.new" <<'EOF'
        err "  failure, not a pass."
        return 0
EOF
check_fires "M45: an unreadable switch_state passes the probe gate" m45 \
            "🔴 an unreadable switch_state is RED, not a pass"

# M46: a model whose dpids cannot be read passes. There is then no list to check the proxy's
# report against and the gate says so and proceeds anyway.
cat > "$A/m46.old" <<'EOF'
        err "  is no list to check the proxy's report against. An unchecked gate is a failure."
        return 1
EOF
cat > "$A/m46.new" <<'EOF'
        err "  is no list to check the proxy's report against. An unchecked gate is a failure."
        return 0
EOF
check_fires "M46: an uncountable model passes the probe gate" m46 \
            "🔴 a model whose dpids cannot be read is RED too"

# M47: the mode never reaches verify_p4_graph. Every branch of the P4 mode handling is then unreachable from
# the command that matters while the function itself stays perfect -- the startup() M19 shape, and
# the same one M29 attacks one argument over.
cat > "$A/m47.old" <<'EOF'
    verify_p4_graph "$topo" "$mode" || rc=1
EOF
cat > "$A/m47.new" <<'EOF'
    verify_p4_graph "$topo" || rc=1
EOF
check_fires "M47: the bring-up stops telling the graph check the mode" m47 \
            "🔴 an external fabric with 0 up is GREEN"

# --- the controls: two behaviour-preserving rewrites -----------------------------------------
# 🔴 Without these the round says nothing. A harness that reported red for ANY edit would print
# `11 caught, 0 survived` above while catching nothing at all, and these are the edits that tell
# the two apart: same branch, same message, same file, written the long way.
cat > "$A/c1.old" <<'EOF'
    [[ "$state" == absent ]] && return 0
EOF
cat > "$A/c1.new" <<'EOF'
    if [[ "$state" == absent ]]; then
        return 0
    fi
EOF
check_control "C1: app_knob_clear's early return, written the long way" c1

cat > "$A/c2.old" <<'EOF'
            --app=*) NDT_APP_DIR="${a#--app=}"; seen=1 ;;
EOF
cat > "$A/c2.new" <<'EOF'
            --app=*) NDT_APP_DIR="${a:6}"; seen=1 ;;
EOF
check_control "C2: --app=<dir> stripped by offset instead of prefix" c2


# =================================================================================================
# The telemetry source, the emitter and the fingerprint.
#
# 🔴 THE SHAPE OF THIS FEATURE'S FAILURES IS SILENCE. A telemetry knob that is not written, an
# emitter whose death nobody notices, a fingerprint that cannot tell two proxies apart -- none of
# them produces an error message, a red row or a refused command. What they produce is a twin
# whose link usage is zero, or double, over a fabric every other row calls healthy.
# =================================================================================================

# --- M48 (M-D1): --telemetry does not reach the knob --------------------------------------------
# The operator names a source, the command accepts it, and the file three readers act on keeps
# the last round's word. Every banner still prints what was asked for.
cat > "$A/m48.old" <<'EOF'
    local tel_word="${NDT_TELEMETRY:-}" tel_word_rc=0
    if [[ -z "$tel_word" ]]; then
EOF
cat > "$A/m48.new" <<'EOF'
    local tel_word="" tel_word_rc=0
    if [[ -z "$tel_word" ]]; then
EOF
check_fires "M48: --telemetry never reaches the knob" m48 \
            "🔴 the flag is what lands in the knob" \
            "🔴 and the flag outranks the package" \
            "🔴 the start_bg fingerprint carries the telemetry source"

# --- M49 (widening): the bring-up writes `auto` over the package's own choice --------------------
# 🔴 THE PLAUSIBLE ONE. `auto` reads as "no opinion" and is not: it overrules a package that
# asked for `link`, and the round then reports that package's numbers as the package's.
cat > "$A/m49.old" <<'EOF'
        tel_word="$(telemetry_word_for_bring_up "$app_dir")" || tel_word_rc=$?
EOF
cat > "$A/m49.new" <<'EOF'
        tel_word="auto"
EOF
check_fires "M49 (widening): no flag means auto, overruling the package" m49 \
            "🔴 with no flag the PACKAGE decides"

# --- M50: a package that declares a word nobody knows falls back to auto -------------------------
# The proxy refuses to start on that word, so the fabric this builds is one nobody asked for --
# and the substitution happens in the one command that could have said so.
cat > "$A/m50.old" <<'EOF'
            err "the package declares telemetry.source '$p', which is not one of: $TELEMETRY_WORDS"
            return 2
EOF
cat > "$A/m50.new" <<'EOF'
            echo auto
            return 0
EOF
check_fires "M50: an unknown declared source falls back to auto" m50 \
            "🔴 a package declaring a word nobody knows refuses" \
            "  naming the word and the four it accepts"

# --- M51: the knob is only written when a word was asked for -------------------------------------
# 🔴 INVISIBLE ON THE ROUND THAT DOES IT AND WRONG ON THE NEXT ONE. With the write skipped, the
# fabric this command builds inherits whatever the last round chose, and the banner it prints is
# the one the operator asked for.
cat > "$A/m51.old" <<'EOF'
    telemetry_knob_apply "$tel_word" || {
EOF
cat > "$A/m51.new" <<'EOF'
    [[ -n "${NDT_TELEMETRY:-}" ]] && telemetry_knob_apply "$tel_word" || {
EOF
check_fires "M51: a bring-up that asked for nothing leaves the last round's word" m51 \
            "🔴 a stale knob does NOT survive a bring-up that asked for nothing"

# --- M72: applying `auto` writes the word into the file instead of removing it ------------------
# 🔴 A COMMAND INVENTING STATE TO DESCRIBE A DEFAULT. A file containing `auto` says exactly what
# its own absence already said, and it is a file: it appears in `git status` of whatever tree the
# bring-up ran in, and every later reader has to know that `auto` and absent are the same thing.
# It is also how a test that drives up_p4 against the real checkout starts leaving junk in it.
cat > "$A/m72.old" <<'EOF'
    [[ "$w" != auto ]] && { telemetry_knob_write "$w"; return $?; }
EOF
cat > "$A/m72.new" <<'EOF'
    telemetry_knob_write "$w"; return $?
EOF
check_fires "M72: applying auto writes a file instead of removing one" m72 \
            "  a package that declares nothing leaves no knob" \
            "🔴 a stale knob does NOT survive a bring-up that asked for nothing"

# --- M52: the refusal path writes the knob anyway -------------------------------------------------
# The FIXED-ISSUES G-47 shape with a third file in it: a bring-up that said no, having already chosen a
# telemetry source for the fabric it refused to build.
cat > "$A/m52.old" <<'EOF'
        if ! app_preflight "$app_dir"; then
EOF
cat > "$A/m52.new" <<'EOF'
        telemetry_knob_apply "${NDT_TELEMETRY:-auto}" >/dev/null 2>&1
        if ! app_preflight "$app_dir"; then
EOF
check_fires "M52: a refused bring-up has already chosen a source" m52 \
            "🔴 a FAILED pre-flight leaves the telemetry knob alone"

# --- M53: --telemetry with no value means the default ---------------------------------------------
# `--telemetry=` then builds whatever the package declares under an argv that says otherwise --
# --app's own defect, on the flag beside it.
cat > "$A/m53.old" <<'EOF'
    if (( tseen )); then
        if [[ -z "$NDT_TELEMETRY" ]]; then
EOF
cat > "$A/m53.new" <<'EOF'
    if (( tseen )); then
        if false; then
EOF
# 🔴 NOT THE rc CELL. With this branch gone the empty value falls through to
# telemetry_word_valid, which refuses "" as well -- rc 2 either way, for a reason that has
# nothing to do with the flag having been GIVEN. What sees it is the sentence: `--telemetry=`
# is a typo and `--telemetry link` on a package that declares `none` is not, and only the
# refusal that knows the flag was seen can tell an operator which one they typed.
check_fires "M53: --telemetry= is read as 'no flag'" m53 \
            "  saying why an empty value is not 'no flag'"

# --- M54: any word is a telemetry source ----------------------------------------------------------
# The knob then carries something the proxy refuses to start on, and the refusal happens two
# commands later with no argv anywhere near it.
cat > "$A/m54.old" <<'EOF'
        if ! telemetry_word_valid "$NDT_TELEMETRY"; then
EOF
cat > "$A/m54.new" <<'EOF'
        if false; then
EOF
check_fires "M54: any word is accepted as a telemetry source" m54 \
            "🔴 a word that is not a source is a usage error"

# --- M55: --telemetry is accepted on the OVS plane -------------------------------------------------
cat > "$A/m55.old" <<'EOF'
        if [[ -n "$NDT_TELEMETRY" && "${plan%% *}" != up_p4 ]]; then
EOF
cat > "$A/m55.new" <<'EOF'
        if false; then
EOF
check_fires "M55: --telemetry is accepted on the OVS plane" m55 \
            "🔴 --telemetry on the OVS plane is refused"

# --- M56 (M-D2): a dead emitter is not a --check problem --------------------------------------------
# 🔴 THE ROW STAYS. The screen still says `link emitter: DEAD`, and only the problem list decides
# whether anything ACTS on it -- which is the difference between a row a person may read and a
# verdict a script does.
cat > "$A/m56.old" <<'EOF'
            STATUS_TELEMETRY_PROBLEMS+=("the link-telemetry emitter is DEAD: $LINK_TELEMETRY_MANIFEST names pid $pid and no such process exists -- every 'link' switch is sampling into a netlink group nobody is reading") ;;
EOF
cat > "$A/m56.new" <<'EOF'
            ;;
EOF
check_fires "M56: a DEAD link emitter is printed but not a problem" m56 \
            "🔴 and it is a --check problem"

# --- M57 (widening): no manifest is reported as a dead emitter --------------------------------------
# 🔴 THE OPPOSITE MISTAKE, and it is the one that makes the check useless rather than silent:
# every cooperative fabric has no manifest, so --check would be red on the baseline lab for ever
# and the row would stop meaning anything.
cat > "$A/m57.old" <<'EOF'
    [[ -e "$LINK_TELEMETRY_MANIFEST" ]] || { echo "none - - -"; return 0; }
EOF
cat > "$A/m57.new" <<'EOF'
    [[ -e "$LINK_TELEMETRY_MANIFEST" ]] || { echo "dead - 0 -"; return 0; }
EOF
check_fires "M57 (widening): an absent manifest reads as a dead emitter" m57 \
            "🔴 and NO manifest is not a problem at all"

# --- M58: a knob naming a word nobody knows is printed and not raised ---------------------------------
cat > "$A/m58.old" <<'EOF'
        STATUS_TELEMETRY_PROBLEMS+=("the telemetry knob ($rel) names '$knobw', which is not one of: $TELEMETRY_WORDS -- the proxy refuses to start on it")
EOF
cat > "$A/m58.new" <<'EOF'
        :
EOF
check_fires "M58: an unusable telemetry knob is not a --check problem" m58 \
            "  and --check lists it as a problem"

# --- M59 (M-D3): verify_p4 does not check the emitter behind a `link` switch ----------------------------
# The switches say `link`, the tc filters are attached, the emitter is gone, and the bring-up
# ends `ready` over a fabric whose telemetry goes nowhere.
cat > "$A/m59.old" <<'EOF'
                if [[ "$emit_state" != alive ]]; then
EOF
cat > "$A/m59.new" <<'EOF'
                if false; then
EOF
check_fires "M59: a link fabric with no emitter passes the gate" m59 \
            "🔴 a link fabric with no emitter behind it is red"

# --- M60: a switch that discloses no telemetry at all passes -------------------------------------------
# "It did not say" becomes "cooperative, as usual" -- the silent substitution app_package_row
# exists to remove, one endpoint over.
cat > "$A/m60.old" <<'EOF'
        if [[ "$src" == absent ]]; then
EOF
cat > "$A/m60.new" <<'EOF'
        if false; then
EOF
# 🔴 NOT THE rc CELL, AND THE GATE IS WHAT SAID SO. With this branch gone the switch falls
# through to the source COMPARISON -- the reader emits the literal word `absent`, which does
# not equal `cooperative`, so the gate still returns 1. Same exit code, a completely different
# sentence, and the difference matters to whoever reads it: "the proxy resolved a different
# source" sends an operator to look at the proxy's own resolution, and "the proxy said nothing"
# sends them to look at whether it is disclosing at all.
check_fires "M60: a switch with no telemetry object passes the gate" m60 \
            "  and 'it did not say' is not 'as usual'"

# --- M61 (widening): the two answers are not compared at all ---------------------------------------------
# 🔴 THE WHOLE POINT OF THE GATE. `ndt` resolved one source and the proxy resolved another; one of
# them built the fabric and the other is sampling it, and with the comparison gone the bring-up is
# green over exactly that.
cat > "$A/m61.old" <<'EOF'
        if [[ "$src" != "$want" ]]; then
EOF
cat > "$A/m61.new" <<'EOF'
        if false; then
EOF
# 🔴 NOT THE rc CELL either, and for the same reason one mutation up. With the comparison gone
# the disagreeing switch falls into the branch for the source THIS script resolved -- it is
# `cooperative`, its clone_session is false because the proxy really put it on `link`, and the
# gate returns 1 complaining about a missing clone session. The fabric is misreported and the
# exit code is identical; the sentence is the whole of what changed.
check_fires "M61 (widening): the proxy's source is never compared to this one" m61 \
            "  naming both answers"

# --- M62: a cooperative switch with no clone session passes -----------------------------------------------
cat > "$A/m62.old" <<'EOF'
                if [[ "$clone" != true ]]; then
EOF
cat > "$A/m62.new" <<'EOF'
                if false; then
EOF
check_fires "M62: a cooperative switch that clones nothing passes" m62 \
            "🔴 a cooperative switch with no clone session is red"

# --- M63: an unreadable switch_state passes the telemetry gate -----------------------------------------------
cat > "$A/m63.old" <<'EOF'
        err "  cannot say which telemetry source each switch is on. An unchecked gate is not"
        err "  a passed one."
        return 1
EOF
cat > "$A/m63.new" <<'EOF'
        err "  cannot say which telemetry source each switch is on. An unchecked gate is not"
        err "  a passed one."
        return 0
EOF
check_fires "M63: an unreadable switch_state passes the telemetry gate" m63 \
            "🔴 an unreadable switch_state is red, not a pass"

# --- M64: verify_p4 never runs the telemetry gate -------------------------------------------------------------
# 🔴 THE STARTUP() M19 SHAPE. The function stays perfect and becomes unreachable from the one command
# that would have run it, and every unit cell above stays green.
cat > "$A/m64.old" <<'EOF'
    verify_p4_telemetry "$pipe" "$state" || rc=1
EOF
cat > "$A/m64.new" <<'EOF'
    true
EOF
check_fires "M64: the bring-up never runs the telemetry gate" m64 \
            "🔴 verify_p4 runs the telemetry gate" \
            "🔴 and its verdict reaches the bring-up's rc"

# --- M65: the gate's verdict does not reach the bring-up's rc ---------------------------------------------------
cat > "$A/m65.old" <<'EOF'
    verify_p4_telemetry "$pipe" "$state" || rc=1
EOF
cat > "$A/m65.new" <<'EOF'
    verify_p4_telemetry "$pipe" "$state" || true
EOF
check_fires "M65: the telemetry gate is run and its verdict ignored" m65 \
            "🔴 and its verdict reaches the bring-up's rc"

# --- M66: `auto` resolves foreign switches to cooperative --------------------------------------------------------
# 🔴 THE ONE THAT DOUBLE-COUNTS. A switch running somebody else's program has no NDTwin
# cooperative header at all, so `cooperative` there means the proxy writes a clone session for a
# pipeline that cannot clone -- and the link emitter, which the fabric DID attach, is then the
# only source while the twin believes there are two.
# 🔴 THE ANCHOR MOVED WITH THE RULE. `ndt` no longer re-derives the
# split from `foreign:<dpids>`: it CALLS app_package.telemetry_source once per switch, which is
# the only implementation of the three telemetry-source layers on this side of the merge. So the edit that
# reproduces the old defect is the one that asks about ONE switch and prints its answer for all
# of them -- the same fabric-wide claim, reached the new way.
cat > "$A/m66.old" <<'EOF'
    rows = [(s.dpid, app_package.telemetry_source(pkg, s.dpid, knob_path=knob, base_dir=base))
            for s in pkg.switches]
EOF
cat > "$A/m66.new" <<'EOF'
    one = app_package.telemetry_source(pkg, pkg.switches[0].dpid, knob_path=knob, base_dir=base)
    rows = [(s.dpid, one) for s in pkg.switches]
EOF
check_fires "M66: auto puts a foreign switch on the cooperative source" m66 \
            "🔴 auto over a mixed package splits switch by switch"

# --- M67: an unreadable package resolves to cooperative ------------------------------------------------------------
cat > "$A/m67.old" <<'EOF'
        unreadable) printf '%s\n' "ALL unresolved (the package could not be parsed)"; return 0 ;;
EOF
cat > "$A/m67.new" <<'EOF'
        unreadable) printf '%s\n' "ALL cooperative"; return 0 ;;
EOF
check_fires "M67: an unreadable package is resolved as cooperative" m67 \
            "🔴 an unreadable package resolves to NOTHING, not to a default"

# --- M68: `ndt clean` on its own leaves the telemetry knob over a fabric that is gone ---------------------------------
# [Co-developed with claude code -- Adam] The behaviour before: `ndt status` went on printing the
# last bring-up's word after a restore. (Until 2026-12-14 this row was the opposite mutation, a
# teardown that clears the knob, which is now what the product does.)
cat > "$A/m68.old" <<'EOF'
    (( run_owned )) && telemetry_knob_settle "this check"
EOF
cat > "$A/m68.new" <<'EOF'
    :
EOF
check_fires "M68: 'ndt clean' leaves the telemetry knob over a fabric that is gone" m68 \
            "  and 'ndt clean' removes it too"

# --- M69: a live emitter is not reported as residue ----------------------------------------------------------------------
# A python process holding a psample netlink group while the fabric under it is gone, and nothing
# on the teardown's screen names it.
cat > "$A/m69.old" <<'EOF'
            warn "residue: the link-telemetry emitter is still running -- pid $em_pid, $em_nsw switch(es)"
EOF
cat > "$A/m69.new" <<'EOF'
            info "link telemetry emitter pid $em_pid still running, $em_nsw switch(es)"
EOF
check_fires "M69: a surviving link emitter is not called residue" m69 \
            "🔴 an emitter that outlived the teardown is residue"

# --- M70 (re-anchored): the stale manifest is neither removed nor reported ----
# 🔴 THE ANCHOR MOVED WITH THE BEHAVIOUR. Until the first live run this mutation deleted the
# `residue: ... is gone.` warning, because reporting was all `ndt down` did with a dead pid.
# A later change replaced that report with a REMOVAL, so the old anchor is gone and the
# mutation worth making is the one that drops the whole `dead` arm: no removal, no sentence,
# and the next reader of that file is told about an emitter that does not exist.
cat > "$A/m70.old" <<'EOF'
            if rm -f "$LINK_TELEMETRY_MANIFEST" 2>/dev/null; then
                say "stale link manifest removed (pid $em_pid gone)"
            else
EOF
cat > "$A/m70.new" <<'EOF'
            if true; then
                :
            else
EOF
check_fires "M70: a stale link-telemetry manifest is left in place, silently" m70 \
            "🔴 a stale manifest is REMOVED, not reported" \
            "🔴 and the file really is gone"

# --- M74: the stale manifest goes back to being reported ---------------------
# 🔴 THE LIVE DEFECT, RESTORED. `topo-stop`'s SIGHUP kills the pane's process group before
# tear_down can run, so live 02/03/05 all ended with a manifest naming a dead pid. Reporting it
# and exiting non-zero does the reporting half of a teardown and skips the doing -- and every
# one of those rounds then reads as a failed teardown for a file `ndt down` could have deleted.
cat > "$A/m74.old" <<'EOF'
            if rm -f "$LINK_TELEMETRY_MANIFEST" 2>/dev/null; then
                say "stale link manifest removed (pid $em_pid gone)"
EOF
cat > "$A/m74.new" <<'EOF'
            if false; then
                say "stale link manifest removed (pid $em_pid gone)"
EOF
check_fires "M74: a provably stale link manifest is reported, not removed" m74 \
            "🔴 a stale manifest is REMOVED, not reported" \
            "🔴 and the file really is gone"

# --- M75 (widening): a LIVE emitter's manifest is deleted too -------------------------------------
# 🔴 THE CONTROL FOR M74, and the line it draws. `dead` is removable because
# `process_is_the_emitter` has just proved nothing is running; `alive` is a root process this
# command must not touch, and deleting the manifest that names it would remove the only record
# of which pid to stop.
cat > "$A/m75.old" <<'EOF'
        alive)
            warn "residue: the link-telemetry emitter is still running -- pid $em_pid, $em_nsw switch(es)"
EOF
cat > "$A/m75.new" <<'EOF'
        alive)
            rm -f "$LINK_TELEMETRY_MANIFEST"
            warn "residue: the link-telemetry emitter is still running -- pid $em_pid, $em_nsw switch(es)"
EOF
check_fires "M75 (widening): a live emitter's manifest is deleted as well" m75 \
            "  the manifest is left exactly where it was"

# --- M76 (2026-09-27): `alive` is asked with the pid alone ------------------------------
# 🔴 The bring-up records the emitter's argv and start time beside its pid, and the root teardown
# will not signal a process that does not match them. A status row that asked with the pid alone
# would call "alive" -- and print `kill <pid>` for -- a process that teardown refuses to touch.
# The fixture emitter is in the launcher's four-word shape (nothing else may ever
# read alive), so by pid and shape alone it IS alive; the cell that dies is the manifest naming
# that same pid with a start time it never had -- only the recorded identity reads that DEAD.
# [Co-developed with claude code -- Adam]
cat > "$A/m76.old" <<'EOF'
alive = link_telemetry.emitter_is_running(d)
EOF
cat > "$A/m76.new" <<'EOF'
alive = link_telemetry.process_is_the_emitter(pid)
EOF
check_fires "M76 (K): ndt asks whether the emitter is alive by its pid alone" m76 \
            "🔴 its own pid with a start it never had is DEAD, not alive"

# --- two more controls, for the half of the file this round added ------------------------------------
# 🔴 Without them the eleven "caught" lines above say nothing about the NEW cells: a suite that
# reddened for any edit to the telemetry code would print the same table.
cat > "$A/c3.old" <<'EOF'
    local w="$1" x
    for x in $TELEMETRY_WORDS; do [[ "$w" == "$x" ]] && return 0; done
    return 1
EOF
cat > "$A/c3.new" <<'EOF'
    local w="$1" x
    for x in $TELEMETRY_WORDS; do
        if [[ "$w" == "$x" ]]; then
            return 0
        fi
    done
    return 1
EOF
check_control "C3: telemetry_word_valid written the long way" c3

cat > "$A/c4.old" <<'EOF'
    local shaped
    shaped="$(app_shaped_links)"
EOF
cat > "$A/c4.new" <<'EOF'
    local shaped                    # the links the package asks to be shaped
    shaped="$(app_shaped_links)"
EOF
check_control "C4: the shaped-links read split over two lines" c4

# --- M77..M86: `ndt up p4 --app <exercise dir>` (section 22) ---------------------------------
# [Co-developed with claude code -- Adam]
# The converter's own decisions are tools/p4_exercise/tests/test_one_step.py's (its gate is
# tests/shell/mutate_p4_one_step.sh); these are ndt's half: the branch is taken, the flags reach
# the converter, a refusal stays a refusal, and the package brought up is the generated one.
cat > "$A/m77.old" <<'EOF'
        elif [[ ! -f "$(app_manifest "$app_dir")" ]] &&
EOF
cat > "$A/m77.new" <<'EOF'
        elif false &&
EOF
check_fires "M77: an exercise directory is not converted" m77 \
            "🔴 an exercise directory comes up"

cat > "$A/m78.old" <<'EOF'
        elif (( ${#NDT_APP_EXERCISE_ARGV[@]} )); then
EOF
cat > "$A/m78.new" <<'EOF'
        elif false; then
EOF
check_fires "M78 (widening): exercise flags beside a package are ignored" m78 \
            "🔴 an exercise flag beside a package is a usage error"

cat > "$A/m79.old" <<'EOF'
    if (( rc != 0 )) || [[ -z "$APP_FROM_EXERCISE" || ! -d "$APP_FROM_EXERCISE" ]]; then
EOF
cat > "$A/m79.new" <<'EOF'
    if [[ -z "$APP_FROM_EXERCISE" || ! -d "$APP_FROM_EXERCISE" ]]; then
EOF
check_fires "M79: a refused conversion is brought up anyway" m79 \
            "🔴 the converter's rc 5 is a refusal (5)" "🔴 the converter's rc 1 is a refusal (5)"

cat > "$A/m80.old" <<'EOF'
    "$py" "$tool" "$dir" --run-dir "$REPO/.test_run" --in-use "$(app_knob_dir)" \
EOF
cat > "$A/m80.new" <<'EOF'
    "$py" "$tool" "$dir" --run-dir "$REPO/.test_run" \
EOF
check_fires "M80: the knob's package is not passed as --in-use" m80 \
            "🔴 the knob's package is handed over as --in-use" \
            "🔴 with the knob naming it, a different result is refused (5)"

cat > "$A/m81.old" <<'EOF'
        --emit-path "$emit" ${NDT_APP_EXERCISE_ARGV[@]+"${NDT_APP_EXERCISE_ARGV[@]}"}; rc=$?
EOF
cat > "$A/m81.new" <<'EOF'
        --emit-path "$emit"; rc=$?
EOF
check_fires "M81: the exercise flags never reach the converter" m81 \
            "🔴 --topology reaches it with its value" "🔴 --table-owner reaches it with its value"

cat > "$A/m82.old" <<'EOF'
            --topology|--p4|--role-ipv4-route|--table-owner|--mode) xwant="$a" ;;
EOF
cat > "$A/m82.new" <<'EOF'
EOF
check_fires "M82: the exercise flags are left in argv" m82 \
            "--role-ipv4-route <spec> keeps its value" "🔴 and only the plane is left for resolve_up_target"

cat > "$A/m83.old" <<'EOF'
    if (( ${#NDT_APP_EXERCISE_ARGV[@]} )) && (( ! seen )); then
EOF
cat > "$A/m83.new" <<'EOF'
    if false; then
EOF
check_fires "M83 (widening): an exercise flag without --app is accepted" m83 \
            "🔴 an exercise flag without --app is a usage error"

cat > "$A/m84.old" <<'EOF'
    (( rc == 2 )) && return 2
EOF
cat > "$A/m84.new" <<'EOF'
    :
EOF
check_fires "M84: the converter's usage error becomes a refusal" m84 \
            "🔴 the converter's usage error stays a usage error (2)"

cat > "$A/m85.old" <<'EOF'
            app_dir="$APP_FROM_EXERCISE"
EOF
cat > "$A/m85.new" <<'EOF'
            :
EOF
check_fires "M85: the exercise directory itself is brought up, not the package" m85 \
            "🔴 the knob names the GENERATED package, not the exercise"

cat > "$A/m86.old" <<'EOF'
    tool="${NDT_APP_ONE_STEP:-$REPO/tools/p4_exercise/one_step.py}"
EOF
cat > "$A/m86.new" <<'EOF'
    tool="${NDT_APP_ONE_STEP:-$REPO/tools/p4_exercise/convert.py}"
EOF
check_fires "M86: the default converter is some other tool" m86 \
            "  named by its path in this checkout"

cat > "$A/c5.old" <<'EOF'
    for f in "$1"/topology.json "$1"/*/topology.json; do
EOF
cat > "$A/c5.new" <<'EOF'
    for f in "$1/topology.json" "$1"/*/topology.json; do   # the top, then one level down
EOF
check_control "C5: app_is_exercise's glob written with the quote moved" c5


# --- M87..M97 (2026-10-30): the one-step path's guards, each named by the cell it must redden ----
# [Co-developed with claude code -- Adam]
cat > "$A/m87.old" <<'EOF'
        elif [[ ! -f "$(app_manifest "$app_dir")" ]] &&
EOF
cat > "$A/m87.new" <<'EOF'
        elif true ||
EOF
check_fires "M87 (widening): a package is handed to the converter too" m87 \
            "🔴 the converter was not run" "🔴 and never reaches the converter"

cat > "$A/m88.old" <<'EOF'
        elif (( ${#NDT_APP_EXERCISE_ARGV[@]} )); then
EOF
cat > "$A/m88.new" <<'EOF'
        elif true; then
EOF
check_fires "M88 (widening): a package with no exercise flags is refused" m88 \
            "🔴 a package with no exercise flags is today's path"

cat > "$A/m89.old" <<'EOF'
            app_from_exercise "$app_dir" || return $?
EOF
cat > "$A/m89.new" <<'EOF'
            app_from_exercise "$app_dir"
EOF
check_fires "M89: the converter's refusal is not a refusal of the bring-up" m89 \
            "🔴 the converter's usage error stays a usage error (2)" "🔴 and the knob was not written"

cat > "$A/m90.old" <<'EOF'
    if (( rc != 0 )) || [[ -z "$APP_FROM_EXERCISE" || ! -d "$APP_FROM_EXERCISE" ]]; then
EOF
cat > "$A/m90.new" <<'EOF'
    if (( rc != 0 )); then
EOF
check_fires "M90: a converter that names no package is believed" m90 \
            "🔴 rc 0 with no package path named is refused by the converter step"

cat > "$A/m91.old" <<'EOF'
    [[ -r "$tool" ]] || { err "no exercise converter at $tool"; return 5; }
EOF
cat > "$A/m91.new" <<'EOF'
    [[ -r "$tool" ]] || { err "no exercise converter at $tool"; return 1; }
EOF
check_fires "M91: a missing converter is a dirty reading (1), not a refusal" m91 \
            "🔴 a missing converter is a refusal (5)"

cat > "$A/m92.old" <<'EOF'
        if [[ ! -f "$(app_manifest "$app_dir")" && -f "$(app_model_path "$app_dir")" ]]; then
EOF
cat > "$A/m92.new" <<'EOF'
        if false; then
EOF
check_fires "M92: a package that lost its package.json is converted again" m92 \
            "🔴 a package without its package.json is refused (5)" "🔴 and is not converted again"

cat > "$A/m93.old" <<'EOF'
        case "$sub" in build|logs|pcaps|ndtwin) continue ;; esac
EOF
cat > "$A/m93.new" <<'EOF'
EOF
check_fires "M93 (widening): a topology.json under build/ makes an exercise" m93 \
            "🔴 a topology.json under build/ does not make an exercise"

cat > "$A/m95.old" <<'EOF'
            if [[ -n "$APP_FROM_EXERCISE" ]]; then
EOF
cat > "$A/m95.new" <<'EOF'
            if false; then
EOF
check_fires "M95: a pre-flight refusal says nothing was written" m95 \
            "🔴 and the refusal says the generated package was written" "🔴 not that nothing was written"

cat > "$A/m96.old" <<'EOF'
    app_is_generated "$dir" && extra=(--no-role-suggestion)
EOF
cat > "$A/m96.new" <<'EOF'
    :
EOF
check_fires "M96: the generated package's pre-flight suggests a package.json edit" m96 \
            "🔴 its pre-flight prints no role suggestion" \
            "🔴 and its pre-flight prints no role suggestion either" \
            "🔴 and no package.json suggestion beside them" "🔴 and pre-flight does not suggest one anyway"

cat > "$A/m97.old" <<'EOF'
    app_is_generated "$dir" && extra=(--no-role-suggestion)
EOF
cat > "$A/m97.new" <<'EOF'
    extra=(--no-role-suggestion)
EOF
check_fires "M97 (widening): every package's pre-flight drops the suggestion" m97 \
            "🔴 and its pre-flight is not told to drop the suggestion"

cat > "$A/m98.old" <<'EOF'
    real="$(readlink -f "$1" 2>/dev/null)" || return 1
EOF
cat > "$A/m98.new" <<'EOF'
    real="$1"
EOF
check_fires "M98: a generated package reached through a symlink is not one" m98 \
            "🔴 so is one reached through a symlink"

cat > "$A/m94.old" <<'EOF'
    if [[ "$NDT_APP_DIR" == *$'\n'* || "$NDT_APP_DIR" == *$'\r'* ]]; then
EOF
cat > "$A/m94.new" <<'EOF'
    if false; then
EOF
check_fires "M94: a typed path with a line break is taken" m94 \
            "🔴 a directory whose name ends in a line break is a usage error"

cat > "$A/m99.old" <<'EOF'
    if [[ "$NDT_APP_DIR$app_real" == *$'\n'* || "$NDT_APP_DIR$app_real" == *$'\r'* ]]; then
EOF
cat > "$A/m99.new" <<'EOF'
    if false; then
EOF
check_fires "M99: a logical or resolved path with a line break is taken" m99 \
            "🔴 so is a path that resolves to one with a line break" \
            "🔴 a logical path with a line break is a usage error"

cat > "$A/m100.old" <<'EOF'
    if [[ "$NDT_APP_DIR$app_real" == *$'\n'* || "$NDT_APP_DIR$app_real" == *$'\r'* ]]; then
EOF
cat > "$A/m100.new" <<'EOF'
    if [[ "$app_real" == *$'\n'* || "$app_real" == *$'\r'* ]]; then
EOF
check_fires "M100: only the resolved path is asked" m100 \
            "🔴 a logical path with a line break is a usage error"


# --- M101..M109: what an --app bring-up leaves behind, and what it says it did (section 24) ------
# [Co-developed with claude code -- Adam]
cat > "$A/m101.old" <<'EOF'
    app_knob_count_restore || { down_rc=1; not_verified "putting host_count_override back"; }
EOF
cat > "$A/m101.new" <<'EOF'
    :
EOF
check_fires "M101: 'ndt down' leaves the knob where --app put it" m101 \
            "🔴 'ndt down' puts the knob back" \
            "🔴 and 'ndt release' then succeeds with no hand-written number"

cat > "$A/m102.old" <<'EOF'
    if ! app_knob_count_holds; then
EOF
cat > "$A/m102.new" <<'EOF'
    if false; then
EOF
check_fires "M102 (widening): a knob the user changed is put back too" m102 \
            "🔴 a knob changed after the bring-up is left as it is"

cat > "$A/m103.old" <<'EOF'
        else
            app_knob_count_forget
        fi
EOF
cat > "$A/m103.new" <<'EOF'
        else
            :
        fi
EOF
check_fires "M103 (widening): a typed host count keeps the app's record" m103 \
            "🔴 'ndt up p4 4' after an --app bring-up forgets the app's record"

cat > "$A/m104.old" <<'EOF'
            [[ "$KNOB_ENTRY" != "$knob_wanted" ]] && app_knob_count_note "$knob_wanted"
EOF
cat > "$A/m104.new" <<'EOF'
            :
EOF
check_fires "M104: the --app write is not recorded" m104 \
            "🔴 'ndt down' puts the knob back"

cat > "$A/m105.old" <<'EOF'
    claim_note_up "$up_what"
EOF
cat > "$A/m105.new" <<'EOF'
    claim_note_up "p4 $hosts"
EOF
check_fires "M105: the claim note names a host count for an app" m105 \
            "🔴 the claim note names the app, not a host count"

cat > "$A/m106.old" <<'EOF'
            --topology|--p4|--role-ipv4-route|--table-owner|--mode) xwant="$a" ;;
EOF
cat > "$A/m106.new" <<'EOF'
            --topology|--p4|--role-ipv4-route|--table-owner) xwant="$a" ;;
EOF
check_fires "M106: --mode is not handed to the converter" m106 \
            "🔴 --mode reaches the converter with its value"

cat > "$A/m107.old" <<'EOF'
    elif [[ "$app_pipe" == foreign:* ]]; then
EOF
cat > "$A/m107.new" <<'EOF'
    elif false; then
EOF
check_fires "M107: the header quotes NDTwin's rate for a package pipeline" m107 \
            "🔴 a package pipeline's header quotes no rate for the package's switches"

cat > "$A/m108.old" <<'EOF'
            if [[ ",$skipped," == *,install_initial_routes,* ]]; then
EOF
cat > "$A/m108.new" <<'EOF'
            if true; then
EOF
check_fires "M108: the path line says no routes when the proxy installed them" m108 \
            "🔴 the path line says the proxy was set to install the routes" \
            "🔴 and neither says no routes were installed"

cat > "$A/m109.old" <<'EOF'
            if [[ -n "$skipped" && ",$skipped," != *,install_initial_routes,* ]]; then
EOF
cat > "$A/m109.new" <<'EOF'
            if false; then
EOF
check_fires "M109: the caveat says no routes when the proxy installed them" m109 \
            "🔴 so does the caveat under ready" \
            "🔴 and neither says no routes were installed"


# --- M110..M114: the record is part of the knob's state (section 24 (e)) ---------------------------
# [Co-developed with claude code -- Adam]
cat > "$A/m110.old" <<'EOF'
    if [[ "$app_pipe" == foreign:* ]] && (( foreign_n >= SWITCHES )); then
EOF
cat > "$A/m110.new" <<'EOF'
    if false; then
EOF
check_fires "M110: an all-foreign header names a rate no switch runs" m110 \
            "🔴 an all-foreign fabric's header says no switch has a compiled rate"

cat > "$A/m111.old" <<'EOF'
            "$(round_start_host_count)"
EOF
cat > "$A/m111.new" <<'EOF'
            "$(host_count)"
EOF
check_fires "M111: a claim after --app records the package's count as the round's start" m111 \
            "🔴 and claim, --app, re-claim by t, down, release needs no hand-written number" \
            "🔴 and claim, --app, re-claim by u, down, release needs no hand-written number"

# [Co-developed with claude code -- Adam] knob_snapshot also takes the round baseline's up_wrote
# lines now (up_wrote_snapshot), so the anchor carries that line too.
cat > "$A/m112.old" <<'EOF'
    up_wrote_snapshot
    app_knob_count_snapshot
EOF
cat > "$A/m112.new" <<'EOF'
    up_wrote_snapshot
EOF
check_fires "M112: the record is not copied before a bring-up writes it" m112 \
            "🔴 a failed first --app leaves no record" \
            "🔴 down then puts the knob back to before the FIRST --app"

cat > "$A/m113.old" <<'EOF'
    app_knob_count_put_back      # the --app record's half; a no-op when knob_snapshot took none
EOF
cat > "$A/m113.new" <<'EOF'
EOF
check_fires "M113: a rolled-back bring-up keeps the record it wrote" m113 \
            "🔴 a failed first --app leaves no record" \
            "🔴 down then puts the knob back to before the FIRST --app"

cat > "$A/m114.old" <<'EOF'
    [[ -f "$rec" && -f "$rec.wrote" ]] && cmp -s "$rec.wrote" "$(knob_path)" 2>/dev/null
EOF
cat > "$A/m114.new" <<'EOF'
    [[ -f "$rec" ]] && [[ "$(host_count)" == "$(sed -n 's/^wrote=//p' "$rec" | head -1)" ]]
EOF
check_fires "M114 (widening): the knob is compared by number, not bytes" m114 \
            "🔴 a knob deleted after it (whose default is the package's 4) stays deleted" \
            "🔴 a knob annotated by hand with the same number is left as it is"

# --- M115..M121: the record against status, a second --app, clean (section 24 (f)) --------------
# [Co-developed with claude code -- Adam]
cat > "$A/m115.old" <<'EOF'
        if app_knob_count_holds && [[ "$(round_start_host_count)" == "$base" ]]; then
EOF
cat > "$A/m115.new" <<'EOF'
        if false; then
EOF
check_fires "M115: a claim over a live --app fabric makes --check NOT RESTORED" m115 \
            "🔴 claim, --app, claim: 'ndt status --check' exits 0" \
            "🔴 and does not call the knob NOT RESTORED"

cat > "$A/m116.old" <<'EOF'
    if [[ -f "$rec" && -n "$KNOB_SAVED" && "$KNOB_SAVED" != "(absent)" ]] &&
       cmp -s "$KNOB_SAVED" "$rec.wrote" 2>/dev/null; then
EOF
cat > "$A/m116.new" <<'EOF'
    if [[ -f "$rec" ]]; then
EOF
check_fires "M116 (widening): a second --app inherits a record the knob has left" m116 \
            "🔴 down puts back the value from just before the second --app" \
            "🔴 a claim after it starts the round from the hand-set value"

cat > "$A/m117.old" <<'EOF'
    (( run_owned )) && { app_knob_settle "this check" || rc=1; }
EOF
cat > "$A/m117.new" <<'EOF'
    (( run_owned )) && { app_knob_settle "this check" || rc=1; }
    (( run_owned )) && { app_knob_count_restore || rc=1; }
EOF
check_fires "M117 (widening): a standalone clean puts the knob back" m117 \
            "🔴 a standalone 'ndt clean' leaves the knob and the record byte for byte" \
            "🔴 so the knob still holds the package's count"

cat > "$A/m118.old" <<'EOF'
        if [[ "$before" == absent ]]; then host_count_from_file /nonexistent; return; fi
EOF
cat > "$A/m118.new" <<'EOF'
EOF
check_fires "M118: a claim reads before=absent as no record" m118 \
            "🔴 a claim over it starts the round from the default"

cat > "$A/m119.old" <<'EOF'
    if [[ "$before" == absent ]]; then
        rm -f "$f" || { err "could not remove $(short_repo_path "$f") (an app package created it)"; return 1; }
EOF
cat > "$A/m119.new" <<'EOF'
    if false; then
        rm -f "$f" || { err "could not remove $(short_repo_path "$f") (an app package created it)"; return 1; }
EOF
check_fires "M119: down leaves a knob file --app created" m119 \
            "🔴 and down removes the file --app created"

cat > "$A/m120.old" <<'EOF'
    if [[ "$before" == absent ]]; then
        rm -f "$f" || { err "could not remove $(short_repo_path "$f") (an app package created it)"; return 1; }
EOF
cat > "$A/m120.new" <<'EOF'
    if [[ "$before" == absent || ! -f "$before" ]]; then
        rm -f "$f" || { err "could not remove $(short_repo_path "$f") (an app package created it)"; return 1; }
EOF
check_fires "M120 (widening): a missing .before is read as no knob file" m120 \
            "🔴 with .before gone, down leaves the knob at the package's count" \
            "  and says the copy is gone"

cat > "$A/m121.old" <<'EOF'
    if app_knob_count_holds; then
        before="$(sed -n 's/^before=//p' "$rec" | head -1)"
EOF
cat > "$A/m121.new" <<'EOF'
    if [[ -f "$rec" ]]; then
        before="$(sed -n 's/^before=//p' "$rec" | head -1)"
EOF
# The holds check inside round_start_host_count is redundant now for all three of its callers:
# the claim forgets a record the knob has left before it asks (M122), and release and knob_row
# test holds themselves before they call it. So no command can reach this mutation, and the
# check calls the function directly. The check stays: the function is the one place that
# answers what a round starts from, and it should not rely on its callers for that.
check_fires "M121 (widening): a round would start from a record the knob has left" m121 \
            "🔴 with a record the knob has left, a round would start from the knob"

# --- M122..M129: a record that stopped holding, release, and down's failed put-back (24 (g)) ------
# [Co-developed with claude code -- Adam]
cat > "$A/m122.old" <<'EOF'
    app_knob_count_holds || app_knob_count_forget
EOF
cat > "$A/m122.new" <<'EOF'
EOF
check_fires "M122: a claim keeps a record the knob has left" m122 \
            "🔴 and forgets the record the knob had left" \
            "🔴 and 'ndt down' leaves the hand-set 3"

cat > "$A/m123.old" <<'EOF'
    if [[ -f "$(app_knob_count_path)" ]]; then
EOF
cat > "$A/m123.new" <<'EOF'
    if false; then
EOF
check_fires "M123: a release keeps the --app record" m123 \
            "🔴 and forgets the --app record" \
            "🔴 a plain release forgets the record: the next round starts at 4" \
            "🔴 after release --force the next round starts at the released 4"

cat > "$A/m124.old" <<'EOF'
    if [[ -f "$(app_knob_count_path)" ]]; then
EOF
cat > "$A/m124.new" <<'EOF'
    if [[ -f "$(app_knob_count_path)" && "${1:-}" != "--force" ]]; then
EOF
check_fires "M124: release --force keeps the --app record" m124 \
            "🔴 after release --force the next round starts at the released 4" \
            "🔴 and its down leaves that 4"

cat > "$A/m125.old" <<'EOF'
                if app_knob_count_holds && [[ "$(round_start_host_count)" == "$knob_base" ]]; then
EOF
cat > "$A/m125.new" <<'EOF'
                if false; then
EOF
check_fires "M125: release over a live --app knob advises a hand-written number" m125 \
            "🔴 and points at 'ndt down', which puts the 8 back" \
            "🔴 not at writing 8 by hand"

cat > "$A/m126.old" <<'EOF'
                if app_knob_count_holds && [[ "$(round_start_host_count)" == "$knob_base" ]]; then
EOF
cat > "$A/m126.new" <<'EOF'
                if app_knob_count_holds; then
EOF
check_fires "M126 (widening): release points at down whenever the record holds" m126 \
            "🔴 release gives the echo advice" \
            "🔴 and gives the echo advice, not the down hint" \
            "🔴 not 'ndt down'"

cat > "$A/m127.old" <<'EOF'
        if app_knob_count_holds && [[ "$(round_start_host_count)" == "$base" ]]; then
EOF
cat > "$A/m127.new" <<'EOF'
        if app_knob_count_holds; then
EOF
check_fires "M127 (widening): knob_row's --app answer whenever the record holds" m127 \
            "🔴 with the record's before missing: --check exits 1" \
            "🔴 and the knob is NOT RESTORED" \
            "🔴 and shows the yellow line naming the --app bring-up that wrote it" \
            "🔴 not 'ndt down' puts it back"

cat > "$A/m128.old" <<'EOF'
    app_knob_count_restore || { down_rc=1; not_verified "putting host_count_override back"; }
EOF
cat > "$A/m128.new" <<'EOF'
    app_knob_count_restore || :
EOF
check_fires "M128: down no longer reports rc 1 for a failed put-back" m128 \
            "🔴 'ndt down' exits 1" \
            "🔴 and the claim note names the step"

cat > "$A/m129.old" <<'EOF'
                err "release anyway (it stays at $knob_now):  ndt release --force"
                return 1
EOF
cat > "$A/m129.new" <<'EOF'
                err "release anyway (it stays at $knob_now):  ndt release --force"
                app_knob_count_forget
                return 1
EOF
check_fires "M129: a refused release forgets the --app record" m129 \
            "🔴 the refused release keeps the record: down puts the 8 back" \
            "🔴 and the release after that exits 0"

# [Co-developed with claude code -- Adam] The two call sites of the refused-bring-up unwind that only an
# app package reaches (the rest are in mutate_ndt_up_down_robust.sh, M107-M125).
cat > "$A/m130.old" <<'EOF'
            refusal_unwind "the app package knob could not be written"
EOF
cat > "$A/m130.new" <<'EOF'
            knob_restore "the app package knob could not be written"
EOF
check_fires "M130: an app knob that cannot be written only restores the host knob" m130 \
            "🔴 the earlier up.target is back, byte for byte"

cat > "$A/m131.old" <<'EOF'
            refusal_mark "$(app_knob_path)"
EOF
cat > "$A/m131.new" <<'EOF'
EOF
check_fires "M131: an app knob that fails its read-back is not marked" m131 \
            "🔴 the earlier app knob is back, byte for byte"

# [Co-developed with claude code -- Adam] The fabric wait's watch on the bridge's topo session
# (section 13b): each part of the rule taken out once, the message's guard and the budget included.
cat > "$A/m132.old" <<'EOF'
                (( misses >= 2 )) && { bridge_gone=1; break; }
EOF
cat > "$A/m132.new" <<'EOF'
                :
EOF
check_fires "M132: a bridge that has exited is waited for the full 180 s again" m132 \
            "🔴 and stops waiting within a few seconds, not 180" \
            "🔴 within a few seconds of the session going" \
            "🔴 saying the bridge exited"

cat > "$A/m133.old" <<'EOF'
                (( misses >= 2 )) && { bridge_gone=1; break; }
EOF
cat > "$A/m133.new" <<'EOF'
                (( misses >= 1 )) && { bridge_gone=1; break; }
EOF
check_fires "M133 (widening): one missed look ends the wait" m133 \
            "🔴 a session that is not listed yet at the first look is not read as exited" \
            "🔴 two odd answers with a good one between them do not end the wait"

cat > "$A/m134.old" <<'EOF'
            if (( i % 3 == 0 )); then
EOF
cat > "$A/m134.new" <<'EOF'
            if true; then
EOF
check_fires "M134: the session is asked every second (a sudo line a second)" m134 \
            "🔴 the session is asked once every 3 s, not every second"

cat > "$A/m135.old" <<'EOF'
            (( bridge_gone )) && err "the bridge exited: its topo session was gone at two checks in a row ($(( SECONDS - t0 ))s), before the fabric came up"
EOF
cat > "$A/m135.new" <<'EOF'
            :
EOF
check_fires "M135: the early stop does not say the bridge exited" m135 \
            "🔴 saying the bridge exited"

cat > "$A/m136.old" <<'EOF'
                topo_session; case $? in 0) misses=0 ;; 1) misses=$(( misses + 1 )) ;; esac
EOF
cat > "$A/m136.new" <<'EOF'
                topo_session; case $? in 0) : ;; 1) misses=$(( misses + 1 )) ;; esac
EOF
check_fires "M136 (widening): misses add up across good answers" m136 \
            "🔴 two odd answers with a good one between them do not end the wait"

cat > "$A/m137.old" <<'EOF'
            (( bridge_gone )) && err "the bridge exited: its topo session was gone at two checks in a row ($(( SECONDS - t0 ))s), before the fabric came up"
EOF
cat > "$A/m137.new" <<'EOF'
            err "the bridge exited: its topo session was gone at two checks in a row ($(( SECONDS - t0 ))s), before the fabric came up"
EOF
check_fires "M137: every timeout says the bridge exited, running or not" m137 \
            "🔴 and does NOT say the bridge exited while it was running"

cat > "$A/m138.old" <<'EOF'
        for i in $(seq 1 180); do
            n="$(bmv2_count)"
EOF
cat > "$A/m138.new" <<'EOF'
        for i in $(seq 1 60); do
            n="$(bmv2_count)"
EOF
check_fires "M138: a running bridge gets 60 s instead of 180" m138 \
            "🔴 after the whole 180 s budget, not before"

cat > "$A/m139.old" <<'EOF'
                topo_session; case $? in 0) misses=0 ;; 1) misses=$(( misses + 1 )) ;; esac
EOF
cat > "$A/m139.new" <<'EOF'
                topo_session; case $? in 0) misses=0 ;; *) misses=$(( misses + 1 )) ;; esac
EOF
check_fires "M139 (widening): a status call that failed counts as a miss" m139 \
            "🔴 a status call that fails at every look keeps the whole wait" \
            "🔴 and is never reported as the bridge exiting"

cat > "$A/m140.old" <<'EOF'
    out="$(TERM="${TERM:-dumb}" sudo -n "$LAB" status 2>/dev/null)" || return 2
EOF
cat > "$A/m140.new" <<'EOF'
    out="$(TERM="${TERM:-dumb}" sudo -n "$LAB" status 2>/dev/null)"
EOF
check_fires "M140: a failed status call reads as 'no session' again" m140 \
            "🔴 lab_session answers 2 when the status call fails"

cat > "$A/c6.old" <<'EOF'
                topo_session; case $? in 0) misses=0 ;; 1) misses=$(( misses + 1 )) ;; esac
EOF
cat > "$A/c6.new" <<'EOF'
                topo_session; tsrc=$?; (( tsrc == 0 )) && misses=0; (( tsrc == 1 )) && misses=$(( misses + 1 ))
EOF
check_control "C6: the session look written as two (( )) tests" c6

# [Co-developed with claude code -- Adam] The seconds ndt prints are elapsed seconds (the suite's fake sleep moves
# SECONDS with its clock): the bridge-exited line and the success line each put back to the poll index.
cat > "$A/m141.old" <<'EOF'
            (( bridge_gone )) && err "the bridge exited: its topo session was gone at two checks in a row ($(( SECONDS - t0 ))s), before the fabric came up"
EOF
cat > "$A/m141.new" <<'EOF'
            (( bridge_gone )) && err "the bridge exited: its topo session was gone at two checks in a row (${i}s), before the fabric came up"
EOF
check_fires "M141: the bridge-exited line prints the poll index as seconds" m141 \
            "🔴 with the elapsed seconds (5), not the poll index (6)" \
            "🔴 with the elapsed seconds (23), not the poll index (24)"

cat > "$A/m142.old" <<'EOF'
        ok "$n switches up after $(( SECONDS - t0 ))s, manifest written"
EOF
cat > "$A/m142.new" <<'EOF'
        ok "$n switches up after ${i}s, manifest written"
EOF
check_fires "M142: the success line prints the poll index as seconds" m142 \
            "🔴 saying the elapsed 40 s, not the 41st poll"

# [Co-developed with claude code -- Adam]
# M143: a bring-up that pre-flight refuses has already written the host count. The three refusal
# cases start from a count ndt would never write (7), so the write is a changed byte.
cat > "$A/m143.old" <<'EOF'
        say "app package pre-flight"
EOF
cat > "$A/m143.new" <<'EOF'
        printf '4\n' > "$REPO/p4_proxy/mininet/host_count_override"
        say "app package pre-flight"
EOF
check_fires "M143: the host count is written before pre-flight refuses" m143 \
            "🔴 stale_build: the app knob and the host count are byte for byte as they were" \
            "🔴 cpu_port_on_a_cable: the app knob and the host count are byte for byte as they were" \
            "🔴 port_above_510: the app knob and the host count are byte for byte as they were"

# [Co-developed with claude code -- Adam]
# M144: app_preflight does not hand --telemetry to the package pre-flight. The word is still
# validated and written by the bring-up, but a program that cannot do it is only found at the
# proxy, after the fabric is built: the refusal cell sees a bring-up that proceeds, not rc 5.
cat > "$A/m144.old" <<'EOF'
    out="$("$py" "$tool" "$dir" ${extra[@]+"${extra[@]}"} ${NDT_TELEMETRY:+--telemetry "$NDT_TELEMETRY"} 2>&1)"; rc=$?
EOF
cat > "$A/m144.new" <<'EOF'
    out="$("$py" "$tool" "$dir" ${extra[@]+"${extra[@]}"} 2>&1)"; rc=$?
EOF
check_fires "M144: app_preflight does not pass --telemetry" m144 \
            "🔴 --telemetry cooperative on a program that cannot do it is refused (5)" \
            "🔴 and that row names the flag the user gave" \
            "🔴 host count, app knob, telemetry knob, up.target, claim file and claim note are as they were"

# [Co-developed with claude code -- Adam]
# M145: the --app row goes by the knob's bytes again, so a copy of the package's count written by
# hand, with no 'ndt down' between, is excused as the package's write.
cat > "$A/m145.old" <<'EOF'
            if app_knob_count_stamp_holds; then
EOF
cat > "$A/m145.new" <<'EOF'
            if true; then
EOF
check_fires "M145: the --app row excuses a hand-written copy of the package's bytes" m145 \
            "🔴 8 and then 4 by hand: 'ndt status --check' exits 1" \
            "🔴 does not excuse the hand-written 4: --check exits 1"

# M146: the --app record's stamp never matches, so the package's own untouched write loses the
# --app warning.
cat > "$A/m146.old" <<'EOF'
            if app_knob_count_stamp_holds; then
EOF
cat > "$A/m146.new" <<'EOF'
            if false; then
EOF
check_fires "M146: the package's own write loses the --app warning" m146 \
            "🔴 the package's own write is the --app warning"

# M147: 'ndt down' asks for the stamp too, and leaves a byte-identical copy of the package's count.
cat > "$A/m147.old" <<'EOF'
    if ! app_knob_count_holds; then
EOF
cat > "$A/m147.new" <<'EOF'
    if ! { app_knob_count_holds && app_knob_count_stamp_holds; }; then
EOF
check_fires "M147: 'ndt down' leaves a byte-identical copy of the package's count" m147 \
            "🔴 'ndt down' still puts the 8 back over the byte-identical copy"

# [Co-developed with claude code -- Adam]
# M148: the external-mode hint names the script alone again, so a user who copies the line runs
# its shebang's python3, which has neither grpc nor p4.tmp.
cat > "$A/m148.old" <<'EOF'
        warn "  p4_proxy/venv/bin/python tools/p4_exercise/run_external_controller.py <pkg> <controller.py>"
EOF
cat > "$A/m148.new" <<'EOF'
        warn "  tools/p4_exercise/run_external_controller.py <pkg> <controller.py>"
EOF
check_fires "M148: the external-mode hint names no interpreter" m148 \
            "🔴 and names the interpreter that can run it"

echo
NOW_SUM="$(sha256sum "$NDT" | cut -d' ' -f1)"
if [[ "$NOW_SUM" != "$BASE_SUM" ]]; then
    echo "🔴 baseline CHANGED during the gate -- tools/test_workflow/ndt was written"
    echo "   before: $BASE_SUM"
    echo "   after:  $NOW_SUM"
    exit 3
fi
echo "baseline byte-identical: yes  tools/test_workflow/ndt  sha256 $BASE_SUM"
echo "mutation gate: $((CAUGHT+SURVIVED)) mutations, $SURVIVED survived; $CONTROLS control(s), $CONTROLS_RED went red"
# [Co-developed with claude code -- Adam] Information, not a verdict: how often a run reached for
# `sudo` and was turned away. The verdict is the probe count -- every suite run saw the shim.
PROBES_OK="$(/usr/bin/grep -c '^ok$' "$SHIM_PROBES")"
PROBES_BAD="$(/usr/bin/grep -c '^BYPASS' "$SHIM_PROBES")"
echo "sudo shim: $PROBES_OK suite run(s) resolved sudo to the shim, $PROBES_BAD did not; $(wc -l < "$SHIM_LOG") call(s) refused"
/usr/bin/grep . "$SHIM_LOG" | sed 's/^/  refused: /'
(( PROBES_BAD == 0 )) || { echo "🔴 a suite run was refused because sudo did not resolve to the shim"; exit 4; }
(( SURVIVED == 0 && CONTROLS_RED == 0 ))
