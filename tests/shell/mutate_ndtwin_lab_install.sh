#!/usr/bin/env bash
#
# Mutation gate for tests/shell/test_ndtwin_lab_install.sh: the one-command installer.
#
# [Co-developed with claude code -- Adam]
#
# Each mutant takes one guarantee out of a COPY of tools/test_workflow/ndtwin-lab-install, and the
# suite is pointed at the copy (INSTALLER_UNDER_TEST). The real file is never written; its
# byte-identity is asserted at the end anyway. The suite itself runs every installer into a stage
# directory with a stand-in visudo, so no mutant can reach /etc or /usr. One guarantee has no
# mutant on purpose: the root check of a real run (taking it out would let the suite's non-root
# case try a real install; that case is skipped as root, and the cell is there without a row).
#
# 🔴 A mutation that will not apply, a non-unique anchor, or the WRONG check going red counts as
# SURVIVOR -- never as skipped.
#
# Exit: 0 every mutant caught and the control green; 1 something survived; 2 refused (harness
# fault); 3 the subject changed underneath the gate.
set -uo pipefail
# [Co-developed with claude code -- Adam] Never as root: a mutant could then reach a real install.
if [[ "$(id -u)" -eq 0 ]]; then echo "refused: this gate does not run as root"; exit 2; fi

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
INST="$REPO/tools/test_workflow/ndtwin-lab-install"
TEST="$REPO/tests/shell/test_ndtwin_lab_install.sh"
[[ -r "$INST" && -r "$TEST" ]] || { echo "refused: the installer or the suite is missing"; exit 2; }

BK="$(mktemp -d "${TMPDIR:-/tmp}/ndt-install-mutate-XXXXXX")"
trap 'rm -rf "$BK"' EXIT
BASE_INST="$(sha256sum "$INST" | cut -d' ' -f1)"

CAUGHT=0; SURVIVORS=0

shadow_of() {
    local d="$BK/$1"
    mkdir -p "$d"
    cp -p "$INST" "$d/ndtwin-lab-install"
    echo "$d"
}

run_suite() {
    INSTALLER_UNDER_TEST="$1/ndtwin-lab-install" timeout 300 bash "$TEST" 2>&1
}

# Named parameters, so tests/shell/check_gate_anchors.py can read which argument is the file and
# which is the anchor.
mutant() {   # $1 = label, $2 = file to mutate, $3 = the anchor, $4 = its replacement
    local label="$1" file="$2" old="$3" new="$4"
    local d
    d="$(shadow_of "$label")"
    python3 - "$d/${file##*/}" "$old" "$new" <<'PY'
import sys
p, a, b = sys.argv[1], sys.argv[2], sys.argv[3]
s = open(p).read()
if s.count(a) != 1:
    sys.stderr.write("anchor not unique (%d hits): %s\n" % (s.count(a), a[:70]))
    sys.exit(3)
open(p, "w").write(s.replace(a, b, 1))
PY
    [[ $? -eq 0 ]] || { echo "ANCHOR-FAILED"; return 0; }
    echo "$d"
}

report() {   # $1 = label, $2 = shadow dir, $3 = the check that MUST go red
    local out rc
    if [[ "$2" == ANCHOR-FAILED ]]; then
        printf '  SURVIVED %-62s (anchor did not apply -- not a skip)\n' "$1"
        SURVIVORS=$((SURVIVORS+1)); return
    fi
    out="$(run_suite "$2")"; rc=$?
    if [[ "$rc" -eq 0 ]]; then
        printf '  SURVIVED %-62s (suite stayed green)\n' "$1"
        SURVIVORS=$((SURVIVORS+1)); return
    fi
    if grep -qF "FAILED   $3" <<<"$out"; then
        printf '  caught   %-62s (%s went red)\n' "$1" "$3"; CAUGHT=$((CAUGHT+1))
    else
        printf '  SURVIVED %-62s (red, but NOT on the named check)\n' "$1"
        grep 'FAILED' <<<"$out" | head -3 | sed 's/^/             /'
        SURVIVORS=$((SURVIVORS+1))
    fi
}

