#!/usr/bin/env bash
#
# Do `ndt up` and `ndt down` tell the truth, and do they clean up after themselves?
#
# [Co-developed with claude code -- Adam]
#
# Four defects from 09-02/09-03, all of them about the same two commands:
#
# rollback (A-11)  A failed `ndt up ovs4` does not roll back. Measured 2026-09-02 23:36-23:39:
#     a sibling session's kernel took :8000
#     four seconds before the bring-up started; `ndt up` built Ryu (:8080/:6653/:6633) and a
#     15-process / 36-veth data plane, and only THEN did stack.sh's [3/3] refuse. `ndt up`
#     returned failure and left all of it running, with no kernel. Three minutes later the same
#     processes were still there. Two defects in one: the refusal ran after the machine had been
#     changed, and nothing undid what had been done.
#
# sweep-rc  `up_p4` sweeps an orphan bmv2 with `sudo -n "$LAB" cleanup >/dev/null 2>&1` and throws the
#     rc away, then builds on top of whatever survived. The orphan holds :3005x, the new fabric
#     cannot bind, and the operator sees an error that reads like a P4 pipeline problem.
#     `cmd_down`'s sweep has the same shape through a pipeline. Until G-9 this was invisible
#     rather than wrong -- every kill in the old cleanup was `|| true`, so it could not fail.
#
# verify-race  `ndt down`'s own verify is not synchronised with the sweep it verifies: it printed
#     "XX bmv2 switches: 5 still running" and "not clean", and `ps -eo comm=` counted 0 twenty
#     seconds later. The fabric was gone; the
#     verdict was taken before the machine had finished agreeing with it.
#
# helper-copy  `ndt:55` hard-codes LAB=/usr/local/sbin/ndtwin-lab, a root-owned COPY. The copy on this
#     machine is the 08-30 one (sha256 288b71cb...); tools/test_workflow/ndtwin-lab has moved
#     five commits since. So `ndt up`/`ndt down` run code that is not in this tree, and nothing
#     -- status, preflight, or any gate -- compares the two files or says a word.
#
# 🔴 THE DIRECTION THAT MATTERS. Each of these has an "obvious fix" that is worse than the
# defect, and every group below carries the case that catches it:
#   * refuse whenever a needed port is held  -> refuses every reuse of a running stack, and
#     every live P4 fabric (bmv2's :3005x is root-owned, so we cannot see its pid at all).
#   * roll back on any non-zero exit         -> destroys a stack that came up and merely failed
#     VERIFICATION, which is the state an operator most needs to look at.
#   * roll back everything you can find      -> tears down a fabric this run REUSED and did not
#     start, i.e. someone else's lab.
#   * wait until the machine looks clean     -> turns a real leftover into a green teardown,
#     which is the verify-race with the sign flipped and strictly worse than the false negative.
#
# Offline and fixture-driven, like tests/shell/test_ndt_status_check_baseline.sh: `ndt` is
# sourced through its own source seam, REPO/LAB/STACK are redirected into a temp dir, `sudo` and
# `sleep` are shell functions in this shell (a function shadows the command, so no production
# seam is needed for either), and stack.sh is a recording fake. No lab, no root, no port, no
# network. What is NOT stubbed is the point: preflight, the port table, the ownership test, the
# rollback, the bounded wait and the sha comparison all run for real.
#
# Env:  NDT_UNDER_TEST=<path>   (the mutation gate points this at a copy)
#       NTG_MODULE_UNDER_TEST=<path to ntg_config.py>   (the gate points this at its copy of the module)
#       TOPO_MODULE_UNDER_TEST=<path to topo_from_json.py>   (the same, for the module that compares models)
#       STACK_UNDER_TEST=<path to a stack.sh copy>   (only the cells that read stack.sh's own text; a red run uses it)
# Run:  bash tests/shell/test_ndt_up_down_robust.sh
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

PASS=0; FAIL=0; SKIP=0
t_ok()  { PASS=$((PASS+1)); printf '  ok       %s\n' "$1"; }
t_bad() { FAIL=$((FAIL+1)); printf '  FAILED   %s\n             %s\n' "$1" "$2"; }
check() { [[ "$2" == "$3" ]] && t_ok "$1" || t_bad "$1" "expected: [$2]  actual: [$3]"; }
has()   { grep -qF -- "$2" <<<"$3" && t_ok "$1" || t_bad "$1" "no match for '$2'"; }
hasnt() { grep -qF -- "$2" <<<"$3" && t_bad "$1" "unexpected '$2' in the output" || t_ok "$1"; }
section() { printf '\n%s\n' "$1"; }

FIX="$(mktemp -d "${TMPDIR:-/tmp}/ndt-updown-XXXXXX")"
trap 'chmod -R u+rwx "$FIX" 2>/dev/null; rm -rf "$FIX" "$FIX.outside"; kill ${HB33_PIDS:-} ${SP33_PIDS:-} $(cat "$FIX/spawned.pids" 2>/dev/null) 2>/dev/null' EXIT
export FIX
mkdir -p "$FIX/.test_run/pids" "$FIX/setting" "$FIX/p4_proxy/mininet" \
         "$FIX/p4_proxy/venv/bin" "$FIX/p4_proxy/p4_src/build" "$FIX/build/bin" "$FIX/tools/test_workflow"

# --- fixtures ---------------------------------------------------------------------------
# What preflight insists exists before it will let a bring-up start.
: > "$FIX/build/bin/ndtwin_kernel";            chmod +x "$FIX/build/bin/ndtwin_kernel"
: > "$FIX/p4_proxy/venv/bin/python";           chmod +x "$FIX/p4_proxy/venv/bin/python"
echo '{}' > "$FIX/p4_proxy/p4_src/build/ndtwin_switch.json"
echo 4 > "$FIX/p4_proxy/mininet/host_count_override"
echo '{"switches":[]}' > "$FIX/manifest.json"
# NTG's two config files, in the shape NTG ships them, with Mininet's CLI selected.
mkdir -p "$FIX/ntg/setting"
printf -- '---\ninventory:\n  plugin: SimpleInventory\n  options:\n    host_file: "./setting/Mininet.yaml"\n' > "$FIX/ntg/NTG.yaml"
printf -- '---\nMininet_Testbed:\n  data:\n    mode: "cli" \n' > "$FIX/ntg/setting/Mininet.yaml"

# [Co-developed with claude code -- Adam]
# A fixture model the fabric's own reader accepts: ten switches with dpids and addresses, inter-switch
# cables on distinct ports, and each host on a switch port of its own with its own address -- both
# directions of every edge stored, as the shipped models do. `ndt` asks p4_proxy/mininet/topo_from_json.py which
# model the fabric is built from and whether NDT_TOPO names the same network, and that reader skips a file it
# cannot parse; a fixture that is not a model would be "no model has this many hosts". The counts a cell reads
# (hosts, edges) are the two arguments, as before: edges = 2 * (cables + hosts).
mk_topo() {   # <file> <hosts> <edges>
    python3 - "$FIX/setting/$1" "$2" "$3" <<'PY'
import json, sys
p, h, e = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
cables = e // 2 - h
assert e % 2 == 0 and 0 <= cables <= 45 and h <= 250, (h, e)
nodes = [{"vertex_type": 0, "dpid": i + 1, "device_name": "s%d" % (i + 1), "bridge_name": "s%d" % (i + 1),
          "brand_name": "BMv2", "ip": ["192.168.123.%d" % (11 + i)], "mac": 0} for i in range(10)]
nodes += [{"vertex_type": 1, "dpid": 0, "device_name": "h%d" % (j + 1), "ip": ["10.0.0.%d" % (j + 1)],
           "mac": j + 1} for j in range(h)]
edges, port = [], {d: 0 for d in range(1, 11)}
def take(d):
    port[d] += 1
    return port[d]
pairs = [(a, b) for a in range(1, 11) for b in range(a + 1, 11)][:cables]
for a, b in pairs:
    pa, pb = take(a), take(b)
    edges.append({"src_dpid": a, "dst_dpid": b, "src_interface": pa, "dst_interface": pb})
    edges.append({"src_dpid": b, "dst_dpid": a, "src_interface": pb, "dst_interface": pa})
for j in range(h):
    sw = j % 4 + 1
    pt, ip = take(sw), ["10.0.0.%d" % (j + 1)]
    edges.append({"src_dpid": 0, "src_interface": 1, "src_ip": ip, "dst_dpid": sw, "dst_interface": pt,
                  "dst_ip": ["192.168.123.%d" % (10 + sw)]})
    edges.append({"src_dpid": sw, "src_interface": pt, "src_ip": ["192.168.123.%d" % (10 + sw)],
                  "dst_dpid": 0, "dst_interface": 1, "dst_ip": ip})
assert len(edges) == e
json.dump({"nodes": nodes, "edges": edges}, open(p, "w"))
PY
}
mk_topo StaticNetworkTopologyOVS_10Switches_4Hosts.json  4 40
mk_topo StaticNetworkTopologyP4_10Switches_4Hosts.json   4 40

# The two helper copies the helper-copy defect is about. Distinct contents, so their sha256s differ the way the
# installed 08-30 copy differs from this tree's.
mk_helpers() {   # <installed-content> <repo-content>;  "-" means "do not create the file"
    rm -f "$FIX/installed-ndtwin-lab" "$FIX/tools/test_workflow/ndtwin-lab"
    [[ "$1" == - ]] || printf '%s\n' "$1" > "$FIX/installed-ndtwin-lab"
    [[ "$2" == - ]] || printf '%s\n' "$2" > "$FIX/tools/test_workflow/ndtwin-lab"
}
mk_helpers "helper v2" "helper v2"

# A recording fake stack.sh. It plays the FIFO protocol `up_ovs` depends on (print the "[2/3]"
# banner, then block on stdin) so the real bring-up sequencing runs; every invocation is
# recorded and every exit status is scripted from a file.
cat > "$FIX/stack.sh" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FIX/stack.log"
rc_of() { cat "$FIX/rc.$1" 2>/dev/null || echo 0; }
case "$1 ${2:-}" in
    "up ovs")
        echo "[1/3] control plane (Ryu)"
        [[ -f "$FIX/stack_ovs_dies_early" ]] && exit 9
        # [Co-developed with claude code -- Adam] Section 33q: with ovs_marks present this stack.sh says who it is (before it prints
        # the banner ndt waits for), and says in a file if it ever gets past the read of its prompt.
        [[ -f "$FIX/ovs_marks" ]] && echo "$$" > "$FIX/ovs33.pid"
        # [Co-developed with claude code -- Adam] Section 32: held before the "[2/3]" banner, the way a stack.sh that is still
        # starting Ryu is. It says it is here on a FIFO, and if it ever gets past the read of its prompt (stdin: the FIFO's end
        # answers it) it says so in a file.
        if [[ -n "${FX_BLOCK_OVS:-}" ]]; then
            echo "$$" > "$FIX/ovs32.pid"
            echo "stack up ovs blocked" 1<>"$FX_SYNC32"
            # the prompt, as the real one reads it: from stdin, which is the FIFO ndt holds the write end of; its end answers it
            read -r -t 60 _
            echo proceeded > "$FIX/ovs32.proceeded"
            exit 9
        fi
        # [Co-developed with claude code -- Adam] Section 33t: what the real stack.sh does before it prints the banner: start and register
        # Ryu. stack.pre.hook is sourced in this shell, so a component it starts with `setsid ... &` is this stack.sh's own child.
        [[ -f "$FIX/stack.pre.hook" ]] && . "$FIX/stack.pre.hook"
        # [Co-developed with claude code -- Adam] FX_BANNER_LATE=<seconds>: the banner comes that much later (section 2).
        [[ -n "${FX_BANNER_LATE:-}" ]] && command sleep "$FX_BANNER_LATE"
        echo "[2/3] data plane (Mininet, needs sudo)"
        [[ -f "$FIX/stack_ovs_no_prompt" ]] && { sleep 0.05; exit 9; }
        [[ -f "$FIX/stack.up.hook" ]] && . "$FIX/stack.up.hook"
        read -r _ || true
        [[ -f "$FIX/ovs_marks" ]] && echo proceeded > "$FIX/ovs33.proceeded"
        echo "converged"
        exit "$(rc_of stack_up)" ;;
    "up p4")
        # [Co-developed with claude code -- Adam] The fabric id `ndt up p4` handed down (NDT_FABRIC_ID), for the cells of section 34.
        printf '%s\n' "${NDT_FABRIC_ID-UNSET}" > "$FIX/stack.fabric"
        # [Co-developed with claude code -- Adam] stack.up.hook is what this `up` leaves in the registry
        # (a started component, a replaced one, one that went): sourced, so a test writes it as shell.
        # [Co-developed with claude code -- Adam] the up marker's phase as stack.sh was reached (section 31).
        [[ -f "$FIX/.test_run/up.inflight" ]] && sed -n "s/^phase=//p" "$FIX/.test_run/up.inflight" >> "$FIX/stack.phases"
        # [Co-developed with claude code -- Adam] Section 32: held here, where the real stack.sh waits for its components.
        [[ -n "${FX_BLOCK_STACK_UP:-}" ]] && { echo "stack up p4 blocked" 1<>"$FX_SYNC32"; read -r -t 60 _ <>"$FX_BLOCK_STACK_UP"; }
        # [Co-developed with claude code -- Adam] The real `stack.sh up p4` reads one line at its Mininet prompt before it starts
        # anything, and `ndt` feeds that line through a pipe: a fake that exits without reading it can end before the line is written.
        read -r _ || true
        echo "[1/3] data plane"; echo "started"
        [[ -f "$FIX/stack.up.hook" ]] && . "$FIX/stack.up.hook"
        exit "$(rc_of stack_up)" ;;
    "stop"*)
        # `stack.sh stop <name>...`: signals what each named pidfile names and says so, as stop_one does.
        shift
        for n in "$@"; do
            [[ -f "$FIX/.test_run/pids/$n.pid" ]] || continue
            # [Co-developed with claude code -- Adam] "stopped" only for a process that was alive when the signal went (stop_one's rule: a
            # component that is already gone is reported by its exit status, not as stopped).
            p="$(cat "$FIX/.test_run/pids/$n.pid")"; alive=no
            if read -r l 2>/dev/null < "/proc/$p/stat"; then r="${l##*) }"; [[ "${r%% *}" == Z ]] || alive=yes; fi
            kill "$p" 2>/dev/null
            rm -f "$FIX/.test_run/pids/$n.pid"
            [[ "$alive" == yes ]] && echo "  stopped $n"
        done
        exit "$(rc_of stack_stop)" ;;
    "down"*)
        [[ -n "${FX_BLOCK_STACK_DOWN:-}" ]] && { echo "stack down blocked" 1<>"$FX_SYNC32"; read -r -t 60 _ <>"$FX_BLOCK_STACK_DOWN"; }
        # A1: what a teardown SAYS is a fixture too, not two hard-coded lines. `out.stack_down`
        # is how section 12 replays stack.sh cmd_down's real prose -- report_exit's two halves,
        # sweep_orphan_exits' registry line, the port table's consequence/remedy pair and the
        # crash sentence with its names line -- through ndt's own filter.
        if [[ -f "$FIX/out.stack_down" ]]; then cat "$FIX/out.stack_down"
        else echo "stopped kernel"; echo "stopped ryu"; fi
        exit "$(rc_of stack_down)" ;;
esac
exit 0
FAKE
chmod +x "$FIX/stack.sh"

# The scripted exit statuses and the reading sequences, reset between groups.
reset_fix() {
    rm -f "$FIX/rc."* "$FIX/out."* "$FIX/err."* "$FIX/sudo.log" "$FIX/stack.log" "$FIX/identity.calls" "$FIX/stack.fabric" "$FIX/fabric_id.seq" \
          "$FIX/stack_ovs_dies_early" "$FIX/stack_ovs_no_prompt" "$FIX/stack.up.hook" "$FIX/stack.pre.hook" "$FIX/ovs_marks" "$FIX/ovs33.pid" "$FIX/ovs33.proceeded" \
          "$FIX/topo_p4.seen" "$FIX/topo_ovs.seen" "$FIX/topo.phases" "$FIX/topo.stop.held" "$FIX/stack.phases" \
          "$FIX/bmv2.seq" "$FIX/mn.seq" "$FIX/topo.seq" "$FIX/.test_run/up.target" "$FIX/.test_run/up.unfinished"
    echo '{"switches":[]}' > "$FIX/manifest.json"
    rm -f "$FIX/.test_run/pids/"*
    : > "$FIX/sudo.log"; : > "$FIX/stack.log"
}
rc_for()  { printf '%s\n' "$2" > "$FIX/rc.$1"; }       # rc_for <verb|stack_up|stack_down> <rc>
out_for() { printf '%s\n' "$2" > "$FIX/out.$1"; }      # what the fake $LAB prints for <verb>
err_for() { printf '%s\n' "$2" > "$FIX/err.$1"; }      # what the fake $LAB prints on stderr for <verb>

# --- the seam ---------------------------------------------------------------------------
# `ndt` is sourced (it returns at its own source seam), then every reading that would describe
# THIS machine is answered by a fixture. LAB and STACK are assigned HERE, in the test's own
# shell, after sourcing -- `ndt` itself must keep hard-coding LAB, and ndtwin-lab's header says
# why (a root-owned NOPASSWD target must not let the caller choose what root runs).
STUBS='
REPO="'"$FIX"'"
HERE="'"$FIX"'/tools/test_workflow"
LAB="'"$FIX"'/installed-ndtwin-lab"
STACK="'"$FIX"'/stack.sh"
MANIFEST="'"$FIX"'/manifest.json"
CLAIM="$REPO/.test_run/lab.claim"; HANDOFF="$REPO/.test_run/lab.handoff"
# The two readings lab_kernel_dir() is built on, both redirected into the fixture so the tree
# comparison in preflight is answered here and never by this machine (#R5: /etc/ndtwin-lab.conf
# and a built-in constant naming the main checkout). lab_kernel_dir itself is NOT stubbed -- it
# is half of what section 6 is about. By default the lab acts in THIS fixture tree, which is
# the state every other section assumes; FX_LAB_KERNEL_DIR is how section 6 moves it away.
LAB_CONF="'"$FIX"'/etc/ndtwin-lab.conf"
LAB_DEFAULT_KERNEL_DIR="${FX_LAB_KERNEL_DIR:-'"$FIX"'}"
# [Co-developed with claude code -- Adam] The P4 ready line reads the NTG config to say what the
# topology pane holds; this fixture checkout is in `cli`, so no real NTG checkout decides it.
LAB_DEFAULT_NTG_DIR="'"$FIX"'/ntg"
# [Co-developed with claude code -- Adam] ...and the module that reads it is the one in this
# repo, not one beside the ndt under test: the mutation gate points NDT_UNDER_TEST at a bare copy
# of ndt with no p4_proxy/ next to it, so the path ndt takes to the module names nothing there
# (the same reason LABFILE below is the helper in this repo). Under that gate the module is the
# copy it keeps beside its ndt copy (NTG_MODULE_UNDER_TEST), so a mutation of the module is measured.
NTG_CONFIG_MODULE="'"${NTG_MODULE_UNDER_TEST:-$HERE/../../p4_proxy/mininet/ntg_config.py}"'"
# [Co-developed with claude code -- Adam] ...and the module that says which model the fabric is built from and whether
# another is the same network: this repo, or the copy the mutation gate keeps beside its ndt copy (TOPO_MODULE_UNDER_TEST).
TOPO_MODEL_MODULE="'"${TOPO_MODULE_UNDER_TEST:-$HERE/../../p4_proxy/mininet/topo_from_json.py}"'"
# [Co-developed with claude code -- Adam] The heartbeat pidfile and report are fixture paths (never
# present), so a heartbeat running on this machine cannot add a `heartbeat stop` to a teardown cell
# or a row to a status cell.
HB_PIDFILE="'"$FIX"'/run/heartbeat.pid"; HB_REPORT="'"$FIX"'/run/heartbeat.json"
# `sudo` and `sleep` are shell functions here, which shadow the commands for every caller in
# this shell -- including the ones inside ndt. No production seam, and no root.
sudo() {
    local a args=()
    for a in "$@"; do [[ "$a" == -n ]] && continue; args+=("$a"); done
    local prog="${args[0]:-}" verb="${args[1]:-none}"
    printf "%s %s\n" "${prog##*/}" "${args[*]:1}" >> "'"$FIX"'/sudo.log"
    # The real cleanup removes the manifest before it decides its own exit status, so the
    # fixture does too -- otherwise every teardown assertion here is red about a file the
    # sweep would have taken with it.
    [[ "$verb" == cleanup ]] && rm -f "'"$FIX"'/manifest.json"
    # ...and a topology start writes it back, immediately after the switches come up. The wait
    # loop in up_p4 requires both, so a fixture that removed it and never restored it would fail
    # every bring-up for a reason that has nothing to do with the case under test.
    [[ "$verb" == topo-start ]] && echo '{"switches":[]}' > "'"$FIX"'/manifest.json"
    # [Co-developed with claude code -- Adam] Section 31. The phase the up marker stood at when topo-start was reached; and the
    # hold of the two-process cell: this call tells the test through one FIFO that it is here, then waits for the test to say go
    # on another (read -t is the backstop if the test dies).
    [[ "$verb" == topo-start && -f "'"$FIX"'/.test_run/up.inflight" ]] && sed -n "s/^phase=//p" "'"$FIX"'/.test_run/up.inflight" >> "'"$FIX"'/topo.phases"
    if [[ "$verb" == topo-start && -n "${FX_BLOCK_TOPO_START:-}" ]]; then
        echo "A at topo-start" 1<>"$FX_TOPO_SYNC"
        read -r -t 60 _ <>"$FX_BLOCK_TOPO_START"
    fi
    # [Co-developed with claude code -- Adam] Section 32: the first topo-stop says it is here on the sync FIFO and waits (once).
    if [[ "$verb" == topo-stop && -n "${FX_BLOCK_TOPO_STOP:-}" && ! -e "'"$FIX"'/topo.stop.held" ]]; then
        : > "'"$FIX"'/topo.stop.held"
        echo "at topo-stop" 1<>"$FX_SYNC32"
        read -r -t 60 _ <>"$FX_BLOCK_TOPO_STOP"
    fi
    [[ -f "'"$FIX"'/out.$verb" ]] && cat "'"$FIX"'/out.$verb"
    [[ -f "'"$FIX"'/err.$verb" ]] && cat "'"$FIX"'/err.$verb" >&2
    [[ -f "'"$FIX"'/rc.$verb" ]] && return "$(cat "'"$FIX"'/rc.$verb")"
    return 0
}
# [Co-developed with claude code -- Adam] No real sleeping, with one exception: while up_ovs polls the background
# stack.sh output ($out) for its [2/3] banner and the banner is not there yet, a tick waits 20 ms. The poll is 90
# ticks, so a fake that is slow to start still gets about two seconds; a tick that waits for nothing gives it about
# 0.1 s. Once the banner is there (and in every other caller) the stub returns at once.
sleep() {
    [[ "${FUNCNAME[1]:-}" == up_ovs && -n "${out:-}" ]] && ! grep -q 2/3 "$out" 2>/dev/null && command sleep 0.02
    return 0
}
# Counters. A SEQUENCE file answers successive readings with successive values and then repeats
# the last one, which is the whole of the verify-race defect: the sweep has signalled the processes, the
# table has not caught up yet, and the next reading is different from this one. It is also how a
# fabric can be an orphan on one reading and a live fabric on the next, which is the sweep-rc branch.
seq_read() {   # seq_read <file> <default>
    local f="$1" v rest
    [[ -f "$f" ]] || { echo "$2"; return 0; }
    read -r v rest < "$f"
    [[ -n "${rest// /}" ]] && printf "%s\n" "$rest" > "$f"
    echo "${v:-$2}"
}
bmv2_count() { seq_read "'"$FIX"'/bmv2.seq" "${FX_BMV2:-0}"; }
mn_count()   { seq_read "'"$FIX"'/mn.seq"   "${FX_MN:-0}"; }
fabric_host_count() { echo "${FX_FABRIC_HOSTS:-4}"; }
# [Co-developed with claude code -- Adam] FX_TOPO_SESSION=refused is the look whose `ndtwin-lab status` call
# failed: lab_session answers 2, "cannot tell", which is neither a session nor its absence.
topo_session() { [[ "${FX_TOPO_SESSION:-}" == refused ]] && return 2; [[ -n "${FX_TOPO_SESSION:-}" ]]; }
foreign_claim() { :; }
in_flight() { :; }
guard_no_live_ovs() { return "${FX_GUARD_RC:-0}"; }
bmv2_binary() { echo fixture-bmv2; }
sample_rate() { echo 256; }
stale_pipeline() { return 1; }
source_ahead_of_build() { return 1; }
# [Co-developed with claude code -- Adam] What a running fabric was built from: the three readings the reuse
# decision asks. By default the fabric matches, so every cell that reuses one still tests what it tested;
# FX_FABRIC_IDENTITY is `match`, `differ <a,b,..>` or `unknown <why>`, FX_WANTED=none is a run whose inputs
# cannot be worked out, and FX_FABRIC_ID is what the record names (FX_FABRIC_ID_LATE: only on the second reading).
fabric_identity_wanted() {
    printf "wanted app=%s hosts=%s word=%s\n" "$1" "$2" "$3" >> "'"$FIX"'/identity.calls"
    [[ "${FX_WANTED:-}" == none ]] && return 1
    echo fixture-wanted
}
fabric_identity_running() { printf "running %s\n" "$1" >> "'"$FIX"'/identity.calls"; echo "${FX_FABRIC_IDENTITY:-match}"; }
fabric_id() {
    if [[ -n "${FX_FABRIC_ID_LATE:-}" ]]; then
        [[ -f "'"$FIX"'/fabric_id.seq" ]] || { : > "'"$FIX"'/fabric_id.seq"; return 0; }
        echo "$FX_FABRIC_ID_LATE"; return 0
    fi
    echo "${FX_FABRIC_ID:-}"
}
verify_p4() { return "${FX_VERIFY_RC:-0}"; }
app_probe() { APP_STATE=not-running; }
# The up-target comparison is the neighbour suite\x27s subject (test_ndt_status_check_baseline.sh),
# not this one\x27s. Neutralised so a --check exit code here is about the helper comparison.
check_up_target() { UP_TARGET_PROBLEMS=(); return "${FX_UT_RC:-0}"; }
ndt_sudo_report() { return 0; }
ndt_sudo_rows() { echo one-row; }
claim_line() { echo none; }
git_lines() { :; }
ovs_bridge_count() { echo "${FX_BRIDGES:-0}"; }
ovs_daemon_running() { [[ "${FX_BRIDGES:-0}" -gt 0 ]]; }
netem_count() { echo 0; }
port_open() { return 1; }
http_get_graph() { :; }
curl() { return 1; }
# Which ports are held, and by whom. ndt_port_listener_pids is the ONE reading the ownership
# test is built on, so it is the one the fixture controls: FX_HELD is "port:pid" pairs, and a
# pair with an empty pid is a listener whose owner this user cannot see (root-owned bmv2).
# FX_BLIND is ports whose probe answers 2, "cannot tell" (ports.sh: a udp row with no ss).
ndt_port_open() {
    local p="$1" e
    for e in ${FX_BLIND:-}; do [[ "$e" == "$p" ]] && return 2; done
    for e in ${FX_HELD:-}; do [[ "${e%%:*}" == "$p" ]] && return 0; done
    return 1
}
ndt_port_listener_pids() {
    local p="$1" e
    for e in ${FX_HELD:-}; do [[ "${e%%:*}" == "$p" ]] && { [[ -n "${e#*:}" ]] && echo "${e#*:}"; return 0; }; done
    return 0
}
'
# The pgid reading the ownership rule needs. `ndt` already has proc_pgid (it reads /proc/<pid>/stat
# rather than forking ps -- trap note 2), so that is the function the fixture answers, and a pid
# can be given a process group here without a process existing.
STUBS="$STUBS"'
proc_pgid() { local m; for m in ${FX_PGID:-}; do [[ "${m%%:*}" == "$1" ]] && { echo "${m#*:}"; return 0; }; done; return 1; }
'

drive() {   # drive <shell-code>  -> its output plus a trailing RC=<n>
    bash -c "source '$NDT' >/dev/null 2>&1
$STUBS
$1
echo \"RC=\$?\"" 2>&1
}
rc_of_out() { sed -n 's/^RC=//p' <<<"$1" | tail -1; }
ledger() { printf '%s\n' "$2" > "$FIX/.test_run/pids/$1.pid"; }   # ledger <component> <pid>

# ==========================================================================================
section "1. rollback (a): the cheap refusals are decided BEFORE the machine is touched"
# The measured collision, verbatim: :8000 held by a kernel this checkout did not start. On
# 09-02 that was discovered by stack.sh's [3/3], after Ryu and a 15-process fabric existed.
reset_fix
OUT="$(FX_HELD="8000:992261" drive 'preflight ovs')"
check "🔴 a foreign holder of :8000 refuses the bring-up"  "1"  "$(rc_of_out "$OUT")"
has   "  and names the port"                               ":8000" "$OUT"
has   "  and says it is not this checkout's"               "not part of this checkout" "$OUT"
has   "  and carries the row's consequence"                "the next 'up' measures the stray kernel" "$OUT"
has   "  and names where the late refusal used to happen"  "stack.sh would refuse at its [3/3]" "$OUT"
has   "  and says what to do about it"                     "ndt down" "$OUT"

# The reuse path, which is the reason the check was advisory-only before: our own running stack
# holds :8000, and refusing it would make `ndt up` on a live stack impossible.
reset_fix; ledger kernel 992261
OUT="$(FX_HELD="8000:992261" drive 'preflight ovs')"
check "🔴 :8000 held by OUR OWN kernel is not a refusal"   "0"  "$(rc_of_out "$OUT")"
hasnt "  and is not reported as foreign"                   "not part of this checkout" "$OUT"
has   "  it is still named, as residue"                    "residue" "$OUT"

# Same, one level less direct: the listener is a child of the recorded process group leader.
# start_bg setsids, so this is the ownership rule stack.sh's port_owner_verdict already uses.
reset_fix; ledger kernel 992261
OUT="$(FX_HELD="8000:992999" FX_PGID="992999:992261" drive 'preflight ovs')"
check "a listener in our recorded process group is ours"   "0"  "$(rc_of_out "$OUT")"

# 🔴 The control that stops "refuse whenever a needed port is held" from passing this group.
# bmv2 runs as root under ndtwin-lab, so `ss` shows us no pid for :30051 at all. Refusing on
# that would refuse every live P4 fabric -- the reuse path, again.
reset_fix
OUT="$(FX_HELD="30051:" drive 'preflight p4')"
check "🔴 a holder we cannot see is NOT refused"           "0"  "$(rc_of_out "$OUT")"
has   "  it is reported as unowned-as-far-as-we-can-tell"  "cannot see" "$OUT"
hasnt "  and never as foreign"                             "not part of this checkout" "$OUT"

# The plane column has to be honoured, or `ndt up ovs` starts refusing on P4-only leftovers.
reset_fix
OUT="$(FX_HELD="8081:777" drive 'preflight ovs')"
check "a P4-only port does not block an OVS bring-up"      "0"  "$(rc_of_out "$OUT")"
OUT="$(FX_HELD="8081:777" drive 'preflight p4')"
check "  and does block a P4 one"                          "1"  "$(rc_of_out "$OUT")"

# 🔴 The other direction: not simply always red.
reset_fix
OUT="$(drive 'preflight ovs')"
check "nothing held: preflight passes"                     "0"  "$(rc_of_out "$OUT")"
hasnt "  and says nothing about foreign holders"           "not part of this checkout" "$OUT"

section "2. rollback (b): a bring-up that fails after changing the machine takes it back down"
# up_ovs, the measured shape: Ryu started, the fabric built, then the kernel step failed.
reset_fix; rc_for stack_up 1; echo "0 14 0" > "$FIX/mn.seq"
OUT="$(drive 'up_ovs 4')"
check "a failed 'ndt up ovs4' exits non-zero"              "1"  "$(rc_of_out "$OUT")"
has   "  and rolls back"                                   "rollback" "$OUT"
has   "  naming what it had started"                       "this bring-up started" "$OUT"
has   "  stops what stack.sh started (Ryu)"                "stopped ryu" "$OUT"
SUDO="$(cat "$FIX/sudo.log")"; STACKLOG="$(cat "$FIX/stack.log")"
has   "  stops the topo session"                           "topo-stop" "$SUDO"
has   "  sweeps the data plane"                            "cleanup" "$SUDO"
has   "  and takes the control plane down through stack.sh" "down" "$STACKLOG"
# [Co-developed with claude code -- Adam] A rollback that finished puts the record back to what it
# found (this fixture had none); one that did not finish keeps it, so `ndt status --check` still has
# a baseline to compare the leftovers with.
hasnt "  a complete rollback does not keep the record"     "kept .test_run/up.target" "$OUT"
check "🔴 it puts the record back: none was there before" "no" "$( [[ -f "$FIX/.test_run/up.target" ]] && echo yes || echo no )"
# [Co-developed with claude code -- Adam] The same bring-up with the fake's [2/3] banner 0.3 s late, longer than the 0.1 s that
# up_ovs's 90-tick prompt poll lasts when every tick is a no-op. The suite's sleep stub gives that poll a real tick, so up_ovs
# waits, runs the fabric verb and fails where the cell above fails, at the kernel step. A stub that no longer recognises the
# poll (a renamed caller or variable in ndt) gives up at the prompt instead, and this cell goes red.
reset_fix; rc_for stack_up 1; echo "0 14 0" > "$FIX/mn.seq"
OUT="$(FX_BANNER_LATE=0.3 drive 'up_ovs 4')"
check "🔴 a banner later than the stubbed poll's 0.1 s is still waited for: the fabric verb runs, the kernel step fails" \
      "yes yes" "$(grep -q ovs-topo-4host "$FIX/sudo.log" && echo yes || echo no) $(grep -qF 'stack.sh up ovs exited 1' <<<"$OUT" && echo yes || echo no)"
reset_fix; rc_for stack_up 1; rc_for cleanup 1; echo "0 14 0" > "$FIX/mn.seq"
OUT="$(drive 'up_ovs 4')"
has   "🔴 an INCOMPLETE rollback keeps .test_run/up.target on purpose" "kept .test_run/up.target" "$OUT"
check "  the record really is still there"                 "yes" "$( [[ -f "$FIX/.test_run/up.target" ]] && echo yes || echo no )"

# 🔴 The control against "roll back on any non-zero exit". A stack that came UP and then failed
# its verification is the state an operator most needs to look at; tearing it down destroys the
# evidence and is not what the rollback defect asks for.
# The sequence is "0 10": no orphan on the reading that looks for one, ten switches on every
# reading after -- a bring-up that builds its own fabric, gets a stack, and then fails [3/3].
reset_fix; echo "0 10" > "$FIX/bmv2.seq"
OUT="$(FX_VERIFY_RC=1 drive 'up_p4')"
check "a bring-up that came up but did not verify is red"  "1"  "$(rc_of_out "$OUT")"
hasnt "🔴 and is NOT rolled back"                          "rollback" "$OUT"
SUDO="$(cat "$FIX/sudo.log")"
hasnt "  nothing is swept"                                 "cleanup" "$SUDO"

# 🔴 The control against "tear down everything you can find". This run REUSED a fabric it did
# not start; rolling that back is tearing down someone else's lab.
reset_fix; rc_for stack_up 1
OUT="$(FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 drive 'up_p4')"
check "a bring-up that reused a fabric still exits non-zero" "1" "$(rc_of_out "$OUT")"
has   "  and rolls back what it did start"                 "rollback" "$OUT"
SUDO="$(cat "$FIX/sudo.log")"
hasnt "🔴 but does NOT sweep the fabric it reused"         "cleanup" "$SUDO"
hasnt "  and does not stop its topo session"               "topo-stop" "$SUDO"

# Nothing started yet: a refusal before the first machine-changing step must not announce a
# rollback it did not need to do.
reset_fix
OUT="$(FX_HELD="8000:992261" drive 'up_ovs 4')"
check "a preflight refusal exits non-zero"                 "1"  "$(rc_of_out "$OUT")"
hasnt "  and does not claim to have rolled anything back"  "rollback" "$OUT"
SUDO="$(cat "$FIX/sudo.log")"
check "  the machine was not touched at all"               ""   "$SUDO"

# up_ovs's other reachable failure: stack.sh exits before the Mininet prompt. Ryu may already be
# up, so this is after the first machine-changing step.
reset_fix; touch "$FIX/stack_ovs_dies_early"
OUT="$(drive 'up_ovs 4')"
check "stack.sh exiting early is red"                      "1"  "$(rc_of_out "$OUT")"
has   "  and rolls back"                                   "rollback" "$OUT"
STACKLOG="$(cat "$FIX/stack.log")"
has   "  through stack.sh down"                            "down" "$STACKLOG"

# The fabric verb itself failing, in up_ovs: the tmux session may exist even so.
reset_fix; rc_for ovs-topo-4host 1
OUT="$(drive 'up_ovs 4')"
check "a failed ovs-topo-4host is red"                     "1"  "$(rc_of_out "$OUT")"
has   "  and rolls back"                                   "rollback" "$OUT"
SUDO="$(cat "$FIX/sudo.log")"
has   "  including the topo session it may have created"   "topo-stop" "$SUDO"

# A rollback that could not finish must say so rather than report a tidy machine.
reset_fix; rc_for stack_up 1; rc_for cleanup 1; out_for cleanup "  STILL RUNNING  simple_switch_grpc pid 4242"
echo "0 14 0" > "$FIX/mn.seq"
OUT="$(FX_BMV2=5 drive 'up_ovs 4')"
has   "an incomplete rollback says so"                     "rollback INCOMPLETE" "$OUT"
has   "  and names the survivor cleanup reported"          "STILL RUNNING" "$OUT"
hasnt "  and never claims the machine is back as it was"   "the machine is back to what it was" "$OUT"

section "3. sweep-rc: cleanup's exit status is read, not thrown away"
# up_p4 with an orphan bmv2 and no topo session -- the exact branch, ndt:803 on trunk.
# 🔴 The sequence is "3 10": three orphans on the reading that finds them, ten switches on every
# reading after -- i.e. a bring-up that would otherwise have gone all the way to green. Without
# it this case is red on trunk for the wrong reason (a fabric that never came up), and a red for
# the wrong reason proves nothing about the sweep.
reset_fix; rc_for cleanup 1; out_for cleanup "  STILL RUNNING  simple_switch_grpc pid 4242 (TERM and KILL both refused)"
echo "3 10" > "$FIX/bmv2.seq"
OUT="$(drive 'up_p4')"
check "🔴 a failed orphan sweep refuses the bring-up"      "1"  "$(rc_of_out "$OUT")"
has   "  and names the survivor"                           "STILL RUNNING" "$OUT"
has   "  and says why building on it misleads"             "looks like a P4 problem" "$OUT"
SUDO="$(cat "$FIX/sudo.log")"
hasnt "🔴 and no fabric is started on top of it"           "topo-start" "$SUDO"

# The other direction: a sweep that succeeds must not block anything.
reset_fix; rc_for cleanup 0
echo "3 10" > "$FIX/bmv2.seq"
OUT="$(drive 'up_p4')"
check "🔴 a successful orphan sweep is not turned into a refusal" "0" "$(rc_of_out "$OUT")"
SUDO="$(cat "$FIX/sudo.log")"
has   "  and the bring-up proceeds"                        "topo-start" "$SUDO"

# cmd_down's sweep: same shape, through a pipeline.
# [Co-developed with claude code -- Adam] With the closing line the real helper prints after a survivor.
reset_fix; rc_for cleanup 1; out_for cleanup "  STILL RUNNING  ntg_bmv2_topo pid 99
cleanup INCOMPLETE -- something above survived TERM and KILL"
OUT="$(drive 'cmd_down')"
check "🔴 'ndt down' is red when its sweep did not finish" "1"  "$(rc_of_out "$OUT")"
has   "  and names what survived"                          "STILL RUNNING" "$OUT"
has   "  saying the sweep itself failed"                   "cleanup exited 1" "$OUT"

reset_fix
OUT="$(drive 'cmd_down')"
check "🔴 and a clean teardown is still green"             "0"  "$(rc_of_out "$OUT")"
hasnt "  with no complaint about the sweep"                "cleanup exited" "$OUT"

section "4. verify-race: the teardown verify waits for the sweep it is verifying"
# The measured case: five bmv2 still in the table at the instant of the assertion, gone shortly
# after. Trunk asserts immediately and reports "5 still running / not clean".
reset_fix; echo "5 5 5 0" > "$FIX/bmv2.seq"
OUT="$(drive 'cmd_down')"
check "🔴 processes reaped just after the sweep are not a failure" "0" "$(rc_of_out "$OUT")"
has   "  and the wait is reported, not hidden"             "waited" "$OUT"
hasnt "  no false 'still running'"                         "bmv2 switches: 5 still running" "$OUT"
has   "  the assertion still ran"                          "bmv2 switches: 0" "$OUT"

# 🔴 The control against "wait until it looks clean". A process that never goes away must still
# be red, and the wait must be bounded.
reset_fix; echo "5" > "$FIX/bmv2.seq"
OUT="$(drive 'cmd_down')"
check "🔴 a process that never leaves is still RED"        "1"  "$(rc_of_out "$OUT")"
has   "  and the bound is stated"                          "not waiting further" "$OUT"
has   "  and the assertion reports what is there"          "still running" "$OUT"

# Nothing to wait for: no wait, and no line about one.
reset_fix
OUT="$(drive 'cmd_down')"
hasnt "a clean machine is not made to wait"                "waited" "$OUT"

# `ndt clean` on its own stays an instantaneous assertion -- it is the teardown ASSERTION, and
# a caller running it to ask "is the machine clean right now" must not be given a wait.
reset_fix; echo "5 0" > "$FIX/bmv2.seq"; rm -f "$FIX/manifest.json"
OUT="$(drive 'cmd_clean')"
check "🔴 'ndt clean' alone does not wait"                 "1"  "$(rc_of_out "$OUT")"
has   "  it answers about this instant"                    "bmv2 switches: 5 still running" "$OUT"

section "5. helper-copy: the installed helper is compared with this tree's, and named"
reset_fix; mk_helpers "helper 08-30" "helper trunk"
OUT="$(drive 'lab_version_report')"
check "a differing helper is reported"                     "1"  "$(rc_of_out "$OUT")"
has   "  naming the installed path"                        "/installed-ndtwin-lab" "$OUT"
has   "  naming the repo path"                             "tools/test_workflow/ndtwin-lab" "$OUT"
has   "  with both sha256 prefixes"                        "$(sha256sum "$FIX/installed-ndtwin-lab" | cut -c1-8)" "$OUT"
has   "  and the other one"                                "$(sha256sum "$FIX/tools/test_workflow/ndtwin-lab" | cut -c1-8)" "$OUT"
has   "  it says which copy actually runs"                 "run the INSTALLED copy" "$OUT"
has   "  and gives the install command verbatim"           "sudo install -o root -g root -m 755 tools/test_workflow/ndtwin-lab /usr/local/sbin/ndtwin-lab" "$OUT"

reset_fix; mk_helpers "helper same" "helper same"
OUT="$(drive 'lab_version_report')"
check "🔴 matching copies are green and quiet"             "0"  "$(rc_of_out "$OUT")"
hasnt "  no install advice when nothing needs installing"  "sudo install" "$OUT"

reset_fix; mk_helpers - "helper trunk"
OUT="$(drive 'lab_version_report')"
check "a missing installed helper is a problem"            "1"  "$(rc_of_out "$OUT")"
has   "  and is named as missing, not as a mismatch"       "is not installed" "$OUT"

reset_fix; mk_helpers "helper 08-30" -
OUT="$(drive 'lab_version_report')"
check "🔴 'could not compare' is not green"                "2"  "$(rc_of_out "$OUT")"
has   "  and says which side it could not read"            "could not compare" "$OUT"

# The three places the answer has to show up.
reset_fix; mk_helpers "helper 08-30" "helper trunk"
OUT="$(drive 'cmd_status')"
has   "'ndt status' prints it in the lab section"          "helper" "$OUT"
has   "  with the install command"                         "sudo install -o root -g root -m 755" "$OUT"

OUT="$(drive 'cmd_status --check')"
check "🔴 'ndt status --check' counts it as a problem"     "1"  "$(rc_of_out "$OUT")"
has   "  and lists it among the problems"                  "- the installed" "$OUT"
has   "  naming the path a reader can act on"              "tools/test_workflow/ndtwin-lab" "$OUT"

# 🔴 The other direction, on the same fixture: it is not simply always a problem.
reset_fix; mk_helpers "helper same" "helper same"
OUT="$(drive 'cmd_status --check')"
check "🔴 and matching copies leave --check green"         "0"  "$(rc_of_out "$OUT")"
hasnt "  with nothing in the problem list about it"        "- the installed" "$OUT"

reset_fix; mk_helpers "helper 08-30" "helper trunk"
OUT="$(drive 'preflight ovs')"
check "🔴 preflight WARNS and does not refuse"             "0"  "$(rc_of_out "$OUT")"
has   "  the operator is told before the run"              "helper" "$OUT"
has   "  and told what to do"                              "sudo install -o root -g root -m 755" "$OUT"

section "6. R5: 'ndt up' from a tree the lab does not act in is refused, and says why"
# The measured shape (2026-09-10): `ndt up p4 128` from a worktree
# built a 4-host fabric out of the MAIN checkout -- ndtwin-lab's KERNEL_DIR is a built-in
# constant -- under a 128-host kernel and proxy from the worktree. One `up`, two trees, two
# host counts; every structural check green; the only thing said about it was one line at
# [3/3] naming a host count and neither tree.
#
# The fixture is the two trees, with the two host counts of that night: this checkout says 4,
# the tree the lab acts in says 128.
mkdir -p "$FIX/other-tree/p4_proxy/mininet"
echo 128 > "$FIX/other-tree/p4_proxy/mininet/host_count_override"
ln -sfn "$FIX" "$FIX/self-link"

reset_fix; echo 4 > "$FIX/p4_proxy/mininet/host_count_override"
OUT="$(FX_LAB_KERNEL_DIR="$FIX/other-tree" drive 'up_p4')"
check "🔴 'ndt up p4' from a tree the lab does not act in is refused" "1" "$(rc_of_out "$OUT")"
has   "  this checkout's path, with ITS host count"        "$FIX  (host_count_override 4)" "$OUT"
has   "  the lab's tree, with ITS host count"              "$FIX/other-tree  (host_count_override 128)" "$OUT"
has   "  and where that second path came from"             "built-in default" "$OUT"
has   "🔴 the sentence that says which half comes from where, and both ways out" \
      "fabric would come from $FIX/other-tree, kernel/proxy from $FIX; run ndt from $FIX/other-tree or point the lab at $FIX" "$OUT"
# [Co-developed with claude code -- Adam] Moving the tree keeps the config's other lines: a one-line
# install over the file would drop every other key, and none has a built-in value since 2026-12-14.
has   "  and how root would move the lab's tree"           "change the KERNEL_DIR= line of $FIX/etc/ndtwin-lab.conf, as root, and keep its" "$OUT"
has   "  keeping the config's other lines"                 "other lines (user guide 3.3)." "$OUT"
hasnt "  and no command that overwrites the config file"   "/dev/stdin" "$OUT"
SUDO="$(cat "$FIX/sudo.log")"; STACKLOG="$(cat "$FIX/stack.log")"
check "🔴 nothing on the machine was touched"              ""   "$SUDO"
check "  no fabric was started"                            ""   "$STACKLOG"
check "  and no up.target was recorded"                    "no" "$( [[ -f "$FIX/.test_run/up.target" ]] && echo yes || echo no )"
hasnt "  it is a refusal, not a rollback"                  "rollback" "$OUT"

# The OVS plane goes through the same helper: ovs-topo-start and ovs-topo-4host derive their
# topology from the same KERNEL_DIR (ndtwin-lab's ovs_topo_script), so the refusal cannot be
# P4-only. Ryu is the first thing up_ovs starts, and it must not be started here.
reset_fix
OUT="$(FX_LAB_KERNEL_DIR="$FIX/other-tree" drive 'up_ovs 4')"
check "🔴 'ndt up ovs4' is refused for the same reason"    "1"  "$(rc_of_out "$OUT")"
has   "  naming the lab's tree"                            "$FIX/other-tree" "$OUT"
# 🔴 The two numbers are host_count_override, which is the P4 plane's knob and nothing else's:
# `ndt status` printed it on the OVS plane for weeks (D-2 / X-2) and it was read as an answer
# about OVS. On this plane the size is the verb, so the message has to say so itself.
has   "🔴 and says that knob is the P4 plane's, not what OVS builds" \
      "that knob is the P4 plane's" "$OUT"
STACKLOG="$(cat "$FIX/stack.log")"
check "  and Ryu is never started"                         ""   "$STACKLOG"

# Callable on its own, the way guard_no_live_ovs is: the whole decision, including "they are
# the same tree", is one function a test can ask directly.
reset_fix
OUT="$(FX_LAB_KERNEL_DIR="$FIX/other-tree" drive 'guard_lab_acts_in_this_tree')"
check "the guard answers on its own"                       "1"  "$(rc_of_out "$OUT")"

# 🔴 The other direction. Without these three the guard could refuse everything and every
# case above would still pass -- which is the N* widening this suite exists to catch.
reset_fix
OUT="$(drive 'guard_lab_acts_in_this_tree')"
check "🔴 the same tree is not a refusal"                  "0"  "$(rc_of_out "$OUT")"
hasnt "  and says nothing"                                 "does not act in this checkout" "$OUT"

reset_fix; echo "0 10" > "$FIX/bmv2.seq"
OUT="$(drive 'up_p4')"
check "🔴 and 'ndt up p4' still comes up in that tree"     "0"  "$(rc_of_out "$OUT")"
SUDO="$(cat "$FIX/sudo.log")"
has   "  the fabric really was built"                      "topo-start" "$SUDO"

# 🔴 It compares TREES, not strings: the same tree named through a symlink, and the same tree
# with a trailing slash, are the same tree. A string comparison passes every case above and
# then refuses every correctly-configured run on a machine where /etc/ndtwin-lab.conf writes
# the path in any other form -- which is how a guard against a silent wrong answer becomes a
# bring-up that cannot be made to work at all.
reset_fix
OUT="$(FX_LAB_KERNEL_DIR="$FIX/self-link" drive 'guard_lab_acts_in_this_tree')"
check "🔴 the same tree through a symlink is not a refusal" "0" "$(rc_of_out "$OUT")"
reset_fix
OUT="$(FX_LAB_KERNEL_DIR="$FIX/" drive 'guard_lab_acts_in_this_tree')"
check "🔴 the same tree with a trailing slash is not a refusal" "0" "$(rc_of_out "$OUT")"

section "7. R5: topo-start's output is printed, not discarded"
# ndtwin-lab prints "topo session started from <KERNEL_DIR>" on purpose -- its comment there
# says a whole round (measured 2026-08-30) ran two trees with no line of output that could have
# caught it. `ndt` then sent that line to /dev/null (ndt:1673 on trunk), so on 09-10 the same
# two-tree run produced nothing on screen naming either tree. The guard above only fires when
# the trees DIFFER; this line is what names the tree when they do not.
reset_fix; echo "0 10" > "$FIX/bmv2.seq"
out_for topo-start "topo session started from $FIX (attach: sudo tmux -L ndtwinlab attach -t topo)"
OUT="$(drive 'up_p4')"
check "a bring-up that starts a fabric is still green"     "0"  "$(rc_of_out "$OUT")"
has   "🔴 and the helper's 'which tree' line reaches the operator" \
      "topo session started from $FIX" "$OUT"

# The failure path keeps it too: what the helper said is the only evidence of why it refused.
reset_fix; rc_for topo-start 1; err_for topo-start "ndtwin-lab: topo bridge could not start"
echo "0 10" > "$FIX/bmv2.seq"
OUT="$(drive 'up_p4')"
check "a failed topo-start is still red"                   "1"  "$(rc_of_out "$OUT")"
has   "  and what the helper said is not swallowed"        "topo bridge could not start" "$OUT"
has   "  alongside ndt's own line"                         "topo-start failed" "$OUT"
check "  and the fabric stage of the rollback runs: topo-stop" "1" "$(grep -c ' topo-stop' "$FIX/sudo.log")"
# ...and the one failure that is somebody else's session: refused, the session is not stopped or swept.
reset_fix; rc_for topo-start 1; err_for topo-start "ndtwin-lab: topo session already running (topo-stop first)"
echo "0 10" > "$FIX/bmv2.seq"
OUT="$(drive 'up_p4')"
check "🔴 a topo-start refused because a session is there is rc 5, not a rolled-back failure" "5" "$(rc_of_out "$OUT")"
has   "  and what the helper said is not swallowed"        "topo session already running" "$OUT"
check "🔴 and that session is not stopped"                 "0" "$(grep -c ' topo-stop' "$FIX/sudo.log")"
check "🔴 nor swept"                                       "0" "$(grep -c ' cleanup' "$FIX/sudo.log")"

# ==========================================================================================
section "8. H4: a model of a DIFFERENT network is refused before anything is built"
# ==========================================================================================
# Measured live 2026-09-11 01:20 (FIXED-ISSUES G-23):
# `NDT_TOPO=setting/StaticNetworkTopologyP4_10Switches_128Hosts.json ndt up p4 4` was not
# refused. It printed `hosts 4` and the 128-host model on adjacent lines, built the 4-host
# fabric, wrote `hosts=4` and `model_hosts=128` into the same up.target, and hung in [2/3] for
# over 300 s with :8000 never opening -- the kernel was never started at all, and the proxy's
# log said `switch-entered was never acknowledged for [1..10] after 30 retries`.
#
# The escape hatch checked only that the file existed (`[[ -f "$NDT_TOPO" ]]`). Two guards now:
# topo_for_hosts, which is where the hatch is, and record_up_target, which is the one place
# every plane and every model path passes through and the function that was writing both
# numbers side by side without comparing them.
reset_fix
mk_topo StaticNetworkTopologyP4_10Switches_128Hosts.json 128 288
T128="$FIX/setting/StaticNetworkTopologyP4_10Switches_128Hosts.json"
T4="$FIX/setting/StaticNetworkTopologyP4_10Switches_4Hosts.json"

OUT="$(NDT_TOPO="$T128" drive 'topo_for_hosts 4 p4; echo "TRC=$? REFUSAL=[$TOPO_REFUSAL]"')"
has   "  🔴 rc 3 -- a real file, for the wrong network"    "TRC=3" "$OUT"
has   "  and the reason names both counts"                 "4 host(s) asked for on the p4 plane, 128 declared" "$OUT"
has   "  and the file"                                     "$T128" "$OUT"
hasnt "  🔴 and the model path is NOT printed for a caller to use" "REFUSAL=[]" "$OUT"

# 🔴 The whole bring-up, from the argv typed in that run. The refusal is above the claim check, the
# in-flight check and preflight, so nothing on the machine has been read yet, let alone changed.
reset_fix
OUT="$(NDT_TOPO="$T128" drive 'up_p4 4')"
check "  🔴 'ndt up p4 4' with a 128-host NDT_TOPO is refused" "5" "$(rc_of_out "$OUT")"
has   "  and says what it is refusing"                     "refusing to build" "$OUT"
has   "  naming a model of a different network"            "names a model of a different network" "$OUT"
# The numbers reach the OPERATOR, not only TOPO_REFUSAL. They travel out of a command
# substitution to get here, and F8 is what happens when a fix forgets that: `topo="$(...)"`
# left the reason empty in up_p4's shell and this line printed its fallback, naming nothing.
has   "  🔴 and the refusal names both counts, not a fallback" \
      "4 host(s) asked for on the p4 plane, 128 declared" "$OUT"
has   "  and where the fabric's number comes from"         "host_count_override" "$OUT"
has   "  and how to make the two agree"                    "ndt up p4 <n>" "$OUT"
check "  🔴 and NOTHING was built: no topo-start, no cleanup" "" "$(cat "$FIX/sudo.log")"
check "  🔴 and no baseline was written"                   "absent" \
      "$([[ -f "$FIX/.test_run/up.target" ]] && echo present || echo absent)"

# record_up_target is the second guard, and the general one: it refuses the same pair even when
# it is handed to it directly, which is the shape any later escape hatch would arrive in.
reset_fix
OUT="$(drive "record_up_target p4 4 '$T128'")"
check "  🔴 record_up_target refuses hosts=4 against model_hosts=128" "5" "$(rc_of_out "$OUT")"
has   "  and says they are different networks"             "different networks" "$OUT"
has   "  quoting the two fields it would have written"     "hosts=4, model_hosts=128" "$OUT"
check "  🔴 and writes no file"                            "absent" \
      "$([[ -f "$FIX/.test_run/up.target" ]] && echo present || echo absent)"

# 🔴 THE CONTROLS. "Refuse whenever NDT_TOPO is set" would satisfy every check above and remove
# the escape hatch the user guide documents (doc/2026-11-05_user-guide.md, section 4.4).
reset_fix
OUT="$(NDT_TOPO="$T4" drive 'topo_for_hosts 4 p4; echo "TRC=$?"')"
has   "  🔴 a MATCHING NDT_TOPO is still honoured"         "TRC=0" "$OUT"
has   "  and its path is what comes back"                  "$T4" "$OUT"
OUT="$(drive 'topo_for_hosts 4 p4; echo "TRC=$?"')"
has   "  🔴 and with no NDT_TOPO the glob still answers"   "TRC=0" "$OUT"
has   "  with the 4-host model"                            "StaticNetworkTopologyP4_10Switches_4Hosts.json" "$OUT"
# The glob branch answers "no such model" with rc 0 and an EMPTY line, and both callers test
# the string. Left exactly as it was -- what must not happen is that answer becoming rc 3, which
# would send an operator looking for an NDT_TOPO they never set.
OUT="$(drive 'topo_for_hosts 7 p4; echo "TRC=$?"')"
has   "  a size no model has is rc 0 with nothing, as before" "TRC=0" "$OUT"
hasnt "  🔴 and never rc 3 -- there is no NDT_TOPO to blame"  "TRC=3" "$OUT"
hasnt "  and no model is named"                            "StaticNetworkTopology" "$OUT"
OUT="$(NDT_TOPO="$FIX/setting/does-not-exist.json" drive 'topo_for_hosts 4 p4; echo "TRC=$?"')"
has   "  a missing NDT_TOPO file is still rc 1, not 3"     "TRC=1" "$OUT"
reset_fix
OUT="$(drive "record_up_target p4 4 '$T4'")"
check "  🔴 and a matching pair is still recorded"         "0" "$(rc_of_out "$OUT")"
check "  the baseline is there"                            "present" \
      "$([[ -f "$FIX/.test_run/up.target" ]] && echo present || echo absent)"

# 🔴 A model whose hosts cannot be counted is WARNED about and then built: NDT_TOPO exists for
# models that do not follow the conventions, and "I could not count them" is not evidence of a
# mismatch. What it must not do is look like a comparison that passed.
reset_fix
printf 'not json at all\n' > "$FIX/setting/unreadable.json"
OUT="$(NDT_TOPO="$FIX/setting/unreadable.json" drive 'topo_for_hosts 4 p4; echo "TRC=$?"')"
has   "  an uncountable model is not refused"              "TRC=0" "$OUT"
has   "  🔴 but the missing comparison is said out loud"   "was NOT compared against it" "$OUT"
# 🔴 warn() writes to STDOUT (ndt:102) and this function's stdout IS the model path, so a
# warning printed the ordinary way becomes part of the filename. This is that cell.
OUT="$(NDT_TOPO="$FIX/setting/unreadable.json" bash -c "source '$NDT' >/dev/null 2>&1
$STUBS
topo_for_hosts 4 p4" 2>/dev/null)"
check "  🔴 and the warning does not land in the model path" "$FIX/setting/unreadable.json" "$OUT"

# ------------------------------------------------------------------------------------------
# [Co-developed with claude code -- Adam]
# 🔴 THE SAME HOST COUNT IS NOT THE SAME NETWORK. On the P4 plane the fabric is built by a root process
# that never sees the operator's environment, from the model in setting/ that has the asked-for host
# count; the kernel and the proxy's sFlow/LLDP view load NDT_TOPO. `ndt` compared the two by host
# count only, so a model of another wiring with the same number of hosts ended `up. ready` with a twin
# that described a network that was not there. Observed twice per shape on a P4 lab: a cable gone, two
# switch ports swapped, a host named differently, two cables on one port, and the OVS family's model.
#
# The fabric's model here is the shipped one, copied over the stand-in above, so the five shapes are made
# of what a fabric is really built from; they and the copy that must still be honoured are kept in a
# directory of their own, outside setting/ and outside the fixture checkout.
reset_fix
REALSET="$HERE/../../setting"
cp "$REALSET/StaticNetworkTopologyP4_10Switches_4Hosts.json" "$FIX/setting/"
OUTSIDE="$FIX.outside"; rm -rf "$OUTSIDE"; mkdir -p "$OUTSIDE"
python3 - "$REALSET/StaticNetworkTopologyP4_10Switches_4Hosts.json" "$OUTSIDE" <<'PY'
import copy, json, sys
base = json.load(open(sys.argv[1])); out = sys.argv[2]
def cable(m, a, b):
    es = [e for e in m["edges"] if {(e.get("src_dpid"), e.get("src_interface")), (e.get("dst_dpid"), e.get("dst_interface"))} == {a, b}]
    assert len(es) == 2
    return es
def save(name, m): json.dump(m, open("%s/%s" % (out, name), "w"))
save("m_copy.json", copy.deepcopy(base))
m = copy.deepcopy(base)                       # a cable gone
for e in cable(m, (1, 1), (5, 1)): m["edges"].remove(e)
save("m_e1.json", m)
# s1's ports 1 and 2 swapped
m2 = copy.deepcopy(base)
for e in m2["edges"]:
    if (e.get("src_dpid"), e.get("src_interface")) == (1, 1) and e["dst_dpid"] == 5: e["dst_dpid"], e["dst_interface"] = 6, 1
    elif (e.get("dst_dpid"), e.get("dst_interface")) == (1, 1) and e["src_dpid"] == 5: e["src_dpid"], e["src_interface"] = 6, 1
    elif (e.get("src_dpid"), e.get("src_interface")) == (1, 2) and e["dst_dpid"] == 6: e["dst_dpid"], e["dst_interface"] = 5, 1
    elif (e.get("dst_dpid"), e.get("dst_interface")) == (1, 2) and e["src_dpid"] == 6: e["src_dpid"], e["src_interface"] = 5, 1
save("m_e1b.json", m2)
m = copy.deepcopy(base)                       # a host the twin would name hz
next(n for n in m["nodes"] if n.get("ip") == ["10.0.0.4"])["device_name"] = "hz"
save("m_e2.json", m)
m = copy.deepcopy(base)                       # two cables on s1 port 1
for e in m["edges"]:
    if (e.get("src_dpid"), e.get("src_interface")) == (1, 2): e["src_interface"] = 1
    if (e.get("dst_dpid"), e.get("dst_interface")) == (1, 2): e["dst_interface"] = 1
save("m_e3.json", m)
m = copy.deepcopy(base)                       # nicknames and declared bandwidths: not the network
for n in m["nodes"]: n["nickname"] = "x" + str(n.get("nickname"))
for e in m["edges"]: e["link_bandwidth_bps"] = 100000000
save("m_meta.json", m)
PY
cp "$REALSET/StaticNetworkTopologyOVS_10Switches_4Hosts.json" "$OUTSIDE/m_e6.json"
cp "$REALSET/StaticNetworkTopologyOVS_10Switches_8Hosts.json" "$OUTSIDE/m_ovs8.json"

# What a refusal must leave alone: the host-count knob and everything under .test_run (the record,
# the claim note, the pid ledger), as one digest.
snapshot() { ( cd "$FIX" && { cat p4_proxy/mininet/host_count_override; find .test_run -type f 2>/dev/null | sort | xargs -r sha256sum; } | sha256sum ); }

refused_shape() {   # <what it is> <file> <size> <sentences the refusal must contain>...
    local what="$1" f="$2" size="$3"; shift 3
    reset_fix
    local before after; before="$(snapshot)"
    OUT="$(NDT_TOPO="$f" drive "up_p4 $size")"; after="$(snapshot)"
    check "  🔴 $what: 'ndt up p4 $size' is refused, rc 5"     "5" "$(rc_of_out "$OUT")"
    has   "  $what: it says the model is of a different network" "names a model of a different network" "$OUT"
    local x; for x in "$@"; do has "  $what: and names '$x'" "$x" "$OUT"; done
    check "  🔴 $what: NOTHING was built: no topo-start, no cleanup" "" "$(cat "$FIX/sudo.log")"
    check "  $what: no fabric was asked for"                   "" "$(cat "$FIX/stack.log")"
    check "  $what: the knob, the record and the note are byte-identical" "$before" "$after"
}
BASEFILE="StaticNetworkTopologyP4_10Switches_4Hosts.json"
refused_shape "a cable missing"              "$OUTSIDE/m_e1.json"  4 "s1 port 1" "$BASEFILE"
refused_shape "two switch ports swapped"     "$OUTSIDE/m_e1b.json" 4 "s1 port 1" "s1 port 2" "$BASEFILE"
refused_shape "a host named another way"    "$OUTSIDE/m_e2.json"  4 "host 10.0.0.4" "named h4" "hz in m_e2.json" "$BASEFILE"
refused_shape "two cables on one port"       "$OUTSIDE/m_e3.json"  4 "not a model the fabric could build" "used by two links" "$BASEFILE"
refused_shape "the OVS family's model"       "$OUTSIDE/m_e6.json"  4 "brand BMv2 in" "OVS in m_e6.json" "$BASEFILE"
# A size setting/ has no P4 model of: the fabric cannot be built from NDT_TOPO either, so it is not honoured.
refused_shape "a model for a size setting/ has no P4 model of" "$OUTSIDE/m_ovs8.json" 8 \
              "none has 8 host(s)" "NDT_TOPO cannot change that" "derive one into setting/"
# ...and the way out the refusal names is the one that works: drop NDT_TOPO and the same bring-up is refused for the missing model.
reset_fix
OUT="$(drive 'up_p4 8')"
check "  and without NDT_TOPO the same size is the 'no model' refusal, as before" "1" "$(rc_of_out "$OUT")"
hasnt "  ...and with no OVS model of 8 hosts it prints NO derive command" "derive_p4_topology_json.py" "$OUT"

# [Co-developed with claude code -- Adam]
# 🔴 The derive command's source is the OVS model OF THE SAME SIZE. It used to be the 128-host Mininet model for every
# size: following it wrote a 128-host model named ..._8Hosts.json, which is never found for 8, and the same refusal
# came back. With the OVS model of 8 hosts in setting/, the advice names it, and its output is named for 8.
mk_topo StaticNetworkTopologyOVS_10Switches_8Hosts.json 8 56
reset_fix
OUT="$(drive 'up_p4 8')"
check "  🔴 with an OVS model of 8 hosts: 'ndt up p4 8' is still the 'no model' refusal, rc 1" "1" "$(rc_of_out "$OUT")"
has   "  🔴 the advice derives from that model"              "setting/StaticNetworkTopologyOVS_10Switches_8Hosts.json" "$OUT"
has   "  into a P4 model named for 8 hosts"                  "setting/StaticNetworkTopologyP4_10Switches_8Hosts.json" "$OUT"
hasnt "  🔴 and never from the 128-host Mininet model"       "StaticNetworkTopologyMininet_10Switches.json" "$OUT"
check "  the refusal built nothing"                          "" "$(cat "$FIX/sudo.log")"
# A size with no OVS model either: nothing to run, and the sizes that do ship are listed.
reset_fix
OUT="$(drive 'up_p4 12')"
check "  🔴 a size no OVS model has: refused, rc 1"          "1" "$(rc_of_out "$OUT")"
has   "  and says so"                                        "no model of 12 hosts ships in" "$OUT"
hasnt "  🔴 and prints no derive command"                    "derive_p4_topology_json.py" "$OUT"
has   "  it lists the P4 sizes that ship"                    "hosts in the P4 models in setting/:  4, 128" "$OUT"
has   "  and the OVS sizes"                                  "hosts in the OVS models in setting/: 4, 8" "$OUT"
rm -f "$FIX/setting/StaticNetworkTopologyOVS_10Switches_8Hosts.json"

# 🔴 THE CONTROLS: refusing every NDT_TOPO other than setting/'s own file would satisfy every cell above and
# remove what NDT_TOPO is for -- naming a copy, or a file with other metadata, of the network the fabric builds.
reset_fix; echo "0 10" > "$FIX/bmv2.seq"
OUT="$(NDT_TOPO="$OUTSIDE/m_copy.json" drive 'up_p4 4')"
check "  🔴 a byte copy outside setting/ is honoured: 'ndt up p4 4' comes up" "0" "$(rc_of_out "$OUT")"
has   "  and the fabric really was built"                    "topo-start" "$(cat "$FIX/sudo.log")"
check "  and the record names the copy"                      "topology=$OUTSIDE/m_copy.json" \
      "$(grep '^topology=' "$FIX/.test_run/up.target" 2>/dev/null)"
OUT="$(NDT_TOPO="$OUTSIDE/m_copy.json" drive 'topo_for_hosts 4 p4; echo "TRC=$?"')"
has   "  🔴 topo_for_hosts says rc 0 for it"                 "TRC=0" "$OUT"
has   "  with the copy's own path"                           "$OUTSIDE/m_copy.json" "$OUT"
OUT="$(NDT_TOPO="$OUTSIDE/m_meta.json" drive 'topo_for_hosts 4 p4; echo "TRC=$?"')"
has   "  🔴 nicknames and declared bandwidths are not the network: honoured" "TRC=0" "$OUT"
OUT="$(NDT_TOPO="$FIX/setting/$BASEFILE" drive 'topo_for_hosts 4 p4; echo "TRC=$?"')"
has   "  and the fabric's own model, named by NDT_TOPO, is honoured" "TRC=0" "$OUT"

# The comparison is the P4 plane's: OVS is built by its own verb, and a package's model IS the fabric's.
OUT="$(NDT_TOPO="$OUTSIDE/m_e1.json" drive 'topo_for_hosts 4 ovs; echo "TRC=$?"')"
has   "  the OVS plane does not compare wiring (its verb builds the fabric)" "TRC=0" "$OUT"
OUT="$(NDT_TOPO="$OUTSIDE/m_e1.json" drive 'topo_for_hosts 4 p4 package; echo "TRC=$?"')"
has   "  🔴 and a package's own model is not compared with setting/'s" "TRC=0" "$OUT"

# [Co-developed with claude code -- Adam]
# 🔴 THE TWO PLACES WHERE THE COMPARISON CANNOT RUN: the model lookup fails, or the diff answers neither "same"
# nor "differs". NDT_TOPO is then honoured -- the existing rule for a model whose hosts cannot be counted -- but
# SAID, on stderr: topo_for_hosts' stdout IS the model path, so a warning on stdout would become part of the
# file name, and one that is not printed makes a comparison that did not happen look like one that passed.
# A stand-in for the module answers as scripted (FAKE_TOPO): the lookup fails, or the diff exits 2.
cat > "$FIX/fake_topo.py" <<'PY'
import os, sys
mode = os.environ.get("FAKE_TOPO", "")
if sys.argv[1] == "fabric-model":
    if mode == "fm-fails":
        sys.exit(3)
    print(os.path.join(sys.argv[2], "StaticNetworkTopologyP4_10Switches_4Hosts.json"))
    sys.exit(0)
sys.exit(2)
PY
tfh_split() {   # tfh_split <FAKE_TOPO mode> <NDT_TOPO> -- stdout (path, TRC) to $FIX/tfh.out, stderr to $FIX/tfh.err
    FAKE_TOPO="$1" NDT_TOPO="$2" bash -c "source '$NDT' >/dev/null 2>&1
$STUBS
TOPO_MODEL_MODULE='$FIX/fake_topo.py'
topo_for_hosts 4 p4; echo \"TRC=\$?\"" > "$FIX/tfh.out" 2> "$FIX/tfh.err"
}
for MODE in fm-fails diff-fails; do
    case "$MODE" in
        fm-fails)   WHAT="the model lookup fails" ;;
        diff-fails) WHAT="the diff answers neither 0 nor 1" ;;
    esac
    tfh_split "$MODE" "$OUTSIDE/m_e1.json"
    check "  🔴 $WHAT: the model path is on stdout and nothing else, rc 0" \
          "$OUTSIDE/m_e1.json"$'\n'"TRC=0" "$(cat "$FIX/tfh.out")"
    has   "  🔴 $WHAT: and the missing comparison is said, on stderr" "was NOT compared" "$(cat "$FIX/tfh.err")"
    reset_fix; echo "0 10" > "$FIX/bmv2.seq"
    OUT="$(NDT_TOPO="$OUTSIDE/m_e1.json" FAKE_TOPO="$MODE" drive "TOPO_MODEL_MODULE='$FIX/fake_topo.py'
up_p4 4")"
    check "  🔴 $WHAT: 'ndt up p4 4' builds, rc 0" "0" "$(rc_of_out "$OUT")"
    has   "  $WHAT: and it was built" "topo-start" "$(cat "$FIX/sudo.log")"
    has   "  $WHAT: and the operator is told" "was NOT compared" "$OUT"
done

# The fabric's model is looked up in the fixture's setting/, so a different model there is the one compared.
reset_fix
rm -rf "$OUTSIDE"
mk_topo StaticNetworkTopologyP4_10Switches_4Hosts.json 4 40

# ==========================================================================================
section "9. H3: a bring-up that overlaps a teardown is refused, on BOTH planes"
# ==========================================================================================
# Measured live 2026-09-11 (FIXED-ISSUES G-24): a second `ndt up p4`
# 13 s after a backgrounded `ndt down` printed `ok already up: 10 switches, 4 hosts, reusing`,
# then PASSED `ok model matches fabric` with the fabric mid-SIGTERM, and the teardown went on to
# name that run's own kernel and proxy as residue and advise `ndt down --deep`. On OVS the same
# overlap was refused one second in, by mn_count. The difference is not care: bmv2 is root-owned
# and its ports look identical coming up and going down, so on P4 there was nothing to read. The
# teardown now records that it is running, and preflight refuses on the record.
reset_fix
DM="$FIX/.test_run/down.inflight"

# A live teardown: this test's own shell is the pid, so it is certainly alive.
printf 'pid=%s\nat=2026-09-11T01:26:11+0800\nby=owner-a\n' "$$" > "$DM"
OUT="$(drive 'preflight p4')"
check "  🔴 P4 preflight refuses while a teardown runs"  "5" "$(rc_of_out "$OUT")"
has   "  and says what it is refusing"                   "an 'ndt down' from this checkout is still running" "$OUT"
has   "  naming the pid that is doing it"                "pid $$" "$OUT"
has   "  and when it started"                            "2026-09-11T01:26:11+0800" "$OUT"
has   "  🔴 and what the overlap actually does"          "REUSES the fabric" "$OUT"
has   "  quoting what [1/3] said on 09-11"               "already up: 10 switches, reusing" "$OUT"
has   "  and the remedy"                                 "wait for it to finish" "$OUT"
OUT="$(drive 'preflight ovs')"
check "  and OVS preflight refuses too"                  "5" "$(rc_of_out "$OUT")"
# The whole bring-up, not just the predicate: nothing may be built.
reset_fix; printf 'pid=%s\nat=2026-09-11T01:26:11+0800\n' "$$" > "$DM"
OUT="$(drive 'up_p4 4')"
check "  🔴 'ndt up p4 4' is refused"                    "5" "$(rc_of_out "$OUT")"
check "  🔴 and no topo-start ran"                       "absent" \
      "$(grep -qF topo-start "$FIX/sudo.log" && echo present || echo absent)"

# 🔴 THE STALE MARKER, which is the failure this must not create: a `down` that was killed
# leaves the file behind, and a marker that outlived its process must not make the lab
# unstartable. Pid 2 is init's kthreadd on Linux, so instead of guessing a dead pid the fixture
# uses one that certainly is not an `ndt down`: a pid that has exited. `$!` of a finished
# background job is the cheapest one that is certainly gone.
reset_fix
(exit 0) & DEADPID=$!; wait "$DEADPID" 2>/dev/null
printf 'pid=%s\nat=2026-09-10T23:59:31+0800\n' "$DEADPID" > "$DM"
OUT="$(drive 'preflight p4')"
check "  🔴 a marker whose pid is gone does NOT refuse"  "0" "$(rc_of_out "$OUT")"
has   "  it says it removed it"                          "removing a stale teardown marker" "$OUT"
has   "  naming the pid and when"                        "2026-09-10T23:59:31+0800" "$OUT"
check "  🔴 and the file is gone, so it cannot block again" "absent" \
      "$([[ -f "$DM" ]] && echo present || echo absent)"
# A marker with no pid field at all -- a truncated write -- is stale, not a refusal.
reset_fix; printf 'at=2026-09-10T23:59:31+0800\n' > "$DM"
OUT="$(drive 'preflight p4')"
check "  a marker with no pid is stale too"              "0" "$(rc_of_out "$OUT")"

# 🔴 THE CONTROLS. "Refuse when the marker file exists" and "always refuse" both satisfy the
# cells above; so would a guard wired to nothing.
reset_fix
OUT="$(drive 'preflight p4')"
check "  🔴 no marker: preflight passes, as before"      "0" "$(rc_of_out "$OUT")"
hasnt "  and says nothing about a teardown"              "still running" "$OUT"
OUT="$(drive 'preflight ovs')"
check "  and so does OVS"                                "0" "$(rc_of_out "$OUT")"

# The teardown is what writes it, and the teardown is what takes it away. `cmd_down` is driven
# with a fake stack and helper, as in group 4.
reset_fix
OUT="$(drive 'cmd_down; echo "MARKER=$([[ -f "$(down_marker)" ]] && echo present || echo absent)"')"
has   "  🔴 'ndt down' removes its own marker when it finishes" "MARKER=absent" "$OUT"
check "  and left none on disk"                          "absent" \
      "$([[ -f "$DM" ]] && echo present || echo absent)"
# 🔴 And it is written while the teardown is RUNNING, not merely created and deleted: the marker
# is read from inside the teardown, at the moment cmd_clean runs.
reset_fix
OUT="$(drive 'cmd_clean() { teardown_in_flight >/dev/null && echo "MARKER-LIVE-DURING-DOWN"; return 0; }
cmd_down')"
has   "  🔴 and it is present DURING the teardown, not just around it" "MARKER-LIVE-DURING-DOWN" "$OUT"
# A `down` that REFUSES never claims to be tearing down.
reset_fix
OUT="$(drive 'foreign_claim() { echo other-owner; }; cmd_down; echo "MARKER=$([[ -f "$(down_marker)" ]] && echo present || echo absent)"')"
has   "  🔴 a refused 'ndt down' writes no marker"       "MARKER=absent" "$OUT"

# ==========================================================================================
section "10. F1: 'ndt up p4' asks for the P4 plane's rate, not for whatever plane is live"
# ==========================================================================================
# `up_p4` read `rate="$(sample_rate)"` with NO argument, so sample_rate asked
# live_dataplane_kind -- and on a machine where an OVS fabric had been left up that answers
# `ovs`, so the number came out of OVSDB and was printed under the label "(compiled into
# ndtwin_switch.json)". The worst form is not a wrong fraction: it is
# `NO sFlow record on any bridge -- this fabric samples NOTHING` printed as the compiled P4
# pipeline's rate, with the reuse refusal below it asserting that ten bmv2 switches are not
# running it. up_p4 is BUILDING the P4 plane; the plane is not something to look up here.
#
# 🔴 The ARGUMENT is what is observed, not the number. This suite's STUBS answer
# `sample_rate() { echo 256; }`, so an assertion on "1/256" passes whether the call site names
# the plane or not -- it would be a test of the stub. The stub here reports what it was asked.
reset_fix; echo "0 10" > "$FIX/bmv2.seq"
OUT="$(drive 'sample_rate() { echo "ASKED[${1:-NOTHING}]"; }
live_dataplane_kind() { echo ovs; }
up_p4')"
has   "  🔴 the plane is passed, not looked up"          "ASKED[p4]" "$OUT"
hasnt "  🔴 and it is not asked with no argument"        "ASKED[NOTHING]" "$OUT"

# Then the consequence, with a fixture that answers by plane the way sample_rate does: ask for
# p4 and you get the compiled rate; ask for anything else and you get OVS's answer. No
# production logic is copied -- the mapping is the fixture.
reset_fix; echo "0 10" > "$FIX/bmv2.seq"
OUT="$(drive 'sample_rate() { case "${1:-}" in p4) echo 256 ;; *) echo OVS-NOSFLOW ;; esac; }
live_dataplane_kind() { echo ovs; }
up_p4')"
has   "  so the line under the P4 label is the P4 rate" "sample rate  1/256     (compiled into ndtwin_switch.json)" "$OUT"
hasnt "  🔴 and OVS's 'samples NOTHING' never appears there" "samples NOTHING" "$OUT"

# 🔴 The reuse refusal quotes the same $rate, so it inherited the same defect. bmv2 already up,
# so up_p4 takes the reuse path.
reset_fix; echo "10" > "$FIX/bmv2.seq"
OUT="$(drive 'sample_rate() { case "${1:-}" in p4) echo 256 ;; *) echo OVS-NOSFLOW ;; esac; }
live_dataplane_kind() { echo ovs; }
up_p4')"
hasnt "  🔴 nor in the reuse refusal"                    "samples NOTHING" "$OUT"

# ==========================================================================================
section "11. H4 REGRESSION: the tab-packed reading left a newline in the middle of the path"
# ==========================================================================================
# 🔴 Introduced by H4's own fix (76b5d434, on trunk) and proved live and offline on
# 2026-09-11. H4 replaced `topo="$(topo_for_hosts ...)"` with a
# packed reading that carries three answers out of one subshell:
#
#     both="$(topo_for_hosts "$hosts" p4; printf '\t%s\t%s' "$?" "$TOPO_REFUSAL")"
#     topo="${both%%$'\t'*}"
#
# A command substitution strips TRAILING newlines, and topo_for_hosts' newline is no longer
# trailing -- the tab and the rc follow it. So `topo` came out as "<path>\n": every `[[ -f
# "$topo" ]]` false, sha256sum and topo_model_counts silent failures, `topology_sha256=
# unavailable` and an empty `model_hosts=` written into up.target, and the kernel started with a
# --topology argument it could not open. Live result on both planes: `Cannot open topology file`
# / `No port has been opened`, `ndt up p4 4` and `ndt up ovs 4` ending rc 1 after ~318 s with
# `rollback INCOMPLETE`. Two sites, ndt:1948 (p4) and ndt:2287 (ovs).
#
# 🔴 WHY THE 171 CELLS ABOVE DID NOT CATCH IT, which is the part worth keeping. Section 8 tests
# topo_for_hosts DIRECTLY -- its stdout, its rc, its refusal string -- and it was never wrong.
# The one cell that drives the whole bring-up (`up_p4 4` with a 128-host NDT_TOPO) takes the
# rc-3 branch, where `topo` is printed in no message and opened by nothing. So the SPLIT had no
# cell at all: every reader of the packed string was tested except the one that reads the field
# the rest of the bring-up depends on. Existence is not wiring, one level down -- the value
# crossed the boundary and nothing read it back.
#
# Asserted through the RECORD rather than by re-splitting the string here: a test that repeats
# the production expression proves the expression agrees with itself. up.target is where the
# resolved path lands, it is written by the function every plane passes through, and its
# topology_sha256 is a reading OF THE FILE -- so it is 64 hex characters when the path names a
# file and "unavailable" when it does not.
# [Co-developed with claude code -- Adam] These two bring-ups fail on purpose (the fixture's fabric never
# comes up) and the cells read what they WROTE, so the rollback that follows is stubbed out: what a
# rollback puts back is section 33's subject.
reset_fix
OUT="$(drive 'rollback_up() { return 0; }
up_p4 4')"
UT="$FIX/.test_run/up.target"
utf() { sed -n "s/^$1=//p" "$UT" 2>/dev/null | head -1; }
check "  the p4 bring-up wrote a target record"            "present" \
      "$([[ -f "$UT" ]] && echo present || echo absent)"
# read_whole <file> -- the file's content INCLUDING a trailing newline. `$(cat f)` and
# `$(< f)` both strip trailing newlines, so either of them would repair the defect on the way
# to the assertion and report green over it.
# read_whole <file> -> RAW: the file's bytes INCLUDING a trailing newline, in the variable RAW.
# 🔴 NOT `printf '%s' "$v"` out of a function called in `$(...)`: a command substitution strips
# trailing newlines from its own output, so the first draft of this helper deleted the very byte
# section 11 exists to detect and reported green over M38. Measured 2026-09-11 03:2x -- the gate
# caught it, the suite did not. The value is therefore assigned, never substituted.
read_whole() { RAW=""; IFS= read -rd '' RAW < "$1" 2>/dev/null || true; }
check "  the record is the nine lines record_up_target writes" "9" "$(wc -l < "$UT")"
check "  with no empty line in it"                         "0" \
      "$(grep -c '^$' "$UT" 2>/dev/null)"
check "🔴 and the line after the path is the sha, not a blank" "topology_sha256" \
      "$(grep -A1 '^topology=' "$UT" | tail -1 | cut -d= -f1)"
check "🔴 topology_sha256 is a reading of that file, not 'unavailable'" "64" \
      "$(utf topology_sha256 | tr -d '\n' | grep -oE '^[0-9a-f]{64}$' | wc -c | awk '{print $1-1}')"
check "  and the model's hosts were counted"               "4" "$(utf model_hosts)"
has   "  the bring-up printed the model on the topology line" "topology     setting/StaticNetworkTopologyP4_10Switches_4Hosts.json" "$OUT"

# The OVS site is a SEPARATE copy of the same two lines (ndt:2287). One plane fixed is not both
# -- the same shape as M9/M10 in mutate_ndt_honesty.sh.
reset_fix
OUT="$(drive 'rollback_up() { return 0; }
up_ovs 4')"
check "  the ovs bring-up wrote a target record"           "present" \
      "$([[ -f "$UT" ]] && echo present || echo absent)"
check "  and the record is nine lines on this plane as well" "9" "$(wc -l < "$UT")"
check "🔴 with a real sha, on the OVS plane as well"       "64" \
      "$(utf topology_sha256 | tr -d '\n' | grep -oE '^[0-9a-f]{64}$' | wc -c | awk '{print $1-1}')"
check "  and its hosts counted"                            "4" "$(utf model_hosts)"

# 🔴 [[ -f ]] on the value itself, taken at the production call that receives it: up_p4 ends
# with `verify_p4 "$topo"` (ndt:2065). The stub records its $1 with no newline of its own, so the
# file's byte count IS the value's length -- every line-based reading (`sed -n 's/^topology=//p'`,
# `$(cat f)`, `$(< f)`) strips a trailing newline and would repair the defect on the way to the
# assertion. That is why the obvious `-f "$FIX/$(utf topology)"` cell has NO discriminating power
# here and is not in this block.
# The bmv2 sequence section 2 uses: no orphan on the reading that looks for one, ten switches
# on every reading after, which is what carries up_p4 past [1/3] and as far as verify_p4.
reset_fix; echo "0 10" > "$FIX/bmv2.seq"
T4P="$FIX/setting/StaticNetworkTopologyP4_10Switches_4Hosts.json"
drive 'verify_p4() { printf "%s" "$1" > "'"$FIX"'/verify.seen"; return 0; }
up_p4 4' >/dev/null 2>&1
read_whole "$FIX/verify.seen"
check "🔴 the path verify_p4 is handed passes [[ -f ]]"    "yes" \
      "$([[ -n "$RAW" && -f "$RAW" ]] && echo yes || echo no)"
check "🔴 and it is the model path byte for byte"          "$(printf '%s' "$T4P" | wc -c)" \
      "$(wc -c < "$FIX/verify.seen" 2>/dev/null || echo missing)"

# 🔴 The three answers H4 packed into one call must still arrive. A fix that strips the newline
# by dropping the packing would take the refusal text with it, which is F8 all over again.
reset_fix
mk_topo StaticNetworkTopologyP4_10Switches_128Hosts.json 128 288
OUT="$(NDT_TOPO="$FIX/setting/StaticNetworkTopologyP4_10Switches_128Hosts.json" drive 'up_p4 4')"
check "  the rc-3 refusal still fires"                     "5" "$(rc_of_out "$OUT")"
has   "  and still carries the reason out of the subshell" "4 host(s) asked for on the p4 plane, 128 declared" "$OUT"

# ==========================================================================================
section '12. what stack.sh down said reaches the operator, instead of being filtered'
# 2026-09-12. ndt down piped stack.sh's teardown output through `grep -E 'stopped|still|held'`.
# Measured at the text layer on 09-12 (the real messages through the real regex): six of the eight
# lines that matter were dropped, and the one that got through -- "teardown itself worked, but
# something crashed rather than stopped:" -- had its own next line, the NAMES, eaten. Every message
# below is copied from tools/test_workflow/stack.sh.
STACK_DOWN_REAL="Shutting down (reverse order)
  stopped kernel
  🔴 ryu did not stop cleanly: killed by SIGABRT
     evidence: $FIX/.test_run/pids/ryu.exit, and the tail of $FIX/.test_run/logs/ryu.log
  ryu exit status 7 (exited)
  cleared ryu's stale registry files (pid gone): ryu.pid ryu.child.pid
  -> the next bring-up cannot bind :8000
  find and stop it, or the next 'up' will report on it:
  teardown itself worked, but something crashed or had to be killed rather than stopping:
    ryu(134)
Mininet was started manually; clean it up with:  sudo mn -c"

reset_fix; out_for stack_down "$STACK_DOWN_REAL"
OUT="$(drive 'cmd_down')"
has  "🔴 the crash half of B-5 arrives"                 "ryu did not stop cleanly" "$OUT"
has  "  and the evidence it names arrives with it"      "evidence:" "$OUT"
has  "🔴 a plain non-zero ending arrives"                "ryu exit status 7" "$OUT"
has  "🔴 the stale registry files it cleared are named" "cleared ryu's stale registry files" "$OUT"
has  "  the port table's consequence line"              "the next bring-up cannot bind :8000" "$OUT"
has  "  and the remedy printed under it"                "find and stop it" "$OUT"
has  "🔴 the crash sentence keeps its subject"          "ryu(134)" "$OUT"
has  "  the ordinary 'stopped <name>' lines still show" "stopped kernel" "$OUT"

# 🔴 The control against "just delete the filter". Two lines are dropped on purpose, because
# `ndt down` answers both better itself: its own [1/3] banner, and `sudo mn -c` -- which is
# wrong advice inside `ndt down`, whose step [3/3] runs the sweep.
hasnt "🔴 stack.sh's own banner is not repeated"        "Shutting down (reverse order)" "$OUT"
hasnt "🔴 nor the 'sudo mn -c' advice ndt down obsoletes" "sudo mn -c" "$OUT"

# 🔴 The direction an allowlist cannot hold: the filter must not decide what a FUTURE message
# from stack.sh is worth. This is the cell that goes red if anyone re-narrows it to a list of
# words, which is how the defect was written in the first place.
reset_fix; out_for stack_down "  a sentence stack.sh learned to print after this filter was written"
OUT="$(drive 'cmd_down')"
has  "🔴 a message this filter has never seen is not dropped" \
     "learned to print after this filter" "$OUT"

# One filter, both call sites. The rollback path (ndt's rollback_up, `stack` stage) had the
# same grep, and a bring-up that rolls back is the other moment the crash half matters.
reset_fix; out_for stack_down "  🔴 kernel did not stop cleanly: killed by SIGKILL"
OUT="$(drive 'UP_STARTED=(stack); rollback_up "verification failed"')"
has  "🔴 the rollback path prints it too"               "kernel did not stop cleanly" "$OUT"

# ==========================================================================================
section '13. A1-b: a stack.sh teardown that failed makes ndt down non-zero'
# The teardown half of keeping stack.sh's exit status. `out=$(... stack.sh down ...)` threw it
# away here while the rollback path a thousand lines up kept it, so B-5's two channels -- the
# message and the rc -- were both shut at the one command an operator runs to finish a round.
reset_fix; rc_for stack_down 1
out_for stack_down "  🔴 kernel did not stop cleanly: killed by SIGKILL
     evidence: $FIX/.test_run/pids/kernel.exit, and the tail of $FIX/.test_run/logs/kernel.log
  teardown itself worked, but something crashed or had to be killed rather than stopping:
    kernel(137)"
OUT="$(drive 'cmd_down')"
check "🔴 'ndt down' is red when its stack.sh half was red" "1" "$(rc_of_out "$OUT")"
has   "  and names which half"                             "stack.sh down exited 1" "$OUT"
has   "  with the component that crashed"                  "kernel(137)" "$OUT"

# 🔴 The control against the obvious wrong fix, an early return. A teardown whose first step
# failed is the teardown that most needs the other three to run: the topology session, the
# sweep, and the assertion are what decide whether the machine is usable at all.
SUDO="$(cat "$FIX/sudo.log")"
has   "🔴 the topology session is still stopped"           "topo-stop" "$SUDO"
has   "  the sweep still runs"                             "cleanup" "$SUDO"
has   "  and the machine is still verified"                "verify clean" "$OUT"

# ...including the baseline removal, which is what makes the NEXT `status --check` honest.
reset_fix; rc_for stack_down 1; printf 'x\n' > "$FIX/.test_run/up.target"
OUT="$(drive 'cmd_down')"
check "🔴 and the up-target baseline is still cleared"     "absent" \
      "$([[ -f "$FIX/.test_run/up.target" ]] && echo present || echo absent)"

# The other direction: a teardown whose stack.sh half was clean must not go red, or every
# round ends in a false alarm and the rc stops meaning anything.
reset_fix; rc_for stack_down 0
OUT="$(drive 'cmd_down')"
check "🔴 a clean stack.sh half is still green"            "0" "$(rc_of_out "$OUT")"
hasnt "  with nothing said about it"                       "stack.sh down exited" "$OUT"

# ==========================================================================================
section '14. the teardown marker has an OWNER'
# ==========================================================================================
# Measured live 2026-09-12 02:07:18-02:07:32 (the marker
# sampled every 0.2 s). The H3 marker had no owner: mark_teardown_start wrote `pid=$$`
# unconditionally and mark_teardown_end was an unconditional `rm -f`.
#
#   02:07:18.107  the first `ndt down` writes the marker, pid=2455882.   15 samples say so.
#   02:07:22.115  a second `ndt down` (same owner) OVERWRITES it with its own pid, while
#                 the first is still alive. 55 samples say so -- so for 11 s every bring-up that was
#                 refused printed the pid of the teardown that was NOT the one it collided with.
#   02:07:32.687  The first teardown finishes and `rm -f`s the marker. The marker was the
#                 second's, and the second is still running.
#   02:07:32.691  `ndt up p4 4` -- NOT refused, rc 0, reached [3/3] with `data plane forwards`.
#
# i.e. H3's guard is switched off by an overlap, which is the one thing it exists for. Two
# rules, one missing word: a marker held by a LIVE process is not yours to overwrite, and a
# marker that does not name your pid is not yours to remove.
reset_fix; rm -f "$DM"

# A live teardown that is not this one: the test's own shell, which is certainly alive.
printf 'pid=%s\nat=2026-09-12T02:07:18+0800\nby=other-owner\n' "$$" > "$DM"
OUT="$(drive 'cmd_down')"
check "🔴 a second 'ndt down' is refused while one is still running" "5" "$(rc_of_out "$OUT")"
has   "  naming what it is refusing on"       "an 'ndt down' from this checkout is still running" "$OUT"
has   "  with the pid that is doing it"       "pid $$" "$OUT"
has   "  and when that one started"           "2026-09-12T02:07:18+0800" "$OUT"
has   "  and the remedy"                      "wait for it to finish" "$OUT"
check "🔴 and the first teardown's marker is untouched" "$$" "$(sed -n 's/^pid=//p' "$DM")"
# The refusal is decided before the machine is touched, like every other one in cmd_down.
check "  🔴 so no stack.sh teardown ran"      "absent" \
      "$(grep -qF down "$FIX/stack.log" && echo present || echo absent)"
check "  and no sweep ran"                    "absent" \
      "$(grep -qF cleanup "$FIX/sudo.log" && echo present || echo absent)"

# 🔴 The consequence the 02:07:22 sample is about: a bring-up during the overlap must name the
# teardown that is really running, not the one that arrived second and overwrote the record.
OUT="$(drive 'preflight p4')"
has   "🔴 a bring-up refused during the overlap names the FIRST teardown" "pid $$" "$OUT"
has   "  and its start time, not the second one's" "2026-09-12T02:07:18+0800" "$OUT"

# 🔴 THE FAILURE THIS MUST NOT CREATE, again: a `down` that was killed leaves the file behind,
# and a marker that outlived its process must not make the lab permanently un-teardownable
# either. Same rule as the bring-up guard, and it has to say whose marker it took.
reset_fix; rm -f "$DM"
(exit 0) & DEADPID=$!; wait "$DEADPID" 2>/dev/null
printf 'pid=%s\nat=2026-09-11T23:59:31+0800\nby=killed-round\n' "$DEADPID" > "$DM"
OUT="$(drive 'cmd_down')"
check "🔴 a marker whose pid is gone does NOT refuse the teardown" "0" "$(rc_of_out "$OUT")"
has   "  and it says whose marker it took over"  "taking over the teardown marker left by pid $DEADPID" "$OUT"
has   "  naming when that one was recorded"      "2026-09-11T23:59:31+0800" "$OUT"
check "  and the marker is gone when it finishes" "absent" \
      "$([[ -f "$DM" ]] && echo present || echo absent)"

# 🔴 mark_teardown_end is asserted DIRECTLY, because the refusal above means a second `down`
# never reaches it -- and the second line of a guard is exactly the one that must not depend on
# the first line holding. It was this `rm -f` that removed the marker of a LIVE teardown.
reset_fix; rm -f "$DM"
printf 'pid=%s\nat=2026-09-12T02:07:18+0800\nby=other-owner\n' "$$" > "$DM"
OUT="$(drive 'mark_teardown_end')"
check "🔴 mark_teardown_end does not remove a marker that is not its own" "present" \
      "$([[ -f "$DM" ]] && echo present || echo absent)"
has   "  and says why it left it"             "leaving the teardown marker in place" "$OUT"
has   "  naming the pid recorded in it"       "pid $$" "$OUT"
# ...and the control: it does remove the one it wrote, or one teardown makes the lab unstartable.
reset_fix; rm -f "$DM"
OUT="$(drive 'mark_teardown_start >/dev/null; mark_teardown_end
echo "MARKER=$([[ -f "$(down_marker)" ]] && echo present || echo absent)"')"
has   "  🔴 and it does remove the one it wrote" "MARKER=absent" "$OUT"

# The no-marker control: nothing about ownership may change an ordinary teardown.
reset_fix; rm -f "$DM"
OUT="$(drive 'cmd_down')"
check "🔴 with no marker at all, the teardown runs as before" "0" "$(rc_of_out "$OUT")"
hasnt "  and says nothing about another teardown" "is still running" "$OUT"
hasnt "  nor about taking one over"               "taking over the teardown marker" "$OUT"

# ==========================================================================================
section '15. the rc of a teardown is its ENDING, not a reading from the middle of it'
# ==========================================================================================
# Measured 2026-09-12: SEVEN out of seven `ndt down`s over a live P4 fabric exited
# 1, including one with no concurrency at all (a solo teardown, rc captured in the
# foreground). Two live OVS teardowns and one already-down lab: rc 0, and not one of these
# lines. The shape is the order of the steps, not the plane: `stack.sh down` is step [1/3] and
# the bmv2 sweep is [3/3], so on a live P4 fabric the port assertion necessarily runs while the
# fabric is still there and necessarily names the 20 ports (:30051-30060, :9091-9100) of the
# fabric THIS teardown is about to remove -- and the same log then prints
# `ok ports closed: ...30051-30060/9091-9100...` four steps later.
#
# 🔴 The fix that would be worse: "P4 does not check ports". That swaps a reading for an
# assumption, and an orphan on :30051 is exactly what the reading is for. So the ports are
# RE-READ after `verify clean` and the rc follows the SECOND reading.
# [Co-developed with claude code -- Adam]
ndt_cons() {   # <port> -- the consequence the port table beside $NDT gives that port's row
    ( source "$(dirname "$NDT")/ports.sh"
      while IFS='|' read -r spec proto plane owner cons; do
          for p in $(ndt_port_expand "$spec"); do [[ "$p" == "$1" ]] && { echo "$cons"; exit 0; }; done
      done < <(ndt_port_rows all) )
}
# [Co-developed with claude code -- Adam] stack.sh's real lines for two bmv2 ports, as a non-root
# user holding only the user guide's sudo grants saw them on 2026-11-13 (eight ports, 46 lines):
# the table's consequence for each row, the foreign-holder line and its two-line tail, and the
# advice block at the return site. The first and last lines are not about the ports and must
# survive any filtering of that report, and so must the unchecked-UDP warning (stack.sh's own
# text, with ports.sh's reason for a machine with no ss) and an empty line (which
# stack.sh's down path does not print today; the filter's array lookup must not choke on one).
STACK_DOWN_LIVE_P4="stopped kernel

  :6343 (udp) could NOT be checked: no ss on PATH, and UDP can only be probed through ss -- not reported clear
  -> $(ndt_cons 30051)
  :30051 is still listening, held by a process this user cannot see (probably root-owned)
    This script did not start it. The next 'up' would find the port open and
    measure the wrong process, so this is reported rather than ignored.
  -> $(ndt_cons 9091)
  :9091 is still listening, held by a process this user cannot see (probably root-owned)
    This script did not start it. The next 'up' would find the port open and
    measure the wrong process, so this is reported rather than ignored.
  find and stop it, or the next 'up' will report on it:
    ss -ltnp   # tcp rows;  ss -lunp   # the udp one (:6343) -- see ports.sh
    cat $FIX/.test_run/pids/*.pid   # what this stack started; check each against /proc/<pid>
  cleared ryu's stale registry files (pid gone): ryu.pid"

reset_fix; rm -f "$DM"; rc_for stack_down 1; out_for stack_down "$STACK_DOWN_LIVE_P4"
OUT="$(drive 'cmd_down')"
check "🔴 ports [1/3] found open and [3/3] closed are not a failed teardown" "0" "$(rc_of_out "$OUT")"
has   "  the status it produced is still named, with the ports" \
      "stack.sh down exited 1 only on port(s) it did not start: 9091 30051" "$OUT"
has   "  🔴 then re-read, by number, and reported closed" "were closed by the teardown ([2/3]/[3/3]): 9091 30051" "$OUT"
has   "  and 'verify clean' really ran"            "ports closed" "$OUT"
# [Co-developed with claude code -- Adam]
# 🔴 2026-11-12/13. Three live P4 teardowns by a non-root user holding only the user guide's sudo
# grants printed stack.sh's report on every bmv2 port at [1/3] -- "held by a process this user
# cannot see", "This script did not start it" -- and then said the ports were closed and exited 0.
# A port held only because [3/3] has not swept the fabric yet is not reported as somebody else's.
hasnt "🔴 a deferred port is not called somebody else's at [1/3]" "is still listening, held by" "$OUT"
hasnt "  nor given the 'did not start it' tail"     "This script did not start it" "$OUT"
hasnt "  nor the second half of that tail"          "measure the wrong process" "$OUT"
hasnt "  nor its row's consequence"                 "-> $(ndt_cons 30051)" "$OUT"
hasnt "  nor the second row's"                      "-> $(ndt_cons 9091)" "$OUT"
hasnt "  nor the advice block for a port nobody has to find" "find and stop it" "$OUT"
hasnt "  nor the advice's ss line"                  "ss -ltnp" "$OUT"
hasnt "  nor its pidfile line"                      "# what this stack started" "$OUT"
has   "  🔴 and what stack.sh said about anything else is kept (first line)" "stopped kernel" "$OUT"
has   "  and (last line)"                           "cleared ryu's stale registry files" "$OUT"
has   "  🔴 and an unchecked-UDP warning is kept, whole" \
      ":6343 (udp) could NOT be checked: no ss on PATH, and UDP can only be probed through ss -- not reported clear" "$OUT"
hasnt "  and an empty line in stack.sh's output raises no bash error" "bad array subscript" "$OUT"

# 🔴 THE OTHER DIRECTION, isolated from the assertion's own rc. `cmd_clean` would go red about
# a held port by itself, so a reader that merely inherited clean_rc would pass this cell while
# doing nothing. Here the assertion is stubbed GREEN and the ports are still held: only a
# second reading of the ports themselves can tell those two apart.
reset_fix; rm -f "$DM"; rc_for stack_down 1; out_for stack_down "$STACK_DOWN_LIVE_P4"
OUT="$(drive 'FX_HELD="30051: 9091:"
cmd_clean() { ok "ports closed: the fixture asserts nothing survived"; return 0; }
cmd_down')"
check "🔴 a port STILL held after [3/3] keeps the teardown red" "1" "$(rc_of_out "$OUT")"
has   "  naming which ones"                       "STILL held after [3/3]: 9091 30051" "$OUT"
# [Co-developed with claude code -- Adam] ...and by whom, read AFTER 'verify clean': [1/3] no
# longer prints stack.sh's holder line for a deferred port, so the re-read is the line that names it
# for the failing teardown (a real 'verify clean' also names the holder, in its residue lines, but
# it can be refused, rc 5, and then names none; this line does not depend on it).
AFTER_VERIFY="$(sed -n '/^verify clean$/,$p' <<<"$OUT")"
has   "  🔴 and naming the holder of each, after 'verify clean'" \
      ":30051 is still listening, held by a process this user cannot see" "$AFTER_VERIFY"
has   "  (the other one too)"                     ":9091 is still listening, held by" "$AFTER_VERIFY"
# ...and the control for that stub: with the ports closed the same drive is green, so the cell
# above is about the ports and not about the stub.
reset_fix; rm -f "$DM"; rc_for stack_down 1; out_for stack_down "$STACK_DOWN_LIVE_P4"
OUT="$(drive 'cmd_clean() { ok "ports closed: the fixture asserts nothing survived"; return 0; }
cmd_down')"
check "  and green when they are not"             "0" "$(rc_of_out "$OUT")"

# [Co-developed with claude code -- Adam]
# A stranger on a port no sweep of the fabric touches (:8080, visible, someone else's pid) among
# the bmv2 ports. Deferral is all or nothing, so its report is held back with theirs; the sweep
# does not close it, so it must come out at the re-read, with its holder, and fail the teardown.
STACK_DOWN_STRANGER="stopped kernel
  -> $(ndt_cons 8080)
  :8080 is still listening, held by python3 pid 4242
    This script did not start it. The next 'up' would find the port open and
    measure the wrong process, so this is reported rather than ignored.
  -> $(ndt_cons 30051)
  :30051 is still listening, held by a process this user cannot see (probably root-owned)
    This script did not start it. The next 'up' would find the port open and
    measure the wrong process, so this is reported rather than ignored.
  find and stop it, or the next 'up' will report on it:
    ss -ltnp   # tcp rows;  ss -lunp   # the udp one (:6343) -- see ports.sh
    cat $FIX/.test_run/pids/*.pid   # what this stack started; check each against /proc/<pid>"
reset_fix; rm -f "$DM"; rc_for stack_down 1; out_for stack_down "$STACK_DOWN_STRANGER"
OUT="$(drive 'FX_HELD="8080:4242"
cmd_clean() { ok "ports closed: the fixture asserts nothing survived"; return 0; }
cmd_down')"
check "🔴 a stranger's port still held after [3/3] keeps the teardown red" "1" "$(rc_of_out "$OUT")"
has   "  naming the port that is still held"       "STILL held after [3/3]: 8080" "$OUT"
hasnt "  and not the bmv2 port the sweep closed"   "STILL held after [3/3]: 8080 30051" "$OUT"
AFTER_VERIFY="$(sed -n '/^verify clean$/,$p' <<<"$OUT")"
has   "  🔴 and its holder, after 'verify clean'"  ":8080 is still listening, held by" "$AFTER_VERIFY"

# 🔴 A fatal ending in the same breath is NOT deferrable. It is delivered once, out of a .exit
# record report_exit then removes, so an rc that swallowed it would lose it for good.
reset_fix; rm -f "$DM"; rc_for stack_down 1
out_for stack_down "  🔴 kernel did not stop cleanly: killed by SIGKILL
  :30051 is still listening, held by a process this user cannot see (probably root-owned)
  find and stop it, or the next 'up' will report on it:"
OUT="$(drive 'cmd_down')"
check "🔴 a fatal ending alongside the ports keeps the teardown red" "1" "$(rc_of_out "$OUT")"
has   "  and is still reported as the ending it is" "ENDING FROM AN EARLIER ROUND" "$OUT"

# ...and so is a port held by a process this stack STARTED: that is stop_one failing, and no
# sweep of the data plane addresses it.
#
# 🔴 MIXED ON PURPOSE, and the gate is why: with :8000 alone there is no port to defer, so the
# cell passed whether or not the exclusion existed and M46 survived. The state that separates
# them is the real one -- a live P4 fabric's twenty foreign ports AND one the teardown could
# not stop -- where forgiving the first half would forgive the whole status.
reset_fix; rm -f "$DM"; rc_for stack_down 1
out_for stack_down "  :30051 is still listening, held by a process this user cannot see (probably root-owned)
  :8000 is still held by a process this script started (ndtwin_kernel pid 4242) -- its pidfile
    is current, so it was registered while this 'down' ran, or stop_one could
    not remove it
  find and stop it, or the next 'up' will report on it:"
OUT="$(drive 'cmd_down')"
check "🔴 a port this stack STARTED still holds keeps the teardown red" "1" "$(rc_of_out "$OUT")"
hasnt "  and nothing is deferred out of that status"  "only on port(s) it did not start" "$OUT"
has   "  🔴 so stack.sh's port lines are printed in full at [1/3]" ":30051 is still listening, held by" "$OUT"

# 🔴 Pinned to a RETURN SITE, not to a vocabulary: `still listening` with no advice block under
# it did not come from the branch that returns on ports, so nothing is deferred.
reset_fix; rm -f "$DM"; rc_for stack_down 1
out_for stack_down "  :30051 is still listening, held by a process this user cannot see (probably root-owned)"
OUT="$(drive 'cmd_down')"
check "🔴 ports named outside that branch defer nothing"  "1" "$(rc_of_out "$OUT")"

# ...and a non-zero this reader cannot account for at all stays exactly what it was.
reset_fix; rm -f "$DM"; rc_for stack_down 1
out_for stack_down "  the teardown failed for a reason invented after this reader was written"
OUT="$(drive 'cmd_down')"
check "🔴 an unaccounted-for non-zero is still red"       "1" "$(rc_of_out "$OUT")"

# The OVS / already-down control: a clean stack half defers nothing and says nothing.
reset_fix; rm -f "$DM"; rc_for stack_down 0
OUT="$(drive 'cmd_down')"
check "🔴 a clean stack.sh half is still green"           "0" "$(rc_of_out "$OUT")"
hasnt "  and nothing is deferred"                         "only on port(s) it did not start" "$OUT"

# 🔴 Against the CODE, from this tree and never from a mutant copy: the four sentences this
# reader is pinned to are the ones stack.sh really prints, each exactly once. A text-only
# assertion here would keep passing after stack.sh had been reworded, and the fix would then be
# silently back to "every live P4 teardown is red".
STACK_REAL="${STACK_UNDER_TEST:-$HERE/../../tools/test_workflow/stack.sh}"
check "  the return-site line is stack.sh's own, and unique" "1" \
      "$(grep -cF "find and stop it, or the next 'up' will report on it:" "$STACK_REAL")"
check "  so is the foreign-holder line"                   "1" \
      "$(grep -cF 'is still listening, held by' "$STACK_REAL")"
check "  and the one for a holder this stack started"     "1" \
      "$(grep -cF 'is still held by a process this script started' "$STACK_REAL")"
check "  and report_exit's fatal-ending line"             "1" \
      "$(grep -cF '$name did not stop cleanly: $reason' "$STACK_REAL")"
# [Co-developed with claude code -- Adam] stop_one's KILL after the stop window carries the same
# phrase on purpose, so this reader treats it as a fatal ending too; nothing else may.
check "  and stop_one's stop-window KILL line, the only other one" "1 2" \
      "$(grep -cF 'did not stop cleanly: still running' "$STACK_REAL") $(grep -cF 'did not stop cleanly:' "$STACK_REAL")"
# [Co-developed with claude code -- Adam] ...and the lines stack_down_without_port_report leaves
# out at [1/3] are stack.sh's own, so the fixture above is not a sentence only this suite prints.
# Each is matched whole there; reworded in stack.sh, it would be printed again and these go red.
check "  the foreign-holder line's tail, first half, is stack.sh's own" "1" \
      "$(grep -cF "err \"    This script did not start it. The next 'up' would find the port open and\"" "$STACK_REAL")"
check "  and second half"                                 "1" \
      "$(grep -cF 'err "    measure the wrong process, so this is reported rather than ignored."' "$STACK_REAL")"
check "  and the advice block's ss line"                  "1" \
      "$(grep -cF 'err "    ss -ltnp   # tcp rows;  ss -lunp   # the udp one (:6343) -- see ports.sh"' "$STACK_REAL")"
check "  and its pidfile line"                            "1" \
      "$(grep -cF 'err "    cat $PID_DIR/*.pid   # what this stack started; check each against /proc/<pid>"' "$STACK_REAL")"
check "  and the foreign-holder line's shape (two spaces, colon, port)" "1" \
      "$(grep -cF 'err "  :$port is still listening, held by $owner"' "$STACK_REAL")"
check "  and the consequence line, built from the table" "1" \
      "$(grep -cF 'err "  -> $consequence"' "$STACK_REAL")"

# ==========================================================================================
section "16. 'ndt clean' refuses while a teardown is in flight"
# ==========================================================================================
# 02:08:24.569 on 2026-09-12, with the marker present and a teardown alive and tearing down ten P4
# switches: `ndt clean` was NOT refused. It exited 1, printed `not clean`, and listed the
# operator's own fabric -- the one being destroyed -- as residue: 10 bmv2, 14 host/switch
# processes, the topo session, the manifest, `ndtwin_kernel pid 2460143 holding :8000`,
# `python pid 2459746 holding :8081`, :6343 and the twenty bmv2 ports. Last line:
# `this stack did not start it; to kill it too:  ndt down --deep`.
#
# That is the sentence H3's own refusal quotes as the thing that would have killed the
# operator's processes, arriving through a different door: H3's guard lives in `preflight`, and
# `preflight` is walked by `ndt up` and by nothing else.
reset_fix; rm -f "$DM"
printf 'pid=%s\nat=2026-09-12T02:08:17+0800\nby=other-owner\n' "$$" > "$DM"
# 🔴 The two held ports are the fixture half that makes the two `hasnt` cells below mean
# something: without residue there is no `--deep` line to suppress, and the cells would pass
# against a product with no guard at all. 2460143/2459746 are the pids of the 2026-09-12 live run.
OUT="$(drive 'FX_BMV2=10 FX_MN=14 FX_TOPO_SESSION=1 FX_HELD="8000:2460143 8081:2459746" cmd_clean')"
check "🔴 'ndt clean' is refused while a teardown is running" "5" "$(rc_of_out "$OUT")"
has   "  naming what it is refusing on"   "an 'ndt down' from this checkout is still running" "$OUT"
has   "  with the pid to wait for"        "pid $$" "$OUT"
has   "  and when that teardown started"  "2026-09-12T02:08:17+0800" "$OUT"
has   "  and the remedy"                  "wait for it" "$OUT"
# 🔴 The needle is cmd_clean's ADVICE LINE, not the words `ndt down --deep`. The refusal names
# that verb while explaining what it would have done, and a bare `--deep` needle matches the
# refusal's own prose -- one check on 2026-09-12 lost an hour to exactly this shape, a grep that found
# the message it was asserting about quoted inside the message it was asserting on.
hasnt "🔴 and it does NOT advise --deep over that teardown's own fabric" \
      "to kill it too:  ndt down --deep" "$OUT"
hasnt "  nor call the fabric being destroyed residue"  "bmv2 switches: 10 still running" "$OUT"
has   "  it says what that advice would have killed"   "would kill the operator's" "$OUT"

# 🔴 THE CONTROLS. "Refuse whenever the marker file exists" and "always refuse" both satisfy
# every cell above, and the first of them would refuse the last step of every teardown.
reset_fix; rm -f "$DM"
OUT="$(drive 'FX_BMV2=10 cmd_clean')"
check "🔴 with no teardown in flight it judges as before" "1" "$(rc_of_out "$OUT")"
has   "  naming what survived"            "bmv2 switches: 10 still running" "$OUT"
hasnt "  and refuses nothing"             "refusing to judge" "$OUT"

reset_fix; rm -f "$DM"
(exit 0) & DEADPID2=$!; wait "$DEADPID2" 2>/dev/null
printf 'pid=%s\nat=2026-09-11T23:59:31+0800\n' "$DEADPID2" > "$DM"
OUT="$(drive 'FX_BMV2=10 cmd_clean')"
check "🔴 a marker whose pid is gone does not refuse the assertion" "1" "$(rc_of_out "$OUT")"
has   "  it judged the machine instead"   "bmv2 switches: 10 still running" "$OUT"
has   "  and said it removed the stale marker" "removing a stale teardown marker" "$OUT"

# 🔴 The one this must not break: `ndt down`'s own `verify clean` runs under the marker this
# very process wrote. A guard that read the FILE rather than its owner would turn the last step
# of every round into a refusal.
reset_fix; rm -f "$DM"
OUT="$(drive 'cmd_down')"
check "🔴 'ndt down' is not refused by its own marker at verify clean" "0" "$(rc_of_out "$OUT")"
hasnt "  it did not refuse itself"        "refusing to judge" "$OUT"
has   "  and its verify clean really ran" "ports closed" "$OUT"

# ==========================================================================================
section "17. 'ndt clean' does not call this stack's own fabric somebody else's"
# ==========================================================================================
# Measured 2026-09-12 02:25:14, thirty
# seconds after the reader had brought that fabric up himself with `ndt up p4 4`, following the
# manual's own instruction to verify it with `ndt clean`. Seventy-four XX lines, closing on
# `this stack did not start it; to kill it too:  ndt down --deep` -- and the first two entries
# of the list that line was summarising were `ndtwin_kernel pid 2511227 holding :8000` and
# `python pid 2510886 holding :8081`, while the same round's `ndt status` pidfiles row read
# `kernel.child.pid=2511227 alive, p4_proxy.child.pid=2510886 alive`.
#
# The manual's fold-out says to use --deep only when the machine is certainly yours. The tool
# had just told him it was not. It was the only line in that round that would have broken
# something if followed.
#
# 🔴 The population is DERIVED -- from .test_run/pids/ and from the switch manifest -- and not
# a hand-written list of ports, because a hand-written list is the shape ports.sh exists to
# replace.
reset_fix; rm -f "$DM"
ledger kernel 2511227
ledger p4_proxy 2510886
OUT="$(drive 'FX_HELD="8000:2511227 8081:2510886"; cmd_clean')"
check "  it is still not clean"                 "1" "$(rc_of_out "$OUT")"
has   "  and the residue is still listed by port and holder" "holding :8000" "$OUT"
hasnt "🔴 a pid in .test_run/pids/ is not 'this stack did not start it'" \
      "to kill it too:  ndt down --deep" "$OUT"
has   "🔴 it says the fabric this stack started is still up" \
      "the fabric this stack started is still up" "$OUT"
has   "  naming the pid it read out of the registry"  "pid 2511227" "$OUT"
has   "  and the verb that takes it down"             "Take it down with:  ndt down" "$OUT"

# 🔴 bmv2's twenty ports are root-owned, so this user cannot see their pids BY CONSTRUCTION
# (ports.sh's own note) and the pidfile test cannot answer for them. The switch manifest this
# stack wrote is the record that can, and it was present in that very log:
# `switch manifest still present: /tmp/ndtwin_p4_switches.json`.
reset_fix; rm -f "$DM"
OUT="$(drive 'FX_HELD="30051: 9091:"; cmd_clean')"
check "  it is not clean"                       "1" "$(rc_of_out "$OUT")"
hasnt "🔴 a bmv2 port under this stack's own manifest is not a stranger either" \
      "to kill it too:  ndt down --deep" "$OUT"
has   "  and it names the record that answered" "the switch manifest this stack wrote" "$OUT"

# 🔴 THE CONTROL, and it is the whole point: a holder that really is NOT this stack's still gets
# the old sentence and the --deep remedy. "Never say it" would be the same defect with the sign
# flipped -- ports.sh's table exists because a stray :8000 makes the next round measure the
# wrong kernel.
reset_fix; rm -f "$DM"
OUT="$(drive 'FX_HELD="8000:999111"; cmd_clean')"
check "  it is not clean"                       "1" "$(rc_of_out "$OUT")"
has   "🔴 a holder that is NOT in the registry still gets the old sentence" \
      "to kill it too:  ndt down --deep" "$OUT"
hasnt "  and is not claimed as this stack's"    "the fabric this stack started is still up" "$OUT"

# ...and the manifest is the RECORD, not the plane: a bmv2 port with no manifest is a stranger.
reset_fix; rm -f "$DM"; rm -f "$FIX/manifest.json"
OUT="$(drive 'FX_HELD="30051:"; cmd_clean')"
has   "🔴 with no manifest, a bmv2 port is a stranger again" \
      "to kill it too:  ndt down --deep" "$OUT"

# Both kinds in one report: two ports, two different sentences, neither swallowing the other.
reset_fix; rm -f "$DM"; ledger kernel 2511227
OUT="$(drive 'FX_HELD="8000:2511227 8080:999111"; cmd_clean')"
has   "  this stack's own port is named as its own" "the fabric this stack started is still up" "$OUT"
has   "  and the stranger still gets --deep"        "to kill it too:  ndt down --deep" "$OUT"
has   "  which names the port it is about"          "held by nothing this stack registered: :8080" "$OUT"

# ==========================================================================================
section "18. a REFUSED 'ndt up p4 <n>' leaves the P4 host knob exactly as it found it"
# ==========================================================================================
# Measured on 2026-09-12, twice and in both directions (cell 4b at 04:14:52 and cell
# 4c at 04:17:57). `ndt up p4 <n>` wrote <n> into
# p4_proxy/mininet/host_count_override BEFORE the H4 topology check, was refused 0.1 s later
# having started nothing at all (`[1/3]` zero times, bmv2 0 -> 0), and never put the file back.
# 4b verbatim, knob 4 on the way in:
#
#     !!  host_count_override: 4 -> 128 (persistent; affects every later run)
#     XX  refusing to build: NDT_TOPO names a model of a different network: 128 host(s) asked
#     XX    the fabric is built from p4_proxy/mininet/host_count_override (128), and the
#
# 🔴 THE THIRD LINE IS THE DEFECT. The refusal told the operator the fabric is built from a
# knob reading 128 -- a value this refused command had written 0.1 s earlier. The operator's
# tree said 4. A refusal that quotes a state only the refusal itself created cannot be acted
# on, and on this machine that file is somebody else's uncommitted change: `ndt status` is the
# only thing that noticed, and it only speaks at `ndt release`.
#
# 🔴 BYTES, not the number. host_count_in skips comment lines and leading whitespace, so a
# file can read 4 and not be the four bytes `4\n` -- which makes "write 4 back" a rewrite and
# not a restore. Every cell below compares the file with od, and the first one gives it a
# comment line that only a byte-for-byte restore can keep.
#
# 🔴 THE DIRECTION THAT WOULD BE WORSE: checking the knob's CURRENT value instead of the count
# on the command line. `NDT_TOPO=<4-host model> ndt up p4 128` with the knob at 4 would then
# compare 4 against a 4-host model, agree, and build -- the H4 defect back, reached by way of
# its own fix. The last cell of this section is that control.
KNOBF="$FIX/p4_proxy/mininet/host_count_override"
knob_hex()  { od -An -tx1 -v < "$KNOBF" 2>/dev/null | tr -d ' \n'; }
knob_put()  { printf '%s' "$1" > "$KNOBF"; }

# -- 4b, verbatim: knob 4, `ndt up p4 128`, NDT_TOPO naming a 4-host model.
reset_fix; rm -f "$DM"
knob_put '# 4 for tonight. NOT committed -- see the lab rules.
4
'
KNOB_BEFORE="$(knob_hex)"
OUT="$(NDT_TOPO="$T4" drive 'up_p4 128')"
check "🔴 the H4 refusal is still a refusal"               "5" "$(rc_of_out "$OUT")"
check "🔴 and the knob is byte-for-byte what this run found it" \
      "$KNOB_BEFORE" "$(knob_hex)"
check "  including the comment a value-only restore would have dropped" "2" \
      "$(wc -l < "$KNOBF")"
check "🔴 and nothing was built"                           "" "$(cat "$FIX/sudo.log")"
has   "  the refusal names the value the operator arrived with" \
      "UNCHANGED at 4" "$OUT"
hasnt "🔴 and no write was announced, because none happened" \
      "host_count_override: 4 -> 128" "$OUT"
# The count on the command line is still what was refused: this is not "the knob wins".
has   "  while the size this run asked for is still named" "128 host(s) asked for on the p4 plane" "$OUT"

# -- 4c, the mirror: knob 128, `ndt up p4 4`, NDT_TOPO naming the 128-host model.
reset_fix; rm -f "$DM"
knob_put '128
'
KNOB_BEFORE="$(knob_hex)"
OUT="$(NDT_TOPO="$T128" drive 'up_p4 4')"
check "🔴 the mirror direction is refused as well"         "5" "$(rc_of_out "$OUT")"
check "🔴 and its knob is untouched too"                   "$KNOB_BEFORE" "$(knob_hex)"
has   "  quoting ITS entry value, not the 4 it was asked for" "UNCHANGED at 128" "$OUT"

# -- the other refusal decided from the same reading: no model of that size exists at all.
reset_fix; rm -f "$DM"
knob_put '4
'
KNOB_BEFORE="$(knob_hex)"
OUT="$(drive 'up_p4 12')"
check "  a size no model has is still refused"             "1" "$(rc_of_out "$OUT")"
has   "  by the message that says which sizes have a model" "no P4 topology model in setting/ has 12 hosts" "$OUT"
check "🔴 and that refusal leaves the knob alone as well"  "$KNOB_BEFORE" "$(knob_hex)"

# -- a claim somebody else holds. This refusal is three checks further down than H4, so it is
# the one that says whether the knob write really moved BELOW all of them and not just below
# the topology test.
reset_fix; rm -f "$DM"
knob_put '4
'
KNOB_BEFORE="$(knob_hex)"
OUT="$(drive 'foreign_claim() { echo "someone-else -- 40m left"; }
up_p4 128')"
check "  a foreign claim still refuses the bring-up"       "5" "$(rc_of_out "$OUT")"
check "🔴 and the knob is still the operator's"            "$KNOB_BEFORE" "$(knob_hex)"

# -- and preflight, which is the last refusal before the machine changes.
reset_fix; rm -f "$DM"
knob_put '4
'
KNOB_BEFORE="$(knob_hex)"
OUT="$(FX_LAB_KERNEL_DIR="$FIX/other-tree" drive 'up_p4 128')"
check "  a lab that acts in another tree still refuses"    "1" "$(rc_of_out "$OUT")"
check "🔴 and that refusal moved nothing either"           "$KNOB_BEFORE" "$(knob_hex)"

# -- 🔴 A BRING-UP THAT DID CHANGE THE MACHINE AND WAS TAKEN BACK DOWN. rollback_up says "the
# machine is back to what it was before this 'ndt up'", and the knob is part of the machine:
# it is the one file `ndt up p4 <n>` writes that outlives the run.
#
# 🔴 The knob here carries a COMMENT, and that is the whole reason this cell is the one with
# an annotated file: this is the only path in the section where the knob is really written and
# really put back, so it is the only place where "write $KNOB_ENTRY back" and "restore the
# bytes" can be told apart. host_count_in reads 4 out of both.
reset_fix; rm -f "$DM"; echo "0 10" > "$FIX/bmv2.seq"
knob_put '# 4 for tonight, not committed
4
'
KNOB_BEFORE="$(knob_hex)"
rc_for topo-start 1
OUT="$(drive 'up_p4 128')"
check "  a bring-up whose fabric never started is red"     "1" "$(rc_of_out "$OUT")"
has   "  and it rolled back"                               "rollback" "$OUT"
check "🔴 and the rollback put the knob back too"          "$KNOB_BEFORE" "$(knob_hex)"
check "  bytes, so the comment survived the round trip"    "2" "$(wc -l < "$KNOBF")"
has   "  and the put-back is announced, not silent"        "host_count_override put back to 4" "$OUT"

# -- 🔴 THE WRITE STILL HAPPENS. Everything above is satisfied by an `ndt up p4 <n>` that never
# writes the knob at all -- and then the fabric is built at whatever the last round left, which
# is what the NOT RESTORED check exists to catch. This is the success path, and the knob has to carry the count.
reset_fix; rm -f "$DM"; echo "0 10" > "$FIX/bmv2.seq"
mk_topo StaticNetworkTopologyP4_10Switches_8Hosts.json 8 56
knob_put '4
'
OUT="$(drive 'up_p4 8')"
check "🔴 a bring-up that was NOT refused is green"        "0" "$(rc_of_out "$OUT")"
check "🔴 and the knob carries the count it was given"     "8" "$(cat "$KNOBF")"
has   "  and the write is still announced as persistent"   "host_count_override: 4 -> 8 (persistent" "$OUT"
has   "  the fabric really was built"                      "topo-start" "$(cat "$FIX/sudo.log")"

# -- ...and a bring-up whose VERIFY failed keeps it: the fabric is up at that size, and a knob
# that no longer described it would send the next `ndt up p4` to a different network. This is
# the one non-zero path that must NOT put the knob back.
reset_fix; rm -f "$DM"; echo "0 10" > "$FIX/bmv2.seq"
knob_put '4
'
OUT="$(drive 'FX_VERIFY_RC=1
up_p4 8')"
check "  a bring-up that came up and failed verify is red" "1" "$(rc_of_out "$OUT")"
check "🔴 and the knob still describes the fabric that IS up" "8" "$(cat "$KNOBF")"
hasnt "  nothing was rolled back"                          "rollback" "$OUT"

# -- 🔴 THE CONTROL for the whole section: the refusal is still decided from the COUNT ON THE
# COMMAND LINE. Knob 4, `ndt up p4 128`, NDT_TOPO naming the 128-host model: the model and the
# request agree, so this must be built -- a fix that compared NDT_TOPO against the knob's
# current value would refuse it and put H4's own defect back the other way round.
reset_fix; rm -f "$DM"; echo "0 10" > "$FIX/bmv2.seq"
knob_put '4
'
OUT="$(NDT_TOPO="$T128" drive 'up_p4 128')"
check "🔴 a model that matches the COUNT ASKED FOR is still built" "0" "$(rc_of_out "$OUT")"
hasnt "  and is not refused as another network"            "a model of a different network" "$OUT"
check "  the knob was written to the size that was built"  "128" "$(cat "$KNOBF")"

# ==========================================================================================
section "19. the claim note carries the verdict 'verify clean' reached"
# ==========================================================================================
# Measured 2026-09-12 04:16:03, .test_run/lab.claim verbatim after the tenth round's teardown:
#
#     note=down at 2026-09-12 04:16:03 did NOT verify clean; claim kept -- read 'running'
#          below, not this note
#
# and in the same teardown's log, four steps above it, `verify clean`'s five lines were all
# `ok` and the last word was `clean`. The note took `$down_rc`, and on a live P4 fabric that rc
# was 1 for a reading taken in the MIDDLE of the teardown (G-43). A second run saw the same pair.
#
# 🔴 THE HALF THAT SURVIVED G-43'S FIX. `ndt down`'s rc has three sources and only some of them
# are about residue: a component that ended on a FATAL SIGNAL is reported once out of a .exit
# record and can be LAST ROUND'S ending (00-COMMON, 09-12). That is a true non-zero over a
# machine `verify clean` found spotless -- and the note said "did NOT verify clean" about it.
# The note is a sentence about the MACHINE, so it follows what was verified; the rc is the
# command's, and stays what it was.
#
# 🔴 AND IT IS NOT THE RC RENAMED. Two teardowns with the same rc get different sentences
# (cells 2 and 3 below, both rc 1) and two with different rcs get the same one (cells 1 and 2,
# rc 0 and rc 1). A note copied from the rc cannot do both.
#
# 🔴 THE NOTE OUTLIVES THE ROUND. That run's own baseline carried the 02:26 version of this
# sentence from the session before it, and the note's own tail -- "read 'running' below, not
# this note" -- is the tool admitting the sentence is not to be trusted. That is why this is
# pinned on the FILE and not on the screen.
NOTE_OWNER=ndt7-owner
IN_USE="in use: ndt up p4 4 at 2026-09-12 04:07:04 by $NOTE_OWNER"
mk_claim_note() {   # <note>
    printf 'owner=%s\nexpires=%s\nnote=%s\nexclusive_cpu=\nmeasuring=\n' \
        "$NOTE_OWNER" "$(( $(date +%s) + 3600 ))" "$1" > "$FIX/.test_run/lab.claim"
}
cnote() { sed -n 's/^note=//p' "$FIX/.test_run/lab.claim" 2>/dev/null | head -1; }

# -- 1. the live-P4 shape G-43 fixed: rc 0, everything verified.
reset_fix; rm -f "$DM"; rc_for stack_down 1; out_for stack_down "$STACK_DOWN_LIVE_P4"
mk_claim_note "$IN_USE"
OUT="$(NDT_OWNER="$NOTE_OWNER" drive 'cmd_down')"
check "  a live-P4 teardown that ended clean is green" "0" "$(rc_of_out "$OUT")"
has   "  and 'verify clean' really ran"                "ports closed" "$OUT"
has   "🔴 the note says the machine was verified clean" "verified clean" "$(cnote)"
hasnt "🔴 and does not say the opposite"               "did NOT verify clean" "$(cnote)"
has   "  the claim is still kept, not released"        "claim kept" "$(cnote)"
hasnt "  and the 'in use' sentence is gone"            "in use" "$(cnote)"

# -- 2. 🔴 THE DEFECT. rc 1 from an ending that happened in an EARLIER round, over a machine
# `verify clean` found spotless. This is the pair read off the screen and the claim on 2026-09-12.
reset_fix; rm -f "$DM"; rc_for stack_down 1
out_for stack_down "  🔴 kernel did not stop cleanly: killed by SIGKILL"
mk_claim_note "$IN_USE"
OUT="$(NDT_OWNER="$NOTE_OWNER" drive 'cmd_down')"
check "  the teardown is red for that ending"          "1" "$(rc_of_out "$OUT")"
has   "  and says whose ending it is"                  "ENDING FROM AN EARLIER ROUND" "$OUT"
has   "🔴 the note STILL says the machine verified clean" "verified clean" "$(cnote)"
hasnt "🔴 a clean machine is not written down as unverified" "did NOT verify clean" "$(cnote)"
has   "  while the non-zero it did end on is not hidden" "exits 1" "$(cnote)"

# -- 3. residue really found: the other sentence, and which half found it.
reset_fix; rm -f "$DM"
mk_claim_note "$IN_USE"
OUT="$(NDT_OWNER="$NOTE_OWNER" drive 'cmd_clean() { err "bmv2 switches: 10 still running"; return 1; }
cmd_down')"
check "  a teardown that left residue is red"          "1" "$(rc_of_out "$OUT")"
has   "🔴 and its note says it did not verify clean"   "did NOT verify clean" "$(cnote)"
has   "  naming the half that could not verify"        "the residue check" "$(cnote)"
has   "  with the sentence that says not to act on it" "read 'running' below, not this note" "$(cnote)"

# -- 4. the sweep is the other half, and it is NOT the residue check: cleanup sweeps patterns
# cmd_clean does not look at, so a reader told "the residue check" would look in the wrong place.
# [Co-developed with claude code -- Adam] The fixture prints what the real helper prints when its sweep ran and
# a survivor outlived it: the survivor and the closing line. Without the closing line ndt no longer says the
# sweep ran, and the note's entry is the other one (section 29 (j)).
reset_fix; rm -f "$DM"; rc_for cleanup 1; out_for cleanup "  STILL RUNNING  simple_switch_grpc pid 4242 (TERM and KILL both refused or ignored)
cleanup INCOMPLETE -- something above survived TERM and KILL"
mk_claim_note "$IN_USE"
OUT="$(NDT_OWNER="$NOTE_OWNER" drive 'cmd_down')"
check "  a sweep that did not finish is red"           "1" "$(rc_of_out "$OUT")"
has   "🔴 and the note names the sweep"                "the [3/3] sweep" "$(cnote)"
hasnt "  as a sweep that ran, not one that did not"    "the [3/3] sweep (it" "$(cnote)"
hasnt "  not the half that was green"                  "the residue check" "$(cnote)"

# -- 5. and the deferred ports, re-read after [3/3] and still held: a third half, named.
reset_fix; rm -f "$DM"; rc_for stack_down 1; out_for stack_down "$STACK_DOWN_LIVE_P4"
mk_claim_note "$IN_USE"
OUT="$(NDT_OWNER="$NOTE_OWNER" drive 'FX_HELD="30051: 9091:"
cmd_clean() { ok "ports closed: the fixture asserts nothing survived"; return 0; }
cmd_down')"
check "  ports still held after the sweep are red"     "1" "$(rc_of_out "$OUT")"
has   "🔴 and the note names the port re-reading"      "port(s) still held" "$(cnote)"

# -- 6. the control that keeps the note a description and not a lease: a claim that is not ours
# is still not narrated, and no claim is still not invented.
reset_fix; rm -f "$DM"
printf 'owner=%s\nexpires=%s\nnote=%s\nexclusive_cpu=\nmeasuring=\n' \
    somebody-else "$(( $(date +%s) + 3600 ))" "$IN_USE" > "$FIX/.test_run/lab.claim"
OUT="$(NDT_OWNER="$NOTE_OWNER" drive 'cmd_down')"
check "  a teardown over somebody else's claim is green" "0" "$(rc_of_out "$OUT")"
check "🔴 and their note is untouched"                 "$IN_USE" "$(cnote)"
has   "  while saying out loud that it was not updated" "the claim note was NOT updated" "$OUT"
reset_fix; rm -f "$DM" "$FIX/.test_run/lab.claim"
OUT="$(NDT_OWNER="$NOTE_OWNER" drive 'cmd_down')"
check "  with no claim at all the teardown is green"   "0" "$(rc_of_out "$OUT")"
check "🔴 and no claim file is invented to narrate"    "gone" \
      "$( [[ -f "$FIX/.test_run/lab.claim" ]] && echo present || echo gone )"

# ==========================================================================================
section "20. a REFUSED 'ndt up' exits 5; a DIRTY READING still exits 1"
# ==========================================================================================
# 2026-09-12: one vocabulary across up, down and clean.
#   rc 1  something was MEASURED and it was dirty -- alive, held, would not stop
#   rc 3  nothing was measured, because there was nothing to measure
#   rc 5  a guard REFUSED; this command did not act at all
# rc 0 is left for "measured, and clean". The three tables in `ndt help` say the same thing,
# and tests/shell/test_ndt_honesty.sh section 5I reads them.
#
# 🔴 THE DIRECTION THAT MATTERS, and every control below is one of its corners: "make every
# non-zero refusal 5" is not the change. A bring-up that refused because it FOUND something --
# a stray on :8000, a live Mininet, a fabric older than the pipeline -- measured the machine and
# is still rc 1. The distinction is between "I looked and it is dirty" and "I declined to look".
#
# 🔴 The knob is put back to 4 here, and reset_fix deliberately does not do it: section 18
# drives the knob rewrites and leaves whatever its last case wrote. Without this line the reuse
# branch below compares a 128-host knob against a 4-host fabric, takes the REBUILD path instead,
# and the cell that is meant to be about stale_pipeline passes for a reason that has nothing to
# do with it -- measured here 2026-09-12 12:2x: rc 0, with no refusal printed at all.
echo 4 > "$FIX/p4_proxy/mininet/host_count_override"
reset_fix
OUT="$(drive 'foreign_claim() { echo "somebody-else (until 03:00)"; }
up_p4')"
check "🔴 a lab claimed by somebody else refuses with rc 5" "5" "$(rc_of_out "$OUT")"
has   "  and the sentence an operator reads is unchanged" "the lab is claimed by somebody-else" "$OUT"
check "  🔴 and nothing was built"                        ""  "$(cat "$FIX/sudo.log")"

reset_fix
OUT="$(drive 'in_flight() { echo "iperf3 -c 10.0.0.33 -t 200"; }
up_p4')"
check "🔴 a measurement in flight refuses with rc 5"      "5" "$(rc_of_out "$OUT")"
has   "  naming what is running"                          "iperf3 -c 10.0.0.33 -t 200" "$OUT"

# H4 on the OVS side. Section 8 pins the P4 one; one plane changed is not both -- up_p4 and
# up_ovs carry two copies of this refusal, and they have drifted before (the stray-newline
# regression in section 11 was in both).
reset_fix
OUT="$(NDT_TOPO="$T128" drive 'up_ovs 4')"
check "🔴 H4 refuses with 5 on the OVS side too"          "5" "$(rc_of_out "$OUT")"
has   "  and still says the size is the verb there"       "the size is the VERB" "$OUT"

# 🔴 The WIRING, and the trap it is about: up_ovs does housekeeping between the refusal and its
# own `return`, and `rm -f "$fifo" "$out"; return $?` returns the rc of `rm`. Both planes, both
# guards, and the control that a preflight which failed for an ordinary reason is NOT promoted.
reset_fix
OUT="$(drive 'preflight() { return 5; }
up_p4')"
check "🔴 up_p4 carries preflight's refusal code out"     "5" "$(rc_of_out "$OUT")"
OUT="$(drive 'preflight() { return 1; }
up_p4')"
check "🔴 and a preflight that failed for any other reason is still 1" "1" "$(rc_of_out "$OUT")"
reset_fix
OUT="$(drive 'preflight() { return 5; }
up_ovs 4')"
check "🔴 up_ovs carries it out too, past its own rm -f"  "5" "$(rc_of_out "$OUT")"
OUT="$(drive 'preflight() { return 1; }
up_ovs 4')"
check "  and 1 stays 1 on that path as well"             "1" "$(rc_of_out "$OUT")"
reset_fix
OUT="$(drive 'record_up_target() { return 5; }
up_p4')"
check "🔴 record_up_target's refusal reaches up_p4's caller" "5" "$(rc_of_out "$OUT")"
reset_fix
OUT="$(drive 'record_up_target() { return 5; }
up_ovs 4')"
check "  and up_ovs's"                                    "5" "$(rc_of_out "$OUT")"

# 🔴 PRECEDENCE, decided here and written into the help: preflight folds several checks into one
# answer, and a teardown in flight can coincide with a port this bring-up would also refuse on.
# The refusal wins, because the actionable sentence is "wait for that teardown" -- and the port
# it would otherwise send the operator hunting is very likely one that teardown is releasing.
reset_fix; rm -f "$DM"
printf 'pid=%s\nat=2026-09-12T11:00:00+0800\nby=other-owner\n' "$$" > "$DM"
OUT="$(FX_HELD="8000:992261" drive 'preflight p4')"
check "🔴 a refusal and a dirty reading together: the refusal wins" "5" "$(rc_of_out "$OUT")"
has   "  and the dirty reading is still PRINTED, not hidden" "not part of this checkout" "$OUT"
has   "  while the remedy is the teardown, not the port"     "wait for it to finish" "$OUT"
rm -f "$DM"

# 🔴 THE CONTROLS. Each of these is a bring-up that refused because it MEASURED something.
reset_fix
OUT="$(FX_HELD="8000:992261" drive 'preflight ovs')"
check "🔴 a stray holding :8000 is a dirty reading, still 1" "1" "$(rc_of_out "$OUT")"
reset_fix
OUT="$(FX_MN=14 drive 'up_ovs 4')"
check "🔴 a live Mininet is a dirty reading, still 1"      "1" "$(rc_of_out "$OUT")"
has   "  naming the wedge it would trigger"                "wedge trigger" "$OUT"
reset_fix
OUT="$(drive 'stale_pipeline() { return 0; }
FX_BMV2=10 FX_TOPO_SESSION=1 up_p4')"
check "🔴 a fabric older than the pipeline is a dirty reading, still 1" "1" "$(rc_of_out "$OUT")"
has   "  naming what those switches are NOT running"       "are NOT running" "$OUT"
reset_fix
OUT="$(drive 'up_p4 abc')"
check "  a usage error is still 2, not 5"                  "2" "$(rc_of_out "$OUT")"
OUT="$(drive 'up_ovs 16')"
check "  and so is a size the OVS plane cannot build"      "2" "$(rc_of_out "$OUT")"
reset_fix; rm -f "$DM"
OUT="$(drive 'preflight p4')"
check "  🔴 and with nothing wrong at all, preflight is still 0" "0" "$(rc_of_out "$OUT")"

# ==========================================================================================
section "21. 'ndt clean' answers 3 when there was nothing to judge, 5 when refused"
# ==========================================================================================
# 2026-09-12: "not measured" is not "clean". `ndt clean` on a machine where no fabric was ever started walked five
# assertions over an empty process table, found nothing, printed `clean` and exited 0 --
# byte-identical, to any script, to a teardown that removed ten bmv2 switches and proved them gone.
# The manual sends a first-time reader to this command to VERIFY a lab; the answer it gave on a
# machine with no lab at all was the answer it gives on a lab that was torn down correctly.
#
# 🔴 The verdict LINE is asserted with grep -x, not with a substring. `clean` occurs inside
# `not clean` and inside every sentence about being clean, and this whole group is about which
# of two words that line is.
reset_fix; rm -f "$DM" "$FIX/manifest.json"
OUT="$(drive 'cmd_clean')"
check "🔴 an empty machine is rc 3, not rc 0"        "3" "$(rc_of_out "$OUT")"
check "🔴 and the verdict line is NOT 'clean'"       "0" "$(grep -cx 'clean' <<<"$OUT")"
check "  it says it judged nothing"                  "1" "$(grep -cx 'nothing to judge' <<<"$OUT")"
has   "  naming the three populations it found empty" "no port in ports.sh" "$OUT"
has   "  and that 3 is not a clean bill"             "is not the same statement" "$OUT"

# 🔴 THE SEAM, and the pair that gives it discriminating power: the SAME empty machine, read
# once as an assertion in its own right and once as the last step of a teardown that had
# something to remove. `ndt down`'s verify clean is about the fabric it just took out -- the
# subject was established before it acted -- so "nothing here" is its RESULT.
reset_fix; rm -f "$DM" "$FIX/manifest.json"
OUT="$(drive 'cmd_clean "the fabric this teardown was asked to remove"')"
check "🔴 with a subject supplied by the caller, the same machine is 0" "0" "$(rc_of_out "$OUT")"
check "  and the verdict line is 'clean'"            "1" "$(grep -cx 'clean' <<<"$OUT")"

# A registry entry is a subject on its own: .test_run/pids/ is what `ndt down` acts on, so a
# machine that has one has something for this command to be about.
# [Co-developed with claude code -- Adam]
# 🔴 A LIVE entry: a `sleep` this cell spawns (before the pidfile is written, so it is not a recycled
# number either) and kills straight after. It was 992261 until 2026-09-25 -- a number nothing on
# this machine holds, i.e. a STALE entry, which is NOT something to judge; the stale half lives in
# tests/shell/test_ndt_ovs_claim.sh section 10. Not this suite's own shell: if a regression ever
# made this path signal what the registry names, it must hit a fixture and not the harness.
( exec sleep 120 ) >/dev/null 2>&1 </dev/null &
REG_LIVE=$!
reset_fix; rm -f "$DM" "$FIX/manifest.json"; ledger kernel "$REG_LIVE"
OUT="$(drive 'cmd_clean')"
check "🔴 a pidfile in the registry is a subject: rc 0" "0" "$(rc_of_out "$OUT")"
check "  and the verdict line is 'clean'"            "1" "$(grep -cx 'clean' <<<"$OUT")"
[[ "$(cat "/proc/$REG_LIVE/comm" 2>/dev/null)" == sleep ]] && kill -KILL "$REG_LIVE" 2>/dev/null
wait "$REG_LIVE" 2>/dev/null

# 🔴 THE CONTROLS. "Answer 3 when nothing is running" would swallow every stray this command
# exists to find -- the empty registry is exactly the state a stray nobody started leaves.
reset_fix; rm -f "$DM"
OUT="$(FX_BMV2=10 drive 'cmd_clean')"
check "🔴 ten switches still running is 1, not 3"    "1" "$(rc_of_out "$OUT")"
check "  and the verdict line is 'not clean'"        "1" "$(grep -cx 'not clean' <<<"$OUT")"
reset_fix; rm -f "$DM" "$FIX/manifest.json"
OUT="$(FX_HELD="8000:992261" drive 'cmd_clean')"
check "🔴 a stray holding :8000 with an EMPTY registry is 1, not 3" "1" "$(rc_of_out "$OUT")"
has   "  and it is still named as a stranger"        "this stack did not start it" "$OUT"

# The refusal, and its precedence: an empty machine plus somebody else's teardown is 5. A
# command that refused did not measure the machine at all, so it cannot report 3 about it.
reset_fix; rm -f "$DM" "$FIX/manifest.json"
printf 'pid=%s\nat=2026-09-12T12:00:00+0800\nby=other-owner\n' "$$" > "$DM"
OUT="$(drive 'cmd_clean')"
check "🔴 a refusal outranks 'nothing to judge'"     "5" "$(rc_of_out "$OUT")"
has   "  and says what it is refusing on"            "an 'ndt down' from this checkout is still running" "$OUT"
check "  and judged nothing"                         "0" "$(grep -cx 'nothing to judge' <<<"$OUT")"
rm -f "$DM"

# 🔴 The one this must not break, again: a teardown that HAD something to remove still ends on
# `clean` and still exits 0. reset_fix leaves the manifest in place, which is that subject.
reset_fix; rm -f "$DM"
OUT="$(drive 'cmd_down')"
check "🔴 the teardown's own verify clean still ends on 'clean'" "1" "$(grep -cx 'clean' <<<"$OUT")"
check "  and the teardown is still rc 0"             "0" "$(rc_of_out "$OUT")"

# ==========================================================================================
section "22. 'ndt down' answers 3 when there was nothing to tear down, 5 when refused"
# ==========================================================================================
# 2026-09-12. The third table of the same three words. `ndt down` on a lab that was already down
# printed its four steps, verified an empty machine and exited 0 -- indistinguishable, to the
# caller, from a teardown that removed a fabric and proved it gone. A recording of exactly that pair
# was made on 09-12 ("two live OVS teardowns and one already-down lab: rc 0") and had no way to tell
# the third one from the other two except by reading the log.
reset_fix; rm -f "$DM" "$FIX/manifest.json"
OUT="$(drive 'cmd_down')"
check "🔴 tearing down an already-down lab is rc 3, not rc 0" "3" "$(rc_of_out "$OUT")"
check "  and the verdict line says what it measured" "1" \
      "$(grep -cx 'nothing was up to tear down' <<<"$OUT")"
has   "  naming the three populations it found empty" "no registry entry" "$OUT"
# 🔴 The direction this must not go: 3 is a verdict, not a shortcut. Every step still runs --
# they are idempotent, and a teardown that skipped them on an empty reading would be the
# reading deciding whether to act.
SUDO="$(cat "$FIX/sudo.log")"
has   "  🔴 the topo session was still stopped"       "topo-stop" "$SUDO"
has   "  🔴 and the sweep still ran"                  "cleanup" "$SUDO"
has   "  and stack.sh was still asked to go down"     "down" "$(cat "$FIX/stack.log")"

# 🔴 THE NOTE, which outlives the round: a teardown that had nothing to tear down must not
# write "verified clean" into .test_run/lab.claim. That sentence is read by the next session.
reset_fix; rm -f "$DM" "$FIX/manifest.json"
mk_claim_note "$IN_USE"
OUT="$(NDT_OWNER="$NOTE_OWNER" drive 'cmd_down')"
check "🔴 the note does not claim a clean machine was verified" "0" \
      "$(grep -cF 'verified clean' <<<"$(cnote)")"
has   "  it says there was nothing up"                "nothing was up to tear down" "$(cnote)"
has   "  the claim is still kept"                     "claim kept" "$(cnote)"
hasnt "  and the 'in use' sentence is still taken back" "in use" "$(cnote)"

# 🔴 CONTROLS. A teardown that HAD a subject is unchanged in every respect.
reset_fix; rm -f "$DM"
OUT="$(drive 'cmd_down')"
check "🔴 a teardown with something to remove is still rc 0" "0" "$(rc_of_out "$OUT")"
check "  and still ends on 'clean'"                   "1" "$(grep -cx 'clean' <<<"$OUT")"
has   "  🔴 it names what it was about"               "this teardown is about:" "$OUT"
has   "  naming the manifest the sweep is going to remove" "the switch manifest" "$OUT"
# 🔴 And the ordering that makes that work: the manifest is gone by the time anything else
# looks, because `cleanup` removes it. A subject read after the sweep is always empty.
reset_fix; rm -f "$DM"
mk_claim_note "$IN_USE"
OUT="$(NDT_OWNER="$NOTE_OWNER" drive 'cmd_down')"
has   "🔴 a subject the sweep removes still counts as one" "verified clean" "$(cnote)"

# A dirty reading outranks "nothing was measured": an empty lab whose stack.sh half reports
# last round's fatal ending is rc 1, and that 1 is the one A1-b connected.
reset_fix; rm -f "$DM" "$FIX/manifest.json"; rc_for stack_down 1
OUT="$(drive 'cmd_down')"
check "🔴 an empty lab with a non-zero stack.sh half is 1, not 3" "1" "$(rc_of_out "$OUT")"
check "  and the verdict line is not the empty one"   "0" \
      "$(grep -cx 'nothing was up to tear down' <<<"$OUT")"

# The three refusals, all 5 now. Each is decided before the machine is touched, which is why
# each one also has to leave the sweep unrun.
reset_fix; rm -f "$DM"
OUT="$(drive 'foreign_claim() { echo "somebody-else (until 03:00)"; }
cmd_down')"
check "🔴 a foreign claim refuses the teardown with 5" "5" "$(rc_of_out "$OUT")"
has   "  and --force is still the way past it"        "ndt down --force" "$OUT"
check "  🔴 and nothing was swept"                    "absent" \
      "$(grep -qF cleanup "$FIX/sudo.log" && echo present || echo absent)"
reset_fix; rm -f "$DM"
OUT="$(drive 'measuring_declared() { echo "reader nsr, do not tear down"; }
cmd_down')"
check "🔴 a DECLARED measurement refuses with 5"      "5" "$(rc_of_out "$OUT")"
has   "  quoting the declaration it is protecting"    "reader nsr" "$OUT"
reset_fix; rm -f "$DM"
OUT="$(drive 'in_flight() { echo "iperf3 -c 10.0.0.33 -t 200"; }
cmd_down')"
check "🔴 a measurement in flight refuses with 5"     "5" "$(rc_of_out "$OUT")"
has   "  naming what is running"                      "iperf3 -c 10.0.0.33 -t 200" "$OUT"

# 🔴 The overrides and the usage code are untouched: --force is the one way past all three, and
# a wrong flag is still a wrong flag.
reset_fix; rm -f "$DM"
OUT="$(drive 'foreign_claim() { echo "somebody-else"; }
cmd_down --force')"
check "  --force still tears down over a foreign claim" "0" "$(rc_of_out "$OUT")"
OUT="$(drive 'cmd_down --nope')"
check "  an unknown option is still 2, not 5"        "2" "$(rc_of_out "$OUT")"

# ==========================================================================================
section "23. [3/3] says it ran the Mininet sweep for you"
# ==========================================================================================
# `ndt down` no longer repeats stack.sh's advice to run the Mininet sweep by hand --
# inside a teardown that advice is wrong, because [3/3] has already done it. What was left is a
# teardown that runs the sweep and never says so: an operator following the manual, which does
# carry that hand-typed command, has no way to tell that it is redundant here. The step now
# says it itself (2026-09-12).
reset_fix; rm -f "$DM"
OUT="$(drive 'cmd_down')"
has   "🔴 [3/3] says it ran the Mininet sweep"    "this step ran the Mininet sweep (mn -c) for you" "$OUT"
has   "  naming the verb that does it"            "'ndtwin-lab cleanup'" "$OUT"
has   "  and why the [1/3] advice is filtered"    "already acted on" "$OUT"

# 🔴 THE CONTROL, and it is the whole reason this is delicate: the sentence stack.sh prints at
# [1/3] is still suppressed. Saying "I did the sweep" is not a licence to let the advice that
# tells the operator to do it by hand back into the same output.
reset_fix; rm -f "$DM"
out_for stack_down "Mininet was started manually (not by this script); run: sudo mn -c"
OUT="$(drive 'cmd_down')"
hasnt "🔴 stack.sh's hand-typed advice is still filtered out" "Mininet was started manually" "$OUT"
has   "  while [3/3] still says what it did"      "this step ran the Mininet sweep" "$OUT"

# It is said whenever the sweep RAN, whatever its own exit status was: "I ran it" and "it finished" are
# two statements, and the second one already has its own line and its own rc. [Co-developed with claude
# code -- Adam] The fixture prints what the helper's cleanup prints when its sweep ran and something
# survived (section 29 pins both lines against the helper's source); a sweep that did not run is section 29.
reset_fix; rm -f "$DM"; rc_for cleanup 1
out_for cleanup "  STILL RUNNING  simple_switch_grpc pid 4242 (TERM and KILL both refused or ignored)
cleanup INCOMPLETE -- something above survived TERM and KILL"
OUT="$(drive 'cmd_down')"
has   "  it is said when the sweep ran and did not finish" "this step ran the Mininet sweep" "$OUT"
check "  which is still a failed teardown"        "1" "$(rc_of_out "$OUT")"
has   "  and the failure still has its own line"  "the sweep did not finish" "$OUT"

# ==========================================================================================
section "24. the OVS bring-up prints the way IN, like the P4 one"
# ==========================================================================================
# `ndt up p4` ended on `proxy :8081  kernel :8000  Mininet CLI: sudo tmux -L ndtwinlab attach -t
# topo`; `ndt up ovs` ended on nothing of the kind, so an operator who had just built a 128-host
# OVS fabric was not told how to get into it -- on the plane that IS the default. It was added on
# 2026-09-12.
#
# 🔴 One function for both planes, and that is the point: two copies of a command an operator
# pastes drift, and this file already has the evidence (up_p4 and up_ovs carry two copies of the
# H4 unpacking, and section 11 exists because one of them was wrong).
reset_fix
OUT="$(drive 'lab_entry_points ovs')"
has   "🔴 the OVS line carries the Mininet CLI command" \
      "Mininet CLI: sudo tmux -L ndtwinlab attach -t topo" "$OUT"
has   "  with the kernel's port"                       "kernel :8000" "$OUT"
has   "  and Ryu's, which is the OVS plane's control plane" "Ryu :8080" "$OUT"
hasnt "  🔴 and NOT a proxy, which the OVS plane does not have" ":8081" "$OUT"
OUT="$(drive 'lab_entry_points p4 fresh')"
has   "  the P4 line, for a fabric this run started with NTG in cli" \
      "proxy :8081   kernel :8000   Mininet CLI: sudo tmux -L ndtwinlab attach -t topo" "$OUT"
# [Co-developed with claude code -- Adam]
# 🔴 THE WHOLE BRING-UP, both ways. A fabric this run built gets the mode its NTG config names;
# one it reused (same switch and host counts, so `ndt up p4` takes the reuse path) holds whatever
# NTG read when it started, and the ready line must not claim the config's mode for it.
# verify_p4 (stubbed in this file) is where the ready line is printed; here it prints only that
# line, with the word up_p4 left for it.
ENTRY='verify_p4() { echo READY; lab_entry_points p4 "${UP_P4_FABRIC:-}"; }'
reset_fix; echo "0 10" > "$FIX/bmv2.seq"
OUT="$(drive "$ENTRY; up_p4")"
has   "🔴 a fabric this run started: the ready line names the pane's mode" \
      "Mininet CLI: sudo tmux -L ndtwinlab attach -t topo" "$(grep -A1 '^READY' <<<"$OUT")"
reset_fix
OUT="$(FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 drive "$ENTRY; up_p4")"
has   "  (the reuse path was taken)"                   "reusing" "$OUT"
has   "  (and it reached the ready line)"              "READY" "$OUT"
hasnt "🔴 a reused fabric: the ready line claims no mode" "Mininet CLI" "$OUT"
has   "  and says the fabric was reused"               "reused a running fabric" "$OUT"
check "  verify_p4's ready line is the one passing it on" "1" \
      "$(grep -c 'lab_entry_points p4 "${UP_P4_FABRIC:-}"' "$NDT")"

# 🔴 THE CROSS-FILE CELL, and the one with real discriminating power: the command printed here
# is the command ndtwin-lab itself hands out at each of its three launch verbs. A session name
# or socket typed twice is a paste that stops working the day one of them moves.
# 🔴 The REPO's helper, not the one beside the ndt under test: the mutation gate points
# NDT_UNDER_TEST at a copy carrying only ports.sh / sudo_surface.sh / components.env, so
# `dirname "$NDT"` there has no ndtwin-lab at all and this cell went red for every mutant --
# measured 2026-09-12 13:1x, `mutate_ndt_up_down_robust` refused with `baseline is RED`.
LABFILE="$HERE/../../tools/test_workflow/ndtwin-lab"
ATTACH="$(drive 'lab_attach_cmd' | head -1)"
check "🔴 that command is what ndtwin-lab itself prints, at all three launch verbs" "3" \
      "$(grep -cF "(attach: $ATTACH)" "$LABFILE")"

# The wiring: both planes call it, and only from the branch that says the lab is ready.
check "  up_ovs calls it"                              "1" "$(grep -c 'lab_entry_points ovs' "$NDT")"
check "  and up_p4 calls it"                           "1" "$(grep -c 'lab_entry_points p4' "$NDT")"
check "  🔴 and each call sits under 'up. ready'"      "2" \
      "$(grep -A1 'say "up\. \${G}ready\${N}"' "$NDT" | grep -c lab_entry_points)"

# ==========================================================================================
section "25. 'cannot tell' (ndt_port_open rc 2) is never read as closed, at any caller"
# ==========================================================================================
# [Co-developed with claude code -- Adam]
# ports.sh: 0 open, 1 closed, 2 cannot tell, and "callers must not fold 2 into closed". Two of
# ndt's four callers did (`|| continue` in preflight's ownership step, `&&` in the deferred-port re-read),
# and the re-read then printed "closed by [3/3]" for a port it had not read. Each caller's answer
# to 2 is pinned here: named with its reason, never reported clear; whether it changes the rc is
# per caller (see the comment at each site in ndt).

# Preflight: like a holder we cannot see -- named, and NOT refused.
reset_fix
OUT="$(FX_BLIND=6343 drive 'preflight ovs')"
check "🔴 preflight: a port that cannot be probed is not a refusal" "0" "$(rc_of_out "$OUT")"
has   "  but the ownership step names it, with a reason" ":6343 (udp) could not be probed (" "$OUT"
has   "  and says its ownership is not checked"           "is NOT checked" "$OUT"
hasnt "  and never calls it foreign"                      "not part of this checkout" "$OUT"

# --deep: named with a reason, and "nothing left" is not said; the sweep's rc stays 0.
# deep_sweep SIGNALS whatever pid its listener lookup returns, and this suite's fixture pids are
# made up (992261 and the like) -- so `kill` is a recording stub in this drive: one FX_HELD added
# here must never TERM a real process.
reset_fix
OUT="$(FX_BLIND=6343 drive 'kill() { echo "kill $*" >>"$FIX/kill.log"; return 1; }
deep_sweep')"
check "  deep_sweep: rc unchanged (the verdict is cmd_clean's)" "0" "$(rc_of_out "$OUT")"
has   "  deep_sweep: the port is named, with a reason"   ":6343 (udp) could not be probed (" "$OUT"
hasnt "  deep_sweep: and it does not say nothing is left" "nothing left holding the ports" "$OUT"

# ndt down's deferred-port re-read: :6343 was "still listening" at [1/3]; the re-read cannot tell.
# cmd_clean is stubbed green so that only the re-read decides (as in section 15).
# NOTE: every cmd_down drive in this suite also reads the REAL link-telemetry manifest
# (LINK_TELEMETRY_MANIFEST, /tmp/ndtwin_link_telemetry.json by default). Not destructive -- with
# REPO=$FIX the row reads "unreadable", never "dead" -- but while a P4 lab with link telemetry is up
# on this machine it sets down_rc=1, and the green control below would read red for that reason.
reset_fix; rm -f "$DM"; rc_for stack_down 1
out_for stack_down "  :6343 is still listening, held by a process this user cannot see (probably root-owned)
  find and stop it, or the next 'up' will report on it:"
OUT="$(drive 'FX_BLIND=6343
cmd_clean() { ok "ports closed: the fixture asserts nothing survived"; return 0; }
cmd_down')"
check "🔴 down: a deferred port the re-read cannot tell about keeps the teardown red" "1" "$(rc_of_out "$OUT")"
has   "  naming it, with a reason"                        "could not re-read :6343 after the sweep (" "$OUT"
hasnt "🔴 and it is never reported closed by [3/3]"       "were closed by the teardown" "$OUT"
# ...and the control: the same drive with the port readable and closed is green.
reset_fix; rm -f "$DM"; rc_for stack_down 1
out_for stack_down "  :6343 is still listening, held by a process this user cannot see (probably root-owned)
  find and stop it, or the next 'up' will report on it:"
OUT="$(drive 'cmd_clean() { ok "ports closed: the fixture asserts nothing survived"; return 0; }
cmd_down')"
check "  and green when the re-read says closed"          "0" "$(rc_of_out "$OUT")"
has   "  reporting it closed"                             "were closed by the teardown ([2/3]/[3/3]): 6343" "$OUT"

# ndt clean: unchanged, and pinned -- the residue names it, the rc is not clean, and the
# ours/stranger split does not invent a holder for a port nobody could see. The switch manifest
# reset_fix writes is removed, or "not clean" would pass on the manifest alone: this way it rests
# on the port, through either of its two rc sources (the residue text, and prc == 2).
reset_fix; rm -f "$DM" "$FIX/manifest.json"
OUT="$(drive 'FX_BLIND=6343; cmd_clean')"
check "  clean: a port that cannot be probed is not clean" "1" "$(rc_of_out "$OUT")"
has   "  clean: the residue names it as not probed"       ":6343 (udp) could NOT be probed" "$OUT"
hasnt "  clean: it does not say the ports are closed"     "ports closed" "$OUT"
hasnt "🔴 clean: and it does not call it a stranger's"    "held by nothing this stack registered" "$OUT"

# ...and a blind reading that printed NOTHING is still not clean. Only `(( prc == 2 )) && rc=1`
# says so: with no residue text, nothing else in cmd_clean sets rc -- once the switch manifest
# reset_fix writes is gone too (it alone would make this not clean, for its own reason).
reset_fix; rm -f "$DM"; rm -f "$FIX/manifest.json"
OUT="$(drive 'ndt_port_residue() { return 2; }; cmd_clean')"
check "  clean (silent): a 'cannot tell' from the residue with no text is still not clean" "1" "$(rc_of_out "$OUT")"
hasnt "  clean (silent): and it does not say the ports are closed" "ports closed" "$OUT"

# ==========================================================================================
section "26. a refused 'ndt up p4' leaves the files it could have written exactly as it found them"
# ==========================================================================================
# [Co-developed with claude code -- Adam]
# `ndt up p4` writes .test_run/up.target, the app package knob, the telemetry knob, the claim
# note and (given a count) the host-count knob. Its refusals used to print "refused before it
# changed anything" with those already rewritten; only the host-count knob was put back, so
# `ndt status --check` was red against a P4 target nobody built and a stale app knob pointed the
# next proxy at a package.
#
# Two of the three refusals at [1/3] only READ the machine (a stale pipeline, a live OVS
# fabric) and are decided above every write now: for those the cells say nothing was touched,
# and that no put-back line was needed. The third, an orphan sweep that did not finish, runs
# `cleanup` first, so it is decided after the writes and unwinds them; its cells are the ones
# that can see the host-count knob come back.
#
# 🔴 BYTES, and the state the operator really has: an OVS lab is up (so up.target exists and says
# ovs), a package knob and a `link` telemetry knob are in place, the host-count knob reads 8 under
# a comment, and the claim carries someone's sentence. "Absent" would be the wrong thing to
# restore, and so would "4". The run asks for 4, so the host-count knob really moves.
# 🔴 The control is a bring-up that is NOT refused: it must still write all of them, or the
# unwind is satisfied by an `ndt up p4` that never writes anything.
UPT="$FIX/.test_run/up.target"
APPK="$FIX/p4_proxy/mininet/app_package_override"
TELK="$FIX/p4_proxy/mininet/telemetry_override"
CLM="$FIX/.test_run/lab.claim"
fhash() { if [[ -e "$1" ]]; then sha256sum < "$1" | cut -c1-16; else echo absent; fi; }
five_hash() { printf '%s|%s|%s|%s|%s\n' "$(fhash "$UPT")" "$(fhash "$APPK")" "$(fhash "$TELK")" "$(fhash "$CLM")" "$(fhash "$KNOBF")"; }
seed_found() {   # the machine as a live OVS lab left it
    reset_fix; rm -f "$DM"
    printf 'plane=ovs\nhosts=4\ntopology=setting/x.json\nat=1\nby=somebody\nbuilder=up_ovs\n' > "$UPT"
    printf '# written by ndt up p4 --app at 2026-10-30T00:00:00Z\n/srv/some/package\n' > "$APPK"
    printf '# written by ndt up p4 at 2026-10-30T00:00:00Z\nlink\n' > "$TELK"
    printf 'owner=%s\nexpires=%s\nnote=%s\nexclusive_cpu=\nmeasuring=\n' \
        "$NOTE_OWNER" "$(( $(date +%s) + 3600 ))" "run finished; lab free, night claim kept" > "$CLM"
    printf '# 8 for tonight\n8\n' > "$KNOBF"
}
seed_empty() {   # a machine that had none of the four files
    reset_fix; rm -f "$DM" "$UPT" "$APPK" "$TELK" "$CLM"
    printf '# 8 for tonight\n8\n' > "$KNOBF"
}
NOT_TOUCHED="up.target, the knobs and the claim note were not touched"
# [Co-developed with claude code -- Adam] The NTG refusal says "no fabric" (not "nothing"): an external package on
# its own pipeline has run its drop check, which starts and stops a throwaway switch, by then.
NTG_NOT_TOUCHED="no fabric was started; $NOT_TOUCHED"

# -- the live-OVS refusal (guard_no_live_ovs): decided above every write
seed_found; BEFORE="$(five_hash)"
OUT="$(NDT_OWNER="$NOTE_OWNER" FX_GUARD_RC=1 drive 'up_p4 4')"
check "  a live OVS fabric refuses 'ndt up p4'"             "1" "$(rc_of_out "$OUT")"
has   "  and says the files it concerns were not touched"  "$NOT_TOUCHED" "$OUT"
hasnt "  and has nothing to put back"                       "put back" "$OUT"
hasnt "  or to remove"                                      "removed " "$OUT"
hasnt "  the host-count knob was never written"            "host_count_override: 8 -> 4" "$OUT"
check "🔴 a live OVS refusal leaves up.target, both knobs, the claim and the host-count knob byte-identical" "$BEFORE" "$(five_hash)"

seed_empty; BEFORE="$(five_hash)"
OUT="$(NDT_OWNER="$NOTE_OWNER" FX_GUARD_RC=1 drive 'up_p4 4')"
check "  refused again with nothing in place"              "1" "$(rc_of_out "$OUT")"
check "🔴 no up.target, no knob, no claim was created, and the host-count knob is as found" "$BEFORE" "$(five_hash)"

# -- the stale-pipeline refusal: also decided above every write
seed_found; BEFORE="$(five_hash)"
OUT="$(NDT_OWNER="$NOTE_OWNER" FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 drive 'stale_pipeline() { return 0; }
up_p4 4')"
check "  a stale pipeline refuses"                         "1" "$(rc_of_out "$OUT")"
has   "  by the stale-pipeline message"                    "predates the current build" "$OUT"
has   "  and says the files it concerns were not touched"  "$NOT_TOUCHED" "$OUT"
hasnt "  and has nothing to put back"                       "put back" "$OUT"
check "🔴 all five files are byte-identical"               "$BEFORE" "$(five_hash)"

# -- the orphan-sweep refusal: `cleanup` ran, so the writes came first and are unwound
seed_found; BEFORE="$(five_hash)"; rc_for cleanup 1
OUT="$(NDT_OWNER="$NOTE_OWNER" FX_BMV2=10 drive 'up_p4 4')"
check "  an orphan sweep that fails refuses"               "1" "$(rc_of_out "$OUT")"
has   "  by the sweep message"                             "the orphan sweep exited" "$OUT"
has   "🔴 and says what is true: it ran but did not finish" "the orphan sweep ran but did not finish; nothing was built" "$OUT"
hasnt "  and does not claim nothing changed"               "refused before it changed anything" "$OUT"
has   "🔴 the host-count knob is put back, and announced"  "host_count_override put back to 8" "$OUT"
has   "  up.target is put back"                            ".test_run/up.target put back to what it was" "$OUT"
check "🔴 up.target, both knobs, the claim and the host-count knob are byte-identical" "$BEFORE" "$(five_hash)"
check "  the cleanup really was asked for"                 "1" "$(grep -c '^ndtwin-lab cleanup\|^installed-ndtwin-lab cleanup' "$FIX/sudo.log")"

seed_empty; BEFORE="$(five_hash)"; rc_for cleanup 1
OUT="$(NDT_OWNER="$NOTE_OWNER" FX_BMV2=10 drive 'up_p4 4')"
check "  the sweep refusal again with nothing in place"    "1" "$(rc_of_out "$OUT")"
has   "  the host-count knob is still put back"            "host_count_override put back to 8" "$OUT"
check "🔴 nothing this run created is left behind"         "$BEFORE" "$(five_hash)"
check "  in particular no up.target"                       "absent" "$(fhash "$UPT")"

# -- 🔴 THE CLAIM IS PUT BACK ONLY WHILE IT IS STILL THE NOTE THIS RUN WROTE. The cleanup stub
# plays somebody else changing the claim during the sweep.
# (a) another owner took the lab: owner, expiry and note are theirs, and survive.
seed_found; rc_for cleanup 1
THEIRS="$(printf 'owner=%s\nexpires=%s\nnote=%s\nexclusive_cpu=\nmeasuring=\n' \
          other-session "$(( $(date +%s) + 7200 ))" "other session measuring")"
OUT="$(NDT_OWNER="$NOTE_OWNER" FX_BMV2=10 THEIRS="$THEIRS" drive 'sudo() { printf "%s\n" "$THEIRS" > "$CLAIM"; return 1; }
up_p4 4')"
check "  the sweep refuses with the claim changed under it" "1" "$(rc_of_out "$OUT")"
check "🔴 the other session's claim survives byte for byte" "$(printf '%s\n' "$THEIRS" | sha256sum | cut -c1-16)" "$(fhash "$CLM")"
check "  while the files this run wrote are still put back" "$(printf 'plane=ovs\nhosts=4\ntopology=setting/x.json\nat=1\nby=somebody\nbuilder=up_ovs\n' | sha256sum | cut -c1-16)" "$(fhash "$UPT")"
# (b) the SAME owner's lease was extended during the sweep: the note goes back, the lease stays.
seed_found; rc_for cleanup 1
NEWEXP="$(( $(date +%s) + 9000 ))"
OUT="$(NDT_OWNER="$NOTE_OWNER" FX_BMV2=10 NEWEXP="$NEWEXP" drive 'sudo() { sed -i "s/^expires=.*/expires=$NEWEXP/" "$CLAIM"; return 1; }
up_p4 4')"
check "  the sweep refuses with the lease extended under it" "1" "$(rc_of_out "$OUT")"
check "🔴 the note is back to what it was"                 "run finished; lab free, night claim kept" "$(cnote)"
check "🔴 and the lease the other writer set is kept"      "$NEWEXP" "$(sed -n 's/^expires=//p' "$CLM")"

# -- 🔴 THE HOIST HAS TO KEEP ITS CONDITIONS. The two read-only refusals are only asked when they
# were before: the stale pipeline of a fabric this run would REUSE, and the OVS guard of a
# fabric this run would REPLACE. A hoist that asked both of every run passes every cell above.
# (a) a fabric that would be reused is not asked the OVS guard, whatever the guard would say
seed_found; BEFORE="$(five_hash)"
OUT="$(NDT_OWNER="$NOTE_OWNER" FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 FX_GUARD_RC=1 drive 'up_p4 4')"
check "🔴 reusing a live fabric is not refused by the OVS guard" "0" "$(rc_of_out "$OUT")"
has   "  it says the fabric is already up"                 "already up: 10 switches, 4 hosts, reusing" "$OUT"
# (b) with no fabric to reuse, a stale build file says nothing about a fabric that is not there
seed_found; echo "0 10" > "$FIX/bmv2.seq"
OUT="$(NDT_OWNER="$NOTE_OWNER" drive 'stale_pipeline() { return 0; }
up_p4 4')"
check "🔴 a stale build file does not refuse a fabric that is not up" "0" "$(rc_of_out "$OUT")"
hasnt "  and is not reported as a stale fabric"            "predates the current build" "$OUT"
has   "  the fabric was built"                             "topo-start" "$(cat "$FIX/sudo.log")"

# -- 🔴 rc 5 KEEPS ITS PRECEDENCE. The model-vs-fabric refusal used to be the first thing after
# the knob writes, so a model that is another network answered 5 whatever else was wrong. The
# hoisted refusals answer 1, and must not get in front of it. topo_for_hosts is stubbed to hand
# up_p4 the 128-host model for a 4-host request: the shape any later escape hatch would have.
seed_found; BEFORE="$(five_hash)"
OUT="$(NDT_OWNER="$NOTE_OWNER" FX_GUARD_RC=1 T128="$T128" drive 'topo_for_hosts() { echo "$T128"; return 0; }
up_p4 4')"
check "🔴 a mismatched model beats a live OVS fabric: rc 5" "5" "$(rc_of_out "$OUT")"
has   "  and says they are different networks"             "different networks" "$OUT"
check "  and nothing was touched"                          "$BEFORE" "$(five_hash)"
seed_found; BEFORE="$(five_hash)"
OUT="$(NDT_OWNER="$NOTE_OWNER" FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 T128="$T128" drive 'stale_pipeline() { return 0; }
topo_for_hosts() { echo "$T128"; return 0; }
up_p4 4')"
check "🔴 a mismatched model beats a stale pipeline: rc 5"  "5" "$(rc_of_out "$OUT")"
check "  and nothing was touched"                          "$BEFORE" "$(five_hash)"

# -- 🔴 EVERY EXIT AFTER THE WRITES UNWINDS, not only the sweep. Each stub fails one write; the
# files written before it, and the host-count knob, must come back.
seed_found; BEFORE="$(five_hash)"
OUT="$(NDT_OWNER="$NOTE_OWNER" drive 'set_host_count() { return 1; }
up_p4 4')"
check "  a refused host-count write refuses the bring-up"  "1" "$(rc_of_out "$OUT")"
check "🔴 and up.target is back (the knob was never moved)" "$BEFORE" "$(five_hash)"
seed_found; BEFORE="$(five_hash)"
OUT="$(NDT_OWNER="$NOTE_OWNER" drive 'app_knob_clear() { return 1; }
up_p4 4')"
check "  an app knob that cannot be cleared refuses"       "1" "$(rc_of_out "$OUT")"
check "🔴 and up.target and the host-count knob are back"  "$BEFORE" "$(five_hash)"
seed_found; BEFORE="$(five_hash)"
OUT="$(NDT_OWNER="$NOTE_OWNER" drive 'telemetry_knob_apply() { return 1; }
up_p4 4')"
check "  a telemetry knob that cannot be written refuses"  "1" "$(rc_of_out "$OUT")"
check "🔴 and up.target, the cleared app knob and the host-count knob are back" "$BEFORE" "$(five_hash)"
seed_found; BEFORE="$(five_hash)"
OUT="$(NDT_OWNER="$NOTE_OWNER" drive 'telemetry_word_for_bring_up() { return 1; }
up_p4 4')"
check "  a telemetry word nobody knows refuses"            "1" "$(rc_of_out "$OUT")"
check "🔴 an unknown telemetry word puts back up.target, the cleared app knob and the host-count knob" "$BEFORE" "$(five_hash)"

# -- 🔴 A KNOB WRITE THAT FAILS ITS READ-BACK HAS ALREADY REPLACED THE EARLIER KNOB. The real writer
# moves the new file into place and then reads it back; the stub makes the read-back disagree. The
# earlier telemetry knob must come back byte for byte (the app knob's twin of this cell is in
# test_ndt_app_package.sh, which has packages to point --app at).
# [Co-developed with claude code -- Adam]
seed_found; BEFORE="$(five_hash)"
OUT="$(NDT_OWNER="$NOTE_OWNER" drive 'NDT_TELEMETRY=cooperative
telemetry_knob_word() { echo not-the-word; }
up_p4 4')"
check "  a telemetry knob that fails its read-back refuses"  "1" "$(rc_of_out "$OUT")"
has   "  by the writer's own message"                       "did NOT take" "$OUT"
check "🔴 the earlier telemetry knob is back and so is everything else" "$BEFORE" "$(five_hash)"

# -- 🔴 A FILE THAT CANNOT BE READ IS NEVER SNAPSHOTTED AS AN EMPTY ONE. An empty app knob is the
# state the proxy refuses to start on, so a put-back that "restored" it would be worse than leaving
# the unreadable one's removal as it is. (Skipped when this user can read a mode-000 file, i.e. root.)
seed_found; rc_for cleanup 1; chmod 000 "$APPK"
if [[ ! -r "$APPK" ]]; then
    OUT="$(NDT_OWNER="$NOTE_OWNER" FX_BMV2=10 drive 'up_p4 4')"
    check "  the sweep refuses with an unreadable app knob in place" "1" "$(rc_of_out "$OUT")"
    check "🔴 no empty app knob is written back over it"        "no" "$([[ -e "$APPK" && ! -s "$APPK" ]] && echo yes || echo no)"
else
    printf '  skip     (this user reads a mode-000 file; not counted as passed)\n'; SKIP=$((SKIP+1))
fi
chmod 600 "$APPK" 2>/dev/null; rm -f "$APPK"

# -- 🔴 A FILE THIS RUN LEFT UNREADABLE IS NOT PUT BACK OVER EITHER. The telemetry writer is stubbed to
# do what a writer under an odd umask (or a chmod between the write and the mark) would: write the
# knob, take its read permission away and report failure. refusal_mark cannot read it, so it records
# no after-state and the put-back leaves the file alone; without that test the mark would read the
# unreadable file as empty, equal to a later empty reading, and the earlier bytes would be written
# back over the run's own. (Skipped when this user can read a mode-000 file.)
# [Co-developed with claude code -- Adam]
seed_found
: > "$FIX/.probe-unreadable"; chmod 000 "$FIX/.probe-unreadable"
if [[ ! -r "$FIX/.probe-unreadable" ]]; then
    OUT="$(NDT_OWNER="$NOTE_OWNER" drive 'telemetry_knob_apply() { printf "stub-wrote\n" > "$FIX/p4_proxy/mininet/telemetry_override"; chmod 000 "$FIX/p4_proxy/mininet/telemetry_override"; return 1; }
up_p4 4')"
    chmod 600 "$TELK" 2>/dev/null
    check "  a telemetry write that leaves its file unreadable refuses" "1" "$(rc_of_out "$OUT")"
    check "🔴 a knob this run left unreadable is not overwritten with the earlier bytes" "stub-wrote" "$(cat "$TELK" 2>/dev/null)"
else
    printf '  skip     (this user reads a mode-000 file; not counted as passed)\n'; SKIP=$((SKIP+1))
fi
chmod 600 "$FIX/.probe-unreadable" 2>/dev/null; rm -f "$FIX/.probe-unreadable"

# -- 🔴 A NOTE THIS RUN DID NOT WRITE IS NOT THIS RUN'S TO REVERT. `--force` builds over somebody
# else's live claim; claim_note_up cannot write their note (set_claim_note refuses a claim that is
# not yours), and a note that changes in the write window is theirs. The stub plays them.
seed_found; rc_for cleanup 1
printf 'owner=%s\nexpires=%s\nnote=%s\nexclusive_cpu=\nmeasuring=\n' \
    other-session "$(( $(date +%s) + 7200 ))" "their first sentence" > "$CLM"
OUT="$(NDT_OWNER="$NOTE_OWNER" FX_BMV2=10 drive 'NDT_UP_FORCE=1
foreign_claim() { echo "other-session -- 60m left"; }
app_knob_clear() { sed -i "s/^note=.*/note=their new sentence/" "$CLAIM"; return 0; }
up_p4 4')"
check "  the sweep refuses after a forced start"           "1" "$(rc_of_out "$OUT")"
check "🔴 the other session's new note survives"           "their new sentence" "$(cnote)"

# -- 🔴 THE NOTE IS REVERTED ONLY WHEN ALL OF THESE HOLD: claim_note_up recorded the sentence it
# wrote (refusal_claim_written), the claim is still this NDT_OWNER's, the note is still that
# sentence, and a sentence was recorded at all (refusal_unwind's -n test). Which cell pins which:
#   (owner)     the owner clause
#   (sentence)  the note-is-still-that-sentence clause
#   (recorded)  refusal_claim_written's rule (a sentence is recorded only when claim_note_up wrote
#               it); it also trips the clause below, so it is not what pins that one
#   (empty)     the -n test: an emptied note equals the empty "recorded" sentence, and only that
#               test stops it being reverted
# [Co-developed with claude code -- Adam]
# (owner) somebody takes the claim during the sweep and leaves our sentence on it: it is theirs now
seed_found; rc_for cleanup 1
OUT="$(NDT_OWNER="$NOTE_OWNER" FX_BMV2=10 drive 'sudo() { sed -i "s/^owner=.*/owner=other-session/" "$CLAIM"; return 1; }
up_p4 4')"
check "  the sweep refuses with the claim's owner changed"  "1" "$(rc_of_out "$OUT")"
check "🔴 a claim that is no longer ours keeps its note"    "other-session|in use: ndt up p4 4" \
      "$(sed -n 's/^owner=//p' "$CLM")|$(cnote | cut -c1-19)"
# (sentence) the same owner's note is rewritten during the sweep: the rewrite is not ours to undo
seed_found; rc_for cleanup 1
OUT="$(NDT_OWNER="$NOTE_OWNER" FX_BMV2=10 drive 'sudo() { sed -i "s/^note=.*/note=their own sentence/" "$CLAIM"; return 1; }
up_p4 4')"
check "  the sweep refuses with the note rewritten"         "1" "$(rc_of_out "$OUT")"
check "🔴 a note that is no longer our sentence is kept"    "their own sentence" "$(cnote)"
# (recorded) our own, EXPIRED claim: claim_note_up cannot write it, so no sentence is recorded, and
# a note that changes in the write window is not ours -- whatever the owner says
seed_found; rc_for cleanup 1
printf 'owner=%s\nexpires=%s\nnote=%s\nexclusive_cpu=\nmeasuring=\n' \
    "$NOTE_OWNER" "$(( $(date +%s) - 60 ))" "run finished; lab free, night claim kept" > "$CLM"
OUT="$(NDT_OWNER="$NOTE_OWNER" FX_BMV2=10 drive 'app_knob_clear() { sed -i "s/^note=.*/note=their note in the window/" "$CLAIM"; return 0; }
up_p4 4')"
check "  the sweep refuses over an expired claim of ours"   "1" "$(rc_of_out "$OUT")"
check "🔴 a note this run did not write is not reverted"    "their note in the window" "$(cnote)"
# (empty) the same expired claim, its note emptied in the window
seed_found; rc_for cleanup 1
printf 'owner=%s\nexpires=%s\nnote=%s\nexclusive_cpu=\nmeasuring=\n' \
    "$NOTE_OWNER" "$(( $(date +%s) - 60 ))" "run finished; lab free, night claim kept" > "$CLM"
OUT="$(NDT_OWNER="$NOTE_OWNER" FX_BMV2=10 drive 'app_knob_clear() { sed -i "s/^note=.*/note=/" "$CLAIM"; return 0; }
up_p4 4')"
check "  the sweep refuses over an expired claim whose note was emptied" "1" "$(rc_of_out "$OUT")"
check "🔴 an emptied note is not filled in again"           "1" "$(grep -cx 'note=' "$CLM")"

# -- 🔴 ONLY WHAT THIS RUN LEFT IS PUT BACK. A write that lands during the orphan sweep belongs to
# whoever made it: the file is left as it is, said so, and never reported as "this run created it".
# (a file the run had cleared, recreated by somebody else)
seed_found; rc_for cleanup 1
OUT="$(NDT_OWNER="$NOTE_OWNER" FX_BMV2=10 drive 'sudo() { printf "link\n" > "$FIX/p4_proxy/mininet/telemetry_override"; echo their-write >> "$FIX/p4_proxy/mininet/telemetry_override"; return 1; }
up_p4 4')"
check "  the sweep refuses with a knob written under it"    "1" "$(rc_of_out "$OUT")"
check "🔴 their telemetry knob is left as they wrote it"    "link|their-write" "$(paste -sd'|' "$TELK")"
has   "  and the refusal says it left it alone"            "left as it is" "$OUT"
# (a file the run had created, rewritten by somebody else)
seed_empty; rc_for cleanup 1
OUT="$(NDT_OWNER="$NOTE_OWNER" FX_BMV2=10 drive 'sudo() { printf "plane=ovs\nby=somebody-else\n" > "$FIX/.test_run/up.target"; return 1; }
up_p4 4')"
check "  the sweep refuses with up.target rewritten under it" "1" "$(rc_of_out "$OUT")"
check "🔴 their up.target is not deleted as one this run created" "somebody-else" "$(sed -n 's/^by=//p' "$UPT")"
# (the baseline's up_wrote lines, rewritten by another `ndt up p4 8` running during the sweep)
RB="$FIX/.test_run/round.baseline"
seed_found; rc_for cleanup 1
printf 'knob=6\nup_wrote=6\nup_wrote_at=111\n' > "$RB"
OUT="$(NDT_OWNER="$NOTE_OWNER" FX_BMV2=10 drive 'sudo() { sed -i "s/^up_wrote=.*/up_wrote=8/; s/^up_wrote_at=.*/up_wrote_at=222/" "$FIX/.test_run/round.baseline"; return 1; }
up_p4 4')"
check "  the sweep refuses with the baseline rewritten under it" "1" "$(rc_of_out "$OUT")"
check "🔴 the lines another bring-up wrote are kept"       "8|222" "$(sed -n 's/^up_wrote=//p' "$RB")|$(sed -n 's/^up_wrote_at=//p' "$RB")"
# (the baseline replaced by a new round's claim: a fresh file with no up_wrote lines at all)
seed_found; rc_for cleanup 1
printf 'knob=6\nup_wrote=6\nup_wrote_at=111\n' > "$RB"
OUT="$(NDT_OWNER="$NOTE_OWNER" FX_BMV2=10 drive 'sudo() { printf "knob=4\nclaimed=new\n" > "$FIX/.test_run/round.baseline"; return 1; }
up_p4 4')"
check "  the sweep refuses with the baseline replaced under it" "1" "$(rc_of_out "$OUT")"
check "🔴 the new round's baseline is left alone"          "knob=4|claimed=new" "$(paste -sd'|' "$RB")"
rm -f "$RB"

# -- 🔴 ONE OF THE THREE FILES (up.target, the app and telemetry knobs) THAT THIS RUN WROTE AND
# SOMEBODY DELETED DURING THE SWEEP STAYS DELETED, and the run says it left it. (The host-count knob
# and the --app record are the exception: knob_restore puts them back over a deletion.)
seed_found; rc_for cleanup 1
OUT="$(NDT_OWNER="$NOTE_OWNER" FX_BMV2=10 drive 'sudo() { rm -f "$FIX/.test_run/up.target"; return 1; }
up_p4 4')"
check "  the sweep refuses with up.target deleted under it" "1" "$(rc_of_out "$OUT")"
check "🔴 a deleted up.target is not written back"         "absent" "$(fhash "$UPT")"
has   "  and the refusal says it left it as it is"        "up.target left as it is" "$OUT"

# -- 🔴 knob_restore's ABSENT-SNAPSHOT BRANCH puts the baseline's up_wrote lines back too: the run
# is `ndt up p4 8` with no host-count knob at all, so the knob it wrote is removed again.
seed_found; rc_for cleanup 1; rm -f "$KNOBF"
printf 'knob=6\nup_wrote=6\nup_wrote_at=111\n' > "$RB"
OUT="$(NDT_OWNER="$NOTE_OWNER" FX_BMV2=10 drive 'up_p4 8')"
check "  the sweep refuses for a count with no knob to start from" "1" "$(rc_of_out "$OUT")"
check "  the knob this run created is gone again"          "absent" "$(fhash "$KNOBF")"
check "🔴 and the baseline's up_wrote lines are back"       "6|111" "$(sed -n 's/^up_wrote=//p' "$RB")|$(sed -n 's/^up_wrote_at=//p' "$RB")"
rm -f "$RB"

# -- 🔴 ROLLBACK PUTS THE UP_WROTE LINES BACK TOO: a bring-up that did change the machine and was
# taken back down calls knob_restore, which now also restores the baseline's lines.
seed_found; echo "0 10" > "$FIX/bmv2.seq"; rc_for topo-start 1
printf 'knob=6\nup_wrote=6\nup_wrote_at=111\n' > "$RB"
OUT="$(NDT_OWNER="$NOTE_OWNER" drive 'up_p4 4')"
check "  a bring-up whose fabric never started is red"      "1" "$(rc_of_out "$OUT")"
has   "  and it rolled back"                               "rollback" "$OUT"
check "🔴 the rollback put the baseline's up_wrote back"    "6|111" "$(sed -n 's/^up_wrote=//p' "$RB")|$(sed -n 's/^up_wrote_at=//p' "$RB")"
rm -f "$RB"

# -- 🔴 THE UP_WROTE LINES GO BACK WITH THE KNOB. set_host_count records what it wrote in the round
# baseline, and knob_row reads an earlier `ndt up p4` value as a hand edit once the knob is back.
RB="$FIX/.test_run/round.baseline"
seed_found; rc_for cleanup 1
printf 'knob=6\nup_wrote=6\nup_wrote_at=111\n' > "$RB"
OUT="$(NDT_OWNER="$NOTE_OWNER" FX_BMV2=10 drive 'up_p4 4')"
check "  the sweep refuses with a round baseline in place"  "1" "$(rc_of_out "$OUT")"
check "🔴 up_wrote is what it was before this run"         "6|111" "$(sed -n 's/^up_wrote=//p' "$RB")|$(sed -n 's/^up_wrote_at=//p' "$RB")"
check "  and the baseline's other lines are kept"          "knob=6" "$(sed -n 's/^knob=//p' "$RB" | sed 's/^/knob=/')"
seed_found; rc_for cleanup 1
printf 'knob=8\n' > "$RB"
OUT="$(NDT_OWNER="$NOTE_OWNER" FX_BMV2=10 drive 'up_p4 4')"
check "🔴 with none before, none is left"                  "0" "$(grep -c '^up_wrote' "$RB")"
rm -f "$RB"

# -- the control: not refused, all of them are written
seed_found; echo "0 10" > "$FIX/bmv2.seq"
OUT="$(NDT_OWNER="$NOTE_OWNER" drive 'up_p4 4')"
check "🔴 a bring-up that is not refused is green"          "0" "$(rc_of_out "$OUT")"
check "🔴 and up.target now records the P4 target"          "p4" "$(sed -n 's/^plane=//p' "$UPT")"
check "🔴 and the app knob was cleared for the baseline"    "absent" "$(fhash "$APPK")"
check "🔴 and the telemetry knob was cleared (auto)"        "absent" "$(fhash "$TELK")"
check "🔴 and the host-count knob carries the count asked for" "4" "$(tail -1 "$KNOBF")"
has   "🔴 and the claim note says the lab is in use"        "in use: ndt up p4 4" "$(cat "$CLM")"

# ==========================================================================================
section "27. a failed 'ndtwin-lab status' call is 'cannot tell' -- never 'no topo session'"
# ==========================================================================================
# [Co-developed with claude code -- Adam]
# lab_session answers 0 (session listed), 1 (not listed) or 2 (the status call itself failed: a refused
# grant, a missing helper). These callers tested true/false, so a 2 read as "no session":
#   * the orphan sweep called a running fabric's bmv2 processes orphans and ran `cleanup` on them;
#   * the fabric start went on over a session it could not look at;
#   * the rollback and `ndt clean` said "no session" and read clean;
#   * lab_subject counted an unknown lab as an empty one.
# FX_TOPO_SESSION=refused is that 2. Every cell with the refusal has a control with the answer it used to
# be confused with.

# -- the orphan sweep (3 bmv2 processes, no way to tell whether a session owns them)
reset_fix; echo "3 10" > "$FIX/bmv2.seq"
OUT="$(FX_TOPO_SESSION=refused drive 'up_p4')"
check "🔴 bmv2 processes with an unreadable session are not swept: the bring-up is refused, rc 5" "5" "$(rc_of_out "$OUT")"
has   "  saying it cannot tell whether a topo session owns them" "cannot tell whether a topo session owns them" "$OUT"
has   "  and that the status call failed"                   "the 'ndtwin-lab status' call failed" "$OUT"
hasnt "  and not calling them orphans"                       "orphan bmv2" "$OUT"
SUDO="$(cat "$FIX/sudo.log")"
hasnt "🔴 and cleanup was never run"                          "cleanup" "$SUDO"
hasnt "  and no fabric was started"                          "topo-start" "$SUDO"
reset_fix; echo "3 10" > "$FIX/bmv2.seq"
OUT="$(drive 'up_p4')"
check "control: the same processes with no session ARE swept, and the bring-up goes on" "0" "$(rc_of_out "$OUT")"
has   "  as orphans"                                         "orphan bmv2" "$OUT"
has   "  by cleanup"                                         "cleanup" "$(cat "$FIX/sudo.log")"

# -- the stop before the new fabric starts (nothing to sweep, so the sweep never asks)
reset_fix
OUT="$(FX_TOPO_SESSION=refused drive 'up_p4')"
check "🔴 a fabric is not started over a session that could not be looked at: rc 5" "5" "$(rc_of_out "$OUT")"
has   "  saying it cannot tell whether a topo session is running" "cannot tell whether a topo session is running" "$OUT"
has   "  and that the status call failed"                   "the 'ndtwin-lab status' call failed" "$OUT"
SUDO="$(cat "$FIX/sudo.log")"
hasnt "🔴 and topo-start was never run"                      "topo-start" "$SUDO"
hasnt "  nor topo-stop"                                      "topo-stop" "$SUDO"
reset_fix; echo "0 10" > "$FIX/bmv2.seq"
OUT="$(drive 'up_p4')"
check "control: no session and nothing to stop, the fabric starts" "0" "$(rc_of_out "$OUT")"
has   "  by topo-start"                                      "topo-start" "$(cat "$FIX/sudo.log")"
reset_fix; echo "0 10" > "$FIX/bmv2.seq"
OUT="$(FX_TOPO_SESSION=1 FX_BMV2=0 FX_FABRIC_HOSTS=8 drive 'up_p4')"
has   "control: a listed session is still stopped before the new fabric starts" "topo-stop" "$(cat "$FIX/sudo.log")"

# -- the rollback's last look
reset_fix; rc_for stack_up 1; echo "0 14 0" > "$FIX/mn.seq"
OUT="$(FX_TOPO_SESSION=refused drive 'up_ovs 4')"
check "a rollback that cannot see the session is red"        "1" "$(rc_of_out "$OUT")"
has   "🔴 it says it cannot tell whether the topo session is still present" "rollback: cannot tell whether the topo session is still present" "$OUT"
has   "  naming the cause"                                   "the 'ndtwin-lab status' call failed" "$OUT"
has   "  and reports the rollback as INCOMPLETE"             "rollback INCOMPLETE" "$OUT"
hasnt "  and never claims the machine is back as it was"     "the machine is back to what it was" "$OUT"
reset_fix; rc_for stack_up 1; echo "0 14 0" > "$FIX/mn.seq"
OUT="$(drive 'up_ovs 4')"
has   "control: the same rollback with a readable, absent session is clean" "rolled back: the machine is back to what it was" "$OUT"
hasnt "  with no complaint about the session"                "cannot tell" "$OUT"

# -- ndt clean
reset_fix; rm -f "$FIX/manifest.json"
OUT="$(FX_TOPO_SESSION=refused drive 'cmd_clean')"
check "🔴 'ndt clean' that cannot see the session is rc 1, not clean" "1" "$(rc_of_out "$OUT")"
has   "  saying it cannot tell whether a topo session is present" "cannot tell whether a topo session is present" "$OUT"
hasnt "  and not saying there is no topo session"            "no topo session" "$OUT"
reset_fix; rm -f "$FIX/manifest.json"
OUT="$(drive 'cmd_clean')"
has   "control: with a readable, absent session it says so"   "no topo session" "$OUT"
hasnt "  and does not say it cannot tell"                    "cannot tell whether a topo session" "$OUT"

# -- lab_subject, and the teardown that is about it
reset_fix; rm -f "$FIX/manifest.json"
OUT="$(FX_TOPO_SESSION=refused drive 'lab_subject')"
check "🔴 a lab whose session cannot be read is a subject (rc 0)" "0" "$(rc_of_out "$OUT")"
has   "  said as a session whose existence could not be checked" "whether a topo tmux session exists could not be checked" "$OUT"
reset_fix; rm -f "$FIX/manifest.json"
OUT="$(drive 'lab_subject')"
check "control: a lab with no session and nothing else is no subject (rc 1)" "1" "$(rc_of_out "$OUT")"
reset_fix; rm -f "$DM" "$FIX/manifest.json"
OUT="$(FX_TOPO_SESSION=refused drive 'cmd_down')"
check "🔴 'ndt down' over an unreadable session is not 'nothing to tear down' (not rc 3)" "1" "$(rc_of_out "$OUT")"
hasnt "  and does not say nothing was up"                    "nothing was up to tear down" "$OUT"
has   "  and its verify step says it cannot tell"            "cannot tell whether a topo session is present" "$OUT"
has   "  while the orderly stop still ran"                   "topo-stop" "$(cat "$FIX/sudo.log")"

# -- the whole helper refused, not only `status`: the real lab_session, and topo-stop and cleanup refused too.
# This is the machine the lab row of sudo_surface.sh describes (the grant covers the helper, so a missing grant
# refuses every verb). `ndt down` still CALLS its stop and its sweep; each says it did not run (section 29 has
# the rest), and the unreadable session is a subject whose verify cannot pass.
# [Co-developed with claude code -- Adam] The refused calls print sudo's own line, as sudo does.
reset_fix; rm -f "$DM" "$FIX/manifest.json"
rc_for status 1; rc_for topo-stop 1; rc_for cleanup 1
out_for topo-stop "sudo: a password is required"; out_for cleanup "sudo: a password is required"
OUT="$(drive 'topo_session() { lab_session topo; }; cmd_down')"
check "🔴 'ndt down' with the whole helper refused ends non-zero"     "1" "$(rc_of_out "$OUT")"
has   "  its verify step says it cannot tell whether a topo session is present" "cannot tell whether a topo session is present" "$OUT"
has   "  the sweep's own refusal fails step [3/3]"                     "[3/3] did not run" "$OUT"
hasnt "  and it does not say nothing was up to tear down"              "nothing was up to tear down" "$OUT"
SUDO="$(cat "$FIX/sudo.log")"
has   "  topo-stop was still called"                                   "topo-stop" "$SUDO"
has   "  and cleanup was still called"                                 "cleanup" "$SUDO"

# ==========================================================================================
section "28. an NTG mode NTG does not know, or a hosts file that does not exist, is refused before the P4 fabric is built"
# ==========================================================================================
# [Co-developed with claude code -- Adam]
# Measured live on 2026-11-05 with `mode: "prompt"` in the hosts file the bridge hands NTG:
# `ndt up p4 --app` passed [3/3] and exited 0 with a hint under the ready line; the topology's
# tmux session and every bmv2 were gone two seconds later, the proxy and kernel kept running,
# and the heartbeat reported a cut link. The bridge hands its net to NTG, NTG raises on a mode
# it does not know, and after five tries the bridge tears its fabric down. ndt read that mode
# from the same module the bridge uses -- only after it had built the fabric.
#
# The fixture's NTG checkout ($FIX/ntg) is the one the bring-up reads (LAB_DEFAULT_NTG_DIR in
# the STUBS); the cells rewrite its mode line and put `cli` back at the end.
NTGM="$FIX/ntg/setting/Mininet.yaml"
ntg_mode_put() { printf -- '---\nMininet_Testbed:\n  data:\n    mode: "%s" \n' "$1" > "$NTGM"; }

seed_found; BEFORE="$(five_hash)"; echo "0 10" > "$FIX/bmv2.seq"; ntg_mode_put prompt
OUT="$(NDT_OWNER="$NOTE_OWNER" drive 'up_p4 4')"
check "🔴 an NTG mode NTG does not know refuses 'ndt up p4' with rc 5" "5" "$(rc_of_out "$OUT")"
has   "  naming the mode"                                  'NTG does not know mode "prompt"' "$OUT"
has   "  and the file it was read from"                    "$NTGM" "$OUT"
has   "  and the command that sets a mode NTG knows"       "ndt ntg custom_command" "$OUT"
has   "  and says the files it concerns were not touched"  "$NTG_NOT_TOUCHED" "$OUT"
check "🔴 and no fabric was started: nothing went through the helper" "" "$(cat "$FIX/sudo.log")"
check "  nor through stack.sh"                             "" "$(cat "$FIX/stack.log")"
check "🔴 up.target, both knobs, the claim and the host-count knob are byte-identical" "$BEFORE" "$(five_hash)"
hasnt "  it is a refusal, not a rollback"                  "rollback" "$OUT"

# 🔴 THE CONTROLS. "Refuse whenever the mode is not cli", "refuse whenever the config cannot be
# read" and "refuse a fabric this run reuses" all pass the cells above.
# (a) a fabric this run REUSES keeps the mode it started with; the config is the next bring-up's.
seed_found; ntg_mode_put prompt
OUT="$(NDT_OWNER="$NOTE_OWNER" FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 drive 'up_p4 4')"
check "🔴 a reused fabric is not refused over the mode the next bring-up would read" "0" "$(rc_of_out "$OUT")"
has   "  (the reuse path was taken)"                       "already up: 10 switches, 4 hosts, reusing" "$OUT"
# (b) the other mode NTG knows is built as before.
seed_found; echo "0 10" > "$FIX/bmv2.seq"; ntg_mode_put custom_command
OUT="$(NDT_OWNER="$NOTE_OWNER" drive 'up_p4 4')"
check "🔴 a mode NTG knows is still built"                 "0" "$(rc_of_out "$OUT")"
has   "  the fabric really was started"                    "topo-start" "$(cat "$FIX/sudo.log")"
# (c) no NTG.yaml at all is not one of the two states that are refused (a decision, 2026-11-05): it is labelled.
seed_found; echo "0 10" > "$FIX/bmv2.seq"; mkdir -p "$FIX/ntg-empty"
OUT="$(NDT_OWNER="$NOTE_OWNER" drive 'LAB_DEFAULT_NTG_DIR="$FIX/ntg-empty"
up_p4 4')"
check "🔴 a checkout without NTG's config is not a refusal" "0" "$(rc_of_out "$OUT")"
hasnt "  and says nothing about NTG's mode"                "NTG does not know mode" "$OUT"
# [Co-developed with claude code -- Adam] Three more states that are labelled and not refused, by
# decision (2026-11-05: only a mode NTG does not know and a hosts file that does not exist are
# refused). A hosts file this user cannot read may be readable by root; ndt cannot say which file
# NTG opens when NTG.yaml names none; and when ndt cannot tell which checkout the lab uses it does
# not read the built-in default (the bridge may use another). Each
# fixture carries a mode line NTG does not know, so a refusal could only come from treating the
# state as that mode; each cell first reads the state back, so it cannot pass over a fixture that
# is in another one.
# (d) the hosts file is there and this user cannot read it
mkdir -p "$FIX/ntg-unreadable/setting"
printf -- '---\ninventory:\n  plugin: SimpleInventory\n  options:\n    host_file: "./setting/Mininet.yaml"\n' > "$FIX/ntg-unreadable/NTG.yaml"
printf -- '---\nMininet_Testbed:\n  data:\n    mode: "prompt" \n' > "$FIX/ntg-unreadable/setting/Mininet.yaml"
chmod 000 "$FIX/ntg-unreadable/setting/Mininet.yaml"
if [[ ! -r "$FIX/ntg-unreadable/setting/Mininet.yaml" ]]; then
    seed_found; echo "0 10" > "$FIX/bmv2.seq"
    OUT="$(NDT_OWNER="$NOTE_OWNER" drive 'LAB_DEFAULT_NTG_DIR="$FIX/ntg-unreadable"
ntg_config probe "$LAB_DEFAULT_NTG_DIR"; echo "STATE=$NTG_ST"
up_p4 4')"
    has   "  (the fixture reads as unreadable)"                "STATE=unreadable" "$OUT"
    check "🔴 a hosts file this user cannot read is not a refusal" "0" "$(rc_of_out "$OUT")"
    hasnt "  and says nothing about NTG's mode"                "NTG does not know mode" "$OUT"
else
    printf '  skip     (this user reads a mode-000 file; not counted as passed)\n'; SKIP=$((SKIP+1))
fi
chmod 600 "$FIX/ntg-unreadable/setting/Mininet.yaml" 2>/dev/null
# (e) NTG.yaml does not name one hosts file, so there is no mode line to read
mkdir -p "$FIX/ntg-unresolved/setting"
printf -- '---\ninventory:\n  plugin: SimpleInventory\n' > "$FIX/ntg-unresolved/NTG.yaml"
printf -- '---\nMininet_Testbed:\n  data:\n    mode: "prompt" \n' > "$FIX/ntg-unresolved/setting/Mininet.yaml"
seed_found; echo "0 10" > "$FIX/bmv2.seq"
OUT="$(NDT_OWNER="$NOTE_OWNER" drive 'LAB_DEFAULT_NTG_DIR="$FIX/ntg-unresolved"
ntg_config probe "$LAB_DEFAULT_NTG_DIR"; echo "STATE=$NTG_ST"
up_p4 4')"
has   "  (the fixture reads as unresolved)"                "STATE=unresolved" "$OUT"
check "🔴 a checkout whose hosts file cannot be resolved is not a refusal" "0" "$(rc_of_out "$OUT")"
hasnt "  and says nothing about NTG's mode"                "NTG does not know mode" "$OUT"
# (f) ndt cannot tell which checkout the lab uses (lab_ntg_dir answers no path, rc 4): the default
# checkout -- here in a mode NTG does not know -- is not the one the bridge uses, so it is not read
seed_found; echo "0 10" > "$FIX/bmv2.seq"; ntg_mode_put prompt
OUT="$(NDT_OWNER="$NOTE_OWNER" drive 'lab_ntg_dir() { LAB_NTG_DIR_SOURCE="UNKNOWN: fixture"; return 4; }
echo "NAMED=[$(lab_ntg_dir 2>/dev/null)]"
ntg_config probe "$LAB_DEFAULT_NTG_DIR"; echo "DEFAULT_STATE=$NTG_ST"
up_p4 4')"
has   "  (ndt names no checkout)"                          "NAMED=[]" "$OUT"
has   "  (and the default checkout would be refused if it were read)" "DEFAULT_STATE=unknown-mode" "$OUT"
check "🔴 a checkout ndt cannot name is not a refusal"      "0" "$(rc_of_out "$OUT")"
hasnt "  and the default checkout's mode is not read instead" "NTG does not know mode" "$OUT"
has   "  (the fabric really was started)"                   "topo-start" "$(cat "$FIX/sudo.log")"
# [Co-developed with claude code -- Adam] (g) NTG.yaml names a hosts file that is not there: NTG opens
# it without checking and raises, so the bridge's five tries end in the same teardown. Refused, like
# a mode NTG does not know. (c) above is the control for the neighbouring state, no NTG.yaml at all.
mkdir -p "$FIX/ntg-nohost"
printf -- '---\ninventory:\n  plugin: SimpleInventory\n  options:\n    host_file: "./setting/Mininet.yaml"\n' > "$FIX/ntg-nohost/NTG.yaml"
seed_found; BEFORE="$(five_hash)"; echo "0 10" > "$FIX/bmv2.seq"
OUT="$(NDT_OWNER="$NOTE_OWNER" drive 'LAB_DEFAULT_NTG_DIR="$FIX/ntg-nohost"
ntg_config probe "$LAB_DEFAULT_NTG_DIR"; echo "STATE=$NTG_ST"
up_p4 4')"
has   "  (the fixture reads as no-host-file)"              "STATE=no-host-file" "$OUT"
check "🔴 a hosts file NTG.yaml names that is not there refuses 'ndt up p4' with rc 5" "5" "$(rc_of_out "$OUT")"
has   "  naming the file that is not there"                "not found: $FIX/ntg-nohost/setting/Mininet.yaml" "$OUT"
has   "  and what to do about it"                          "point inventory.options.host_file" "$OUT"
has   "  and says the files it concerns were not touched"  "$NTG_NOT_TOUCHED" "$OUT"
check "🔴 and no fabric was started: nothing went through the helper" "" "$(cat "$FIX/sudo.log")"
check "  nor through stack.sh"                             "" "$(cat "$FIX/stack.log")"
check "🔴 up.target, both knobs, the claim and the host-count knob are byte-identical" "$BEFORE" "$(five_hash)"
hasnt "  it is a refusal, not a rollback"                  "rollback" "$OUT"
hasnt "  and it is not the mode refusal"                   "NTG does not know mode" "$OUT"
# [Co-developed with claude code -- Adam] (h) the hosts file is there, in a directory this user cannot
# search: stat fails with EACCES, which is not "not there" -- the bridge runs as root and may well open
# it. Labelled `unreadable`, not refused. (Skipped as root, which searches a mode-000 directory.)
mkdir -p "$FIX/ntg-nosearch/setting"
printf -- '---\ninventory:\n  plugin: SimpleInventory\n  options:\n    host_file: "./setting/Mininet.yaml"\n' > "$FIX/ntg-nosearch/NTG.yaml"
printf -- '---\nMininet_Testbed:\n  data:\n    mode: "prompt" \n' > "$FIX/ntg-nosearch/setting/Mininet.yaml"
chmod 000 "$FIX/ntg-nosearch/setting"
if [[ ! -x "$FIX/ntg-nosearch/setting" ]]; then
    seed_found; echo "0 10" > "$FIX/bmv2.seq"
    OUT="$(NDT_OWNER="$NOTE_OWNER" drive 'LAB_DEFAULT_NTG_DIR="$FIX/ntg-nosearch"
ntg_config probe "$LAB_DEFAULT_NTG_DIR"; echo "STATE=$NTG_ST"
up_p4 4')"
    has   "  (the fixture reads as unreadable)"                "STATE=unreadable" "$OUT"
    check "🔴 a hosts file in a directory this user cannot search is not a refusal" "0" "$(rc_of_out "$OUT")"
    hasnt "  and is not called missing"                        "not found:" "$OUT"
    hasnt "  nor refused over a mode"                          "NTG does not know mode" "$OUT"
else
    printf '  SKIP     (running as root: a mode-000 directory is still searchable -- checked with [[ -x ]] on it; not counted as passed)\n'; SKIP=$((SKIP+1))
fi
chmod 755 "$FIX/ntg-nosearch/setting" 2>/dev/null
# (i) the four other states ntg_config can answer, each labelled and not refused: hardware-mode (the
# hosts file also lists a Hardware_Testbed: real hardware may be behind it), no-mininet (no
# Mininet_Testbed anywhere), bad-mode (a mode line this cannot read as one plain line) and no-mode
# (NTG then uses cli). Each fixture is read back first.
nr_state() {   # nr_state <name> <state> <hosts-file content> [<host_file value> [<hosts-file name>]]
    local d="$FIX/ntg-$1"
    mkdir -p "$d/setting"
    printf -- '---\ninventory:\n  plugin: SimpleInventory\n  options:\n    host_file: "%s"\n' "${4:-./setting/Mininet.yaml}" > "$d/NTG.yaml"
    printf -- "$3" > "$d/setting/${5:-Mininet.yaml}"
    seed_found; echo "0 10" > "$FIX/bmv2.seq"
    OUT="$(NDT_OWNER="$NOTE_OWNER" drive 'LAB_DEFAULT_NTG_DIR="'"$d"'"
ntg_config probe "$LAB_DEFAULT_NTG_DIR"; echo "STATE=$NTG_ST"
up_p4 4')"
    has   "  ($1: the fixture reads as $2)"                    "STATE=$2" "$OUT"
    check "🔴 a $1 config is not a refusal"                    "0" "$(rc_of_out "$OUT")"
    hasnt "  ($1) and says nothing about NTG's mode or a missing file" "refusing to build" "$OUT"
}
nr_state hardware-mode hardware-mode '---\nMininet_Testbed:\n  data:\n    mode: "custom_command"\nHardware_Testbed:\n  data: {}\n'
nr_state no-mininet no-mininet '---\nHardware_Testbed:\n  data: {}\n' ./setting/Hardware.yaml Hardware.yaml
nr_state bad-mode bad-mode '---\nMininet_Testbed:\n  data: {mode: cli}\n'
nr_state no-mode no-mode '---\nMininet_Testbed:\n  data:\n    log_level: "DEBUG"\n'
# [Co-developed with claude code -- Adam] (j)-(l) A host_file that cannot name a file for anyone, root
# included, is as missing as one that is not there: a symlink loop (ELOOP), a name longer than the
# system allows (ENAMETOOLONG) and a path with a NUL byte in it. Refused, like (g).
nh_refuse() {   # nh_refuse <name> <what it is> <host_file value, as printf %b reads it>
    local d="$FIX/ntg-$1"
    mkdir -p "$d/setting"
    printf -- '---\ninventory:\n  plugin: SimpleInventory\n  options:\n    host_file: "%b"\n' "$3" > "$d/NTG.yaml"
    seed_found; BEFORE="$(five_hash)"; echo "0 10" > "$FIX/bmv2.seq"
    OUT="$(NDT_OWNER="$NOTE_OWNER" drive 'LAB_DEFAULT_NTG_DIR="'"$d"'"
ntg_config probe "$LAB_DEFAULT_NTG_DIR"; echo "STATE=$NTG_ST"
up_p4 4')"
    has   "  ($1: the fixture reads as no-host-file)"          "STATE=no-host-file" "$OUT"
    check "🔴 a host_file $2 is refused like a missing one"   "5" "$(rc_of_out "$OUT")"
    has   "  ($1) and the missing file is named"               "not found:" "$OUT"
    check "  ($1) and nothing was written"                      "$BEFORE" "$(five_hash)"
}
mkdir -p "$FIX/ntg-loop/setting"; ln -sfn loop.yaml "$FIX/ntg-loop/setting/loop.yaml"
nh_refuse loop "that loops (ELOOP)" './setting/loop.yaml'
nh_refuse toolong "name longer than the system allows" "./setting/$(printf 'a%.0s' $(seq 1 300)).yaml"
nh_refuse nul "with a NUL byte in it" './setting/a\0b.yaml'
ntg_mode_put cli

# ==========================================================================================
section "29. 'ndt down' says which step did not run, and keeps the 'ndt up' record over what is still there"
# ==========================================================================================
# [Co-developed with claude code -- Adam]
# A live run on 2026-11-06, with the lab grant moved aside over a running 10-switch P4 fabric: `ndt down`'s
# [2/3] printed only sudo's "a password is required" and its rc was dropped; [3/3] printed sudo's line, then
# `ok  this step ran the Mininet sweep (mn -c) for you`, then `cleanup exited 1`; and `cleared the 'ndt up'
# target record` ran while ten bmv2 and the topo session were still up. Each cell below has a control with
# the answer it must keep.
UPT="$FIX/.test_run/up.target"
seed_upt() { mkdir -p "$FIX/.test_run"; printf 'plane=p4\nhosts=4\n' > "$UPT"; }
SWEPT="this step ran the Mininet sweep (mn -c) for you"

# (a) the live run: the whole helper refused, the fabric still running
reset_fix; rm -f "$DM"; seed_upt
rc_for status 1; rc_for topo-stop 1; rc_for cleanup 1
out_for topo-stop "sudo: a password is required"; out_for cleanup "sudo: a password is required"
OUT="$(FX_BMV2=10 FX_MN=14 drive 'topo_session() { lab_session topo; }; cmd_down')"
check "🔴 refused helper: 'ndt down' is rc 1"                              "1" "$(rc_of_out "$OUT")"
hasnt "🔴 refused helper: no ok line for a sweep that did not run"         "$SWEPT" "$OUT"
has   "🔴 refused helper: [2/3] says it did not run, and what sudo refused" "[2/3] did not run: sudo refused 'ndtwin-lab topo-stop'" "$OUT"
has   "🔴 refused helper: [3/3] says it did not run, and what sudo refused" "[3/3] did not run: sudo refused 'ndtwin-lab cleanup'" "$OUT"
has   "  and that 'mn -c' did not run"                                     "'mn -c' did not run" "$OUT"
has   "  in lab_status_failed_hint's words"                                "the reason is sudo, not the lab" "$OUT"
check "  the sudoers line is printed once, not under both steps"           "1" "$(grep -c 'grant it:' <<<"$OUT")"
hasnt "  and no 'what survived is named above' over a sweep that never ran" "what survived is named above" "$OUT"
check "🔴 refused helper: the 'ndt up' record is KEPT over a fabric still running" "present" "$([[ -f "$UPT" ]] && echo present || echo gone)"
has   "  and it says so"                                                   "kept the 'ndt up' target record" "$OUT"
hasnt "  and does not say it cleared it"                                   "cleared the 'ndt up' target record" "$OUT"

# (b) the stop ran and failed on its own account: said, and counted
reset_fix; rm -f "$DM"
rc_for topo-stop 1; out_for topo-stop "can't find session: topo"
OUT="$(drive 'cmd_down')"
check "🔴 a topo-stop that failed makes 'ndt down' rc 1"                   "1" "$(rc_of_out "$OUT")"
has   "  and it is said in ndt's own line"                                 "topo-stop exited 1: the topo session may still be up" "$OUT"
hasnt "  not as a step sudo refused"                                       "[2/3] did not run" "$OUT"
has   "  while the sweep that did run still says so"                       "$SWEPT" "$OUT"
reset_fix; rm -f "$DM"
OUT="$(drive 'cmd_down')"
check "control: a topo-stop that succeeded leaves 'ndt down' at 0"         "0" "$(rc_of_out "$OUT")"
hasnt "  with no line about it"                                            "topo-stop exited" "$OUT"

# (c) sudo said something ndt cannot read: may not have run, and the hint quotes it
reset_fix; rm -f "$DM"
rc_for cleanup 1; out_for cleanup "sudo: refused by the nolab shim (a lab command)"
OUT="$(drive 'cmd_down')"
check "unreadable sudo answer: 'ndt down' is rc 1"                         "1" "$(rc_of_out "$OUT")"
hasnt "🔴 unreadable sudo answer: no ok line for the sweep"                "$SWEPT" "$OUT"
has   "  it says the sweep may not have run"                               "[3/3] may not have run" "$OUT"
has   "  quoting what sudo said, in the hint's words"                      'whether sudo grants the cleanup call could not be checked: sudo answered "sudo: refused by the nolab shim (a lab command)"' "$OUT"
hasnt "  and does not claim the reason is sudo"                            "the reason is sudo" "$OUT"

# (d) sudo let the helper run, and the helper stopped before its sweep: its config refused, the whole
# block lab_conf_gate prints (with its own "sudo rm" advice, which is not a sudo refusal)
reset_fix; rm -f "$DM"
rc_for cleanup 1; out_for cleanup "🔴 /etc/ndtwin-lab.conf was REFUSED and is NOT in use:
   /etc/ndtwin-lab.conf is group- or other-writable
   running on built-in defaults. remove it with:  sudo rm /etc/ndtwin-lab.conf
ndtwin-lab: refusing to run 'cleanup' with a config file that cannot be trusted."
OUT="$(drive 'cmd_down')"
check "helper refused itself: 'ndt down' is rc 1"                          "1" "$(rc_of_out "$OUT")"
hasnt "🔴 helper refused itself: no ok line for the sweep"                 "$SWEPT" "$OUT"
has   "  it says the sweep did not report finishing"                       "cleanup exited 1 without reporting that its sweep finished" "$OUT"
hasnt "  and does not blame sudo"                                          "the reason is sudo" "$OUT"
hasnt "  nor say sudo's answer could not be read"                          "could not be checked" "$OUT"

# (e) what says the sweep ran is the helper's own output: the one sentence the ok line reads is in its
# source, once, and AFTER the `mn -c` of its cleanup arm (a line printed before `mn -c` would not prove it ran)
LABSRC="$HERE/../../tools/test_workflow/ndtwin-lab"
check "the helper's cleanup still prints 'cleanup INCOMPLETE'"            "1" \
      "$(grep -c 'echo "cleanup INCOMPLETE -- something above survived TERM and KILL" >&2' "$LABSRC")"
MNC_LINE="$(awk '/^    cleanup\)/{on=1} on && /mn -c >\/dev\/null/{print NR; exit}' "$LABSRC")"
INC_LINE="$(grep -n 'echo "cleanup INCOMPLETE' "$LABSRC" | head -1 | cut -d: -f1)"
check "  and prints it after the 'mn -c' of its cleanup arm"              "yes" \
      "$( [[ -n "$MNC_LINE" && -n "$INC_LINE" && "$MNC_LINE" -lt "$INC_LINE" ]] && echo yes || echo "no (mn -c at ${MNC_LINE:-?}, INCOMPLETE at ${INC_LINE:-?})")"

# (f) the record is kept only while 'verify clean' still finds the fabric itself (or was itself refused)
reset_fix; rm -f "$DM"; seed_upt
OUT="$(FX_BMV2=10 drive 'cmd_down')"
check "🔴 a bmv2 that survived a sweep that ran: the record is KEPT"        "present" "$([[ -f "$UPT" ]] && echo present || echo gone)"
check "  and 'ndt down' is rc 1"                                           "1" "$(rc_of_out "$OUT")"
reset_fix; rm -f "$DM"; seed_upt
OUT="$(drive 'cmd_down')"
check "control: a teardown that verified clean clears the record"          "gone" "$([[ -f "$UPT" ]] && echo present || echo gone)"
has   "  and says so"                                                      "cleared the 'ndt up' target record" "$OUT"
has   "  and on what"                                                      "'verify clean' found none of the fabric itself" "$OUT"
check "  at rc 0"                                                          "0" "$(rc_of_out "$OUT")"
reset_fix; rm -f "$DM" "$FIX/manifest.json"; seed_upt
OUT="$(drive 'cmd_down')"
check "control: with nothing up (rc 3) the record is cleared too"          "3:gone" "$(rc_of_out "$OUT"):$([[ -f "$UPT" ]] && echo present || echo gone)"
# [Co-developed with claude code -- Adam] A verify that is red only about something that is not the fabric
# -- a stranger on a port of the table, which `ndt down` without --deep never removes -- clears the record:
# kept, it would stay for every down after this one, comparing every --check against a fabric that is gone.
reset_fix; rm -f "$DM"; seed_upt
OUT="$(FX_HELD="8080:777" drive 'cmd_down')"
check "  (the stranger makes the teardown red)"                            "1" "$(rc_of_out "$OUT")"
check "🔴 a stranger on a port is not the fabric: the record is cleared"   "gone" "$([[ -f "$UPT" ]] && echo present || echo gone)"
hasnt "  and not said to be kept"                                          "kept the 'ndt up' target record" "$OUT"
# A session nobody could read may be the fabric: kept, and every way out is named.
reset_fix; rm -f "$DM" "$FIX/manifest.json"; seed_upt
OUT="$(FX_TOPO_SESSION=refused drive 'cmd_down')"
check "🔴 a topo session it could not read keeps the record"               "present" "$([[ -f "$UPT" ]] && echo present || echo gone)"
has   "  naming what verify clean found"                                   "a topo session it could not read" "$OUT"
has   "  and how it goes once the fabric is gone"                          "rm .test_run/up.target" "$OUT"
has   "  and that the next 'ndt up' that builds a fabric replaces it"      "or the next 'ndt up' that builds a fabric" "$OUT"
has   "  and, for an unreadable session, to make the status call work and run down again" "once the 'ndtwin-lab status' call works again" "$OUT"
reset_fix; rm -f "$DM"; seed_upt
OUT="$(FX_MN=14 drive 'cmd_down')"
check "  Mininet hosts or switches left keep it too"                       "present" "$([[ -f "$UPT" ]] && echo present || echo gone)"
hasnt "  and the status-call advice is only for an unreadable session"     "once the 'ndtwin-lab status' call works again" "$OUT"
# [Co-developed with claude code -- Adam] the fourth reading: a topo session that is there and readable
reset_fix; rm -f "$DM"; seed_upt
OUT="$(FX_TOPO_SESSION=1 drive 'cmd_down')"
check "🔴 a topo session still present keeps the record"                   "present" "$([[ -f "$UPT" ]] && echo present || echo gone)"
has   "  naming it"                                                        "(the topo session)" "$OUT"
# Two more readings that are not the fabric clear it, like the stranger above: a port the probe cannot read,
# and an app knob that cannot be removed.
reset_fix; rm -f "$DM"; seed_upt
OUT="$(FX_BLIND=6343 drive 'cmd_down')"
check "  (a port it cannot probe makes the teardown red)"                  "1" "$(rc_of_out "$OUT")"
check "🔴 a port it cannot probe is not the fabric: the record is cleared" "gone" "$([[ -f "$UPT" ]] && echo present || echo gone)"
reset_fix; rm -f "$DM"; seed_upt
OUT="$(drive 'app_knob_clear() { return 1; }; cmd_down')"
check "  (an app knob it cannot remove makes the teardown red)"            "1" "$(rc_of_out "$OUT")"
check "🔴 an app knob it cannot remove is not the fabric: the record is cleared" "gone" "$([[ -f "$UPT" ]] && echo present || echo gone)"
# A verify that was itself refused -- another `ndt down` took the marker between this one's start and its
# verify -- measured nothing: the record is kept, and the message says why. The foreign marker is written by
# the wait that runs just before the verify, naming a live pid that is not this teardown's.
reset_fix; rm -f "$DM"; seed_upt
OUT="$(drive 'wait_reaped() { printf "pid=%s\nat=2026-11-06T12:00:00+0800\nby=other\n" "$PPID" > "$(down_marker)"; }; cmd_down')"
rm -f "$DM"
has   "  (the verify was refused)"                                         "refusing to judge this lab" "$OUT"
check "🔴 a verify refused by another teardown keeps the record"           "present" "$([[ -f "$UPT" ]] && echo present || echo gone)"
has   "  saying why"                                                       "its own 'verify clean' was refused because another 'ndt down' is running" "$OUT"
# A kept record and a refused 'ndt up p4': the record is left byte for byte, on the guard's path (nothing
# written) and on a later refusal (written, then put back).
reset_fix; rm -f "$DM"; printf 'plane=p4\nhosts=8\nby=kept-record\n' > "$UPT"; UPT_SUM="$(sha256sum < "$UPT")"
OUT="$(FX_GUARD_RC=5 drive 'up_p4')"
check "a kept record survives an 'ndt up p4' the guard refused"            "5:$UPT_SUM" "$(rc_of_out "$OUT"):$(sha256sum < "$UPT" 2>/dev/null)"
OUT="$(FX_TOPO_SESSION=refused drive 'up_p4')"
check "  and one refused after it wrote the record (put back)"             "5:$UPT_SUM" "$(rc_of_out "$OUT"):$(sha256sum < "$UPT" 2>/dev/null)"

# (g) 'ndt up p4' that could not look is 5, like every refusal that touched nothing
reset_fix
OUT="$(FX_GUARD_RC=5 drive 'up_p4')"
check "🔴 up_p4 carries the guard's 'cannot tell' out as 5"                "5" "$(rc_of_out "$OUT")"
has   "  still saying nothing was touched"                                 "up.target, the knobs and the claim note were not touched" "$OUT"
reset_fix
OUT="$(FX_GUARD_RC=1 drive 'up_p4')"
check "control: a live OVS fabric the guard found is still 1"              "1" "$(rc_of_out "$OUT")"
reset_fix
OUT="$(FX_TOPO_SESSION=refused drive 'refusal_unwind() { return 1; }; up_p4')"
check "control: a 'cannot tell' whose put-back failed has touched the files: 1, not 5" "1" "$(rc_of_out "$OUT")"
# [Co-developed with claude code -- Adam] the same on the path that found bmv2 processes first
reset_fix; echo "3 10" > "$FIX/bmv2.seq"
OUT="$(FX_TOPO_SESSION=refused drive 'refusal_unwind() { return 1; }; up_p4')"
check "  and on the path over bmv2 processes it cannot place: 1, not 5"   "1" "$(rc_of_out "$OUT")"

# (h) [Co-developed with claude code -- Adam] a helper that died after a survivor and before its closing
# line: four of the helper's five kills, each of which can print "STILL RUNNING", come before `mn -c`, so
# that line does not say the sweep ran
reset_fix; rm -f "$DM"
rc_for cleanup 137; out_for cleanup "  STILL RUNNING  ntg_bmv2_topo pid 99 (TERM and KILL both refused or ignored)"
OUT="$(drive 'cmd_down')"
hasnt "🔴 STILL RUNNING (four of five kills come before mn -c) and no closing line, rc 137: no ok line" "$SWEPT" "$OUT"
has   "  it says the sweep did not report finishing"                       "cleanup exited 137 without reporting that its sweep finished" "$OUT"

# (i) the branches of the verdict, each with sudo's own wording
reset_fix; rm -f "$DM"
rc_for topo-stop 1; out_for topo-stop "sudo: refused by the nolab shim (a lab command)"
OUT="$(drive 'cmd_down')"
has   "[2/3] with an answer ndt cannot read: may not have run"            "[2/3] may not have run: topo-stop exited 1" "$OUT"
has   "  quoting it"                                                       'whether sudo grants the topo-stop call could not be checked: sudo answered "sudo: refused by the nolab shim (a lab command)"' "$OUT"
reset_fix; rm -f "$DM"
rc_for cleanup 1; out_for cleanup "sudo: a password is required"
OUT="$(drive 'cmd_down')"
has   "[3/3] refused while [2/3] ran: [3/3] says it did not run"          "[3/3] did not run: sudo refused 'ndtwin-lab cleanup'" "$OUT"
has   "  and prints the sudoers line itself"                               "grant it:" "$(sed -n '/^\[3\/3\]/,$p' <<<"$OUT")"
hasnt "  not pointing at a [2/3] line that was never printed"              "the same refusal as [2/3]" "$OUT"
reset_fix; rm -f "$DM"
rc_for cleanup 1; out_for cleanup "Sorry, user lab is not allowed to execute '/usr/local/sbin/ndtwin-lab cleanup' as root on lab."
OUT="$(drive 'cmd_down')"
has   "sudo's 'not allowed to execute' reads as refused"                   "[3/3] did not run: sudo refused" "$OUT"
reset_fix; rm -f "$DM"
rc_for cleanup 1; out_for cleanup "sudo: /usr/local/sbin/ndtwin-lab: command not found"
OUT="$(drive 'cmd_down')"
has   "a helper sudo cannot find: may not have run, quoting sudo"          'sudo answered "sudo: /usr/local/sbin/ndtwin-lab: command not found"' "$OUT"
hasnt "  with no ok line"                                                  "$SWEPT" "$OUT"
reset_fix; rm -f "$DM"
rc_for cleanup 127
OUT="$(drive 'command() { [[ "${1:-} ${2:-}" == "-v sudo" ]] && return 1; builtin command "$@"; }; cmd_down')"
has   "no sudo on this machine: may not have run"                          "[3/3] may not have run: cleanup exited 127" "$OUT"
has   "  in the hint's words for that case"                                "could not be checked on this machine (no sudo, or" "$OUT"
# A refusal worded without a "sudo:" line (sudo-rs prints "sudo-rs:") cannot be told from the helper failing:
# it gets the neutral wording, and still no ok line.
reset_fix; rm -f "$DM"
rc_for cleanup 1; out_for cleanup "sudo-rs: interactive authentication is required"
OUT="$(drive 'cmd_down')"
hasnt "a refusal with no 'sudo:' line: no ok line"                         "$SWEPT" "$OUT"
has   "  and only the neutral wording"                                     "cleanup exited 1 without reporting that its sweep finished" "$OUT"

# (j) the claim note names the steps that did not run, each as one item of its list
reset_fix; rm -f "$DM"
rc_for status 1; rc_for topo-stop 1; rc_for cleanup 1
out_for topo-stop "sudo: a password is required"; out_for cleanup "sudo: a password is required"
mk_claim_note "$IN_USE"
OUT="$(FX_BMV2=10 NDT_OWNER="$NOTE_OWNER" drive 'topo_session() { lab_session topo; }; cmd_down')"
has   "the claim note names the stop that did not run"                     "the [2/3] topology stop (it failed or did not run)" "$(cnote)"
has   "  and the sweep that did not run"                                   "the [3/3] sweep (it did not run)" "$(cnote)"

# (k) both lab calls run with sudo's wording pinned, the way the classifier expects it -- driven from a
# locale that is neither, so a run under an exported C locale still sees a call that is not pinned
reset_fix; rm -f "$DM"
OUT="$(export LC_ALL=POSIX LANGUAGE=fr; drive 'eval "fx_$(declare -f sudo)"; sudo() { printf "%s LC_ALL=%s LANGUAGE=%s\n" "${3:-}" "${LC_ALL:-}" "${LANGUAGE:-}" >> "$FIX/lc.log"; fx_sudo "$@"; }; cmd_down')"
check "topo-stop runs under LC_ALL=C LANGUAGE=C"                           "1" "$(grep -c '^topo-stop LC_ALL=C LANGUAGE=C$' "$FIX/lc.log")"
check "and so does cleanup"                                                "1" "$(grep -c '^cleanup LC_ALL=C LANGUAGE=C$' "$FIX/lc.log")"
rm -f "$FIX/lc.log"

# ==========================================================================================
section "30. a failed 'ndt up' (P4 or OVS) rolls back reading stack.sh's port report the way 'ndt down' does"
# ==========================================================================================
# [Co-developed with claude code -- Adam]
# `ndt up p4` records `fabric` before `stack`, and rollback_up unwinds newest first, so its
# `stack.sh down` runs while the bmv2 fabric is still up and stack.sh names the fabric's ports --
# the same reading `ndt down` defers at [1/3]. Over a REUSED fabric the rollback never stops that
# fabric, so its ports stay held for good. Both used to end in "rollback INCOMPLETE ... ndt down
# --deep", the second over a fabric this run did not start.
#
# A fresh bring-up as the machine goes through it: no switch and no bmv2 port before topo-start,
# ten switches and the two bmv2 ports from topo-start until cleanup, none after. FX_HELD ports are
# held throughout (an orphan the sweep did not reach); FX_BLIND ports cannot be read.
P4_FRESH='bmv2_count() { if grep -q " cleanup" "$FIX/sudo.log"; then echo 0; elif grep -q " topo-start" "$FIX/sudo.log"; then echo 10; else echo 0; fi; }
ndt_port_open() {
    local e
    for e in ${FX_BLIND:-}; do [[ "$e" == "$1" ]] && return 2; done
    for e in ${FX_HELD:-}; do [[ "${e%%:*}" == "$1" ]] && return 0; done
    grep -q " topo-start" "$FIX/sudo.log" && ! grep -q " cleanup" "$FIX/sudo.log" && [[ " 9091 30051 " == *" $1 "* ]]
}'
rollback_part() { sed -n '/^rollback$/,$p' <<<"$1"; }
# The switch manifest in the shape p4_testbed_topo.py write_manifest writes it: one entry per live
# switch, its gRPC port 30050+N and its Thrift port 9090+N.
mk_manifest() {   # mk_manifest <switches>
    local n="$1" i sep="" out="{"
    for (( i = 1; i <= n; i++ )); do
        out+="$sep\"s$i\": {\"pid\": $(( 4000 + i )), \"device_id\": $i, \"grpc_host\": \"127.0.0.1\", \"grpc_port\": $(( 30050 + i )), \"thrift_port\": $(( 9090 + i )), \"log_file\": \"/tmp/s$i.log\", \"argv\": []}"
        sep=", "
    done
    printf '%s}\n' "$out" > "$FIX/manifest.json"
}
# stack.sh down's report for the ports named, in STACK_DOWN_LIVE_P4's shape: the table's consequence
# where the table has a row, the foreign-holder line and its tail, then the advice block.
down_naming() {   # down_naming <port>...
    local p c
    printf 'stopped kernel\n\n'
    for p in "$@"; do
        c="$(ndt_cons "$p")"; [[ -n "$c" ]] && printf '  -> %s\n' "$c"
        printf '  :%s is still listening, held by a process this user cannot see (probably root-owned)\n' "$p"
        printf "    This script did not start it. The next 'up' would find the port open and\n"
        printf '    measure the wrong process, so this is reported rather than ignored.\n'
    done
    sed -n '/^  find and stop it/,$p' <<<"$STACK_DOWN_LIVE_P4"
}
# The state the sections above leave behind is put back to the one the first sections start from:
# the 4-host knob, one helper copy, no claim, no teardown marker.
echo 4 > "$FIX/p4_proxy/mininet/host_count_override"
mk_helpers "helper v2" "helper v2"
rm -f "$FIX/.test_run/lab.claim" "$DM"

# (a) fresh: stack.sh up fails, stack.sh down names the live bmv2 ports, the fabric stage closes them.
reset_fix; rc_for stack_up 1; rc_for stack_down 1; out_for stack_down "$STACK_DOWN_LIVE_P4"
OUT="$(drive "$P4_FRESH
up_p4")"; RB="$(rollback_part "$OUT")"
check "a failed fresh 'ndt up p4' is still red"                      "1" "$(rc_of_out "$OUT")"
has   "  it rolled back the fabric and the stack"                    "this bring-up started: fabric stack" "$RB"
has   "🔴 ports the fabric still held at the stack stage do not make the rollback incomplete" \
      "rolled back: the machine is back to what it was before this 'ndt up'" "$RB"
hasnt "  no INCOMPLETE"                                              "rollback INCOMPLETE" "$RB"
hasnt "  and no advice to run --deep"                                "ndt down --deep" "$RB"
hasnt "  🔴 the fabric's ports are not called somebody else's"       "is still listening, held by" "$RB"
hasnt "  nor given the 'did not start it' tail"                      "This script did not start it" "$RB"
has   "  the status is named, with the ports"                        "stack.sh down exited 1 only on port(s) it did not start: 9091 30051" "$RB"
hasnt "  🔴 the note does not claim the other stops succeeded"       "once everything else this bring-up started is stopped" "$RB"
has   "  🔴 and the ports are read again, and closed"                "the port(s) stack.sh down named are closed now: 9091 30051" "$RB"
has   "  what stack.sh said about anything else is kept"             "stopped kernel" "$RB"
check "  🔴 the second reading is taken after the fabric is swept" "after" \
      "$(awk '/sweeping the data plane/{s=NR} /named are closed now/{c=NR} END{print (s && c > s) ? "after" : "before"}' <<<"$RB")"

# (a) the honest half: a port still held after the fabric was stopped is left behind.
reset_fix; rc_for stack_up 1; rc_for stack_down 1; out_for stack_down "$STACK_DOWN_LIVE_P4"
OUT="$(FX_HELD="30051:" drive "$P4_FRESH
up_p4")"; RB="$(rollback_part "$OUT")"
has   "🔴 a port still held after the fabric was stopped makes the rollback INCOMPLETE" \
      "rollback INCOMPLETE -- see above. finish it by hand:  ndt down --deep" "$RB"
check "  naming only that port"  "rollback: still held after the rollback's stages ran: 30051" \
      "$(grep -o 'rollback: still held after.*' <<<"$RB")"
has   "  🔴 with its holder"                                         ":30051 is held by a process this user cannot see" "$RB"
hasnt "  and never says the machine is back as it was"               "the machine is back to what it was" "$RB"
hasnt "  🔴 and does not say the ports are closed beside the one that is held" "named are closed now" "$RB"
has   "  the port that did close is named"                           "closed now: 9091" "$RB"

# (a) the same, with a stage that failed: the held line does not say the stop succeeded.
reset_fix; rc_for stack_up 1; rc_for stack_down 1; rc_for cleanup 1; out_for stack_down "$STACK_DOWN_LIVE_P4"
OUT="$(FX_HELD="30051:" drive "$P4_FRESH
up_p4")"; RB="$(rollback_part "$OUT")"
has   "  a stage that failed is named"                               "cleanup exited 1" "$RB"
has   "  and a port still held is reported as held after the stages ran" "still held after the rollback's stages ran: 30051" "$RB"
hasnt "  🔴 never as held after everything was stopped"              "after everything this bring-up started was stopped" "$RB"

# (a) a port the second reading cannot read is not a pass.
reset_fix; rc_for stack_up 1; rc_for stack_down 1; out_for stack_down "$STACK_DOWN_LIVE_P4"
OUT="$(FX_BLIND="9091" drive "$P4_FRESH
up_p4")"; RB="$(rollback_part "$OUT")"
has   "🔴 a deferred port that cannot be re-read makes the rollback INCOMPLETE" "rollback INCOMPLETE" "$RB"
has   "  and says which, as one port"                                "could not re-read :9091, so whether it is still held is unknown -- not a pass" "$RB"
hasnt "  🔴 and does not say the ports are closed beside it"         "named are closed now" "$RB"
has   "  the port that did close is named"                           "closed now: 30051" "$RB"

# (a) two ports it cannot read: each with its colon, and the sentence is plural.
reset_fix; rc_for stack_up 1; rc_for stack_down 1; out_for stack_down "$STACK_DOWN_LIVE_P4"
OUT="$(FX_BLIND="9091 30051" drive "$P4_FRESH
up_p4")"; RB="$(rollback_part "$OUT")"
has   "  🔴 every unread port carries its colon, and they are plural" "could not re-read :9091 :30051, so whether they are still held is unknown -- not a pass" "$RB"
hasnt "  nothing is called closed when nothing closed"                "closed now" "$RB"

# (a) a port stack.sh named that the table has no row for cannot be re-read: not a pass either.
reset_fix; rc_for stack_up 1; rc_for stack_down 1; out_for stack_down "$(down_naming 4242)"
OUT="$(drive "$P4_FRESH
up_p4")"; RB="$(rollback_part "$OUT")"
has   "🔴 a deferred port with no row in the port table makes the rollback INCOMPLETE" "rollback INCOMPLETE" "$RB"
has   "  and says which"                                             "could not re-read :4242" "$RB"

# (a) a status that is not only about ports defers nothing: unchanged, red, with --deep.
reset_fix; rc_for stack_up 1; rc_for stack_down 1
out_for stack_down "  🔴 kernel did not stop cleanly: killed by SIGKILL
$STACK_DOWN_LIVE_P4"
OUT="$(drive "$P4_FRESH
up_p4")"; RB="$(rollback_part "$OUT")"
has   "🔴 a fatal ending beside the ports is still an INCOMPLETE rollback" \
      "rollback INCOMPLETE -- see above. finish it by hand:  ndt down --deep" "$RB"
check "  with stack.sh's own status, as a failure"                   "1" "$(grep -cx '  XX  stack.sh down exited 1' <<<"$RB")"
hasnt "  and nothing deferred"                                       "only on port(s) it did not start" "$RB"

# (b) reuse: the fabric was up before this run and stays up, holding its bmv2 ports.
reset_fix; rc_for stack_up 1; rc_for stack_down 1; out_for stack_down "$STACK_DOWN_LIVE_P4"; mk_manifest 4
OUT="$(FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 FX_HELD="30051: 9091:" drive 'up_p4')"; RB="$(rollback_part "$OUT")"
# (Its rc and that it sweeps nothing are section 2's cells, over the same reuse.)
has   "a reuse rollback rolls back only the stack"                   "this bring-up started: stack --" "$RB"
has   "🔴 the reused fabric's ports do not make the rollback incomplete, and the line claims only what was done" \
      "rolled back: stack taken down; left running (up before this 'ndt up'): bmv2 fabric (4 hosts)" "$RB"
hasnt "  🔴 and it does not say the machine is back as it was"        "the machine is back to what it was" "$RB"
has   "  they are named as that fabric's"                            "held by the fabric this run reused, which stays up: 9091 30051" "$RB"
hasnt "  🔴 and they are not called closed"                          "named are closed now" "$RB"
hasnt "  and it is not INCOMPLETE"                                   "rollback INCOMPLETE" "$RB"
hasnt "  🔴 and no advice to run --deep over a fabric this run did not start" "ndt down --deep" "$RB"

# (b) reuse over a foreign package's fabric that already has its heartbeat: the bring-up recorded the
# heartbeat before it asked the helper to start one, so the rollback stops it. The line says what was
# stopped, newest first, that they may have been running before, and does not say the machine is as it was.
# The pidfile here names no live daemon, so the bring-up cannot tell it from one it started and records the
# heartbeat stage (a pidfile that names a live daemon is section 33's). The fake helper answers a stop the
# way the real one does when it signals a daemon (HB_STOP_SAYS; pinned below).
HB_STOP_SAYS='eval "fx_$(declare -f sudo)"
sudo() { fx_sudo "$@"; local r=$?; [[ " $* " == *" heartbeat stop "* ]] && printf "%s\n" "$FX_HB_SAYS"; return $r; }'
reset_fix; rc_for stack_up 1; rc_for stack_down 1; out_for stack_down "$STACK_DOWN_LIVE_P4"; mk_manifest 4
mkdir -p "$FIX/run"; : > "$FIX/run/heartbeat.pid"
OUT="$(FX_HB_SAYS="heartbeat stopped (pid 4321)" FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 FX_HELD="30051: 9091:" drive 'heartbeat_wanted() { return 0; }
'"$HB_STOP_SAYS"'
up_p4')"; RB="$(rollback_part "$OUT")"
rm -f "$FIX/run/heartbeat.pid"
has   "a reuse rollback over a heartbeat the fabric already had records it"  "this bring-up started: heartbeat stack --" "$RB"
has   "  and stops it"                                                "stopping the heartbeat" "$RB"
has   "  and prints what the helper answered"                         "heartbeat stopped (pid 4321)" "$RB"
has   "🔴 the line names what was taken down, newest first, and what was left running because it was up before" \
      "rolled back: stack, heartbeat taken down; left running (up before this 'ndt up'): bmv2 fabric (4 hosts)" "$RB"
hasnt "  🔴 and never says the machine is back as it was"             "the machine is back to what it was" "$RB"

# (b) the same, but the helper found a pidfile it did not act on and answered rc 0 having signalled nothing:
# a stale one (the pid is not the daemon) or one that holds no pid. The helper removes the pidfile itself,
# so neither before nor after the stop does the pidfile say whether a daemon was stopped; the line does not
# name the heartbeat. Both texts are the helper's own (pinned below).
for hbkind in stale unreadable; do
    case "$hbkind" in
        stale)      hbsays="heartbeat: stale pidfile -- pid 4242 is not the heartbeat daemon (argv or uid differ); nothing signalled, pidfile removed" ;;
        unreadable) hbsays="heartbeat: $FIX/run/heartbeat.pid does not hold a pid -- nothing signalled; removing it" ;;
    esac
    reset_fix; rc_for stack_up 1; rc_for stack_down 1; out_for stack_down "$STACK_DOWN_LIVE_P4"; mk_manifest 4
    mkdir -p "$FIX/run"; : > "$FIX/run/heartbeat.pid"
    OUT="$(FX_HB_SAYS="$hbsays" FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 FX_HELD="30051: 9091:" drive 'heartbeat_wanted() { return 0; }
'"$HB_STOP_SAYS"'
up_p4')"; RB="$(rollback_part "$OUT")"
    rm -f "$FIX/run/heartbeat.pid"
    has   "a pidfile the helper did not act on is still asked about ($hbkind)" "stopping the heartbeat" "$RB"
    has   "  and its answer is printed"                                "nothing signalled" "$RB"
    has   "🔴 the line does not name a heartbeat the helper signalled nothing for ($hbkind)" \
          "rolled back: stack taken down; left running (up before this 'ndt up'): bmv2 fabric (4 hosts)" "$RB"
    hasnt "  not even among the stages stopped ($hbkind)"        "stack, heartbeat" "$RB"
done

# (b) the helper's stop fails (rc 1: the daemon may still be running) while a pidfile is there: the
# rollback is INCOMPLETE, with the advice for a reused fabric, and prints no success line.
reset_fix; rc_for stack_up 1; rc_for stack_down 1; rc_for heartbeat 1; out_for stack_down "$STACK_DOWN_LIVE_P4"; mk_manifest 4
mkdir -p "$FIX/run"; : > "$FIX/run/heartbeat.pid"
OUT="$(FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 FX_HELD="30051: 9091:" drive 'heartbeat_wanted() { return 0; }
up_p4')"; RB="$(rollback_part "$OUT")"
rm -f "$FIX/run/heartbeat.pid"
has   "a reuse rollback whose heartbeat stop failed asks the helper"  "stopping the heartbeat" "$RB"
has   "🔴 and says the stop failed"                                   "heartbeat stop exited 1" "$RB"
has   "🔴 and is INCOMPLETE"                                          "rollback INCOMPLETE" "$RB"
has   "  with the advice for a fabric this run reused"                "the fabric this run reused was up before it and was not stopped" "$RB"
hasnt "  and no advice to run --deep over it"                         "finish it by hand:  ndt down --deep" "$RB"
hasnt "  🔴 and no success line"                                      "rolled back:" "$RB"

# The answers the fake helper gives in the cells above are the real helper's: this tree's ndtwin-lab prints
# "heartbeat stopped (pid <n>)" once, from the end of hb_stop, and the two "nothing signalled" lines once each.
check "  🔴 the helper's stop answers are the texts the rollback reads (stopped, stale, unreadable)" "1 1 1" \
      "$(grep -cF 'echo "heartbeat stopped (pid $pid)"' "$LABSRC") $(grep -cF 'nothing signalled, pidfile removed' "$LABSRC") $(grep -cF 'nothing signalled; removing it' "$LABSRC")"

# (b) the same bring-up where no heartbeat daemon ever ran: the stage was recorded before the helper was
# asked, the helper found nothing to watch (rc 3) or failed to start (rc 1), and no pidfile exists. Nothing
# was stopped, so the line does not name the heartbeat.
for hbrc in 3 1; do
    reset_fix; rc_for stack_up 1; rc_for stack_down 1; rc_for heartbeat "$hbrc"; out_for stack_down "$STACK_DOWN_LIVE_P4"; mk_manifest 4
    OUT="$(FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 FX_HELD="30051: 9091:" drive 'heartbeat_wanted() { return 0; }
up_p4')"; RB="$(rollback_part "$OUT")"
    has   "a reuse rollback records the heartbeat although the helper answered rc $hbrc" "this bring-up started: heartbeat stack --" "$RB"
    hasnt "  and has no daemon to stop (helper rc $hbrc)"                "stopping the heartbeat" "$RB"
    has   "🔴 the line does not name a heartbeat that never ran (helper rc $hbrc)" \
          "rolled back: stack taken down; left running (up before this 'ndt up'): bmv2 fabric (4 hosts)" "$RB"
    hasnt "  not even among the stages stopped (helper rc $hbrc)"         "stack, heartbeat" "$RB"
done

# (b) reuse, and stack.sh down found nothing running: no stage stopped anything, and the line says so.
# The fixture is what stack.sh's `down` prints when no component runs and no port is held: its first line,
# the Mininet notice, and "done" (each pinned against this tree's stack.sh).
check "  the nothing-running fixture is stack.sh's own text (its three lines, once each)" "1 1 1" \
      "$(grep -cF 'echo "Shutting down (reverse order)"' "$STACK_REAL") $(grep -cF 'warn "Mininet was started manually; clean it up with:  sudo mn -c"' "$STACK_REAL") $(grep -cxF '    ok "done"' "$STACK_REAL")"
reset_fix; rc_for stack_up 1; out_for stack_down "Shutting down (reverse order)
Mininet was started manually; clean it up with:  sudo mn -c
done"
OUT="$(FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 drive 'up_p4')"; RB="$(rollback_part "$OUT")"
has   "🔴 a reuse rollback that stopped nothing says nothing was taken down" \
      "rolled back: nothing taken down; left running (up before this 'ndt up'): bmv2 fabric (4 hosts)" "$RB"
hasnt "  and does not name the stack as stopped"                      "stopped stack" "$RB"
hasnt "  nor say the machine is back as it was"                       "the machine is back to what it was" "$RB"

# (b) reuse, and stack.sh's own "stopped <name>" line, taken from this tree's stack.sh and not typed here,
# is what makes the rollback say the stack was stopped: one cell per component stack.sh's `down` stops, so a
# reworded line in stack.sh (or a component renamed there) turns this red instead of every reuse line
# silently saying nothing was stopped. The line and its `info` are evaluated as stack.sh defines them.
check "  stack.sh prints its stop line in one place, and stops the three components the rollback reads" "1 1 1" \
      "$(grep -cF 'info "  stopped $name"' "$STACK_REAL") $(grep -cF 'info() { echo' "$STACK_REAL") $(grep -cF 'for name in kernel p4_proxy ryu; do stop_one "$name"; done' "$STACK_REAL")"
for comp in kernel p4_proxy ryu; do
    STOP_LINE="$( D=''; N=''; name="$comp"
        eval "$(grep -F 'info() { echo' "$STACK_REAL")"
        eval "$(grep -F 'info "  stopped $name"' "$STACK_REAL")" )"
    reset_fix; rc_for stack_up 1; out_for stack_down "Shutting down (reverse order)
$STOP_LINE
Mininet was started manually; clean it up with:  sudo mn -c
done"
    OUT="$(FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 drive 'up_p4')"; RB="$(rollback_part "$OUT")"
    has   "🔴 stack.sh's own line for $comp makes the rollback say the stack was stopped" \
          "rolled back: stack taken down; left running (up before this 'ndt up'): bmv2 fabric (4 hosts)" "$RB"
done

# (b) reuse, and something this run's stages should have left free is still held: a stranger on
# the proxy's :8081 (a P4 row, not a bmv2 one) among the fabric's ports. Driven at rollback_up, as
# up_p4 leaves it over a reused fabric: preflight refuses a bring-up while :8081 is held already.
reset_fix; rc_for stack_down 1; mk_manifest 4
out_for stack_down "stopped kernel
  -> $(ndt_cons 8081)
  :8081 is still listening, held by python3 pid 4242
    This script did not start it. The next 'up' would find the port open and
    measure the wrong process, so this is reported rather than ignored.
$(sed -n '/^  -> /,$p' <<<"$STACK_DOWN_LIVE_P4")"
OUT="$(FX_TOPO_SESSION=1 FX_BMV2=10 FX_HELD="8081:4242 30051: 9091:" drive 'UP_P4_FABRIC=reused; UP_LEFT=("bmv2 fabric (4 hosts)"); UP_STARTED=(stack); rollback_up "stack.sh could not bring the proxy/kernel up over this fabric"')"
RB="$(rollback_part "$OUT")"
has   "🔴 a stranger still holding a port keeps a reuse rollback INCOMPLETE" "rollback INCOMPLETE" "$RB"
check "  naming that port, and not the fabric's" "rollback: still held after the rollback's stages ran: 8081" \
      "$(grep -o 'rollback: still held after.*' <<<"$RB")"
has   "  🔴 with its holder"                                         ":8081 is held by" "$RB"
has   "  the fabric's ports are named as the fabric's"               "held by the fabric this run reused, which stays up: 9091 30051" "$RB"
hasnt "  🔴 and the advice does not send the user to --deep"         "finish it by hand:  ndt down --deep" "$RB"
has   "  it says the reused fabric was not stopped"                  "the fabric this run reused was up before it and was not stopped" "$RB"
hasnt "  🔴 and does not say the ports are closed beside the ones held" "named are closed now" "$RB"

# (b) reuse, a kept bmv2 port beside a port that did close: the closed one is named, and the whole
# is a complete rollback whose line claims only what was done.
reset_fix; rc_for stack_down 1; mk_manifest 4; out_for stack_down "$(down_naming 8081 30051)"
OUT="$(FX_TOPO_SESSION=1 FX_BMV2=10 FX_HELD="30051:" drive 'UP_P4_FABRIC=reused; UP_LEFT=("bmv2 fabric (4 hosts)"); UP_STARTED=(stack); rollback_up "stack.sh could not bring the proxy/kernel up over this fabric"')"
RB="$(rollback_part "$OUT")"
has   "  the port that closed is named beside the fabric's"          "closed now: 8081" "$RB"
has   "  the fabric's port is named as the fabric's"                 "held by the fabric this run reused, which stays up: 30051" "$RB"
hasnt "  and it is not called 'named are closed now'"                "named are closed now" "$RB"
has   "  and nothing else is left"                                   "rolled back: stack taken down; left running (up before this 'ndt up'): bmv2 fabric (4 hosts)" "$RB"

# (b) reuse with no switch manifest: nothing says the bmv2 ports are that fabric's, so they are left.
reset_fix; rc_for stack_down 1; out_for stack_down "$STACK_DOWN_LIVE_P4"; rm -f "$FIX/manifest.json"
OUT="$(FX_TOPO_SESSION=1 FX_BMV2=10 FX_HELD="30051: 9091:" drive 'UP_P4_FABRIC=reused; UP_LEFT=("bmv2 fabric (4 hosts)"); UP_STARTED=(stack); rollback_up "stack.sh could not bring the proxy/kernel up over this fabric"')"
RB="$(rollback_part "$OUT")"
check "🔴 without the fabric's manifest its ports are not excused" \
      "rollback: still held after the rollback's stages ran: 9091 30051" \
      "$(grep -o 'rollback: still held after.*' <<<"$RB")"

# (b) reuse, a 4-switch fabric (30051-30054, 9091-9094), and a holder on a bmv2-row port that no switch of
# it uses: the table says bmv2 owns that range, the manifest says this fabric does not hold :30058.
reset_fix; rc_for stack_down 1; mk_manifest 4; out_for stack_down "$(down_naming 30058 30051 9091)"
OUT="$(FX_TOPO_SESSION=1 FX_BMV2=4 FX_HELD="30058:4242 30051: 9091:" drive 'UP_P4_FABRIC=reused; UP_LEFT=("bmv2 fabric (4 hosts)"); UP_STARTED=(stack); rollback_up "stack.sh could not bring the proxy/kernel up over this fabric"')"
RB="$(rollback_part "$OUT")"
has   "🔴 a holder on a bmv2-row port the fabric's manifest does not list is reported as held, INCOMPLETE" "rollback INCOMPLETE" "$RB"
check "  naming that port and not the fabric's"  "rollback: still held after the rollback's stages ran: 30058" \
      "$(grep -o 'rollback: still held after.*' <<<"$RB")"
has   "  with its holder"                                            ":30058 is held by" "$RB"
has   "  the ports the manifest lists are the fabric's"              "held by the fabric this run reused, which stays up: 9091 30051" "$RB"

# (b) the manifest's own ports are the fabric's, the last switch's included.
reset_fix; rc_for stack_down 1; mk_manifest 4; out_for stack_down "$(down_naming 30054 9094)"
OUT="$(FX_TOPO_SESSION=1 FX_BMV2=4 FX_HELD="30054: 9094:" drive 'UP_P4_FABRIC=reused; UP_LEFT=("bmv2 fabric (4 hosts)"); UP_STARTED=(stack); rollback_up "stack.sh could not bring the proxy/kernel up over this fabric"')"
RB="$(rollback_part "$OUT")"
has   "a port the manifest lists is the reused fabric's"           "held by the fabric this run reused, which stays up: 9094 30054" "$RB"
hasnt "  and the rollback is not INCOMPLETE"                       "rollback INCOMPLETE" "$RB"

# (b) a manifest that does not carry the two port fields names nothing: fail closed, every port is left.
reset_fix; rc_for stack_down 1; out_for stack_down "$STACK_DOWN_LIVE_P4"
printf '{"s1": {"pid": 4001, "device_id": 1}, "s2": 7, "switches": []}\n' > "$FIX/manifest.json"
OUT="$(FX_TOPO_SESSION=1 FX_BMV2=10 FX_HELD="30051: 9091:" drive 'UP_P4_FABRIC=reused; UP_LEFT=("bmv2 fabric (4 hosts)"); UP_STARTED=(stack); rollback_up "stack.sh could not bring the proxy/kernel up over this fabric"')"
RB="$(rollback_part "$OUT")"
check "🔴 a manifest without the ports excuses none of them"  "rollback: still held after the rollback's stages ran: 9091 30051" \
      "$(grep -o 'rollback: still held after.*' <<<"$RB")"
printf 'not json\n' > "$FIX/manifest.json"
OUT="$(FX_TOPO_SESSION=1 FX_BMV2=10 FX_HELD="30051: 9091:" drive 'UP_P4_FABRIC=reused; UP_LEFT=("bmv2 fabric (4 hosts)"); UP_STARTED=(stack); rollback_up "stack.sh could not bring the proxy/kernel up over this fabric"')"
RB="$(rollback_part "$OUT")"
check "  nor does one that is not JSON"                       "rollback: still held after the rollback's stages ran: 9091 30051" \
      "$(grep -o 'rollback: still held after.*' <<<"$RB")"

# (b) a manifest that lists :8081 as a switch port does not excuse a stranger on the proxy's port: the
# port must be a bmv2 row of the table as well. (The file is in /tmp, where anyone can create the name.)
reset_fix; rc_for stack_down 1
printf '{"s1": {"grpc_port": 8081, "thrift_port": 9091}}\n' > "$FIX/manifest.json"
out_for stack_down "$(down_naming 8081)"
OUT="$(FX_TOPO_SESSION=1 FX_BMV2=10 FX_HELD="8081:4242" drive 'UP_P4_FABRIC=reused; UP_LEFT=("bmv2 fabric (4 hosts)"); UP_STARTED=(stack); rollback_up "stack.sh could not bring the proxy/kernel up over this fabric"')"
RB="$(rollback_part "$OUT")"
check "🔴 a port the manifest lists but the table does not give to bmv2 is still held" "rollback: still held after the rollback's stages ran: 8081" \
      "$(grep -o 'rollback: still held after.*' <<<"$RB")"

# (a) a FRESH rollback whose cleanup left the manifest behind (the manifest and bmv2's ports held):
# nothing was reused, so the manifest excuses nothing. This is the only case that reaches the
# `reused` clause of the exception with a manifest present.
reset_fix; rc_for stack_up 1; rc_for stack_down 1; out_for stack_down "$STACK_DOWN_LIVE_P4"
mk_manifest 4; cp "$FIX/manifest.json" "$FIX/manifest.keep"
OUT="$(FX_HELD="30051: 9091:" drive "$P4_FRESH"'
eval "fx_$(declare -f sudo)"
sudo() { fx_sudo "$@"; local r=$?; [[ " $* " == *" cleanup "* ]] && cp "'"$FIX"'/manifest.keep" "'"$FIX"'/manifest.json"; return $r; }
up_p4')"
RB="$(rollback_part "$OUT")"; rm -f "$FIX/manifest.keep"
has   "🔴 a fresh rollback's ports are not excused by a manifest it left behind" \
      "rollback INCOMPLETE -- see above. finish it by hand:  ndt down --deep" "$RB"
check "  they are reported as held"  "rollback: still held after the rollback's stages ran: 9091 30051" \
      "$(grep -o 'rollback: still held after.*' <<<"$RB")"
hasnt "  and not as the fabric's"                                    "held by the fabric this run reused" "$RB"

# (b) reuse, and stack.sh down failed for a reason that is not a port: still red, still no --deep.
reset_fix; rc_for stack_up 1; rc_for stack_down 1
out_for stack_down "  🔴 kernel did not stop cleanly: killed by SIGKILL"
OUT="$(FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 drive 'up_p4')"; RB="$(rollback_part "$OUT")"
has   "🔴 a reuse rollback whose stack did not stop cleanly is INCOMPLETE" "rollback INCOMPLETE" "$RB"
hasnt "  and does not send the user to --deep either"                "finish it by hand:  ndt down --deep" "$RB"

# (OVS) a failed 'ndt up ovs' takes the same second reading. up_ovs records `stack` before `fabric`, so
# its stack.sh down runs after the fabric is gone; a port stack.sh names is now read again after the
# stages and reported as held, with its holder, instead of by stack.sh's own text. A stranger that took
# :8080 once Ryu's stack began and still holds it: INCOMPLETE, the holder named, --deep advised.
OVS_STRANGER='ndt_port_open() {
    local e
    for e in ${FX_BLIND:-}; do [[ "$e" == "$1" ]] && return 2; done
    [[ "$1" == 8080 ]] && grep -q "^up ovs" "$FIX/stack.log" || return 1
    # FX_RELEASED: the stranger lets go once stack.sh down has taken its own reading.
    [[ -z "${FX_RELEASED:-}" ]] || ! grep -q "^down" "$FIX/stack.log"
}'
reset_fix; rc_for stack_up 1; rc_for stack_down 1; out_for stack_down "$(down_naming 8080)"; echo "0 14 0" > "$FIX/mn.seq"
OUT="$(FX_HELD="8080:4242" drive "$OVS_STRANGER
up_ovs 4")"; RB="$(rollback_part "$OUT")"
has   "🔴 a stranger on :8080 that stays held makes a failed 'ndt up ovs' rollback INCOMPLETE" "rollback INCOMPLETE" "$RB"
check "  naming that port"  "rollback: still held after the rollback's stages ran: 8080" "$(grep -o 'rollback: still held after.*' <<<"$RB")"
has   "  with its holder"                                            ":8080 is held by" "$RB"
has   "  and the advice is the usual one"                            "finish it by hand:  ndt down --deep" "$RB"

# The behaviour that came with it: a port released between stack.sh's reading and the second one passes.
reset_fix; rc_for stack_up 1; rc_for stack_down 1; out_for stack_down "$(down_naming 8080)"; echo "0 14 0" > "$FIX/mn.seq"
OUT="$(FX_RELEASED=1 FX_HELD="8080:4242" drive "$OVS_STRANGER
up_ovs 4")"; RB="$(rollback_part "$OUT")"
has   "  a port released before the second reading is closed now"   "the port(s) stack.sh down named are closed now: 8080" "$RB"
hasnt "  and does not make the rollback INCOMPLETE"                 "rollback INCOMPLETE" "$RB"

# The manifest is read by an interpreter that ignores the working directory: a json.py there is not imported.
reset_fix; mk_manifest 2; mkdir -p "$FIX/pyshadow"; printf 'raise SystemExit(7)\n' > "$FIX/pyshadow/json.py"
check "🔴 the manifest reader does not import a module from the working directory" "9091 9092 30051 30052 " \
      "$(drive "cd '$FIX/pyshadow' && ndt_manifest_ports" | head -4 | tr '\n' ' ')"
rm -rf "$FIX/pyshadow"

# The rows the exception rests on, read from the table beside the ndt under test.
check "the bmv2 rows are the fabric's: 30051, 30060, 9091, 9100 yes; 8081, 8000, 6343, 30061 no" \
      "30051 30060 9091 9100 " \
      "$(drive 'for p in 30051 30060 9091 9100 8081 8000 6343 30061; do ndt_port_is_bmv2 "$p" && printf "%s " "$p"; done; echo' | head -1)"

# ==========================================================================================
section "31. one lab-changing verb at a time per checkout: a second 'ndt up', 'down' or 'clean' is refused"
# ==========================================================================================
# [Co-developed with claude code -- Adam]
# Two `ndt up p4` 0.5 s apart from one checkout: the second read "no fabric yet", stopped the first one's
# topo session at its [1/3], built its own and adopted the first one's heartbeat, proxy and kernel, while the
# first reported `up. ready`, rc 0, over a lab with no switches. Nothing in ndt said an `ndt up` was running.
# Now `up`, `down` and a standalone `clean` each keep a marker in .test_run/ (up.inflight, down.inflight,
# clean.inflight) and refuse, rc 5, before writing anything, while another live verb's marker is there. The
# marker is checked and written under one short flock (run.lock), never held for the verb: a lock fd would be
# inherited by the kernel and the apps and held for as long as they live.
#
# A marker is LIVE only when its pid exists and its start time (field 22 of /proc/<pid>/stat) is the one it
# recorded; a number that another process now has is stale. The test's own shell is the "other" live process
# (certainly alive, and not the shell `drive` starts), the way section 14 does it.
UM="$FIX/.test_run/up.inflight"; CM="$FIX/.test_run/clean.inflight"; RLK="$FIX/.test_run/run.lock"
ticks31() { local r; r="$(sed 's/^.*) //' "/proc/$1/stat" 2>/dev/null)"; set -- $r; echo "${20}"; }
clr31() { rm -f "$UM" "$CM" "$DM" "$RLK" "$FIX/converted.log" "$FIX/apps.log" "$FIX/ntg.log" "$FIX/seen.up" "$FIX/seen.clean" "$FIX/seen.pid"; }
mk31() {   # mk31 <verb> <file> <pid> <start> <pgid> <phase> -- a marker as a live verb of another process would have left it
    printf 'pid=%s\nat=2026-11-17T18:36:15+0800\nby=other-owner\nstart=%s\npgid=%s\nverb=%s\nargv=ndt %s p4 --app exercises/basic\nphase=%s\n' \
        "$3" "$4" "$5" "$1" "$1" "$6" > "$2"
}
OWN31="$(ticks31 $$)"
nlines31() { grep -c "$@" 2>/dev/null || true; }
VSTUB='verify_p4() { cp "$FIX/.test_run/up.inflight" "$FIX/seen.up"; echo $$ > "$FIX/seen.pid"; return 0; }'
NOFLOCK='command() { if [[ "$1 $2" == "-v flock" ]]; then return 1; fi; builtin command "$@"; }'

# 31a. a live up marker: the second bring-up is refused before it writes or builds anything
seed_found; clr31; BEFORE="$(five_hash)"
mk31 up "$UM" "$$" "$OWN31" 99999999 "[1/3]"
OUT="$(NDT_OWNER="$NOTE_OWNER" drive 'cmd_up up_p4 4')"
check "🔴 31a a live 'ndt up' marker refuses a second 'ndt up p4' with 5"   "5" "$(rc_of_out "$OUT")"
has   "  31a and names what is running"                                   "refusing to build: an 'ndt up' from this checkout is still running" "$OUT"
has   "  31a its pid"                                                     "pid $$ " "$OUT"
has   "  31a its command line"                                            "'ndt up p4 --app exercises/basic'" "$OUT"
has   "  31a its owner"                                                   "by other-owner" "$OUT"
has   "  31a since when"                                                  "since 2026-11-17T18:36:15+0800" "$OUT"
has   "  31a and how far it is"                                           "at [1/3]" "$OUT"
has   "  31a with the line to stop it (TERM, a pid, not a group, here)"    "kill -TERM $$" "$OUT"
hasnt "  31a and no group form when the pid leads no group of its own"    "kill -TERM -- -" "$OUT"
hasnt "  31a and never INT: it is INT-ignored when ndt was started as a background job, and no handler can be set then" "kill -INT" "$OUT"
has   "  31a and what the pid form does with the command ndt is running (the rollback waits for it)" "the pid form lets the command ndt is running finish first" "$OUT"
has   "  31a and that ndt rolls back what it started" "ndt rolls back what it started and releases its marker" "$OUT"
check "🔴 31a sudo.log has no topo-start and no topo-stop"                "0" "$(nlines31 -E 'topo-(start|stop)' "$FIX/sudo.log")"
check "🔴 31a up.target, both knobs, the claim and the host-count knob are byte-identical" "$BEFORE" "$(five_hash)"
check "  31a the running verb's marker is untouched"                       "$$" "$(sed -n 's/^pid=//p' "$UM")"
OUT="$(NDT_OWNER=other-owner drive 'cmd_up up_p4 4')"
check "🔴 31a the same owner is refused too (the measured pair was one owner, twice)" "5" "$(rc_of_out "$OUT")"
mk31 up "$UM" "$$" "$OWN31" "$$" "[2/3]"
OUT="$(NDT_OWNER="$NOTE_OWNER" drive 'cmd_up up_p4 4')"
has   "  31a the group form when the marker's pgid is its pid"            "kill -TERM -- -$$" "$OUT"
hasnt "  31a and the pid form is not printed then"                        "kill -TERM $$" "$OUT"
has   "  31a and that the group form starts the rollback at once"         "the group form also ends the command ndt is running, so the rollback starts at once" "$OUT"
has   "  31a and the phase it reached"                                    "at [2/3]" "$OUT"
OUT="$(NDT_OWNER="$NOTE_OWNER" drive 'cmd_up up_ovs 4')"
check "🔴 31a the OVS plane is refused by the same marker"                "5" "$(rc_of_out "$OUT")"
check "  31a and built nothing"                                           "0" "$(nlines31 -E 'topo-|ovs' "$FIX/sudo.log")"
# before the exercise conversion, which writes .test_run/packages/generated/
OUT="$(NDT_OWNER="$NOTE_OWNER" drive 'app_is_exercise() { return 0; }
app_from_exercise() { echo CONVERTED >> "$FIX/converted.log"; return 5; }
NDT_APP_DIR=/nonexistent/exercise cmd_up up_p4')"
check "🔴 31a the exercise is not converted for a refused bring-up"       "absent" "$([[ -e "$FIX/converted.log" ]] && echo present || echo absent)"
rm -f "$UM"
OUT="$(NDT_OWNER="$NOTE_OWNER" drive 'app_is_exercise() { return 0; }
app_from_exercise() { echo CONVERTED >> "$FIX/converted.log"; return 5; }
NDT_APP_DIR=/nonexistent/exercise cmd_up up_p4')"
check "  31a control: with no marker the conversion is reached"           "present" "$([[ -e "$FIX/converted.log" ]] && echo present || echo absent)"
clr31

# 31b. a stale marker does not refuse, and is removed out loud
reset_fix; rm -f "$UM"
(exit 0) & DEAD31=$!; wait "$DEAD31" 2>/dev/null
mk31 up "$UM" "$DEAD31" 1 "$DEAD31" "[2/3]"
OUT="$(NDT_OWNER="$NOTE_OWNER" drive "$P4_FRESH
cmd_up up_p4 4")"
check "🔴 31b a marker whose pid is gone does not refuse"                 "0" "$(rc_of_out "$OUT")"
has   "  31b it says it removed a stale marker, and whose"                "removing a stale 'ndt up' marker: pid $DEAD31 is gone" "$OUT"
has   "  31b the phase the dead one had reached"                          "it had reached [2/3]" "$OUT"
has   "  31b and that what it started may still be up"                    "what it started may still be up" "$OUT"
check "  31b the old marker is not left behind"                           "absent" "$([[ -e "$UM" ]] && echo present || echo absent)"
reset_fix; rm -f "$UM"
mk31 up "$UM" "$$" "$(( OWN31 + 1 ))" "$$" "[2/3]"
OUT="$(NDT_OWNER="$NOTE_OWNER" drive "$P4_FRESH
cmd_up up_p4 4")"
check "🔴 31b a LIVE pid with another start time is a recycled number: not refused" "0" "$(rc_of_out "$OUT")"
has   "  31b and says so"                                                 "is another process now" "$OUT"
reset_fix; rm -f "$UM"
printf 'pid=abc\nat=x\nby=y\n' > "$UM"
OUT="$(NDT_OWNER="$NOTE_OWNER" drive "$P4_FRESH
cmd_up up_p4 4")"
check "  31b a marker with no usable pid is stale too"                    "0" "$(rc_of_out "$OUT")"
has   "  31b and says what was wrong with it"                             "it names no usable pid" "$OUT"
reset_fix; rm -f "$UM" "$CM"
mk31 clean "$CM" "$$" "$(( OWN31 + 1 ))" "$$" "start"
OUT="$(NDT_OWNER="$NOTE_OWNER" drive "$P4_FRESH
cmd_up up_p4 4")"
check "  31b a stale clean marker does not refuse a bring-up"             "0" "$(rc_of_out "$OUT")"
has   "  31b it is removed out loud as well"                              "removing a stale 'ndt clean' marker" "$OUT"
check "🔴 31b and it is gone (a bring-up does not write a clean marker over it)" "absent" "$([[ -e "$CM" ]] && echo present || echo absent)"
clr31

# 31c. 'ndt down' and a standalone 'ndt clean' refuse beside a live up marker; clean inside down does not
reset_fix; clr31
mk31 up "$UM" "$$" "$OWN31" "$$" "[2/3]"
OUT="$(drive 'cmd_down')"
check "🔴 31c 'ndt down' beside a live 'ndt up' is refused with 5"        "5" "$(rc_of_out "$OUT")"
has   "  31c naming the bring-up"                                         "refusing to tear down: an 'ndt up' from this checkout is still running" "$OUT"
check "  31c no stack.sh teardown ran"                                    "absent" "$(grep -qF down "$FIX/stack.log" && echo present || echo absent)"
check "  31c and no sweep"                                                "absent" "$(grep -qF cleanup "$FIX/sudo.log" && echo present || echo absent)"
check "  31c the bring-up's marker is untouched"                          "$$" "$(sed -n 's/^pid=//p' "$UM")"
check "  31c and no teardown marker was written"                          "absent" "$([[ -e "$DM" ]] && echo present || echo absent)"
OUT="$(drive 'cmd_clean')"
check "🔴 31c a standalone 'ndt clean' beside a live 'ndt up' is refused with 5" "5" "$(rc_of_out "$OUT")"
has   "  31c naming the bring-up"                                         "refusing to clean: an 'ndt up' from this checkout is still running" "$OUT"
check "  31c and it took no marker of its own"                            "absent" "$([[ -e "$CM" ]] && echo present || echo absent)"
rm -f "$UM"
mk31 clean "$CM" "$$" "$OWN31" "$$" "start"
OUT="$(drive 'cmd_down')"
check "🔴 31c 'ndt down' beside a live 'ndt clean' is refused with 5"     "5" "$(rc_of_out "$OUT")"
has   "  31c naming the clean"                                            "an 'ndt clean' from this checkout is still running" "$OUT"
OUT="$(drive "$P4_FRESH
cmd_up up_p4 4")"
check "🔴 31c 'ndt up' beside a live 'ndt clean' is refused with 5"       "5" "$(rc_of_out "$OUT")"
has   "  31c over a clean the kill line promises no rollback (a clean starts nothing)" "the pid form leaves that to finish on its own" "$OUT"
hasnt "  31c and does not say it rolls anything back"                      "rolls back what it started" "$OUT"
OUT="$(drive 'cmd_clean')"
check "  31c and so is a second 'ndt clean'"                              "5" "$(rc_of_out "$OUT")"
rm -f "$CM"
mk31 down "$DM" "$$" "$OWN31" "$$" "[1/3]"
OUT="$(drive "$P4_FRESH
cmd_up up_p4 4")"
check "  31c 'ndt up' beside a live 'ndt down' is refused with 5 (the older marker is read the same way)" "5" "$(rc_of_out "$OUT")"
has   "  31c in the words the teardown refusal always had"                "refusing to build: an 'ndt down' from this checkout is still running" "$OUT"
check "🔴 31c the refusal ends at why P4 could not see it"              "yes" "$(grep -qE 'so on P4 nothing could see it\.$' <<<"$OUT" && echo yes || echo no)"
hasnt "  31c with no internal label"                                    "(H3)" "$OUT"
# A new label or date of the same kind, on the refusal's last line only: an earlier line of the
# same refusal names a measurement by its date, and that one belongs there.
REFUSAL_END="$(grep -F 'so on P4 nothing could see it' <<<"$OUT" | tail -1)"
check "  31c the refusal's last line is found"                          "yes" "$([[ -n "$REFUSAL_END" ]] && echo yes || echo no)"
check "🔴 31c and it carries no label or date of another form"          "no" \
      "$(grep -qE '\((H|C)[0-9]|[0-9]{2}-[0-9]{2}' <<<"$REFUSAL_END" && echo yes || echo no)"
rm -f "$DM"
# re-entrancy: `ndt down` ends by calling cmd_clean, under its own marker, and that clean takes none of its own
# [Co-developed with claude code -- Adam] The probe is bmv2_count, the first reading cmd_clean takes once it is past its
# refusals and its marker decision, on every path these cells drive (the app knob's clear is not: a standalone clean
# reaches it only when there is a knob, and since 2026-12-14 the clean inside `ndt down` only when it takes no marker).
# Outside a clean (wait_reaped, the teardown's subject) no clean.inflight exists, so nothing is recorded.
PROBE31='bmv2_count() { [[ -e "$FIX/.test_run/clean.inflight" ]] && echo CLEANMARKER >> "$FIX/seen.clean"; echo 0; }'
reset_fix; clr31
OUT="$(drive "$PROBE31
cmd_down")"
check "🔴 31c 'ndt down' runs its own verify clean (not refused by itself)" "absent" "$(grep -qF 'refusing to' <<<"$OUT" && echo present || echo absent)"
check "  31c and the teardown runs to its end (0 or 3, never a refusal)"  "yes" "$([[ "$(rc_of_out "$OUT")" =~ ^[03]$ ]] && echo yes || echo no)"
check "🔴 31c the clean inside it takes no marker of its own"             "absent" "$([[ -e "$FIX/seen.clean" ]] && echo present || echo absent)"
OUT="$(drive "$PROBE31
cmd_clean")"
check "  31c control: a standalone clean does take one while it runs"     "present" "$([[ -e "$FIX/seen.clean" ]] && echo present || echo absent)"
check "  31c and releases it"                                             "absent" "$([[ -e "$CM" ]] && echo present || echo absent)"
clr31

# 31d. the marker is there DURING the verb and gone after every way out
reset_fix; clr31
AFTER31='RCX=$?; echo "MARKER_AFTER=$([[ -e "$FIX/.test_run/up.inflight" ]] && echo present || echo absent)"; (exit $RCX)'
OUT="$(NDT_OWNER="$NOTE_OWNER" NDT_RUN_ARGV='ndt up p4 4' drive "$P4_FRESH
$VSTUB
cmd_up up_p4 4
$AFTER31")"
check "31d a bring-up that completes is rc 0"                            "0" "$(rc_of_out "$OUT")"
check "🔴 31d the marker named this process while it ran (pid)"           "$(cat "$FIX/seen.pid" 2>/dev/null)" "$(sed -n 's/^pid=//p' "$FIX/seen.up" 2>/dev/null)"
check "  31d the owner it was started by"                                 "$NOTE_OWNER" "$(sed -n 's/^by=//p' "$FIX/seen.up" 2>/dev/null)"
check "🔴 31d and its start time was recorded (the pid-reuse guard)"      "yes" "$([[ "$(sed -n 's/^start=//p' "$FIX/seen.up" 2>/dev/null)" =~ ^[0-9]+$ ]] && echo yes || echo no)"
check "  31d and the verb and the command line"                          "up|ndt up p4 4" "$(sed -n 's/^verb=//p' "$FIX/seen.up" 2>/dev/null)|$(sed -n 's/^argv=//p' "$FIX/seen.up" 2>/dev/null)"
check "🔴 31d the phase is rewritten at each step: [1/3] at topo-start, [2/3] at stack.sh, [3/3] at verify" \
      "[1/3]|[2/3]|[3/3]" "$(head -1 "$FIX/topo.phases" 2>/dev/null)|$(head -1 "$FIX/stack.phases" 2>/dev/null)|$(sed -n 's/^phase=//p' "$FIX/seen.up" 2>/dev/null)"
has   "🔴 31d after rc 0 the marker is gone as soon as the verb returns"   "MARKER_AFTER=absent" "$OUT"
check "  31d and when the shell ends"                                     "absent" "$([[ -e "$UM" ]] && echo present || echo absent)"
reset_fix; clr31; rc_for stack_up 1
OUT="$(NDT_OWNER="$NOTE_OWNER" drive "$P4_FRESH
cmd_up up_p4 4
$AFTER31")"
check "31d a bring-up that fails and rolls back is rc 1"                 "1" "$(rc_of_out "$OUT")"
has   "🔴 31d after rc 1 (the rollback path) the marker is gone as soon as the verb returns" "MARKER_AFTER=absent" "$OUT"
reset_fix; clr31
OUT="$(drive "preflight() { return 5; }
cmd_up up_p4 4
$AFTER31")"
check "31d a bring-up refused by its own guards is rc 5"                 "5" "$(rc_of_out "$OUT")"
has   "🔴 31d after rc 5 (the refusal path) the marker is gone as soon as the verb returns" "MARKER_AFTER=absent" "$OUT"
reset_fix; clr31
OUT="$(drive "preflight() { return 5; }
cmd_up up_ovs 4
$AFTER31")"
has   "  31d the OVS plane too"                                          "MARKER_AFTER=absent" "$OUT"
# a path that leaves the shell instead of returning: the EXIT trap releases it
reset_fix; clr31
OUT="$(drive 'preflight() { exit 3; }
cmd_up up_p4 4')"
check "  31d a bring-up that exits the shell does not return an rc"       "" "$(rc_of_out "$OUT")"
check "🔴 31d the marker is still gone: the EXIT trap released it"        "absent" "$([[ -e "$UM" ]] && echo present || echo absent)"
OUT="$(drive 'cmd_clean >/dev/null; echo "TRAP=[$(trap -p EXIT)]"')"
has   "  31d a clean leaves no exit trap of its own behind"               "TRAP=[]" "$OUT"

# 31e. the check and the write are one step under the lock: a held lock is a refusal, not an overlap
reset_fix; clr31
mkdir -p "$FIX/.test_run"; rm -f "$FIX/lock31.sync" "$FIX/lock31.go"; mkfifo "$FIX/lock31.sync" "$FIX/lock31.go"
exec 7<>"$FIX/lock31.sync"
setsid bash -c 'exec 8>>"$1"; flock -w 20 8 || exit 3; exec 7<>"$2"; echo locked >&7; exec 6<>"$3"; read -r -t 60 -u 6 _' _ "$RLK" "$FIX/lock31.sync" "$FIX/lock31.go" &
HELD31=$!
read -r -t 20 -u 7 SYNC31
check "  31e the helper holds run.lock"                                  "locked" "${SYNC31:-}"
OUT="$(NDT_OWNER="$NOTE_OWNER" NDT_RUN_LOCK_WAIT=1 drive "$P4_FRESH
cmd_up up_p4 4")"
check "🔴 31e a bring-up that cannot get the lock is refused with 5"     "5" "$(rc_of_out "$OUT")"
has   "  31e and says it gave up waiting"                                "gave up waiting 1s" "$OUT"
check "🔴 31e it built nothing"                                          "0" "$(nlines31 -E 'topo-(start|stop)' "$FIX/sudo.log")"
check "  31e and wrote no marker"                                        "absent" "$([[ -e "$UM" ]] && echo present || echo absent)"
OUT="$(NDT_RUN_LOCK_WAIT=1 drive 'cmd_down')"
check "🔴 31e the teardown's check-then-write is under the same lock"     "5" "$(rc_of_out "$OUT")"
has   "  31e it gave up waiting too"                                      "gave up waiting 1s" "$OUT"
check "  31e and ran no teardown"                                         "absent" "$(grep -qF down "$FIX/stack.log" && echo present || echo absent)"
# a standalone clean does not remove a stale teardown marker itself: only the lock holder does
(exit 0) & DEAD31E=$!; wait "$DEAD31E" 2>/dev/null
printf 'pid=%s\nat=x\n' "$DEAD31E" > "$DM"
OUT="$(NDT_RUN_LOCK_WAIT=1 drive 'cmd_clean')"
check "  31e a standalone clean that cannot get the lock is refused with 5" "5" "$(rc_of_out "$OUT")"
check "🔴 31e and it left the stale teardown marker for a lock holder"      "present" "$([[ -e "$DM" ]] && echo present || echo absent)"
rm -f "$DM"
exec 5<>"$FIX/lock31.go"; echo go >&5; exec 5>&-
wait "$HELD31" 2>/dev/null; exec 7>&-
OUT="$(NDT_OWNER="$NOTE_OWNER" drive "$P4_FRESH
cmd_up up_p4 4")"
check "  31e control: with the lock released the same bring-up runs"     "0" "$(rc_of_out "$OUT")"
rm -f "$FIX/lock31.sync" "$FIX/lock31.go"; clr31

# 31f. two real processes, as measured: the second `ndt up` arrives while the first is at topo-start
reset_fix; clr31
mkfifo "$FIX/topo31.sync" "$FIX/topo31.go"
exec 7<>"$FIX/topo31.sync"; exec 5<>"$FIX/topo31.go"
setsid bash -c "source '$NDT' >/dev/null 2>&1
$STUBS
$P4_FRESH
FX_BLOCK_TOPO_START='$FIX/topo31.go' FX_TOPO_SYNC='$FIX/topo31.sync' NDT_OWNER=first-owner cmd_up up_p4 4
echo \"RC=\$?\"" > "$FIX/A31.out" 2>&1 &
A31=$!
read -r -t 20 -u 7 SYNC31
check "  31f the first bring-up is at topo-start"                        "A at topo-start" "${SYNC31:-}"
check "  31f and holds its marker, under its own pid"                    "$A31" "$(sed -n 's/^pid=//p' "$UM" 2>/dev/null)"
OUT="$(NDT_OWNER=second-owner drive "$P4_FRESH
cmd_up up_p4 4")"
check "🔴 31f the second bring-up is refused with 5"                      "5" "$(rc_of_out "$OUT")"
has   "🔴 31f naming the first one's pid"                                "pid $A31 " "$OUT"
has   "  31f and its owner"                                              "by first-owner" "$OUT"
check "🔴 31f sudo.log holds exactly one topo-start"                     "1" "$(nlines31 ' topo-start' "$FIX/sudo.log")"
check "🔴 31f and no topo-stop (the first one's session was not stopped)" "0" "$(nlines31 ' topo-stop' "$FIX/sudo.log")"
echo go >&5
wait "$A31" 2>/dev/null; exec 7>&- 5>&-
check "🔴 31f the first bring-up then finishes with rc 0"                 "RC=0" "$(grep -a '^RC=' "$FIX/A31.out" | tail -1)"
check "  31f and its marker is gone"                                     "absent" "$([[ -e "$UM" ]] && echo present || echo absent)"
rm -f "$FIX/topo31.sync" "$FIX/topo31.go" "$FIX/A31.out"; clr31

# 31g. NDT_RUN_WAIT: opt-in, bounded; the default is to refuse at once
reset_fix; clr31
mk31 up "$UM" "$$" "$OWN31" "$$" "[2/3]"
OUT="$(NDT_RUN_WAIT=2 drive "$P4_FRESH
cmd_up up_p4 4")"
check "  31g with NDT_RUN_WAIT a marker that stays is still a refusal"    "5" "$(rc_of_out "$OUT")"
has   "  31g after one line saying it is waiting, and for how long"       "waiting up to 2s" "$OUT"
check "  31g the refusal itself is printed once, at the end"              "1" "$(grep -c 'is still running' <<<"$OUT")"
OUT="$(drive "$P4_FRESH
cmd_up up_p4 4")"
hasnt "  31g by default there is no waiting"                              "waiting up to" "$OUT"
# the marker is released while the second caller waits: the wait ends in success
rm -f "$UM"
mk31 up "$UM" "$$" "$OWN31" "$$" "[2/3]"
OUT="$(NDT_RUN_WAIT=3 drive "$P4_FRESH
sleep() { rm -f \"\$FIX/.test_run/up.inflight\"; }
cmd_up up_p4 4")"
check "  31g a marker that goes away during the wait lets the bring-up run" "0" "$(rc_of_out "$OUT")"
# the teardown waits too: the same helper
reset_fix; clr31
mk31 up "$UM" "$$" "$OWN31" "$$" "[2/3]"
OUT="$(NDT_RUN_WAIT=2 drive 'cmd_down')"
check "🔴 31g 'ndt down' beside a live up marker is still refused with 5 after the wait" "5" "$(rc_of_out "$OUT")"
has   "🔴 31g and it waited: the one line says for how long"               "waiting up to 2s" "$OUT"
check "  31g the refusal is printed once, at the end"                     "1" "$(grep -c 'is still running' <<<"$OUT")"
check "  31g and no teardown ran"                                          "absent" "$(grep -qF down "$FIX/stack.log" && echo present || echo absent)"
OUT="$(drive 'cmd_down')"
hasnt "  31g by default 'ndt down' does not wait"                         "waiting up to" "$OUT"
rm -f "$UM"; mk31 down "$DM" "$$" "$OWN31" "$$" "[1/3]"
OUT="$(NDT_RUN_WAIT=2 drive 'cmd_down')"
check "  31g a second 'ndt down' waits for the first as well"             "5" "$(rc_of_out "$OUT")"
has   "  31g with the same one line"                                      "waiting up to 2s" "$OUT"
check "  31g and one refusal"                                             "1" "$(grep -c 'is still running' <<<"$OUT")"
rm -f "$DM"; mk31 down "$DM" "$$" "$OWN31" "$$" "[1/3]"
OUT="$(NDT_RUN_WAIT=3 drive 'sleep() { rm -f "$FIX/.test_run/down.inflight"; }
cmd_down')"
check "  31g a teardown marker that goes away during the wait lets 'ndt down' run" "yes" "$([[ "$(rc_of_out "$OUT")" =~ ^[03]$ ]] && echo yes || echo no)"
# a standalone clean beside a running teardown waits as well (its own older check used to answer at once)
rm -f "$DM"; mk31 down "$DM" "$$" "$OWN31" "$$" "[1/3]"
OUT="$(NDT_RUN_WAIT=2 drive 'cmd_clean')"
check "🔴 31g a standalone 'ndt clean' beside a live teardown is still refused with 5 after the wait" "5" "$(rc_of_out "$OUT")"
has   "🔴 31g and it waited, as the help says"                            "waiting up to 2s" "$OUT"
check "  31g a clean waiting for a teardown prints one refusal"                                             "1" "$(grep -c 'is still running' <<<"$OUT")"
OUT="$(drive 'cmd_clean')"
hasnt "  31g by default it does not wait"                                 "waiting up to" "$OUT"
check "  31g and is refused at once"                                      "5" "$(rc_of_out "$OUT")"
# the teardown's own verify-clean is not a verb to wait for: on a free lab a down with a wait does not stall
rm -f "$DM"
OUT="$(NDT_RUN_WAIT=2 drive 'cmd_down')"
hasnt "🔴 31g 'ndt down' with NDT_RUN_WAIT does not wait for its own verify clean" "waiting up to" "$OUT"
check "  31g and it runs to its end"                                       "yes" "$([[ "$(rc_of_out "$OUT")" =~ ^[03]$ ]] && echo yes || echo no)"
rm -f "$DM"; mk31 down "$DM" "$$" "$OWN31" "$$" "[1/3]"
OUT="$(NDT_RUN_WAIT=3 drive 'sleep() { rm -f "$FIX/.test_run/down.inflight"; }
cmd_clean')"
check "  31g a teardown that ends during the wait lets the clean run"      "yes" "$([[ "$(rc_of_out "$OUT")" =~ ^[03]$ ]] && echo yes || echo no)"
# a value with a leading zero is a number of seconds, not an octal error that removes the bound
drive_to() { local t="$1"; shift; timeout "$t" bash -c "source '$NDT' >/dev/null 2>&1
$STUBS
$1
echo \"RC=\$?\"" 2>&1; }
rm -f "$DM"; mk31 up "$UM" "$$" "$OWN31" "$$" "[2/3]"
OUT="$(NDT_RUN_WAIT=08 drive_to 15 'cmd_down')"
check "🔴 31g NDT_RUN_WAIT=08 beside a live bring-up ends: refused with 5"  "5" "$(rc_of_out "$OUT")"
check "  31g after one refusal"                                           "1" "$(grep -c 'is still running' <<<"$OUT")"
hasnt "  31g and no bash error text"                                      "too great" "$OUT"
has   "  31g the wait is eight seconds"                                   "waiting up to 8s" "$OUT"
rm -f "$UM"; mk31 down "$DM" "$$" "$OWN31" "$$" "[1/3]"
OUT="$(NDT_RUN_WAIT=08 drive_to 15 'cmd_clean')"
check "🔴 31g and beside a live teardown (clean)"                          "5" "$(rc_of_out "$OUT")"
hasnt "  31g with no bash error text either"                              "too great" "$OUT"
clr31

# 31h. without flock the verb still runs, and says its marker is unprotected
reset_fix; clr31
OUT="$(NDT_OWNER="$NOTE_OWNER" drive "$P4_FRESH
$NOFLOCK
cmd_up up_p4 4")"
check "  31h a missing flock does not stop the bring-up"                  "0" "$(rc_of_out "$OUT")"
has   "🔴 31h but it is said, loudly"                                    "flock is not on PATH" "$OUT"
has   "  31h and what that costs"                                        "WITHOUT a lock" "$OUT"

# 31i. what only looks: an app start and the NTG edit are refused under a live up or down marker, rc 1
reset_fix; clr31
APPSTUB='app_start() { echo "START $1" >> "$FIX/apps.log"; }'
NTGSTUB='ntg_config() { echo "ntg_config $*" >> "$FIX/ntg.log"; NTG_ST=ok; NTG_MODE=cli; NTG_CONF=x; NTG_HOST=y; return 0; }
lab_ntg_dir() { echo "$FIX/ntg"; LAB_NTG_DIR_SOURCE=fixture; }'
mk31 up "$UM" "$$" "$OWN31" "$$" "[2/3]"
OUT="$(drive "$APPSTUB
cmd_apps energy")"
check "🔴 31i 'ndt apps <name>' under a live bring-up is refused with 1"  "1" "$(rc_of_out "$OUT")"
has   "  31i it says why"                                                "refusing to start an app: an 'ndt up' from this checkout is still running" "$OUT"
check "🔴 31i and started nothing"                                       "absent" "$([[ -e "$FIX/apps.log" ]] && echo present || echo absent)"
check "  31i and wrote no marker of its own"                             "up" "$(ls "$FIX/.test_run" | sed -n 's/\.inflight$//p' | tr '\n' ' ' | sed 's/ $//')"
OUT="$(drive "$NTGSTUB
cmd_ntg cli")"
check "🔴 31i 'ndt ntg cli' under a live bring-up is refused with 1"     "1" "$(rc_of_out "$OUT")"
check "🔴 31i and read nothing, let alone edited it"                     "absent" "$([[ -e "$FIX/ntg.log" ]] && echo present || echo absent)"
OUT="$(drive "$NTGSTUB
cmd_ntg")"
check "  31i showing NTG's mode is not held back"                        "present" "$([[ -e "$FIX/ntg.log" ]] && echo present || echo absent)"
rm -f "$UM" "$FIX/apps.log" "$FIX/ntg.log"
mk31 down "$DM" "$$" "$OWN31" "$$" "[1/3]"
OUT="$(drive "$APPSTUB
cmd_apps energy")"
check "🔴 31i 'ndt apps <name>' under a live teardown is refused with 1" "1" "$(rc_of_out "$OUT")"
has   "  31i in the teardown's own words first"                          "refusing to start an app: an 'ndt down' from this checkout is still running" "$OUT"
rm -f "$DM"
OUT="$(drive "$APPSTUB
cmd_apps energy")"
check "  31i control: with no marker the app is started"                 "START energy" "$(cat "$FIX/apps.log" 2>/dev/null)"
rm -f "$FIX/ntg.log"
OUT="$(drive "$NTGSTUB
cmd_ntg cli")"
check "  31i and with none the NTG edit is reached"                      "present" "$([[ -e "$FIX/ntg.log" ]] && echo present || echo absent)"
mk31 up "$UM" "$$" "$OWN31" "$$" "[2/3]"
OUT="$(drive 'apps_status() { echo STATUS; }
cmd_apps status')"
has   "  31i listing apps is not held back either"                       "STATUS" "$OUT"
# the verbs that only look do not wait, and do not say they would
rm -f "$FIX/apps.log" "$FIX/ntg.log"
OUT="$(NDT_RUN_WAIT=2 drive "$APPSTUB
cmd_apps energy")"
check "  31i 'ndt apps <name>' is refused with 1 whatever NDT_RUN_WAIT says" "1" "$(rc_of_out "$OUT")"
hasnt "🔴 31i the apps refusal does not offer NDT_RUN_WAIT"                 "NDT_RUN_WAIT" "$OUT"
hasnt "  31i nor does it wait"                                            "waiting up to" "$OUT"
OUT="$(NDT_RUN_WAIT=2 drive "$NTGSTUB
cmd_ntg cli")"
check "  31i 'ndt ntg cli' is refused with 1 whatever NDT_RUN_WAIT says"  "1" "$(rc_of_out "$OUT")"
hasnt "🔴 31i the ntg refusal does not offer NDT_RUN_WAIT"                 "NDT_RUN_WAIT" "$OUT"
OUT="$(drive 'cmd_down')"
has   "  31i control: 'ndt down' under the same marker does offer it"      "NDT_RUN_WAIT" "$OUT"
rm -f "$UM"
# a check-only verb reads a stale teardown marker and leaves it: only a lock holder removes one
(exit 0) & D31=$!; wait "$D31" 2>/dev/null
printf 'pid=%s\nat=x\n' "$D31" > "$DM"
OUT="$(drive "$APPSTUB
cmd_apps energy")"
check "🔴 31i 'ndt apps <name>' leaves a stale teardown marker where it was"  "present" "$([[ -e "$DM" ]] && echo present || echo absent)"
hasnt "  31i without saying it removed one"                              "removing a stale teardown marker" "$OUT"
check "  31i and the stale marker does not refuse the start"             "START energy" "$(cat "$FIX/apps.log" 2>/dev/null)"
rm -f "$FIX/ntg.log"
OUT="$(drive "$NTGSTUB
cmd_ntg cli")"
check "🔴 31i 'ndt ntg cli' leaves it too"                               "present" "$([[ -e "$DM" ]] && echo present || echo absent)"
check "  31i and is not refused by it"                                    "present" "$([[ -e "$FIX/ntg.log" ]] && echo present || echo absent)"
OUT="$(drive "$P4_FRESH
cmd_up up_p4 4")"
has   "  31i control: a verb that holds the lock does remove it, out loud" "removing a stale teardown marker" "$OUT"
check "  31i and builds"                                                   "0" "$(rc_of_out "$OUT")"
# the two switches are the verbs' own, per call: a value exported by the caller changes nothing
rm -f "$DM" "$FIX/apps.log"; printf 'pid=%s\nat=x\n' "$D31" > "$DM"
OUT="$(RUN_REMOVE_STALE=1 drive "$APPSTUB
cmd_apps energy")"
check "🔴 31i an exported RUN_REMOVE_STALE does not let 'ndt apps' remove a stale teardown marker" "present" "$([[ -e "$DM" ]] && echo present || echo absent)"
rm -f "$DM"; mk31 up "$UM" "$$" "$OWN31" "$$" "[2/3]"
OUT="$(RUN_QUIET=1 drive "$APPSTUB
cmd_apps energy")"
has   "🔴 31i an exported RUN_QUIET does not silence the refusal"          "refusing to start an app" "$OUT"
rm -f "$UM"
# a down.inflight that is not a regular file is nobody's marker, and reading it must not block
rm -f "$DM" "$FIX/apps.log"; mkfifo "$DM"
OUT="$(drive_to 10 "$APPSTUB
cmd_apps energy")"
check "🔴 31i a FIFO at down.inflight does not hang 'ndt apps'"            "RC=0" "$(grep -a '^RC=' <<<"$OUT")"
check "  31i and the app is started"                                      "START energy" "$(cat "$FIX/apps.log" 2>/dev/null)"
rm -f "$DM"
clr31

# 31j. the teardown's marker carries the same fields, and its phase moves
reset_fix; clr31
OUT="$(NDT_OWNER="$NOTE_OWNER" drive 'mark_teardown_start >/dev/null; run_phase down "[2/3]"; cat "$(down_marker)"; mark_teardown_end')"
has   "  31j the teardown marker names its pid"                          "pid=" "$OUT"
has   "  31j its verb"                                                   "verb=down" "$OUT"
has   "  31j its owner"                                                  "by=$NOTE_OWNER" "$OUT"
has   "  31j a start time"                                               "start=" "$OUT"
has   "🔴 31j and the phase moved"                                        "phase=[2/3]" "$OUT"
check "  31j gone at the end"                                            "absent" "$([[ -e "$DM" ]] && echo present || echo absent)"
OUT="$(drive 'run_release up; run_release clean; echo OK')"
has   "  31j releasing a marker that is not there is a no-op"            "OK" "$OUT"
mk31 up "$UM" "$$" "$OWN31" "$$" "[1/3]"
OUT="$(drive 'run_release up; run_phase up "[3/3]"; echo OK')"
check "🔴 31j a process that does not own a marker neither removes it nor moves its phase" "$$|[1/3]" "$(sed -n 's/^pid=//p' "$UM")|$(sed -n 's/^phase=//p' "$UM")"
clr31
# a subshell of the owner shares $$ and must not take its parent's marker with it
reset_fix; clr31
OUT="$(drive 'run_take up "ndt up x" && ( run_release up ) ; [[ -e "$FIX/.test_run/up.inflight" ]] && echo STILL; run_release up; [[ -e "$FIX/.test_run/up.inflight" ]] || echo GONE')"
has   "🔴 31j a subshell copy of the owner does not remove the owner's marker"  "STILL" "$OUT"
has   "  31j the owner does"                                              "GONE" "$OUT"
clr31

# 31k. a topo session that was not there when the bring-up decided to build is not the bring-up's to stop
# [Co-developed with claude code -- Adam]
# A hand-run `sudo ndtwin-lab topo-start` and an `ndt up` of another checkout are not seen by this checkout's marker. The reuse
# decision reads the session once; `[1/3]` reads it again before it may replace one. topo.seq is what successive readings answer
# (seq_read: the last value repeats): 1 no session, 0 a session, 2 could not tell.
TOPOSEQ31='topo_session() { local v; v="$(seq_read "$FIX/topo.seq" 1)"; return "$v"; }'
X31=""   # extra shell code for a cell (a wrapper of a function of ndt), run after ndt is sourced
up31k() { NDT_OWNER="$NOTE_OWNER" drive "$P4_FRESH
$TOPOSEQ31
$X31
cmd_up up_p4 4"; }
# What a cell reads off the three lines a refusal over a foreign session prints: what the record held at the moment they were printed.
PROBE31='eval "orig_$(declare -f up_foreign_session_lines)"
up_foreign_session_lines() { echo "PROBE started=[${UP_STARTED[*]:-}] foreign=$UP_FOREIGN_SESSION"; orig_up_foreign_session_lines; }'
# A put-back of the claim note that fails once topo-start has been asked for (the refusals that follow it have a note to put back).
FAILNOTE31='eval "orig_$(declare -f claim_rewrite)"
claim_rewrite() { grep -q " topo-start" "$FIX/sudo.log" && return 1; orig_claim_rewrite "$@"; }'
UNF31="$FIX/.test_run/up.unfinished"
seed_found; clr31; BEFORE="$(five_hash)"; printf '1 0\n' > "$FIX/topo.seq"
OUT="$(up31k)"
check "🔴 31k a session that appeared after the decision to build refuses the bring-up with 5" "5" "$(rc_of_out "$OUT")"
has   "  31k and says what it saw"                                       "a topo session is running that this bring-up did not see when it decided to build" "$OUT"
has   "  31k and that it is not this run's to stop"                       "it is not this run's to stop" "$OUT"
has   "  31k and that ndt status shows a session is there, with no owner"  "'ndt status' shows that a session is there (it names no owner)" "$OUT"
has   "  31k and how to end it where it was started"                       "'sudo ndtwin-lab topo-stop' for one started by hand" "$OUT"
check "🔴 31k no topo-stop"                                                "0" "$(nlines31 ' topo-stop' "$FIX/sudo.log")"
check "🔴 31k no topo-start"                                               "0" "$(nlines31 ' topo-start' "$FIX/sudo.log")"
check "🔴 31k no heartbeat stop"                                           "0" "$(nlines31 'heartbeat' "$FIX/sudo.log")"
check "  31k and the stack was not touched"                                "0" "$(nlines31 . "$FIX/stack.log")"
hasnt "  31k nothing was started, so there is no rollback to report"       "this bring-up started" "$OUT"
hasnt "  31k and it does not call itself a rollback"                       "rolled back" "$OUT"
has   "  31k up.target is put back, and it says so"                        ".test_run/up.target put back to what it was" "$OUT"
check "🔴 31k up.target, both knobs, the claim and the host-count knob are byte-identical" "$BEFORE" "$(five_hash)"
check "🔴 31k the run marker is released"                                  "absent" "$([[ -e "$UM" ]] && echo present || echo absent)"
check "🔴 31k and no unfinished record is left (nothing was started)"      "absent" "$([[ -e "$UNF31" ]] && echo present || echo absent)"
# the control: a session the decision saw (a fabric of another size) is still replaced
seed_found; clr31; printf '0\n' > "$FIX/topo.seq"
OUT="$(up31k)"
check "31k control: a session the decision saw does not refuse the bring-up" "0" "$(rc_of_out "$OUT")"
check "🔴 31k control: it is stopped, once"                                "1" "$(nlines31 ' topo-stop' "$FIX/sudo.log")"
check "  31k control: and the new fabric is started"                       "1" "$(nlines31 ' topo-start' "$FIX/sudo.log")"
has   "  31k control: the line says so"                                    "stopping the existing topo session" "$OUT"
hasnt "  31k control: and nothing refuses"                                 "did not see when it decided to build" "$OUT"
# the control: no session at either reading, the fabric is built and nothing is stopped
seed_found; clr31; printf '1\n' > "$FIX/topo.seq"
OUT="$(up31k)"
check "31k control: no session at either reading builds"                   "0" "$(rc_of_out "$OUT")"
check "  31k control: with a topo-start"                                   "1" "$(nlines31 ' topo-start' "$FIX/sudo.log")"
check "  31k control: and no topo-stop"                                    "0" "$(nlines31 ' topo-stop' "$FIX/sudo.log")"
# a decision that could not tell saw no session: one that is there at [1/3] is refused the same way
seed_found; clr31; BEFORE="$(five_hash)"; printf '2 0\n' > "$FIX/topo.seq"
OUT="$(up31k)"
check "🔴 31k a decision that could not tell, then a session at [1/3]: refused with 5" "5" "$(rc_of_out "$OUT")"
has   "  31k with the same line"                                           "did not see when it decided to build" "$OUT"
check "🔴 31k and no topo-stop"                                            "0" "$(nlines31 ' topo-stop' "$FIX/sudo.log")"
check "  31k and the files are as they were"                               "$BEFORE" "$(five_hash)"
seed_found; clr31; printf '2 1\n' > "$FIX/topo.seq"
OUT="$(up31k)"
check "31k control: a decision that could not tell, then no session: builds" "0" "$(rc_of_out "$OUT")"
check "  31k control: with no topo-stop"                                   "0" "$(nlines31 ' topo-stop' "$FIX/sudo.log")"
# a session the decision saw, gone by [1/3]: nothing is there to stop, and the fabric is built
seed_found; clr31; printf '0 1\n' > "$FIX/topo.seq"
OUT="$(up31k)"
check "31k control: a session the decision saw and [1/3] did not: builds"   "0" "$(rc_of_out "$OUT")"
check "🔴 31k control: with no topo-stop"                                  "0" "$(nlines31 ' topo-stop' "$FIX/sudo.log")"
check "  31k control: and a topo-start"                                    "1" "$(nlines31 ' topo-start' "$FIX/sudo.log")"
# a decision that could not read the lab does not reuse a fabric, even when the counts match
seed_found; clr31; printf '2 0\n' > "$FIX/topo.seq"
OUT="$(NDT_OWNER="$NOTE_OWNER" FX_BMV2=10 FX_FABRIC_HOSTS=4 drive "$TOPOSEQ31
cmd_up up_p4 4")"
hasnt "🔴 31k a decision that could not read the lab does not reuse the fabric whose counts match" "reusing" "$OUT"
check "  31k it is refused instead (a session at [1/3] it did not see)"    "5" "$(rc_of_out "$OUT")"
check "  31k and nothing was stopped"                                       "0" "$(nlines31 ' topo-stop' "$FIX/sudo.log")"
# the orphan sweep before [1/3] runs, and the refusal comes after it
seed_found; clr31; printf '1 1 1 0\n' > "$FIX/topo.seq"; echo 3 > "$FIX/bmv2.seq"
OUT="$(NDT_OWNER="$NOTE_OWNER" drive "$TOPOSEQ31
cmd_up up_p4 4")"
check "31k with orphans to sweep, a session at [1/3] that the decision did not see is refused with 5" "5" "$(rc_of_out "$OUT")"
check "  31k the sweep ran before the refusal (pinned: it is machine-wide)" "1" "$(nlines31 ' cleanup' "$FIX/sudo.log")"
check "🔴 31k and no topo-stop"                                            "0" "$(nlines31 ' topo-stop' "$FIX/sudo.log")"
check "  31k and no topo-start"                                            "0" "$(nlines31 ' topo-start' "$FIX/sudo.log")"

# 31l. the session appears after the [1/3] reading and makes this run's own topo-start refuse: it is not this run's to stop
BUSY31="ndtwin-lab: topo session already running (topo-stop first)"
seed_found; clr31; BEFORE="$(five_hash)"; printf '1 1\n' > "$FIX/topo.seq"; rc_for topo-start 1; err_for topo-start "$BUSY31"
OUT="$(up31k)"
check "🔴 31l a topo-start that finds a session is refused with 5"         "5" "$(rc_of_out "$OUT")"
has   "  31l and the helper's own line is shown"                          "topo session already running" "$OUT"
has   "  31l and ndt says what it found"                                  "a topo session is running that this bring-up did not see when it decided to build" "$OUT"
has   "  31l and that it is not this run's to stop"                       "it is not this run's to stop" "$OUT"
check "  31l the helper was asked to start once"                          "1" "$(nlines31 ' topo-start' "$FIX/sudo.log")"
check "🔴 31l the session that is there is not stopped"                    "0" "$(nlines31 ' topo-stop' "$FIX/sudo.log")"
check "🔴 31l nor swept"                                                  "0" "$(nlines31 ' cleanup' "$FIX/sudo.log")"
hasnt "  31l and no rollback is reported for what was never started"       "this bring-up started" "$OUT"
check "🔴 31l up.target, both knobs, the claim and the host-count knob are byte-identical" "$BEFORE" "$(five_hash)"
check "🔴 31l the run marker is released"                                  "absent" "$([[ -e "$UM" ]] && echo present || echo absent)"
check "🔴 31l and no unfinished record is left"                            "absent" "$([[ -e "$UNF31" ]] && echo present || echo absent)"
# the replace path: the session the decision saw was stopped by this run, and a new one beat its topo-start
seed_found; clr31; printf '0\n' > "$FIX/topo.seq"; rc_for topo-start 1; err_for topo-start "$BUSY31"
OUT="$(up31k)"
check "🔴 31l after a replace, a topo-start that finds another session is refused with 5" "5" "$(rc_of_out "$OUT")"
check "  31l the one this run saw was stopped, once"                      "1" "$(nlines31 ' topo-stop' "$FIX/sudo.log")"
check "🔴 31l the new one is not swept"                                   "0" "$(nlines31 ' cleanup' "$FIX/sudo.log")"
has   "🔴 31l the fabric that was taken down stays down, and is named"      "replaced and not restored: bmv2 fabric (4 hosts)" "$OUT"
has   "  31l and the session that is there is said to be left running"     "left running" "$OUT"
check "  31l what up.target described is not up: the record is cleared"    "absent" "$(fhash "$UPT")"
check "  31l the run marker is released"                                   "absent" "$([[ -e "$UM" ]] && echo present || echo absent)"
# the same replace path with no claim note: the lines the rollback prints for it are its own, not the note's echo of them
seed_found; clr31; rm -f "$CLM"; printf '0\n' > "$FIX/topo.seq"; rc_for topo-start 1; err_for topo-start "$BUSY31"
OUT="$(up31k)"
check "31l without a claim note, the same refusal is rc 5"                "5" "$(rc_of_out "$OUT")"
has   "🔴 31l and the rollback says nothing of this run's is left to take down" "nothing of this run's is left to take down" "$OUT"
has   "🔴 31l and names the fabric it took down and cannot put back"       "replaced and not restored: bmv2 fabric (4 hosts)" "$OUT"
# the replace path where the topo-stop this run asked for FAILED: the session is still there, and it is this run's to roll back
seed_found; clr31; printf '0\n' > "$FIX/topo.seq"; rc_for topo-stop 1; rc_for topo-start 1; err_for topo-start "$BUSY31"
OUT="$(up31k)"
check "🔴 31l a topo-stop that failed leaves the session this run's: the ordinary rollback, rc 1" "1" "$(rc_of_out "$OUT")"
hasnt "🔴 31l it is not called somebody else's"                           "it is not this run's to stop" "$OUT"
hasnt "🔴 31l and the fabric is not said to be replaced and gone"         "replaced and not restored" "$OUT"
has   "  31l the rollback ran on it"                                      "this bring-up started: fabric" "$OUT"
check "🔴 31l and an unfinished record is left"                           "present" "$([[ -e "$UNF31" ]] && echo present || echo absent)"
# a topo-stop that answered 0 is the case above: the session there now is somebody else's
seed_found; clr31; printf '0\n' > "$FIX/topo.seq"; rc_for topo-stop 0; rc_for topo-start 1; err_for topo-start "$BUSY31"
OUT="$(up31k)"
check "31l control: a topo-stop that worked, then a session that is not this run's: rc 5" "5" "$(rc_of_out "$OUT")"
# a refusal whose put-back fails is not a refusal that finished: rc 1, both ways
seed_found; clr31; printf '1 1\n' > "$FIX/topo.seq"; rc_for topo-start 1; err_for topo-start "$BUSY31"; X31="$FAILNOTE31"
OUT="$(up31k)"
check "🔴 31l a refusal that could not put the claim note back is rc 1, not 5"  "1" "$(rc_of_out "$OUT")"
has   "  31l and says what it could not do"                               "could NOT put the claim note back" "$OUT"
check "🔴 31l and it still did not stop the session that is there"        "0" "$(nlines31 ' topo-stop' "$FIX/sudo.log")"
seed_found; clr31; printf '0\n' > "$FIX/topo.seq"; rc_for topo-start 1; err_for topo-start "$BUSY31"; X31="$FAILNOTE31"
OUT="$(up31k)"
check "🔴 31l after a replace, a rollback that could not put the claim note back is rc 1, not 5"  "1" "$(rc_of_out "$OUT")"
check "🔴 31l and it still did not sweep the session that is there"       "0" "$(nlines31 ' cleanup' "$FIX/sudo.log")"
# what the record held when the three lines were printed: the fabric is already out of it, and the run already knows
seed_found; clr31; printf '1 1\n' > "$FIX/topo.seq"; rc_for topo-start 1; err_for topo-start "$BUSY31"; X31="$PROBE31"
OUT="$(up31k)"
has   "🔴 31l the session is known not to be this run's before the first of the three lines" "PROBE started=[] foreign=1" "$OUT"
X31=""
# any other topo-start failure still rolls back what it recorded, as before
seed_found; clr31; printf '1 1\n' > "$FIX/topo.seq"; rc_for topo-start 1; err_for topo-start "ndtwin-lab: topo bridge could not start"
OUT="$(up31k)"
check "31l control: another topo-start failure is rc 1"                    "1" "$(rc_of_out "$OUT")"
check "🔴 31l control: and it rolls back the fabric stage (topo-stop)"      "1" "$(nlines31 ' topo-stop' "$FIX/sudo.log")"
has   "  31l control: naming what it started"                              "this bring-up started: fabric" "$OUT"

# 31m. OVS: the verb that starts the fabric finds a session. The stack this run started is rolled back; the session is not touched
seed_found; clr31; rc_for ovs-topo-4host 1; err_for ovs-topo-4host "$BUSY31"
OUT="$(NDT_OWNER="$NOTE_OWNER" drive 'up_ovs 4')"
check "🔴 31m an OVS bring-up whose fabric verb finds a session is refused with 5" "5" "$(rc_of_out "$OUT")"
has   "  31m the helper's own line is shown"                              "topo session already running" "$OUT"
has   "  31m and ndt says it is not this run's to stop"                    "it is not this run's to stop" "$OUT"
check "🔴 31m the stack this run started is rolled back (stack.sh down)"    "1" "$(grep -c '^down' "$FIX/stack.log")"
check "🔴 31m the session that is there is not stopped"                    "0" "$(nlines31 ' topo-stop' "$FIX/sudo.log")"
check "🔴 31m nor swept"                                                  "0" "$(nlines31 ' cleanup' "$FIX/sudo.log")"
check "  31m the fabric verb was asked for once"                           "1" "$(nlines31 ' ovs-topo-4host' "$FIX/sudo.log")"
hasnt "🔴 31m and it does not say the machine is back to what it was"      "back to what it was before this 'ndt up'" "$OUT"
has   "🔴 31m it says what is true: this run's part is taken down, the session is left running" "the topology session that is there is not this run's, and is left running" "$OUT"
# with no claim note to echo it, the rollback's own line about the session is what says it
seed_found; clr31; rm -f "$CLM"; rc_for ovs-topo-4host 1; err_for ovs-topo-4host "$BUSY31"
OUT="$(NDT_OWNER="$NOTE_OWNER" drive 'up_ovs 4')"
has   "🔴 31m the rollback says the session that is there is left running" "the topology session that is there is not this run's: it is left running" "$OUT"
# through cmd_up, which is what takes the marker
seed_found; clr31; rc_for ovs-topo-4host 1; err_for ovs-topo-4host "$BUSY31"
OUT="$(NDT_OWNER="$NOTE_OWNER" drive "cmd_up up_ovs 4
$AFTER31")"
check "🔴 31m through cmd_up the refusal is rc 5 too"                       "5" "$(rc_of_out "$OUT")"
has   "🔴 31m and the run marker is released"                              "MARKER_AFTER=absent" "$OUT"
# the rollback of the stack cannot finish: rc 1, and the advice stops only what this run started
seed_found; clr31; rc_for ovs-topo-4host 1; err_for ovs-topo-4host "$BUSY31"; rc_for stack_down 1
OUT="$(NDT_OWNER="$NOTE_OWNER" drive 'up_ovs 4')"
check "🔴 31m a rollback that cannot finish over a session that is not this run's is rc 1" "1" "$(rc_of_out "$OUT")"
hasnt "🔴 31m it does not tell the operator to end the session with 'ndt down --deep'" "ndt down --deep" "$OUT"
has   "🔴 31m it names the command that stops only this run's stack"        "bash tools/test_workflow/stack.sh down" "$OUT"
has   "🔴 31m and says 'ndt down' would also stop the session that is not this run's" "'ndt down' would also stop the topology session that is not this run's" "$OUT"
check "🔴 31m no unfinished record: this run started no fabric"           "absent" "$([[ -e "$UNF31" ]] && echo present || echo absent)"
check "🔴 31m the session that is there is still not stopped"             "0" "$(nlines31 ' topo-stop' "$FIX/sudo.log")"
# what the record held when the three lines were printed
seed_found; clr31; rc_for ovs-topo-4host 1; err_for ovs-topo-4host "$BUSY31"
OUT="$(NDT_OWNER="$NOTE_OWNER" drive "$PROBE31
up_ovs 4")"
has   "🔴 31m the session is known not to be this run's before the first of the three lines" "foreign=1" "$OUT"
hasnt "🔴 31m and the fabric is already out of the record then"           "started=[stack fabric]" "$OUT"
# ...and before the background stack.sh is stopped (the stop reads /proc, which takes long enough for a signal to land in it: a rollback started from
# there must already find the fabric out of the record). [Co-developed with claude code -- Adam]
PROBE_STOP31='eval "orig_$(declare -f up_bg_stack_stop)"
up_bg_stack_stop() { echo "STOPPROBE started=[${UP_STARTED[*]:-}] foreign=$UP_FOREIGN_SESSION"; orig_up_bg_stack_stop; }'
seed_found; clr31; rc_for ovs-topo-4host 1; err_for ovs-topo-4host "$BUSY31"
OUT="$(NDT_OWNER="$NOTE_OWNER" drive "$PROBE_STOP31
up_ovs 4")"
has   "🔴 31m the session is known not to be this run's before the background stack.sh is stopped" "STOPPROBE started=[stack] foreign=1" "$OUT"
seed_found; clr31; rc_for ovs-topo-4host 1; err_for ovs-topo-4host "ndtwin-lab: topo bridge could not start"
OUT="$(NDT_OWNER="$NOTE_OWNER" drive "$PROBE_STOP31
up_ovs 4")"
has   "🔴 31m control: another verb failure still has the fabric in the record at the stop" "STOPPROBE started=[stack fabric] foreign=0" "$OUT"
# control: another failure of the verb is the rollback it always was
seed_found; clr31; rc_for ovs-topo-4host 1; err_for ovs-topo-4host "ndtwin-lab: topo bridge could not start"
OUT="$(NDT_OWNER="$NOTE_OWNER" drive 'up_ovs 4')"
check "31m control: another failure of the fabric verb is rc 1"            "1" "$(rc_of_out "$OUT")"
check "🔴 31m control: and its rollback stops the topo session it may have left" "1" "$(nlines31 ' topo-stop' "$FIX/sudo.log")"
# control: a verb that succeeds is not read for the sentence
seed_found; clr31; err_for ovs-topo-4host "$BUSY31"
OUT="$(NDT_OWNER="$NOTE_OWNER" drive 'up_ovs 4')"
hasnt "31m control: a successful fabric verb is not refused for what it printed" "it is not this run's to stop" "$OUT"

# 31n. the sentence ndt matches is the one the helper's three launch verbs die with
BUSY_NDT="$(drive 'printf "%s\n" "$LAB_TOPO_BUSY_TEXT"' | head -1)"
check "31n ndt carries the sentence it matches"                          "topo session already running (topo-stop first)" "$BUSY_NDT"
for v in topo-start ovs-topo-start ovs-topo-4host; do
    check "🔴 31n the helper's $v arm dies with that sentence"           "present" "$(awk -v v="$v)" '$1==v {f=1} f && /die "/ {print; exit}' "$LABFILE" | grep -qF "die \"$BUSY_NDT\"" && echo present || echo absent)"
done
check "🔴 31n and no other verb of the helper dies with it"              "3" "$(grep -cF "die \"$BUSY_NDT\"" "$LABFILE")"

rm -f "$FIX/topo.seq"; clr31

# ==========================================================================================
section "33. a failed 'ndt up' puts back what it wrote, and says what it left running or could not restore"
# ==========================================================================================
# [Co-developed with claude code -- Adam]
# A rollback used to clear the app knob whatever it held before, leave the telemetry knob and the
# claim note at what the failed run wrote, and keep its up.target record over a fabric it had only
# reused. So a failed `ndt up` over a healthy lab changed what the next reader of those files saw.
# Now it undoes only what it wrote: each file goes back to the bytes it had while it still holds what
# this run left (a file somebody changed since is left, with a warning), and the note and the record
# say what is true when the lab is not as it was.
#
# The bring-up is driven for real through up_p4 / up_ovs; `--app` goes through a minimal package
# (its pre-flight and manifest readers are stubbed, the fixtures in test_ndt_app_package.sh are the
# cells for those).
NDT33="fx33"
T33="$FIX/.test_run/up.target"
K_APP="$FIX/p4_proxy/mininet/app_package_override"
K_TEL="$FIX/p4_proxy/mininet/telemetry_override"
K_HOST="$FIX/p4_proxy/mininet/host_count_override"
S0="down at 2026-11-17 18:20:00; verified clean; claim kept"
mk33_claim() { printf 'owner=%s\nexpires=%s\nnote=%s\nexclusive_cpu=yes\n' "$NDT33" "$(( $(date +%s) + 3600 ))" "$1" > "$FIX/.test_run/lab.claim"; }
note33() { sed -n 's/^note=//p' "$FIX/.test_run/lab.claim" 2>/dev/null | head -1; }
mk33_t0() { printf 'plane=ovs\nhosts=4\ntopology=setting/StaticNetworkTopologyOVS_10Switches_4Hosts.json\ntopology_sha256=%064d\nmodel_hosts=4\nmodel_edges=40\nat=1700000000\nby=before\nbuilder=up_ovs\n' 0 > "$T33"; }
# one file's content, or ABSENT: the bytes, so "back" means byte-identical
bytes33() { if [[ -e "$1" ]]; then sha256sum < "$1" | cut -c1-16; else echo ABSENT; fi; }
mk33_pkg() {   # mk33_pkg <dir> <hosts> -- a package the stubbed readers accept
    mkdir -p "$1/ndtwin"; echo '{"format": 1}' > "$1/package.json"
    mk_topo "33pkg.json" "$2" 40; mv "$FIX/setting/33pkg.json" "$1/ndtwin/topology.json"
}
PKG_X="$FIX/packages33/x"; PKG_Y="$FIX/packages33/y"
mk33_pkg "$PKG_X" 4; mk33_pkg "$PKG_Y" 8
APP33='app_preflight() { return 0; }
app_package_mode() { echo ndtwin; }
app_pipeline_kind() { echo ndtwin; }'
# The state a healthy lab left: an app knob naming package X, telemetry `link`, a host knob of 4, the
# record of an earlier bring-up and a claim whose note says the lab was torn down.
set33() {
    rm -f "$FIX/.test_run/host_count_override.app" "$FIX/.test_run/host_count_override.pre-up"
    printf '# written by ndt up p4 --app at 2026-11-17T10:00:00Z\n%s\n' "$PKG_X" > "$K_APP"
    printf '# written by ndt up p4 at 2026-11-17T10:00:00Z\nlink\n' > "$K_TEL"
    echo 4 > "$K_HOST"; mk33_t0; mk33_claim "$S0"
    B_APP="$(bytes33 "$K_APP")"; B_TEL="$(bytes33 "$K_TEL")"; B_HOST="$(bytes33 "$K_HOST")"; B_T="$(bytes33 "$T33")"
}
unset33() { rm -f "$K_APP" "$K_TEL" "$T33" "$FIX/.test_run/lab.claim" "$FIX/.test_run/host_count_override.app" "$FIX/.test_run/host_count_override.pre-up"; echo 4 > "$K_HOST"; }

# 33f. a fresh `ndt up p4 --app Y --telemetry cooperative` fails at [2/3]: all five files are as they were.
reset_fix; set33; rc_for stack_up 1
OUT="$(NDT_OWNER=$NDT33 drive "NDT_TELEMETRY=cooperative
$P4_FRESH
$APP33
NDT_APP_DIR=$(printf "%q" "$PKG_Y"); up_p4")"; RB="$(rollback_part "$OUT")"
check "33f a failed fresh 'ndt up p4 --app' is red, and complete"           "1" "$(rc_of_out "$OUT")"
has   "  33f the run did write 'cooperative' (the injection reached the knob)"  "telemetry    cooperative" "$OUT"
has   "  the rollback was complete"                                         "rolled back: the machine is back to what it was before this 'ndt up'" "$RB"
check "🔴 33f the app knob is the one it was (package X, not cleared)"     "$B_APP" "$(bytes33 "$K_APP")"
check "🔴 33f the telemetry knob is the one it was (link, not cooperative)" "$B_TEL" "$(bytes33 "$K_TEL")"
check "🔴 33f the host-count knob is the one it was"                       "$B_HOST" "$(bytes33 "$K_HOST")"
check "🔴 33f up.target is the earlier record, not this run's"             "$B_T" "$(bytes33 "$T33")"
check "🔴 33f the claim note is the one it was"                            "$S0" "$(note33)"
has   "  the note's put-back is said"                                       "the note is back to what it was" "$RB"
unset33

# [Co-developed with claude code -- Adam]
# 33p. a package whose model differs from setting/'s model of the same size is built as it is: its model is the
# fabric's, so nothing is compared with setting/'s. (Cell 33f above reaches the same line, but only because its
# package has another size than the fixture's models; this one has the SAME size and another wiring.)
reset_fix; unset33; mk33_claim "$S0"
PKG_Z="$FIX/packages33/z"; mkdir -p "$PKG_Z/ndtwin"; echo '{"format": 1}' > "$PKG_Z/package.json"
mk_topo "33pkgz.json" 4 48; mv "$FIX/setting/33pkgz.json" "$PKG_Z/ndtwin/topology.json"
OUT="$(NDT_OWNER=$NDT33 drive "$P4_FRESH
$APP33
NDT_APP_DIR=$(printf "%q" "$PKG_Z"); up_p4")"
check "🔴 33p a package whose model is another network than setting/'s 4-host model comes up" "0" "$(rc_of_out "$OUT")"
has   "  33p the fabric was built"                                          "topo-start" "$(cat "$FIX/sudo.log")"
hasnt "  33p and nothing was refused as a different network"                "names a model of a different network" "$OUT"
check "  33p the record names the package's model"                          "topology=packages33/z/ndtwin/topology.json" \
      "$(grep '^topology=' "$FIX/.test_run/up.target" 2>/dev/null)"
unset33

# 33f2. the same with nothing there before: the knobs this run created are removed, not left.
reset_fix; unset33; rc_for stack_up 1; mk33_claim "$S0"
OUT="$(NDT_OWNER=$NDT33 drive "NDT_TELEMETRY=cooperative
$P4_FRESH
$APP33
NDT_APP_DIR=$(printf "%q" "$PKG_Y"); up_p4")"
has   "33f2 the run did write 'cooperative' (the injection reached the knob)"  "telemetry    cooperative" "$OUT"
check "33f2 an app knob this run created is gone"                           "ABSENT" "$(bytes33 "$K_APP")"
check "🔴 33f2 so is the telemetry knob it created"                         "ABSENT" "$(bytes33 "$K_TEL")"
check "  33f2 and the record it wrote"                                      "ABSENT" "$(bytes33 "$T33")"
check "  33f2 and the note is the one it was"                               "$S0" "$(note33)"
unset33

# 33g. an INCOMPLETE rollback keeps the record and never restores the old note.
reset_fix; set33; rc_for stack_up 1; rc_for stack_down 1; out_for stack_down "$STACK_DOWN_LIVE_P4"
OUT="$(NDT_OWNER=$NDT33 FX_HELD="30051:" drive "$P4_FRESH
up_p4 4")"; RB="$(rollback_part "$OUT")"
has   "33g a port still held after the stages: INCOMPLETE"                 "rollback INCOMPLETE" "$RB"
has   "  the record is kept on purpose"                                    "kept .test_run/up.target" "$RB"
check "🔴 33g up.target is this run's, not the earlier one"                "no" "$([[ "$(bytes33 "$T33")" == "$B_T" ]] && echo yes || echo no)"
hasnt "🔴 33g the note is not 'down ... verified clean' over a half-torn lab" "verified clean" "$(note33)"
has   "  it says the rollback is INCOMPLETE and where to read"             "the rollback is INCOMPLETE -- read 'ndt status'" "$(note33)"
has   "  and what was brought up"                                          "ndt up p4 4 at " "$(note33)"
unset33

# 33h. a file somebody changed while the run was going is left alone, and said so.
reset_fix; set33; rc_for stack_up 1
CHG='eval "fx_$(declare -f sudo)"
sudo() { fx_sudo "$@"; local r=$?; [[ " $* " == *" topo-start "* ]] && { printf "# somebody else\nlink\n" > "$K_TEL_PATH"; printf "somebody changed the note\n" > /dev/null; }; return $r; }'
OUT="$(NDT_OWNER=$NDT33 K_TEL_PATH="$K_TEL" drive "NDT_TELEMETRY=cooperative
$P4_FRESH
$CHG
up_p4 4")"; RB="$(rollback_part "$OUT")"
check "🔴 33h a telemetry knob changed during the run is left as it is"     "yes" "$([[ "$(bytes33 "$K_TEL")" != "$B_TEL" && "$(sed -n 2p "$K_TEL")" == link ]] && echo yes || echo no)"
has   "  and the warning says it changed after this run wrote it"           "telemetry_override left as it is: it changed after this run wrote it" "$OUT"
check "  33h control: the app knob, untouched by anyone, is put back"       "$B_APP" "$(bytes33 "$K_APP")"
unset33

# 33h2. a note rewritten during the run is not put back over.
reset_fix; set33; rc_for stack_up 1
CHGN='eval "fx_$(declare -f sudo)"
sudo() { fx_sudo "$@"; local r=$?; [[ " $* " == *" topo-start "* ]] && claim_rewrite note "somebody else is measuring"; return $r; }'
OUT="$(NDT_OWNER=$NDT33 drive "$P4_FRESH
$CHGN
up_p4 4")"
check "🔴 33h2 a note somebody rewrote during the run is theirs"            "somebody else is measuring" "$(note33)"
unset33

# 33h3. the host-count knob goes back to its snapshot whatever it holds: the other knobs are left when
# somebody changed them, this one is not (knob_restore copies the bytes it took before the write).
reset_fix; set33; rc_for stack_up 1; mk_topo StaticNetworkTopologyP4_10Switches_8Hosts.json 8 56
CHGH='eval "fx_$(declare -f sudo)"
sudo() { fx_sudo "$@"; local r=$?; [[ " $* " == *" topo-start "* ]] && echo 64 > "$K_HOST_PATH"; return $r; }'
OUT="$(NDT_OWNER=$NDT33 K_HOST_PATH="$K_HOST" drive "$P4_FRESH
$CHGH
up_p4 8")"
check "33h3 the bring-up is red at [2/3]"                                    "1" "$(rc_of_out "$OUT")"
has   "  33h3 the injection reached the file: the put-back saw 64"            "host_count_override put back to 4 (it read 64)" "$OUT"
check "🔴 33h3 the host-count knob is back to what it was, though somebody changed it" "4" "$(cat "$K_HOST")"
check "  33h3 byte-identical to the snapshot"                                  "$B_HOST" "$(bytes33 "$K_HOST")"
unset33

# --- the heartbeat: a daemon the previous run started is not this run's to stop --------------------
# Real processes, in their own session, with a 120 s backstop of their own and killed by exact pid; the
# daemon-shaped one has the argv the helper's own test accepts (`... heartbeat.py daemon`), and says it
# is ready on a FIFO (read with a timeout, never a sleep).
HB33_FIFO="$FIX/hb.ready"; HB33_PIDS=""; HB33_PID=""
hb33_spawn() {   # hb33_spawn [daemon|other] -- sets HB33_PID
    rm -f "$HB33_FIFO"; mkfifo "$HB33_FIFO"
    if [[ "${1:-daemon}" == daemon ]]; then
        setsid python3 -c 'import sys,time; open(sys.argv[1],"w").write("r\n"); time.sleep(120)' "$HB33_FIFO" "$FIX/run/heartbeat.py" daemon </dev/null >/dev/null 2>&1 &
    else
        setsid python3 -c 'import sys,time; open(sys.argv[1],"w").write("r\n"); time.sleep(120)' "$HB33_FIFO" "$FIX/run/not-a-daemon" </dev/null >/dev/null 2>&1 &
    fi
    HB33_PID=$!; HB33_PIDS="$HB33_PIDS $HB33_PID"
    read -r -t 10 _ < "$HB33_FIFO" || t_bad "the fixture process did not say it was ready" "no line on $HB33_FIFO in 10 s"
}
hb33_kill() { local p; for p in $HB33_PIDS; do kill "$p" 2>/dev/null; wait "$p" 2>/dev/null; done; HB33_PIDS=""; }
sudolog33() { cat "$FIX/sudo.log"; }
# alive33 <pid> -- running and not a zombie (the test shell is the parent of the fixture processes, so a
# killed one stays a zombie until it is waited for, and `kill -0` still answers for it)
alive33() { local l r; read -r l < "/proc/$1/stat" 2>/dev/null || { echo no; return; }; r="${l##*) }"; [[ "${r%% *}" == Z ]] && echo no || echo yes; }
# What the helper's `heartbeat stop` does to the daemon its pidfile names: it signals it.
HB_WANT33='heartbeat_wanted() { return 0; }'
HB_REUSE33="$HB_WANT33"'
eval "fx_$(declare -f sudo)"
sudo() { fx_sudo "$@"; local r=$?
    [[ " $* " == *" heartbeat stop "* ]] && { kill "$(cat "$HB_PIDFILE" 2>/dev/null)" 2>/dev/null; rm -f "$HB_PIDFILE"; echo "heartbeat stopped (pid 4242)"; }
    return $r; }'

# 33a. a bring-up over a lab whose heartbeat is running fails at [2/3]: the heartbeat is not stopped.
reset_fix; set33; rc_for stack_up 1; rc_for stack_down 1; out_for stack_down "$STACK_DOWN_LIVE_P4"; mk_manifest 4
mkdir -p "$FIX/run"; hb33_spawn daemon; echo "$HB33_PID" > "$FIX/run/heartbeat.pid"
OUT="$(NDT_OWNER=$NDT33 FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 FX_HELD="30051: 9091:" drive "$HB_REUSE33
up_p4 4")"; RB="$(rollback_part "$OUT")"
has   "33a over a running heartbeat the bring-up says it is not this run's" "heartbeat already running (pid $HB33_PID), started before this 'ndt up'" "$OUT"
has   "  the rollback lists only the stack as started"                     "this bring-up started: stack --" "$RB"
hasnt "🔴 33a the rollback did not ask the helper to stop the heartbeat"    " heartbeat stop" "$(sudolog33)"
has   "  and says what it left running, by name"                            "up before this 'ndt up', and not touched by this rollback: bmv2 fabric (4 hosts), heartbeat (pid $HB33_PID)" "$RB"
check "🔴 33a the daemon is still running"                                  "yes" "$(alive33 "$HB33_PID")"
check "  the note is the one it was: the lab is as it was before"          "$S0" "$(note33)"
has   "  33a control: the start call is still made (the helper answers 'already running')" " heartbeat start" "$(sudolog33)"
hb33_kill; rm -f "$FIX/run/heartbeat.pid"; unset33

# 33a2. a pidfile that names a live process which is not the daemon is not a heartbeat that was running.
reset_fix; set33; rc_for stack_up 1; rc_for stack_down 1; out_for stack_down "$STACK_DOWN_LIVE_P4"; mk_manifest 4
mkdir -p "$FIX/run"; hb33_spawn other; echo "$HB33_PID" > "$FIX/run/heartbeat.pid"
OUT="$(NDT_OWNER=$NDT33 FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 FX_HELD="30051: 9091:" drive "$HB_REUSE33
up_p4 4")"; RB="$(rollback_part "$OUT")"
has   "33a2 a live process that is not the daemon: the stage is recorded, as before" "this bring-up started: heartbeat stack --" "$RB"
has   "  and the helper is asked to stop it (it decides what its pidfile names)"      " heartbeat stop" "$(sudolog33)"
hasnt "  and nothing is said to be left running that was not"                          "heartbeat (pid" "$RB"
hb33_kill; rm -f "$FIX/run/heartbeat.pid"; unset33

# 33a3. a pidfile this user cannot read: heartbeat.json names the same daemon.
mkdir -p "$FIX/run"; : > "$FIX/run/probe"; chmod 000 "$FIX/run/probe"
if [[ -r "$FIX/run/probe" ]]; then
    SKIP=$((SKIP+1)); printf '  skip     33a3 (a mode-000 file is readable by this user)\n'
else
    reset_fix; set33; rc_for stack_up 1; rc_for stack_down 1; out_for stack_down "$STACK_DOWN_LIVE_P4"; mk_manifest 4
    mkdir -p "$FIX/run"; hb33_spawn daemon; echo "$HB33_PID" > "$FIX/run/heartbeat.pid"; chmod 000 "$FIX/run/heartbeat.pid"
    printf '{"status": "running", "pid": %s}\n' "$HB33_PID" > "$FIX/run/heartbeat.json"
    OUT="$(NDT_OWNER=$NDT33 FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 FX_HELD="30051: 9091:" drive "$HB_REUSE33
up_p4 4")"; RB="$(rollback_part "$OUT")"
    has   "33a3 an unreadable pidfile: the report names the daemon, and it is left running" "heartbeat already running (pid $HB33_PID)" "$OUT"
    hasnt "  and it is not stopped"                                           " heartbeat stop" "$(sudolog33)"
    chmod 600 "$FIX/run/heartbeat.pid"; hb33_kill; rm -f "$FIX/run/heartbeat.pid" "$FIX/run/heartbeat.json"
fi
rm -f "$FIX/run/probe"
unset33

# 31k (heartbeat). with a daemon running, a refused bring-up leaves it alone
seed_found; clr31; printf '1 0\n' > "$FIX/topo.seq"; mkdir -p "$FIX/run"; hb33_spawn daemon; echo "$HB33_PID" > "$FIX/run/heartbeat.pid"
OUT="$(NDT_OWNER="$NOTE_OWNER" drive "$P4_FRESH
$HB_REUSE33
$TOPOSEQ31
cmd_up up_p4 4")"
check "31k a session at [1/3] with a heartbeat daemon running is refused with 5" "5" "$(rc_of_out "$OUT")"
check "🔴 31k the heartbeat is not asked to stop"                          "0" "$(nlines31 ' heartbeat stop' "$FIX/sudo.log")"
check "  31k and the daemon is still running"                              "yes" "$(alive33 "$HB33_PID")"
hb33_kill; rm -f "$FIX/run/heartbeat.pid"; clr31

# 33b. the control: no heartbeat before, the fake helper's start writes the pidfile -- this run started it,
# so the rollback stops it (the same as test_ndt_heartbeat.sh section 5).
HB_START33='eval "fx_$(declare -f sudo)"
sudo() { fx_sudo "$@"; local r=$?
    [[ " $* " == *" heartbeat start "* ]] && echo 4242 > "$HB_PIDFILE"
    [[ " $* " == *" heartbeat stop "* ]] && { rm -f "$HB_PIDFILE"; echo "heartbeat stopped (pid 4242)"; }
    return $r; }'
reset_fix; set33; rc_for stack_up 1; mkdir -p "$FIX/run"; rm -f "$FIX/run/heartbeat.pid"
OUT="$(NDT_OWNER=$NDT33 drive "$P4_FRESH
$HB_WANT33
$HB_START33
up_p4 4")"; RB="$(rollback_part "$OUT")"
has   "33b a heartbeat this run started is in the stage list"               "this bring-up started: fabric heartbeat stack --" "$RB"
has   "🔴 33b and the rollback stops it"                                    " heartbeat stop" "$(sudolog33)"
hasnt "  and does not say it left a heartbeat running"                      "heartbeat (pid" "$RB"
rm -f "$FIX/run/heartbeat.pid"; unset33

# The session that was running goes with topo-stop, and a new one comes with topo-start.
SESS33='topo_session() { local a b; a=$(grep -c " topo-start" "$FIX/sudo.log"); b=$(grep -c " topo-stop" "$FIX/sudo.log"); (( ${FX_TOPO_SESSION:+1}+0 + a > b )); }'
# --- the stack: only the components this run started are stopped ------------------------------------
# Fixture components are real `sleep` processes in their own sessions (120 s backstop, killed by exact pid),
# registered the way stack.sh registers them. The fake `stack.sh up` leaves whatever stack.up.hook says in the
# registry; the fake `stack.sh stop <name>...` signals what the named pidfiles name.
SP33_PIDS=""; SP33_PID=""
sp33_spawn() {   # sp33_spawn <name> -- a live component, registered; sets SP33_PID
    SP33_PID="$(bash -c 'setsid sleep 120 </dev/null >/dev/null 2>&1 & echo $!')"
    SP33_PIDS="$SP33_PIDS $SP33_PID"
    printf '%s\n' "$SP33_PID" > "$FIX/.test_run/pids/$1.pid"
}
sp33_kill() { local p; for p in $SP33_PIDS $(cat "$FIX/spawned.pids" 2>/dev/null); do kill "$p" 2>/dev/null; done; SP33_PIDS=""; rm -f "$FIX/spawned.pids"; }
# what a hook line does: start a component (it registers itself) / replace one / make one go
HOOK_START='pid="$(bash -c "setsid sleep 120 </dev/null >/dev/null 2>&1 & echo \$!")"; echo "$pid" > "$FIX/.test_run/pids/%s.pid"; echo "$pid" >> "$FIX/spawned.pids"'
hook33_start() { printf "$HOOK_START\n" "$1"; }
# the same, started the way the real stack.sh starts Ryu: `setsid ... &` in its own shell, so the process is its child (a new session; nothing
# but the parent link ties it to the stack.sh that registered it). For stack.pre.hook, sourced before the banner.
HOOK_DESC='setsid sleep 120 </dev/null >/dev/null 2>&1 & echo $! > "$FIX/.test_run/pids/%s.pid"; echo $! >> "$FIX/spawned.pids"'
hook33_desc() { printf "$HOOK_DESC\n" "$1"; }
stackcalls33() { grep -c "^$1" "$FIX/stack.log"; }
last_spawned33() { tail -1 "$FIX/spawned.pids" 2>/dev/null; }

# 33c. the kernel was running before; this run starts the proxy and then fails: only the proxy is stopped.
reset_fix; set33; rc_for stack_up 1; mk_manifest 4; rm -f "$FIX/spawned.pids"
sp33_spawn kernel; K33="$SP33_PID"; hook33_start p4_proxy > "$FIX/stack.up.hook"
OUT="$(NDT_OWNER=$NDT33 drive "$P4_FRESH
up_p4 4")"; RB="$(rollback_part "$OUT")"; P33="$(last_spawned33)"
check "33c stack.sh was asked to stop the proxy, by name"                  "1" "$(stackcalls33 'stop p4_proxy$')"
check "🔴 33c and not to bring the whole stack down"                      "0" "$(stackcalls33 'down')"
check "🔴 33c the kernel that was running before is still running"       "yes" "$(alive33 "$K33")"
check "  33c and the proxy this run started is gone"                      "no" "$(alive33 "$P33")"
has   "  the line names the kernel as left running, with its pid"        "left running (up before this 'ndt up'): kernel (pid $K33)" "$RB"
has   "  and what was taken down"                                         "rolled back: p4_proxy, fabric taken down;" "$RB"
hasnt "  and does not say the machine is back as it was"                  "the machine is back to what it was" "$RB"
has   "  the proxy's port is read again by the rollback itself"           "the port(s) of what this rollback stopped are closed now: 8081" "$RB"
check "  33c the note is the one it was (the lab is as it was)"           "$S0" "$(note33)"
sp33_kill; unset33

# 33c2. the same, and a stranger holds :8081 after the proxy was stopped: INCOMPLETE, with its holder.
# (preflight refuses a bring-up while :8081 is held, so the stranger takes it once stack.sh has run)
STRANGER_P4='ndt_port_open() { local e; for e in ${FX_BLIND:-}; do [[ "$e" == "$1" ]] && return 2; done; [[ "$1" == 8081 ]] && grep -q "^up p4" "$FIX/stack.log" && return 0; return 1; }'
reset_fix; set33; rc_for stack_up 1; mk_manifest 4; rm -f "$FIX/spawned.pids"
sp33_spawn kernel; hook33_start p4_proxy > "$FIX/stack.up.hook"
OUT="$(NDT_OWNER=$NDT33 FX_HELD="8081:4242" drive "$P4_FRESH
$STRANGER_P4
up_p4 4")"; RB="$(rollback_part "$OUT")"
has   "33c2 a port of what was stopped that is still held makes the rollback INCOMPLETE" "rollback INCOMPLETE" "$RB"
has   "  naming that port"                                                "rollback: still held after the rollback's stages ran: 8081" "$RB"
sp33_kill; unset33

# 33d. the proxy was running before and stack.sh replaced it (its command differed) and then failed: the new
# one is this run's and is stopped; the old one cannot be put back, and the rollback says so by name.
reset_fix; set33; rc_for stack_up 1; mk_manifest 4; rm -f "$FIX/spawned.pids"
sp33_spawn p4_proxy; A33="$SP33_PID"
printf 'kill "$(cat "$FIX/.test_run/pids/p4_proxy.pid")" 2>/dev/null\n%s\n' "$(hook33_start p4_proxy)" > "$FIX/stack.up.hook"
OUT="$(NDT_OWNER=$NDT33 drive "$P4_FRESH
up_p4 4")"; RB="$(rollback_part "$OUT")"; B33="$(last_spawned33)"
check "33d the new proxy is stopped by name"                              "1" "$(stackcalls33 'stop p4_proxy$')"
check "🔴 33d and nothing else is brought down"                           "0" "$(stackcalls33 'down')"
check "  33d the old proxy is gone and the new one is too"                "no no" "$(alive33 "$A33") $(alive33 "$B33")"
has   "🔴 33d the line says what was replaced and not restored, with the old pid" "replaced and not restored: p4_proxy (was pid $A33)" "$RB"
hasnt "🔴 33d and never says the machine is back as it was"               "the machine is back to what it was" "$RB"
has   "  33d the note says it too, instead of the old sentence"           "replaced and not restored: p4_proxy (was pid $A33)" "$(note33)"
check "  33d the earlier record is back: only a replaced fabric clears it" "$B_T" "$(bytes33 "$T33")"
sp33_kill; unset33

# 33e. nothing was running before; this run starts the proxy and the kernel and fails: everything is its own,
# so the whole stack is brought down, the way it always was.
reset_fix; set33; rc_for stack_up 1; rc_for stack_down 1; out_for stack_down "$STACK_DOWN_LIVE_P4"; rm -f "$FIX/spawned.pids"
{ hook33_start p4_proxy; hook33_start kernel; } > "$FIX/stack.up.hook"
OUT="$(NDT_OWNER=$NDT33 FX_HELD="30051:" drive "$P4_FRESH
up_p4 4")"; RB="$(rollback_part "$OUT")"
check "33e with nothing running before, stack.sh is asked to bring the stack down" "1" "$(stackcalls33 'down')"
check "  33e and is not asked to stop by name"                            "0" "$(stackcalls33 'stop ')"
sp33_kill; unset33

# 33e2. ... and the same fixture over a clean machine, complete: the machine is back to what it was.
reset_fix; set33; rc_for stack_up 1; rm -f "$FIX/spawned.pids"
{ hook33_start p4_proxy; hook33_start kernel; } > "$FIX/stack.up.hook"
OUT="$(NDT_OWNER=$NDT33 drive "$P4_FRESH
up_p4 4")"; RB="$(rollback_part "$OUT")"
has   "33e2 everything this run started was stopped: the machine is back to what it was" "rolled back: the machine is back to what it was before this 'ndt up'" "$RB"
sp33_kill; unset33

# 33n. the kernel was running before and is gone when stack.sh fails (its restart did not come up): nothing of
# this run's to stop, and the loss is named.
reset_fix; set33; rc_for stack_up 1; mk_manifest 4; rm -f "$FIX/spawned.pids"
sp33_spawn kernel; K33="$SP33_PID"
printf 'kill "$(cat "$FIX/.test_run/pids/kernel.pid")" 2>/dev/null; rm -f "$FIX/.test_run/pids/kernel.pid"\n' > "$FIX/stack.up.hook"
OUT="$(NDT_OWNER=$NDT33 drive "$P4_FRESH
up_p4 4")"; RB="$(rollback_part "$OUT")"
check "33n stack.sh is not asked to stop anything"                        "0" "$(stackcalls33 'stop ')"
has   "🔴 33n the line names the lost kernel with its old pid"            "replaced and not restored: kernel (was pid $K33, gone)" "$RB"
hasnt "  and never says the machine is back as it was"                    "the machine is back to what it was" "$RB"
sp33_kill; unset33

# 33o. a pidfile that was already there and names nothing alive is not this run's: it is left as it was.
reset_fix; set33; rc_for stack_up 1; mk_manifest 4; rm -f "$FIX/spawned.pids"
sp33_spawn kernel; K33="$SP33_PID"
printf '99999999\n' > "$FIX/.test_run/pids/p4_proxy.pid"; touch -d '1 hour ago' "$FIX/.test_run/pids/p4_proxy.pid"
hook33_start ryu > "$FIX/stack.up.hook"
OUT="$(NDT_OWNER=$NDT33 drive "$P4_FRESH
up_p4 4")"; RB="$(rollback_part "$OUT")"
check "33o only the component this run started is named to stop"          "1" "$(stackcalls33 'stop ryu$')"
check "🔴 33o a stale record from before is left as it was"              "99999999" "$(cat "$FIX/.test_run/pids/p4_proxy.pid" 2>/dev/null)"
check "  33o and the kernel from before is still running"                 "yes" "$(alive33 "$K33")"
sp33_kill; unset33

# 33j. a fresh build that had to take down a running fabric of another size, and failed: the line says the
# fabric was replaced and not restored, and never that the machine is back as it was.
reset_fix; set33; rc_for stack_up 1
OUT="$(NDT_OWNER=$NDT33 FX_TOPO_SESSION=1 FX_FABRIC_HOSTS=8 drive "$P4_FRESH
$SESS33
up_p4 4")"; RB="$(rollback_part "$OUT")"
has   "33j the closing line says the fabric was replaced and not restored" "rolled back: stack, fabric taken down; replaced and not restored: bmv2 fabric (8 hosts)" "$RB"
hasnt "🔴 33j and never that the machine is back as it was"               "the machine is back to what it was" "$RB"
unset33

# 33m. OVS: Ryu was the only thing started, the kernel was running before: only Ryu is stopped.
reset_fix; set33; rc_for stack_up 1; echo "0 14 0" > "$FIX/mn.seq"; rm -f "$FIX/spawned.pids"
sp33_spawn kernel; K33="$SP33_PID"; hook33_start ryu > "$FIX/stack.up.hook"
OUT="$(NDT_OWNER=$NDT33 drive 'up_ovs 4')"; RB="$(rollback_part "$OUT")"; R33="$(last_spawned33)"
check "33m on the OVS plane too: stack.sh is asked to stop Ryu, by name"  "1" "$(stackcalls33 'stop ryu$')"
check "🔴 33m and not to bring the stack down"                            "0" "$(stackcalls33 'down')"
check "🔴 33m the kernel from before is still running"                    "yes" "$(alive33 "$K33")"
has   "  33m and the line names it"                                       "left running (up before this 'ndt up'): kernel (pid $K33)" "$RB"
sp33_kill; unset33

# 33p. OVS, a session that is not this run's: what the rollback names to stop is this run's part of the stack, and never the part
# that was up before it. The kernel was running before; this run started Ryu; the verb finds a session; stack.sh stop fails.
# [Co-developed with claude code -- Adam]
seed_found; clr31; rm -f "$FIX/spawned.pids"
sp33_spawn kernel; K33="$SP33_PID"; hook33_desc ryu > "$FIX/stack.pre.hook"
rc_for ovs-topo-4host 1; err_for ovs-topo-4host "$BUSY31"; rc_for stack_stop 1
OUT="$(NDT_OWNER="$NOTE_OWNER" drive 'up_ovs 4')"
check "🔴 33p a rollback that cannot stop this run's Ryu, over a session that is not this run's, is rc 1" "1" "$(rc_of_out "$OUT")"
check "🔴 33p stack.sh was asked to stop Ryu, by name, and not to bring the stack down"  "1 0" "$(stackcalls33 'stop ryu$') $(stackcalls33 'down')"
hasnt "🔴 33p the advice does not name 'stack.sh down' (it would stop the kernel that was up before)" "stack.sh down" "$OUT"
has   "🔴 33p it names the command that stops only this run's part"       "to stop only that:  bash tools/test_workflow/stack.sh stop ryu" "$OUT"
has   "🔴 33p and says what is left of this run's"                         "what is left of this run's: ryu." "$OUT"
check "🔴 33p the kernel from before is still running"                    "yes" "$(alive33 "$K33")"
has   "  33p and the rollback says it was left alone"                     "up before this 'ndt up', and not touched by this rollback: kernel (pid $K33)" "$OUT"
sp33_kill
# Ryu was running before as well, so this run's part of the stack is empty, and only the claim note cannot be put back:
# nothing of this run's is left, and no stack command is named.
FAILNOTE_OVS='eval "orig_$(declare -f claim_rewrite)"
claim_rewrite() { grep -q " ovs-topo-4host" "$FIX/sudo.log" && return 1; orig_claim_rewrite "$@"; }'
seed_found; clr31; rm -f "$FIX/spawned.pids"
sp33_spawn kernel; K33="$SP33_PID"; sp33_spawn ryu
rc_for ovs-topo-4host 1; err_for ovs-topo-4host "$BUSY31"
OUT="$(NDT_OWNER="$NOTE_OWNER" drive "$FAILNOTE_OVS
up_ovs 4")"
check "🔴 33p Ryu reused, the note cannot be put back: rc 1"              "1" "$(rc_of_out "$OUT")"
hasnt "🔴 33p no 'stack.sh down' is named"                                "stack.sh down" "$OUT"
hasnt "🔴 33p nor any 'stack.sh stop': nothing of this run's is registered"  "stack.sh stop" "$OUT"
check "  33p and stack.sh was asked to stop nothing"                      "0" "$(stackcalls33 'stop ')"
check "🔴 33p the kernel from before is still running"                    "yes" "$(alive33 "$K33")"
sp33_kill
# The stack stopped cleanly and only the claim note could not be put back: no stack command, and nothing is said to be left.
seed_found; clr31
rc_for ovs-topo-4host 1; err_for ovs-topo-4host "$BUSY31"
OUT="$(NDT_OWNER="$NOTE_OWNER" drive "$FAILNOTE_OVS
up_ovs 4")"
check "  33p a stack that stopped and a note that cannot be put back: rc 1" "1" "$(rc_of_out "$OUT")"
has   "  33p the rollback says it is incomplete, and that the reason is above"   "rollback INCOMPLETE -- see above." "$OUT"
hasnt "🔴 33p it does not say something of this run's is left"             "what is left of this run's" "$OUT"
has   "🔴 33p it says nothing of this run's is still running"             "nothing of this run's is still running; what could not be put back is named above." "$OUT"
hasnt "🔴 33p and names no command to stop anything"                      "to stop only that" "$OUT"
has   "  33p and still says 'ndt down' would stop the session that is not this run's" "'ndt down' would also stop the topology session that is not this run's" "$OUT"
check "  33p the stack was brought down once"                             "1" "$(stackcalls33 'down')"

# 33q. OVS: a bring-up that fails after it started its background `stack.sh up ovs` does not leave that stack.sh behind. It sits at
# its prompt, and the end of the FIFO that answers the prompt reads as "go on": a stack.sh that outlives the rollback goes on to start
# a kernel after the rollback has said this run's part is taken down. The fake says who it is before its banner and, if it ever gets
# past the read of its prompt, in a file; each failure of up_ovs after the launch is driven and the process is waited for (10 s at
# most) before the file is read.
# [Co-developed with claude code -- Adam]
ovs33_after() {   # ovs33_after <pidfile> <marker> <label> -- the background stack.sh of the drive that just ended: started, gone, never past its prompt
    local p="" i
    for (( i = 0; i < 30; i++ )); do [[ -s "$1" ]] && break; sleep 0.1; done
    p="$(cat "$1" 2>/dev/null)"
    for (( i = 0; i < 100; i++ )); do [[ "$(alive33 "${p:-0}")" == yes ]] || break; sleep 0.1; done
    check "  $3 the background stack.sh was started (the cell is not vacuous)" "yes" "$([[ -n "$p" ]] && echo yes || echo no)"
    check "🔴 $3 it is gone" "no" "$(alive33 "${p:-0}")"
    check "🔴 $3 and it never went past its prompt (it did not go on to start a kernel)" "absent" "$([[ -e "$2" ]] && echo present || echo absent)"
}
BUSY33="ndtwin-lab: topo bridge could not start"
# the fabric verb finds a session that is not this run's (rc 5)
seed_found; clr31; touch "$FIX/ovs_marks"; rc_for ovs-topo-4host 1; err_for ovs-topo-4host "$BUSY31"
OUT="$(NDT_OWNER="$NOTE_OWNER" drive 'up_ovs 4')"
check "  33q a refused bring-up over a session that is not this run's is rc 5"  "5" "$(rc_of_out "$OUT")"
has   "  33q it says it stopped the background stack.sh"                  "stopped the background 'stack.sh up ovs'" "$OUT"
ovs33_after "$FIX/ovs33.pid" "$FIX/ovs33.proceeded" "33q busy refusal"
# the fabric verb fails for another reason (rc 1)
seed_found; clr31; touch "$FIX/ovs_marks"; rc_for ovs-topo-4host 1; err_for ovs-topo-4host "$BUSY33"
OUT="$(NDT_OWNER="$NOTE_OWNER" drive 'up_ovs 4')"
check "  33q a failed fabric verb is rc 1"                                "1" "$(rc_of_out "$OUT")"
ovs33_after "$FIX/ovs33.pid" "$FIX/ovs33.proceeded" "33q verb failure"
# the fabric has fewer hosts than asked
seed_found; clr31; touch "$FIX/ovs_marks"
OUT="$(NDT_OWNER="$NOTE_OWNER" FX_FABRIC_HOSTS=3 drive 'up_ovs 4')"
check "  33q a fabric of 3 hosts for 4 is rc 1"                           "1" "$(rc_of_out "$OUT")"
has   "  33q and says so"                                                  "fabric has 3 hosts, expected 4" "$OUT"
ovs33_after "$FIX/ovs33.pid" "$FIX/ovs33.proceeded" "33q host count"
# the host count is right and the processes are too few
seed_found; clr31; touch "$FIX/ovs_marks"; echo "0 5" > "$FIX/mn.seq"
OUT="$(NDT_OWNER="$NOTE_OWNER" drive 'up_ovs 4')"
check "  33q too few host/switch processes is rc 1"                       "1" "$(rc_of_out "$OUT")"
has   "  33q and says so"                                                  "fabric did not build: 5 host/switch processes" "$OUT"
ovs33_after "$FIX/ovs33.pid" "$FIX/ovs33.proceeded" "33q process count"
# the prompt is never reached while stack.sh is alive (the 32f machinery holds it before its banner; its own files are used here)
seed_found; clr31; rm -f "$FIX/ovs32.pid" "$FIX/ovs32.proceeded"
OUT="$(NDT_OWNER="$NOTE_OWNER" FX_BLOCK_OVS=1 FX_SYNC32="$FIX/p33.sync" drive 'up_ovs 4')"
check "  33q a stack.sh that never reaches its prompt is rc 1"            "1" "$(rc_of_out "$OUT")"
has   "  33q and says so"                                                  "Ryu never reached the Mininet prompt" "$OUT"
ovs33_after "$FIX/ovs32.pid" "$FIX/ovs32.proceeded" "33q no prompt"
rm -f "$FIX/ovs_marks" "$FIX/ovs33.pid" "$FIX/ovs33.proceeded" "$FIX/ovs32.pid" "$FIX/ovs32.proceeded" "$FIX/p33.sync" "$FIX/mn.seq"

# 33r. OVS, a session that is not this run's: a port of the stack this run stopped that is still held (or cannot be read) after the
# rollback's stages is something of this run's left running, and the rollback says so and names the command that stops it. The kernel
# was up before, this run started Ryu, `stack.sh stop ryu` answers 0, and the port is taken (or unreadable) once it has run.
# [Co-developed with claude code -- Adam]
STRANGER_OVS='ndt_port_open() { [[ "$1" == 8080 ]] && grep -q "^stop" "$FIX/stack.log" && return 0; return 1; }'
BLIND_OVS='ndt_port_open() { [[ "$1" == 8080 ]] && grep -q "^stop" "$FIX/stack.log" && return 2; return 1; }'
for v33 in held unreadable; do
    seed_found; clr31; rm -f "$FIX/spawned.pids"
    sp33_spawn kernel; K33="$SP33_PID"; hook33_desc ryu > "$FIX/stack.pre.hook"
    rc_for ovs-topo-4host 1; err_for ovs-topo-4host "$BUSY31"
    if [[ "$v33" == held ]]; then X33="$STRANGER_OVS"; else X33="$BLIND_OVS"; fi
    OUT="$(NDT_OWNER="$NOTE_OWNER" drive "$X33
up_ovs 4")"
    check "🔴 33r a port that is $v33 after Ryu was stopped: rc 1"          "1" "$(rc_of_out "$OUT")"
    if [[ "$v33" == held ]]; then has "  33r $v33: the port is named" "still held after the rollback's stages ran: 8080" "$OUT"
    else has "  33r $v33: the port is named" "could not re-read :8080" "$OUT"; fi
    has   "🔴 33r $v33: it says what is left of this run's"               "what is left of this run's: ryu." "$OUT"
    has   "🔴 33r $v33: and names the command that stops only that"       "to stop only that:  bash tools/test_workflow/stack.sh stop ryu" "$OUT"
    hasnt "🔴 33r $v33: it does not say nothing of this run's is running" "nothing of this run's is still running" "$OUT"
    check "  33r $v33: stack.sh was asked to stop Ryu once and not to bring the stack down" "1 0" "$(stackcalls33 'stop ryu$') $(stackcalls33 'down')"
    check "  33r $v33: the kernel from before is still running"          "yes" "$(alive33 "$K33")"
    sp33_kill
done

# 33s. `ndt help` and the user guide say what the third signal does over a session that is not this run's: the paragraph and the
# bullet that describe the abandoned rollback ('ndt down' finishes it, and it leaves the record) name the exception.
# [Co-developed with claude code -- Adam]
GUIDE33="${GUIDE_UNDER_TEST:-$HERE/../../doc/2026-11-05_user-guide.md}"
flat33() { tr '\n' ' ' | tr -s ' '; }
HELP_INT33="$(bash "$NDT" help 2>&1 | flat33 | sed -e 's/.*INTERRUPTING A BRING-UP//' -e 's/ signal to the process group.*//')"
GUIDE_INT33="$(flat33 < "$GUIDE33" | sed -e 's/.*- Interrupting a bring-up\.//' -e 's/ A signal to the process group.*//')"
has   "  33s ndt help: the paragraph is the one that says 'ndt down' finishes an abandoned rollback" "the third abandons it and says what is not undone ('ndt down' finishes that)" "$HELP_INT33"
has   "🔴 33s ndt help: over a session that is not this run's it names the stack command instead" "Over a topology session that is not this run's it names the stack command instead" "$HELP_INT33"
has   "🔴 33s ndt help: and says it writes no record"                      "writes no record" "$HELP_INT33"
has   "🔴 33s ndt help: the command is named only when there is one"       "names the stack command instead, when there is one ('ndt down' would end that session)" "$HELP_INT33"
has   "  33s the guide: the bullet is the one that says \`ndt down\` finishes an abandoned rollback" 'the third abandons it and says what it did not undo, and `ndt down` finishes that' "$GUIDE_INT33"
has   "🔴 33s the guide: over a session that is not this run's it names the stack command instead" "Over a topology session that is not this run's (the refusal described above) it names the stack command instead" "$GUIDE_INT33"
has   "🔴 33s the guide: and says it writes no record"                      "writes no record" "$GUIDE_INT33"
has   "🔴 33s the guide: the command is named only when there is one"       'names the stack command instead, when there is one, since `ndt down` would end that session' "$GUIDE_INT33"

# 33t. OVS: a failure after the background stack.sh was started leaves the components it registered (Ryu, started with `setsid ... &`, so
# its child) to the rollback's stack stage, which stops them by name and says so. Stopping stack.sh must not take Ryu down first: the
# stage would then find nothing alive, and the closing line would say nothing of this run's was taken down. The fake registers a real
# child of its own before the banner (stack.pre.hook); its `stop` says "stopped" only for a process that was alive.
# [Co-developed with claude code -- Adam]
for b33 in busy hosts; do
    seed_found; clr31; rm -f "$FIX/spawned.pids"
    sp33_spawn kernel; K33="$SP33_PID"; hook33_desc ryu > "$FIX/stack.pre.hook"
    if [[ "$b33" == busy ]]; then
        rc_for ovs-topo-4host 1; err_for ovs-topo-4host "$BUSY31"
        OUT="$(NDT_OWNER="$NOTE_OWNER" drive 'up_ovs 4')"; W33="rolled back: ryu taken down; left running (up before this 'ndt up'): kernel (pid $K33)"; E33=5
    else
        OUT="$(NDT_OWNER="$NOTE_OWNER" FX_FABRIC_HOSTS=3 drive 'up_ovs 4')"; W33="rolled back: ryu, fabric taken down; left running (up before this 'ndt up'): kernel (pid $K33)"; E33=1
    fi
    R33="$(last_spawned33)"
    check "  33t $b33: the bring-up ends rc $E33"                          "$E33" "$(rc_of_out "$OUT")"
    has   "🔴 33t $b33: the closing line says Ryu was taken down, and the kernel was left"  "$W33" "$OUT"
    has   "🔴 33t $b33: stack.sh's stop of Ryu reports it stopped"          "  stopped ryu" "$OUT"
    check "  33t $b33: stack.sh was asked to stop Ryu once and not to bring the stack down" "1 0" "$(stackcalls33 'stop ryu$') $(stackcalls33 'down')"
    check "  33t $b33: Ryu is gone and the kernel from before is not"      "no yes" "$(alive33 "${R33:-0}") $(alive33 "$K33")"
    sp33_kill
done

# 33i. OVS: a failed `ndt up ovs 4` puts the record and the note back (up_ovs took no snapshot before).
reset_fix; set33; rc_for stack_up 1; echo "0 14 0" > "$FIX/mn.seq"
OUT="$(NDT_OWNER=$NDT33 drive 'up_ovs 4')"; RB="$(rollback_part "$OUT")"
check "33i a failed 'ndt up ovs 4' is red"                                 "1" "$(rc_of_out "$OUT")"
check "🔴 33i the earlier record is back"                                  "$B_T" "$(bytes33 "$T33")"
check "🔴 33i and so is the claim note"                                    "$S0" "$(note33)"
has   "  the rollback was complete"                                        "rolled back: the machine is back to what it was before this 'ndt up'" "$RB"
unset33

# 33k. a fresh build that replaced a running fabric of another size: what the record described is not
# up, so it is cleared; the note says what is true instead of the old sentence.
reset_fix; set33; rc_for stack_up 1
OUT="$(NDT_OWNER=$NDT33 FX_TOPO_SESSION=1 FX_FABRIC_HOSTS=8 drive "$P4_FRESH
$SESS33
up_p4 4")"; RB="$(rollback_part "$OUT")"
check "🔴 33k the record is cleared, not put back over a fabric that is gone" "ABSENT" "$(bytes33 "$T33")"
has   "  and says why"                                                     "cleared the 'ndt up' target record" "$RB"
has   "🔴 33k the note names what was replaced"                            "replaced and not restored: bmv2 fabric (8 hosts)" "$(note33)"
hasnt "  and is not the old sentence"                                      "verified clean" "$(note33)"
unset33

# 33l. over a REUSED fabric the record goes back to the earlier run's, and the note says what it left.
reset_fix; set33; rc_for stack_up 1; rc_for stack_down 1; out_for stack_down "$STACK_DOWN_LIVE_P4"; mk_manifest 4
OUT="$(NDT_OWNER=$NDT33 FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 FX_HELD="30051: 9091:" drive 'up_p4 4')"; RB="$(rollback_part "$OUT")"
check "🔴 33l the earlier run's record is back over the fabric this run reused" "$B_T" "$(bytes33 "$T33")"
check "  33l the note is the one it was: everything this run stopped was its own" "$S0" "$(note33)"
unset33

# ==========================================================================================
section "32. an INT, TERM or HUP to 'ndt up' rolls back what it started, and says what it did not roll back"
# ==========================================================================================
# [Co-developed with claude code -- Adam]
# (Placed after section 33 because it drives the fixtures that section builds: its knobs, its package, its claim.)
# A SIGINT to the group at [2/3] ended `ndt up` where it stood: bmv2, the heartbeat, the proxy, the knobs and the
# claim note all stayed, and the next `ndt up` reused that fabric as if somebody had vouched for it. Now a bring-up
# holds INT, TERM and HUP traps from the moment it owns its marker, and a signal runs the rollback the failure
# branches use, then exits 130 / 143 / 129 (the EXIT trap releases the marker).
#
# Real processes: each cell runs the bring-up in a shell of its own session (setsid) with INT, TERM and HUP at their
# defaults (`env --default-signal`; a launcher that leaves INT ignored would make every cell vacuous, and each cell
# reads /proc/<pid>/status to say it did not). The fake stack.sh and the stubs say on a FIFO that they are blocked, and
# the cell reads that line (read -t, never a sleep) before it signals the process group. The launcher writes
# "exit <rc>" to the same FIFO when the shell ends. A cell that never gets a line says so and goes on; every blocked
# fake gives up on its own after 60 s, and a shell still alive at the end of a cell is killed by its exact pid.
#
# 🔴 THE EXIT CODE DISCRIMINATES LESS THAN IT LOOKS. A bash killed by SIGINT reports 130 to its parent too, so what is
# red against a ndt with no handler is the rollback's lines, sudo.log, stack.log and the files.
SYNC32="$FIX/p32.sync"; GO32="$FIX/p32.go"; PID32="$FIX/p32.pid"; OUT32="$FIX/p32.out"; READER32="$FIX/p32.reader"; RC32="$FIX/p32.rc"
P32=""; L32=""
# alive32 <pid> -- running and not a zombie (kill -0 answers for a zombie that has not been waited for)
alive32() { local l r; read -r l 2>/dev/null < "/proc/$1/stat" || { echo no; return; }; r="${l##*) }"; [[ "${r%% *}" == Z ]] && echo no || echo yes; }
# sigbit32 <pid> <SigIgn|SigCgt> <signal number> -- set or clear, from the kernel's own mask
sigbit32() { local m; m="$(sed -n "s/^$2:[[:space:]]*//p" "/proc/$1/status" 2>/dev/null)"; (( (0x${m:-0} >> ($3 - 1)) & 1 )) && echo set || echo clear; }
pgid32() { local l r; read -r l 2>/dev/null < "/proc/$1/stat" || return 1; r="${l##*) }"; set -- $r; echo "$3"; }
start32() {   # start32 <shell code> -- <code> runs, with the stubs, in a shell of its own session; PIPE32=1: that shell is a member of a pipeline whose other end is a `cat` in the same group
    local body
    rm -f "$SYNC32" "$GO32" "$PID32" "$OUT32" "$FIX/ovs32.pid" "$FIX/ovs32.proceeded"; mkfifo "$SYNC32" "$GO32"
    exec 7<>"$SYNC32"
    body="echo \$\$ > '$PID32'
source '$NDT' >/dev/null 2>&1
$STUBS
export FX_SYNC32='$SYNC32' FX_GO32='$GO32'
$1
echo \"RC=\$?\""
    rm -f "$READER32" "$READER32.told" "$READER32.log" "$RC32"
    if [[ "${PIPE32:-}" == hold ]]; then
        # [Co-developed with claude code -- Adam] PIPE32=hold: the reader ignores INT (as a pager does) and writes its pid to
        # READER32; the shell's own exit code goes to RC32 (the launcher's is the pipeline's).
        ( setsid env --default-signal=INT,TERM,HUP bash -c '{ bash -c "$1" 2>&1; echo "$?" > "$3"; } | bash -c "trap \"\" INT; echo \$\$ > \"\$0\"; exec cat" "$4" > "$2"' \
              _ "$body" "$OUT32" "$RC32" "$READER32" < /dev/null > /dev/null 2>&1
          echo "exit $?" 1<>"$SYNC32" ) &
    elif [[ -n "${PIPE32:-}" ]]; then
        ( setsid env --default-signal=INT,TERM,HUP bash -c 'bash -c "$1" 2>&1 | cat > "$2"' _ "$body" "$OUT32" < /dev/null > /dev/null 2>&1
          echo "exit $?" 1<>"$SYNC32" ) &
    else
        ( setsid env --default-signal=INT,TERM,HUP bash -c "$body" < /dev/null > "$OUT32" 2>&1
          echo "exit $?" 1<>"$SYNC32" ) &
    fi
    P32=""
}
read32() {   # read32 -- the next line on the sync FIFO into L32 (30 s at most)
    L32=""
    read -r -t 30 -u 7 L32 || { L32="<nothing within 30 s>"; return 1; }
}
learn32() { [[ -s "$PID32" ]] && P32="$(cat "$PID32")"; [[ -n "$P32" ]]; }
sig32() {   # sig32 <INT|TERM|HUP> -- the signal to the whole process group of the shell under test (PG32 when it is not its own leader)
    [[ -n "${PG32:-$P32}" ]] && kill -"$1" -- "-${PG32:-$P32}" 2>/dev/null
}
end32() {   # end32 -- close the sync FIFO; a shell that is still there is killed by its exact pid
    local p="$P32" o="" r=""; PG32=""
    [[ -s "$FIX/ovs32.pid" ]] && o="$(cat "$FIX/ovs32.pid")"
    [[ -s "$READER32" ]] && r="$(cat "$READER32")"
    [[ -n "$p" && "$(alive32 "$p")" == yes ]] && kill -KILL "$p" 2>/dev/null
    [[ -n "$o" && "$(alive32 "$o")" == yes ]] && kill -KILL "$o" 2>/dev/null
    [[ -n "$r" && "$(alive32 "$r")" == yes ]] && kill -KILL "$r" 2>/dev/null
    exec 7>&-; rm -f "$SYNC32" "$GO32" "$PID32"
    return 0
}
body32() { cat "$OUT32" 2>/dev/null; }
# premise32 <cell> -- the shell is its own group leader and INT is not ignored in it (the cell is not vacuous)
premise32() {
    check "  $1 the shell under test leads its own group (the signal reaches it and its commands)" "${PG32:-$P32}" "$(pgid32 "$P32")"
    check "🔴 $1 INT is not ignored in it (a launcher that left it ignored would make this cell pass for nothing)" "clear" "$(sigbit32 "$P32" SigIgn 2)"
}
five32() { printf '%s|%s|%s|%s|%s|%s\n' "$(bytes33 "$K_APP")" "$(bytes33 "$K_TEL")" "$(bytes33 "$K_HOST")" "$(bytes33 "$T33")" "$(note33)" "$([[ -e "$UM" ]] && echo marker || echo none)"; }
SIG32_CODE='export NDT_OWNER='"$NDT33"' FX_BLOCK_STACK_UP='"'$GO32'"' NDT_TELEMETRY=cooperative
'"$P4_FRESH"'
'"$APP33"'
NDT_APP_DIR='"$(printf '%q' "$PKG_Y")"'; cmd_up up_p4'
sudoseq32() { grep -oE ' (topo-start|topo-stop|cleanup)$' "$FIX/sudo.log" | tr -d ' ' | paste -sd' '; }
# [Co-developed with claude code -- Adam]
# hold32_at <function> -- shell code for a PIPE32=hold cell: the first time the rollback calls <function>, the reader of the
# output is sent TERM by its exact pid, and <function> runs only once that reader has exited (a bounded wait on its
# /proc entry, never a sleep). The reader is gone after the handler's output check and before <function>, on every run.
# READER32.log says what the reader was when the rollback reached <function>, and what it was when <function> began.
hold32_at() {
    printf '%s\n' 'eval "held32_$(declare -f '"$1"')"' \
'reader32_state() { local l r; read -r l 2>/dev/null < "/proc/$1/stat" || { echo gone; return 0; }; r="${l##*) }"; [[ "${r%% *}" == Z ]] && echo gone || echo alive; }' \
"$1"'() {
    if (( ${UP_ROLLING_BACK:-0} )) && [[ -s "'"$READER32"'" && ! -e "'"$READER32"'.told" ]]; then
        local r i; r="$(cat "'"$READER32"'")"; : > "'"$READER32"'.told"
        echo "at rollback: $(reader32_state "$r")" >> "'"$READER32"'.log"
        kill -TERM "$r" 2>/dev/null
        for (( i = 0; i < 200; i++ )); do [[ "$(reader32_state "$r")" == gone ]] && break; read -r -t 0.05 _ <>"$FX_GO32"; done
        echo "before '"$1"': $(reader32_state "$r")" >> "'"$READER32"'.log"
    fi
    held32_'"$1"' "$@"
}'
}
# wait_reader32 -- the reader's pid, once it has written it (5 s at most)
wait_reader32() { local i; for (( i = 0; i < 100; i++ )); do [[ -s "$READER32" ]] && break; read -r -t 0.05 _ <>"$GO32" || true; done; cat "$READER32" 2>/dev/null; }

# 32a. INT at [2/3], while stack.sh is bringing the proxy and the kernel up: everything is rolled back and put back
reset_fix; set33; clr31; BEFORE32="$(five32)"
start32 "$SIG32_CODE"
read32; check "  32a the bring-up reached stack.sh (the fabric is built, the files are written)" "stack up p4 blocked" "$L32"
learn32; premise32 32a
sig32 INT
read32; check "🔴 32a the shell ends, rc 130" "exit 130" "$L32"
OUT="$(body32)"
has   "🔴 32a the signal and where it came"                                "interrupted (SIGINT) at [2/3]" "$OUT"
has   "🔴 32a the rollback ran, over what was started"                      "this bring-up started: fabric stack" "$OUT"
has   "  32a the fabric stage ran"                                         "stopping the topology session" "$OUT"
has   "🔴 32a and the rollback finished: the machine is back to what it was" "rolled back: the machine is back to what it was before this 'ndt up'" "$OUT"
check "🔴 32a topo-start, then topo-stop, then cleanup, in that order (sudo.log)" "topo-start topo-stop cleanup" "$(sudoseq32)"
check "🔴 32a stack.sh was asked to bring the stack down"                    "yes" "$(grep -qx 'down' "$FIX/stack.log" && echo yes || echo no)"
check "🔴 32a the app knob, the telemetry knob, the host knob, up.target and the note are as they were, and the marker is gone" "$BEFORE32" "$(five32)"
has   "  32a the note's put-back is said"                                  "the note is back to what it was" "$OUT"
hasnt "  32a the run did not go on to [3/3]"                               "[3/3] verify" "$OUT"
end32; unset33

# 32b. TERM is 143 and HUP is 129: each says which it was
for SIG32 in TERM HUP; do
    reset_fix; set33; clr31
    start32 "$SIG32_CODE"
    read32; learn32; premise32 "32b SIG$SIG32:"
    sig32 "$SIG32"; read32
    case "$SIG32" in TERM) WANT32=143 ;; HUP) WANT32=129 ;; esac
    check "🔴 32b SIG$SIG32 ends the bring-up with $WANT32"                  "exit $WANT32" "$L32"
    OUT="$(body32)"
    has   "  32b and says it was SIG$SIG32"                                  "interrupted (SIG$SIG32) at [2/3]" "$OUT"
    has   "🔴 32b the rollback ran for it as well"                          "rolled back: the machine is back to what it was before this 'ndt up'" "$OUT"
    check "  32b and the marker is gone"                                    "absent" "$([[ -e "$UM" ]] && echo present || echo absent)"
    end32; unset33
done

# 32c. INT before anything was written (the app package's pre-flight): nothing to roll back, every file as it was
reset_fix; set33; clr31; BEFORE32="$(five32)"
start32 'export NDT_OWNER='"$NDT33"'
'"$P4_FRESH"'
app_package_mode() { echo ndtwin; }
app_pipeline_kind() { echo ndtwin; }
app_preflight() { echo "preflight blocked" 1<>"$FX_SYNC32"; read -r -t 60 _ <>"$FX_GO32"; return 0; }
NDT_APP_DIR='"$(printf '%q' "$PKG_Y")"'; cmd_up up_p4'
read32; check "  32c the bring-up is in the package's pre-flight" "preflight blocked" "$L32"
learn32; premise32 32c
check "  32c it holds its marker" "present" "$([[ -e "$UM" ]] && echo present || echo absent)"
sig32 INT; read32
check "  32c the shell ends, rc 130"                                       "exit 130" "$L32"
OUT="$(body32)"
has   "🔴 32c the signal and where it came: before [1/3]"                  "interrupted (SIGINT) at start" "$OUT"
has   "🔴 32c nothing had been started, and it says so"                     "nothing to roll back" "$OUT"
hasnt "  32c and there is no rollback block"                               "this bring-up started" "$OUT"
check "🔴 32c the five files and the note are as they were, and the marker is gone" "$BEFORE32" "$(five32)"
check "  32c nothing was started (sudo.log, stack.log)"                    "0|0" "$(grep -c ' topo-' "$FIX/sudo.log" || true)|$(grep -c . "$FIX/stack.log" || true)"
end32; unset33

# 32d. INT at the last step ([3/3] verify): nothing is rolled back; the run says it was not verified
reset_fix; set33; clr31
start32 'export NDT_OWNER='"$NDT33"'
'"$P4_FRESH"'
verify_p4() { echo "verify blocked" 1<>"$FX_SYNC32"; read -r -t 60 _ <>"$FX_GO32"; return 0; }
cmd_up up_p4 4'
read32; check "  32d the bring-up is at [3/3], verifying" "verify blocked" "$L32"
learn32; premise32 32d
sig32 INT; read32
check "  32d the shell ends, rc 130"                                       "exit 130" "$L32"
OUT="$(body32)"
has   "  32d the signal and where it came"                                 "interrupted (SIGINT) at [3/3]" "$OUT"
has   "🔴 32d it says the lab is up and was not verified"                  "up, NOT verified -- interrupted during [3/3]" "$OUT"
hasnt "🔴 32d and it did not roll back"                                    "rollback" "$OUT"
check "🔴 32d no topo-stop, no cleanup: the fabric was left alone"          "0" "$(grep -cE ' (topo-stop|cleanup)$' "$FIX/sudo.log" || true)"
check "🔴 32d and stack.sh was not asked to stop anything"                  "0" "$(grep -cE '^(down|stop)' "$FIX/stack.log" || true)"
has   "🔴 32d the claim note says what is true"                            "(interrupted during verify, not verified)" "$(note33)"
has   "  32d and is still the sentence of this run"                        "in use: ndt up p4 4 at " "$(note33)"
check "  32d the up.target record of what was built is kept"                "no" "$([[ "$(bytes33 "$T33")" == "$B_T" ]] && echo yes || echo no)"
check "  32d and the marker is gone"                                        "absent" "$([[ -e "$UM" ]] && echo present || echo absent)"
end32; unset33

# 32e. a second signal during the rollback: one line, and the rollback goes on (what it was in is reported as not done)
reset_fix; set33; clr31
start32 'export NDT_OWNER='"$NDT33"' FX_BLOCK_STACK_UP='"'$GO32'"' FX_BLOCK_STACK_DOWN='"'$GO32'"'
'"$P4_FRESH"'
cmd_up up_p4 4'
read32; check "  32e the bring-up is at stack.sh" "stack up p4 blocked" "$L32"
learn32; premise32 32e
sig32 INT
read32; check "  32e the rollback is in its stack stage, waiting on stack.sh down" "stack down blocked" "$L32"
sig32 INT
read32; check "🔴 32e the shell ends, rc 130, after the second signal" "exit 130" "$L32"
OUT="$(body32)"
has   "🔴 32e the second signal is said, and that the rollback goes on"      "still rolling back" "$OUT"
has   "🔴 32e and that one more signal abandons it"                         "1 more signal abandons the rollback" "$OUT"
hasnt "  32e and does not say the step was cut short (the signal may have come to the pid alone)" "was cut short" "$OUT"
has   "  32e at the rollback, not at [2/3]"                                 "interrupted (SIGINT) at rollback" "$OUT"
check "🔴 32e the fabric stage still ran: topo-stop and cleanup follow"     "topo-start topo-stop cleanup" "$(sudoseq32)"
has   "🔴 32e the stage that was cut short is reported as not done"         "stack.sh down exited 130" "$OUT"
has   "🔴 32e and the rollback ends INCOMPLETE"                            "rollback INCOMPLETE" "$OUT"
hasnt "  32e never 'back to what it was'"                                   "the machine is back to what it was" "$OUT"
hasnt "  32e and it was not abandoned (two signals are not three)"          "ABANDONED" "$OUT"
has   "  32e the note says INCOMPLETE"                                      "the rollback is INCOMPLETE" "$(note33)"
check "  32e the marker is gone"                                            "absent" "$([[ -e "$UM" ]] && echo present || echo absent)"
end32; unset33

# 32e2. the third signal of the run abandons the rollback, and says what it did not undo
reset_fix; set33; clr31
start32 'export NDT_OWNER='"$NDT33"' FX_BLOCK_STACK_UP='"'$GO32'"'
'"$P4_FRESH"'
eval "fx_$(declare -f stack_down_lines)"
stack_down_lines() {
    local n=0
    while (( n < 4 )); do
        bash -c '"'"'echo "stack stage reached $1" 1<>"$FX_SYNC32"; read -r -t 30 _ <>"$FX_GO32"'"'"' _ "$n"
        n=$(( n + 1 ))
    done
    fx_stack_down_lines "$@"
}
cmd_up up_p4 4'
read32; learn32; premise32 32e2
sig32 INT
read32; check "  32e2 the rollback is in its stack stage"                   "stack stage reached 0" "$L32"
sig32 INT
read32; check "🔴 32e2 the second signal was handled and the rollback was still in that stage" "stack stage reached 1" "$L32"
sig32 INT
read32; check "🔴 32e2 the third ends the shell, rc 130"                    "exit 130" "$L32"
OUT="$(body32)"
has   "🔴 32e2 the rollback is abandoned at the stage it was in, naming what is not undone" "rollback ABANDONED at stack; not undone: fabric" "$OUT"
check "🔴 32e2 it never reached the fabric stage"                           "0" "$(grep -cE ' (topo-stop|cleanup)$' "$FIX/sudo.log" || true)"
has   "🔴 32e2 the note says so, and what to run"                          "rollback abandoned at stack -- run 'ndt down'" "$(note33)"
check "🔴 32e2 up.target is kept: the fabric it describes may still be up"   "no" "$([[ "$(bytes33 "$T33")" == "$B_T" ]] && echo yes || echo no)"
check "  32e2 and the marker is gone"                                       "absent" "$([[ -e "$UM" ]] && echo present || echo absent)"
end32; unset33

# 32e4. the third signal abandons a rollback over a topology session that is not this run's: it does not send the operator to
# 'ndt down' (which would stop that session), names the stack command, and writes no unfinished record (no fabric was built)
# [Co-developed with claude code -- Adam]
reset_fix; set33; clr31; rc_for ovs-topo-4host 1; err_for ovs-topo-4host "$BUSY31"; rm -f "$FIX/.test_run/up.unfinished"
start32 'export NDT_OWNER='"$NDT33"'
eval "fx_$(declare -f stack_down_lines)"
stack_down_lines() {
    local n=0
    while (( n < 4 )); do
        bash -c '"'"'echo "stack stage reached $1" 1<>"$FX_SYNC32"; read -r -t 30 _ <>"$FX_GO32"'"'"' _ "$n"
        n=$(( n + 1 ))
    done
    fx_stack_down_lines "$@"
}
cmd_up up_ovs 4'
read32; learn32; premise32 32e4
check "  32e4 the rollback of the refusal is in its stack stage"             "stack stage reached 0" "$L32"
sig32 INT
read32; check "  32e4 the first signal was handled and the rollback was still in that stage" "stack stage reached 1" "$L32"
sig32 INT
read32; check "  32e4 so was the second"                                    "stack stage reached 2" "$L32"
sig32 INT
read32; check "  32e4 the third ends the shell, rc 130"                      "exit 130" "$L32"
OUT="$(body32)"
has   "  32e4 the rollback is abandoned at the stack"                       "rollback ABANDONED at stack" "$OUT"
hasnt "🔴 32e4 it does not send the operator to 'ndt down' to finish it"    "finish it by hand:  ndt down" "$OUT"
has   "🔴 32e4 it names the command that stops only what is left of this run's" "to stop only what is left of this run's:  bash tools/test_workflow/stack.sh down" "$OUT"
has   "🔴 32e4 and says 'ndt down' would also stop the session that is not this run's" "'ndt down' would also stop the topology session that is not this run's" "$OUT"
check "🔴 32e4 no unfinished record: this run built no fabric"             "absent" "$([[ -e "$UNF31" ]] && echo present || echo absent)"
has   "  32e4 and it says so"                                              "not recorded: this run built no fabric" "$OUT"
hasnt "🔴 32e4 the note does not tell the operator to run 'ndt down'"       "run 'ndt down'" "$(note33)"
has   "  32e4 it says the session that is there is not this run's"         "the topology session that is there is not this run's" "$(note33)"
check "🔴 32e4 the session that is there was not stopped"                  "0" "$(grep -cE ' (topo-stop|cleanup)$' "$FIX/sudo.log" || true)"
end32; unset33

# 32e5. the same abandon, with the kernel up before this run and the signals arriving BEFORE the rollback has sorted the stack into
# this run's and the rest: nothing of the stack is known to be this run's yet, so no stack command is named (`stack.sh stop` with
# no name is a usage error, and `stack.sh down` would stop the kernel that was up before). The stack stage is open, so the
# advice does have a place to name one.
# [Co-developed with claude code -- Adam]
reset_fix; set33; clr31; rc_for ovs-topo-4host 1; err_for ovs-topo-4host "$BUSY31"; rm -f "$FIX/.test_run/up.unfinished" "$FIX/spawned.pids"
sp33_spawn kernel; K33="$SP33_PID"; hook33_desc ryu > "$FIX/stack.pre.hook"
start32 'export NDT_OWNER='"$NDT33"'
eval "fx_$(declare -f knob_restore)"
knob_restore() {
    local n=0
    while (( n < 4 )); do
        bash -c '"'"'echo "before the sort $1" 1<>"$FX_SYNC32"; read -r -t 30 _ <>"$FX_GO32"'"'"' _ "$n"
        n=$(( n + 1 ))
    done
    fx_knob_restore "$@"
}
cmd_up up_ovs 4'
read32; learn32; premise32 32e5
check "  32e5 the rollback of the refusal has not sorted the stack yet"      "before the sort 0" "$L32"
sig32 INT
read32; check "  32e5 the first signal was handled and the rollback was still there" "before the sort 1" "$L32"
sig32 INT
read32; check "  32e5 so was the second"                                    "before the sort 2" "$L32"
sig32 INT
read32; check "  32e5 the third ends the shell, rc 130"                      "exit 130" "$L32"
OUT="$(body32)"
has   "  32e5 the rollback is abandoned"                                    "rollback ABANDONED at" "$OUT"
has   "  32e5 it says 'ndt down' would also stop the session that is not this run's" "'ndt down' would also stop the topology session that is not this run's" "$OUT"
hasnt "🔴 32e5 it names no 'stack.sh stop' (no part of the stack is known to be this run's)" "stack.sh stop" "$OUT"
hasnt "🔴 32e5 and no 'stack.sh down' (the kernel from before would go with it)"  "stack.sh down" "$OUT"
check "  32e5 stack.sh was not asked to do anything after the launch"     "0" "$(grep -cE '^(stop|down)' "$FIX/stack.log" || true)"
check "  32e5 the kernel from before is still running"                    "yes" "$(alive33 "$K33")"
end32; sp33_kill; unset33

# 32e6. ... and the signals arriving in the stack stage, after the sort: this run's part (Ryu) is known, and the command stops only it.
# [Co-developed with claude code -- Adam]
reset_fix; set33; clr31; rc_for ovs-topo-4host 1; err_for ovs-topo-4host "$BUSY31"; rm -f "$FIX/.test_run/up.unfinished" "$FIX/spawned.pids"
sp33_spawn kernel; K33="$SP33_PID"; hook33_desc ryu > "$FIX/stack.pre.hook"
start32 'export NDT_OWNER='"$NDT33"'
eval "fx_$(declare -f stack_down_lines)"
stack_down_lines() {
    local n=0
    while (( n < 4 )); do
        bash -c '"'"'echo "stack stage reached $1" 1<>"$FX_SYNC32"; read -r -t 30 _ <>"$FX_GO32"'"'"' _ "$n"
        n=$(( n + 1 ))
    done
    fx_stack_down_lines "$@"
}
cmd_up up_ovs 4'
read32; learn32; premise32 32e6
check "  32e6 the rollback of the refusal is in its stack stage"            "stack stage reached 0" "$L32"
sig32 INT
read32; check "  32e6 the first signal was handled"                          "stack stage reached 1" "$L32"
sig32 INT
read32; check "  32e6 so was the second"                                    "stack stage reached 2" "$L32"
sig32 INT
read32; check "  32e6 the third ends the shell, rc 130"                      "exit 130" "$L32"
OUT="$(body32)"
has   "  32e6 the rollback is abandoned at the stack"                       "rollback ABANDONED at stack" "$OUT"
has   "🔴 32e6 it names the command that stops only this run's part"        "to stop only what is left of this run's:  bash tools/test_workflow/stack.sh stop ryu" "$OUT"
hasnt "🔴 32e6 and not 'stack.sh down' (the kernel from before would go with it)" "stack.sh down" "$OUT"
check "  32e6 stack.sh was asked to stop Ryu, and nothing else"            "1 0" "$(stackcalls33 'stop ryu$') $(stackcalls33 'down')"
check "  32e6 the kernel from before is still running"                    "yes" "$(alive33 "$K33")"
end32; sp33_kill; unset33

# 32e7. ... and the signals arriving after the sort and before the stack stage stops anything: Ryu, this run's own child of the stack.sh that
# was stopped when the verb failed, is still running, so "what is left of this run's" is true, and the command that stops it is named.
# [Co-developed with claude code -- Adam]
reset_fix; set33; clr31; rc_for ovs-topo-4host 1; err_for ovs-topo-4host "$BUSY31"; rm -f "$FIX/.test_run/up.unfinished" "$FIX/spawned.pids"
sp33_spawn kernel; K33="$SP33_PID"; hook33_desc ryu > "$FIX/stack.pre.hook"
start32 'export NDT_OWNER='"$NDT33"'
eval "fx_$(declare -f rollback_stack_classify)"
rollback_stack_classify() {
    fx_rollback_stack_classify "$@"
    local n=0
    while (( n < 4 )); do
        bash -c '"'"'echo "after the sort $1" 1<>"$FX_SYNC32"; read -r -t 30 _ <>"$FX_GO32"'"'"' _ "$n"
        n=$(( n + 1 ))
    done
}
cmd_up up_ovs 4'
read32; learn32; premise32 32e7
check "  32e7 the rollback of the refusal has sorted the stack and has stopped nothing" "after the sort 0" "$L32"
R32="$(cat "$FIX/.test_run/pids/ryu.pid" 2>/dev/null)"
sig32 INT
read32; check "  32e7 the first signal was handled"                          "after the sort 1" "$L32"
sig32 INT
read32; check "  32e7 so was the second"                                    "after the sort 2" "$L32"
sig32 INT
read32; check "  32e7 the third ends the shell, rc 130"                      "exit 130" "$L32"
OUT="$(body32)"
check "🔴 32e7 Ryu, registered by the stack.sh that was stopped, is still running (it is the rollback's to stop)" "yes" "$(alive32 "${R32:-0}")"
has   "🔴 32e7 the command that stops only what is left of this run's is named" "to stop only what is left of this run's:  bash tools/test_workflow/stack.sh stop ryu" "$OUT"
check "  32e7 stack.sh was not asked to stop or bring down anything"       "0" "$(grep -cE '^(stop|down)' "$FIX/stack.log" || true)"
check "  32e7 the kernel from before is still running"                    "yes" "$(alive33 "$K33")"
end32; sp33_kill; unset33

# 32f. the OVS plane: a signal to ndt's pid alone does not reach its background stack.sh; the handler stops it, so it
# does not go on to start a kernel when the FIFO that answers its prompt ends. (A group signal would reach both: this
# bash does not make the `( ... ) &` child ignore INT, measured, so the pid form is the one that leaves it running.)
reset_fix; set33; clr31; echo "0 14 0" > "$FIX/mn.seq"; rm -rf "$FIX/tmp32"; mkdir -p "$FIX/tmp32"
start32 'export NDT_OWNER='"$NDT33"' FX_BLOCK_OVS='"'$GO32'"' TMPDIR='"'$FIX/tmp32'"'
sleep() { [[ -s "$FIX/ovs32.pid" ]] || return 0; echo "up_ovs waits for the prompt" 1<>"$FX_SYNC32"; read -r -t 30 _ <>"$FX_GO32"; }
cmd_up up_ovs 4'
read32; L32A="$L32"; read32; L32B="$L32"
check "  32f the background stack.sh is started and the bring-up waits for its prompt" "stack up ovs blocked|up_ovs waits for the prompt" "$(printf '%s\n%s\n' "$L32A" "$L32B" | sort | paste -sd'|')"
learn32; premise32 32f
OVSPID32="$(cat "$FIX/ovs32.pid" 2>/dev/null)"
check "  32f the background stack.sh is running, in the same group as the shell under test (so only a pid signal leaves it out)" "yes|$P32" "$(alive32 "${OVSPID32:-0}")|$(pgid32 "${OVSPID32:-0}")"
check "  32f and its FIFO and output file exist while it runs"              "2" "$(ls "$FIX/tmp32" | grep -cE '^ndt_ovs_(in|out)\.' || true)"
[[ -n "$P32" ]] && kill -TERM "$P32" 2>/dev/null; read32
check "  32f the shell ends, rc 143"                                       "exit 143" "$L32"
OUT="$(body32)"
has   "  32f the signal and where it came"                                 "interrupted (SIGTERM) at [1/4]" "$OUT"
check "🔴 32f the background stack.sh is gone"                             "no" "$(alive32 "${OVSPID32:-0}")"
check "🔴 32f and it did not go on to start a kernel when its prompt ended" "absent" "$([[ -e "$FIX/ovs32.proceeded" ]] && echo present || echo absent)"
check "🔴 32f its FIFO and output file are removed"                         "0" "$(ls "$FIX/tmp32" | grep -cE '^ndt_ovs_(in|out)\.' || true)"
has   "  32f the rollback ran over what was started"                       "this bring-up started: stack" "$OUT"
check "  32f stack.sh was asked to bring the stack down"                    "yes" "$(grep -qx 'down' "$FIX/stack.log" && echo yes || echo no)"
check "  32f and the marker is gone"                                       "absent" "$([[ -e "$UM" ]] && echo present || echo absent)"
end32; unset33; rm -rf "$FIX/tmp32"

# 32g. 'ndt down' interrupted: it says where it stopped, writes that into the note, and goes neither forward nor back
reset_fix; set33; clr31; rm -f "$DM"
start32 'export NDT_OWNER='"$NDT33"' FX_BLOCK_STACK_DOWN='"'$GO32'"'
cmd_down'
read32; check "  32g the teardown is at [1/3], waiting on stack.sh down" "stack down blocked" "$L32"
learn32; premise32 32g
check "  32g it holds its marker"                                          "present" "$([[ -e "$DM" ]] && echo present || echo absent)"
sig32 INT; read32
check "  32g the shell ends, rc 130"                                       "exit 130" "$L32"
OUT="$(body32)"
has   "🔴 32g it says where it stopped, and that the verb can be run again" "interrupted (SIGINT) at [1/3]; 'ndt down' is idempotent: run it again" "$OUT"
check "🔴 32g it did not go on: no topology stop, no sweep"                 "0" "$(grep -cE ' (topo-stop|cleanup)$' "$FIX/sudo.log" || true)"
has   "🔴 32g the note says the teardown was interrupted, and where"       "interrupted at [1/3]" "$(note33)"
hasnt "  32g and is no longer the note of the earlier run"                  "verified clean" "$(note33)"
check "🔴 32g the teardown's marker is released"                            "absent" "$([[ -e "$DM" ]] && echo present || echo absent)"
end32; unset33

# 32j. Ctrl-C ends the `tee` or pager the output goes to as well: the handler still rolls back (a write to the dead
# reader is a SIGPIPE, which would end it at its first line)
reset_fix; set33; clr31; BEFORE32="$(five32)"
PIPE32=1 start32 "$SIG32_CODE"
read32; check "  32j the bring-up reached stack.sh, its output going through a cat of the same group" "stack up p4 blocked" "$L32"
learn32; PG32="$(pgid32 "$P32")"; premise32 32j
sig32 INT; read32
# the launcher's shell ends when the group leader does; the bring-up is a member of the pipeline and may still be rolling back
for _w32 in $(seq 1 60); do [[ -e "$UM" ]] || break; read -r -t 0.5 -u 7 _ || true; done
check "🔴 32j the rollback ran although the reader of its output was gone: topo-start, topo-stop, cleanup" "topo-start topo-stop cleanup" "$(sudoseq32)"
check "🔴 32j and the files, the note and the marker are as they were" "$BEFORE32" "$(five32)"
end32; unset33

# 32k. the same for 'ndt down': its handler writes the note and releases the marker with the reader of its output gone
reset_fix; set33; clr31; rm -f "$DM"
PIPE32=1 start32 'export NDT_OWNER='"$NDT33"' FX_BLOCK_STACK_DOWN='"'$GO32'"'
cmd_down'
read32; check "  32k the teardown is at [1/3], its output going through a cat of the same group" "stack down blocked" "$L32"
learn32; PG32="$(pgid32 "$P32")"; premise32 32k
sig32 INT; read32
for _w32 in $(seq 1 60); do [[ -e "$DM" ]] || break; read -r -t 0.5 -u 7 _ || true; done
has   "🔴 32k the note says the teardown was interrupted although the reader of its output was gone" "interrupted at [1/3]" "$(note33)"
check "🔴 32k and its marker is released"                                   "absent" "$([[ -e "$DM" ]] && echo present || echo absent)"
end32; unset33

# [Co-developed with claude code -- Adam]
# 32j2. the reader outlives the INT (a pager) and goes away once the handler is past its output check, before the first
# put-back: every line after that is lost (EPIPE), and the rollback is still complete -- the files, the note and the marker
# as they were, no unfinished record, the same exit code as with a live reader.
reset_fix; set33; clr31; rm -f "$FIX/.test_run/up.unfinished"; BEFORE32="$(five32)"
PIPE32=hold start32 "$(hold32_at knob_restore)
$SIG32_CODE"
read32; check "  32j2 the bring-up reached stack.sh, its output going through a reader of the same group" "stack up p4 blocked" "$L32"
learn32; PG32="$(pgid32 "$P32")"; premise32 32j2
RD32="$(wait_reader32)"
check "🔴 32j2 the reader ignores INT, so it outlives the signal (the cell is not vacuous)" "set" "$(sigbit32 "${RD32:-0}" SigIgn 2)"
sig32 INT; read32
for _w32 in $(seq 1 60); do [[ -e "$UM" ]] || break; read -r -t 0.5 -u 7 _ || true; done
check "🔴 32j2 the reader was alive when the rollback reached knob_restore, past the output check, and gone before it ran" "at rollback: alive|before knob_restore: gone" "$(paste -sd'|' "$READER32.log" 2>/dev/null)"
check "🔴 32j2 the rollback ran: topo-start, topo-stop, cleanup"            "topo-start topo-stop cleanup" "$(sudoseq32)"
check "🔴 32j2 and the files, the note and the marker are as they were"     "$BEFORE32" "$(five32)"
hasnt "🔴 32j2 the note does not call the rollback INCOMPLETE"              "INCOMPLETE" "$(note33)"
check "🔴 32j2 no unfinished record is left"                                "absent" "$([[ -e "$FIX/.test_run/up.unfinished" ]] && echo present || echo absent)"
check "🔴 32j2 the shell under test exits 130, as with a live reader"       "130" "$(cat "$RC32" 2>/dev/null)"
end32; unset33

# 32j3. the same with the reader gone just after the rollback has decided it is complete, before it puts back up.target
# and the note.
reset_fix; set33; clr31; rm -f "$FIX/.test_run/up.unfinished"; BEFORE32="$(five32)"
PIPE32=hold start32 "$(hold32_at rollback_record_back)
$SIG32_CODE"
read32; check "  32j3 the bring-up reached stack.sh, its output going through a reader of the same group" "stack up p4 blocked" "$L32"
learn32; PG32="$(pgid32 "$P32")"; premise32 32j3
RD32="$(wait_reader32)"
check "🔴 32j3 the reader ignores INT, so it outlives the signal (the cell is not vacuous)" "set" "$(sigbit32 "${RD32:-0}" SigIgn 2)"
sig32 INT; read32
for _w32 in $(seq 1 60); do [[ -e "$UM" ]] || break; read -r -t 0.5 -u 7 _ || true; done
check "🔴 32j3 the reader was alive when the rollback reached rollback_record_back, and gone before it ran" "at rollback: alive|before rollback_record_back: gone" "$(paste -sd'|' "$READER32.log" 2>/dev/null)"
check "🔴 32j3 the rollback ran: topo-start, topo-stop, cleanup"            "topo-start topo-stop cleanup" "$(sudoseq32)"
check "🔴 32j3 and the files, the note and the marker are as they were"     "$BEFORE32" "$(five32)"
hasnt "🔴 32j3 the note does not call the rollback INCOMPLETE"              "INCOMPLETE" "$(note33)"
check "🔴 32j3 no unfinished record is left"                                "absent" "$([[ -e "$FIX/.test_run/up.unfinished" ]] && echo present || echo absent)"
check "🔴 32j3 the shell under test exits 130, as with a live reader"       "130" "$(cat "$RC32" 2>/dev/null)"
end32; unset33

# 32l. INT while the old fabric's session is being stopped (the rebuild's replace window): the fabric stage runs and
# finishes the teardown the run began, and the note names the fabric that was replaced. (The hook sits in topo-stop, which
# ndt calls with its output sent to /dev/null; a stub function runs the handler inside that redirect, so what the handler
# prints is not read here -- 32m does that, one call earlier.)
reset_fix; set33; clr31; rm -f "$FIX/topo.stop.held"
start32 'export NDT_OWNER='"$NDT33"' FX_TOPO_SESSION=1 FX_FABRIC_HOSTS=8 FX_BLOCK_TOPO_STOP='"'$GO32'"'
'"$P4_FRESH"'
'"$SESS33"'
cmd_up up_p4 4'
read32; check "  32l the rebuild is stopping the old session" "at topo-stop" "$L32"
learn32; premise32 32l
sig32 INT; read32
check "  32l the shell ends, rc 130"                                       "exit 130" "$L32"
check "🔴 32l the fabric stage finished the teardown: topo-stop, topo-stop, cleanup" "topo-stop topo-stop cleanup" "$(sudoseq32)"
has   "🔴 32l the note names the fabric that was replaced"                 "replaced and not restored: bmv2 fabric (8 hosts)" "$(note33)"
check "  32l the record of the old fabric is not left over a fabric that is gone" "ABSENT" "$(bytes33 "$T33")"
check "  32l and the marker is gone"                                       "absent" "$([[ -e "$UM" ]] && echo present || echo absent)"
end32; unset33

# 32m. the same window, one call earlier (the old fabric's heartbeat is being stopped): what the handler prints
reset_fix; set33; clr31
start32 'export NDT_OWNER='"$NDT33"' FX_TOPO_SESSION=1 FX_FABRIC_HOSTS=8
'"$P4_FRESH"'
'"$SESS33"'
heartbeat_stop_step() { echo "at heartbeat stop" 1<>"$FX_SYNC32"; read -r -t 60 _ <>"$FX_GO32"; HB_STEP_STOPPED=0; return 0; }
cmd_up up_p4 4'
read32; check "  32m the rebuild is stopping the old fabric's heartbeat" "at heartbeat stop" "$L32"
learn32; premise32 32m
sig32 INT; read32
check "  32m the shell ends, rc 130"                                       "exit 130" "$L32"
OUT="$(body32)"
has   "  32m the signal and where it came"                                 "interrupted (SIGINT) at [1/3]" "$OUT"
hasnt "🔴 32m it does not say nothing had changed over a fabric it had begun to replace" "had not changed the machine yet" "$OUT"
has   "🔴 32m it names the fabric it replaced"                             "replaced and not restored: bmv2 fabric (8 hosts)" "$OUT"
check "🔴 32m and the fabric stage ran: topo-stop, cleanup"                 "topo-stop cleanup" "$(sudoseq32)"
end32; unset33

# 32e3. a signal during a rollback that a FAILURE started takes the same path: said, and the rollback goes on
reset_fix; set33; clr31; rc_for stack_up 1
start32 'export NDT_OWNER='"$NDT33"' FX_BLOCK_STACK_DOWN='"'$GO32'"'
'"$P4_FRESH"'
cmd_up up_p4 4'
read32; check "  32e3 stack.sh up failed and the rollback is waiting on stack.sh down" "stack down blocked" "$L32"
learn32; premise32 32e3
check "  32e3 the marker says the bring-up is rolling back"                 "rollback" "$(sed -n 's/^phase=//p' "$UM" 2>/dev/null)"
sig32 INT
read32; check "🔴 32e3 the bring-up ends by returning its own rc (1), not by a second rollback and exit 130" "exit 0" "$L32"
OUT="$(body32)"
has   "🔴 32e3 the signal is said, and that the rollback goes on"           "still rolling back" "$OUT"
has   "🔴 32e3 and that two more signals abandon it (this was the first of the run)" "2 more signals abandon the rollback" "$OUT"
check "🔴 32e3 and the rc it returned is the failure's"                      "RC=1" "$(grep -a '^RC=' <<<"$OUT" | tail -1)"
check "  32e3 the rollback ran once: one 'this bring-up started' line"      "1" "$(grep -c 'this bring-up started' <<<"$OUT")"
check "  32e3 and the marker is gone"                                       "absent" "$([[ -e "$UM" ]] && echo present || echo absent)"
end32; unset33

# 32h. nothing is trapped when ndt is only sourced, and the traps are taken off again when the bring-up returns
reset_fix; clr31
OUT="$(drive "echo \"SOURCED=[\$(trap -p INT TERM HUP)]\"
$P4_FRESH
cmd_up up_p4 4 >/dev/null; echo \"AFTER=[\$(trap -p INT TERM HUP EXIT)]\"")"
has   "🔴 32h sourcing ndt installs no INT, TERM or HUP trap"             "SOURCED=[]" "$OUT"
has   "🔴 32h and a bring-up that returns leaves none behind, nor an exit trap" "AFTER=[]" "$OUT"
OUT="$(drive "trap 'echo mine' INT; trap 'echo bye' EXIT
$P4_FRESH
cmd_up up_p4 4 >/dev/null; echo \"AFTER=[\$(trap -p INT EXIT | tr '\n' ' ')]\"")"
has   "  32h a trap the caller had on INT comes back"                       "trap -- 'echo mine' SIGINT" "$OUT"
has   "  32h and so does its exit trap"                                     "trap -- 'echo bye' EXIT" "$OUT"
clr31

# 32i. INT at the OVS plane's last step ([4/4]): the same answer as P4's [3/3]
reset_fix; set33; clr31; echo "0 14 0" > "$FIX/mn.seq"
start32 'export NDT_OWNER='"$NDT33"'
curl() { echo "ovs verify blocked" 1<>"$FX_SYNC32"; read -r -t 60 _ <>"$FX_GO32"; return 1; }
cmd_up up_ovs 4'
read32; check "  32i the OVS bring-up is at its last step" "ovs verify blocked" "$L32"
learn32; premise32 32i
sig32 INT; read32
check "  32i the shell ends, rc 130"                                       "exit 130" "$L32"
OUT="$(body32)"
has   "🔴 32i it says the lab is up and was not verified"                  "up, NOT verified -- interrupted during [4/4]" "$OUT"
hasnt "🔴 32i and it did not roll back"                                    "rollback" "$OUT"
check "  32i stack.sh was not asked to stop anything"                       "0" "$(grep -cE '^(down|stop)' "$FIX/stack.log" || true)"
end32; unset33

# ==========================================================================================
section "34. a running P4 fabric is reused only when it was built from the inputs this run would build it from"
# [Co-developed with claude code -- Adam]
# 🔴 THE SAME COUNTS DO NOT MAKE THE SAME FABRIC. `ndt up p4` used to reuse a running fabric when the
# topo session and the switch and host counts matched, whatever it was built from: a package edited in
# place, a different package of the same size, or another telemetry source got the old fabric. The
# three readings the decision asks (what this run would build, how the running fabric compares, which
# id it has) are functions of their own, answered here by FX_FABRIC_IDENTITY, FX_WANTED and
# FX_FABRIC_ID; the real ones are the subject of p4_proxy/tests (the identity, the record, the reader).
sudo_calls() { grep -c "^[a-z-]*ndtwin-lab $1\|^installed-ndtwin-lab $1" "$FIX/sudo.log"; }

# 34a. match: the fabric is kept, nothing is stopped or started, and the reading was taken once
reset_fix
OUT="$(FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 drive 'up_p4 4')"
check "🔴 34a a fabric that matches is reused"                           "0" "$(rc_of_out "$OUT")"
has   "  34a and says so"                                                 "already up: 10 switches, 4 hosts, reusing" "$OUT"
hasnt "  34a without a word about rebuilding"                             "rebuilding it" "$OUT"
check "  34a the topology was neither stopped nor started"               "0 0" "$(sudo_calls topo-stop) $(sudo_calls topo-start)"
check "  34a the running fabric was compared once, against this run's inputs" "1" "$(grep -c '^running ' "$FIX/identity.calls")"
has   "  34a the inputs it asked for are this run's host count and the default word" "wanted app= hosts=4 word=auto" "$(cat "$FIX/identity.calls")"

# 34b. differ: rebuilt, and the line names what differs
reset_fix
OUT="$(FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 FX_FABRIC_IDENTITY='differ entries/s1,links' drive 'up_p4 4')"
check "🔴 34b a fabric built from other inputs is rebuilt, not refused" "0" "$(rc_of_out "$OUT")"
has   "  34b the line names the components that differ"                   "the running fabric was built from different inputs (entries/s1, links); rebuilding it" "$OUT"
hasnt "🔴 34b and it was NOT reused"                                      "reusing" "$OUT"
check "  34b the old topology was stopped and a new one started"         "1 1" "$(sudo_calls topo-stop) $(sudo_calls topo-start)"
has   "  34b the stop is announced"                                       "stopping the existing topo session" "$OUT"

# 34c. at most four names, then how many more
reset_fix
OUT="$(FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 FX_FABRIC_IDENTITY='differ a,b,c,d,e,f,g' drive 'up_p4 4')"
has   "  34c four names and the count of the rest"                        "(a, b, c, d and 3 more); rebuilding it" "$OUT"
reset_fix
OUT="$(FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 FX_FABRIC_IDENTITY='differ a,b,c,d' drive 'up_p4 4')"
has   "  34c exactly four are all named"                                  "(a, b, c, d); rebuilding it" "$OUT"

# 34d. unknown: no record is rebuilt with its own sentence; any other reason is named
reset_fix
OUT="$(FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 FX_FABRIC_IDENTITY='unknown there is no build record' drive 'up_p4 4')"
has   "🔴 34d a fabric with no record of what it was built from is rebuilt" "the running fabric's build record is missing (built before this check existed, or by hand); rebuilding it" "$OUT"
hasnt "  34d and not reused"                                              "reusing" "$OUT"
check "  34d the old topology was stopped and a new one started"         "1 1" "$(sudo_calls topo-stop) $(sudo_calls topo-start)"
reset_fix
OUT="$(FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 FX_FABRIC_IDENTITY='unknown the process that built the fabric is no longer running' drive 'up_p4 4')"
has   "  34d a record that cannot be used says why"                       "the running fabric's build record cannot be used (the process that built the fabric is no longer running); rebuilding it" "$OUT"
hasnt "  34d and is not reused either"                                    "reusing" "$OUT"

# 34e. what this run would build cannot be worked out: that is not a match
reset_fix
OUT="$(FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 FX_WANTED=none drive 'up_p4 4')"
has   "🔴 34e inputs that cannot be worked out are not a match"          "could not be worked out what this run would build the fabric from" "$OUT"
hasnt "  34e so the fabric is not reused"                                 "reusing" "$OUT"
hasnt "  34e and the running fabric was not even compared"                "running " "$(cat "$FIX/identity.calls")"

# 34f. the telemetry word the comparison uses is the one this run will write
reset_fix
OUT="$(FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 drive 'NDT_TELEMETRY=link; up_p4 4')"
has   "  34f --telemetry link is the word the run is compared with"      "word=link" "$(cat "$FIX/identity.calls")"

# 34g. the reading and the decision come above every write: a refusal that follows leaves five files as they were
seed_found; BEFORE="$(five_hash)"
OUT="$(NDT_OWNER="$NOTE_OWNER" FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 FX_FABRIC_IDENTITY='differ model' drive 'ntg_up_refusal() { return 5; }
up_p4 4')"
check "🔴 34g a rebuild that a guard then refuses answers 5"             "5" "$(rc_of_out "$OUT")"
has   "  34g the rebuild line was printed before the guard spoke"          "built from different inputs (model); rebuilding it" "$OUT"
check "🔴 34g up.target, both knobs, the claim and the host-count knob are byte-identical" "$BEFORE" "$(five_hash)"
check "  34g and nothing was stopped"                                      "0" "$(sudo_calls topo-stop)"
seed_found; BEFORE="$(five_hash)"
OUT="$(NDT_OWNER="$NOTE_OWNER" FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 FX_GUARD_RC=1 FX_FABRIC_IDENTITY='unknown there is no build record' drive 'up_p4 4')"
check "  34g a rebuild over a live OVS fabric is refused by the OVS guard" "1" "$(rc_of_out "$OUT")"
check "🔴 34g and leaves the five files byte-identical"                  "$BEFORE" "$(five_hash)"

# 34h. the stale-pipeline refusal stays, and is decided BEFORE the identity
reset_fix
OUT="$(FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 FX_FABRIC_IDENTITY='differ model' drive 'stale_pipeline() { return 0; }
up_p4 4')"
check "🔴 34h a fabric older than the compiled pipeline is still refused" "1" "$(rc_of_out "$OUT")"
has   "  34h by the same message"                                        "predates the current build" "$OUT"
check "  34h and the identity was not asked for"                          "absent" "$([[ -e "$FIX/identity.calls" ]] && echo present || echo absent)"

# 34i. a fabric of another size is not even compared: the counts decide that, as they did
reset_fix
OUT="$(FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=8 drive 'up_p4 4')"
has   "  34i the host-count line is the one that is printed"              "the running fabric has 8 hosts, this run wants 4; rebuilding it" "$OUT"
check "🔴 34i and the identity was not asked for"                         "absent" "$([[ -e "$FIX/identity.calls" ]] && echo present || echo absent)"

# 34j. the fabric's id goes down to stack.sh, whichever branch got the fabric
reset_fix
OUT="$(FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 FX_FABRIC_ID=aaaa:1111 drive 'up_p4 4')"
check "🔴 34j a reused fabric's id reaches stack.sh"                     "aaaa:1111" "$(cat "$FIX/stack.fabric")"
reset_fix
OUT="$(FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 FX_FABRIC_IDENTITY='differ model' FX_FABRIC_ID=bbbb:2222 drive 'up_p4 4')"
check "🔴 34j and so does a rebuilt one's"                               "bbbb:2222" "$(cat "$FIX/stack.fabric")"
reset_fix
OUT="$(FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 drive 'up_p4 4')"
check "  34j a fabric with no record hands stack.sh an empty id"         "" "$(cat "$FIX/stack.fabric")"
# the record is written a moment after the manifest `ndt up` waits for: a fresh build asks again
reset_fix
OUT="$(FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 FX_FABRIC_IDENTITY='differ model' FX_FABRIC_ID_LATE=cccc:3333 drive 'up_p4 4')"
check "🔴 34j a record that appears just after the manifest is still read" "cccc:3333" "$(cat "$FIX/stack.fabric")"

# 34k. the rebuild goes through the record the rollback already keeps: no second flag
reset_fix; set33; rc_for stack_up 1
# P4_FRESH's ports and process count, except that the fabric IS up until the rollback's sweep takes it
OUT="$(NDT_OWNER=$NDT33 FX_TOPO_SESSION=1 FX_FABRIC_HOSTS=4 FX_FABRIC_IDENTITY='differ model' drive "$P4_FRESH
bmv2_count() { if grep -q ' cleanup' \"\$FIX/sudo.log\"; then echo 0; else echo 10; fi; }
$SESS33
up_p4 4")"
check "  34k a rebuild whose stack then fails is red"                     "1" "$(rc_of_out "$OUT")"
has   "🔴 34k and the claim note says the old fabric was replaced and not restored" "replaced and not restored: bmv2 fabric (4 hosts)" "$(note33)"
check "  34k through the record that was there, not a new flag"          "0" "$(grep -c 'UP_P4_REPLACED' "$NDT")"
unset33

# 34l. a fresh build whose record cannot be read: a one-off id and a line, so the proxy and the kernel
# started over the fabric it replaced are not kept over it
reset_fix
OUT="$(FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 FX_FABRIC_IDENTITY='differ model' drive 'up_p4 4')"
check "  34l a rebuild with an unreadable record still succeeds"          "0" "$(rc_of_out "$OUT")"
has   "🔴 34l the line says the record could not be read and what follows" "the new fabric's build record could not be read; the proxy and the kernel will be restarted over it" "$OUT"
[[ "$(cat "$FIX/stack.fabric")" =~ ^unrecorded:[0-9]+$ ]] && t_ok "🔴 34l stack.sh is handed a one-off id, never an empty one" || t_bad "🔴 34l stack.sh is handed a one-off id, never an empty one" "got [$(cat "$FIX/stack.fabric")]"
FIRST34L="$(cat "$FIX/stack.fabric")"
reset_fix
OUT="$(FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 FX_FABRIC_IDENTITY='differ model' drive 'up_p4 4')"
[[ "$(cat "$FIX/stack.fabric")" != "$FIRST34L" ]] && t_ok "  34l and it is not the same one-off id twice" || t_bad "  34l and it is not the same one-off id twice" "both [$FIRST34L]"
# a record that is there is not replaced by a one-off id, and a reused fabric's unreadable id is left as it was
reset_fix
OUT="$(FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 FX_FABRIC_IDENTITY='differ model' FX_FABRIC_ID=bbbb:2222 drive 'up_p4 4')"
hasnt "  34l a readable record prints no such line"                       "build record could not be read" "$OUT"
reset_fix
OUT="$(FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 drive 'up_p4 4')"
hasnt "  34l a reused fabric says nothing about an unreadable id"         "build record could not be read" "$OUT"
check "  34l and hands stack.sh the empty id it always did"               "" "$(cat "$FIX/stack.fabric")"

# ==========================================================================================
section "35. the shell side of the fabric record, run for real against a record the builder's own writer made"
# [Co-developed with claude code -- Adam]
# Every other section answers fabric_identity_wanted / _running / fabric_id with a stub, so their Python
# glue ran nowhere. Here ndt is sourced with REPO at a fixture tree whose p4_proxy/mininet holds the real
# modules, the record is written by the topology script's own writer with a live child as its builder, and
# the three functions (and bmv2_binary, which they share a reader with) are asked for real.
FX35="$HERE/fixtures/fabric_record_fixture.py"
R35="$FIX/real35"; B35BIN="$FIX/bin/simple_switch_grpc"
mkdir -p "$R35" "$FIX/bin"; : > "$B35BIN"; chmod +x "$B35BIN"
for f35 in "$HERE"/../../p4_proxy/mininet/*.py; do
    ln -sf "$(cd "$(dirname "$f35")" && pwd)/$(basename "$f35")" "$FIX/p4_proxy/mininet/$(basename "$f35")"
done
OVR35="$FIX/p4_proxy/mininet/bmv2_binary_override"
glue35() {   # glue35 <shell code> -> its output plus RC=<n>; ndt's own functions, REPO at the fixture tree
    FABRIC_RECORD="$R35/fabric.json" bash -c "source '$NDT' >/dev/null 2>&1
REPO='$FIX'; FABRIC_RECORD='$R35/fabric.json'
$1
echo \"RC=\$?\"" 2>&1
}
first35() { head -1 <<<"$1"; }

# 35a. bmv2_binary reads the override the way the builder does
printf '%s' "$B35BIN" > "$OVR35"
OUT="$(glue35 bmv2_binary)"
check "🔴 35a an override whose last line has no newline names its binary"   "$B35BIN" "$(first35 "$OUT")"
printf '# the fast build\r\n\r\n  %s  \r\n' "$B35BIN" > "$OVR35"
OUT="$(glue35 bmv2_binary)"
check "🔴 35a CRLF line ends and a comment first do not hide it either"      "$B35BIN" "$(first35 "$OUT")"
printf '# nothing\n' > "$OVR35"
OUT="$(glue35 bmv2_binary)"
check "  35a a file that names no binary says so"                            "simple_switch_grpc (stock, PATH)" "$(first35 "$OUT")"
rm -f "$OVR35"
OUT="$(glue35 bmv2_binary)"
check "  35a and so does an absent one"                                       "simple_switch_grpc (stock, PATH)" "$(first35 "$OUT")"
printf '%s' "$B35BIN" > "$OVR35"

# 35b. a record written by the builder's own writer, its builder alive
reset_fix
PKG35="$R35/pkg"
python3 -I "$FX35" package "$PKG35"; check "  35b the package fixture was laid down" "0" "$?"
sp33_spawn builder35; BUILDER35="$SP33_PID"
python3 -I "$FX35" record "$FIX" "$PKG35" "$R35/fabric.json" "$BUILDER35" none
check "  35b the topology script's own writer wrote the record"              "0" "$?"
running35() { glue35 "w=\$(fabric_identity_wanted '$PKG35' 4 $1); fabric_identity_running \"\$w\""; }
OUT="$(glue35 "fabric_identity_wanted '$PKG35' 4 none")"
check "  35b the wanted identity was worked out"                             "0" "$(rc_of_out "$OUT")"
has   "  35b as a document with a digest"                                     '"digest"' "$OUT"
OUT="$(running35 none)"
check "🔴 35b the same inputs match the running fabric"                       "match" "$(first35 "$OUT")"
OUT="$(glue35 fabric_id)"
[[ "$(first35 "$OUT")" =~ ^[0-9a-f]{64}:[0-9a-f]{16}$ ]] && t_ok "🔴 35b the fabric's id is <digest>:<nonce>" || t_bad "🔴 35b the fabric's id is <digest>:<nonce>" "got [$(first35 "$OUT")]"

# 35c. one input changed at a time is named
cp "$PKG35/pod-topo/s1-runtime.json" "$R35/s1.saved"
printf '\n' >> "$PKG35/pod-topo/s1-runtime.json"
OUT="$(running35 none)"
check "🔴 35c an entries file edited in place is named"                       "differ entries/s1" "$(first35 "$OUT")"
cp "$R35/s1.saved" "$PKG35/pod-topo/s1-runtime.json"
OUT="$(running35 none)"
check "  35c and put back it matches again"                                   "match" "$(first35 "$OUT")"
OUT="$(running35 link)"
check "🔴 35c another telemetry word is named, switch by switch"              "differ telemetry/s1,telemetry/s2,telemetry/s3,telemetry/s4" "$(first35 "$OUT")"
OUT="$(glue35 "fabric_identity_wanted '$R35/no-such-package' 4 none")"
check "  35c inputs that cannot be worked out give nothing and rc 1"          "RC=1" "$OUT"

# 35d. no record, an untrusted record, and a builder that has gone
OUT="$(glue35 "FABRIC_RECORD='$R35/absent.json'; fabric_identity_running '{}'")"
check "  35d no record is unknown"                                            "unknown there is no build record" "$(first35 "$OUT")"
chmod 666 "$R35/fabric.json"
OUT="$(running35 none)"
[[ "$(first35 "$OUT")" == unknown\ * ]] && t_ok "🔴 35d a record anyone can write is not trusted" || t_bad "🔴 35d a record anyone can write is not trusted" "got [$(first35 "$OUT")]"
chmod 644 "$R35/fabric.json"
kill "$BUILDER35" 2>/dev/null
for _w35 in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do [[ -e "/proc/$BUILDER35" ]] || break; command sleep 0.2; done
OUT="$(running35 none)"
check "🔴 35d once the builder has exited the record is unknown"              "unknown the process that built the fabric is no longer running" "$(first35 "$OUT")"
OUT="$(glue35 fabric_id)"
check "🔴 35d and the fabric has no id"                                       "" "$(first35 "$OUT")"
sp33_kill
rm -f "$OVR35"

# ==========================================================================================
section "36. an 'ndt up' that did not finish is kept as a record: 'ndt status' names it, and the next 'ndt up' does not reuse its fabric"
# ==========================================================================================
# [Co-developed with claude code -- Adam]
# A bring-up killed where it stood (SIGKILL, the out-of-memory killer) leaves its marker and whatever it had
# started. Every lock holder removes a stale marker, so the fact "an 'ndt up' died here" was gone before the next
# bring-up could act on it, and that bring-up reused the half-built fabric as if somebody had verified it. Now the
# stale marker is moved to .test_run/up.unfinished (as is the marker of a bring-up that abandoned its rollback);
# `ndt status` shows it in a `run` row and `--check` counts it; the next `ndt up p4` rebuilds instead of reusing, and
# says why; a bring-up that verified removes it, and so does an `ndt down` whose `verify clean` found none of the fabric.
UF="$FIX/.test_run/up.unfinished"
clr36() { clr31; rm -f "$UF" "$UF".*.new "$FIX/marker36.orig"; rm -f "$K_APP" "$K_TEL"; echo 4 > "$K_HOST"; }
mk36() {   # mk36 <pid> <phase> -- the record an 'ndt up' that was not verified left behind
    printf 'pid=%s\nat=2026-11-17T18:36:15+0800\nby=other-owner\nstart=1\npgid=%s\nverb=up\nargv=ndt up p4 --app exercises/basic\nphase=%s\n' "$1" "$1" "$2" > "$UF"
}
(exit 0) & DEAD36=$!; wait "$DEAD36" 2>/dev/null
has36() { [[ -e "$1" ]] && echo present || echo absent; }
mk_helpers "helper same" "helper same"

# 36a. a stale up marker is moved, not dropped: the record holds the marker's own fields
reset_fix; clr36
mk31 up "$UM" "$DEAD36" 1 "$DEAD36" "[2/3]"; cp "$UM" "$FIX/marker36.orig"
OUT="$(drive 'preflight() { return 5; }
cmd_up up_p4 4')"
has   "  36a the stale marker is removed out loud, whose and why"             "removing a stale 'ndt up' marker: pid $DEAD36 is gone" "$OUT"
has   "🔴 36a and the removal line says where it went"                         "(.test_run/up.inflight, moved to .test_run/up.unfinished)" "$OUT"
check "🔴 36a the record is there, with the marker's own fields"             "$(cat "$FIX/marker36.orig")" "$(cat "$UF" 2>/dev/null)"
check "  36a the marker is gone"                                              "absent" "$(has36 "$UM")"
has   "  36a it says the next bring-up rebuilds"                              "the next 'ndt up p4' rebuilds the fabric instead of reusing it" "$OUT"
check "  36a no temporary file is left beside the record"                      "0" "$(ls "$FIX/.test_run" | grep -c 'up\.unfinished\..*\.new' || true)"
# a newer one replaces an older record
reset_fix; clr36
mk36 999999 "[1/3]"
mk31 up "$UM" "$DEAD36" 1 "$DEAD36" "[3/3]"
OUT="$(drive 'preflight() { return 5; }
cmd_up up_p4 4')"
check "  36a a second dead bring-up's record replaces the first one's"         "$DEAD36 [3/3]" "$(sed -n 's/^pid=//p' "$UF") $(sed -n 's/^phase=//p' "$UF")"
# a stale clean marker is not an unfinished bring-up
reset_fix; clr36
mk31 clean "$CM" "$DEAD36" 1 "$DEAD36" "start"
OUT="$(drive 'preflight() { return 5; }
cmd_up up_p4 4')"
has   "  36a (control) the stale clean marker is removed as before"            "removing a stale 'ndt clean' marker" "$OUT"
check "🔴 36a and it leaves no record: only a bring-up that died is one"       "absent" "$(has36 "$UF")"
# a live marker is not stale: nothing is moved
reset_fix; clr36
mk31 up "$UM" "$$" "$OWN31" "$$" "[2/3]"
OUT="$(drive 'preflight() { return 5; }
cmd_up up_p4 4')"
check "  36a (control) a live bring-up's marker makes no record"               "absent|present" "$(has36 "$UF")|$(has36 "$UM")"
# a teardown and a standalone clean take the lock too, and move it the same way
reset_fix; clr36; rm -f "$DM"
mk31 up "$UM" "$DEAD36" 1 "$DEAD36" "[2/3]"
OUT="$(drive 'cmd_clean')"
check "🔴 36a a standalone 'ndt clean' that removes the stale marker keeps the record" "$DEAD36" "$(sed -n 's/^pid=//p' "$UF" 2>/dev/null)"
reset_fix; clr36; rm -f "$DM"
mk31 up "$UM" "$DEAD36" 1 "$DEAD36" "[2/3]"
OUT="$(FX_BMV2=10 drive 'cmd_down')"
check "🔴 36a an 'ndt down' that removes it keeps the record while the fabric is still there" "$DEAD36" "$(sed -n 's/^pid=//p' "$UF" 2>/dev/null)"
clr36

# 36b. 'ndt status' names it in a `run` row, read-only; --check counts it
STATUS_RUN36="an 'ndt up' (pid $DEAD36) was not verified (it stopped at [2/3]) -- what it started may still be up; 'ndt down'"
snap36() { printf '%s|%s|%s|%s\n' "$(fhash "$UM")" "$(fhash "$UF")" "$(fhash "$DM")" "$(ls "$FIX/.test_run" | tr '\n' ' ')"; }
reset_fix; clr36
OUT="$(drive 'cmd_status')"
has   "  36b with nothing recorded the row says none"                         "run            none" "$OUT"
OUT="$(drive 'cmd_status --check')"
check "  36b and --check is green"                                            "0" "$(rc_of_out "$OUT")"
reset_fix; clr36
mk31 up "$UM" "$$" "$OWN31" "$$" "[2/3]"
OUT="$(drive 'cmd_status')"
has   "🔴 36b a live bring-up is a row: its command, owner, pid, start and step" "run            ndt up p4 --app exercises/basic by other-owner, pid $$, since 2026-11-17T18:36:15+0800, at [2/3]" "$OUT"
OUT="$(drive 'cmd_status --check')"
check "🔴 36b a bring-up that is running is not a --check problem"             "0" "$(rc_of_out "$OUT")"
rm -f "$UM"
reset_fix; clr36
mk31 up "$UM" "$DEAD36" 1 "$DEAD36" "[2/3]"; BEFORE36="$(snap36)"
OUT="$(drive 'cmd_status')"
has   "🔴 36b a stale up marker is shown as a bring-up that was not verified" "run            $STATUS_RUN36" "$OUT"
check "🔴 36b status removes and moves nothing"                                "$BEFORE36" "$(snap36)"
hasnt "  36b and says nothing was removed"                                     "removing a stale" "$OUT"
OUT="$(drive 'cmd_status --check')"
check "🔴 36b --check counts it as a problem (rc 1)"                           "1" "$(rc_of_out "$OUT")"
has   "🔴 36b and names it, with the file"                                     "- $STATUS_RUN36 (.test_run/up.inflight)" "$OUT"
check "  36b --check removes and moves nothing either"                          "$BEFORE36" "$(snap36)"
OUT="$(FX_UT_RC=3 drive 'cmd_status --check')"
check "  36b with no baseline the answer is still 3 (the rule every problem follows)" "3" "$(rc_of_out "$OUT")"
has   "  36b and the bring-up is listed among what else the report could check" "- $STATUS_RUN36" "$OUT"
rm -f "$UM"
reset_fix; clr36
mk36 "$DEAD36" "[2/3]"; BEFORE36="$(snap36)"
OUT="$(drive 'cmd_status')"
has   "🔴 36b the record is shown in the same words"                           "run            $STATUS_RUN36" "$OUT"
check "  36b status leaves it where it was"                                    "$BEFORE36" "$(snap36)"
OUT="$(drive 'cmd_status --check')"
check "🔴 36b --check counts the record as a problem (rc 1)"                   "1" "$(rc_of_out "$OUT")"
has   "🔴 36b and names the file it is in"                                     "- $STATUS_RUN36 (.test_run/up.unfinished)" "$OUT"
check "  36b --check leaves it where it was"                                    "$BEFORE36" "$(snap36)"
# a record naming no usable pid is still a record
printf 'pid=abc\nat=x\nby=y\n' > "$UF"
OUT="$(drive 'cmd_status')"
has   "  36b a record with no usable pid says pid ? and no step"               "run            an 'ndt up' (pid ?) was not verified -- what it started may still be up; 'ndt down'" "$OUT"
# a live bring-up and an earlier one that died: both are said
reset_fix; clr36
mk31 up "$UM" "$$" "$OWN31" "$$" "[1/3]"; mk36 "$DEAD36" "[2/3]"
OUT="$(drive 'cmd_status')"
has   "  36b a live bring-up and the record of an earlier one are both rows"    "by other-owner, pid $$, since 2026-11-17T18:36:15+0800, at [1/3]" "$OUT"
has   "  36b the record on the line below it"                                  "               $STATUS_RUN36" "$OUT"
OUT="$(drive 'cmd_status --check')"
check "  36b and the record is the --check problem"                             "1" "$(rc_of_out "$OUT")"
rm -f "$UM"
# a FIFO where the record should be is nobody's record, and reading it must not block
reset_fix; clr36; mkfifo "$UF"
OUT="$(drive_to 10 'cmd_status')"
check "🔴 36b a FIFO at up.unfinished does not hang 'ndt status'"               "RC=0" "$(grep -a '^RC=' <<<"$OUT")"
has   "  36b and is not a record"                                              "run            none" "$OUT"
rm -f "$UF"
clr36

# 36c. the next 'ndt up p4' does not reuse the fabric a bring-up that did not finish left
reset_fix; clr36
OUT="$(FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 drive 'up_p4 4')"
check "  36c (control) with no record a matching fabric is reused"             "0" "$(rc_of_out "$OUT")"
has   "  36c and says so"                                                      "already up: 10 switches, 4 hosts, reusing" "$OUT"
check "  36c (control) nothing was stopped or started"                         "0 0" "$(sudo_calls topo-stop) $(sudo_calls topo-start)"
reset_fix; clr36
mk36 "$DEAD36" "[2/3]"
OUT="$(FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 drive 'up_p4 4')"
check "  36c a fabric the record names is rebuilt, and the bring-up succeeds"  "0" "$(rc_of_out "$OUT")"
has   "🔴 36c one line says why: the bring-up that left it, its step, and that nothing verified it" "an 'ndt up' (pid $DEAD36) was not verified (it stopped at [2/3]), and the lab has not been verified since: that fabric is rebuilt, not reused" "$OUT"
hasnt "🔴 36c and it was NOT reused"                                            "reusing" "$OUT"
check "🔴 36c the old topology was stopped and a new one started (the replaced-fabric path)" "1 1" "$(sudo_calls topo-stop) $(sudo_calls topo-start)"
has   "  36c the stop is announced as for any rebuild"                         "stopping the existing topo session" "$OUT"
check "  36c the decision came before the identity reading was needed"          "absent" "$(has36 "$FIX/identity.calls")"
# decided above every write: a refusal that follows leaves the five files as they were
seed_found; mk36 "$DEAD36" "[2/3]"; BEFORE="$(five_hash)"
OUT="$(NDT_OWNER="$NOTE_OWNER" FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 drive 'ntg_up_refusal() { return 5; }
up_p4 4')"
check "  36c a rebuild that a guard then refuses answers 5"                    "5" "$(rc_of_out "$OUT")"
has   "  36c the line was printed before the guard spoke"                       "that fabric is rebuilt, not reused" "$OUT"
check "🔴 36c up.target, both knobs, the claim and the host-count knob are byte-identical" "$BEFORE" "$(five_hash)"
check "  36c and the record is as it was"                                       "$DEAD36" "$(sed -n 's/^pid=//p' "$UF")"
# the stale-pipeline refusal still comes first
reset_fix; clr36; mk36 "$DEAD36" "[2/3]"
OUT="$(FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 drive 'stale_pipeline() { return 0; }
up_p4 4')"
check "  36c the stale-pipeline refusal is still the first answer"             "1" "$(rc_of_out "$OUT")"
hasnt "  36c and the record is not the reason it gives"                         "was not verified" "$OUT"
# a record and no fabric: nothing to reuse and nothing to say
reset_fix; clr36; mk36 "$DEAD36" "[2/3]"
OUT="$(drive "$P4_FRESH
up_p4 4")"
check "  36c a record with no fabric running builds as usual"                   "0" "$(rc_of_out "$OUT")"
hasnt "  36c and says nothing about a fabric it did not find"                   "has not been verified since" "$OUT"
# a stale marker that nothing has moved yet counts the same (a bring-up that reads it before a lock holder did)
reset_fix; clr36
mk31 up "$UM" "$DEAD36" 1 "$DEAD36" "[2/3]"
OUT="$(FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 drive 'up_p4 4')"
has   "🔴 36c a stale up marker not yet moved forces the rebuild too"          "that fabric is rebuilt, not reused" "$OUT"
check "  36c (it was only read: the marker is where it was)"                   "present" "$(has36 "$UM")"
clr36

# 36d. what removes the record: a bring-up that verified, and a teardown whose `verify clean` found none of the fabric
reset_fix; clr36; mk36 "$DEAD36" "[2/3]"
OUT="$(drive "$P4_FRESH
cmd_up up_p4 4")"
check "  36d a bring-up that verified is rc 0"                                  "0" "$(rc_of_out "$OUT")"
check "🔴 36d and it removed the record"                                      "absent" "$(has36 "$UF")"
has   "  36d out loud"                                                         "cleared the record of an 'ndt up' that did not finish (.test_run/up.unfinished): this bring-up verified" "$OUT"
reset_fix; clr36; mk36 "$DEAD36" "[2/3]"
OUT="$(FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 drive 'cmd_up up_p4 4')"
check "🔴 36d the bring-up that rebuilt over the fabric the record named verified, and removed it" "0|absent" "$(rc_of_out "$OUT")|$(has36 "$UF")"
reset_fix; clr36; mk36 "$DEAD36" "[2/3]"; rc_for stack_up 1
OUT="$(drive "$P4_FRESH
cmd_up up_p4 4")"
check "  36d a bring-up that failed and rolled back is rc 1"                    "1" "$(rc_of_out "$OUT")"
check "🔴 36d and the record stays"                                           "present" "$(has36 "$UF")"
reset_fix; clr36; mk36 "$DEAD36" "[2/3]"
OUT="$(FX_VERIFY_RC=1 drive "$P4_FRESH
cmd_up up_p4 4")"
check "  36d a bring-up that came up and did not verify is rc 1"                "1" "$(rc_of_out "$OUT")"
check "🔴 36d and the record stays"                                           "present" "$(has36 "$UF")"
check "  36d (it is now the record of the bring-up that did not verify, at its last step)" "[3/3]|yes" "$(sed -n 's/^phase=//p' "$UF")|$([[ "$(sed -n 's/^pid=//p' "$UF")" != "$DEAD36" ]] && echo yes || echo no)"
reset_fix; clr36; mk36 "$DEAD36" "[2/3]"
OUT="$(drive 'preflight() { return 5; }
cmd_up up_p4 4')"
check "  36d a bring-up its own guards refused is rc 5"                         "5" "$(rc_of_out "$OUT")"
check "🔴 36d and the record stays"                                           "present" "$(has36 "$UF")"
reset_fix; clr36; mk36 "$DEAD36" "[2/3]"
OUT="$(drive 'up36() { return 0; }
cmd_up up36')"
check "  36d the verb removes it on any bring-up function that returns 0 (the OVS plane's verify is the same rc)" "absent" "$(has36 "$UF")"
reset_fix; clr36; mk36 "$DEAD36" "[2/3]"; rm -f "$FIX/manifest.json"
OUT="$(drive 'cmd_clean "the fabric a teardown was asked to remove"')"
check "  36d (a clean that ends on 'clean')"                                      "0" "$(rc_of_out "$OUT")"
check "🔴 36d a standalone 'ndt clean' that finds nothing does not remove it"    "present" "$(has36 "$UF")"
reset_fix; clr36; rm -f "$DM"; mk36 "$DEAD36" "[2/3]"
OUT="$(drive 'cmd_down')"
check "  36d a teardown that verified clean is rc 0"                            "0" "$(rc_of_out "$OUT")"
check "🔴 36d and it removed the record"                                      "absent" "$(has36 "$UF")"
has   "  36d out loud, and on what"                                            "cleared the record of an 'ndt up' that did not finish (.test_run/up.unfinished): 'verify clean' found none of the fabric itself" "$OUT"
reset_fix; clr36; rm -f "$DM"; mk36 "$DEAD36" "[2/3]"
OUT="$(FX_BMV2=10 drive 'cmd_down')"
check "  36d a teardown whose verify clean still finds the fabric is rc 1"      "1" "$(rc_of_out "$OUT")"
check "🔴 36d and the record is KEPT: it describes a fabric that is still there" "present" "$(has36 "$UF")"
reset_fix; clr36; rm -f "$DM" "$FIX/manifest.json"; mk36 "$DEAD36" "[2/3]"
OUT="$(drive 'cmd_down')"
check "  36d with nothing up at all (rc 3) the record goes too"                 "3|absent" "$(rc_of_out "$OUT")|$(has36 "$UF")"
reset_fix; clr36; rm -f "$DM"; mk36 "$DEAD36" "[2/3]"
OUT="$(FX_TOPO_SESSION=refused drive 'cmd_down')"
check "  36d a topo session it could not read keeps it (that may be the fabric)" "present" "$(has36 "$UF")"
reset_fix; clr36; rm -f "$DM"; mk36 "$DEAD36" "[2/3]"
OUT="$(FX_HELD="8080:777" drive 'cmd_down')"
check "  36d a stranger on a port is not the fabric: the record goes"            "absent" "$(has36 "$UF")"
# a stale marker over a clean machine: the same teardown moves it and then removes it, in one run
reset_fix; clr36; rm -f "$DM"
mk31 up "$UM" "$DEAD36" 1 "$DEAD36" "[2/3]"
OUT="$(drive 'cmd_down')"
has   "  36d a stale marker is moved by the teardown that takes the lock"       "moved to .test_run/up.unfinished" "$OUT"
check "🔴 36d and removed by the same teardown's clean verify"                  "absent|absent" "$(has36 "$UF")|$(has36 "$UM")"
clr36

# 36e. a bring-up that abandoned its rollback leaves the record (real processes: own session, INT at their defaults)
reset_fix; set33; clr36
start32 'export NDT_OWNER='"$NDT33"' FX_BLOCK_STACK_UP='"'$GO32'"'
'"$P4_FRESH"'
eval "fx_$(declare -f stack_down_lines)"
stack_down_lines() {
    local n=0
    while (( n < 4 )); do
        bash -c '"'"'echo "stack stage reached $1" 1<>"$FX_SYNC32"; read -r -t 30 _ <>"$FX_GO32"'"'"' _ "$n"
        n=$(( n + 1 ))
    done
    fx_stack_down_lines "$@"
}
cmd_up up_p4 4'
read32; learn32; premise32 36e
sig32 INT
read32; check "  36e the rollback is in its stack stage"                          "stack stage reached 0" "$L32"
check "  36e a rollback that is still running has made no record"                "absent" "$(has36 "$UF")"
sig32 INT
read32; check "  36e the second signal was handled and the rollback was still in that stage" "stack stage reached 1" "$L32"
sig32 INT
read32; check "  36e the third ends the shell, rc 130"                            "exit 130" "$L32"
OUT="$(body32)"
has   "  36e the rollback is abandoned"                                          "rollback ABANDONED at stack" "$OUT"
check "🔴 36e the record is there, written by the bring-up that abandoned it"    "$P32|up|$NDT33|rollback" "$(sed -n 's/^pid=//p' "$UF" 2>/dev/null)|$(sed -n 's/^verb=//p' "$UF" 2>/dev/null)|$(sed -n 's/^by=//p' "$UF" 2>/dev/null)|$(sed -n 's/^phase=//p' "$UF" 2>/dev/null)"
check "  36e its start time was recorded (the same fields as the marker)"         "yes" "$([[ "$(sed -n 's/^start=//p' "$UF" 2>/dev/null)" =~ ^[0-9]+$ ]] && echo yes || echo no)"
has   "🔴 36e and the run says where, and what the next bring-up does with it"   "recorded in .test_run/up.unfinished: 'ndt up p4' rebuilds what is up instead of reusing it; 'ndt up ovs' refuses to build over it" "$OUT"
check "  36e the marker itself is released"                                       "absent" "$(has36 "$UM")"
end32; unset33
# a rollback that finished leaves none (the machine is back to what it was)
reset_fix; set33; clr36
start32 "$SIG32_CODE"
read32; learn32; premise32 36e
sig32 INT; read32
check "  36e (control) an interrupted bring-up whose rollback finished ends rc 130" "exit 130" "$L32"
check "🔴 36e and it leaves no record"                                          "absent" "$(has36 "$UF")"
end32; unset33
clr36


# 36f. one rule: a fabric is reused only when the last bring-up of this checkout verified it. A verify that ran and failed
# records too (the lab is up and nobody verified it); one that passed does not.
reset_fix; clr36
OUT="$(FX_VERIFY_RC=1 drive "$P4_FRESH
cmd_up up_p4 4")"
check "  36f a bring-up whose verify ran and failed is rc 1"                     "1" "$(rc_of_out "$OUT")"
check "🔴 36f and it leaves the record, at its last step"                       "present|[3/3]" "$(has36 "$UF")|$(sed -n 's/^phase=//p' "$UF" 2>/dev/null)"
has   "  36f and says so"                                                       "recorded in .test_run/up.unfinished: 'ndt up p4' rebuilds what is up instead of reusing it; 'ndt up ovs' refuses to build over it" "$OUT"
: > "$FIX/sudo.log"
OUT="$(FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 drive 'up_p4 4')"
has   "🔴 36f the next 'ndt up p4' over that fabric rebuilds it"                  "that fabric is rebuilt, not reused" "$OUT"
check "  36f (the old topology was stopped and a new one started)"                "1 1" "$(sudo_calls topo-stop) $(sudo_calls topo-start)"
reset_fix; clr36
OUT="$(drive "$P4_FRESH
cmd_up up_p4 4")"
check "  36f (control) a bring-up that verified leaves no record"                 "0|absent" "$(rc_of_out "$OUT")|$(has36 "$UF")"
reset_fix; clr36; echo "0 14 0" > "$FIX/mn.seq"
OUT="$(drive 'curl() { return 1; }
cmd_up up_ovs 4')"
check "  36f the OVS plane's verify that could not read the kernel is rc 1"        "1" "$(rc_of_out "$OUT")"
check "🔴 36f and leaves the record, at its last step ([4/4])"                    "present|[4/4]" "$(has36 "$UF")|$(sed -n 's/^phase=//p' "$UF" 2>/dev/null)"
reset_fix; clr36; rc_for stack_up 1
OUT="$(drive "$P4_FRESH
cmd_up up_p4 4")"
check "  36f (control) a failure whose rollback finished leaves no record"        "1|absent" "$(rc_of_out "$OUT")|$(has36 "$UF")"

# 36g. a rollback that ended INCOMPLETE has left what nobody verified
reset_fix; clr36; rc_for stack_up 1; rc_for cleanup 1
OUT="$(drive "$P4_FRESH
cmd_up up_p4 4")"
has   "  36g the rollback says it is INCOMPLETE"                                 "rollback INCOMPLETE" "$OUT"
check "🔴 36g and leaves the record, from the rollback"                          "present|rollback" "$(has36 "$UF")|$(sed -n 's/^phase=//p' "$UF" 2>/dev/null)"
has   "  36g and says so"                                                       "recorded in .test_run/up.unfinished" "$OUT"
check "  36g the marker is released"                                             "absent" "$(has36 "$UM")"
OUT="$(FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 drive 'up_p4 4')"
has   "🔴 36g the next 'ndt up p4' over the fabric that is still there rebuilds"  "that fabric is rebuilt, not reused" "$OUT"
# the same over a fabric this run reused: its rollback cannot finish either
reset_fix; clr36; rc_for stack_up 1; rc_for stack_down 1
OUT="$(FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 drive 'cmd_up up_p4 4')"
has   "  36g over a reused fabric: INCOMPLETE too"                                "rollback INCOMPLETE" "$OUT"
check "🔴 36g and the record is left there as well"                              "present" "$(has36 "$UF")"
# nothing started yet: the early return keeps writing nothing, whatever the put-back did
reset_fix; clr36
OUT="$(drive 'preflight() { return 5; }
cmd_up up_p4 4')"
check "  36g (control) a bring-up that started nothing leaves no record"           "absent" "$(has36 "$UF")"

# 36h. an interrupt at the last step: the lab is up and was not verified, and the record says so (real processes)
reset_fix; set33; clr36
start32 'export NDT_OWNER='"$NDT33"'
'"$P4_FRESH"'
verify_p4() { echo "verify blocked" 1<>"$FX_SYNC32"; read -r -t 60 _ <>"$FX_GO32"; return 0; }
cmd_up up_p4 4'
read32; check "  36h the bring-up is at [3/3], verifying" "verify blocked" "$L32"
learn32; premise32 36h
sig32 INT; read32
check "  36h the shell ends, rc 130"                                             "exit 130" "$L32"
OUT="$(body32)"
has   "  36h it says the lab is up and was not verified"                         "up, NOT verified -- interrupted during [3/3]" "$OUT"
check "🔴 36h and the record is there, from the bring-up that was interrupted"   "$P32|[3/3]|$NDT33" "$(sed -n 's/^pid=//p' "$UF" 2>/dev/null)|$(sed -n 's/^phase=//p' "$UF" 2>/dev/null)|$(sed -n 's/^by=//p' "$UF" 2>/dev/null)"
has   "🔴 36h with the line that says what the next bring-up does"                "recorded in .test_run/up.unfinished: 'ndt up p4' rebuilds what is up instead of reusing it; 'ndt up ovs' refuses to build over it" "$OUT"
hasnt "  36h and it did not roll back"                                           "rollback" "$OUT"
end32
OUT="$(NDT_OWNER="$NDT33" FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 drive 'up_p4 4')"
has   "🔴 36h the next 'ndt up p4' over the same fabric rebuilds it"             "that fabric is rebuilt, not reused" "$OUT"
hasnt "  36h and does not reuse it"                                              "reusing" "$OUT"
OUT="$(drive 'cmd_status --check')"
check "🔴 36h --check after the interrupt is rc 1"                                "1" "$(rc_of_out "$OUT")"
has   "🔴 36h and its problem line names the step"                               "- an 'ndt up' (pid $P32) was not verified (it stopped at [3/3])" "$OUT"
unset33
# an interrupt before anything was started has nothing to roll back and nothing to record
reset_fix; set33; clr36
start32 'export NDT_OWNER='"$NDT33"'
'"$P4_FRESH"'
app_package_mode() { echo ndtwin; }
app_pipeline_kind() { echo ndtwin; }
app_preflight() { echo "preflight blocked" 1<>"$FX_SYNC32"; read -r -t 60 _ <>"$FX_GO32"; return 0; }
NDT_APP_DIR='"$(printf '%q' "$PKG_Y")"'; cmd_up up_p4'
read32; learn32; premise32 36h
sig32 INT; read32
OUT="$(body32)"
has   "  36h that bring-up had changed nothing"                                  "nothing to roll back" "$OUT"
check "  36h (control) an interrupt before anything was started leaves no record"   "absent" "$(has36 "$UF")"
end32; unset33
# the OVS plane's last step
reset_fix; set33; clr36; echo "0 14 0" > "$FIX/mn.seq"
start32 'export NDT_OWNER='"$NDT33"'
curl() { echo "ovs verify blocked" 1<>"$FX_SYNC32"; read -r -t 60 _ <>"$FX_GO32"; return 1; }
cmd_up up_ovs 4'
read32; learn32; premise32 36h
sig32 INT; read32
check "🔴 36h an interrupt at [4/4] leaves the record too"                       "present|[4/4]" "$(has36 "$UF")|$(sed -n 's/^phase=//p' "$UF" 2>/dev/null)"
end32; unset33
clr36

# 36i. the newest unfinished bring-up is the one 'ndt status' names; and a record is never written through a directory
reset_fix; clr36
mk36 999999 "[1/3]"
mk31 up "$UM" "$DEAD36" 1 "$DEAD36" "[2/3]"
OUT="$(drive 'cmd_status')"
has   "🔴 36i a stale marker newer than the record is the one named"            "an 'ndt up' (pid $DEAD36) was not verified (it stopped at [2/3])" "$OUT"
hasnt "  36i not the older record's pid"                                         "pid 999999" "$OUT"
OUT="$(drive 'cmd_status --check')"
has   "  36i and --check names it too"                                           "- an 'ndt up' (pid $DEAD36) was not verified (it stopped at [2/3])" "$OUT"
rm -f "$UM"
OUT="$(drive 'cmd_status')"
has   "  36i (control) with the stale marker gone the record is named"            "pid 999999" "$OUT"
reset_fix; clr36; mkdir "$UF"
mk31 up "$UM" "$DEAD36" 1 "$DEAD36" "[2/3]"
OUT="$(drive 'preflight() { return 5; }
cmd_up up_p4 4')"
hasnt "🔴 36i a directory where the record belongs is not reported as 'moved to'"  "moved to" "$OUT"
has   "  36i it says the record was NOT kept"                                    "NOT kept" "$OUT"
check "🔴 36i and nothing was put inside the directory"                           "0" "$(ls -A "$UF" | wc -l)"
check "  36i the stale marker is removed as usual"                                 "absent" "$(has36 "$UM")"
OUT="$(NDT_OWNER=x drive 'up_unfinished_write; echo "W=$?"')"
has   "🔴 36i writing the record over a directory fails, and says so"            "W=1" "$OUT"
check "  36i with nothing inside the directory"                                   "0" "$(ls -A "$UF" | wc -l)"
rmdir "$UF" 2>/dev/null
clr36


# 36j. the exits only the EXIT trap sees, after a stage was started: a `set -u` abort, and a signal bash handles itself once
# an EXIT trap is set (SIGPIPE when the reader of ndt's output goes away: `ndt up p4 | less`, quit)
reset_fix; clr36
OUT="$(drive "$P4_FRESH
verify_p4() { : \"\$NDT_NO_SUCH_VAR\"; }
cmd_up up_p4 4")"
has   "  36j a shell error at [3/3] ends the shell (no rc is returned)"             "unbound variable" "$OUT"
check "🔴 36j and the record is there, from the exit nothing decided"             "present|[3/3]" "$(has36 "$UF")|$(sed -n 's/^phase=//p' "$UF" 2>/dev/null)"
has   "  36j with the line that says what the next bring-up does"                 "recorded in .test_run/up.unfinished" "$OUT"
check "  36j and the marker is released"                                            "absent" "$(has36 "$UM")"
: > "$FIX/sudo.log"
OUT="$(FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 drive 'up_p4 4')"
has   "🔴 36j the next 'ndt up p4' over that fabric rebuilds it"                  "that fabric is rebuilt, not reused" "$OUT"
hasnt "  36j and does not reuse it"                                                "reusing" "$OUT"
reset_fix; clr36
OUT="$(drive 'preflight() { : "$NDT_NO_SUCH_VAR"; }
cmd_up up_p4 4')"
check "  36j (control) a shell error before anything was started leaves no record"  "absent|absent" "$(has36 "$UF")|$(has36 "$UM")"
# SIGPIPE: the reader of ndt's output closes its end while the bring-up waits at [3/3]; the bring-up's next line kills it
reset_fix; clr36
SYNCP="$FIX/p36.sync"; GOP="$FIX/p36.go"; PIDP="$FIX/p36.pid"
rm -f "$SYNCP" "$GOP" "$PIDP"; mkfifo "$SYNCP" "$GOP"; exec 7<>"$SYNCP"
BODYP="echo \$\$ > '$PIDP'
source '$NDT' >/dev/null 2>&1
$STUBS
$P4_FRESH
verify_p4() { echo VERIFY-REACHED; echo 'verify blocked' 1<>'$SYNCP'; read -r -t 60 _ <>'$GOP'; echo 'a line for a reader that is gone'; return 0; }
cmd_up up_p4 4"
READP='while read -r l; do [[ "$l" == VERIFY-REACHED ]] && break; done; exec <&-; echo "reader closed" 1<>"$1"'
( setsid env --default-signal=INT,TERM,HUP,PIPE bash -c 'bash -c "$1" 2>&1 | bash -c "$2" _ "$3"; exit "${PIPESTATUS[0]}"' _ "$BODYP" "$READP" "$SYNCP" < /dev/null > /dev/null 2>&1
  echo "exit $?" 1<>"$SYNCP" ) &
read -r -t 30 -u 7 LP1 || LP1="<nothing within 30 s>"; read -r -t 30 -u 7 LP2 || LP2="<nothing within 30 s>"
check "  36j the bring-up is at [3/3] and the reader of its output has closed its end"  "reader closed|verify blocked" "$(printf '%s\n%s\n' "$LP1" "$LP2" | sort | paste -sd'|')"
PP36="$(cat "$PIDP" 2>/dev/null)"
check "🔴 36j SIGPIPE is not ignored in the bring-up (the cell is not vacuous)"   "clear" "$(grep -q '^SigIgn:' "/proc/${PP36:-0}/status" 2>/dev/null && sigbit32 "${PP36:-0}" SigIgn 13 || echo unreadable)"
exec 5<>"$GOP"; echo go >&5; exec 5>&-
read -r -t 30 -u 7 LP3 || LP3="<nothing within 30 s>"
check "  36j the bring-up itself ends on SIGPIPE (its own status, not the reader's)" "exit 141" "$LP3"
check "🔴 36j the record is there after a SIGPIPE, from the exit nothing decided" "present|[3/3]" "$(has36 "$UF")|$(sed -n 's/^phase=//p' "$UF" 2>/dev/null)"
check "  36j and the marker is released"                                            "absent" "$(has36 "$UM")"
OUT="$(FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 drive 'up_p4 4')"
has   "🔴 36j the next 'ndt up p4' over that fabric rebuilds it"                  "that fabric is rebuilt, not reused" "$OUT"
exec 7>&-; rm -f "$SYNCP" "$GOP" "$PIDP"
clr36

# 36k. --check after each of the three ways that leave the record: rc 1, and the problem line names the step
mk_helpers "helper same" "helper same"
reset_fix; clr36
OUT="$(FX_VERIFY_RC=1 drive "$P4_FRESH
cmd_up up_p4 4 >/dev/null
cmd_status --check")"
check "🔴 36k --check after a verify that failed is rc 1"                         "1" "$(rc_of_out "$OUT")"
has   "🔴 36k and the problem line names the step"                               "- an 'ndt up' (pid " "$OUT"
has   "  36k and that it stopped at [3/3]"                                         "(it stopped at [3/3]) -- what it started may still be up; 'ndt down'" "$OUT"
reset_fix; clr36; rc_for stack_up 1; rc_for cleanup 1
OUT="$(drive "$P4_FRESH
cmd_up up_p4 4 >/dev/null
cmd_status --check")"
check "🔴 36k --check after an INCOMPLETE rollback is rc 1"                      "1" "$(rc_of_out "$OUT")"
has   "🔴 36k and the problem line names the step it stopped at"                  "(it stopped at rollback) -- what it started may still be up; 'ndt down'" "$OUT"

# 36l. the record written from a bring-up's own marker is not put inside a directory at its path
reset_fix; clr36; mkdir "$UF"
OUT="$(FX_VERIFY_RC=1 drive "$P4_FRESH
cmd_up up_p4 4")"
has   "🔴 36l a failed verify that cannot write the record says so"               "could not record it in .test_run/up.unfinished" "$OUT"
check "🔴 36l and nothing was put inside the directory"                           "0" "$(ls -A "$UF" | wc -l)"
rmdir "$UF" 2>/dev/null
clr36

# 36m. a signal starts a rollback, and the way out of that rollback is one nothing decided: the record is still written
# (the rule holds from the signal's first line to its `exit`, not from the line that decides)
reset_fix; clr36
OUT="$(drive "$P4_FRESH
stack_snapshot() { up_on_signal INT 130; }
knob_restore() { (( UP_ROLLING_BACK )) && : \"\$NDT_NO_SUCH_VAR\"; return 0; }
cmd_up up_p4 4")"
has   "  36m the rollback an interrupt started ends on a shell error"                "unbound variable" "$OUT"
check "🔴 36m and the record is there, at the rollback"                              "present|rollback" "$(has36 "$UF")|$(sed -n 's/^phase=//p' "$UF" 2>/dev/null)"
check "  36m and the marker is released"                                              "absent" "$(has36 "$UM")"
: > "$FIX/sudo.log"
OUT="$(FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 drive 'up_p4 4')"
has   "🔴 36m the next 'ndt up p4' over that fabric rebuilds it"                     "that fabric is rebuilt, not reused" "$OUT"
hasnt "  36m and does not reuse it"                                                   "reusing" "$OUT"
# the same at the last step: the notice before the record ends on a shell error
reset_fix; clr36
OUT="$(drive "$P4_FRESH
verify_p4() { up_on_signal INT 130; }
up_note_rewrite() { [[ \"\${RUN_PHASE:-}\" == '[3/3]' ]] && : \"\$NDT_NO_SUCH_VAR\"; return 0; }
cmd_up up_p4 4")"
has   "  36m the interrupt at [3/3] ends on a shell error before it has recorded"    "unbound variable" "$OUT"
check "🔴 36m and the record is there, at [3/3]"                                      "present|[3/3]" "$(has36 "$UF")|$(sed -n 's/^phase=//p' "$UF" 2>/dev/null)"
check "  36m and the marker is released"                                              "absent" "$(has36 "$UM")"
: > "$FIX/sudo.log"
OUT="$(FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 drive 'up_p4 4')"
has   "  36m the next 'ndt up p4' over that fabric rebuilds it (the [3/3] interrupt)"  "that fabric is rebuilt, not reused" "$OUT"
# a signal bash handles itself (no trap of ours), while the rollback an interrupt started is in its stack stage
reset_fix; set33; clr36
start32 'export NDT_OWNER='"$NDT33"' FX_BLOCK_STACK_UP='"'$GO32'"'
'"$P4_FRESH"'
eval "fx_$(declare -f stack_down_lines)"
stack_down_lines() {
    local n=0
    while (( n < 4 )); do
        bash -c '"'"'echo "stack stage reached $1" 1<>"$FX_SYNC32"; read -r -t 30 _ <>"$FX_GO32"'"'"' _ "$n"
        n=$(( n + 1 ))
    done
    fx_stack_down_lines "$@"
}
cmd_up up_p4 4'
read32; learn32; premise32 36m
check "🔴 36m SIGUSR1 is not ignored in it (the cell is not vacuous)"                 "clear" "$(sigbit32 "$P32" SigIgn 10)"
sig32 INT
read32; check "  36m the rollback is in its stack stage"                              "stack stage reached 0" "$L32"
check "  36m a rollback that is still running has made no record"                      "absent" "$(has36 "$UF")"
sig32 USR1
read32; check "  36m the signal ends the shell, rc 138"                               "exit 138" "$L32"
check "🔴 36m the record is there, written by the bring-up the signal ended"          "$P32|up|$NDT33|rollback" "$(sed -n 's/^pid=//p' "$UF" 2>/dev/null)|$(sed -n 's/^verb=//p' "$UF" 2>/dev/null)|$(sed -n 's/^by=//p' "$UF" 2>/dev/null)|$(sed -n 's/^phase=//p' "$UF" 2>/dev/null)"
check "  36m and the marker is released"                                                "absent" "$(has36 "$UM")"
: > "$FIX/sudo.log"
OUT="$(NDT_OWNER="$NDT33" FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 drive 'up_p4 4')"
has   "  36m the next 'ndt up p4' over that fabric rebuilds it (the signal)"             "that fabric is rebuilt, not reused" "$OUT"
end32; unset33
clr36

# 36n. a verify that ran and failed: the way out between the bring-up's return and its record is one nothing decided, and the
# record is still written
reset_fix; clr36
OUT="$(FX_VERIFY_RC=1 drive "$P4_FRESH
up_phase_is_verify() { [[ \"\${FUNCNAME[1]:-}\" == cmd_up ]] && : \"\$NDT_NO_SUCH_VAR\"; [[ \"\$1\" == '[3/3]' || \"\$1\" == '[4/4]' ]]; }
cmd_up up_p4 4")"
has   "  36n a shell error between a failed verify and its record ends the shell"      "unbound variable" "$OUT"
check "🔴 36n and the record is there, at [3/3]"                                      "present|[3/3]" "$(has36 "$UF")|$(sed -n 's/^phase=//p' "$UF" 2>/dev/null)"
check "  36n and the marker is released"                                                "absent" "$(has36 "$UM")"
: > "$FIX/sudo.log"
OUT="$(FX_TOPO_SESSION=1 FX_BMV2=10 FX_FABRIC_HOSTS=4 drive 'up_p4 4')"
has   "  36n the next 'ndt up p4' over that fabric rebuilds it"                         "that fabric is rebuilt, not reused" "$OUT"
# a rollback that finished has no record: the same way out after it writes none
reset_fix; clr36; rc_for stack_up 1
OUT="$(drive "$P4_FRESH
up_phase_is_verify() { [[ \"\${FUNCNAME[1]:-}\" == cmd_up ]] && : \"\$NDT_NO_SUCH_VAR\"; [[ \"\$1\" == '[3/3]' || \"\$1\" == '[4/4]' ]]; }
cmd_up up_p4 4")"
has   "  36n (control) a shell error after a rollback that finished ends the shell"    "unbound variable" "$OUT"
check "🔴 36n (control) and it leaves no record"                                       "absent" "$(has36 "$UF")"
check "  36n (control) and the marker is released"                                       "absent" "$(has36 "$UM")"
# the record of a failed verify is written once: a way out after the marker is released does not write it again
reset_fix; clr36
OUT="$(FX_VERIFY_RC=1 drive "$P4_FRESH
run_release() { local f; f=\"\$(run_marker \"\$1\")\"; rm -f \"\$f\"; [[ \"\${FUNCNAME[1]:-}\" == run_leave ]] && : \"\$NDT_NO_SUCH_VAR\"; return 0; }
cmd_up up_p4 4")"
has   "  36n a shell error as the bring-up leaves ends the shell"                      "unbound variable" "$OUT"
check "  36n and the record is there, at [3/3]"                                         "present|[3/3]" "$(has36 "$UF")|$(sed -n 's/^phase=//p' "$UF" 2>/dev/null)"
check "🔴 36n and it was recorded once, not again after the marker was released"        "1" "$(grep -c 'recorded in .test_run/up.unfinished' <<<"$OUT")"
clr36

# ==========================================================================================
section "37. 'ndt down' and 'ndt clean' remove the telemetry knob once the fabric is gone"
# ==========================================================================================
# [Co-developed with claude code -- Adam]
# p4_proxy/mininet/telemetry_override describes the fabric an `ndt up p4` built. A teardown that had verified that fabric
# gone left it in place, so `ndt status` went on printing the old source, a P4 topology or proxy started by hand read it,
# and a lab every verb had restored did not match its starting state on that row. It now goes on the same readings that
# clear .test_run/up.target (none of the fabric left), and stays, said so, while any of the fabric is still there or the
# readings were not taken.
K37="$FIX/p4_proxy/mininet/telemetry_override"
k37() { if [[ -e "$K37" ]]; then sha256sum < "$K37" | cut -c1-16; else echo absent; fi; }
seed37() { printf '# written by hand\ncooperative\n' > "$K37"; }
kept37() { grep -F "kept the telemetry knob" <<<"$1"; }

# (a) a teardown that verified the fabric gone removes it, once, naming the word
reset_fix; rm -f "$DM"; seed37
OUT="$(drive 'cmd_down')"
check "🔴 37a 'ndt down' that verified the fabric gone removes the telemetry knob" "absent" "$(k37)"
has   "  37a and says which word it removed"                                       "telemetry knob cleared: cooperative" "$OUT"
has   "  37a and names what it found gone, in the terms the decision is made on"    "found no bmv2 switch, no Mininet host or switch process and no topo session" "$OUT"
hasnt "  37a and the knob line does not say 'none of the fabric'"                   "none of the fabric" "$(grep -F 'telemetry knob' <<<"$OUT")"
# The teardown's own line, once: a verify step that settled the knob first would print "this check found" and leave
# this line nothing to remove.
check "  37a said once, by 'ndt down' itself, not first by its own verify step"    "1" "$(grep -c "telemetry knob cleared: cooperative (p4_proxy/mininet/telemetry_override) -- 'verify clean' found" <<<"$OUT")"
check "  37a the teardown is still rc 0"                                           "0" "$(rc_of_out "$OUT")"

# (b) bmv2 still running after a sweep that ran: kept byte for byte, and said once
reset_fix; rm -f "$DM"; seed37; S37="$(k37)"
OUT="$(FX_BMV2=10 drive 'cmd_down')"
check "🔴 37b bmv2 left after the sweep: the telemetry knob is KEPT"               "$S37" "$(k37)"
has   "  37b and the line names what is still there"                               "10 bmv2 switch(es)" "$(kept37 "$OUT")"
check "  37b said once, not again by its own verify step"                          "1" "$(kept37 "$OUT" | grep -c .)"
check "  37b and the rc is the one the fabric gives (1)"                           "1" "$(rc_of_out "$OUT")"

# (c) a topo session nobody could read may be the fabric: kept
reset_fix; rm -f "$DM" "$FIX/manifest.json"; seed37; S37="$(k37)"
OUT="$(FX_TOPO_SESSION=refused drive 'cmd_down')"
check "🔴 37c a topo session it could not read keeps the telemetry knob"           "$S37" "$(k37)"
has   "  37c and says so"                                                          "a topo session it could not read" "$(kept37 "$OUT")"

# (d) a verify refused by another teardown measured nothing: kept, and the line says why
reset_fix; rm -f "$DM"; seed37; S37="$(k37)"
OUT="$(drive 'wait_reaped() { printf "pid=%s\nat=2026-11-06T12:00:00+0800\nby=other\n" "$PPID" > "$(down_marker)"; }; cmd_down')"
rm -f "$DM"
check "🔴 37d a verify refused by another teardown keeps the telemetry knob"       "$S37" "$(k37)"
has   "  37d and the line says the verify was refused"                             "its own 'verify clean' was refused" "$(kept37 "$OUT")"

# (e) a stranger on a port is not the fabric: removed, as the record is
reset_fix; rm -f "$DM"; seed37
OUT="$(FX_HELD="8080:777" drive 'cmd_down')"
check "  37e a stranger on a port is not the fabric: the telemetry knob is removed" "absent" "$(k37)"

# (f) absent before: absent after, no line, rc unchanged
reset_fix; rm -f "$DM" "$K37"
OUT="$(drive 'cmd_down')"
check "  37f (control) a knob absent before 'ndt down' stays absent, rc 0"         "0:absent" "$(rc_of_out "$OUT"):$(k37)"
hasnt "  37f with no line about it"                                                "telemetry knob" "$OUT"

# (g) a knob that cannot be removed: said, and the exit code does not change
reset_fix; rm -f "$DM"; seed37; S37="$(k37)"
OUT="$(drive 'rm() { [[ "${@: -1}" == *telemetry_override ]] && return 1; command rm "$@"; }; cmd_down')"
check "  37g a knob that cannot be removed is still there"                         "$S37" "$(k37)"
has   "🔴 37g and the teardown says it could not remove it"                        "could NOT remove p4_proxy/mininet/telemetry_override" "$OUT"
check "  37g and its rc is unchanged (0)"                                          "0" "$(rc_of_out "$OUT")"

# (h) 'ndt clean' on its own, with none of the fabric: removed; still rc 3
reset_fix; rm -f "$DM" "$FIX/manifest.json"; seed37
OUT="$(drive 'cmd_clean')"
check "🔴 37h 'ndt clean' that finds none of the fabric removes the telemetry knob" "absent" "$(k37)"
has   "  37h and says which word it removed"                                       "telemetry knob cleared: cooperative" "$OUT"
has   "  37h and names what it found gone"                                          "found no bmv2 switch, no Mininet host or switch process and no topo session" "$OUT"
check "  37h its rc is still 3 (nothing to judge)"                                 "3" "$(rc_of_out "$OUT")"

# (i) 'ndt clean' over a fabric still running: kept, and said
reset_fix; rm -f "$DM"; seed37; S37="$(k37)"
OUT="$(FX_BMV2=10 drive 'cmd_clean')"
check "🔴 37i 'ndt clean' over bmv2 still running keeps the telemetry knob"        "$S37" "$(k37)"
has   "  37i and says it is kept, naming what is there"                            "10 bmv2 switch(es)" "$(kept37 "$OUT")"
check "  37i at rc 1"                                                              "1" "$(rc_of_out "$OUT")"

# (j) a refused 'ndt clean' measured nothing and changes nothing
reset_fix; rm -f "$DM" "$FIX/manifest.json"; seed37; S37="$(k37)"
printf 'pid=%s\nat=2026-09-12T12:00:00+0800\nby=other-owner\n' "$$" > "$DM"
OUT="$(drive 'cmd_clean')"
rm -f "$DM"
check "  37j a refused 'ndt clean' (rc 5) leaves the telemetry knob as it was"     "5:$S37" "$(rc_of_out "$OUT"):$(k37)"
hasnt "  37j and prints nothing about it"                                           "telemetry knob" "$OUT"

# (l) 'ndt clean' while the kernel this stack registered still holds :8000. The knob is removed (the decision is
# bmv2, Mininet and the topo session, as for up.target), and the line that says so names exactly those, so it does
# not contradict "the fabric this stack started is still up" printed in the same run about the kernel's port.
reset_fix; rm -f "$DM" "$FIX/manifest.json"; seed37; ledger kernel 2511227
OUT="$(drive 'FX_HELD="8000:2511227"; cmd_clean')"
has   "  37l (premise) the same run says the fabric this stack started is still up"  "the fabric this stack started is still up" "$OUT"
check "  37l the telemetry knob is removed: no bmv2, Mininet node or topo session"   "absent" "$(k37)"
has   "🔴 37l and the cleared line names what was found gone"                       "found no bmv2 switch, no Mininet host or switch process and no topo session" "$OUT"
hasnt "🔴 37l and does not say it found none of the fabric"                         "none of the fabric" "$(grep -F 'telemetry knob' <<<"$OUT")"

# (m) a knob with no directive line (a comment only) is removed too, and named "no source"
reset_fix; rm -f "$DM"; printf '# only a comment\n' > "$K37"
OUT="$(drive 'cmd_down')"
check "  37m a knob with no directive line is removed"                              "absent" "$(k37)"
has   "  37m and the line names it 'no source'"                                     "telemetry knob cleared: no source" "$OUT"

# (n) a standalone 'ndt clean' that cannot remove the knob says so and keeps its exit code: 3 with nothing found,
# 1 with something red (a stranger on a port, which is not the fabric, so the removal is tried)
reset_fix; rm -f "$DM" "$FIX/manifest.json"; seed37
OUT="$(drive 'rm() { [[ "${@: -1}" == *telemetry_override ]] && return 1; command rm "$@"; }; cmd_clean')"
check "  37n 'ndt clean' that cannot remove the knob, nothing found: rc 3, said"    "3:1" "$(rc_of_out "$OUT"):$(grep -c 'could NOT remove p4_proxy/mininet/telemetry_override' <<<"$OUT")"
reset_fix; rm -f "$DM" "$FIX/manifest.json"; seed37
OUT="$(FX_HELD="8080:777" drive 'rm() { [[ "${@: -1}" == *telemetry_override ]] && return 1; command rm "$@"; }; cmd_clean')"
check "  37n and with a stranger on a port: rc 1, said"                             "1:1" "$(rc_of_out "$OUT"):$(grep -c 'could NOT remove p4_proxy/mininet/telemetry_override' <<<"$OUT")"
rm -f "$K37"

# (o) an 'ndt down' a guard refuses (another teardown of this checkout is running) touches nothing and says nothing
# about the knob
reset_fix; rm -f "$DM"; seed37; S37="$(k37)"
printf 'pid=%s\nat=2026-09-12T12:00:00+0800\nby=other-owner\n' "$$" > "$DM"
OUT="$(drive 'cmd_down')"
rm -f "$DM"
check "  37o a refused 'ndt down' (rc 5) leaves the telemetry knob as it was"      "5:$S37" "$(rc_of_out "$OUT"):$(k37)"
hasnt "  37o and prints nothing about it"                                           "telemetry knob" "$OUT"
rm -f "$K37"

# (k) absent before 'ndt clean': absent after, no line
reset_fix; rm -f "$DM" "$FIX/manifest.json" "$K37"
OUT="$(drive 'cmd_clean')"
check "  37k (control) a knob absent before 'ndt clean' stays absent, rc 3"        "3:absent" "$(rc_of_out "$OUT"):$(k37)"
hasnt "  37k with no line about it"                                                "telemetry knob" "$OUT"
rm -f "$K37"

# ==========================================================================================
section "38. a standalone 'ndt clean' keeps the app knob while any of the fabric is there"
# ==========================================================================================
# [Co-developed with claude code -- Adam]
# p4_proxy/mininet/app_package_override names the package a running fabric was built from. A standalone `ndt clean`
# used to remove it at its top, before it had looked, so a clean taken over a live --app fabric left `ndt status` and
# a restarted proxy describing the baseline fabric. It now goes on the readings that decide the telemetry knob and
# .test_run/up.target, and stays, said in one line, while any of the fabric is there. `ndt down` still clears it
# whatever its verify finds (38e).
K38="$FIX/p4_proxy/mininet/app_package_override"
k38() { if [[ -e "$K38" ]]; then sha256sum < "$K38" | cut -c1-16; else echo absent; fi; }
seed38() { printf '# written by ndt up p4 --app at 2026-12-14T00:00:00Z\n/pkgs/mine\n' > "$K38"; }
kept38() { grep -F "kept the app package knob" <<<"$1"; }

# (a) bmv2 still running: kept byte for byte, said once, rc as the fabric gives it
reset_fix; rm -f "$DM" "$K37"; seed38; S38="$(k38)"
OUT="$(FX_BMV2=10 drive 'cmd_clean')"
check "🔴 38a 'ndt clean' over bmv2 still running keeps the app knob"              "$S38" "$(k38)"
has   "  38a and one line says so, naming the package and what is there"          "/pkgs/mine): this check did not show the fabric gone (10 bmv2 switch(es))" "$(kept38 "$OUT")"
check "  38a said once"                                                            "1" "$(kept38 "$OUT" | grep -c .)"
has   "  38a and it names both ways the knob goes"                                 "the next 'ndt down', or the next 'ndt clean' that finds none of the fabric, clears it." "$(kept38 "$OUT")"
hasnt "  38a and it does not say it cleared it"                                    "app package cleared" "$OUT"
check "  38a at rc 1"                                                              "1" "$(rc_of_out "$OUT")"

# (b) none of the fabric: cleared, naming what was found gone; rc 3 as before
reset_fix; rm -f "$DM" "$FIX/manifest.json" "$K37"; seed38
OUT="$(drive 'cmd_clean')"
check "🔴 38b 'ndt clean' that finds none of the fabric clears the app knob"       "absent" "$(k38)"
has   "  38b and names what it found gone"                                         "app package cleared: /pkgs/mine -- this check found no bmv2 switch, no Mininet host or switch process and no topo session" "$OUT"
check "  38b its rc is still 3 (nothing to judge)"                                 "3" "$(rc_of_out "$OUT")"

# (c) a topo session nobody could read may be the fabric: kept
reset_fix; rm -f "$DM" "$FIX/manifest.json" "$K37"; seed38; S38="$(k38)"
OUT="$(FX_TOPO_SESSION=refused drive 'cmd_clean')"
check "🔴 38c a topo session it could not read keeps the app knob"                 "$S38" "$(k38)"
has   "  38c and says so"                                                          "a topo session it could not read" "$(kept38 "$OUT")"

# (d) a refused standalone clean (another teardown running) touches nothing and says nothing about it
reset_fix; rm -f "$DM" "$FIX/manifest.json" "$K37"; seed38; S38="$(k38)"
printf 'pid=%s\nat=2026-09-12T12:00:00+0800\nby=other-owner\n' "$$" > "$DM"
OUT="$(drive 'cmd_clean')"
rm -f "$DM"
check "  38d a refused 'ndt clean' (rc 5) leaves the app knob as it was"           "5:$S38" "$(rc_of_out "$OUT"):$(k38)"
hasnt "  38d and prints nothing about it"                                          "app package" "$OUT"

# (e) 'ndt down' is unchanged: it clears the app knob even when its verify still finds bmv2
reset_fix; rm -f "$DM" "$K37"; seed38
OUT="$(FX_BMV2=10 drive 'cmd_down')"
check "  38e 'ndt down' still clears the app knob over bmv2 its sweep did not remove" "absent" "$(k38)"
has   "  38e saying why, as before"                                                "app package cleared: /pkgs/mine -- this checkout is being put back" "$OUT"

# (f) a standalone clean whose removal fails is still red, as before
reset_fix; rm -f "$DM" "$FIX/manifest.json" "$K37"; seed38
OUT="$(drive 'app_knob_clear() { return 1; }; cmd_clean')"
check "  38f an app knob 'ndt clean' cannot remove makes it rc 1, not 3"           "1" "$(rc_of_out "$OUT")"
rm -f "$K38"

# ==========================================================================================
# The skip count has its own line and the summary below keeps its shape: tools/test_workflow/
# l1_unit_tests.sh reads "N passed, M failed" anchored at both ends, and counts a line that starts
# with "SKIP:" as a skipped suite, so neither is changed here. A skipped cell is never in PASS.
(( SKIP > 0 )) && printf '\n%d cell(s) skipped (see the "skip" lines above); they are not in the passed count\n' "$SKIP"
printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
