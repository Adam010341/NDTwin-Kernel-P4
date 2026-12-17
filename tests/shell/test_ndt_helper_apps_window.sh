#!/usr/bin/env bash
#
# FIXED-ISSUES G-14: the two apps the LAB HELPER starts had no window, ever -- and the check that was
# supposed to notice looked in the wrong tree.
#
# [Co-developed with claude code -- Adam]
#
# Measured live 2026-09-07 (P4 4 hosts, 1/1):
#
#     ndt apps start sim     ok sim started (tmux: sim, pid(s) 1169930 1169932)
#     ndt apps stop sim      sim: no pidfile and no live process -- no window, so no rule
#                            can be dated -- tally all zeros
#     ndt apps orphans       rc 0, "(no app had a datable window in this run)"
#     ndt status --check     residue none -- ... (asked, not assumed)
#
# Nothing was asked. Four separate things had to be true at once for that to print:
#
#   1. `app_start` for energy|sim goes through `sudo ndtwin-lab <name>-start`, which starts the
#      program as root inside tmux, and NEVER wrote .test_run/pids/app_<name>.pid. The other
#      three apps get one from app_spawn.
#   2. `app_started_at` read only that pidfile. A live process it could have asked `ps -o
#      etimes=` was not consulted, so a sim that had been up for twelve seconds had no window.
#   3. the discriminator that keeps a never-started app from being reported as "could not
#      check" reads a LOG -- and it read $REPO's, while the helper writes sim's to
#      $KERNEL_DIR/.test_run/logs/app_sim.log with KERNEL_DIR defaulting to the main checkout
#      (ndtwin-lab:98,301). In a worktree that file is always absent, so the answer was always
#      "no sign it ever ran here". The 04:42 log is in the main checkout to this day.
#   4. energy has no disk log at all -- the helper gives it no `script -f` -- so for energy the
#      question has no channel on any machine, and "no sign it ever ran here" was a claim
#      nobody had checked.
#
# The fix is in the counter, not the helper -- `ndt` writes the pidfile, falls back to the live
# process, and resolves the helper's KERNEL_DIR READ-ONLY by the helper's own rule.
# /usr/local/sbin/ndtwin-lab, sudoers and tools/test_workflow/ndtwin-lab are not touched by this
# branch.
#
# 🔴 THE SUITE MUST NOT DEPEND ON THE MACHINE IT RUNS ON, in both directions:
#   * LAB_CONF is redirected into a temp dir, so nothing reads /etc and no fixture needs root;
#   * where a case is about the helper's real default it is compared against the helper's own
#     SOURCE TEXT, not against a string copied into this file -- a copy that drifts silently is
#     the defect this whole area is about;
#   * fixtures are `( exec -a "/nonexistent/NDT-TEST-FIXTURE/..." sleep N )&`, so /proc is a
#     real witness and a leaked one cannot be mistaken for an app;
#   * `sudo` and `lab_session` are replaced by shell functions: nothing here reaches the real
#     ndtwin-lab, asks for root, or touches a claimed lab.
#
# Run:  bash tests/shell/test_ndt_helper_apps_window.sh
# Env:  NDT_UNDER_TEST=<path>   (the mutation gate points this at a copy)
set -uo pipefail

export NO_COLOR=1
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NDT="${NDT_UNDER_TEST:-$HERE/../../tools/test_workflow/ndt}"
[[ -r "$NDT" ]] || { echo "no ndt at $NDT"; exit 2; }
for sib in ports.sh sudo_surface.sh; do
    [[ -r "$(dirname "$NDT")/$sib" ]] || { echo "ndt needs $sib beside it; not at $(dirname "$NDT")/$sib"; exit 2; }
done
# The helper is the AUTHORITY for group 1 and is read, never run and never written.
HELPER="$HERE/../../tools/test_workflow/ndtwin-lab"
[[ -r "$HELPER" ]] || { echo "no ndtwin-lab at $HELPER"; exit 2; }

# [Co-developed with claude code -- Adam] The reaper cleanup() uses is shared with
# test_ndt_apps_liveness.sh, and so are its checks (reap_own_children_selftest, section 10).
source "${REAP_OWN_CHILDREN_LIB_UNDER_TEST:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib_reap_own_children.sh}" \
    || { echo "no tests/shell/lib_reap_own_children.sh beside this suite"; exit 2; }
[[ -z "${REAP_OWN_CHILDREN_LIB_UNDER_TEST:-}" ]] \
    || echo "  note     REAP_OWN_CHILDREN_LIB_UNDER_TEST is set: this run uses $REAP_OWN_CHILDREN_LIB_UNDER_TEST, not the lib beside the suite" >&2

PASS=0; FAIL=0
t_ok()  { PASS=$((PASS+1)); printf '  ok       %s\n' "$1"; }
t_bad() { FAIL=$((FAIL+1)); printf '  FAILED   %s\n             %s\n' "$1" "$2"; }
check() { [[ "$2" == "$3" ]] && t_ok "$1" || t_bad "$1" "expected: [$2]  actual: [$3]"; }
has()   { grep -qF -- "$2" <<<"$3" && t_ok "$1" || t_bad "$1" "no match for '$2'"; }
hasnt() { grep -qF -- "$2" <<<"$3" && t_bad "$1" "unexpected '$2' in the output" || t_ok "$1"; }
section() { printf '\n%s\n' "$1"; }
note()  { printf '  note     %s\n' "$1"; }

FIX="$(mktemp -d "${TMPDIR:-/tmp}/ndt-helper-window-XXXXXX")"
mkdir -p "$FIX/.test_run/pids" "$FIX/.test_run/logs" "$FIX/conf"
# The tree a config file could point at: it must contain the bridge script, because the helper
# refuses a KERNEL_DIR that does not (ndtwin-lab lab_config_parse) and a copy that accepted one
# the helper rejects would point `ndt` at a tree root is not running in.
mkdir -p "$FIX/othertree/p4_proxy/mininet" "$FIX/othertree/.test_run/logs"
: > "$FIX/othertree/p4_proxy/mininet/ntg_bmv2_topo.py"

FIXTURE_TTL=120
FIXTURE_REG="$FIX/fixtures"
: > "$FIXTURE_REG"
reap_fixtures() {
    local pid left=0
    while read -r pid; do
        [[ "$pid" =~ ^[0-9]+$ ]] || continue
        [[ "$(cat "/proc/$pid/comm" 2>/dev/null)" == sleep ]] || continue
        kill -KILL "$pid" 2>/dev/null
    done < "$FIXTURE_REG"
    sleep 0.3
    while read -r pid; do
        [[ "$pid" =~ ^[0-9]+$ ]] || continue
        [[ "$(cat "/proc/$pid/comm" 2>/dev/null)" == sleep ]] && left=$((left + 1))
    done < "$FIXTURE_REG"
    echo "$left"
}
# Group 10's parent is a bash script, not a `sleep`, so reap_fixtures cannot see it -- and it
# leads a process group of its own. Killed BY THE GROUP, and only after /proc confirms the
# process is this suite's fixture: a group id is a pid like any other and the number could have
# been recycled into a stranger. Never by name: no pkill, no pgrep.
reap_two_layer() {
    local left=0
    [[ "${TWO_PARENT:-}" =~ ^[0-9]+$ ]] || { echo 0; return 0; }
    # [Co-developed with claude code -- Adam] Or a child of this shell (2026-10-03): until it has
    # exec'd, the parent's argv is still this suite's own, and the argv test alone let it live.
    if [[ "$(tr '\0' ' ' 2>/dev/null < "/proc/$TWO_PARENT/cmdline")" == *"$FIX/twolayer"* ]] \
            || own_child "$TWO_PARENT"; then
        # [Co-developed with claude code -- Adam] By its group only if it leads one (2026-10-03), as
        # reap_own_children does: a parent caught before its exec is a child of this shell in the
        # suite's group, which is not its to kill.
        kill_group_if_leader "$TWO_PARENT"
        sleep 0.3
    fi
    [[ -d "/proc/$TWO_PARENT" ]] && left=$((left + 1))
    [[ "${TWO_CHILD:-}" =~ ^[0-9]+$ && -d "/proc/${TWO_CHILD:-x}" ]] && left=$((left + 1))
    echo "$left"
}
cleanup() {
    # [Co-developed with claude code -- Adam] First, so a second signal cannot cut the cleaning
    # short (2026-10-03): an INT or TERM arriving in here would run its trap, and the shell would
    # exit with the rest of this undone.
    # The price: a signal that lands while a run that was ending anyway cleans up is ignored,
    # and that run still ends 0 or 1, not 130 or 143.
    trap '' INT TERM
    [[ -f "$FIXTURE_REG" ]] && reap_fixtures >/dev/null
    declare -F reap_two_layer >/dev/null && reap_two_layer >/dev/null
    # And a two-layer parent TWO_PARENT does not name yet (see reap_own_children).
    reap_own_children
    rm -rf "$FIX"
    return 0
}
# [Co-developed with claude code -- Adam] A signal ENDS the run (2026-10-01), as in
# test_ndt_app_orphans.sh. The handler used to clean up and return, so on INT or TERM the suite
# went on running with its fixtures reaped and $FIX deleted. The EXIT trap does the cleaning on
# the way out; INT and TERM only end the run, 128+signal.
trap cleanup EXIT
# [Co-developed with claude code -- Adam] INT kills the shell with INT again rather than exiting
# 130 (2026-10-03), as in test_ndt_app_orphans.sh: the status is still 130, and a script that
# called this one stops too.
trap 'trap - INT; kill -INT $$' INT
trap 'exit 143' TERM

