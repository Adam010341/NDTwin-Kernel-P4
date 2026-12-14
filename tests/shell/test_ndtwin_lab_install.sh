#!/usr/bin/env bash
#
# Tests for tools/test_workflow/ndtwin-lab-install: one command installs the helper, its sudo
# grants and its config file.
#
# [Co-developed with claude code -- Adam]
#
# 🔴 Nothing here touches the machine. Every run of the installer goes through run_inst, which
#    always sets NDTWIN_LAB_INSTALL_ROOT to a stage directory under this suite's own temp
#    directory (and refuses to run otherwise), so every file lands there; `visudo` is a stand-in
#    whose answers each case chooses; `sudo` is a stand-in that refuses and records, and the
#    suite asserts it was never called. PATH is a directory of links this suite builds, so no
#    real visudo, sudo, ovs-vsctl, ifconfig or tc can be reached. The installer copy under test
#    sits in a fake checkout, so it reads that checkout's bmv2 override, never this one's.
#    The one case that runs it WITHOUT the stage (the root refusal) is skipped when this suite
#    runs as root.
#
# What only a real machine can show (sudo reading the file, the whole-configuration check of a
# real visudo, the grants working for the account) is not shown here; the user guide says the
# installer has not yet been verified on a live machine.
#
# Run:  bash tests/shell/test_ndtwin_lab_install.sh
# Env:  INSTALLER_UNDER_TEST=<path>  (the mutation gate's copy)
set -uo pipefail
# [Co-developed with claude code -- Adam] Never as root: a mistake below could then reach a real install.
if [[ "$(id -u)" -eq 0 ]]; then echo "refused: this suite does not run as root"; echo "Ran 1 checks, 1 failed"; exit 1; fi

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
INSTALLER="${INSTALLER_UNDER_TEST:-$REPO/tools/test_workflow/ndtwin-lab-install}"
HELPER="$REPO/tools/test_workflow/ndtwin-lab"
POWER="$REPO/tools/p4_power_helper.py"
GUIDE="$REPO/doc/2026-11-05_user-guide.md"

PASS=0; FAIL=0
check() {
    local what="$1" expected="$2" actual="$3"
    if [[ "$expected" == "$actual" ]]; then echo "  ok       $what"; PASS=$((PASS+1))
    else echo "  FAILED   $what"; echo "             expected: $expected"; echo "             actual:   $actual"; FAIL=$((FAIL+1)); fi
}
has() { case "$2" in *"$1"*) echo yes ;; *) echo no ;; esac; }
summary() { printf '\nRan %d checks, %d failed\n' "$((PASS+FAIL))" "$FAIL"; }

for f in "$INSTALLER" "$HELPER" "$POWER" "$GUIDE"; do
    [[ -r "$f" ]] || { echo "  FAILED   missing $f"; FAIL=1; summary; exit 1; }
done

T="$(mktemp -d /tmp/ndtwin-lab-install-XXXXXX)"
T="$(cd "$T" && pwd -P)"
cleanup() { [[ -n "${T:-}" && "$T" == /tmp/ndtwin-lab-install-* ]] && rm -rf "$T"; return 0; }
trap cleanup EXIT INT TERM
ME="$(id -un)"

# --- the bin directory: links to what the installer needs, and the stand-ins --------------------
BIN="$T/bin"; mkdir -p "$BIN"
for tool in bash env install cmp mv rm cp mkdir cat sed grep stat id getent dirname basename \
            readlink sha256sum cut head tr mktemp chmod awk sort date touch ls tail wc pwd; do
    p="$(type -P "$tool" || true)"
    [[ -n "$p" ]] || { echo "  FAILED   this machine has no $tool"; FAIL=1; summary; exit 1; }
    ln -s "$p" "$BIN/$tool"
done
VLOG="$T/visudo.log"; SLOG="$T/sudo.log"
cat > "$BIN/visudo" <<'STANDIN'
#!/bin/bash
# visudo stand-in: records its arguments; VISUDO_CF_RC chooses -cf's answer, and VISUDO_C_FAIL_ON=<n>
# makes the n-th `visudo -c` of the run fail (1 = the check before anything is written, 2 = after
# the rename).
printf '%s\n' "$*" >> "$VISUDO_LOG"
case "$1" in
    -cf) if [[ "${VISUDO_CF_RC:-0}" == 0 ]]; then echo "$2: parsed OK"; exit 0; fi
         echo "$2:2:5: syntax error near line 2" >&2; exit 1 ;;
    -c)  if [[ "$(grep -cx -- '-c' "$VISUDO_LOG")" != "${VISUDO_C_FAIL_ON:-0}" ]]; then echo "/etc/sudoers: parsed OK"
             echo "/etc/sudoers.d/ndtwin-lab: parsed OK"; exit 0; fi
         echo "/etc/sudoers.d/someone-else: syntax error near line 1" >&2; exit 1 ;;
esac
exit 3
STANDIN
cat > "$BIN/sudo" <<'STANDIN'
#!/bin/bash
printf '%s\n' "$*" >> "$SUDO_LOG"
echo "sudo: refused by the test stand-in" >&2
exit 1
STANDIN
chmod 755 "$BIN/visudo" "$BIN/sudo"
# For every run that is not under a stage (each one a refusal): only what the refusals need --
# bash, env, readlink, dirname, stat -- and the visudo stand-in, which writes only to this suite's
# own log. No tool that writes a file is there, so an installer that failed to refuse could not
# write a real one.
MINPATH="$T/bin-refusal"; mkdir -p "$MINPATH"
for tool in bash env readlink dirname stat; do ln -s "$(type -P "$tool")" "$MINPATH/$tool"; done
ln -s "$BIN/visudo" "$MINPATH/visudo"