echo "baseline (the shadow copy, unmutated -- must be green before any mutation):"
base="$(shadow_of base)"
BASE_OUT="$(run_suite "$base")"; BASE_RC=$?
tail -1 <<<"$BASE_OUT" | sed 's/^/  /'
[[ "$BASE_RC" -eq 0 ]] || { echo "  refused: the shadow baseline is RED"; grep FAILED <<<"$BASE_OUT" | head -5; exit 2; }
echo

echo "mutants -- each guarantee taken out once:"

# The lock-out guard: a candidate visudo refuses is installed anyway.
m=$(mutant i1 "$INST" \
    '    if [[ -n "$check" ]] && ! out="$("$check" "$tmp" 2>&1)"; then' \
    '    if false && ! out="$("$check" "$tmp" 2>&1)"; then')
report "I1: the candidate is not checked with visudo -cf" "$m" \
       "🔴 a candidate visudo refuses leaves the installed file byte-identical"

# Written in place: a reader in between sees half a file, and a failure leaves one.
m=$(mutant i2 "$INST" \
    '    mv -fT "$tmp" "$target"' \
    '    cat "$tmp" > "$target"; chmod "$mode" "$target"; rm -f "$tmp"')
report "I2: the target is written in place instead of renamed over" "$m" \
       "🔴 the grants file is replaced by a rename, never written in place"

# The whole-configuration check fails and the new file stays.
m=$(mutant i3 "$INST" \
    '        if cp -p "$BACKUP" "$target.restore.$$" 2>/dev/null && mv -fT "$target.restore.$$" "$target"; then' \
    '        if false; then')
report "I3: the previous grants file is not put back" "$m" \
       "🔴 the previous grants file is back after visudo -c fails"

# Not idempotent: every run rewrites every file.
m=$(mutant i4 "$INST" \
    '        PUT=unchanged; return 0' \
    '        :')
report "I4: an unchanged file is rewritten anyway" "$m" \
       "🔴 second run: every file keeps its mtime and inode"

# P4 power control whether or not the bmv2 binary is there.
m=$(mutant i5 "$INST" \
    '    if [[ "$bin" == /* && -f "$bin" && -x "$bin" ]]; then' \
    '    if true; then')
report "I5: P4 power is included without a bmv2 binary" "$m" \
       "🔴 a missing bmv2 binary leaves P4 power out"

# --no-p4-power ignored.
m=$(mutant i6 "$INST" \
    '    if [[ "$P4_POWER" == no ]]; then P4_WHY="not included (--no-p4-power)"; return; fi' \
    '    :')
report "I6: --no-p4-power is ignored" "$m" \
       "--no-p4-power: no power line"

# root as the grantee.
m=$(mutant i7 "$INST" \
    '    [[ "$(cut -d: -f3 <<<"$ent")" != 0 ]] ||' \
    '    true ||')
report "I7: --user root is accepted" "$m" \
       "--user root is refused"