# Same construction as tests/shell/test_ndt_apps_liveness.sh: the pid really is the process
# wearing that argv, so /proc is the witness and nothing about identity is stubbed.
# [Co-developed with claude code -- Adam]
# 🔴 C10-8 (2026-09-12), and this suite is the one the finding was measured ON: its fixtures,
# running in whatever tree it was launched from, were counted as orphans by every OTHER checkout
# on the machine at 15:05:14. `ndt` now asks whether a scanned pid belongs to this checkout
# (proc_checkout), so a fixture that is meant to stand for THIS $REPO's app has to run in it --
# hence the cwd, which defaults to $FIX and is not scenery.
#
# [Co-developed with claude code -- Adam]
# 🔴 CALLED AS A PLAIN COMMAND, NEVER AS X="$(spawn_fixture ...)"; the pid is left in FIXTURE_PID
# (2026-09-28). Inside a command substitution the `exit 1` below left only that subshell: measured
# on 3368412d by tests/shell/mutate_fixture_spawn_helpers.sh, this suite then printed 28 FAILED
# lines under "Ran 150 checks, 21 failed". The premise is a check THIS shell counts, on success too,
# and a failure ends the run with its summary. The poll waits up to FIXTURE_ARGV_WAIT seconds: a
# slow exec on a loaded machine is not a defect in `ndt`.
FIXTURE_ARGV_WAIT=30
FIXTURE_PID=""
spawn_fixture() {
    # [Co-developed with claude code -- Adam] In this shell or not at all (2026-10-01): see
    # test_ndt_app_orphans.sh's spawn_fixture. A call from a subshell ends the run, loudly.
    [[ $BASHPID == "$$" ]] || { echo "  FAILED   ${FUNCNAME[0]} called outside this suite's own shell (BASHPID $BASHPID, suite $$): ending the run" >&2; kill -TERM "$$"; exit 1; }
    local want="$1" dir="${2:-$FIX}" pid deadline
    local -a argv=()
    FIXTURE_PID=""
    # From a command substitution of its own, so the fixture is never a job of this shell; the
    # redirections keep it off that substitution's pipe, which it would otherwise hold open. The
    # pid is registered inside the substitution, so a signal sent to this shell finds it in the
    # register; a group-wide one (Ctrl-C) still has a window (2026-10-01; test_ndt_app_orphans.sh's
    # spawn_fixture says both).
    pid="$( ( cd "$dir" && exec -a "$want" sleep "$FIXTURE_TTL" ) \
            >/dev/null 2>&1 </dev/null & echo "$!" >> "$FIXTURE_REG"; echo "$!" )"
    deadline=$(( SECONDS + FIXTURE_ARGV_WAIT ))
    while :; do
        argv=()
        mapfile -d '' -t argv 2>/dev/null < "/proc/$pid/cmdline" || true
        if [[ "${argv[0]:-}" == "$want" ]]; then
            check "fixture took argv0=$want" "$want" "${argv[0]}"
            FIXTURE_PID="$pid"
            return 0
        fi
        (( SECONDS < deadline )) || break
        sleep 0.1
    done
    check "fixture took argv0=$want" "$want" \
          "${argv[0]:-nothing readable} (pid $pid, after ${FIXTURE_ARGV_WAIT}s)"
    echo
    echo "Ran $((PASS+FAIL)) checks, $FAIL failed"
    exit 1
}
# Only sim gets a process fixture: every energy case below is about a channel that does not
# exist (its log) or a start that fails, and a fixture nothing reads would be scenery.
SIM_ARGV="/nonexistent/NDT-TEST-FIXTURE/simulation_platform_manager"

# --- the seam --------------------------------------------------------------------------------
# Everything that would describe THIS machine is an FX_ variable or a temp path. lab_kernel_dir,
# app_evidence_log, app_started_at, app_start, app_stop and residue_report all run for real.
#
# 🔴 LAB_CONF is redirected rather than lab_kernel_dir stubbed: the resolution rule IS the
# subject of group 1, and a stub would test the stub.
STUBS='
REPO="'"$FIX"'"
CLAIM="$REPO/.test_run/lab.claim"; HANDOFF="$REPO/.test_run/lab.handoff"
LAB_CONF="${FX_CONF:-'"$FIX"'/conf/none.conf}"
LAB_DEFAULT_KERNEL_DIR="${FX_DEFAULT_KERNEL_DIR:-$LAB_DEFAULT_KERNEL_DIR}"
port_open() { [[ "${FX_KERNEL_UP:-1}" == 1 ]]; }
http_get_flow_entries() { [[ "${FX_NO_TABLE:-0}" == 1 ]] || cat "$REPO/entries.json"; }
live_dataplane_kind() { echo "${FX_PLANE:-ovs}"; }
lock_probe() { echo free; }
app_ps_snapshot() { printf "%s\n" "${FX_PS:-}"; }
lab_session() { [[ " ${FX_SESSIONS:-} " == *" $1 "* ]]; }
# The :9000 channel, answered by a variable. The real one asks ports.sh what is listening on
# this machine, and group 10 must not go red because somebody left a sim up. The channels this
# suite is ABOUT -- the /proc group walk and the log-fd scan -- are left real.
app_port_pids() { printf "%s\n" "${FX_PORT_PIDS:-}"; }
sudo() {
    local a sub="" seen=0
    for a in "$@"; do
        [[ "$a" == -* ]] && continue
        if (( seen == 0 )); then seen=1; continue; fi
        sub="$a"; break
    done
    echo "$sub" >> "$REPO/sudo_calls"
    case "$sub" in
        *-start) (( ${FX_LAB_START_RC:-0} != 0 )) && return "${FX_LAB_START_RC:-0}"
                 FX_SESSIONS="${FX_SESSIONS:-} ${sub%-start}"
                 FX_PS="${FX_START_PS:-${FX_PS:-}}" ;;
        # FX_KILL_GROUP: `<name>-stop` kills a tmux SESSION, which takes the process group in
        # that pane with it. Modelled by really signalling the group, because app_wait_stopped
        # verifies through the real /proc afterwards -- a stub that only edited FX_PS would
        # leave the fixture alive and the verification would (correctly) refuse to call it
        # stopped.
        *-stop)  FX_SESSIONS=""; FX_PS="${FX_STOP_PS:-}"
                 [[ -n "${FX_KILL_GROUP:-}" ]] && kill -KILL -"$FX_KILL_GROUP" 2>/dev/null
                 return 0 ;;
    esac
    return 0
}
'
# [Co-developed with claude code -- Adam]
# The P4 half of the seam. app_stop and `ndt apps stop` read this host's CLOCK_MONOTONIC and boot
# id (FX_MONO, FX_BOOT here), and a P4 residue report reads the proxy's rule clock, from
# $REPO/rule_clock.json (no file = no answer). `curl` is a guard: every call is logged to
# curl_guard.log and answers nothing, and the last check of the suite fails on any line there.
STUBS="$STUBS"'
mono_boot_read() { echo "${FX_MONO:-5000.400000} ${FX_BOOT:-boot-a}"; }
proxy_rule_clock() {
    [[ -f "$REPO/rule_clock.json" ]] || { printf "\n000"; return 0; }
    cat "$REPO/rule_clock.json"; printf "\n200"
}
proxy_switch_state() { cat "$REPO/switch_state.json" 2>/dev/null; }
curl() { echo "curl $*" >> "$REPO/curl_guard.log"; return 7; }
# [Co-developed with claude code -- Adam] On P4, ndt apps stop reads the status of the kernel
# dispatcher and pauses between two reads; neither may happen in this suite: both log to the guard.
dispatch_status_read() { echo "dispatch_status_read" >> "$REPO/curl_guard.log"; printf "\n000"; }
stop_wait_pause() { echo "stop_wait_pause $*" >> "$REPO/curl_guard.log"; }
'
inner() {   # inner <shell code> -- run it with ndt sourced and the seam in place
    bash -c "source '$NDT' >/dev/null 2>&1
$STUBS
$1" 2>&1
}
rc_of() { sed -n 's/^RC=//p' <<<"$1" | tail -1; }

# The flow table residue_report reads: the app's own pri-96 rule at <age>, plus a baseline entry
# old enough to be outside every window. duration_nsec is non-zero on purpose -- ndt reads
# duration 0/0 as the P4 proxy's synthetic signature and would call the whole table UNKNOWN.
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
mk_entries 300

# ==============================================================================================
section "1. the helper's KERNEL_DIR, resolved read-only -- and pinned to the helper's own source"
# 🔴 Compared against the helper's SOURCE, never against a string written out here. `ndt` now
# carries a copy of somebody else's rule; the failure mode of a copy is that it drifts while
# both sides keep working on their own, and this is the only thing that can see that happen.
HELPER_DEFAULT="$(sed -n 's/^LAB_DEFAULT_KERNEL_DIR=//p' "$HELPER" | head -1)"
HELPER_CONF="$(sed -n 's/^LAB_CONF=//p' "$HELPER" | head -1)"
NDT_DEFAULT="$(sed -n 's/^LAB_DEFAULT_KERNEL_DIR=//p' "$NDT" | head -1)"
NDT_CONF="$(sed -n 's/^LAB_CONF=//p' "$NDT" | head -1)"
check "🔴 ndt's default KERNEL_DIR is the helper's default"  "$HELPER_DEFAULT" "$NDT_DEFAULT"
check "🔴 ndt's config path is the helper's config path"     "$HELPER_CONF"    "$NDT_CONF"
# [Co-developed with claude code -- Adam] The default itself is empty since 2026-12-14 (no
# built-in tree); both files must still define it, and the config path must not be empty.
check "  and both files define the default"                  "1 1" \
      "$(grep -c '^LAB_DEFAULT_KERNEL_DIR=' "$HELPER") $(grep -c '^LAB_DEFAULT_KERNEL_DIR=' "$NDT")"
check "  and the config path is not empty"                   "yes" \
      "$(if [[ -n "$HELPER_CONF" ]]; then echo yes; else echo no; fi)"
# sim's log path is the helper's too, and this is the line that was read from the wrong tree.
check "🔴 the helper writes sim's log under its own KERNEL_DIR" \
      'SIM_LOG=$KERNEL_DIR/.test_run/logs/app_sim.log' \
      "$(grep -m1 '^SIM_LOG=' "$HELPER")"
# What actually runs as root is the INSTALLED copy. Compared when it can be read; said, not
# skipped silently, when it cannot -- "could not check" is not "checked and fine".
if [[ -r /usr/local/sbin/ndtwin-lab ]]; then
    check "🔴 the installed helper is the copy this suite read" \
          "$(sha256sum "$HELPER" | cut -d' ' -f1)" \
          "$(sha256sum /usr/local/sbin/ndtwin-lab | cut -d' ' -f1)"
else
    note "/usr/local/sbin/ndtwin-lab is not readable here -- the installed copy was NOT compared"
fi