# The machine's real install paths, before and after: a run that reached them fails the suite.
# INSTALL_SUITE_SENTINEL_OUT=<file> also appends both records there.
sentinel() {
    local f
    for f in /usr/local/sbin/ndtwin-lab /usr/local/sbin/ndtwin-p4-power /etc/ndtwin-lab.conf; do
        if [[ -e "$f" || -L "$f" ]]; then stat -c '%n inode=%i mtime=%Y' "$f"; else echo "$f absent"; fi
    done
    if [[ -d /etc/sudoers.d ]]; then
        stat -c '%n inode=%i mtime=%Y' /etc/sudoers.d
        find /etc/sudoers.d -mindepth 1 -maxdepth 1 -printf '%p inode=%i mtime=%T@\n' 2>/dev/null | sort
    else echo "/etc/sudoers.d absent"; fi
}
SENTINEL_BEFORE="$(sentinel)"
# INSTALL_SUITE_STAGED_ONLY=1 makes no run outside a stage (for a run against an older installer).
STAGED_ONLY="${INSTALL_SUITE_STAGED_ONLY:-0}"

# --- a fake checkout, with the things the user guide puts beside it ------------------------------
WS="$T/ws"; CK="$WS/kernel"
mkdir -p "$CK/tools/test_workflow" "$CK/p4_proxy/mininet" "$T/bmv2/bin"
cp -p "$INSTALLER" "$CK/tools/test_workflow/ndtwin-lab-install"; chmod 755 "$CK/tools/test_workflow/ndtwin-lab-install"
cp -p "$HELPER" "$CK/tools/test_workflow/ndtwin-lab"
cp -p "$POWER" "$CK/tools/p4_power_helper.py"
: > "$CK/p4_proxy/mininet/ntg_bmv2_topo.py"
printf '#!/bin/sh\nexit 0\n' > "$T/bmv2/bin/simple_switch_grpc"; chmod 755 "$T/bmv2/bin/simple_switch_grpc"
OVR="$CK/p4_proxy/mininet/bmv2_binary_override"
bmv2_here()   { printf '# the bmv2 this fabric runs\n%s\n' "$T/bmv2/bin/simple_switch_grpc" > "$OVR"; }
bmv2_absent() { printf '# the bmv2 this fabric runs\n%s\n' "$T/bmv2/bin/not-there" > "$OVR"; }
siblings() {
    mkdir -p "$WS/Network-Traffic-Generator" "$WS/ntg-venv/bin" "$WS/Energy-Saving-App" "$WS/Simulation-Platform-Manager"
    : > "$WS/Network-Traffic-Generator/network_traffic_generator.py"
    printf '#!/bin/sh\n' > "$WS/ntg-venv/bin/python"; chmod 755 "$WS/ntg-venv/bin/python"
    printf '#!/bin/sh\n' > "$WS/Energy-Saving-App/energy_saving_app"; chmod 755 "$WS/Energy-Saving-App/energy_saving_app"
    printf '#!/bin/sh\n' > "$WS/Simulation-Platform-Manager/simulation_platform_manager"
    chmod 755 "$WS/Simulation-Platform-Manager/simulation_platform_manager"
}
no_siblings() { rm -rf "$WS/Network-Traffic-Generator" "$WS/ntg-venv" "$WS/Energy-Saving-App" "$WS/Simulation-Platform-Manager"; }

