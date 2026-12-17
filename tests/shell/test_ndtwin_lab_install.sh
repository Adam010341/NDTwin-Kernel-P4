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
# real visudo, the grants working for the account) is not shown here.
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
            readlink sha256sum cut head tr mktemp chmod awk sort date touch ls tail wc pwd ln; do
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
# A stand-in for `stat`, put first on PATH only by the runs that ask for it. It answers the one form
# the installer's path check uses, `stat -c '%u %a' <path>`: "0 777" for the exact paths in
# STAT_FAKE_WRITABLE, "0 755" for the exact paths in STAT_FAKE_ROOT_EXACT, "0 <real mode>" for
# anything under STAT_FAKE_ROOT_UNDER, and the real answer otherwise; every other call goes to the
# real stat. So a fixture tree under $T/rootfs stands for root-owned files with their real modes,
# and fixtures elsewhere under $T for another user's, without root and without a seam in the product.
STATBIN="$T/statbin"; mkdir -p "$STATBIN"
cat > "$STATBIN/stat" <<STANDIN
#!/bin/bash
if [[ "\$1" == -c && "\$2" == '%u %a' && \$# == 3 ]]; then
    p="\$3"
    IFS=: read -ra L <<<"\${STAT_FAKE_WRITABLE:-}"; for x in "\${L[@]}"; do [[ -n "\$x" && "\$p" == "\$x" ]] && { echo "0 777"; exit 0; }; done
    IFS=: read -ra L <<<"\${STAT_FAKE_GWRITABLE:-}"; for x in "\${L[@]}"; do [[ -n "\$x" && "\$p" == "\$x" ]] && { echo "0 775"; exit 0; }; done
    IFS=: read -ra L <<<"\${STAT_FAKE_NOTROOT:-}"; for x in "\${L[@]}"; do [[ -n "\$x" && "\$p" == "\$x" ]] && { echo "1000 755"; exit 0; }; done
    IFS=: read -ra L <<<"\${STAT_FAKE_ROOT_EXACT:-}"; for x in "\${L[@]}"; do [[ -n "\$x" && "\$p" == "\$x" ]] && { echo "0 755"; exit 0; }; done
    u="\${STAT_FAKE_ROOT_UNDER:-}"
    if [[ -n "\$u" && ( "\$p" == "\$u" || "\$p" == "\$u"/* ) ]]; then m="\$($(type -P stat) -c '%a' "\$p")" || exit 1; echo "0 \$m"; exit 0; fi
fi
exec $(type -P stat) "\$@"
STANDIN
chmod 755 "$STATBIN/stat"
# A stand-in for `cp` that fails when its destination matches CP_FAIL_DEST (a shell pattern).
CPBIN="$T/cpbin"; mkdir -p "$CPBIN"
cat > "$CPBIN/cp" <<STANDIN
#!/bin/bash
last="\${@: -1}"
case "\$last" in \$CP_FAIL_DEST) echo "cp: the stand-in refuses \$last" >&2; exit 1 ;; esac
exec $(type -P cp) "\$@"
STANDIN
chmod 755 "$CPBIN/cp"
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
keeps_in() { ( cd "$1" && find . -name '*.keep.*' | sort | tr '\n' ' ' ); }
# names_ok <rule lines> -- "yes" when the last path component of every command every rule line names
# is one ndt or the kernel calls it by (P0); else the first offending command.
names_ok() {
    local line cmds c w
    while IFS= read -r line; do
        [[ "$line" == *"NOPASSWD: "* ]] || continue
        cmds="${line#*NOPASSWD: }"
        while IFS= read -r c; do
            w="${c#"${c%%[![:space:]]*}"}"; w="${w%% *}"
            case "${w##*/}" in ndtwin-lab|ovs-vsctl|ndtwin-p4-power|ifconfig|tc) ;; *) echo "no: $w"; return ;; esac
        done < <(tr ',' '\n' <<<"$cmds")
    done <<<"$1"
    echo yes
}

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
check "P0 every command in the grants is named by what ndt and the kernel call" yes "$(names_ok "$(rules "$S1/etc/sudoers.d/ndtwin-lab")")"
check "K1 nothing to keep on a first install"       "" "$(keeps_in "$S1")"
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
check "K2 and no keep file was made"                "" "$(keeps_in "$S1")"

# ==============================================================================================
echo "3. a changed grants file replaces the old one by a rename and keeps a copy of it"
old_sha="$(sha256sum < "$S1/etc/sudoers.d/ndtwin-lab")"; old_ino="$(stat -c %i "$S1/etc/sudoers.d/ndtwin-lab")"
out="$(run_inst "$S1" -- --ovs-power)"
check "rc 0"                                       0 "$(rc_of "$out")"
check "🔴 the grants file is replaced by a rename, never written in place" yes \
      "$([[ "$(stat -c %i "$S1/etc/sudoers.d/ndtwin-lab")" != "$old_ino" ]] && echo yes || echo no)"
check "🔴 K3 the previous one is kept as ndtwin-lab.keep.1" "$old_sha" "$(sha256sum < "$S1/etc/sudoers.d/ndtwin-lab.keep.1" 2>/dev/null)"
check "  and it says so"                           yes "$(has "previous kept as /etc/sudoers.d/ndtwin-lab.keep.1" "$out")"
keep1_sha="$old_sha"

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
check "K14 and the keep file made on the way is there with those bytes" "$before" "$(sha256sum < "$S1/etc/sudoers.d/ndtwin-lab.keep.2" 2>/dev/null)"
keep2_sha="$before"
# K15: the copy back fails too (a cp stand-in refuses the restore temp): the grants file is removed,
# so sudo is as it was before the run, and the message names where the previous file is.
S5k="$(new_stage)"; run_inst "$S5k" >/dev/null
k15_before="$(sha256sum < "$S5k/etc/sudoers.d/ndtwin-lab")"
out="$(run_inst "$S5k" PATH="$CPBIN:$BIN" CP_FAIL_DEST='*.restore.*' VISUDO_C_FAIL_ON=2 -- --ovs-power)"
check "🔴 K15 a failed copy back removes the grants file and names the keep file" "1 no yes" \
      "$(rc_of "$out") $([[ -e "$S5k/etc/sudoers.d/ndtwin-lab" ]] && echo yes || echo no) $(has "the previous file could not be put back, so /etc/sudoers.d/ndtwin-lab was removed; the previous one is /etc/sudoers.d/ndtwin-lab.keep.1" "$out")"
check "  and the keep file holds the previous bytes" "$k15_before" "$(sha256sum < "$S5k/etc/sudoers.d/ndtwin-lab.keep.1" 2>/dev/null)"
check "  K15 and no temporary file is left"        "" "$( cd "$S5k/etc/sudoers.d" && ls -A | grep -E '\.(new|restore|keep)\.[0-9]+$' | grep '^\.' )"
# K16: no copy can be kept (a cp stand-in refuses the keep temp): the file is not replaced.
S5k="$(new_stage)"; run_inst "$S5k" >/dev/null; k16_before="$(sha256sum < "$S5k/etc/sudoers.d/ndtwin-lab")"
out="$(run_inst "$S5k" PATH="$CPBIN:$BIN" CP_FAIL_DEST='*.keep.*' -- --link-faults)"
check "🔴 K16 when no copy can be kept the file is not replaced" "1 yes $k16_before" \
      "$(rc_of "$out") $(has "could not keep a copy of /etc/sudoers.d/ndtwin-lab, so it was not replaced" "$out") $(sha256sum < "$S5k/etc/sudoers.d/ndtwin-lab")"
check "  K16 and no temporary file is left"        "" "$( cd "$S5k/etc/sudoers.d" && ls -A | grep '^\.' )"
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
check "  the hand-written file is kept as keep.1"  yes "$(has "NTG_DIR=/opt/ntg-checkout" "$(cat "$S8/etc/ndtwin-lab.conf.keep.1" 2>/dev/null)")"
# A trusted file that names another kernel tree: the installer still writes this checkout.
mkdir -p "$WS/other-tree/p4_proxy/mininet"; : > "$WS/other-tree/p4_proxy/mininet/ntg_bmv2_topo.py"
printf 'KERNEL_DIR=%s\n' "$WS/other-tree" > "$S8/etc/ndtwin-lab.conf"; chmod 644 "$S8/etc/ndtwin-lab.conf"
run_inst "$S8" >/dev/null
check "🔴 KERNEL_DIR is always this checkout, whatever the installed file named" "KERNEL_DIR=$CK" \
      "$(grep '^KERNEL_DIR=' "$S8/etc/ndtwin-lab.conf")"
# A file the helper would not use (group/other-writable): nothing of it is carried over.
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
$ME ALL=(root) NOPASSWD: /usr/bin/ovs-vsctl" "$(grep -v -e '^#' -e '^RC=' -e '^note:' <<<"$pr")"
guide_default="$(awk '/^cat > "\$tmp" <<EOF$/{f=1; next} f && /^EOF$/{exit} f' "$GUIDE")"
check "🔴 the guide's default rule file is what the installer writes without P4" \
      "$(grep -v -e '^#' -e '^RC=' -e '^note:' <<<"$pr" | sed "s/^$ME /\$USER /")" "$guide_default"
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
check "🔴 the helper, the power helper and the grants are gone; the config and every keep file stay" \
      "./etc/ndtwin-lab.conf ./etc/sudoers.d/ndtwin-lab.keep.1 ./etc/sudoers.d/ndtwin-lab.keep.2 " "$(files_in "$S1")"
check "  each keep file with the bytes it was made with" "$keep1_sha $keep2_sha" \
      "$(sha256sum < "$S1/etc/sudoers.d/ndtwin-lab.keep.1") $(sha256sum < "$S1/etc/sudoers.d/ndtwin-lab.keep.2")"
check "  and it says where the earlier files are"  yes "$(grep -qE '/etc/sudoers.d/ndtwin-lab.keep.2 +kept \(never removed\)' <<<"$out" && echo yes || echo no)"
out="$(run_inst "$S1" -- --uninstall --purge)"
check "--purge removes the config file the installer wrote, and still keeps the keep files" \
      "./etc/sudoers.d/ndtwin-lab.keep.1 ./etc/sudoers.d/ndtwin-lab.keep.2 " "$(files_in "$S1")"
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
echo "12. keeping a replaced file: every one is kept, nothing kept is ever written over"
# (K4) a hand-written grants file with the OVS power and link-fault lines, then a plain run.
S12="$(new_stage)"; mkdir -p "$S12/etc/sudoers.d"
{ printf '%s ALL=(root) NOPASSWD: /usr/local/sbin/ndtwin-lab\n' "$ME"
  printf '%s ALL=(root) NOPASSWD: /usr/bin/ovs-vsctl\n' "$ME"
  printf '%s ALL=(root) NOPASSWD: /usr/sbin/ifconfig s[0-9]*-eth[0-9]* up\n' "$ME"
  printf '%s ALL=(root) NOPASSWD: /usr/sbin/tc qdisc show dev s[0-9]*-eth[0-9]*\n' "$ME"; } > "$S12/etc/sudoers.d/ndtwin-lab"
hand="$(sha256sum < "$S12/etc/sudoers.d/ndtwin-lab")"
out="$(run_inst "$S12" -- --no-p4-power)"
check "🔴 a hand-written grants file: the count of its rule lines the new file lacks is said" yes \
      "$(has "the earlier /etc/sudoers.d/ndtwin-lab had 2 rule line(s) that the new one does not have; they are kept in /etc/sudoers.d/ndtwin-lab.keep.1" "$out")"
check "  and none of its rule text is echoed"       no "$(has "ifconfig" "$out")"
check "🔴 K4 the hand-written file is kept as keep.1" "$hand" "$(sha256sum < "$S12/etc/sudoers.d/ndtwin-lab.keep.1" 2>/dev/null)"
# (K5) a changing run: keep.2 = the installer's earlier file; keep.1 still H1.
inst1="$(sha256sum < "$S12/etc/sudoers.d/ndtwin-lab")"
out="$(run_inst "$S12" -- --no-p4-power --ovs-power)"
check "K5 a changing run keeps the installer's earlier file as keep.2" "$inst1" "$(sha256sum < "$S12/etc/sudoers.d/ndtwin-lab.keep.2" 2>/dev/null)"
check "  and keep.1 is still the hand-written file" "$hand" "$(sha256sum < "$S12/etc/sudoers.d/ndtwin-lab.keep.1" 2>/dev/null)"
# (K6) H2 written by hand, then a run: kept as a new keep file, no refusal, the earlier ones untouched.
rm -f "$S12/etc/sudoers.d/ndtwin-lab"; printf '%s ALL=(root) NOPASSWD: /usr/local/sbin/ndtwin-lab\n' "$ME" > "$S12/etc/sudoers.d/ndtwin-lab"
hand2="$(sha256sum < "$S12/etc/sudoers.d/ndtwin-lab")"
out="$(run_inst "$S12" -- --no-p4-power)"
check "🔴 K6 a second hand-written file is kept too, with no refusal" "0 $hand2 no" \
      "$(rc_of "$out") $(sha256sum < "$S12/etc/sudoers.d/ndtwin-lab.keep.3" 2>/dev/null) $(has "refusing" "$out")"
check "  and keep.1 and keep.2 are as they were"    "$hand $inst1" \
      "$(sha256sum < "$S12/etc/sudoers.d/ndtwin-lab.keep.1") $(sha256sum < "$S12/etc/sudoers.d/ndtwin-lab.keep.2")"
# (K17) uninstall lists every keep file and removes none; a name the installer's naming does not
# make is the user's, and is listed as left as it is.
printf 'a file of the user\n' > "$S12/etc/sudoers.d/ndtwin-lab.keep.mine"
out="$(run_inst "$S12" -- --uninstall)"
check "K17 an uninstall lists every keep file as kept" "3" \
      "$(grep -cE '/etc/sudoers.d/ndtwin-lab.keep.[123] +kept \(never removed\)' <<<"$out")"
check "🔴 a user's ndtwin-lab.keep.mine is listed as left as it is, not as the installer's" "yes no" \
      "$(grep -qE '/etc/sudoers.d/ndtwin-lab.keep.mine +left as it is' <<<"$out" && echo yes || echo no) $(grep -qE 'keep.mine +kept' <<<"$out" && echo yes || echo no)"
check "  and it is still there"                    "a file of the user" "$(cat "$S12/etc/sudoers.d/ndtwin-lab.keep.mine")"
# A numeric keep name the installer did not necessarily make: the same plain label, claiming nothing.
printf 'a file of the user\n' > "$S12/etc/sudoers.d/ndtwin-lab.keep.9"
out="$(run_inst "$S12" -- --uninstall)"
check "🔴 a numeric keep name is labelled kept, never as a file this installer replaced" "yes no" \
      "$(grep -qE '/etc/sudoers.d/ndtwin-lab.keep.9 +kept \(never removed\)$' <<<"$out" && echo yes || echo no) $(has "replaced" "$out")"
check "  and they are all still there"              "$hand $inst1 $hand2" \
      "$(sha256sum < "$S12/etc/sudoers.d/ndtwin-lab.keep.1") $(sha256sum < "$S12/etc/sudoers.d/ndtwin-lab.keep.2") $(sha256sum < "$S12/etc/sudoers.d/ndtwin-lab.keep.3")"
# (K7) a user's own file already at keep.1: left byte for byte, the replaced file goes to keep.2.
S12e="$(new_stage)"; run_inst "$S12e" -- --no-p4-power >/dev/null
printf 'a file of the user\n' > "$S12e/etc/sudoers.d/ndtwin-lab.keep.1"; usr="$(sha256sum < "$S12e/etc/sudoers.d/ndtwin-lab.keep.1")"
prev="$(sha256sum < "$S12e/etc/sudoers.d/ndtwin-lab")"
run_inst "$S12e" -- --no-p4-power --ovs-power >/dev/null
check "🔴 K7 a user's file at keep.1 is left byte for byte" "$usr" "$(sha256sum < "$S12e/etc/sudoers.d/ndtwin-lab.keep.1")"
check "  and the replaced file is in keep.2"        "$prev" "$(sha256sum < "$S12e/etc/sudoers.d/ndtwin-lab.keep.2" 2>/dev/null)"
# (K8) a symbolic link at keep.1, pointing at a regular file: still a link, its target unchanged.
S12f="$(new_stage)"; run_inst "$S12f" -- --no-p4-power >/dev/null
printf 'what the link points at\n' > "$T/k8-target"; k8="$(sha256sum < "$T/k8-target")"
ln -s "$T/k8-target" "$S12f/etc/sudoers.d/ndtwin-lab.keep.1"
prev="$(sha256sum < "$S12f/etc/sudoers.d/ndtwin-lab")"
run_inst "$S12f" -- --no-p4-power --ovs-power >/dev/null
check "🔴 K8 a link at keep.1 stays a link, its target unchanged" "yes $k8" \
      "$([[ -L "$S12f/etc/sudoers.d/ndtwin-lab.keep.1" ]] && echo yes || echo no) $(sha256sum < "$T/k8-target")"
check "  and the replaced file is in keep.2"        "$prev" "$(sha256sum < "$S12f/etc/sudoers.d/ndtwin-lab.keep.2" 2>/dev/null)"
# (K9) a directory at keep.1: untouched and empty; keep.2 used.
S12g="$(new_stage)"; run_inst "$S12g" -- --no-p4-power >/dev/null; mkdir "$S12g/etc/sudoers.d/ndtwin-lab.keep.1"
prev="$(sha256sum < "$S12g/etc/sudoers.d/ndtwin-lab")"
run_inst "$S12g" -- --no-p4-power --ovs-power >/dev/null
check "K9 a directory at keep.1 is left empty, and keep.2 is used" "yes  $prev" \
      "$([[ -d "$S12g/etc/sudoers.d/ndtwin-lab.keep.1" ]] && echo yes || echo no) $(ls -A "$S12g/etc/sudoers.d/ndtwin-lab.keep.1") $(sha256sum < "$S12g/etc/sudoers.d/ndtwin-lab.keep.2" 2>/dev/null)"
# (K10) A, B, A, B: a copy already kept is not made twice.
S12h="$(new_stage)"
for opts in "--no-p4-power" "--no-p4-power --ovs-power" "--no-p4-power" "--no-p4-power --ovs-power"; do
    # shellcheck disable=SC2086
    run_inst "$S12h" -- $opts >/dev/null
done
check "🔴 K10 going back and forth between two option sets keeps exactly two copies" \
      "./etc/sudoers.d/ndtwin-lab.keep.1 ./etc/sudoers.d/ndtwin-lab.keep.2 " "$(keeps_in "$S12h")"
# (K11) the installer's file with a rule line added by hand, header kept; then two changing runs.
S12i="$(new_stage)"; run_inst "$S12i" -- --no-p4-power >/dev/null
cp "$S12i/etc/sudoers.d/ndtwin-lab" "$T/k11"; rm -f "$S12i/etc/sudoers.d/ndtwin-lab"
{ cat "$T/k11"; printf '%s ALL=(root) NOPASSWD: /usr/bin/true\n' "$ME"; } > "$S12i/etc/sudoers.d/ndtwin-lab"
edited="$(sha256sum < "$S12i/etc/sudoers.d/ndtwin-lab")"
run_inst "$S12i" -- --no-p4-power --ovs-power >/dev/null
run_inst "$S12i" -- --no-p4-power --link-faults >/dev/null
check "🔴 K11 a hand edit under the installer's header is still kept after two changing runs" yes \
      "$(for k in "$S12i"/etc/sudoers.d/ndtwin-lab.keep.*; do [[ "$(sha256sum < "$k")" == "$edited" ]] && echo yes; done | head -n 1)"
# (K12) the config file the same: H1, a changing run, H2.
S12c="$(new_stage)"
printf 'KERNEL_DIR=%s\nSIM_DIR=/opt/hand-sim\n' "$CK" > "$S12c/etc/ndtwin-lab.conf"; chmod 644 "$S12c/etc/ndtwin-lab.conf"
chand="$(sha256sum < "$S12c/etc/ndtwin-lab.conf")"
run_inst "$S12c" -- --no-p4-power >/dev/null
cinst="$(sha256sum < "$S12c/etc/ndtwin-lab.conf")"
run_inst "$S12c" -- --no-p4-power --ntg-dir /srv/ntg2 >/dev/null
printf 'KERNEL_DIR=%s\nSIM_DIR=/opt/hand-sim-2\n' "$CK" > "$S12c/etc/ndtwin-lab.conf"; chmod 644 "$S12c/etc/ndtwin-lab.conf"
chand2="$(sha256sum < "$S12c/etc/ndtwin-lab.conf")"
out="$(run_inst "$S12c" -- --no-p4-power)"
check "K12 the config file: H1, the installer's earlier file and H2 are each kept" "0 $chand $cinst $chand2" \
      "$(rc_of "$out") $(sha256sum < "$S12c/etc/ndtwin-lab.conf.keep.1" 2>/dev/null) $(sha256sum < "$S12c/etc/ndtwin-lab.conf.keep.2" 2>/dev/null) $(sha256sum < "$S12c/etc/ndtwin-lab.conf.keep.3" 2>/dev/null)"
# (K13) a grants file that cannot be read is refused before anything is written.
S12k="$(new_stage)"; run_inst "$S12k" -- --no-p4-power >/dev/null; chmod 000 "$S12k/etc/sudoers.d/ndtwin-lab"
before="$(files_in "$S12k")"
out="$(run_inst "$S12k" -- --no-p4-power --ovs-power)"
check "🔴 K13 an unreadable grants file is refused, nothing written" "1 yes" \
      "$(rc_of "$out") $(has "cannot read /etc/sudoers.d/ndtwin-lab; nothing was written" "$out")"
check "  and every file is as it was"               "$before" "$(files_in "$S12k")"
check "🔴 and it says how to fix it"               yes "$(has "Make it readable by the account that runs this, or move it away, then run this again" "$out")"
chmod 600 "$S12k/etc/sudoers.d/ndtwin-lab"
# A file the installer wrote for another account: the count, and the keep file it is in.
S12b="$(new_stage)"; mkdir -p "$S12b/etc/sudoers.d"
{ printf '# /etc/sudoers.d/ndtwin-lab -- written by tools/test_workflow/ndtwin-lab-install; run it again instead of editing this file\n'
  printf 'someoneelse ALL=(root) NOPASSWD: /usr/local/sbin/ndtwin-lab\n'
  printf 'someoneelse ALL=(root) NOPASSWD: /usr/bin/ovs-vsctl\n'; } > "$S12b/etc/sudoers.d/ndtwin-lab"
out="$(run_inst "$S12b" -- --no-p4-power)"
check "🔴 a file written for another account: the count is said, and the keep file named" yes \
      "$(has "had 2 rule line(s) that the new one does not have; they are kept in /etc/sudoers.d/ndtwin-lab.keep.1" "$out")"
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
# P16, real ownership (no stand-in): a program in this suite's own directory is not named, and the
# first object the walk refuses is /tmp itself (1777).
mkdir -p "$T/userbin"; printf '#!/bin/sh\n' > "$T/userbin/ovs-vsctl"; chmod 755 "$T/userbin/ovs-vsctl"
out="$(run_inst "$(new_stage)" PATH="$BIN:$T/userbin" -- --print-sudoers --user "$ME")"
check "🔴 a user-writable ovs-vsctl on PATH is not named; the guide's path is" yes "$(has "$ME ALL=(root) NOPASSWD: /usr/bin/ovs-vsctl" "$out")"
check "  and it says why"                          yes "$(has "note: $T/userbin/ovs-vsctl (where ovs-vsctl was found) is not a path only root can change (/tmp can be written by group or others), so the grants name /usr/bin/ovs-vsctl" "$out")"
if [[ -x /sbin/tc && -L /sbin ]] && [[ "$(stat -L -c %u /sbin/tc)" == 0 ]]; then
    out="$(run_inst "$(new_stage)" PATH="$BIN:/sbin" -- --print-sudoers --user "$ME" --link-faults)"
    check "P16 a root-owned tc found through a linked directory is named as found" yes "$(has "NOPASSWD: /sbin/tc qdisc show" "$out")"
    check "  and the note says what it resolves to"  yes "$(has "note: /sbin/tc (where tc was found) resolves to $(readlink -f /sbin/tc); the grants name /sbin/tc" "$out")"
else
    echo "  note     /sbin is not a link to a root-owned tc here: P16's linked-directory control is not exercised"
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
echo "14. which path a grant names (a fixture tree that a stat stand-in reports as root's)"
R="$T/rootfs"
mkdir -p "$R/bin" "$R/bin2" "$R/alt" "$R/real" "$R/bin3" "$R/real/sbinx" "$R/bin5" "$R/alt5" "$R/gw" "$R/bin7" \
         "$R/bin10" "$R/bin15" "$R/st*ar" "$T/userbin2"
for f in "$R/bin/ovs-vsctl" "$R/real/ovs-vsctl" "$R/real/multicall" "$R/real/sbinx/ovs-vsctl" "$R/gw/ovs-vsctl" \
         "$R/bin7/ovs-vsctl" "$R/real/ifconfig" "$R/real/tc" "$R/st*ar/ovs-vsctl"; do printf '#!/bin/sh\n' > "$f"; done
ln -s "$R/alt/ovs-vsctl" "$R/bin2/ovs-vsctl"; ln -s "$R/real/ovs-vsctl" "$R/alt/ovs-vsctl"
ln -s ../real/multicall "$R/bin3/ovs-vsctl"
ln -s real/sbinx "$R/lbin"
ln -s "$R/alt5/ovs-vsctl" "$R/bin5/ovs-vsctl"; ln -s "$R/real/ovs-vsctl" "$R/alt5/ovs-vsctl"
printf '#!/bin/sh\n' > "$T/userfile"; ln -s "$T/userfile" "$R/bin10/ovs-vsctl"
ln -s /usr/bin/true "$T/userbin2/ovs-vsctl"
ln -s ../real/ifconfig "$R/bin15/ifconfig"; ln -s ../real/tc "$R/bin15/tc"
chmod -R u=rwX,go=rX "$R"; chmod 775 "$R/alt5" "$R/gw"; chmod 775 "$R/bin7/ovs-vsctl"
# The user's directories are 0755, so only the owner test refuses them (P8, P9).
chmod 755 "$T/userbin" "$T/userbin2"
FAKE=(STAT_FAKE_ROOT_EXACT="/tmp:$T" STAT_FAKE_ROOT_UNDER="$R")
pr() { local dirs="$1"; shift; run_inst "$(new_stage)" PATH="$STATBIN:$BIN${dirs:+:$dirs}" "${FAKE[@]}" "$@" -- --print-sudoers --user "$ME" --no-p4-power; }
rule_lines() { grep "NOPASSWD:" <<<"$1"; }
ovs_rule() { grep -m1 "NOPASSWD: .*ovs-vsctl" <<<"$1" | sed 's/.*NOPASSWD: //'; }
out="$(pr "$R/bin")"
check "P1 a regular file in a root-only directory is named as found" "$R/bin/ovs-vsctl" "$(ovs_rule "$out")"
check "  with no note"                             no "$(has "note:" "$out")"
check "  P0"                                       yes "$(names_ok "$(rule_lines "$out")")"
out="$(pr "$R/bin2")"
check "P2 a two-hop link to a same-named program is named as found" "$R/bin2/ovs-vsctl" "$(ovs_rule "$out")"
check "  and the note says what it resolves to"    yes "$(has "note: $R/bin2/ovs-vsctl (where ovs-vsctl was found) resolves to $R/real/ovs-vsctl; the grants name $R/bin2/ovs-vsctl" "$out")"
out="$(pr "$R/bin3")"
check "🔴 P3 a link to a differently named program is named as found, never as that program" "$R/bin3/ovs-vsctl no" \
      "$(ovs_rule "$out") $(has multicall "$(rule_lines "$out")")"
check "  P0"                                       yes "$(names_ok "$(rule_lines "$out")")"
out="$(pr "$R/lbin")"
check "P4 found through a linked directory: named as found" "$R/lbin/ovs-vsctl" "$(ovs_rule "$out")"
out="$(pr "$R/bin5")"
check "🔴 P5 a middle link in a group-writable directory: the guide's path" "/usr/bin/ovs-vsctl" "$(ovs_rule "$out")"
check "  and the note names that directory"         yes "$(has "($R/alt5 can be written by group or others)" "$out")"
out="$(pr "$R/gw")"
check "🔴 P6 a group-writable root-owned directory on PATH: the guide's path" "/usr/bin/ovs-vsctl" "$(ovs_rule "$out")"
check "  and the note names it"                     yes "$(has "($R/gw can be written by group or others)" "$out")"
out="$(pr "$R/bin7")"
check "P7 a group-writable program: the guide's path, the note names the file" "/usr/bin/ovs-vsctl yes" \
      "$(ovs_rule "$out") $(has "($R/bin7/ovs-vsctl can be written by group or others)" "$out")"
out="$(pr "$T/userbin")"
check "🔴 P8 a directory another user owns: the guide's path" "/usr/bin/ovs-vsctl" "$(ovs_rule "$out")"
check "  and the note says it is not owned by root" yes "$(has "($T/userbin is not owned by root)" "$out")"
out="$(pr "$T/userbin2")"
check "P9 a link in a user's directory to a root-owned program: the guide's path" "/usr/bin/ovs-vsctl no no" \
      "$(ovs_rule "$out") $(has "$T/userbin2" "$(rule_lines "$out")") $(has "/true" "$(rule_lines "$out")")"
check "  and the note names the link"               yes "$(has "note: $T/userbin2/ovs-vsctl (where ovs-vsctl was found)" "$out")"
out="$(pr "$R/bin10")"
check "P10 a root-only link to a user-owned file: the guide's path, the note names the file" "/usr/bin/ovs-vsctl yes" \
      "$(ovs_rule "$out") $(has "($T/userfile is not owned by root)" "$out")"
out="$(pr "")"
check "P11 not on the PATH: the guide's path, and the note says so" "/usr/bin/ovs-vsctl yes" \
      "$(ovs_rule "$out") $(has "note: ovs-vsctl was not found on the PATH; the grants name /usr/bin/ovs-vsctl, and work once it is installed there" "$out")"
out="$(pr "" STAT_FAKE_WRITABLE=/usr/bin)"
check "🔴 P12 not on the PATH and the guide's directory not root's alone: refused" "1 yes" \
      "$(rc_of "$out") $(has "refusing to grant ovs-vsctl: /usr/bin/ovs-vsctl, the path the user guide shows, is not a path only root can change (/usr/bin can be written by group or others); nothing was written" "$out")"
check "🔴 and it names the fix for the directory that failed, without offering an install that cannot help" "yes no" \
      "$(has "Make /usr/bin owned by root and not writable by group or others (chown root /usr/bin; chmod go-w /usr/bin), then run this again" "$out") $(has "or install ovs-vsctl" "$out")"
# The file at the guide's path is what failed: installing the program there can change the result.
if [[ -e /usr/bin/ovs-vsctl ]]; then
    out="$(pr "" STAT_FAKE_NOTROOT=/usr/bin/ovs-vsctl)"
    check "🔴 not on the PATH and the file at the guide's path not root's: refused, and an install there is offered" "1 yes" \
          "$(rc_of "$out") $(has "Make /usr/bin/ovs-vsctl owned by root and not writable by group or others (chown root /usr/bin/ovs-vsctl; chmod go-w /usr/bin/ovs-vsctl), or install ovs-vsctl at /usr/bin/ovs-vsctl, then run this again" "$out")"
else
    echo "  skipped  the file at the guide's path: this machine has no /usr/bin/ovs-vsctl for the stand-in to answer for"
fi
S14="$(new_stage)"
out="$(run_inst "$S14" PATH="$STATBIN:$BIN" "${FAKE[@]}" STAT_FAKE_WRITABLE=/usr/bin -- --no-p4-power)"
check "  and an install run writes nothing"         "1 " "$(rc_of "$out") $(files_in "$S14")"
out="$(pr "$R/st*ar")"
check "P13 a found path sudo would read specially: the guide's path, and the note says why" "/usr/bin/ovs-vsctl yes" \
      "$(ovs_rule "$out") $(has "cannot be written in a grant (it is relative, or has a character sudo reads specially)" "$out")"
S14b="$(new_stage)"
out="$(run_inst "$S14b" PATH="$STATBIN:$BIN" "${FAKE[@]}" STAT_FAKE_GWRITABLE=/usr/local/sbin -- --no-p4-power)"
check "🔴 P14 a group-writable /usr/local/sbin: a warning that says what it allows and the fix, and the install completes" "0 yes yes" \
      "$(rc_of "$out") $(has "ndtwin-lab-install: warning: /usr/local/sbin can be written by group or others (mode 775), so /usr/local/sbin/ndtwin-lab is not a path only root can change: a member of the group that owns /usr/local/sbin can replace /usr/local/sbin/ndtwin-lab, which the grants run as root. Fix it with: chown root /usr/local/sbin; chmod go-w /usr/local/sbin. This warning alone does not stop the install." "$out") $([[ -f "$S14b/etc/sudoers.d/ndtwin-lab" && -f "$S14b/usr/local/sbin/ndtwin-lab" ]] && echo yes || echo no)"
check "  and nothing says it refused"               no "$(has "refusing" "$out")"
check "🔴 the warning does not say it is installing anyway" no "$(has "Installing anyway" "$out")"
# A warning followed by a refusal that stops the run: the text printed first is still true.
S14g="$(new_stage)"; mkdir -p "$S14g/etc/sudoers.d"; ln -s "$T/linked-file" "$S14g/etc/sudoers.d/ndtwin-lab"
out="$(run_inst "$S14g" PATH="$STATBIN:$BIN" "${FAKE[@]}" STAT_FAKE_GWRITABLE=/usr/local/sbin -- --no-p4-power)"
check "🔴 a warning, then a refusal: rc 1, the warning does not claim an install, nothing written" "1 yes yes no " \
      "$(rc_of "$out") $(has "Fix it with: chown root /usr/local/sbin; chmod go-w /usr/local/sbin. This warning alone does not stop the install." "$out") $(has "refusing: /etc/sudoers.d/ndtwin-lab is a symbolic link" "$out") $(has "Installing anyway" "$out") $(files_in "$S14g" | sed 's|\./etc/sudoers.d/ndtwin-lab ||')"
S14c="$(new_stage)"
out="$(run_inst "$S14c" PATH="$STATBIN:$BIN" "${FAKE[@]}" STAT_FAKE_WRITABLE=/usr/local/sbin -- --no-p4-power)"
check "P14b an other-writable /usr/local/sbin: the warning says any user, and the install completes" "0 yes yes" \
      "$(rc_of "$out") $(has "(mode 777), so /usr/local/sbin/ndtwin-lab is not a path only root can change: any user can replace /usr/local/sbin/ndtwin-lab" "$out") $([[ -f "$S14c/etc/sudoers.d/ndtwin-lab" ]] && echo yes || echo no)"
out="$(pr "" STAT_FAKE_GWRITABLE=/usr/local/sbin)"
check "  --print-sudoers warns the same, and prints the grants" "0 yes yes" \
      "$(rc_of "$out") $(has "a member of the group that owns /usr/local/sbin can replace /usr/local/sbin/ndtwin-lab, which the grants run as root. Fix it with: chown root /usr/local/sbin; chmod go-w /usr/local/sbin. The grants are printed anyway." "$out") $(has "/usr/bin/ovs-vsctl" "$(rule_lines "$out")")"
S14d="$(new_stage)"
out="$(run_inst "$S14d" PATH="$STATBIN:$BIN" "${FAKE[@]}" STAT_FAKE_GWRITABLE=/usr/local -- --no-p4-power)"
check "🔴 P14c a group-writable /usr/local: a warning naming /usr/local, and the install completes" "0 yes no yes" \
      "$(rc_of "$out") $(has "ndtwin-lab-install: warning: /usr/local can be written by group or others (mode 775), so /usr/local/sbin/ndtwin-lab is not a path only root can change: a member of the group that owns /usr/local can replace /usr/local/sbin/ndtwin-lab, which the grants run as root. Fix it with: chown root /usr/local; chmod go-w /usr/local. This warning alone does not stop the install." "$out") $(has "warning: /usr/local/sbin can be written" "$out") $([[ -f "$S14d/etc/sudoers.d/ndtwin-lab" ]] && echo yes || echo no)"
S14e="$(new_stage)"
out="$(run_inst "$S14e" PATH="$STATBIN:$BIN" "${FAKE[@]}" STAT_FAKE_GWRITABLE=/usr/local:/usr/local/sbin -- --no-p4-power)"
check "  both writable: one warning for each, and the install completes" "0 2" \
      "$(rc_of "$out") $(grep -c '^ndtwin-lab-install: warning: /usr/local[a-z/]* can be written by group or others' <<<"$out")"
S14f="$(new_stage)"
out="$(run_inst "$S14f" PATH="$STATBIN:$BIN" "${FAKE[@]}" STAT_FAKE_NOTROOT=/usr/local/sbin -- --no-p4-power)"
check "🔴 P14d a directory on the helper's path owned by another account: refused, nothing written" "1 yes no " \
      "$(rc_of "$out") $(has "refusing: /usr/local/sbin/ndtwin-lab would not be a path only root can change (/usr/local/sbin is not owned by root); nothing was written. Make /usr/local/sbin owned by root and not writable by group or others (chown root /usr/local/sbin; chmod go-w /usr/local/sbin), then run this again" "$out") $(has "warning:" "$out") $(files_in "$S14f")"
out="$(run_inst "$(new_stage)" PATH="$STATBIN:$BIN:$R/bin:$R/bin15" "${FAKE[@]}" -- --print-sudoers --user "$ME" --no-p4-power --ovs-power --link-faults)"
check "P15 ifconfig and tc found at links are named as found, in every command" "3 5" \
      "$(rule_lines "$out" | grep -o "$R/bin15/ifconfig" | wc -l | tr -d ' ') $(rule_lines "$out" | grep -o "$R/bin15/tc" | wc -l | tr -d ' ')"
check "  P0"                                       yes "$(names_ok "$(rule_lines "$out")")"

# ==============================================================================================
echo "15. refusals and help name a fix, and the help carries no not-verified note"
NOVISUDO="$T/bin-novisudo"; mkdir -p "$NOVISUDO"
for f in "$BIN"/*; do [[ "${f##*/}" == visudo ]] || ln -s "$(readlink -f "$f")" "$NOVISUDO/${f##*/}"; done
S15="$(new_stage)"
out="$(run_inst "$S15" PATH="$NOVISUDO" -- --no-p4-power)"
check "🔴 no visudo: refused, nothing written, and it says what to install" "1  yes" \
      "$(rc_of "$out") $(files_in "$S15") $(has "visudo was not found on the PATH sudo gives the installer, so the grants cannot be checked; nothing was written. Install the sudo package, which provides visudo, then run this again" "$out")"
out="$(run_inst "$(new_stage)" -- --help)"
check "🔴 the help says --print-sudoers without sudo reads your own PATH, and carries no not-verified note" "2 yes no" \
      "$(rc_of "$out") $(has "--print-sudoers run without sudo looks programs up on your own PATH, so its paths can differ" "$out") $(has "Not yet verified" "$out")"

# ==============================================================================================
echo "16. an option value with a control character is refused, naming the option, before anything is written"
# [Co-developed with claude code -- Adam]
for opt in --user --ntg-py --ntg-dir --energy-dir --sim-dir; do
    S16="$(new_stage)"
    out="$(run_inst "$S16" -- "$opt" $'/a\nKERNEL_DIR=/other' --no-p4-power)"
    check "🔴 $opt with a newline in its value: refused, naming the option, nothing written, the value not echoed" "1 yes no " \
          "$(rc_of "$out") $(has "refusing $opt: its value has a control character (a byte below 0x20, or 0x7f), which would start another line in the file it is written to; nothing was written" "$out") $(has "KERNEL_DIR=/other" "$out") $(files_in "$S16")"
done
S16="$(new_stage)"
out="$(run_inst "$S16" -- --ntg-dir $'/a\x7fb' --no-p4-power)"
check "🔴 a DEL (0x7f) in a value is refused as well" "1 yes " \
      "$(rc_of "$out") $(has "refusing --ntg-dir: its value has a control character" "$out") $(files_in "$S16")"
out="$(run_inst "$(new_stage)" -- --ntg-dir $'/a\t' --no-p4-power)"
check "🔴 a tab at the end of a value is refused" "1 yes" "$(rc_of "$out") $(has "refusing --ntg-dir: its value has a control character" "$out")"
out="$(run_inst "$(new_stage)" -- --print-sudoers --user $'x\ny' --no-p4-power)"
check "🔴 --print-sudoers refuses it too, and prints no grant" "1 yes no" \
      "$(rc_of "$out") $(has "refusing --user: its value has a control character" "$out") $(has "NOPASSWD" "$out")"
out="$(run_inst "$(new_stage)" -- --ntg-dir "/an ordinary path" --no-p4-power)"
check "  an ordinary value with a space is not refused for that" "no" "$(has "control character" "$out")"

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