check "no config file at all -> the built-in default" "$NDT_DEFAULT" "$(inner 'lab_kernel_dir')"
# [Co-developed with claude code -- Adam] The default is empty since 2026-12-14, so the source
# says the key is not set; with a fixture default (tests elsewhere) it still says "built-in default".
has   "  and it says KERNEL_DIR is not set"  "KERNEL_DIR not set (no " "$(inner 'lab_kernel_dir >/dev/null; echo "$LAB_KERNEL_DIR_SOURCE"')"
hasnt "  and does not call nothing a built-in default" "built-in default" "$(inner 'lab_kernel_dir >/dev/null; echo "$LAB_KERNEL_DIR_SOURCE"')"
has   "  control: a fixture default is still called the built-in default" "built-in default (no " \
      "$(FX_DEFAULT_KERNEL_DIR="$FIX/othertree" inner 'lab_kernel_dir >/dev/null; echo "$LAB_KERNEL_DIR_SOURCE"')"
# The bring-up guard with no tree at all: it names the key and how to set it, and prints neither an
# empty path nor a built-in default.
G0="$(inner 'LAB=/usr/local/sbin/ndtwin-lab; guard_lab_acts_in_this_tree; echo RC=$?')"
check "🔴 no tree: the bring-up guard refuses"            "1" "$(rc_of "$G0")"
has   "🔴 no tree: the guard says KERNEL_DIR is not set"   "KERNEL_DIR not set (no " "$G0"
has   "  and says how to set it"                          "Set KERNEL_DIR=$FIX in " "$G0"
has   "  and names the installer, run from this checkout" "or from $FIX run:  sudo tools/test_workflow/ndtwin-lab-install" "$G0"
hasnt "  and has not 'built-in default'"                  "built-in default" "$G0"
hasnt "  and prints no empty path"                        "come from      " "$G0"
# [Co-developed with claude code -- Adam] Two trees: moving KERNEL_DIR keeps the file's other lines.
# A one-line install over the file would drop them, and there is no built-in value behind them.
G2="$(FX_DEFAULT_KERNEL_DIR="$FIX/othertree" inner 'LAB=/usr/local/sbin/ndtwin-lab; guard_lab_acts_in_this_tree; echo RC=$?')"
check "🔴 two trees: the guard refuses"                     "1" "$(rc_of "$G2")"
has   "🔴 two trees: it says to change the KERNEL_DIR= line and keep the others" "change the KERNEL_DIR= line of " "$G2"
hasnt "  and prints no command that overwrites the config file" "/dev/stdin" "$G2"
hasnt "  and does not say the helper's header gives the command" "header gives the command" "$G2"
has   "  and names the installer, which keeps the other keys" "sudo tools/test_workflow/ndtwin-lab-install  (it keeps the other keys of a file it can read and trust)" "$G2"
# A refused config: the not-set source sends the user to the reason first.
printf 'KERNEL_DIR=%s\n' "$FIX/othertree" > "$FIX/conf/refused.conf"; chmod 644 "$FIX/conf/refused.conf"
has   "🔴 a refused config: the source says 'sudo ndtwin-lab config' says why" \
      "KERNEL_DIR not set ($FIX/conf/refused.conf was REFUSED: 'sudo ndtwin-lab config' says why)" \
      "$(FX_CONF="$FIX/conf/refused.conf" inner 'lab_kernel_dir >/dev/null; echo "$LAB_KERNEL_DIR_SOURCE"')"

# 🔴 A config OWNED BY US is refused -- the direction that matters. There is no fixture for the
# accepted path off a root shell (no non-root-writable directory is root-owned), which is why
# ndt splits the trust gate from the parser exactly as the helper does: each half is drivable.
printf 'KERNEL_DIR=%s\n' "$FIX/othertree" > "$FIX/conf/mine.conf"
chmod 644 "$FIX/conf/mine.conf"
check "🔴 a config this user owns is REFUSED (it is not root's)" "$NDT_DEFAULT" \
      "$(FX_CONF="$FIX/conf/mine.conf" inner 'lab_kernel_dir')"
has   "  and the refusal is named, not silent" "was REFUSED" \
      "$(FX_CONF="$FIX/conf/mine.conf" inner 'lab_kernel_dir >/dev/null; echo "$LAB_KERNEL_DIR_SOURCE"')"
check "  lab_conf_trusted says no to it"        "1" \
      "$(inner "lab_conf_trusted '$FIX/conf/mine.conf'; echo RC=\$?" | sed -n 's/^RC=//p')"
ln -sf "$FIX/conf/mine.conf" "$FIX/conf/link.conf"
check "🔴 a symlink is refused rather than followed" "1" \
      "$(inner "lab_conf_trusted '$FIX/conf/link.conf'; echo RC=\$?" | sed -n 's/^RC=//p')"
check "  a missing file is refused"             "1" \
      "$(inner "lab_conf_trusted '$FIX/conf/nothing.conf'; echo RC=\$?" | sed -n 's/^RC=//p')"
# The control for the whole group: root's own /etc IS trusted, so a refuse-everything
# implementation -- which would satisfy every case above -- fails here.
check "🔴 control: a real root-owned, non-writable path IS trusted" "0" \
      "$(inner "lab_conf_path_trusted /etc; echo RC=\$?" | sed -n 's/^RC=//p')"

section "2. the parser: what a TRUSTED file would set, and what it refuses to set"
# Driven directly, because the trust gate above cannot be satisfied without root. This is the
# helper's own reason for splitting the two, kept.
check "a well-formed KERNEL_DIR is adopted" "$FIX/othertree" \
      "$(inner "lab_conf_kernel_dir '$FIX/conf/mine.conf'")"
printf 'KERNEL_DIR=%s\nNTG_PY=/usr/bin/python3\n' "$FIX/othertree" > "$FIX/conf/two.conf"
check "  other known keys do not disturb it"  "$FIX/othertree" \
      "$(inner "lab_conf_kernel_dir '$FIX/conf/two.conf'")"
printf 'KERNEL_DIR=%s\nWHAT=1\n' "$FIX/othertree" > "$FIX/conf/badkey.conf"
check "🔴 an unknown key sets NOTHING (the helper refuses the whole file)" "" \
      "$(inner "lab_conf_kernel_dir '$FIX/conf/badkey.conf'")"
printf 'KERNEL_DIR=relative/path\n' > "$FIX/conf/rel.conf"
check "🔴 a relative KERNEL_DIR sets nothing"  "" \
      "$(inner "lab_conf_kernel_dir '$FIX/conf/rel.conf'")"
printf 'KERNEL_DIR=%s/../othertree\n' "$FIX" > "$FIX/conf/dots.conf"
check "🔴 a path containing '..' sets nothing" "" \
      "$(inner "lab_conf_kernel_dir '$FIX/conf/dots.conf'")"
printf 'KERNEL_DIR=%s/nosuchtree\n' "$FIX" > "$FIX/conf/gone.conf"
check "🔴 a KERNEL_DIR that is not a directory sets nothing" "" \
      "$(inner "lab_conf_kernel_dir '$FIX/conf/gone.conf'")"
mkdir -p "$FIX/emptytree"
printf 'KERNEL_DIR=%s/emptytree\n' "$FIX" > "$FIX/conf/nobridge.conf"
check "🔴 a tree with no ntg_bmv2_topo.py sets nothing (the helper checks this too)" "" \
      "$(inner "lab_conf_kernel_dir '$FIX/conf/nobridge.conf'")"

section "3. app_evidence_log: which log answers 'did it ever run HERE'"
check "te's log is the one WE write"      "$FIX/.test_run/logs/app_te.log" \
      "$(inner 'app_evidence_log te')"
check "nsr's too"                         "$FIX/.test_run/logs/app_nsr.log" \
      "$(inner 'app_evidence_log nsr')"
# 🔴 The defect itself: sim's evidence is in the HELPER's tree, and $REPO is not it.
check "🔴 sim's log is the helper's, not ours" "$NDT_DEFAULT/.test_run/logs/app_sim.log" \
      "$(inner 'app_evidence_log sim')"
check "🔴 and it is NOT under this checkout" "no" \
      "$(case "$(inner 'app_evidence_log sim')" in "$FIX"*) echo yes ;; *) echo no ;; esac)"
check "  it follows a config file that moves the tree" "$FIX/othertree/.test_run/logs/app_sim.log" \
      "$(FX_DEFAULT_KERNEL_DIR="$FIX/othertree" inner 'app_evidence_log sim')"
check "🔴 energy has NO log channel at all -> rc 1" "1" \
      "$(inner 'app_evidence_log energy >/dev/null; echo RC=$?' | sed -n 's/^RC=//p')"
check "  and prints nothing to be mistaken for a path" "" "$(inner 'app_evidence_log energy')"

section "4. app_start writes the pidfile it just verified (E-8 point 1)"
spawn_fixture "$SIM_ARGV"; SIMFIX="$FIXTURE_PID"
rm -f "$FIX/.test_run/pids/app_sim.pid" "$FIX/sudo_calls"
OUT="$(FX_START_PS="$SIMFIX $SIM_ARGV" inner 'app_start sim; echo "RC=$?"')"
check "start of a helper app that comes up -> rc 0" "0" "$(rc_of "$OUT")"
has   "  and it asked the lab to start it"          "sim-start" "$(cat "$FIX/sudo_calls" 2>/dev/null)"
check "🔴 the pidfile now exists"                   "yes" \
      "$(if [[ -f "$FIX/.test_run/pids/app_sim.pid" ]]; then echo yes; else echo no; fi)"
check "🔴 and it names the pid the scan verified"   "$SIMFIX" \
      "$(cat "$FIX/.test_run/pids/app_sim.pid" 2>/dev/null)"
check "🔴 which app_pidfile_pid accepts"            "$SIMFIX" \
      "$(FX_PS="$SIMFIX $SIM_ARGV" inner 'app_pidfile_pid sim')"
# 🔴 The other direction: a start that could NOT be verified must leave no pidfile, or the file
# becomes the C26 defect in a new place -- a record of a program that was never there.
rm -f "$FIX/.test_run/pids/app_sim.pid"
OUT="$(FX_START_PS="" inner 'app_start sim; echo "RC=$?"')"
check "🔴 a start nothing came up for -> rc 1"      "1" "$(rc_of "$OUT")"
check "🔴 and writes NO pidfile"                    "no" \
      "$(if [[ -f "$FIX/.test_run/pids/app_sim.pid" ]]; then echo yes; else echo no; fi)"
OUT="$(FX_LAB_START_RC=3 inner 'app_start energy; echo "RC=$?"')"
check "a lab that refuses the request -> rc 1"      "1" "$(rc_of "$OUT")"
check "  and no pidfile for it either"              "no" \
      "$(if [[ -f "$FIX/.test_run/pids/app_energy.pid" ]]; then echo yes; else echo no; fi)"