# The installed file beats the option.
m=$(mutant i8 "$INST" \
    '        if [[ -n "${OPT_PATH[$k]:-}" ]]; then VAL[$k]="${OPT_PATH[$k]}"; FROM[$k]="option"
        elif [[ -n "${OLD[$k]:-}" ]]; then VAL[$k]="${OLD[$k]}"; FROM[$k]="kept from the installed file"' \
    '        if [[ -n "${OLD[$k]:-}" ]]; then VAL[$k]="${OLD[$k]}"; FROM[$k]="kept from the installed file"
        elif [[ -n "${OPT_PATH[$k]:-}" ]]; then VAL[$k]="${OPT_PATH[$k]}"; FROM[$k]="option"')
report "I8: the installed file beats an option" "$m" \
       "🔴 an option beats the installed file"

# A config file the helper would not use passes its values on.
m=$(mutant i9 "$INST" \
    '    if ! conf_trusted "$f"; then' \
    '    if false; then')
report "I9: an untrusted installed config is carried over" "$m" \
       "🔴 a config file the helper would not use gives nothing"

# The candidate config is not checked by the helper's parser.
m=$(mutant i10 "$INST" \
    'if ! ( clear_keys; lab_config_parse "$WORK/conf" >/dev/null 2>&1 ); then' \
    'if false; then')
report "I10: a config the helper would refuse is written" "$m" \
       "🔴 a path the helper would refuse is refused before anything is written"

# Uninstall removes a grants file somebody else wrote.
m=$(mutant i11 "$INST" \
    '    if [[ -e "$s" ]] && [[ "$(head -n 1 "$s")" != "$INST_SUDOERS_HEADER" ]]; then' \
    '    if false; then')
report "I11: uninstall removes a grants file it did not write" "$m" \
       "🔴 uninstall refuses a grants file it did not write"

# A grant beyond the ones asked for, harmless in itself: the exact-match cell must still see it.
m=$(mutant i12 "$INST" \
    '    say "$u ALL=(root) NOPASSWD: $INST_HELPER"' \
    '    say "$u ALL=(root) NOPASSWD: $INST_HELPER"
    say "$u ALL=(root) NOPASSWD: /bin/true"')
report "I12: the default grants gain a rule nobody asked for" "$m" \
       "the grants are the helper, ovs-vsctl and the P4 power helper"

# The caller's umask decides the directories' modes.
m=$(mutant i13 "$INST" \
    'umask 022
' \
    '')
report "I13: the installer keeps the caller's umask" "$m" \
       "🔴 the directories it creates are not group-writable, whatever the caller's umask"

# The config file names something other than this checkout.
m=$(mutant i14 "$INST" \
    '    VAL[KERNEL_DIR]="$INST_CHECKOUT"; FROM[KERNEL_DIR]="this checkout"' \
    '    VAL[KERNEL_DIR]="${OLD[KERNEL_DIR]:-$INST_CHECKOUT}"; FROM[KERNEL_DIR]="this checkout"')
report "I14: KERNEL_DIR is kept from the installed file" "$m" \
       "🔴 KERNEL_DIR is always this checkout, whatever the installed file named"

# --- the include check, earlier files, a non-root run, dropped grants, a missing bmv2 -------------
# [Co-developed with claude code -- Adam]
m=$(mutant i15 "$INST" \
    'fi
includes_dir
' \
    'fi
')
report "I15: nothing checks that /etc/sudoers reads /etc/sudoers.d" "$m" \
       "🔴 an /etc/sudoers without @includedir /etc/sudoers.d is warned about"

m=$(mutant i16 "$INST" \
    "        if [[ \"\${f##*.keep.}\" =~ ^[0-9]+\$ ]] && [[ -e \"\$f\" || -L \"\$f\" ]]; then printf '  %-34s kept (never removed)\\n' \"\${f#\"\$INST_ROOT\"}\"" \
    '        rm -rf "$f"; if false; then :')
report "I16: an uninstall deletes the keep files" "$m" \
       "🔴 the helper, the power helper and the grants are gone; the config and every keep file stay"

m=$(mutant i17 "$INST" \
    '    elif [[ -f "$c" && ! -L "$c" && "$(head -n 1 "$c")" == "$INST_CONF_HEADER" ]]; then' \
    '    elif true; then')
report "I17: --purge removes a config file the installer did not write" "$m" \
       "🔴 a hand-written config file survives --purge"

m=$(mutant i18 "$INST" \
    '    for a in "${ORIG_ARGS[@]}"; do cmd+=" $(printf '"'"'%q'"'"' "$a")"; done' \
    '    :')
report "I18: a non-root run is told the bare install command" "$m" \
       "🔴 a non-root --uninstall is told the uninstall command, not an install"

m=$(mutant i19 "$INST" \
    '    dropped_grants "$WORK/sudoers.before" "$WORK/sudoers"
' \
    '    :
')
report "I19: a rerun drops grants without saying so" "$m" \
       "🔴 a plain rerun names the dropped OVS power grant and the option that keeps it"

m=$(mutant i20 "$INST" \
    ', which is not an executable; run this again once it is, to add it)' \
    ', which is not an executable)')
report "I20: a missing bmv2 binary gives no hint to run it again" "$m" \
       "🔴 and says to run it again once bmv2 is there"

# --- earlier files kept, foreign grants counted, refusals before anything is written --------------
m=$(mutant i21 "$INST" \
    '    [[ "$INST_ROOT" == /* && -d "$INST_ROOT" ]] && ! [[ "$INST_ROOT" -ef / ]] ||' \
    '    [[ "$INST_ROOT" == /* && -d "$INST_ROOT" && "$INST_ROOT" != / ]] ||')
report "I21: the staging guard reads the spelling, not what it resolves to" "$m" \
       "🔴 a staging root that resolves to / ('//') is refused"

m=$(mutant i22 "$INST" \
    '        if [[ -L "$t" ]]; then die "refusing: $real is a symbolic link; replace it with a regular file or remove it first. Nothing was written"; fi' \
    '        :')
report "I22: a symbolic link at a written path is followed" "$m" \
       "🔴 a symbolic link at the grants path is refused"

m=$(mutant i23 "$INST" \
    '        if [[ -e "$t" && ! -f "$t" ]]; then die "refusing: $real exists and is not a regular file; move it away first. Nothing was written"; fi' \
    '        :')
report "I23: a directory at a written path is written into" "$m" \
       "🔴 a directory at the helper path is refused"

m=$(mutant i25 "$INST" \
    'if ! out="$(visudo -c 2>&1)"; then
    die "visudo -c reports that the sudo configuration is already broken' \
    'if false; then
    die "visudo -c reports that the sudo configuration is already broken')
report "I25: an already broken sudo configuration is not checked first" "$m" \
       "🔴 an already broken sudo configuration is refused before anything is written"

m=$(mutant i26 "$INST" \
    '[[ "$SAW_UNINSTALL" == no || "$SAW_PRINT" == no ]] ||' \
    'true ||')
report "I26: --print-sudoers and --uninstall together: the last one wins" "$m" \
       "🔴 --print-sudoers with --uninstall is refused as a usage error"

m=$(mutant i29 "$INST" \
    '    lost_rules "$WORK/sudoers.before" "$WORK/sudoers"' \
    '    :')
report "I29: rule lines of a foreign grants file are dropped without a word" "$m" \
       "🔴 a hand-written grants file: the count of its rule lines the new file lacks is said"

m=$(mutant i30 "$INST" \
    '    grep -v -e '"'"'^[[:space:]]*#'"'"' -e '"'"'^[[:space:]]*$'"'"' "$old" | awk -v u="$INST_USER" '"'"'$1 != u {f=1} END {exit f ? 0 : 1}'"'"'' \
    '    return 1')
report "I30: a file written for another account is taken as this account's" "$m" \
       "🔴 a file written for another account: the count is said, and the keep file named"

# --- which path a grant names -------------------------------------------------------------------
# [Co-developed with claude code -- Adam]
m=$(mutant ar1 "$INST" \
    '    elif root_only_chain "$p"; then' \
    '    elif true; then')
report "A-r1: the found path is accepted without the walk" "$m" \
       "🔴 P8 a directory another user owns: the guide's path"

m=$(mutant ar2 "$INST" \
    '        printf -v "$var" '"'"'%s'"'"' "$p"
        r="$(readlink -f "$p" 2>/dev/null || true)"' \
    '        printf -v "$var" '"'"'%s'"'"' "$(readlink -f "$p")"
        r="$(readlink -f "$p" 2>/dev/null || true)"')
report "A-r2: the grant names the resolved path" "$m" \
       "🔴 P3 a link to a differently named program is named as found, never as that program"

m=$(mutant ar3 "$INST" \
    '    [[ "${s%% *}" == 0 ]] || { ROC_WHY="$1 is not owned by root"; return 1; }' \
    '    :')
report "A-r3: the owner test always passes" "$m" \
       "🔴 P8 a directory another user owns: the guide's path"

m=$(mutant ar4 "$INST" \
    '    ROC_WHY="$1 can be written by group or others"; return 1' \
    '    return 0')
report "A-r4: the mode test always passes" "$m" \
       "🔴 P6 a group-writable root-owned directory on PATH: the guide's path"

m=$(mutant ar5 "$INST" \
    '            c="$(readlink "$t")" || { ROC_WHY="$t cannot be read"; ROC_OBJ="$t"; return 1; }' \
    '            c="$(readlink -f "$t")" || { ROC_WHY="$t cannot be read"; ROC_OBJ="$t"; return 1; }')
report "A-r5: a link jumps to its resolved target instead of walking it" "$m" \
       "🔴 P5 a middle link in a group-writable directory: the guide's path"

m=$(mutant ar6 "$INST" \
    '    if root_only_chain "$g"; then' \
    '    if true; then')
report "A-r6: the guide's path is accepted without the walk" "$m" \
       "🔴 P12 not on the PATH and the guide's directory not root's alone: refused"

m=$(mutant ar7 "$INST" \
    '        for d in "${ROC_WRITABLE[@]}"; do' \
    '        for d in; do')
report "A-r7: no warning for a group-writable directory on the helper's path" "$m" \
       "🔴 P14 a group-writable /usr/local/sbin: a warning that says what it allows and the fix, and the install completes"

m=$(mutant ar10 "$INST" \
    '    [[ "${s%% *}" == 0 ]] || { ROC_WHY="$1 is not owned by root"; return 1; }' \
    '    [[ "${s%% *}" == 0 ]] || [[ "$ROC_LENIENT" != yes ]] || { ROC_WRITABLE+=("$1 ${s##* }"); return 0; }; [[ "${s%% *}" == 0 ]] || { ROC_WHY="$1 is not owned by root"; return 1; }')
report "A-r10: a directory on the helper's path that another account owns only warns" "$m" \
       "🔴 P14d a directory on the helper's path owned by another account: refused, nothing written"

m=$(mutant ar8 "$INST" \
    '    elif ! [[ "$p" =~ $PROG_NAME_RE ]]; then why=unnamable' \
    '    elif false; then why=unnamable')
report "A-r8: the character test is removed" "$m" \
       "P13 a found path sudo would read specially: the guide's path, and the note says why"

m=$(mutant ar9 "$INST" \
    '            absent)    PROG_NOTES+=("note: $prog was not found on the PATH; the grants name $g, and work once it is installed there") ;;' \
    '            absent)    : ;;')
report "A-r9: a missing program gets no note" "$m" \
       "P11 not on the PATH: the guide's path, and the note says so"

# [Co-developed with claude code -- Adam]
m=$(mutant ar11 "$INST" \
    '    if [[ "$ROC_OBJ" == "$g" && "$ROC_WHY" != "$g is a directory" ]]; then' \
    '    if true; then')
report "A-r11: the refusal offers an install at the guide's path even when it cannot help" "$m" \
       "🔴 and it names the fix for the directory that failed, without offering an install that cannot help"

m=$(mutant ar12 "$INST" \
    '    if [[ "$ROC_OBJ" == "$g" && "$ROC_WHY" != "$g is a directory" ]]; then' \
    '    if false; then')
report "A-r12: the refusal never offers an install at the guide's path" "$m" \
       "🔴 not on the PATH and the file at the guide's path not root's: refused, and an install there is offered"

m=$(mutant ar13 "$INST" \
    'goes="This warning alone does not stop the install."' \
    'goes="Installing anyway."')
report "A-r13: the warning says the install goes on, before the checks that can still stop it" "$m" \
       "🔴 the warning does not say it is installing anyway"

m=$(mutant i33 "$INST" \
    '        if [[ "${f##*.keep.}" =~ ^[0-9]+$ ]] && [[ -e "$f" || -L "$f" ]]; then' \
    '        if [[ -e "$f" || -L "$f" ]]; then')
report "I33: an uninstall calls a user's .keep file the installer's" "$m" \
       "🔴 a user's ndtwin-lab.keep.mine is listed as left as it is, not as the installer's"

# --- keeping a replaced file --------------------------------------------------------------------
m=$(mutant br1 "$INST" \
    '        if [[ -e "$target.keep.$n" || -L "$target.keep.$n" ]]; then n=$((n + 1)); continue; fi
        if ln "$tmp" "$target.keep.$n" 2>/dev/null; then break; fi' \
    '        if ln -f "$tmp" "$target.keep.$n" 2>/dev/null; then break; fi')
report "B-r1: a keep name in use is written over" "$m" \
       "🔴 K7 a user's file at keep.1 is left byte for byte"

m=$(mutant br2 "$INST" \
    '        if cmp -s "$target" "$k"; then BACKUP="$k"; BACKUP_REAL="$real.keep.${k##*.keep.}"; return 0; fi' \
    '        :')
report "B-r2: an identical copy is kept again" "$m" \
       "🔴 K10 going back and forth between two option sets keeps exactly two copies"

m=$(mutant br3 "$INST" \
    '        keep_copy "$target" "$real" || die "could not keep a copy of $real, so it was not replaced"' \
    '        :')
report "B-r3: the replaced file is not kept" "$m" \
       "🔴 K3 the previous one is kept as ndtwin-lab.keep.1"

m=$(mutant br4 "$INST" \
    '    if [[ -f "$(dest "$f")" && ! -r "$(dest "$f")" ]]; then die "cannot read $f; nothing was written. Make it readable by the account that runs this, or move it away, then run this again"; fi' \
    '    :')
report "B-r4: an unreadable file is not refused first" "$m" \
       "🔴 K13 an unreadable grants file is refused, nothing written"

m=$(mutant br5 "$INST" \
    '        if cp -p "$BACKUP" "$target.restore.$$" 2>/dev/null && mv -fT "$target.restore.$$" "$target"; then' \
    '        cp -p "$BACKUP" "$target.restore.$$"; mv -fT "$target.restore.$$" "$target"; if true; then')
report "B-r5: a failed copy back leaves the new grants file in place" "$m" \
       "🔴 K15 a failed copy back removes the grants file and names the keep file"

m=$(mutant br6 "$INST" \
    'trap '"'"'rm -rf "$WORK"; rm -f "${TEMPS[@]}"'"'"' EXIT' \
    'trap '"'"'rm -rf "$WORK"'"'"' EXIT')
report "B-r6: the EXIT trap leaves the temporary files" "$m" \
       "  K16 and no temporary file is left"

# [Co-developed with claude code -- Adam]
m=$(mutant cr1 "$INST" \
    '    [[ "$2" != *[[:cntrl:]]* ]] || die' \
    '    [[ "$2" != *[[:cntrl:]]* ]] || true')
report "C-r1: a value with a control character is not refused" "$m" \
       "🔴 --user with a newline in its value: refused, naming the option, nothing written, the value not echoed"

m=$(mutant cr2 "$INST" \
    '    [[ "$2" != *[[:cntrl:]]* ]] || die' \
    '    [[ "$2" != *[$'"'"'\n'"'"']* ]] || die')
report "C-r2: only a newline is refused, not the other control characters" "$m" \
       "🔴 a DEL (0x7f) in a value is refused as well"

m=$(mutant cr3 "$INST" \
    'plain_value --user "$2"; ' \
    '')
report "C-r3: --user is not checked for control characters" "$m" \
       "🔴 --user with a newline in its value: refused, naming the option, nothing written, the value not echoed"

m=$(mutant cr4 "$INST" \
    'plain_value --ntg-py "$2"; ' \
    '')
report "C-r4: --ntg-py is not checked for control characters" "$m" \
       "🔴 --ntg-py with a newline in its value: refused, naming the option, nothing written, the value not echoed"

m=$(mutant cr5 "$INST" \
    'plain_value --ntg-dir "$2"; ' \
    '')
report "C-r5: --ntg-dir is not checked for control characters" "$m" \
       "🔴 --ntg-dir with a newline in its value: refused, naming the option, nothing written, the value not echoed"

m=$(mutant cr6 "$INST" \
    'plain_value --energy-dir "$2"; ' \
    '')
report "C-r6: --energy-dir is not checked for control characters" "$m" \
       "🔴 --energy-dir with a newline in its value: refused, naming the option, nothing written, the value not echoed"

m=$(mutant cr7 "$INST" \
    'plain_value --sim-dir "$2"; ' \
    '')
report "C-r7: --sim-dir is not checked for control characters" "$m" \
       "🔴 --sim-dir with a newline in its value: refused, naming the option, nothing written, the value not echoed"

echo
echo "control -- a comment-only change must stay green:"
m=$(mutant c1 "$INST" \
    '# Exit status: 0 done; 1 refused or failed' \
    '# Exit status (x): 0 done; 1 refused or failed')
out="$(run_suite "$m")"; rc=$?
if [[ "$rc" -eq 0 ]]; then echo "  green    C1: comment-only change"
else echo "  🔴 C1: the control went red"; SURVIVORS=$((SURVIVORS+1)); fi

echo
[[ "$(sha256sum "$INST" | cut -d' ' -f1)" == "$BASE_INST" ]] || { echo "🔴 baseline CHANGED -- the installer was written during the gate"; exit 3; }
echo "baseline byte-identical: yes (tools/test_workflow/ndtwin-lab-install)"
echo "mutation gate: $((CAUGHT+SURVIVORS)) mutations, $CAUGHT caught, $SURVIVORS survived"
[[ $SURVIVORS -eq 0 ]]