# run_inst <stage> [VAR=value...] -- [installer args...]: prints stdout+stderr, then "RC=<n>".
run_inst() {
    local stage="$1"; shift
    local -a extra=()
    while (( $# > 0 )) && [[ "$1" != -- ]]; do extra+=("$1"); shift; done
    [[ "${1:-}" == -- ]] && shift
    [[ "$stage" == "$T"/stage* && -d "$stage" ]] || { echo "run_inst: refusing a stage outside $T: $stage"; echo "RC=99"; return; }
    local out rc
    : > "$VLOG"
    # umask 002, a common desktop default: the installer must not let it make a group-writable
    # /etc, which would make the helper refuse the config file in it.
    out="$(umask 002; env -i PATH="$BIN" HOME="$T/home" SUDO_USER="$ME" VISUDO_LOG="$VLOG" SUDO_LOG="$SLOG" \
               NDTWIN_LAB_INSTALL_ROOT="$stage" "${extra[@]}" \
               "$CK/tools/test_workflow/ndtwin-lab-install" "$@" 2>&1)"; rc=$?
    printf '%s\nRC=%s\n' "$out" "$rc"
}
rc_of() { sed -n 's/^RC=//p' <<<"$1" | tail -1; }
# A stage holds an /etc/sudoers that reads /etc/sudoers.d, as Ubuntu's does; files_in leaves it out.
new_stage() { local d; d="$(mktemp -d "$T/stage.XXXXXX")"; chmod 755 "$d"; mkdir -p "$d/etc"; chmod 755 "$d/etc"
              printf 'root ALL=(ALL:ALL) ALL\n@includedir /etc/sudoers.d\n' > "$d/etc/sudoers"
              : > "$VLOG"; printf '%s' "$d"; }
files_in() { ( cd "$1" && find . -type f -o -type l | grep -vx './etc/sudoers' | sort | tr '\n' ' ' ); }
rules() { grep -v '^#' "$1"; }

# ==============================================================================================
echo "1. a fresh install, P4 present, everything beside the checkout"
bmv2_here; siblings
S1="$(new_stage)"
out="$(run_inst "$S1")"
check "rc 0"                                       0 "$(rc_of "$out")"
check "the helper is the checkout's, byte for byte" "$(sha256sum < "$HELPER")" "$(sha256sum < "$S1/usr/local/sbin/ndtwin-lab" 2>/dev/null)"
check "  mode 755"                                 755 "$(stat -c %a "$S1/usr/local/sbin/ndtwin-lab" 2>/dev/null)"
check "the power helper is p4_power_helper.py"     "$(sha256sum < "$POWER")" "$(sha256sum < "$S1/usr/local/sbin/ndtwin-p4-power" 2>/dev/null)"
check "  mode 755"                                 755 "$(stat -c %a "$S1/usr/local/sbin/ndtwin-p4-power" 2>/dev/null)"
check "the grants file is mode 440"                440 "$(stat -c %a "$S1/etc/sudoers.d/ndtwin-lab" 2>/dev/null)"
check "the grants are the helper, ovs-vsctl and the P4 power helper" \
      "$ME ALL=(root) NOPASSWD: /usr/local/sbin/ndtwin-lab
$ME ALL=(root) NOPASSWD: /usr/bin/ovs-vsctl
$ME ALL=(root) NOPASSWD: /usr/local/sbin/ndtwin-p4-power" "$(rules "$S1/etc/sudoers.d/ndtwin-lab" 2>/dev/null)"
check "  and the first line is the installer's"    yes "$(has "written by tools/test_workflow/ndtwin-lab-install" "$(head -n 1 "$S1/etc/sudoers.d/ndtwin-lab" 2>/dev/null)")"
check "the config file is mode 644"                644 "$(stat -c %a "$S1/etc/ndtwin-lab.conf" 2>/dev/null)"
check "🔴 the directories it creates are not group-writable, whatever the caller's umask" "755 755 755" \
      "$(stat -c %a "$S1/etc" "$S1/etc/sudoers.d" "$S1/usr/local/sbin" 2>/dev/null | paste -sd' ')"
check "🔴 the config names this checkout and what lies beside it" \
      "KERNEL_DIR=$CK
NTG_PY=$WS/ntg-venv/bin/python
NTG_DIR=$WS/Network-Traffic-Generator
ENERGY_DIR=$WS/Energy-Saving-App
SIM_DIR=$WS/Simulation-Platform-Manager" "$(grep -v '^#' "$S1/etc/ndtwin-lab.conf" 2>/dev/null)"
accepted="$(bash -c 'source "$1" >/dev/null 2>&1; set +e; KERNEL_DIR=; NTG_PY=; NTG_DIR=; ENERGY_DIR=; SIM_DIR=
    lab_config_parse "$2" >/dev/null 2>&1; echo "rc=$? $KERNEL_DIR"' _ "$HELPER" "$S1/etc/ndtwin-lab.conf")"
check "🔴 the helper's own parser accepts the config file" "rc=0 $CK" "$accepted"
check "🔴 visudo checked the configuration, then the candidate before the rename, then the whole configuration" \
      "-c|-cf $S1/etc/sudoers.d/.ndtwin-lab.new.X|-c" "$(sed -E 's/\.new\.[0-9]+$/.new.X/' "$VLOG" | paste -sd'|')"
check "no temporary file is left beside the grants" "./ndtwin-lab" "$( cd "$S1/etc/sudoers.d" && ls -A | sed 's|^|./|' )"
check "it says P4 power control is included"       yes "$(has "P4 power control: included ($T/bmv2/bin/simple_switch_grpc is an executable" "$out")"
check "it says the grants parsed"                  yes "$(has "installed, visudo: parsed OK" "$out")"
check "it ends with done"                          yes "$(has "ndtwin-lab-install: done." "$out")"
check "it says it wrote under the stage"           yes "$(has "written under $S1: NDTWIN_LAB_INSTALL_ROOT" "$out")"
check "🔴 an /etc/sudoers that reads /etc/sudoers.d gives no warning" no "$(has "warning:" "$out")"
echo "$out" > "$T/first-run.txt"

# ==============================================================================================
echo "2. the same command again changes nothing"
before="$(stat -c '%n %Y.%y %i' "$S1/usr/local/sbin/ndtwin-lab" "$S1/usr/local/sbin/ndtwin-p4-power" "$S1/etc/ndtwin-lab.conf" "$S1/etc/sudoers.d/ndtwin-lab")"
: > "$VLOG"
out="$(run_inst "$S1")"
check "rc 0"                                       0 "$(rc_of "$out")"
check "🔴 second run: every file keeps its mtime and inode" "$before" \
      "$(stat -c '%n %Y.%y %i' "$S1/usr/local/sbin/ndtwin-lab" "$S1/usr/local/sbin/ndtwin-p4-power" "$S1/etc/ndtwin-lab.conf" "$S1/etc/sudoers.d/ndtwin-lab")"
check "  and each is reported unchanged"           4 "$(grep -c ' unchanged' <<<"$out")"
check "  and visudo -cf was not needed"            "-c" "$(cat "$VLOG")"
check "  and no .prev file was made"               "" "$(ls "$S1/etc" "$S1/etc/sudoers.d" | grep -F .prev)"

# ==============================================================================================
echo "3. a changed grants file replaces the old one by a rename and keeps it as .prev"
old_sha="$(sha256sum < "$S1/etc/sudoers.d/ndtwin-lab")"; old_ino="$(stat -c %i "$S1/etc/sudoers.d/ndtwin-lab")"
out="$(run_inst "$S1" -- --ovs-power)"
check "rc 0"                                       0 "$(rc_of "$out")"
check "🔴 the grants file is replaced by a rename, never written in place" yes \
      "$([[ "$(stat -c %i "$S1/etc/sudoers.d/ndtwin-lab")" != "$old_ino" ]] && echo yes || echo no)"
check "  the previous one is kept as ndtwin-lab.prev" "$old_sha" "$(sha256sum < "$S1/etc/sudoers.d/ndtwin-lab.prev" 2>/dev/null)"
check "  and it says so"                           yes "$(has "previous kept as /etc/sudoers.d/ndtwin-lab.prev" "$out")"

# ==============================================================================================
echo "4. a candidate visudo refuses is never installed"
before="$(sha256sum < "$S1/etc/sudoers.d/ndtwin-lab")"
out="$(run_inst "$S1" VISUDO_CF_RC=1 -- --link-faults)"
check "rc 1"                                       1 "$(rc_of "$out")"
check "🔴 a candidate visudo refuses leaves the installed file byte-identical" "$before" "$(sha256sum < "$S1/etc/sudoers.d/ndtwin-lab")"
check "  and no temporary file is left"            "" "$( cd "$S1/etc/sudoers.d" && ls -A | grep -F .new. )"
check "  and it says why, with visudo's words"     yes "$(has "failed visudo -cf, so it was not installed and the installed one, if any, is as it was" "$out")"
check "  visudo's own line is shown"               yes "$(has "syntax error near line 2" "$out")"
S4="$(new_stage)"
out="$(run_inst "$S4" VISUDO_CF_RC=1)"
check "on a fresh machine it leaves no grants file at all" no "$([[ -e "$S4/etc/sudoers.d/ndtwin-lab" ]] && echo yes || echo no)"

# ==============================================================================================
echo "5. a whole configuration that breaks after the rename puts the previous file back"
before="$(sha256sum < "$S1/etc/sudoers.d/ndtwin-lab")"
out="$(run_inst "$S1" VISUDO_C_FAIL_ON=2 -- --link-faults)"
check "rc 1"                                       1 "$(rc_of "$out")"
check "🔴 the previous grants file is back after visudo -c fails" "$before" "$(sha256sum < "$S1/etc/sudoers.d/ndtwin-lab")"
check "  and it says so"                           yes "$(has "the previous /etc/sudoers.d/ndtwin-lab is back" "$out")"
S5="$(new_stage)"
out="$(run_inst "$S5" VISUDO_C_FAIL_ON=2)"
check "with no previous file, the new one is removed again" no "$([[ -e "$S5/etc/sudoers.d/ndtwin-lab" ]] && echo yes || echo no)"

# ==============================================================================================
echo "6. P4 power control: in when the bmv2 binary is there, out on request or when it is not"
S6="$(new_stage)"
out="$(run_inst "$S6" -- --no-p4-power)"
check "--no-p4-power: no power line"               0 "$(grep -c ndtwin-p4-power "$S6/etc/sudoers.d/ndtwin-lab" 2>/dev/null)"
check "  and no power helper written"              no "$([[ -e "$S6/usr/local/sbin/ndtwin-p4-power" ]] && echo yes || echo no)"
check "  and it says why"                          yes "$(has "P4 power control: not included (--no-p4-power)" "$out")"
bmv2_absent
S6b="$(new_stage)"
out="$(run_inst "$S6b")"
check "🔴 a missing bmv2 binary leaves P4 power out" 0 "$(grep -c ndtwin-p4-power "$S6b/etc/sudoers.d/ndtwin-lab" 2>/dev/null)"
check "  and it names the path it looked for"      yes "$(has "names $T/bmv2/bin/not-there, which is not an executable" "$out")"
check "🔴 and says to run it again once bmv2 is there" yes "$(has "run this again once it is, to add it" "$out")"
bmv2_here

# ==============================================================================================
echo "7. refusals: nothing is written"
for case_ in root unknown none badname; do
    S7="$(new_stage)"
    case "$case_" in
        root)    out="$(run_inst "$S7" -- --user root)"; want="refusing 'root'" ;;
        unknown) out="$(run_inst "$S7" -- --user ndt-no-such-account)"; want="no account named 'ndt-no-such-account'" ;;
        none)    out="$(run_inst "$S7" SUDO_USER= )"; want="no account to grant to" ;;
        badname) out="$(run_inst "$S7" -- --user 'a b')"; want="is not a plain user name" ;;
    esac
    check "--user $case_ is refused"               1 "$(rc_of "$out")"
    check "  and says why"                         yes "$(has "$want" "$out")"
    check "  and wrote nothing"                    "" "$(files_in "$S7")"