section "5. app_started_at falls back to the live process (E-8 point 2)"
rm -f "$FIX/.test_run/pids/app_sim.pid"
STARTED="$(FX_PS="$SIMFIX $SIM_ARGV" inner 'app_started_at sim')"
check "🔴 a live process with no pidfile still has a window" "yes" \
      "$(if [[ "$STARTED" =~ ^[0-9]+$ ]]; then echo yes; else echo no; fi)"
check "  and the window starts when the process did (within 30s of now)" "yes" \
      "$(if [[ "$STARTED" =~ ^[0-9]+$ ]] && (( $(date +%s) - STARTED < 30 )); then echo yes; else echo no; fi)"
check "🔴 nothing running and no pidfile -> still no window, not a made-up one" "1" \
      "$(FX_PS="" inner 'app_started_at sim >/dev/null; echo RC=$?' | sed -n 's/^RC=//p')"
# 🔴 sim matches TWICE on a logging run (the `script` wrapper and the binary it execs). The
# window must open at the OLDER one: a window that starts too late reports "no flow entry
# arrived during that window", which is a clean answer arrived at by looking at the wrong hour.
OLDFIX="$SIMFIX"
sleep 4
spawn_fixture "$SIM_ARGV"; NEWFIX="$FIXTURE_PID"
# 🔴 The younger pid is listed FIRST, so "take the first one" and "take the oldest" differ here.
# Compared against the YOUNGER-ONLY answer with a >= 2s margin rather than against the older-only
# answer for equality: `ps -o etimes=` is whole seconds and each call re-reads the clock, so two
# correct answers taken a fraction of a second apart can differ by 1. A margin the 4s gap clears
# and a wrong answer (0s) cannot is the same assertion without the coin flip.
TWO="$(FX_PS="$NEWFIX $SIM_ARGV
$OLDFIX $SIM_ARGV" inner 'app_started_at sim')"
NEWONLY="$(FX_PS="$NEWFIX $SIM_ARGV" inner 'app_started_at sim')"
check "🔴 with two live pids the window opens at the OLDER one" "yes" \
      "$(if [[ "$TWO" =~ ^[0-9]+$ && "$NEWONLY" =~ ^[0-9]+$ ]] && (( NEWONLY - TWO >= 2 )); \
         then echo yes; else echo "no (both=$TWO younger-only=$NEWONLY)"; fi)"
kill -KILL "$NEWFIX" 2>/dev/null

section "6. the sentence that was printed about a running app (E-8 point 4)"
rm -f "$FIX/.test_run/pids"/app_*.pid
# A live process whose start time cannot be read: ps is answered, the etimes read is not.
OUT="$(FX_PS="$SIMFIX $SIM_ARGV" inner '
ps() { case " $* " in *" etimes= "*) return 1 ;; *) command ps "$@" ;; esac; }
residue_report sim')"
hasnt "🔴 it does NOT say 'no pidfile and no live process' about a running app" \
      "no pidfile and no live process" "$OUT"
has   "🔴 it says the app is running and names the pid"  "running as pid(s) $SIMFIX" "$OUT"
has   "  and that this is not 'left nothing'"            "NOT 'this app left nothing'" "$OUT"
# The control: with nothing running the old sentence is still the right one.
OUT="$(FX_PS="" inner 'residue_report sim')"
has   "control: with nothing running it still says so"   "no pidfile and no live process" "$OUT"

section "7. energy: 'cannot be asked' must not look like 'never ran' (E-8 point 3/5)"
rm -f "$FIX/.test_run/pids"/app_*.pid
OUT="$(FX_PS="" inner 'residue_report energy; echo "V=$RESIDUE_UNKNOWABLE B=$RESIDUE_BLIND"')"
has   "🔴 it says the question cannot be asked"          "CANNOT BE ASKED" "$OUT"
has   "  and why: the helper keeps no log for it"        "keeps no log for energy" "$OUT"
hasnt "🔴 and never says 'no sign it ever ran here'"     "no sign it ever ran here" "$OUT"
has   "  counted as unknowable, not as blind"            "V=1 B=0" "$OUT"
check "🔴 and it is NOT red (nobody can act on it) -- rc 0" "0" \
      "$(rc_of "$(FX_PS="" inner 'residue_report energy >/dev/null; residue_verdict; echo "RC=$?"')")"
# 🔴 ...and it is not invisible either: the rule is that "could not check" must not look like
# "checked and clean". This is the row `ndt status --check` prints.
# 🔴 FX_DEFAULT_KERNEL_DIR is set here and not left at the built-in one: status_residue_row
# reports on ALL FIVE apps, and with the real default sim's evidence log is the main checkout's
# -- a file this suite must never depend on the contents of.
ROW="$(FX_DEFAULT_KERNEL_DIR="$FIX/othertree" FX_PS="" inner 'status_residue_row')"
has   "🔴 the --check row says an app could not be asked" "could not be asked whether they ran here" "$ROW"
has   "  and names it"                                    "energy" "$ROW"
has   "  while still reporting the clean part as clean"   "asked, not assumed" "$ROW"

section "8. sim: the window comes from the HELPER's tree, not from ours"
rm -f "$FIX/.test_run/pids"/app_*.pid
mkdir -p "$FIX/othertree/.test_run/logs"
: > "$FIX/othertree/.test_run/logs/app_sim.log"
: > "$FIX/.test_run/logs/app_sim.log"
# Our own tree's copy is non-empty; the helper's is empty. The answer must come from the
# helper's -- this is the exact inversion that printed "no sign it ever ran here" at 04:42.
echo "ours, and irrelevant" > "$FIX/.test_run/logs/app_sim.log"
OUT="$(FX_DEFAULT_KERNEL_DIR="$FIX/othertree" FX_PS="" inner 'residue_report sim')"
has   "🔴 an empty log in the HELPER's tree reads as 'never ran here'" \
      "no sign it ever ran here" "$OUT"
has   "  and the report says which file it read"          "$FIX/othertree/.test_run/logs/app_sim.log" "$OUT"
echo "the helper wrote this" > "$FIX/othertree/.test_run/logs/app_sim.log"
: > "$FIX/.test_run/logs/app_sim.log"
OUT="$(FX_DEFAULT_KERNEL_DIR="$FIX/othertree" FX_PS="" inner 'residue_report sim; echo "B=$RESIDUE_BLIND"')"
has   "🔴 a non-empty log in the helper's tree means it RAN here" "the window is LOST" "$OUT"
has   "  counted as blind"                                "B=1" "$OUT"
check "🔴 and that is rc 5 -- not checked, not clean"     "5" \
      "$(rc_of "$(FX_DEFAULT_KERNEL_DIR="$FIX/othertree" FX_PS="" inner \
          'residue_report sim >/dev/null; residue_verdict; echo "RC=$?"')")"
rm -f "$FIX/.test_run/logs/app_sim.log" "$FIX/othertree/.test_run/logs/app_sim.log"

section "9. 'apps stop sim' reports on a window it can still see"
# 🔴 The 2026-09-07 run's headline: `ndt apps stop sim` verified the app was gone and then printed
# "no window, so no rule can be dated" about the app it had just stopped. The stop deletes the
# record; the window has to be read before it does.
spawn_fixture "$SIM_ARGV"; SIMFIX2="$FIXTURE_PID"
rm -f "$FIX/.test_run/pids"/app_*.pid
echo "$SIMFIX2" > "$FIX/.test_run/pids/app_sim.pid"
# The window here is the fixture's own age, which is seconds. The rule has to be inside it, so
# it is a genuine just-installed one: duration_sec 0 with a non-zero nsec, which ndt dates
# rather than calling synthetic.
mk_entries 0
OUT="$(FX_PS="$SIMFIX2 $SIM_ARGV" FX_SESSIONS="sim" FX_STOP_PS="" inner 'cmd_apps stop sim; echo "RC=$?"')"
check "the app really was stopped -> rc 0"               "0" "$(rc_of "$OUT")"
has   "🔴 and the residue report has a window for it"    "sim    window" "$OUT"
hasnt "🔴 not 'no window, so no rule can be dated'"      "no window, so no rule can be dated" "$OUT"
has   "  so the rules in that window were listed"        "pri=96" "$OUT"
check "🔴 and the pidfile is gone afterwards, so the window closes" "no" \
      "$(if [[ -f "$FIX/.test_run/pids/app_sim.pid" ]]; then echo yes; else echo no; fi)"
# The other direction, and F3 changed what the right answer is. The stop now leaves the window
# on disk (section 12), so a later run is no longer entitled to say "no window at all" -- but it
# must say the window is CLOSED. A window still running to now for an app that stopped is M10's
# defect with a file behind it.
OUT="$(FX_PS="" inner 'residue_report sim')"
has   "  a later run sees the window that stop recorded" "sim    window" "$OUT"
has   "🔴 and reports it as closed, not open to now"     "window closed" "$OUT"
hasnt "  nothing windows a stopped app up to now"        "-> now" "$OUT"

section "9B. the window a stop that found NOTHING has to report -- and only RESIDUE_WINDOW has it"
# 🔴 The case that tells the two mechanisms apart, and it is why F3's on-disk record did NOT
# replace the pre-loop capture. app_stop's not-running path DISCARDS the pidfile whose pid is
# not this app ("discarded a pidfile whose pid is not nsr") and writes NO window record -- a
# record is what a VERIFIED stop leaves, and this stop verified nothing. The pidfile's mtime is
# the only window there ever was, cmd_apps stop read it before the loop, and after the loop
# nothing on disk can answer. Without this case mutate_ndt_helper_apps_window's M8 and M9 went
# green over the record F3 added, which is the gate reporting that the two paths had merged.
rm -f "$FIX/.test_run/pids"/app_*.pid; rm -rf "$FIX/.test_run/apps"
# A pid that is really gone: this shell exits before the next command runs. Checked rather than
# assumed -- pid_max on this machine is in the millions, but a recycled number would make the
# fixture a live process and the case would be about something else.
DEADPID="$(bash -c 'echo $$')"
if [[ "$DEADPID" =~ ^[0-9]+$ ]] && [[ ! -d "/proc/$DEADPID" ]]; then
    echo "$DEADPID" > "$FIX/.test_run/pids/app_nsr.pid"
    touch -d "@$(( $(date +%s) - 600 ))" "$FIX/.test_run/pids/app_nsr.pid"
    mk_entries 300
    OUT="$(FX_PS="" FX_PORT_PIDS="" inner 'cmd_apps stop nsr; echo "RC=$?"')"
    check "a stop that found nothing -> rc 2"                "2" "$(rc_of "$OUT")"
    has   "  and it says it discarded the pidfile"           "discarded a pidfile whose pid is not nsr" "$OUT"
    has   "🔴 and the residue report still has a window for it" "nsr    window" "$OUT"
    has   "  so the rule inside it was listed"               "pri=96" "$OUT"
    check "🔴 and NO record was written -- this stop verified nothing" "no" \
          "$(if [[ -f "$FIX/.test_run/apps/nsr.window" ]]; then echo yes; else echo no; fi)"
else
    note "could not get a provably dead pid (got '$DEADPID') -- 9B did NOT run."
    note "  that is 'not checked', not 'checked and fine'."
fi

section "10. the shape lw351 found: a helper app is TWO processes, and it is tracked"
# 🔴 Measured live 2026-09-07 (lw351, 1/1) on the branch that added the pidfile. With sim
# genuinely running and its pidfile naming a live pid, `apps orphans` answered rc 1:
#
#     sim: children with no pidfile and no signature
#         pid 3729217  (process group 3729217)
#         script -qfa .../app_sim.log -c ./simulation_platform_manager
#
# ...about the pid that was IN the pidfile, and `apps stop sim` then said
# `ok sim stopped (was: not-running)` about a sim whose own log shows it taking SIGINT a second
# later. Three verbs, three different answers about one app.
#
# 🔴 GROUPS 1-10 COULD NOT HAVE CAUGHT THIS, and the reason is the fixture: they spawn ONE
# process wearing the app's argv. `sudo ndtwin-lab sim-start` runs `script -qfa <log> -c
# ./simulation_platform_manager`, so there are TWO -- a group-leader wrapper whose argv carries
# the signature as a later element, and the program it execs -- and it is the WRAPPER the
# pidfile names. The survivor channels walk the process group; the group has members; nothing
# compared them against what the probe had already accounted for. So this group builds the two
# layers for real: a setsid'd leader (pgid == pid, as the wrapper is) and a child in its group.
TWO_PARENT=""
TWO_CHILD=""
cat > "$FIX/twolayer" <<'FIXTURE'
#!/usr/bin/env bash
# NDT-TEST-FIXTURE. $1 = the argv the child wears, $2 = ttl, $3 = where to record the child pid,
# $4 = the app log to hold open for writing.
#
# The parent OWN argv carries $1 as a later element, which is what makes it the wrapper shape:
# pid_is_app compares argv ELEMENTS, so both layers answer to the signature.
#
# fd 9 is opened for append BEFORE the fork, so both layers hold a writable fd on the app log --
# the channel that found the 09-02 viz JVMs, and the only one left when the pidfile is gone.
#
# 🔴 `wait`, not another `sleep`: `wait` is a builtin, so this stays exactly TWO processes. A
# trailing `sleep` forks a THIRD -- one with no signature, in the same group, holding the same
# log fd -- which the verb under test correctly reports as unaccounted for, and the case would
# then be measuring the fixture instead of the code.
exec 9>>"$4"
( exec -a "$1" sleep "$2" ) &
echo "$!" > "$3"
wait
FIXTURE
chmod +x "$FIX/twolayer"
spawn_two_layer() {
    local i
    setsid "$FIX/twolayer" "$SIM_ARGV" "$FIXTURE_TTL" "$FIX/twolayer_child" \
           "$FIX/.test_run/logs/app_sim.log" >/dev/null 2>&1 &
    TWO_PARENT=$!
    # Off the jobs table, for the reason test_ndt_apps_liveness.sh gives: killing it later would
    # otherwise print bash's own "Killed" line into the middle of a gate's output. Nothing about
    # the process changes -- it is reaped by pid and by group, never by jobspec.
    disown "$TWO_PARENT" 2>/dev/null || true
    echo "$TWO_PARENT" >> "$FIXTURE_REG"
    for i in 1 2 3 4 5 6 7 8 9 10; do
        TWO_CHILD="$(cat "$FIX/twolayer_child" 2>/dev/null)"
        [[ "$TWO_CHILD" =~ ^[0-9]+$ && -d "/proc/$TWO_CHILD" ]] && break
        sleep 0.2
    done
    echo "$TWO_CHILD" >> "$FIXTURE_REG"
}
rm -f "$FIX/twolayer_child" "$FIX/.test_run/pids"/app_*.pid
spawn_two_layer
TWO_PS="$TWO_PARENT $(tr '\0' ' ' < "/proc/$TWO_PARENT/cmdline" 2>/dev/null)
$TWO_CHILD $SIM_ARGV"
check "the fixture really is two processes"              "yes" \
      "$(if [[ -d "/proc/$TWO_PARENT" && -d "/proc/$TWO_CHILD" && "$TWO_PARENT" != "$TWO_CHILD" ]]; \
         then echo yes; else echo no; fi)"
check "  in one process group led by the parent"         "$TWO_PARENT $TWO_PARENT" \
      "$(awk '{print $5}' "/proc/$TWO_PARENT/stat" 2>/dev/null) $(awk '{print $5}' "/proc/$TWO_CHILD/stat" 2>/dev/null)"
check "  and BOTH answer to the app's signature"         "yes yes" \
      "$(FX_PS="$TWO_PS" inner "yn() { if \"\$@\"; then echo yes; else echo no; fi; }
         echo \"\$(yn pid_is_app $TWO_PARENT sim) \$(yn pid_is_app $TWO_CHILD sim)\"" | tail -1)"

# The pidfile app_start writes names the WRAPPER -- APP_LIVE_PIDS[0], lowest pid first.
echo "$TWO_PARENT" > "$FIX/.test_run/pids/app_sim.pid"
check "app_probe calls a two-layer sim running"          "running" \
      "$(FX_PS="$TWO_PS" FX_SESSIONS="sim" inner 'app_probe sim; echo "$APP_STATE"' | tail -1)"
# 🔴 The channel has to FIRE, or the case below proves nothing: a dedup that is never asked to
# subtract anything passes on an empty list.
check "🔴 the group channel really finds the wrapper"    "yes" \
      "$(FX_PS="$TWO_PS" FX_SESSIONS="sim" inner \
          'app_survivors sim; printf "%s\n" "${APP_SURVIVORS[@]}"' | grep -q "^$TWO_PARENT " && echo yes || echo no)"

ORPH="$(FX_PS="$TWO_PS" FX_SESSIONS="sim" inner 'apps_orphans; echo "RC=$?"')"
check "🔴 a tracked, running sim is NOT an orphan -- rc 0" "0" "$(rc_of "$ORPH")"
hasnt "🔴 and it is not called 'children with no pidfile'" "sim: children with no pidfile" "$ORPH"
hasnt "  nor is the pidfile's own pid listed as untracked" "pid $TWO_PARENT  (process group" "$ORPH"
has   "  the verb still answers about processes"          "no untracked app processes" "$ORPH"

# 🔴 The control, and it is the original defect itself: same two processes, but the launcher's record is
# gone and the argv scan cannot see them. Nothing then accounts for them, and every one must
# still come out. A dedup that swallowed this would have traded one silent verb for another.
rm -f "$FIX/.test_run/pids/app_sim.pid"
ORPH="$(FX_PS="" FX_SESSIONS="" inner 'apps_orphans; echo "RC=$?"')"
check "🔴 control: untracked children still exit 1"      "1" "$(rc_of "$ORPH")"
has   "  and are still called that"                      "sim: children with no pidfile and no signature" "$ORPH"
has   "  naming the pid the group channel found"         "pid $TWO_PARENT" "$ORPH"

# 🔴 And the third verb. `apps stop` printed `(was: not-running)` about this app while it was
# running, because app_wait_stopped re-probes and overwrites APP_STATE before the message.
echo "$TWO_PARENT" > "$FIX/.test_run/pids/app_sim.pid"
STOP="$(FX_PS="$TWO_PS" FX_SESSIONS="sim" FX_STOP_PS="" FX_KILL_GROUP="$TWO_PARENT" \
        inner 'app_stop sim; echo "RC=$?"')"
check "stopping a running two-layer sim -> rc 0"         "0" "$(rc_of "$STOP")"
has   "🔴 it says what the app WAS: running"             "sim stopped (was: running)" "$STOP"
hasnt "🔴 not 'was: not-running' about an app it stopped" "was: not-running" "$STOP"
check "  and both layers are gone"                       "no" \
      "$(if [[ -d "/proc/$TWO_PARENT" || -d "/proc/$TWO_CHILD" ]]; then echo yes; else echo no; fi)"

# [Co-developed with claude code -- Adam] (2026-10-03) The reaper, on a parent caught between its
# fork and its exec: the same `... &` from this shell that spawn_two_layer makes, held before the
# exec by a `read` that times out. Until the exec its argv is this suite's own, so the argv test
# cannot know it; only "a child of this shell" can. Done here, between the fork and the exec of
# the real one, a signal would have left the parent to exec and run on.
check "the fifo that holds it is made"                yes "$(mkfifo "$FIX/hold" && echo yes || echo no)"
( read -r -t 10 _ <>"$FIX/hold"
  exec setsid "$FIX/twolayer" "$SIM_ARGV" "$FIXTURE_TTL" "$FIX/twolayer_child_held" "$FIX/.test_run/logs/app_sim.log" ) \
    >/dev/null 2>&1 &
HELD=$!
disown "$HELD" 2>/dev/null || true
check "a parent held before its exec still wears this suite's argv" "$(tr '\0' ' ' < /proc/$$/cmdline)" \
      "$(tr '\0' ' ' 2>/dev/null < "/proc/$HELD/cmdline")"
# [Co-developed with claude code -- Adam] (2026-10-03) Every kill the reaper makes is written down,
# because the group form of a kill aimed at a process that leads no group fails (no group has that
# number) and the pid form after it works: the reaping looks the same either way, and only what was
# SENT tells the two apart.
KILL_LOG="$FIX/kills"; : > "$KILL_LOG"
kill() { printf '%s\n' "$*" >> "$KILL_LOG"; builtin kill "$@"; }
check "🔴 reap_two_layer reaps it all the same"           "0" "$(TWO_PARENT="$HELD" TWO_CHILD="" reap_two_layer)"
unset -f kill
check "  and signals a parent that leads no group by its pid alone" "-KILL $HELD" "$(cat "$KILL_LOG")"
# By its group if it got as far as its exec and the setsid in it, else by its pid.
own_child "$HELD" && kill_group_if_leader "$HELD"
# [Co-developed with claude code -- Adam] (2026-10-03) And the reaper itself, which cleanup() calls
# for whatever this shell forked and has not yet written down: lib_reap_own_children.sh holds it to
# eighteen checks (it and kill_group_if_leader), in a shell of its own, and this suite and
# test_ndt_apps_liveness.sh both run them.
reap_own_children_selftest