done
S7="$(new_stage)"
out="$(run_inst "$S7" -- --ntg-py relative/python)"
check "🔴 a path the helper would refuse is refused before anything is written" 1 "$(rc_of "$out")"
check "  and it says the helper would refuse it"   yes "$(has "the helper would refuse this config file" "$out")"
check "  and wrote nothing"                        "" "$(files_in "$S7")"
for bad in / relative; do
    [[ "$STAGED_ONLY" == 1 ]] && { echo "  note     staged-only run: the staging root '$bad' is not tried"; continue; }
    out="$(env -i PATH="$MINPATH" SUDO_USER="$ME" VISUDO_LOG="$VLOG" SUDO_LOG="$SLOG" NDTWIN_LAB_INSTALL_ROOT="$bad" \
           "$CK/tools/test_workflow/ndtwin-lab-install" 2>&1; echo "RC=$?")"
    check "a staging root of '$bad' is refused"    1 "$(rc_of "$out")"
done
if [[ "$STAGED_ONLY" == 1 ]]; then
    echo "  note     staged-only run: the runs without a stage are not made"
else
    : > "$VLOG"
    out="$(env -i PATH="$MINPATH" SUDO_USER="$ME" VISUDO_LOG="$VLOG" SUDO_LOG="$SLOG" \
           "$CK/tools/test_workflow/ndtwin-lab-install" 2>&1; echo "RC=$?")"
    check "without the staging root, a non-root run is refused" 1 "$(rc_of "$out")"
    check "  and says it must be run as root"      yes "$(has "must be run as root" "$out")"
    check "  before visudo was ever asked"         "" "$(cat "$VLOG")"
    out="$(env -i PATH="$MINPATH" SUDO_USER="$ME" VISUDO_LOG="$VLOG" SUDO_LOG="$SLOG" \
           "$CK/tools/test_workflow/ndtwin-lab-install" --uninstall --purge 2>&1; echo "RC=$?")"
    check "🔴 a non-root --uninstall is told the uninstall command, not an install" yes \
          "$(has "must be run as root: sudo tools/test_workflow/ndtwin-lab-install --uninstall --purge" "$out")"
fi

# ==============================================================================================
echo "8. where each path of the config file comes from"
no_siblings
S8="$(new_stage)"
out="$(run_inst "$S8")"
check "with nothing beside the checkout, only KERNEL_DIR is written" "KERNEL_DIR=$CK" "$(grep -v '^#' "$S8/etc/ndtwin-lab.conf" 2>/dev/null)"
check "  and it says NTG_PY is not set and how to set it" yes "$(has "NTG_PY not set: no topology starts without it; give --ntg-py <python>" "$out")"
check "  and the same for NTG_DIR"                 yes "$(has "NTG_DIR not set" "$out")"
# A config the helper would use: owned by this run's owner (the test's uid under the stage), 644.
printf 'KERNEL_DIR=%s\nNTG_PY=/opt/ntg/bin/python\nNTG_DIR=/opt/ntg-checkout\nSIM_DIR=/opt/sim\n' "$CK" > "$S8/etc/ndtwin-lab.conf"
chmod 644 "$S8/etc/ndtwin-lab.conf"
out="$(run_inst "$S8" -- --ntg-dir /srv/ntg)"
conf="$(grep -v '^#' "$S8/etc/ndtwin-lab.conf")"
check "🔴 an option beats the installed file"      yes "$(has "NTG_DIR=/srv/ntg" "$conf")"
check "🔴 the installed file's other paths are kept" yes "$(has "NTG_PY=/opt/ntg/bin/python" "$conf")"
check "  SIM_DIR too"                              yes "$(has "SIM_DIR=/opt/sim" "$conf")"
check "  and it says where each came from"         yes "$(has "NTG_PY=/opt/ntg/bin/python  (kept from the installed file)" "$out")"
check "  and warns that NTG_PY is not an executable" yes "$(has "warning: NTG_PY=/opt/ntg/bin/python is not an executable" "$out")"
check "  the hand-written file is kept as .orig"   yes "$(has "NTG_DIR=/opt/ntg-checkout" "$(cat "$S8/etc/ndtwin-lab.conf.orig" 2>/dev/null)")"
# A trusted file that names another kernel tree: the installer still writes this checkout.
mkdir -p "$WS/other-tree/p4_proxy/mininet"; : > "$WS/other-tree/p4_proxy/mininet/ntg_bmv2_topo.py"
# (The user moves the earlier hand-written file away first: a taken .orig refuses the run, section 12.)
rm -f "$S8/etc/ndtwin-lab.conf.orig"
printf 'KERNEL_DIR=%s\n' "$WS/other-tree" > "$S8/etc/ndtwin-lab.conf"; chmod 644 "$S8/etc/ndtwin-lab.conf"
run_inst "$S8" >/dev/null
check "🔴 KERNEL_DIR is always this checkout, whatever the installed file named" "KERNEL_DIR=$CK" \
      "$(grep '^KERNEL_DIR=' "$S8/etc/ndtwin-lab.conf")"
# A file the helper would not use (group/other-writable): nothing of it is carried over.
rm -f "$S8/etc/ndtwin-lab.conf.orig"
printf 'KERNEL_DIR=%s\nNTG_PY=/opt/from-a-writable-file\n' "$CK" > "$S8/etc/ndtwin-lab.conf"
chmod 666 "$S8/etc/ndtwin-lab.conf"
out="$(run_inst "$S8")"
check "🔴 a config file the helper would not use gives nothing" no \
      "$(has "/opt/from-a-writable-file" "$(cat "$S8/etc/ndtwin-lab.conf")")"
check "  and it says so"                           yes "$(has "is not one the helper uses" "$out")"
check "  and the new file is 644"                  644 "$(stat -c %a "$S8/etc/ndtwin-lab.conf")"
siblings

# ==============================================================================================
echo "9. the optional lines, and the user guide's rule file, are the installer's"
pr="$(run_inst "$(new_stage)" -- --print-sudoers --user "$ME" --no-p4-power)"
check "--print-sudoers needs no root and prints the default grants" "$ME ALL=(root) NOPASSWD: /usr/local/sbin/ndtwin-lab
$ME ALL=(root) NOPASSWD: /usr/bin/ovs-vsctl" "$(grep -v -e '^#' -e '^RC=' <<<"$pr")"
guide_default="$(awk '/^cat > "\$tmp" <<EOF$/{f=1; next} f && /^EOF$/{exit} f' "$GUIDE")"
check "🔴 the guide's default rule file is what the installer writes without P4" \
      "$(grep -v -e '^#' -e '^RC=' <<<"$pr" | sed "s/^$ME /\$USER /")" "$guide_default"
full="$(run_inst "$(new_stage)" -- --print-sudoers --user "$ME" --ovs-power --link-faults)"
for label in "P4 power control only" "OVS power control only" "link-fault API only"; do
    mine="$(grep -A1 -xF "# $label" <<<"$full" | tail -1 | sed "s/^$ME /\$USER /")"
    guides="$(grep -A1 -xF "# $label" "$GUIDE" | tail -1)"
    [[ "$label" == "OVS power control only" ]] && guides="$(grep -A2 -F "# $label" "$GUIDE" | grep '^\$USER' | head -1)"
    check "the '$label' line is the guide's" "$guides" "$mine"
done
s9="$(new_stage)"; run_inst "$s9" -- --print-sudoers --user "$ME" >/dev/null
check "--print-sudoers wrote nothing"              "" "$(files_in "$s9")"

# ==============================================================================================
echo "9b. does /etc/sudoers read /etc/sudoers.d?"
S9b="$(new_stage)"; printf 'root ALL=(ALL:ALL) ALL\n#includedir /etc/sudoers.d\n' > "$S9b/etc/sudoers"
out="$(run_inst "$S9b")"
check "the older #includedir spelling counts too"  no "$(has "warning:" "$out")"
S9c="$(new_stage)"; printf 'root ALL=(ALL:ALL) ALL\n' > "$S9c/etc/sudoers"
out="$(run_inst "$S9c")"
check "🔴 an /etc/sudoers without @includedir /etc/sudoers.d is warned about" yes \
      "$(has "warning: /etc/sudoers has no @includedir /etc/sudoers.d line, so sudo does not read /etc/sudoers.d/ndtwin-lab" "$out")"