section "11. 3-51c: reading a log, truncating it, and looking into a process are three permissions"
# 🔴 WHAT THIS GROUP CAN AND CANNOT BUILD -- said here so no reader has to infer it.
#
# The shape: `sudo ndtwin-lab sim-start` runs `script -qfa <KERNEL_DIR>/.test_run/logs/
# app_sim.log` as ROOT, in a directory this user owns. The log is then a root-owned 0644 file
# that `ndt` can stat, list and read -- and cannot truncate. Three verbs asked one question
# about it (`app_log_bytes`, a READ) and answered a second (`ndt apps trim`, a WRITE).
#
# This suite has no root and must never ask for any, so the OWNERSHIP half is a STAND-IN:
# `app_log_owner` is replaced FOR ONE PATH. Exactly what that does not reproduce:
#   * the real file is mode 0644 owned by uid 0; the fixture is mode 0444 owned by us. The
#     kernel really does refuse the truncate here -- `truncate -s0` on a 0444 file returns the
#     same EACCES -- but it refuses it for the MODE, not for the owner. So the two halves of
#     the message come from two different witnesses: "cannot truncate" from the kernel, "owned
#     by root" from the stub. Neither half is asserted without the other being real somewhere.
#   * a real root-owned log cannot be chmod'd back by this user; this one can. Nothing here
#     depends on that, and nothing here leaves it 0444.
#   * run AS root, `apps trim` would truncate the real file. The code asks `-w`, not uid, which
#     is why that case needs no fixture: `-w` is true for root by construction.
# The fd half at the bottom needs NO stand-in at all -- it uses a real root process.
rm -f "$FIX/.test_run/pids"/app_*.pid
TE_LOG="$FIX/.test_run/logs/app_te.log"
rm -f "$TE_LOG" "$TE_LOG.tail"
printf '%4096s' '' > "$TE_LOG"
TE_CAP=1024        # NDT_APP_LOG_MAX_BYTES: a 4 kB fixture is then "over the cap"
# Root owns app_te.log and nothing else, so every other row in `apps status` still comes from
# the real stat(2) -- a stub that answered 0 for everything would prove nothing about paths.
ROOT_OWNER_STUB='app_log_owner() { case "$1" in *app_te.log) echo 0 ;; *) command stat -c %u "$1" 2>/dev/null ;; esac; }'

chmod 444 "$TE_LOG"
OUT="$(NDT_APP_LOG_MAX_BYTES=$TE_CAP inner "$ROOT_OWNER_STUB
apps_trim te; echo \"RC=\$?\"")"
check "🔴 trim cannot truncate a root-owned log -> rc 1"  "1" "$(rc_of "$OUT")"
has   "🔴 trim names the owner and the remedy" \
      "cannot truncate $TE_LOG: owned by root (helper wrote it); ask the operator to 'sudo truncate -s0 $TE_LOG'" \
      "$OUT"
hasnt "🔴 and never reports a truncate it did not do"     "log truncated" "$OUT"
check "  the log is byte-for-byte untouched"              "4096" "$(stat -c %s "$TE_LOG")"
# 🔴 The READ and the TRUNCATE, separated. The old order wrote the 1 MB tail first and only
# then discovered it could not truncate: a file created, a byte count unchanged, and a message
# that named neither the cause nor the remedy. A .tail here means work that cannot be finished
# was done anyway.
check "🔴 and no .tail was written before the refusal"    "no" \
      "$(if [[ -e "$TE_LOG.tail" ]]; then echo yes; else echo no; fi)"

# 🔴 The other direction: not every refusal is root's doing. A log this user owns and has made
# read-only must not be reported as somebody else's, or the remedy printed is the wrong one.
OUT="$(NDT_APP_LOG_MAX_BYTES=$TE_CAP inner 'apps_trim te; echo "RC=$?"')"
check "a log this user owns but cannot write -> rc 1 too" "1" "$(rc_of "$OUT")"
hasnt "🔴 but it is NOT blamed on root"                   "owned by root" "$OUT"
has   "  it says what is actually wrong"                  "not writable by this user (mode 444)" "$OUT"

chmod 644 "$TE_LOG"
OUT="$(NDT_APP_LOG_MAX_BYTES=$TE_CAP inner "$ROOT_OWNER_STUB
apps_trim te; echo \"RC=\$?\"")"
check "🔴 control: a log this user CAN truncate is still trimmed -- rc 0" "0" "$(rc_of "$OUT")"
has   "  and says so"                                     "te log truncated" "$OUT"
check "  the log really is empty now"                     "0" "$(stat -c %s "$TE_LOG")"
check "  and the tail was kept"                           "yes" \
      "$(if [[ -s "$TE_LOG.tail" ]]; then echo yes; else echo no; fi)"

# `apps status` printed a size and pointed at a verb, without ever asking whether that verb
# could run. The size came from stat(2), which needs nothing but the directory.
chmod 644 "$TE_LOG"; printf '%4096s' '' > "$TE_LOG"; chmod 444 "$TE_LOG"
OUT="$(NDT_APP_LOG_MAX_BYTES=$TE_CAP inner "$ROOT_OWNER_STUB
apps_status")"
has   "🔴 apps status says the log is root's"             "log is root's ($TE_LOG); trim needs sudo" "$OUT"
has   "  while still printing the size it COULD read"     "log 4 kB" "$OUT"
chmod 644 "$TE_LOG"
OUT="$(NDT_APP_LOG_MAX_BYTES=$TE_CAP inner "$ROOT_OWNER_STUB
apps_status")"
hasnt "🔴 control: a writable log gets no such row"       "trim needs sudo" "$OUT"
hasnt "  and no refusal of any other kind"                "cannot be trimmed here" "$OUT"
rm -f "$TE_LOG" "$TE_LOG.tail"

# --- the third channel: /proc/<pid>/fd -------------------------------------------------------
# 🔴 A REAL WITNESS, not a stand-in. /proc/<pid>/fd is mode 0500 owned by the process's own
# user, so `find /proc/[0-9]*/fd -lname <log>` cannot descend into anything root started -- and
# it says so by finding nothing, which is the same output as "nobody holds this log". A live
# root process on THIS machine is the only fixture that reproduces it and there is no way to
# manufacture one without root. Nothing below signals, opens or writes anything: the two things
# read are exactly the two the code under test reads.
ROOT_UNREADABLE=""
for _pass in cmdline any; do
    [[ -n "$ROOT_UNREADABLE" ]] && break
    for _p in /proc/[0-9]*; do
        _rp="${_p#/proc/}"
        [[ "$_rp" =~ ^[0-9]+$ ]] && (( _rp > 1 )) || continue
        [[ -r "$_p/fd" ]] && continue
        # A userspace process is preferred over a kernel thread only because a kworker can exit
        # between this loop and the cases below; either one is a correct fixture.
        if [[ "$_pass" == cmdline ]]; then
            [[ -n "$(tr '\0' ' ' 2>/dev/null < "$_p/cmdline")" ]] || continue
        fi
        [[ "$(awk '/^Uid:/{print $2; exit}' "$_p/status" 2>/dev/null)" == 0 ]] || continue
        ROOT_UNREADABLE="$_rp"; break
    done
done
OUR_ARGV="/nonexistent/NDT-TEST-FIXTURE/ordinary_process"
spawn_fixture "$OUR_ARGV"; OURPID="$FIXTURE_PID"
check "the control process is ours and alive"             "yes" \
      "$(if [[ -d "/proc/$OURPID" && -r "/proc/$OURPID/fd" ]]; then echo yes; else echo no; fi)"
check "🔴 app_fd_readable is true for a process this user owns" "0" \
      "$(rc_of "$(inner "app_fd_readable $OURPID; echo RC=\$?")")"
if [[ -n "$ROOT_UNREADABLE" ]]; then
    check "🔴 and false for a real root process on this machine" "1" \
          "$(rc_of "$(inner "app_fd_readable $ROOT_UNREADABLE; echo RC=\$?")")"
    check "  whose uid /proc still tells us, because status is world-readable" "0" \
          "$(inner "proc_uid $ROOT_UNREADABLE")"
    OUT="$(inner "APP_SURVIVORS=(\"$ROOT_UNREADABLE listening on :9000\"); app_fd_blindness")"
    check "🔴 the fd channel reports that it could not look, and names the pid" \
          "fd channel: CANNOT READ /proc/$ROOT_UNREADABLE/fd (root process) -- not checked" "$OUT"
    BL="$(FX_PORT_PIDS="$ROOT_UNREADABLE" FX_PS="" inner \
          'app_survivors sim >/dev/null; echo "BLIND=$APP_SURVIVOR_BLIND"')"
    has   "🔴 app_survivors keeps it as blindness, not as an empty channel" \
          "CANNOT READ /proc/$ROOT_UNREADABLE/fd" "$BL"
    ORPH="$(FX_PORT_PIDS="$ROOT_UNREADABLE" FX_PS="" inner 'apps_orphans; echo "RC=$?"')"
    check "  'apps orphans' still exits 1 over an untracked process" "1" "$(rc_of "$ORPH")"
    has   "🔴 and prints the blindness instead of dropping it once it found something" \
          "CANNOT READ /proc/$ROOT_UNREADABLE/fd" "$ORPH"
    has   "  saying what that does to the number it just reported" "a floor and not a count" "$ORPH"
else
    note "no root process with an unreadable /proc/<pid>/fd on this machine (running as root?)"
    note "  -- the six fd-channel cases did NOT run. That is 'not checked', not 'checked and fine'."
fi
# The control, and it runs either way: a process this user CAN look inside is not blindness.
OUT="$(inner "APP_SURVIVORS=(\"$OURPID listening on :9000\"); app_fd_blindness; echo \"RC=\$?\"")"
check "🔴 control: no blindness is invented for a process we can look inside" "1" "$(rc_of "$OUT")"
hasnt "  and nothing is printed about it"                 "CANNOT READ" "$OUT"
ORPH="$(FX_PORT_PIDS="$OURPID" FX_PS="" inner 'apps_orphans; echo "RC=$?"')"
hasnt "🔴 control: 'apps orphans' says nothing about fd blindness there" "CANNOT READ" "$ORPH"

section "12. F3: the window outlives the process that read it"
# 🔴 F3. `cmd_apps stop` reads each window before the loop, but
# RESIDUE_WINDOW is a shell variable and dies with the process -- so every residue report taken
# AFTER a teardown ("ndt down", or any later `ndt apps orphans` / `ndt status --check`) read
# "the window is LOST" about the apps whose rules are on the wire right then. The window is now
# written where the pidfile is deleted, and it carries an END: a window with a start and no end
# would attribute every rule installed since to an app that stopped yesterday, which is the
# defect M10 exists for with the sign flipped.
WINDIR="$FIX/.test_run/apps"
rm -f "$FIX/.test_run/pids"/app_*.pid; rm -rf "$WINDIR"
mkdir -p "$FIX/othertree/.test_run/logs"
echo "the helper wrote this" > "$FIX/othertree/.test_run/logs/app_sim.log"
# --- the writer: a verified stop leaves the window behind ---------------------------------
spawn_fixture "$SIM_ARGV"; SIMFIX3="$FIXTURE_PID"
echo "$SIMFIX3" > "$FIX/.test_run/pids/app_sim.pid"
mk_entries 0
OUT="$(FX_DEFAULT_KERNEL_DIR="$FIX/othertree" FX_PS="$SIMFIX3 $SIM_ARGV" FX_SESSIONS="sim" \
       FX_STOP_PS="" inner 'cmd_apps stop sim; echo "RC=$?"')"
check "the app really was stopped -> rc 0"               "0" "$(rc_of "$OUT")"
check "🔴 the stop left a window record on disk"         "yes" \
      "$(if [[ -f "$WINDIR/sim.window" ]]; then echo yes; else echo no; fi)"
WREC="$(cat "$WINDIR/sim.window" 2>/dev/null)"
WSTART="$(sed -n 's/^start=//p' <<<"$WREC")"; WEND="$(sed -n 's/^end=//p' <<<"$WREC")"
check "  it carries a start and an end, both epoch seconds" "yes" \
      "$(if [[ "$WSTART" =~ ^[0-9]+$ && "$WEND" =~ ^[0-9]+$ ]]; then echo yes; else echo no; fi)"
check "🔴 the start is the window the stop read, not the moment it wrote the file" "yes" \
      "$(if [[ "$WSTART" =~ ^[0-9]+$ && "$WEND" =~ ^[0-9]+$ ]] && (( WSTART <= WEND )); \
         then echo yes; else echo "no (start=$WSTART end=$WEND)"; fi)"
# [Co-developed with claude code -- Adam]
# And beside it the same window on CLOCK_MONOTONIC, for the P4 plane: the clock reads 5000.4 here.
WCLK="$(cat "$WINDIR/sim.window.clock" 2>/dev/null)"
wclk() { sed -n "s/^$1=//p" <<<"$WCLK"; }
check "🔴 the verified stop (helper app) left a clock record, tail pending" "pending" "$(wclk tail)"
check "  it belongs to that .window: the same wall start and end" "$WSTART $WEND" \
      "$(wclk wall_start) $(wclk wall_end)"
check "  its start was read from the live process, in this boot" "etimes boot-a" \
      "$(wclk start_src) $(wclk boot_id)"
check "  its end is the clock read after the stop"       "5000.400000 5000.400000" \
      "$(wclk mono_seen) $(wclk mono_end)"
# --- the reader: a LATER process, with nothing left to read the window from ----------------
# Without the record this is section 8's state exactly: no pidfile, no live process, a non-empty
# log in the helper's tree -> "the window is LOST", counted blind, rc 5.
OUT="$(FX_DEFAULT_KERNEL_DIR="$FIX/othertree" FX_PS="" inner 'residue_report sim; echo "B=$RESIDUE_BLIND"')"
has   "🔴 a later process still has a window for sim"    "sim    window" "$OUT"
hasnt "🔴 not 'the window is LOST' any more"             "the window is LOST" "$OUT"
has   "  and it names the file the window came from"     "$WINDIR/sim.window" "$OUT"
has   "  and says the window is closed, not open to now" "window closed" "$OUT"
has   "  nothing was counted as blind over it"           "B=0" "$OUT"
# --- the end is a bound, not decoration ---------------------------------------------------
# Written by hand HERE, and only here: the writer is asserted above from the product's own stop.
# This is the reader's side, and it needs a window that closed long enough ago for a rule to
# fall outside it -- which a stop that happened one second ago cannot give.
NOW_S="$(date +%s)"
mkdir -p "$WINDIR"
printf 'start=%s\nend=%s\nby=%s\n' "$(( NOW_S - 600 ))" "$(( NOW_S - 60 ))" "test" > "$WINDIR/sim.window"
mk_entries 300
OUT="$(FX_DEFAULT_KERNEL_DIR="$FIX/othertree" FX_PS="" inner 'residue_report sim; residue_verdict; echo "RC=$?"')"
has   "🔴 a rule installed INSIDE the closed window is listed" "pri=96" "$OUT"
check "  and that is residue -- rc 4"                    "4" "$(rc_of "$OUT")"
mk_entries 30
OUT="$(FX_DEFAULT_KERNEL_DIR="$FIX/othertree" FX_PS="" inner 'residue_report sim; residue_verdict; echo "RC=$?"')"
hasnt "🔴 a rule installed AFTER it closed is NOT this app's" "pri=96" "$OUT"
has   "  so the report says nothing arrived in that window" "no flow entry arrived during that window" "$OUT"
check "  and the verdict is clean -- rc 0"               "0" "$(rc_of "$OUT")"
# --- who clears it -------------------------------------------------------------------------
# A start supersedes the window its own last stop left: the record exists to answer for an app
# that is NOT running, and a bounded set of five files is the whole of the cleanup question.
spawn_fixture "$SIM_ARGV"; SIMFIX4="$FIXTURE_PID"
rm -f "$FIX/.test_run/pids"/app_*.pid
OUT="$(FX_START_PS="$SIMFIX4 $SIM_ARGV" inner 'app_start sim; echo "RC=$?"')"
check "a start of the same app -> rc 0"                  "0" "$(rc_of "$OUT")"
check "🔴 and it cleared the window its last stop left"  "no" \
      "$(if [[ -f "$WINDIR/sim.window" ]]; then echo yes; else echo no; fi)"
check "🔴 and the clock record beside it (P4)"            "no" \
      "$(if [[ -f "$WINDIR/sim.window.clock" ]]; then echo yes; else echo no; fi)"
kill -KILL "$SIMFIX4" 2>/dev/null
# The control: an app that was never stopped here has no record, and nothing invents one.
check "control: no record for an app nobody stopped"     "no" \
      "$(if [[ -f "$WINDIR/energy.window" ]]; then echo yes; else echo no; fi)"
rm -f "$FIX/othertree/.test_run/logs/app_sim.log"