check "  after the line that names the grants file" yes \
      "$(awk '/\/etc\/sudoers.d\/ndtwin-lab  .*(installed|unchanged)/{seen=1} /warning: \/etc\/sudoers has no/{print (seen ? "yes" : "no"); exit}' <<<"$out")"
check "  and visudo's output is not what decides it" "" "$(grep -F 'visudo -c did not list' <<<"$out")"

echo "9c. a rerun names every grant it drops (the options are not remembered)"
S9d="$(new_stage)"
run_inst "$S9d" -- --ovs-power --link-faults >/dev/null
out="$(run_inst "$S9d")"
check "🔴 a plain rerun names the dropped OVS power grant and the option that keeps it" yes \
      "$(has "dropped: the 'OVS power control only' grant the earlier file had; --ovs-power keeps it (options are not remembered)" "$out")"
check "  and the dropped link-fault grant"            yes "$(has "dropped: the 'link-fault API only' grant the earlier file had; --link-faults keeps it" "$out")"
out="$(run_inst "$S9d" -- --no-p4-power)"
check "  and the dropped P4 power grant"              yes "$(has "dropped: the 'P4 power control only' grant the earlier file had" "$out")"
out="$(run_inst "$S9d" -- --no-p4-power)"
check "  a rerun that drops nothing says nothing"     no "$(has "dropped:" "$out")"

# ==============================================================================================
echo "10. uninstall"
out="$(run_inst "$S1" -- --uninstall)"
check "rc 0"                                       0 "$(rc_of "$out")"
check "🔴 the helper, the power helper and the grants are gone; the config and the .prev stay" \
      "./etc/ndtwin-lab.conf ./etc/sudoers.d/ndtwin-lab.prev " "$(files_in "$S1")"
check "  and it says where the earlier file is"    yes "$(has "/etc/sudoers.d/ndtwin-lab.prev     kept (the file this installer replaced)" "$out")"
out="$(run_inst "$S1" -- --uninstall --purge)"
check "--purge removes the config file the installer wrote, and still keeps the .prev" \
      "./etc/sudoers.d/ndtwin-lab.prev " "$(files_in "$S1")"
out="$(run_inst "$S1" -- --uninstall)"
check "  with nothing left it says the config file is absent, not kept" yes "$(has "/etc/ndtwin-lab.conf               absent" "$out")"
S10h="$(new_stage)"; run_inst "$S10h" >/dev/null
printf 'KERNEL_DIR=%s\n' "$CK" > "$S10h/etc/ndtwin-lab.conf"
out="$(run_inst "$S10h" -- --uninstall --purge)"
check "🔴 a hand-written config file survives --purge" "KERNEL_DIR=$CK" "$(cat "$S10h/etc/ndtwin-lab.conf" 2>/dev/null)"
check "  and it says why"                          yes "$(has "kept: this installer did not write it" "$out")"
S10="$(new_stage)"; run_inst "$S10" >/dev/null
rm -f "$S10/etc/sudoers.d/ndtwin-lab"; printf 'someone ALL=(root) NOPASSWD: /bin/true\n' > "$S10/etc/sudoers.d/ndtwin-lab"
before="$(files_in "$S10")"
out="$(run_inst "$S10" -- --uninstall --purge)"
check "🔴 uninstall refuses a grants file it did not write" 1 "$(rc_of "$out")"
check "  and removes nothing"                      "$before" "$(files_in "$S10")"

# ==============================================================================================
echo "12. an earlier file the installer did not write, or wrote for another account"
# (a) a hand-written grants file with the OVS power and link-fault lines, then a plain run.
S12="$(new_stage)"; mkdir -p "$S12/etc/sudoers.d"
{ printf '%s ALL=(root) NOPASSWD: /usr/local/sbin/ndtwin-lab\n' "$ME"
  printf '%s ALL=(root) NOPASSWD: /usr/bin/ovs-vsctl\n' "$ME"
  printf '%s ALL=(root) NOPASSWD: /usr/sbin/ifconfig s[0-9]*-eth[0-9]* up\n' "$ME"
  printf '%s ALL=(root) NOPASSWD: /usr/sbin/tc qdisc show dev s[0-9]*-eth[0-9]*\n' "$ME"; } > "$S12/etc/sudoers.d/ndtwin-lab"
hand="$(sha256sum < "$S12/etc/sudoers.d/ndtwin-lab")"
out="$(run_inst "$S12" -- --no-p4-power)"
check "🔴 a hand-written grants file: the count of its rule lines the new file lacks is said" yes \
      "$(has "the earlier /etc/sudoers.d/ndtwin-lab had 2 rule line(s) that the new one does not have; they are kept in /etc/sudoers.d/ndtwin-lab.orig" "$out")"
check "  and none of its rule text is echoed"       no "$(has "ifconfig" "$out")"
check "🔴 the hand-written file is kept once as .orig" "$hand" "$(sha256sum < "$S12/etc/sudoers.d/ndtwin-lab.orig" 2>/dev/null)"
# A second run that changes the file: .orig still holds the hand-written bytes, .prev the installer's.
out="$(run_inst "$S12" -- --no-p4-power --ovs-power)"
check "🔴 a later run that changes the file leaves .orig as it was" "$hand" "$(sha256sum < "$S12/etc/sudoers.d/ndtwin-lab.orig" 2>/dev/null)"
check "  and keeps the installer's previous file as .prev" yes "$(has "previous kept as /etc/sudoers.d/ndtwin-lab.prev" "$out")"
out="$(run_inst "$S12" -- --uninstall)"
check "an uninstall says the .orig is kept"         yes "$(has "/etc/sudoers.d/ndtwin-lab.orig     kept (the file this installer replaced)" "$out")"
run_inst "$S12" -- --no-p4-power --ovs-power >/dev/null
# Edited by hand again (H2) while .orig holds H1: the run refuses, and H1 and H2 are both as they were.
rm -f "$S12/etc/sudoers.d/ndtwin-lab"; printf '%s ALL=(root) NOPASSWD: /usr/local/sbin/ndtwin-lab\n' "$ME" > "$S12/etc/sudoers.d/ndtwin-lab"
hand2="$(sha256sum < "$S12/etc/sudoers.d/ndtwin-lab")"; before="$(files_in "$S12")"
out="$(run_inst "$S12" -- --no-p4-power)"
check "🔴 a second hand-written grants file with .orig taken: the run refuses" "1 yes" \
      "$(rc_of "$out") $(has "/etc/sudoers.d/ndtwin-lab.orig already holds an earlier file this installer did not write; move /etc/sudoers.d/ndtwin-lab or /etc/sudoers.d/ndtwin-lab.orig away, then run this again; nothing was written" "$out")"