section "12C. RESIDUE-1: a pidfile whose process is gone does NOT window to now"
# 🔴 Measured 2026-09-12. `.test_run/pids/app_viz.pid` was written on
# 2026-09-11 at 14:04:25; viz finished its own run and exited at 14:05:43 (`BUILD SUCCESS` in
# its own log, one `Starting ...` line in the whole file), and nothing removed the pidfile --
# `ndt apps stop` is the only path that removes one, and nobody ran it. Twelve hours later
# a live run brought up an OVS 4-host fabric and `ndt status --check` answered
#
#     residue        60 rule(s) inside an app window, 0 lock(s) HELD      -> rc 1
#
# The 60 were the fabric's OWN forwarding rules, installed by that same `ndt up` eighteen
# seconds earlier: app_started_at dated the app by the pidfile's mtime, residue_report left the
# right edge OPEN, and the report says in as many words that "anything installed in that window
# is listed, whoever installed it". A window with no right edge attributes the whole table.
#
# 2026-09-12: give the window a right edge from the app's own log. The pidfile is NOT removed here
# -- that is a different question.
rm -f "$FIX/.test_run/pids"/app_*.pid; rm -rf "$FIX/.test_run/apps"
rm -f "$FIX/.test_run/logs"/app_*.log
# A pid that is really gone, checked rather than assumed -- the same construction as 9B.
DEAD_TE="$(bash -c 'echo $$')"
if [[ "$DEAD_TE" =~ ^[0-9]+$ ]] && [[ ! -d "/proc/$DEAD_TE" ]]; then
    NOW12C="$(date +%s)"
    # The incident's own geometry: the pidfile is 12 hours old and the log stopped moving 100
    # seconds after it was written, which is where viz's `BUILD SUCCESS` is.
    echo "$DEAD_TE" > "$FIX/.test_run/pids/app_te.pid"
    touch -d "@$(( NOW12C - 43200 ))" "$FIX/.test_run/pids/app_te.pid"
    echo "BUILD SUCCESS" > "$FIX/.test_run/logs/app_te.log"
    touch -d "@$(( NOW12C - 43100 ))" "$FIX/.test_run/logs/app_te.log"
    # A rule installed five minutes ago: hours AFTER that log stopped, and therefore nobody's
    # residue. This is that run's 60 in miniature.
    mk_entries 300
    OUT="$(FX_PS="" FX_PORT_PIDS="" inner 'residue_report te; residue_verdict; echo "RC=$?"')"
    has   "🔴 the window has a right edge"                   "window closed at" "$OUT"
    hasnt "🔴 and does not run to now"                       "-> now" "$OUT"
    has   "  and it says where that edge came from"          "pid gone; app log mtime" "$OUT"
    hasnt "🔴 a rule installed after the app exited is not framed by it" "pri=96" "$OUT"
    has   "  so the report says nothing arrived in that window" "no flow entry arrived during that window" "$OUT"
    check "🔴 and the verdict is clean -- rc 0, not 4"       "0" "$(rc_of "$OUT")"
    # 🔴 THE CONTROL, and it is the whole reason the edge is the LOG's mtime and not the
    # pidfile's: a rule installed while the app was still writing IS inside the window. A fix
    # that sealed every dead app to a zero-length window would pass every assertion above and
    # fail this one.
    mk_entries 43150
    OUT="$(FX_PS="" FX_PORT_PIDS="" inner 'residue_report te; residue_verdict; echo "RC=$?"')"
    has   "🔴 control: a rule installed INSIDE the closed window is still listed" "pri=96" "$OUT"
    check "  and that is still residue -- rc 4"              "4" "$(rc_of "$OUT")"
    # That run's actual symptom, at the level it was seen: the `--check` row and its problem list.
    mk_entries 300
    ROW="$(FX_DEFAULT_KERNEL_DIR="$FIX/othertree" FX_PS="" FX_PORT_PIDS="" inner \
           'status_residue_row >/dev/null; echo "P=${#STATUS_RESIDUE_PROBLEMS[@]}"')"
    has   "🔴 --check raises no problem over a fabric it framed by accident" "P=0" "$ROW"
    # The other direction, and it must not be lost: a pidfile whose pid is ALIVE still windows
    # to now. Sealing a running app would report "nothing arrived" about an app that is
    # installing rules this second.
    TE_ARGV="/nonexistent/NDT-TEST-FIXTURE/Traffic-engineering-App.py"
    spawn_fixture "$TE_ARGV"; TEFIX="$FIXTURE_PID"
    echo "$TEFIX" > "$FIX/.test_run/pids/app_te.pid"
    OUT="$(FX_PS="$TEFIX $TE_ARGV" FX_PORT_PIDS="" inner 'residue_report te')"
    has   "🔴 control: a LIVE pid still windows to now"      "-> now" "$OUT"
    hasnt "  and nothing closed it"                          "window closed at" "$OUT"
    kill -KILL "$TEFIX" 2>/dev/null
    # 🔴 An app with no log at all cannot have its end dated. For this case the right edge is the
    # pidfile's own mtime, i.e. a zero-length window -- and the line has to say that nothing could
    # be attributed, because "no flow entry arrived during that window" over a window of zero
    # seconds is "did not look" reading as "looked, nothing there".
    echo "$DEAD_TE" > "$FIX/.test_run/pids/app_te.pid"
    touch -d "@$(( NOW12C - 43200 ))" "$FIX/.test_run/pids/app_te.pid"
    rm -f "$FIX/.test_run/logs/app_te.log"
    OUT="$(FX_PS="" FX_PORT_PIDS="" inner 'residue_report te; residue_verdict; echo "RC=$?"')"
    has   "🔴 no log -> the window has no extent, and the report says so" "zero-length window" "$OUT"
    hasnt "  nothing is attributed to it"                    "pri=96" "$OUT"
    has   "🔴 and that is NOT read as 'it left nothing'"     "NOT 'this app left nothing'" "$OUT"
    # 🔴 The LINE AFTER a window line is that window's own answer, and
    # tools/test_workflow/live_cells/stale_app_pidfile_does_not_frame_the_fabric.sh reads exactly
    # that adjacency. The could-not-check caveat above therefore prints ABOVE the window line,
    # never between it and the answer -- and the zero-length branch is the only one that prints a
    # caveat at all, so it is the only place the adjacency could have been broken.
    check "🔴 the line after the window line is still the window's answer" "yes" \
          "$(awk '/^  te +window /{getline n; if (n ~ /no flow entry arrived during that window/) print "yes"; else print "no: " n; exit}' <<<"$OUT")"
    # 🔴 A log OLDER than the pidfile is the same case, and it must not become a NEGATIVE
    # window: an end before the start excludes every rule there is while looking like an
    # answer. app_window_read refuses `e < s` for this reason; so does the seal.
    echo "stale" > "$FIX/.test_run/logs/app_te.log"
    touch -d "@$(( NOW12C - 50000 ))" "$FIX/.test_run/logs/app_te.log"
    OUT="$(FX_PS="" FX_PORT_PIDS="" inner 'residue_report te')"
    has   "🔴 a log older than the pidfile does not invert the window" "(0s wide;" "$OUT"
    has   "  and it is named as the same 'nothing can date the end' case" "zero-length window" "$OUT"
else
    note "could not get a provably dead pid (got '$DEAD_TE') -- 12C did NOT run."
    note "  that is 'not checked', not 'checked and fine'."
fi
rm -f "$FIX/.test_run/pids"/app_*.pid "$FIX/.test_run/logs"/app_te.log
mk_entries 300

section "12P. P4: the clock record is written by a verified stop only, and read by nothing else"
# [Co-developed with claude code -- Adam]
# `<app>.window.clock` carries a stop's window on CLOCK_MONOTONIC for the P4 plane. app_stop
# writes it beside the `.window` it has just written -- on a verified stop of either branch, and
# never on a stop that failed (rc 1) -- with tail=pending (nothing waited for the app's writes to
# drain). app_start removes it with the `.window`; registry_clear_stale, whose windows are file
# times, writes none. nsr's branch is driven with its channels stubbed and its verification
# answered by FX_VRC, so the cases are about where the record is written, not about stopping.
WINDIR="$FIX/.test_run/apps"
rm -rf "$WINDIR"; rm -f "$FIX/.test_run/pids"/app_*.pid
spawn_fixture "$SIM_ARGV"; NSRFIX="$FIXTURE_PID"
NSR_STOP='
pid_is_app() { return 0; }
app_probe() { APP_STATE=running; APP_LIVE_PIDS=('"$NSRFIX"'); APP_GROUP=""; APP_GROUP_STATE=""; }
app_survivors() { APP_SURVIVORS=(); APP_SURVIVOR_BLIND=""; }
app_pid_tied() { return 0; }
app_kill_pid() { return 0; }
app_log_writers() { echo writer; }
app_verify_stopped() { return "${FX_VRC:-0}"; }'
for vrc in 0 2; do
    rm -rf "$WINDIR"; echo "$NSRFIX" > "$FIX/.test_run/pids/app_nsr.pid"
    OUT="$(FX_VRC=$vrc inner "$NSR_STOP
app_stop nsr; echo \"RC=\$?\"")"
    check "  premise: nsr's stop, verification $vrc -> rc 0" "0" "$(rc_of "$OUT")"
    check "🔴 nsr's verified stop ($vrc) leaves a clock record, tail pending" "pending" \
          "$(sed -n 's/^tail=//p' "$WINDIR/nsr.window.clock" 2>/dev/null)"
    check "  and it belongs to the .window beside it ($vrc)" \
          "$(sed -n 's/^start=//p' "$WINDIR/nsr.window" 2>/dev/null) $(sed -n 's/^end=//p' "$WINDIR/nsr.window" 2>/dev/null)" \
          "$(sed -n 's/^wall_start=//p' "$WINDIR/nsr.window.clock" 2>/dev/null) $(sed -n 's/^wall_end=//p' "$WINDIR/nsr.window.clock" 2>/dev/null)"
done
rm -rf "$WINDIR"; echo "$NSRFIX" > "$FIX/.test_run/pids/app_nsr.pid"
OUT="$(FX_VRC=1 inner "$NSR_STOP
app_stop nsr; echo \"RC=\$?\"")"
check "  premise: nsr's stop that could not be verified -> rc 1" "1" "$(rc_of "$OUT")"
check "🔴 an rc-1 stop (nsr) writes no clock record"       "no" \
      "$(if [[ -e "$WINDIR/nsr.window.clock" ]]; then echo yes; else echo no; fi)"
rm -rf "$WINDIR"; echo "$NSRFIX" > "$FIX/.test_run/pids/app_sim.pid"
OUT="$(inner "$NSR_STOP
app_probe() { APP_STATE=running; APP_LIVE_PIDS=($NSRFIX); APP_SESSION_WITHOUT_PROCESS=0; }
app_wait_stopped() { return 1; }
app_stop sim; echo \"RC=\$?\"")"
check "  premise: sim's stop that never saw it go -> rc 1" "1" "$(rc_of "$OUT")"
check "🔴 an rc-1 stop (sim) writes no clock record"       "no" \
      "$(if [[ -e "$WINDIR/sim.window.clock" ]]; then echo yes; else echo no; fi)"
kill -KILL "$NSRFIX" 2>/dev/null
rm -f "$FIX/.test_run/pids"/app_*.pid
# registry_clear_stale: a stale pidfile's window is recorded, as a file time, with no clock record.
rm -rf "$WINDIR"
( : ) & DEADPID=$!; wait "$DEADPID" 2>/dev/null
echo "$DEADPID" > "$FIX/.test_run/pids/app_te.pid"; touch -d "@$(( $(date +%s) - 600 ))" "$FIX/.test_run/pids/app_te.pid"
printf 'the app wrote this\n' > "$FIX/.test_run/logs/app_te.log"
OUT="$(inner 'registry_clear_stale; echo "RC=$?"')"
check "  premise: registry_clear_stale recorded te's window" "yes" \
      "$(if [[ -f "$WINDIR/te.window" ]]; then echo yes; else echo "no: $OUT"; fi)"
check "🔴 registry_clear_stale writes no clock record"     "no" \
      "$(if [[ -e "$WINDIR/te.window.clock" ]]; then echo yes; else echo no; fi)"
# A pidfile reader beside a clock record: the record is not in .test_run/pids, and the window
# reader answers what it answered without it.
W1="$(inner 'app_window_read te')"
printf 'wall_start=1\nwall_end=2\nstart_src=etimes\nmono_start=1\nmono_seen=2\nmono_end=2\ntail=pending\nboot_id=boot-a\n' \
    > "$WINDIR/te.window.clock"
W2="$(inner 'app_window_read te')"
check "🔴 a .window.clock beside a .window does not change what app_window_read answers" "$W1" "$W2"
check "  and nothing of it is in .test_run/pids"         "" "$(ls "$FIX/.test_run/pids" | grep -F clock)"
check "  and the pidfile readers still find no app pidfile there" "" \
      "$(inner 'for f in "$REPO"/.test_run/pids/*.pid; do [[ -e "$f" ]] && echo "$f"; done')"
rm -rf "$WINDIR"; rm -f "$FIX/.test_run/logs/app_te.log"
check "🔴 no case in this suite reached a port (curl guard log is empty)" "" \
      "$(cat "$FIX/curl_guard.log" 2>/dev/null)"

section "13. this suite reaps its own fixtures"
check "no fixture survives this run"                     "0" "$(reap_fixtures)"
check "  and neither layer of the two-layer one does"    "0" "$(reap_two_layer)"

# --- done -------------------------------------------------------------------------------------
echo
echo "Ran $((PASS+FAIL)) checks, $FAIL failed"
[[ "$FAIL" -eq 0 ]] || exit 1
exit 0