check "  H1 in .orig is as it was"                  "$hand" "$(sha256sum < "$S12/etc/sudoers.d/ndtwin-lab.orig" 2>/dev/null)"
check "  H2, the live file, is as it was"           "$hand2" "$(sha256sum < "$S12/etc/sudoers.d/ndtwin-lab" 2>/dev/null)"
check "  and nothing else was written"              "$before" "$(files_in "$S12")"
# The same for the config file, on a stage of its own.
S12c="$(new_stage)"
printf 'KERNEL_DIR=%s\nSIM_DIR=/opt/hand-sim\n' "$CK" > "$S12c/etc/ndtwin-lab.conf"; chmod 644 "$S12c/etc/ndtwin-lab.conf"
chand="$(sha256sum < "$S12c/etc/ndtwin-lab.conf")"
run_inst "$S12c" -- --no-p4-power >/dev/null
run_inst "$S12c" -- --no-p4-power --ntg-dir /srv/ntg2 >/dev/null
check "🔴 a hand-written config file is kept once as .orig, through a later change" "$chand" "$(sha256sum < "$S12c/etc/ndtwin-lab.conf.orig" 2>/dev/null)"
printf 'KERNEL_DIR=%s\nSIM_DIR=/opt/hand-sim-2\n' "$CK" > "$S12c/etc/ndtwin-lab.conf"; chmod 644 "$S12c/etc/ndtwin-lab.conf"
chand2="$(sha256sum < "$S12c/etc/ndtwin-lab.conf")"
out="$(run_inst "$S12c" -- --no-p4-power)"
check "🔴 a second hand-written config file with .orig taken: the run refuses" "1 yes" \
      "$(rc_of "$out") $(has "/etc/ndtwin-lab.conf.orig already holds an earlier file this installer did not write" "$out")"
check "  both config files are as they were"        "$chand $chand2" \
      "$(sha256sum < "$S12c/etc/ndtwin-lab.conf.orig") $(sha256sum < "$S12c/etc/ndtwin-lab.conf")"
# A .prev the installer did not write is never overwritten either.
S12d="$(new_stage)"; run_inst "$S12d" -- --no-p4-power >/dev/null
printf 'a file of the user\n' > "$S12d/etc/sudoers.d/ndtwin-lab.prev"
out="$(run_inst "$S12d" -- --no-p4-power --ovs-power)"
check "🔴 a .prev this installer did not write is never overwritten: the run refuses" "1 yes" \
      "$(rc_of "$out") $(has "/etc/sudoers.d/ndtwin-lab.prev holds a file this installer did not write; move it away, then run this again; nothing was written" "$out")"
check "  and the .prev is as it was"                "a file of the user" "$(cat "$S12d/etc/sudoers.d/ndtwin-lab.prev")"
# (b) a file the installer wrote for another account.
S12b="$(new_stage)"; mkdir -p "$S12b/etc/sudoers.d"
{ printf '# /etc/sudoers.d/ndtwin-lab -- written by tools/test_workflow/ndtwin-lab-install; run it again instead of editing this file\n'
  printf 'someoneelse ALL=(root) NOPASSWD: /usr/local/sbin/ndtwin-lab\n'
  printf 'someoneelse ALL=(root) NOPASSWD: /usr/bin/ovs-vsctl\n'; } > "$S12b/etc/sudoers.d/ndtwin-lab"
out="$(run_inst "$S12b" -- --no-p4-power)"
check "🔴 a file written for another account: the count is said, kept as .prev" yes \
      "$(has "had 2 rule line(s) that the new one does not have; they are kept in /etc/sudoers.d/ndtwin-lab.prev" "$out")"
check "  and the other account's name is not echoed" no "$(has "someoneelse" "$out")"

echo "13. hardening"
# These roots ARE /: an installer that let one through would write real files. So they run with the
# refusal-only PATH, and the cells want the refusal's own words, not just a failure.
for bad in // /. /tmp/.. "$T/to-root"; do
    [[ "$STAGED_ONLY" == 1 ]] && { echo "  note     staged-only run: the staging root '$bad' is not tried"; continue; }
    [[ "$bad" == "$T/to-root" ]] && ln -s / "$T/to-root"
    out="$(env -i PATH="$MINPATH" SUDO_USER="$ME" VISUDO_LOG="$VLOG" SUDO_LOG="$SLOG" NDTWIN_LAB_INSTALL_ROOT="$bad" \
           "$CK/tools/test_workflow/ndtwin-lab-install" 2>&1; echo "RC=$?")"
    check "🔴 a staging root that resolves to / ('$bad') is refused" "1 yes" \
          "$(rc_of "$out") $(has "NDTWIN_LAB_INSTALL_ROOT must be an existing directory other than /" "$out")"
done
# The link points at a REGULAR file, so only the symbolic-link refusal can stop the run (a link to
# a directory would also be caught as "not a regular file").
S13="$(new_stage)"; mkdir -p "$S13/etc/sudoers.d" "$T/elsewhere"
printf 'a file the link points at\n' > "$T/linked-file"; linked="$(sha256sum < "$T/linked-file")"
ln -s "$T/linked-file" "$S13/etc/sudoers.d/ndtwin-lab"
before="$(files_in "$S13")"
out="$(run_inst "$S13")"
check "🔴 a symbolic link at the grants path is refused" "1 yes" \
      "$(rc_of "$out") $(has "refusing: /etc/sudoers.d/ndtwin-lab is a symbolic link" "$out")"
check "  and nothing was written"                  "$before" "$(files_in "$S13")"
check "  and the file it points at is as it was"   "$linked" "$(sha256sum < "$T/linked-file")"
check "  and it is still a link"                   yes "$([[ -L "$S13/etc/sudoers.d/ndtwin-lab" ]] && echo yes || echo no)"
S13b="$(new_stage)"; mkdir -p "$S13b/usr/local/sbin/ndtwin-lab"
out="$(run_inst "$S13b")"
check "🔴 a directory at the helper path is refused"  yes "$(has "refusing: /usr/local/sbin/ndtwin-lab exists and is not a regular file" "$out")"
check "  before anything was written"              "" "$(files_in "$S13b")"
S13c="$(new_stage)"; run_inst "$S13c" >/dev/null; ln -s "$T/elsewhere" "$S13c/etc/sudoers.d/ndtwin-lab.prev"
out="$(run_inst "$S13c" -- --ovs-power)"
check "🔴 a symbolic link at the .prev path is refused" yes "$(has "refusing: /etc/sudoers.d/ndtwin-lab.prev is a symbolic link" "$out")"
# A program found on PATH in a directory its user can write is not named in a grant.
mkdir -p "$T/userbin"; printf '#!/bin/sh\n' > "$T/userbin/ovs-vsctl"; chmod 755 "$T/userbin/ovs-vsctl"
out="$(run_inst "$(new_stage)" PATH="$BIN:$T/userbin" -- --print-sudoers --user "$ME")"
check "🔴 a user-writable ovs-vsctl on PATH is not named; the guide's path is" yes "$(has "$ME ALL=(root) NOPASSWD: /usr/bin/ovs-vsctl" "$out")"
check "  and it says why"                          yes "$(has "note: $T/userbin/ovs-vsctl (where ovs-vsctl was found) resolves to $T/userbin/ovs-vsctl, which, or a directory above it, is not root-owned" "$out")"
# A user-owned link to a root-owned program: the grant names the program, never the link.
ROOTPROG="$(readlink -m /usr/bin/true)"
mkdir -p "$T/userbin2"; ln -s /usr/bin/true "$T/userbin2/ovs-vsctl"
out="$(run_inst "$(new_stage)" PATH="$BIN:$T/userbin2" -- --print-sudoers --user "$ME")"
check "🔴 a user-owned link on PATH: the grant names the resolved root-owned program" yes "$(has "$ME ALL=(root) NOPASSWD: $ROOTPROG" "$out")"
check "  and never the link"                       no "$(has "NOPASSWD: $T/userbin2" "$out")"
# A link whose target a user owns: the guide's path, with the note naming the target.
mkdir -p "$T/userbin3"; printf '#!/bin/sh\n' > "$T/userfile"; chmod 755 "$T/userfile"; ln -s "$T/userfile" "$T/userbin3/ovs-vsctl"
out="$(run_inst "$(new_stage)" PATH="$BIN:$T/userbin3" -- --print-sudoers --user "$ME")"
check "🔴 a link to a user-owned file: the guide's path, and the note names the target" "yes yes" \
      "$(has "$ME ALL=(root) NOPASSWD: /usr/bin/ovs-vsctl" "$out") $(has "resolves to $T/userfile, which, or a directory above it, is not root-owned" "$out")"
if [[ -x /sbin/tc ]] && [[ "$(stat -L -c %u /sbin/tc)" == 0 ]]; then
    out="$(run_inst "$(new_stage)" PATH="$BIN:/sbin" -- --print-sudoers --user "$ME" --link-faults)"
    check "control: a root-owned tc found on PATH is named by its resolved path" yes "$(has "NOPASSWD: $(readlink -m /sbin/tc) qdisc show" "$out")"
else
    echo "  note     no root-owned /sbin/tc here: the acceptance control is not exercised"
fi
S13d="$(new_stage)"
out="$(run_inst "$S13d" VISUDO_C_FAIL_ON=1)"
check "🔴 an already broken sudo configuration is refused before anything is written" yes \
      "$(has "visudo -c reports that the sudo configuration is already broken, before this run changed anything; nothing was written" "$out")"
check "  and nothing was written"                  "" "$(files_in "$S13d")"
out="$(run_inst "$(new_stage)" -- --print-sudoers --uninstall)"
check "🔴 --print-sudoers with --uninstall is refused as a usage error" 2 "$(rc_of "$out")"
check "  and says why"                             yes "$(has "--print-sudoers and --uninstall do not go together" "$out")"

# ==============================================================================================
echo "11. it never ran sudo"
check "🔴 the sudo stand-in was never called"      "" "$(cat "$SLOG" 2>/dev/null)"
SENTINEL_AFTER="$(sentinel)"
if [[ -n "${INSTALL_SUITE_SENTINEL_OUT:-}" ]]; then
    { echo "# before $(date -Is)"; echo "$SENTINEL_BEFORE"; echo "# after"; echo "$SENTINEL_AFTER"; } >> "$INSTALL_SUITE_SENTINEL_OUT"
fi
check "🔴 the machine's real install paths are exactly as they were (inode, mtime, the sudoers.d listing)" \
      "$SENTINEL_BEFORE" "$SENTINEL_AFTER"
[[ "$SENTINEL_BEFORE" == "$SENTINEL_AFTER" ]] || echo "  🔴🔴 SOMETHING UNDER /usr/local/sbin, /etc/ndtwin-lab.conf OR /etc/sudoers.d CHANGED DURING THIS SUITE 🔴🔴"

summary
[[ "$FAIL" -eq 0 ]]
