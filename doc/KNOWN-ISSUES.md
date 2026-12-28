# Known issues

This file lists the defects that are open in this repository's `main` branch. Each entry says what a
user sees, when it happens, why (with the place in the code), and what to do about it.

Defects that have been fixed are not listed here; their codes are kept in `doc/FIXED-ISSUES.md`. An
entry is cited by its code, for example `B-9`. Codes are stable and are never reused.

Some entries end with a failure direction, which says how the symptom misleads:

- **optimistic**: a reading or a verdict says healthy when something is broken;
- **pessimistic**: it says broken, absent or idle when it is not;
- **silent**: nothing in the reply, the logs or the status output shows that anything went wrong.

Code locations (`path:line`) are given for `main` at commit `7b1d604b6`; lines move as the code
changes, so search for the quoted names if a line has drifted. An entry whose title starts with "if"
applies only when that condition holds; the others occur in ordinary use. Things that look like
defects but are limits of the environment or of the measurement are at the end, under "Limitations".

---

## Running a lab with `ndt`

### G-33 `ndt check` reports DOUBLE-COUNTING and exits 4 when a link has just failed

**What you see.** While traffic flows and a link is cut (for example with `tc netem loss 100%` on an
interface), `ndt check` prints `DOUBLE-COUNTING -- twin is <r>x ground truth` and exits with 4, although
nothing is counted twice: the twin is only lagging behind the measured traffic, which dropped.

**When.** `ndt check` with traffic flowing, within a few seconds after a link fault or any sudden
fall in the real rate.

**Why.** The verdict is chosen by the ratio alone: above 1.5 it prints DOUBLE-COUNTING and the command
exits 4 (`tools/test_workflow/ndt`, `cmd_check`: `verdict_lines` and the `sys.exit(4)` after `twin_bps / truth_bps > 1.5`). The verdict word no longer names a mechanism,
and the lines under it list both possible causes (stacked duplicates, or a lagging twin) side by
side from the per-sub-window ratios (`cause_lines` in `cmd_check` of `tools/test_workflow/ndt`); but a lag still produces
the same word and the same exit code as a real stack of duplicates.

**What to do.** Read the cause lines under the verdict, not the exit code alone: they say whether every
sub-window was over the band over a steady ground truth (the shape of stacked duplicates) or only some
of them while the ground truth moved (the shape of a lag), and name both causes when the window cannot
say. Repeat the check once traffic has been steady for a few seconds. With no traffic `ndt check`
compares nothing and exits 0; that 0 does not mean the fabric is healthy (`ndt help` says so).

Failure direction: pessimistic (a fault is read as duplication).

### G-36 `ndt status --check` after a completed `ndt down` always exits 3 ("could not check")

**What you see.** On an idle machine, after an `ndt down` that left none of the fabric behind,
`ndt status --check` prints `check: COULD NOT CHECK -- no 'ndt up' target recorded in this checkout`
and exits 3.

**When.** After every `ndt down` whose own `verify clean` finds none of the fabric itself (no bmv2
switch, no Mininet host or switch process, no topo session): that `ndt down` clears the recorded
`ndt up` target, `.test_run/up.target` (`tools/test_workflow/ndt`, `cmd_down`: the `clear_up_target` call under
`CLEAN_FABRIC_LEFT`; the function is `clear_up_target`). If the fabric is still there the record is kept and `--check` does not answer 3: `ndt down`
keeps it when `verify clean` still finds bmv2 switches, Mininet hosts or switches, the topo session, or a
topo session it could not read (for example because the lab helper's sudo grant is missing), and when its
own `verify clean` was refused because another `ndt down` is running (`cmd_clean`, the assignment of `CLEAN_FABRIC_LEFT` that `cmd_down` reads). It then prints what it
found and "kept the 'ndt up' target record", and `ndt status --check` goes on comparing the running lab
with that record. Anything else `verify clean` reports (a stranger on a port, the app knob) does not keep
it (`cmd_down`, the same test of `CLEAN_FABRIC_LEFT`). A kept record goes with the next `ndt down` that finds none of the fabric, or with the
next `ndt up` that builds a fabric (one that refuses leaves it as it is); once the fabric is gone you can
remove it yourself with `rm .test_run/up.target` (`up_target_kept` prints the same advice; user guide, section 4.9).

**Why.** `--check` compares the running lab with the recorded `up` target; with no target there is
nothing to compare (`tools/test_workflow/ndt`, `cmd_status`: the `utrc == 3` branch). It does not fall back to checking that
nothing should be running. This is documented behaviour (`doc/2026-11-05_user-guide.md`, section 4.5,
exit-code table); whether `--check` should do more after `down` is undecided.

**What to do.** If `ndt down` printed "kept the 'ndt up' target record", the fabric it names may not be
gone (or, if its own check was refused, was not measured): fix what it says (for a missing sudo grant, the
line it prints) and run `ndt down` again. To confirm that a lab is down, use `ndt clean` (it asserts that no lab process, topo session or
listening lab port is left). On a lab that is already down it exits 3, "there was nothing to judge", and both 0 and 3
mean down (`ndt help`, the exit codes of `clean`; user guide, section 4.10). To compare a state before and after,
compare the full `ndt status --check` output (rc 3 and the same list of problems), not the exit code against 0; plain
`ndt status` always exits 0 (`doc/2026-11-05_user-guide.md`, section 4.5).

### G-39 After a failed P4 bring-up, the pane that `ndt up p4` points to is already gone

**What you see.** When the bmv2 topology bridge exits early, `ndt up p4` stops waiting after about
6 seconds and prints the last lines of `.test_run/logs/topo.log`, then rolls back. It also prints
`look at the pane: sudo -n <helper> topo-out 40`, but that pane no longer exists, so the command
answers that there is no topo session. A bring-up done by hand with the helper (not through `ndt`)
loses the abort message the same way.

**When.** The bridge process dies before the fabric is up (a missing module, a bad package).

**Why.** The helper starts the bridge in a detached tmux session (`p4_topo_start` in `tools/test_workflow/ndtwin-lab`)
without `remain-on-exit`, and tmux removes the session when the bridge exits. `ndt` notices the missing
session at two checks in a row and prints the `look at the pane` line, and then the log tail
(`up_p4` in `tools/test_workflow/ndt`, the wait loop after `topo-start`).

**What to do.** Read `.test_run/logs/topo.log` (the bridge writes its output there as well); `ndt up p4`
prints its tail. For a hand-run bring-up, read that file directly.

### G-59 `ndt status` can show a missing sudo grant as granted

**What you see.** On a machine where `sudo` refuses a command without printing a line that starts with
`sudo:`, the sudo-grant row of `ndt status` says the grant is present, and `ndt status --check` can be
green although the grant is missing.

**When.** Only for these refusals: a refusal that prints nothing at all (a wrapper or shim); a refusal
that follows only a listed harmless warning (such as `unable to resolve host`); a refusal worded without
the `sudo:` prefix. The last case could be the Rust `sudo-rs`; its actual wording has not been checked.

**Why.** The probe treats a non-zero exit with no `sudo:` line as "the program ran and failed on its own",
which means the grant is live (`tools/test_workflow/sudo_surface.sh:242-256`). A refusal of that shape
is indistinguishable from stderr alone. The behaviour is pinned as a known limit in
`tests/shell/test_ndt_sudo_surface.sh:529-567`.

**What to do.** If `ndt` later fails with a sudo error although `ndt status` showed the grant, test the
grant by hand (the user guide's section 3.2 lists each rule and the command it covers). Steps that tear
things down decide on the command's exit status, not on this row, so no wrong teardown follows.

Failure direction: optimistic (limited to the status wording).

### G-62 The residue report can say "no flow entry arrived during that window" while the app's own rules are still on the switches

**What you see.** After `ndt apps stop`, or in `ndt apps orphans` and `ndt status --check`, the report
says no flow entry arrived during the app's time window (exit code 0), while rules the app installed
during its first second, or shortly before it stopped, are still present on the switches.

**When.** Rules installed in the first second after the app started; rules installed just before the
recorded end of the window (up to the age of the kernel's cached flow table, about 10 seconds, and
longer while the cache is carried forward after failed polls).

**Why.** Two edges of the window are fixed in whole seconds from the clock of a different moment. The
start is the app's elapsed time in whole seconds (`ps etimes`) turned into an absolute time
(`app_started_at` in `tools/test_workflow/ndt`), which can be up to a second late; it is stored when the app
is stopped (`app_stop` calls `app_window_record`). A rule's age is `now - duration_sec`, and the
table that supplies `duration_sec` is the kernel's cached copy, polled about every 10 seconds
(`residue_report` in `tools/test_workflow/ndt`), so the age can be later than the real install time by the age of the cache.
Rules outside the window are by design not reported.

**What to do.** Do not read "no flow entry arrived" as proof that the app left nothing behind. Read the
switch tables from the controller's REST API (not from the kernel's cached copy) for the rules the app
is known to install. Waiting before you run the report does not help: a rule's install time is computed
from the cached table as it was last polled, and the window's end is fixed when the app is stopped
(`app_window_record` and `app_stop` in `tools/test_workflow/ndt`), so no amount of waiting closes the gap. This applies to OVS
only. On P4 rules are dated from the proxy's own read of the switches (`GET /p4/rule_clock`, not the
kernel's cached copy), and an app's window starts at the monotonic clock minus the app's `ps etimes`
and one second; the cases it cannot date are listed under Limitations, "On P4, `ndt` cannot date some
rules". The P4 dating was run on a live fabric on 2026-12-11 and 2026-12-13 for the cases the user guide, section
4.5, names; the others have not been verified on one. None yet that makes the window exact
on OVS.

Failure direction: optimistic.

### G-64 (if `ndt up p4` reused a running fabric and then failed) A port can be taken as the fabric's on the switch manifest's word alone

**What you see.** The rollback prints `held by the fabric this run reused, which stays up: <ports>`.
Those ports do not make the rollback incomplete, and the line does not say which process holds them.

**When.** `ndt up p4` finds a fabric already up and built from the inputs this run would build it from
(`already up: ... reusing`; a fabric built from other inputs is rebuilt instead), fails after it has called
`stack.sh up`, and rolls back what it started. The fabric is left running, so it still holds its switches' gRPC and Thrift
ports when the rollback reads them again.

**Why.** After its stages have run, the rollback reads again each port that `stack.sh down` named as
held by a process it did not start (`rollback_up` in `tools/test_workflow/ndt`). (When a stack component
was already running before the bring-up, the rollback stops only the components it started, with
`stack.sh stop`, and reads their ports itself; those are never switch ports.) A port that is still
held then is counted as the reused fabric's when two things hold. The switch manifest
(`/tmp/ndtwin_p4_switches.json`, read by `ndt_manifest_ports`) lists it as a switch's `grpc_port` or
`thrift_port`. And the port table gives it a bmv2 row (`ndt_port_is_bmv2`). The manifest is opened as
a plain file and checked only for its shape. Its owner, its mode and whether it is a symlink are not
checked, and the pid that holds the port is not compared with the switch `pid` the manifest records.
A manifest left over from an earlier fabric, or one written by another user, can therefore let a port
that some other process holds pass as the fabric's.

**What to do.** When that line appears, check the holder of each listed port with `ss -ltnp` and
confirm that it is one of the running fabric's `simple_switch_grpc` processes. A holder owned by
another user may show no process name unless `ss` is run with privileges.

Failure direction: optimistic.

### G-65 `ndt up`, `ndt down` and `ndt clean` take turns only within one checkout

**What you see.** Two `ndt` verbs that change the lab, started from two checkouts of this repository on
the same machine, are not refused. A `ndt down` from one checkout can tear down a fabric that an
`ndt up` from the other is still building.

**When.** Only across checkouts. Within one checkout a second `ndt up`, `ndt down` or standalone `ndt clean`
is refused with rc 5 while another is running (the "One lab-changing verb at a time" paragraph of
`ndt help`). A bring-up from a second checkout is also refused before it builds anything when the
helper acts in another tree (`guard_lab_acts_in_this_tree`); a teardown is not.
An `ndt up` does not stop a topology session it did not start: one that is there at `[1/3]` and that its
decision did not see, or one that makes its own `topo-start` (on OVS `ovs-topo-start` or `ovs-topo-4host`) fail
with `topo session already running`, is refused with rc 5 and left running (a helper call run by hand, a
script that calls the helper, an older `ndt`). A session it had already seen when it decided to build (a
fabric of another size, say) is still replaced. One that its own `topo-stop` failed to end is not replaced:
that bring-up rolls back with rc 1. Four things are not covered. The orphan sweep before `[1/3]` is machine-wide (`ndtwin-lab
cleanup`), so a session that starts during it can lose its bridge or switches. The knob writes before
`[1/3]` can shape a session started by hand in that window, and are then put back. The check compares
presence only: a session that was replaced by another one between the decision and `[1/3]` is stopped as the
one that was seen. Last, the refusal is recognised by the sentence the helper dies with, as the installed
helper words it; a helper installed from an older tree that words it differently is not recognised, and the
bring-up then falls back to the rollback it had before, which stops that session.

**Why.** The verbs record that they are running in `.test_run/up.inflight`, `down.inflight` and
`clean.inflight` of the checkout they run from (`run_marker`, `run_take` and `with_run_lock` in
`tools/test_workflow/ndt`). The lab itself, the helper's tmux session and bmv2's ports, belongs to the machine.
A lock shared by every checkout would need a directory every user can write and none can plant a path in;
`/run/ndtwin-lab` is owned by root and a fixed path under `/tmp` can be pre-created by someone else, so
there is none.

**What to do.** Use one checkout of the repository per machine for `ndt up` and `ndt down`, or say who is
using the lab with `ndt claim` and read `ndt status` before you start a verb from another checkout.

Failure direction: optimistic.

### G-67 (if `NDTWIN_P4_TOPO_FILE` is set) `ndt up p4 <n>` builds the fabric before that variable's model is checked

**What you see.** With `NDTWIN_P4_TOPO_FILE` exported and naming a model whose host count is not the
one being built, `ndt up p4 <n>` is not refused at the start. `[1/3]` builds the fabric from the
`setting/` model of `<n>` hosts; at `[2/3]` the P4 proxy refuses to start, and `ndt up` prints the
last lines of the proxy's log (`.test_run/logs/p4_proxy.log`), which end in a `TopologyModelError`
that says `NDTWIN_P4_TOPO_FILE=<file> declares <m> hosts but this run wants <n> ...`; the bring-up
then rolls back. The same mismatch in `NDT_TOPO` is refused before anything is built (rc 5; user
guide, section 4.4).

**When.** `ndt up p4` without `--app`, from a shell that exports `NDTWIN_P4_TOPO_FILE`. With `--app`,
a value that names another file than the package's model is refused before anything is built.

**Why.** `ndt` compares `NDTWIN_P4_TOPO_FILE` with the model only for an app package (`up_p4` in
`tools/test_workflow/ndt`: the `for tv in NDT_TOPO NDTWIN_P4_TOPO_FILE` loop, inside the `--app`
block). The topology is started through the lab helper under sudo, whose reset environment does not
carry the variable, so it picks its model by host count (`fabric_model` in
`p4_proxy/mininet/p4_testbed_topo.py`, and the comment on the model choice in the same file). The
proxy is started by `tools/test_workflow/stack.sh` with the caller's environment and loads its model
at start (`load_fabric_model` in `p4_proxy/proxy_agent/main.py`), where `topo_from_json.model_path`
(`p4_proxy/mininet/topo_from_json.py`) refuses a model whose host count differs. When `stack.sh`
fails, `up_p4` prints the proxy log's last 10 lines (`proxy_log_tail`) and calls `rollback_up`.

**What to do.** `unset NDTWIN_P4_TOPO_FILE` before `ndt up`. To hand the kernel a model file of your
own on P4, use `NDT_TOPO`, which may name only a file that describes the same network as the model
the fabric is built from and is checked before anything is built (user guide, section 4.4).

### G-68 (if NTG's hosts file is not valid YAML) `ndt up p4` is not refused, and the fabric stops seconds after it is built

**What you see.** When the hosts file NTG reads its mode from (the file `ndt ntg` names) has a mode
line `ndt` can read but is not valid YAML elsewhere, `ndt ntg` still reports the mode and `ndt up p4`
is not refused. NTG fails to load the file when the topology hands it the fabric; the topology tries
five times in all, a second apart, and then stops every switch, a few seconds after the fabric was
built. NTG's error is printed in the topology pane, which goes away with the topology session (G-39);
it is not in `.test_run/logs/topo.log`, which stops copying the topology's output while NTG runs and
then records the teardown.

**When.** A hosts file whose `Mininet_Testbed` mode line is one plain `mode: <word>` line with a word
NTG knows, while some other part of the file does not parse (an unclosed bracket, say).

**Why.** `ndt` reads NTG's hosts file line by line and not as YAML (`p4_proxy/mininet/ntg_config.py`,
its docstring: it is "a line reader, not a YAML loader"), and `ndt up p4` refuses only a mode NTG does
not know or a hosts file that is not there (`ntg_up_refusal` in `tools/test_workflow/ndt`). NTG
itself hands its config to nornir, whose inventory opens the hosts file (the same docstring), and
loads it as YAML when NTG starts, outside the error handling of NTG's command loop, so a file that
does not parse makes NTG's start raise (read in NTG's `network_traffic_generator.py`). The
topology calls NTG five times in all, a second apart, and then returns, which tears the fabric down
(`_ntg_loop` and `main` in `p4_proxy/mininet/ntg_bmv2_topo.py`).

**What to do.** After editing NTG's hosts file, check that it loads as YAML before `ndt up p4`. If a
P4 bring-up loses its switches a few seconds after `[1/3]`, check that file first.

---

## The northbound API

### B-2 Locks do not give mutual exclusion in one ordinary case

B-2 had two cases, cited in the source as B-2① (renewing an expired lock) and B-2② (a lock with no
owner). Case ① is fixed; this entry is case ②.

**What you see.** A client that holds no lock can release or renew another client's lock. The real
holder only learns it when its next renewal fails. Two applications that both use `routing_lock` can
each believe they own the network.

**When.** `POST /ndt/release_lock` and `/ndt/renew_lock` without a `lease` number in the JSON body; a
lease sent as a query parameter or as a string counts as none. (Case ①, renewing an already expired
lock, is refused with 412; that part is fixed.)

**Why.** A lock records only that it is held and when it expires; it has no owner
(`include/ndt_core/lock_management/LockManager.hpp:19-33`). A lease id exists and a caller that passes it
back as `lease` is refused when the lock has moved on (`:526`, `:552`, `:687`, `:713`), but a call with
no `lease` is acted on by name alone and only counted (`:564-570`, `:725-731`). The switch that would make
the lease mandatory, `setRequireLeaseId`, is off by default and nothing calls it (`:73`, `:215`;
`HttpSession::handleRenewLock` and `HttpSession::handleReleaseLock`).

**What to do.** Pass the `lease` value returned by `acquire_lock` to every `renew_lock` and
`release_lock`, as a number in the JSON body: a query parameter or a string is silently ignored, as if
it were absent (`include/ndt_core/lock_management/LockManager.hpp:352-354`). That protects you from
acting on a lease that has since changed hands. It does not stop another client that omits `lease`; none
yet for that.

Failure direction: silent (both clients get 200).

### B-3 Historical logging answers "enabled" but writes no rows on a `ndt up` lab

**What you see.** `POST /ndt/historical_logging?state=enable` answers 200 with
`"status":"not_applicable"`, `"recording":false`, and a message saying that no rows will be written.
No historical link data is recorded.

**When.** Whenever the kernel runs in MININET mode, which is how `ndt up` always starts it
(the kernel's launch line in `cmd_up` of `tools/test_workflow/stack.sh`, `--mode mininet`). Outside MININET mode, the same reply is given when the recorder
thread is not running or when every write to the output directory fails.

**Why.** The recorder is not started in MININET mode, and says so in the kernel log
(`src/ndt_core/data_management/HistoricalDataManager.cpp:63-72`). The endpoint reports this honestly
(`HttpSession::handleSetHistoricalLoggingState`). The reply is 200, so only the `recording` and `status`
fields tell the case apart from a working recorder.

**What to do.** Read `recording` (and `reason`), not the status code. Use a deployment mode that records
if you need history; there is no way to record in a `ndt up` lab.

### B-17 (TESTBED mode, if a switch reports interface speed 0) A link's utilisation becomes `null` and its bandwidth 0

**What you see.** If a switch's sFlow counter samples carry an interface speed of 0, the standard
"unknown speed" value, the link's utilisation in `get_graph_data` is `null` and its bandwidth is
overwritten with 0.

**When.** Only in TESTBED mode (real switches), and only for a switch that sends interface speed 0.
In MININET mode, which is how `ndt up` always starts the kernel, counter samples are discarded before the
division (`src/ndt_core/collection/FlowLinkUsageCollector.cpp:1304-1309`), so no `ndt up` lab can hit it.
This was found by reading the code and has not been reproduced.

**Why.** The counter-sample handler divides by the reported speed and stores it as the link bandwidth
without a zero check (`src/ndt_core/collection/TopologyAndFlowMonitor.cpp:3254-3267`; the sample is
passed through unchecked at `src/ndt_core/collection/FlowLinkUsageCollector.cpp:1319-1366`). A topology
file that declares a zero bandwidth is refused at load, but a switch can still report one
(`src/ndt_core/collection/TopologyAndFlowMonitor.cpp:277-279`).

**What to do.** None yet. If a link shows `null` utilisation and `link_bandwidth_bps` 0 while traffic
flows, check the interface speed that the switch reports.

Failure direction: silent.

### B-21 A fully delivered low-rate flow drops out of the default flow view

(The reverse case of the fixed defect cited as "B-x", in which ended flows were listed as active; see
`doc/FIXED-ISSUES.md`. Most citations of "B-x" in the source mean that fixed case.)

**What you see.** A flow that sends fewer than about 90 packets per second is sometimes missing from
`/ndt/get_detected_flow_data` (default view) and from `get_num_of_flows_passing_a_switch`, although every
packet is delivered. Below about 22 packets per second it is missing more often than present.

**When.** Low packet rates with 1-in-256 sampling. The limit is a packet rate, not a bit rate: with the
same bandwidth and smaller frames the flow is seen again. Measured with one flow, 1,400-byte frames,
3 hops, 30 one-second polls per cell: the default view listed it 30 of 30 times at 179 pps, 26 of 30 at
89 pps and 16 of 30 at 22 pps. `?liveness=all` was still 30 of 30 at 22 pps and began to miss
only around 5 pps. `get_num_of_flows_passing_a_switch` was the narrowest: 21 of 30 at 179 pps, 6 of 30 at
22 pps.

It applies to cooperative telemetry and OVS. With link telemetry it applies to a flow only until one of
its packets has been sampled (on average 256 / (links x packets a second) seconds) and to the flows link
telemetry does not follow (P4 application guide, section 6): a followed flow is sampled 10 to 20 times a
second on every link and stays in the default view while it sends about one packet a second or more.
That has not yet been verified on a live fabric.

**Why.** A flow is "active" only if a sample for it arrived in the last 3 seconds
(`include/ndt_core/collection/FlowLinkUsageCollector.hpp:91`), and the per-edge flow sets used by the
count are emptied after 2 seconds (`src/ndt_core/collection/TopologyAndFlowMonitor.cpp:6061-6108`). At
1-in-256 sampling a slow flow produces too few samples. The behaviour is documented
(`doc/2026-01-02_ndt_api.md`, section 4).

**What to do.** Do not treat absence from the default view as a stopped flow. Use `?liveness=all` plus
`last_seen_ms`; size polling to the packet rate. None yet for the count endpoint.

Failure direction: pessimistic (and optimistic for a caller that shuts down paths it thinks are idle).

### C-8 `last_sample_age_seconds` is -1.0 for a link that has never been sampled

**What you see.** In `get_graph_data`, an edge's `last_sample_age_seconds` is -1.0 when no sample has
ever arrived for it, in a field that is otherwise an age in seconds. `agent_last_sample_age_seconds`
has the same convention.

**When.** Any edge that has not been sampled since the kernel started, for example before telemetry
starts or on an edge nobody samples.

**Why.** Deliberate sentinel: `-1.0` means "never", not "a long time ago"
(`src/ndt_core/collection/FlowLinkUsageCollector.cpp:2016-2020`, serialised as is by
`HttpSession::handleGetGraphData` as `last_sample_age_seconds`). The contract does not bound the value
from below.

**What to do.** Treat a negative value as "never sampled" before doing arithmetic on it. Do not use
`telemetry_status` instead: it is decided per switch, so an edge that was never sampled on a switch that
is sampling other ports reads `idle` with -1.0, and `unknown` means only that the whole switch has never
reported (`src/ndt_core/collection/FlowLinkUsageCollector.cpp:2020`, `:2023-2029`, `:2038-2045`).

### C-9 A link whose telemetry went silent reports usage 0, the same as an idle link

**What you see.** When sFlow reports stop arriving for a link, `get_graph_data` still shows
`link_bandwidth_usage_bps` and `link_bandwidth_utilization_percent` as 0, exactly as for a link with
no traffic. `telemetry_status` is `silent` then, but `silent` is not a fault test: it means that no
sample has arrived from that switch on any port within the window, and a switch that is idle on every
port looks the same. Agents report only for the flows they sample, and MININET mode discards counter
samples (`src/ndt_core/collection/FlowLinkUsageCollector.cpp:1593-1595`, `:1304-1309`); the code
documents the false positive as deliberate (`include/ndt_core/collection/FlowLinkUsageCollector.hpp:291-294`).

**When.** After traffic stops and the sampling agent goes quiet (the window is 5 seconds,
`include/ndt_core/collection/FlowLinkUsageCollector.hpp:312`), for as long as the edge stays in the
graph.

**Why.** The usage fields are always numeric (`HttpSession::handleGetGraphData`, `link_bandwidth_usage_bps`
and `link_bandwidth_utilization_percent`); the silence is carried only by `telemetry_status` (same function;
`src/ndt_core/collection/FlowLinkUsageCollector.cpp:2022-2042`).

**What to do.** Read `silent` as "cannot tell": it covers a broken telemetry path and a switch with
nothing to report alike. A consumer that acts on low usage (a power-saving decision, a top-k list, a
threshold) can act only when `telemetry_status` is `live` or `idle` for the link; that protects it from a
fault, but it also means it can never act on a switch that carries no traffic at all. A power-saving
consumer therefore cannot power off a completely idle switch from this signal, and needs another source
to tell an idle switch from a broken one.

Failure direction: optimistic.

### C-11 (P4, if a switch receives more packets than it can read) A link into it reads far less than what arrives

**What you see.** In `get_graph_data`, the `link_bandwidth_usage_bps` of an edge into a bmv2 switch that
is at its packet-rate limit reads far below what arrives on the link. `left_link_bandwidth_bps` and
`link_bandwidth_utilization_percent` are derived from it, so they are off with it. The edge's
`telemetry_status` stays `live` and its `last_sample_age_seconds` small. Measured on 2026-11-15 on an
edge from a host: 4.2 Mbit/s against 82.8 Mbit/s arriving, 64-byte payloads at about 96,000 packets
per second. `ndt check` does not look at an edge from a host: it compares the twin with the
interfaces' transmit counters on links between switches only, as one ratio over all of them. It prints
`under-counting` when that ratio is below 0.5, and still exits 0 (`tools/test_workflow/ndt`, `cmd_check`:
`twin_rates` and `verdict_lines`).

**When.** With `cooperative` telemetry, on a bmv2 switch that receives packets faster than it reads them
(see "F-bmv2" under Limitations). `auto`, the default, uses `cooperative` for a switch that runs
NDTwin's own pipeline and `link` for one running your program; `--telemetry` or a package's own
declaration can choose `cooperative` for the latter (`p4_proxy/mininet/app_package.py`,
`telemetry_source`). `link` telemetry counts what arrives.

**Why.** With `cooperative` telemetry the switch samples its own input: it clones a sampled packet at
the end of its ingress control (`p4_proxy/p4_src/ndtwin_switch.p4:411`, in `MyIngress`; for a program
that includes the telemetry library, `p4_proxy/p4_src/ndtwin_telemetry.p4:203`), so a packet that bmv2
never read is never sampled and is missing from the figure. With `link` telemetry a `tc` ingress filter
on the switch-side port takes the sample before bmv2 reads the packet
(`p4_proxy/mininet/link_telemetry.py:328-351`, `_commands`). `telemetry_status` says whether samples
have arrived recently, not what they counted
(`src/ndt_core/collection/FlowLinkUsageCollector.cpp:2023-2045`).

**What to do.** Bring the fabric up with `ndt up p4 --telemetry link` (with `--app <dir>` for your own
program), or keep the offered packet rate under the switch's limit, which "F-bmv2" under Limitations
describes. The measurement above is in the API reference (`doc/2026-01-02_ndt_api.md`, section 3, "What
`link_bandwidth_usage_bps` counts depends on where the edge is sampled").

Failure direction: optimistic (an overloaded link reads as lightly loaded).

### F-17 `get_average_link_usage` averages only the busy links

**What you see.** `/ndt/get_average_link_usage` is the mean over only those switch-to-switch links that
carry traffic. With 8 busy links of 32 the reading is about 4 times the real average over all links; on
an idle network it is 0.0, which is also the true average there, but the same 0.0 is returned when no
link has a reading at all.

**When.** Always; the average has no idle links in it by construction.

**Why.** Links with `linkBandwidthUsage` 0, links that are not usable, and edges to hosts are skipped,
and 0 is returned when no link is left (`src/ndt_core/collection/TopologyAndFlowMonitor.cpp:5783-5844`).
The handler is `HttpSession::handleGetAvgLinkUsage`. The endpoint is part of the
cross-repository `/ndt/` contract, so its meaning is not changed. The P4 energy-saving example uses it
as a gate and stops its pass when the value is above its limit
(`examples/p4_energy_saving/energy_saving.py:416-420`), so an overstated value makes it skip passes.
The example also wakes a switch it turned off when the value is above `--wake-factor` times that limit
(default 2) on `--wake-after` passes in a row (default 3)
(`examples/p4_energy_saving/energy_saving.py:411-415`), so an overstated value can wake one early;
the gap between the two limits is there because the value moves with the switches that are on.

**What to do.** Compute the average yourself from `get_graph_data` (`link_bandwidth_usage_bps` over
`link_bandwidth_bps` per edge), counting the links you want in the denominator.

Failure direction: misleading both ways: too high when only some links are busy, and 0.0 cannot tell
an idle network from one with no readings.

### F-18 After a switch is powered off, its host links, and on some fabrics all its links, read up for one to two topology polls

**What you see.** After `POST /ndt/set_switches_power_state?ip=<switch>&action=off` succeeds, the
switch's node in `get_graph_data` reads `admin_state` `"off"` and `reachable` `false` at once, but
its edges keep `is_up` `true` for a while. Which edges, and for how long, depends on the fabric:

- Its edges to its hosts, and the hosts reached only through it, on every fabric: until the twin has
  found the switch unusable on two topology polls in a row. The polls are about 5 seconds apart for
  the first 90 seconds after the kernel starts and about 30 seconds apart after that, so these go
  down about 5 to 10 seconds after the power-off early on and about 30 to 60 seconds after it later,
  with `down_reason` `"switch-unreachable"`. A switch powered on again before the second of those
  polls never shows them down. An exception to that timing was seen in four runs on 2026-12-11 and
  2026-12-12 on P4 (bmv2, `ndt up p4 4`, the power-off within 1.2 seconds after `ndt up`
  returned): the P4 proxy, which announces its switches to the kernel again every 10 seconds after
  it starts until the kernel acknowledges them, at most 30 times, did so 0.38 to 0.68 seconds after
  the power-off, and the kernel recorded the switch reachable again (`recording it reachable and
  leaving admin_state off`); the first topology poll to count one switch fewer came 9.64 to 9.91
  seconds after it. As the code reads, the two-poll count began only with that poll. Whether the
  host edges went down was not read in the first two of those runs; in the last two they still
  read up when the switch was powered on again, 11.1 seconds after the power-off. The later case was measured on a live fabric on
  2026-12-11 and on 2026-12-12 (bmv2, `ndt up p4 4`, the graph read once a second, the power-off
  95 seconds after `ndt up` returned and the switch left off 75 seconds, once each day): its edges
  to its host read down 51.3 seconds after the power-off with `"switch-unreachable"` both times.
- Its edges to other switches on a P4 fabric where every switch runs NDTwin's own pipeline and the
  control plane is not `external` (every `ndt up p4 <n>` fabric): the P4 proxy's link watchdog
  reports them down once no LLDP beacon has crossed them for 15 seconds. The switches send a beacon
  every 5 seconds and the watchdog looks every 5 seconds, so that is about 10 to 20 seconds after
  the power-off. As the code reads, the watchdog's report gives `"declared"`, and the two-poll rule
  above gives `"switch-unreachable"`; once the watchdog has reported, the edges read `"declared"`
  (a declaration wins over the two-poll rule), so the reason can change only from
  `"switch-unreachable"` to `"declared"`. By the same reading, the two-poll rule can come first only
  while the polls are 5 seconds apart, in the first 90 seconds after the kernel starts. A power-off
  later than that was measured on a live fabric on 2026-12-11 and on 2026-12-12 (bmv2,
  `ndt up p4 4`, the graph read once a second, the power-off 95 seconds after `ndt up` returned,
  once each day): the switch's edges to other switches read down 11.1 seconds after it with
  `"declared"` both times. Measured on a live fabric (bmv2, `ndt up p4 4`, the graph read once a
  second, each power-off made within 1.2 seconds after `ndt up` returned), seven runs:
  all of the switch's edges to other switches read down 12 seconds after the power-off with
  `"declared"` in two runs on 2026-12-10, 16 seconds after it with `"switch-unreachable"` in a third
  that day, and 11.1 seconds after it with `"declared"` in three runs on 2026-12-11 and one on
  2026-12-12. A switch that
  stays off until they read `"declared"` shows them down even if it is powered on before the second
  poll.
- Its edges to other switches on a P4 fabric where some switch runs a package's own program, or the
  control plane is `external`: the same two-poll rule as its host edges.
- Its edges to other switches on OVS: the two-poll rule, but the controller's own link report may
  come first; this entry does not give that report's timing.

**When.** Every power-off through the API. The two-poll rule also applies to a switch that becomes
unusable for any other reason.

**Why.** The power-off marks the switch only (`TopologyAndFlowMonitor::setVertexPoweredOffByCommand`).
What it carries is taken down by `TopologyAndFlowMonitor::reconcileDerivedLiveness`, the derivation
that fixed `doc/FIXED-ISSUES.md` F-14 and F-16. It runs once per topology poll (from
`TopologyAndFlowMonitor::updateGraph`) and acts only once the switch has been unusable for
`kMissesBeforeIsolating` (2) polls in a row (`include/ndt_core/collection/TopologyAndFlowMonitor.hpp`,
with the reason for two in its comment: a power cycle or a bmv2 restart must not take its hosts down
and up again for a moment). The wait between polls is `kWhileConverging` (5 s) for `kConvergingFor`
(90 s) after the topology thread starts, then `kOnceConverged` (30 s), counted from the end of the
previous poll (`TopologyAndFlowMonitor::runLoop`), so each poll's own duration adds to the bounds.
Nothing else takes a host edge down: `/ndt/link_failure_detected` refuses one
(`HttpSession::handleLinkFailure`, `namesTwoSwitches`). The other reporters cover links between
switches only:

- On NDTwin's own pipeline the P4 proxy runs a link watchdog (`check_link_beacons` in
  `p4_proxy/proxy_agent/topology_manager.py`, with `LLDP_BEACON_INTERVAL_S` 5,
  `LINK_BEACON_TIMEOUT_S` three times that and `LINK_WATCHDOG_INTERVAL_S` equal to it), started by
  `startup` in `p4_proxy/proxy_agent/main.py` only when no switch runs a package's own program and
  the control plane is not `external`. It posts each silent link to `/ndt/link_failure_detected`,
  which takes both directions down at once (`HttpSession::handleLinkFailure`). An edge that is both
  declared and derived down reads `"declared"` (`doc/2026-01-02_ndt_api.md`, the `down_reason` row).
- On a package's own program, the link heartbeat `ndt up p4 --app` may start does not see a
  power-off: its frames go from a veth to its peer and are read there, independently of the switch
  (the heartbeat section of `tools/test_workflow/ndtwin-lab`), and the power-off only stops the bmv2
  process (`cmd_off` in `tools/p4_power_helper.py`).
- On OVS, `intelligent_router.py` forwards the controller's link-delete events to
  `/ndt/link_failure_detected` (`on_link_delete`); when the controller raises them after the power-off
  deletes the bridge is not in this repository's code.

**What to do.** Treat an edge as down when either end is a switch whose `admin_state` is `"off"` or
whose `reachable` is `false`, instead of reading the edge's `is_up` alone; the P4 energy-saving
example does this (`read_topology` in `examples/p4_energy_saving/energy_saving.py`). To see the twin's
own edge state after a power-off, wait two poll intervals (up to about 60 seconds).

Failure direction: optimistic.

### F-19 (P4, if a switch's port to a host drops packets) The twin shows that link carrying what the switch forwarded, not what reached the host

**What you see.** With a `tc ... netem` loss on the switch-side interface of a link to a host (for
example `s1-eth3`, toward `h1` on an `ndt up p4` fabric), the edge from the switch to the host in
`get_graph_data` goes on showing the traffic the switch forwards toward the host, in readings that
come and go as they did before the drops began rather than as a steady rate, although the host
receives less or nothing. The edge's
`telemetry_status` is `"unknown"` and its `last_sample_age_seconds` and
`agent_last_sample_age_seconds` are `-1.0` the whole time, as on every edge that leads to a host, so
nothing on the edge marks the figure as doubtful. `ndt check` does not flag the link either. Last
seen on a live fabric in 2026-11, with `link` telemetry: in two 20-second cuts with
`netem loss 100%` on a switch's port to a host, the host's received byte count did not move, while
the edge went on showing traffic toward it: 20 of 42 reads during the cuts were non-zero, between
2.5 and 7.6 Mbit/s, with about 1 Mbit/s being sent into the port.

**When.** On a P4 fabric, with `link` or `cooperative` telemetry, whenever the switch-side
interface of a link to a host drops packets the switch has already forwarded, such as a netem
attached by hand. With `cooperative` telemetry this was run on a live fabric on 2026-12-10 (bmv2,
`ndt up p4 4`, `netem loss 100%` on `s1-eth3`, two runs): every ping from `h3` to `h1` was lost,
while the edge from `s1` to `h1` read non-zero in 7 of 20 reads in one run and 4 of 20 in the
other. The htb shaper that Mininet puts on both ends of a link whose app package sets
`bandwidth_bps` (user guide, section 4.9) did not give this case when measured. The twin caps an
edge's usage at the link's declared capacity, which, on an exercise `ndt up p4 --app` converted,
is that rate (on a hand-written package, whatever its model declares), so on such an exercise the
edge cannot read above the rate the link is shaped to. Measured twice on a live fabric on
2026-12-10, in two separate runs, with `link` telemetry (bmv2, a converted exercise with the link
to `h1` shaped to 1 Mbit/s, 5 Mbit/s of UDP sent toward `h1`): in each, the sample point on the
switch's port counted about what `h1` received, not what was sent, and the htb dropped nothing.
The htb shaper with `cooperative` telemetry was not measured. Links between switches and the direction
from a host into a switch are not affected: they are counted at the receiving switch. OVS fabrics
were not examined for this entry.

**Why.** An edge from a switch to a host has no receiving switch to sample it, so it is credited from
the sending switch's samples of packets leaving through that port
(`FlowLinkUsageCollector::handlePacket` banks them by output port;
`FlowLinkUsageCollector::creditHostBoundEgressEdges` pays them out to the switch-to-host edges only).
Both telemetry sources take that sample before the packet reaches the interface's queueing
discipline. With `cooperative` telemetry the switch clones it at the end of its ingress control,
with the output port forwarding chose (`MyIngress` in `p4_proxy/p4_src/ndtwin_switch.p4`, the
`clone_preserving_field_list` call). With `link` telemetry a `tc` egress filter on the switch-side
interface takes it (in `p4_proxy/mininet/link_telemetry.py`, `plan` gives an egress filter only to a
port facing a host and `_commands` writes the filters), and Linux runs that filter before the
interface's root queueing discipline, so a netem there drops a packet after it was sampled (in
the two runs that counted its drops, the htb dropped nothing). So the figure is what the switch
forwarded toward the host. The edge's status and ages are asked of the node the edge
leads to (`HttpSession::handleGetGraphData`, the `telemetryStatusFor` call on the edge's `dstIp`);
for this edge that is the host, which never samples, so they stay `"unknown"` and `-1.0`
(`doc/2026-01-02_ndt_api.md`, section 3, the `agent_last_sample_age_seconds` row). `ndt check`
leaves host-facing interfaces out of its ratio. It prints a line for one (`host_link_lines` in
`tools/test_workflow/ndt`) only when that interface's `tx_bytes` grew by more than 1 MB in the window
and it is among the four host-facing interfaces that sent the most, and that line judges only a twin
figure of zero. A port whose netem drops everything sends nothing, so it gets
no line at all; a port that drops part of the traffic, still sends more than 1 MB in the window and
is among those four gets the two figures side by side with no verdict. The host-facing lines never
change the exit code.

**What to do.** Do not read a switch-to-host edge's figure as what the host received. To check a host
link, read the interface's own counters: `tx_bytes` of the switch-side interface in `/proc/net/dev`
(the `moved` figure on `ndt check`'s host-facing lines), the drops `tc -s qdisc show dev <interface>`
reports, or the bytes the host received. `ndt status` counts netem qdiscs left on the fabric in its
`tc netem` row (user guide, section 4.9).

Failure direction: optimistic.

### G-16 Powering off a switch whose `power_path` is `none` is accepted, and the power report never shows a measured saving

**What you see.** `POST /ndt/set_switches_power_state?ip=<switch>&action=off` for a switch exempted from
power control (its `power_path` is `none`) answers 200 `{"<ip>":"Success"}` and the graph shows it as
off. `GET /ndt/get_power_report` for that switch never shows a measured saving. Before the
off it reads the synthetic per-switch figure in MININET mode (every `ndt up` lab) and -1 ("unavailable")
in TESTBED mode; after the off it reads 0 in both modes, because a switch that is marked down reads 0
(`DeviceConfigurationAndPowerManager::fetchPowerReportInternal`: its `!props.isUp` branch, and its
`exemptFromBrandPathsForReport` branch for the -1; in MININET mode
`DeviceConfigurationAndPowerManager::getPowerReport` calls it at each request).

**When.** A switch that the topology file admits through an explicit `switch_kind` (`ovs`,
`bmv2`/`p4` or `hardware`) although its `brand_name` is one this build has no power or telemetry path
for (`src/ndt_core/collection/TopologyAndFlowMonitor.cpp:716-733`).

**Why.** Commands are routed by switch kind only: bmv2 goes to the P4 strategy, OVS and hardware to the
OVS strategy; the exemption mark is never read on that path
(`DeviceConfigurationAndPowerManager::getPowerStrategyForDpid`). It is deliberate:
a documented state value is not answered with 4xx. In TESTBED mode the command goes through the
smart-plug table instead, and a switch missing from that table is refused with 404
(`DeviceConfigurationAndPowerManager::knowsSwitchIp` and `setSwitchPowerState`; the 404 is
`HttpSession::handleSetSwitchesPowerState`'s "Unknown switch IP"). It is documented in
`doc/2026-01-02_ndt_api.md` ("The exemption affects reads, not commands").

**What to do.** To tell whether a switch is exempt, read its node in `/ndt/get_graph_data`:
`power_path` is `"none"` for an exempt switch. Do not infer it from the reply of
`set_switches_power_state`, which is 200 either way. Estimate the saved power from the topology rather
than from `get_power_report`.

Failure direction: optimistic.

---

## Apps run by `ndt`

### A-4b The Energy-Saving-App powers redundant switches off on an idle network and on again only when one switch's value reaches 0.60

**What you see.** In a lab that has no traffic (or very little), `ndt apps energy` powers the redundant
switches of each group off and does not power them on again until the value computed at one of the group's
remaining up switches reaches 0.60 (60 %; see When). An idle network never reaches it, so the switches
stay off.

**When.** Any network whose switch links are up and enabled but carry no traffic. The decision value is
computed for each up switch of a group, from the sum carried over from the group's earlier switches plus
that switch's own up and enabled links (see Why). A link with no traffic contributes 0, so with no traffic
every value is 0.0, which is below the low-water mark of 0.40; the high-water mark is 0.60
(`include/app/settings.hpp.example:6-7` in the Energy-Saving-App).

**Why.** The defect is in the Energy-Saving-App, not in this repository; `ndt apps energy` runs it from
the checkout named by `ENERGY_APP_DIR` (`tools/test_workflow/components.env:28`). It was read, not run,
at commit `e5b3ec1c` of that repository (its public `main`). In `run_switch_cycle_once`, for each node
of a group, the loop adds the utilisation of that node's up and enabled edges to a running sum kept for
the whole group (declared at `src/app/energy_saving_app.cpp:904`, added to at `:913`), divides the sum by
that node's edge count times 100 (`:917`), and powers the whole group off when the result is at or below
`LOW_WATER_MARK` and on when it is at or above `HIGH_WATER_MARK` (`:921-923`). So the decision is made once
per node, on a sum that is carried over from the previous node and divided again each time. On an idle
network every term is 0, so every result is 0.0 and the group is powered off. For a node with no up and
enabled edge the divisor is 0: if the carried sum is 0 the result is NaN (every comparison is false, so
no action, and the sum stays NaN for the group's later nodes in that cycle); only a positive sum gives
infinity, which powers the group on. This is the app's
decision rule, so whether it is a defect depends on what you expect an idle network to do; it is listed
because a lab that is started without traffic, or whose traffic is light, behaves this way every time.

**What to do.** Start the traffic before the app; that helps only while the value computed at every up
switch of the group stays above 0.40, because any one switch at or below it powers the whole group off.
Or change `LOW_WATER_MARK` and `HIGH_WATER_MARK` in the app's `settings.hpp`. Related and also in the app:
it takes `routing_lock` every cycle
(`src/app/energy_saving_app.cpp:948`), and the only two `release_lock()` calls are in the
simulation-result handler (`:374`) and in `easy_disable_switch` when nothing was simulated (`:632`);
`easy_enable_switch` (`:637`) and the cycle's other exits do not release it, so the lock is held until
its lease runs out. This is the application half of the lock livelock cited as A-9 (kernel half fixed; see
`doc/FIXED-ISSUES.md`). After `ndt apps stop energy`, `POST /ndt/release_lock {"type":"routing_lock"}`
clears it by hand. That works only because of B-2 (a release by name needs no lease); do not do it while
the app runs, because it hands the lock to another client while the app still believes it holds it.

---

### (if an app was started and stopped outside `ndt` after `ndt` last stopped it) Its window is the old one

**What you see.** `ndt apps orphans` and `ndt status --check` answer about an app's window from the
record of the last stop `ndt` made, although the app ran again since, started and stopped by the lab
helper's own commands. On OVS, and on P4 when the record is from an earlier boot, rules from that later
run fall outside the old window and are not listed. On P4 in the same boot, the rules that run wrote
through the API are listed `age=UNKNOWN` (the row reads `NOT CHECKED`, not clean, each such rule is a
`ndt status --check` problem, and `orphans_verdict.sh` prints `VERDICT: NOT CHECKED` when nothing else
was found) when that stop's record
says `ndt` did not see the app's last writes finish, and are not listed when it saw them finish (the
entry "(P4) A late write of an app whose last writes `ndt apps stop` saw finish is not listed under it" applies then).

**When.** Only for an app that ran without a pidfile after `ndt apps stop` wrote its record: the lab
helper's own `sim-start` and `sim-stop`, or `energy-start` and `energy-stop`. On P4 and on OVS alike;
on P4 this has not yet been verified on a live fabric.

**Why.** `ndt` reads the stop's record (`app_window_read` in `tools/test_workflow/ndt`) when the app
has no pidfile and no live process, and nothing on the machine records the helper's own start and
stop. `ndt apps <name>` removes the record and `ndt apps stop <name>` writes a new one.

**What to do.** Start and stop the apps with `ndt apps <name>` and `ndt apps stop <name>`.

Failure direction: optimistic.

## OVS

### B-9 Powering an OVS switch off and on cuts every host behind it, and every check says healthy

**What you see.** After `POST /ndt/set_switches_power_state` with `action=off` and then `action=on` for
an OVS switch, both calls answer 200 `Success`. The switch's ports now carry different OpenFlow port
numbers (for example `s3-eth10` becomes port 2), while the installed flows still use the old numbers.
Every host behind that switch loses connectivity (100 % loss) until the whole lab is rebuilt. The
flow count is unchanged, and `get_graph_data`, path queries and `ndt status --check` still report
healthy.

**When.** OVS only; bmv2 (P4) fabrics are not affected, because their ports are created with an
explicit port-to-interface mapping (`BMv2Switch.start` in `p4_proxy/mininet/p4_testbed_topo.py`, the `args.extend(['-i', f'{port}@{intf.name}'])` line). A power off followed by
on of an OVS switch whose port names sort in a different order from their port numbers, which happens
from 10 ports upward (as on the 128-host leaves); a switch with ports `sN-eth1` to `sN-eth9` gets the same
numbers back. In particular from energy-saving apps.

**Why.** On power off the kernel reads the bridge's ports with `ovs-vsctl list-ports`, which lists them
in name order (`s3-eth10` before `s3-eth2`), saves that list and deletes the bridge
(`src/ndt_core/power_management/OVSPowerStrategy.cpp:51-80`, `:707-712`). On power on it adds the ports
back in that order with no `ofport_request`, so OVS numbers them 1, 2, 3 in that order
(`:474-479`; no `ofport` appears anywhere in the file). The flows the router installs take their output
port numbers from the topology file's `src_interface` (`intelligent_router.py:1424`, `:1427`, `:1632`,
`:1656`), which assumes `sN-ethM` is port M, and never reads the switch's current port numbers.

**What to do.** Do not power-cycle OVS switches while the lab carries traffic. If you must, rebuild the
lab after the `on` (`ndt down`, then `ndt up ovs`), or verify reachability of every host behind the
switch with a ping matrix; the built-in checks cannot show it.

Failure direction: optimistic and silent.

### C-4b After a delete, the OVS flow-table view keeps the rule for about 10 seconds

**What you see.** On OVS, for about 10 seconds after `delete_flow_entry` answers 200,
`get_switch_openflow_table_entries` still lists the deleted rule, with nothing saying the data is old.
(Measured on OVS in two of two runs of the delete direction; in the logged run the controller itself
had dropped the rule after 0.5 s and the kernel's view dropped it after 10.1 s, 9.6 s later. P4 was not
measured.) The install direction is related: a new rule is held back from the view until a poll sees it,
and the kernel logs that (also two of two).

**When.** Right after a successful delete on OVS; a caller that deletes, reads back at once and then
deletes again gets 200 each time.

**Why.** The endpoint serves the kernel's cached table, refreshed by a periodic poll of the controller.
The delete edits the cache by matching a key built from the request
(`deleteOne` in `DeviceConfigurationAndPowerManager::updateOpenFlowTables`); the key reads the
Ethernet type from `eth_type` only (`extractKey`, same function), while rows polled from the controller can carry `dl_type`,
so the row probably survives until the next poll replaces the cache. That mechanism comes from reading the
code and has not been confirmed on a running lab.

**What to do.** Do not use this endpoint as an immediate read-back after a write; wait for a poll
period (15 seconds is safe), or read the controller's own flow table, or confirm a path change through
`get_detected_top_k_flow_data`. The timing is described in `doc/2026-01-02_ndt_api.md`, "Closed-loop
apps: how long until a change is visible".

Failure direction: optimistic and silent.

---

## P4 and bmv2

### A-4c Rules installed through the flow API are lost when the P4 proxy restarts or a switch is re-adopted

**What you see.** After the P4 proxy restarts, or after `POST /p4/readopt/{dpid}`, the flow rules that
an application installed on that switch through `/ndt/install_flow_entry` (the Ryu-compatible
`/stats/flowentry/*` path) since bring-up are gone from the switch and are not put back. The kernel
logs an ERROR naming the switch and the number of rules ("NOT replayed"), and `get_graph_data` carries
a `ryu_rules_lost` record on that switch's node (an `id`, `cause`, `count`, the rules, up to 100, and
`replayed: false`).

**When.** Proxy restart or readopt, which includes the P4 power-on of a switch (it restarts bmv2 and then
calls readopt, `src/ndt_core/power_management/P4PowerStrategy.cpp:155-157`). A readopt counts and lists the
lost rules: besides the cookie the switch reported before the push, it counts the generation of the
switch's old client, which a fresh bmv2 does not need to report
(`TopologyManager.readopt_switch` in `p4_proxy/proxy_agent/topology_manager.py`, where it builds the `wiped` tuple; described in the docstring of `TopologyManager.close_ryu_generation`); on bmv2 1.15.5
(2026-11-11 UTC) two power-ons through the kernel each recorded the one rule installed through
`/ndt/install_flow_entry`. A proxy restart has no old client: a fresh bmv2 holds no cookie and reports
nothing, so the record says 0 (`p4_proxy/proxy_agent/main.py:2343-2345`). That 0 is right only when the
kernel and the apps were restarted together with bmv2. Nothing re-adopts a bmv2 that restarted by itself:
a readopt by hand (`POST /p4/readopt/{dpid}`, the only other caller of the readopt) counts and lists the
rules as a power-on does, while a proxy restart says 0 although the apps' rules are gone. Rules written
with `POST /p4/table_entry` are kept in a journal and replayed at a proxy restart on every switch it
pushes a pipeline to, and at a re-adoption (which a P4 power-on does) only on a switch running an app
package's pipeline. The record keeps only the latest entry per switch, so a second restart before
the kernel has read the first hides it; the count may be short when the journal could not be written
or read, and is unknown (null) when the push itself failed.

**Why.** The proxy pushes the pipeline to each switch at startup and readopt, which empties its tables
(`startup` in `p4_proxy/proxy_agent/main.py`, where it calls `close_ryu_generation` after the push, `TopologyManager._note_in_journal` and the `set_forwarding_pipeline_config()` call in `TopologyManager.readopt_switch`, both in `p4_proxy/proxy_agent/topology_manager.py`). Rules of the Ryu-compatible path are reported, never replayed, because the journal holds
requests and not the reasons for them. The kernel reads the record on its regular poll of the proxy and logs it at
ERROR (`DeviceConfigurationAndPowerManager::pollP4SwitchState`;
`src/ndt_core/power_management/P4RulesLost.cpp:99-103`); `get_graph_data` serves it on the switch node
(`p4RulesLostSnapshot()` in `HttpSession::handleGetGraphData`).

**What to do.** After a proxy restart or readopt, read `ryu_rules_lost` in `get_graph_data` and have
the application that installed those rules resend them. A record of 0 is not proof that nothing was
lost: also resend after a proxy restart that followed a restart of bmv2 the kernel did not make, because
"resend when the record says so" misses that case. Do not restart the proxy while apps are running if you can
avoid it.

Failure direction: silent before the record existed; now loud, but the rules are still gone.

### B-18 (if tables were written with `simple_switch_CLI`) The proxy cannot read that switch's tables

**What you see.** If anyone writes a fabric switch's tables with bmv2's `simple_switch_CLI`
(`table_add ...`), the proxy's table reads for that switch fail with `Table state out-of-sync with
target`. The rules still forward.

**When.** Only after CLI writes on a switch that is also managed over P4Runtime; reading a table that
the CLI wrote fails, as does reading all tables at once. Tables written over P4Runtime still read. Seen
on both the stock and the performance bmv2 build.

**Why.** A limitation between bmv2's P4Runtime server and its Thrift CLI, not in NDTwin code
(`p4_proxy/proxy_agent/bm_thrift.py:26`). The mechanism is not confirmed.

**What to do.** Do not run an app's own CLI scripts on a fabric switch. Convert them:
`tools/p4_exercise/convert.py --thrift-commands` turns the CLI commands into P4Runtime entries that the
proxy writes (`apply_thrift_commands` in `tools/p4_exercise/convert.py`). See the user guide's section on protecting bmv2's
Thrift port for the access side.

Failure direction: pessimistic.

### B-19 (if an indirect table was written with `simple_switch_CLI`) `GET /p4/table_entry` answers 503 for the whole table

**What you see.** After adding an entry with `simple_switch_CLI` to a table that uses an action profile
or an action selector, `GET /p4/table_entry` for that table answers `503 table not read`
(`grpc_status` `INTERNAL`, "This is NOT an empty table"). The entry is on the switch, but the whole
table is unreadable. Deleting the entry with the CLI makes the table readable again.

**When.** Only for action profile and action selector tables with a CLI-written entry. Measured on bmv2
1.15.5. Not measured: CLI entries mixed with P4Runtime entries in the same table, CLI modify, the same
call through the kernel's `/ndt/p4/table_entry`.

**Why.** bmv2 fails the read; the cause was not investigated
(`read_table_entry` in `p4_proxy/proxy_agent/api_routes.py` shows where the 503 is made). It may be the same
limitation as B-18; that has not been checked.

**What to do.** Write members, groups and entries of such tables only from a P4Runtime controller, and
bring the fabric up with the `external` control plane for it, where the proxy only reads
(`doc/2026-10-31_p4-app-guide.md`, section 6). Do not take mastership of a fabric switch away from the
proxy on a fabric the proxy drives: the proxy's own writes to that switch then fail
(`p4_proxy/proxy_agent/p4_client.py:334-378`, `:581-598`). `POST /p4/table_entry` cannot write entries whose action
is a profile member or group, and `convert.py --thrift-commands` translates only `table_add` and
`table_set_default`, so there is no NDTwin path for these tables yet.

Failure direction: pessimistic.

### B-20 (if an idle timeout was set with `simple_switch_CLI`) It reads back as 0, and writing the entry back clears it

**What you see.** An idle timeout set with `table_set_timeout` in `simple_switch_CLI` reads back from
`GET /p4/table_entry` as `idle_timeout_ns: 0`. Posting that entry back unchanged as a modify answers 200
and removes the timeout.

**When.** A table declared with `support_timeout`, an entry whose timeout was set from the CLI, then a
read-modify-write over the API. Measured on bmv2 1.15.5. A timeout written through
`POST /p4/table_entry` with `idle_timeout_ns` is read back correctly and survives a modify that carries
the same value; a modify without it clears it, which is bmv2's behaviour
(`read_table_entry` in `p4_proxy/proxy_agent/api_routes.py`, its docstring).

**Why.** bmv2 does not report the CLI-set timeout over P4Runtime; why was not investigated.

**What to do.** Set timeouts through `POST /p4/table_entry` with `idle_timeout_ns`, not through the CLI.

Failure direction: silent.

---

### (P4, if a stamped table entry is modified outside the proxy) The report dates the rule by its first write

**What you see.** A table entry rewritten on a switch with `simple_switch_CLI` (or anything else that
does not go through the proxy) after the proxy first wrote it is dated by the proxy's first write. The
report then lists it as written at that time, or leaves it out of an app's window, while what it holds
now was written later.

**When.** Only for writes that bypass the proxy, on an entry the proxy had already written.

**Why.** The proxy dates only the writes it makes (`GET /p4/rule_clock`); a rewrite it did not make
does not move `content_at`, and `ndt` reads the entry as unchanged since `first_at`. Not yet verified
on a live fabric.

**What to do.** Do not modify fabric switches' tables outside the proxy while you rely on the
`rules-in-window` row; see B-18 for converting CLI scripts to entries the proxy writes.

Failure direction: optimistic.

### (P4) A late write of an app whose last writes `ndt apps stop` saw finish is not listed under it

**What you see.** `ndt apps stop` printed `the stopped apps' last writes have finished` (or, when only
some apps' writes were seen to finish, `the last writes of <apps> have finished`, naming this one), and a
rule the stopped app asked for still reached a switch afterwards. `ndt apps orphans` and
`ndt status --check` do not list that rule under the app's window: it is not counted against the app,
and the `rules-in-window` row can read `none`.

**When.** On P4, in these cases, each of which leaves the late write out of the stopped app's window:

- the app sent a request that the kernel had received but not yet read, because the kernel was busy
  with slow requests (a switch power-on is one);
- the kernel received the write after `ndt`'s first look at its flow dispatcher and had not finished it
  at the second, 10 seconds later, and the proxy had not started handling it when `ndt` read its count of
  writes in progress;
- the proxy had accepted the write but not yet started it when `ndt` read its count of writes in
  progress;
- the kernel's intent translator was in the middle of one of the app's requests. A kernel started by
  the `ndt` stack always has `--no-ai`, which turns the intent translator off, so this applies only to a
  kernel started some other way.

Not yet verified on a live fabric.

**Why.** `ndt` reads the kernel's count of finished flow writes twice, 10 seconds apart, and the
proxy's count of writes in progress, and takes the same count and 0 as "nothing more is coming". A
request that the kernel or the proxy has received and not yet started is in neither count, and the
intent translator and the kernel's relay of `POST /ndt/p4/table_entry` write to the proxy without going
through the flow dispatcher. Neither the kernel nor the proxy reports such requests, so nothing bounds
how late they can land. After a closed window, a rule the app wrote that someone rewrites later is no
longer listed under the app either: what is on the switch is then the later write.

**What `ndt` does see.** A write whose outcome the proxy does not know (it may have landed) still
reads `age=UNKNOWN` under every window, as before. The recorded window ends when the wait ended, so a rule written
through the API during the wait is listed under the stopped app, whether the window was closed or left
open. A stop that could not see the writes finish says
so, and then later writes read `NOT CHECKED` under the app's window, each a `ndt status --check`
problem and, when nothing else was found, a `NOT CHECKED` verdict from `orphans_verdict.sh` ("On P4, `ndt` cannot date some
rules", under Limitations).

**What to do.** Stop an app whose last rules matter while nothing slow is under way on the fabric (no
switch power-on), and read the switch tables themselves when it matters which rules an app left.

Failure direction: optimistic.

## Limitations

These are not defects. They are limits of the measurement or of the environment that are easy to
mistake for defects.

### F-9 Link usage is read in whole sampling steps

Link usage comes from packet sampling, 1 in 256 by default, and each sampled packet is credited with
its length times the rate it was sampled at (256 by default; it can be changed, see the user guide's
section 4.6; with link telemetry the packets of a followed low-rate flow, see B-21, are sampled at a
finer rate, so a link carrying one is read in smaller steps)
(`src/ndt_core/collection/FlowLinkUsageCollector.cpp:1540`, `:1557`, `:1568`, `:1577`, `:1589`). A link with
little traffic (roughly under 3 Mbit/s with 1,400-byte frames) therefore shows a reading that is a whole
multiple of one sample's worth rather than a smooth value. Under Mininet the figure is recomputed
about once a second from the samples credited since the previous pass and is not averaged across
passes, so a link that was credited no sample in that second reads 0 although it carries traffic
(`src/ndt_core/collection/FlowLinkUsageCollector.cpp:2189`, `:2304`, `:2066`;
`src/ndt_core/collection/TopologyAndFlowMonitor.cpp:3297`, `:3327`; `doc/2026-01-02_ndt_api.md`,
section 3). At the default rate, one sample a second on average is 256 packets a second, about
2.9 Mbit/s with 1,400-byte frames; a link carrying fewer packets than that reads 0 in some seconds,
and the fewer it carries, the more often it does. In the 2026-11 run recorded under F-19, 22 of 42
reads of a switch's link to a host were 0 while about 1 Mbit/s was being sent into the port. An earlier
measurement on an OVS fabric, in 2026-08, found no loaded host link reading 0; it does not show that
a single read cannot be 0.

### F-bmv2 The software switch forwards at a limited packet rate

bmv2 forwards in software, and its ceiling is set by packets per second, not by bits per second: the
same fabric delivers very different Mbit/s for 64-byte and for 1,400-byte frames, so a statement of the
form "bmv2 does N Mbps" is ambiguous unless it names the frame size. The clean rate per flow falls as
the number of flows grows, it depends strongly on which bmv2 build is used (a debug build with logging
macros is far slower than a performance build), and on the path length and whether the control plane is
running. No number is given here, because a number is only meaningful with its binary, frame size,
path and flow count; the build instructions and a measured comparison of the two builds are in
`doc/2026-11-05_user-guide.md`, "Building bmv2 for realistic throughput". Report any bmv2 measurement
with the binary, the frame size, the number of hops and flows, and whether the control plane was alive.

### OVS power cycle and traffic shaping

On the OVS fabric, links built with a bandwidth have an htb queueing discipline on the interface.
Powering a switch off and on (see B-9) deletes and recreates the bridge; the power code restores the port
membership and the sFlow records only, and does not touch queueing disciplines
(`src/ndt_core/power_management/OVSPowerStrategy.cpp` contains no `tc` or `htb` handling). In one
measurement on the 128-host fabric, 4 interfaces lost their htb (144 shaped interfaces became 140), and
the interfaces at the other ends of those links were not affected; which interfaces of the cycled switch
had been shaped was not recorded. The shaping stays gone until the links are rebuilt with `ndt down` and
`ndt up`. The user guide describes the same effect for other causes (a
`tc ... root netem` replacing the htb) in section 4.9, "Taking it down: `ndt down` and `ndt clean`"
(`doc/2026-11-05_user-guide.md`, the paragraph on links shaped with a bandwidth), and shows how to
check the queueing tree before and after with `tools/test_workflow/qdisc_snapshot.sh`.

### On P4, `ndt` cannot date some rules

On a P4 fabric whose switches run NDTwin's own pipeline, `ndt apps stop`, `ndt apps orphans` and
`ndt status --check` date rules from the proxy's `GET /p4/rule_clock` (`p4_rule_lines` in
`tools/test_workflow/ndt`). Some rules cannot be dated that way. Each is listed with `age=UNKNOWN` and
its reason, the `rules-in-window` row prints `NOT CHECKED`, which is not "clean" (the red row, when a dated
rule or a held lock is found too, has an `also NOT CHECKED:` line below its counts when something could not be dated or answered), `ndt status --check`
lists the rule as a problem (rc 1 while the record of the last `ndt up` exists, 3 without it), and
`tools/test_workflow/orphans_verdict.sh` prints `VERDICT: NOT CHECKED` and exits 3 when nothing else
was found. The same two hold on OVS for a rule the switch reports with no usable duration; that was not
run on a live fabric. On P4 the problem and the verdict were seen on a live fabric on 2026-12-13 (bmv2,
once on each of two fabrics): one rule rewritten in place on `ndt up p4 4`, and 16 rules on
`ndt up p4 --app` with the tutorials' `basic` exercise, each made `ndt status --check` exit 1 and
`orphans_verdict.sh` print `VERDICT: NOT CHECKED` and exit 3. Of the lines the red row prints below
its counts, the first (`also NOT CHECKED: ...`) was seen once, with a lock held beside one such rule;
the other two (an unread flow table, and locks that could not be checked) are not verified on a live
fabric. The rules `ndt` cannot date on P4:

- every rule, when the rule clock does not answer, answers anything but 200, cannot be read or is of a
  version `ndt` does not read, or when `ndt` and the proxy are not on the same host in the same boot,
  their clocks disagree, or `ndt` cannot read its own clock;
- every rule of a switch the proxy could not read (a busy switch too), that is missing from its answer,
  that runs a program that is not NDTwin's own (package pipelines are not dated at all) or has no
  pipeline record at the proxy, whose record at the proxy is incomplete, that holds entries the proxy
  cannot show, or that holds entries the proxy wrote back when it re-adopted the switch. A
  record made incomplete by a delete left in doubt stays so until a pipeline push to that switch or a
  later delete of that entry, which can be for the life of the fabric;
- a rule the proxy holds no write time for, whose last write's outcome is unknown, or that an app
  package or a writer `ndt` does not know wrote;
- a rule rewritten in place inside an app's window. Every route an app sets for a host is one: it
  replaces the host's bring-up entry, whose first write is the bring-up's;
- a rule written through the API after an app's recorded stop whose last writes `ndt` did not see
  finish, since a write landing after the stop may still be the app's. On P4, `ndt apps stop` waits at
  most 35 seconds for the kernel's flow dispatcher and the proxy to finish writing. When the wait runs
  out (a busy fabric); the kernel or the proxy does not answer, or gives an answer that cannot be used
  (an error, a body `ndt` cannot read, a proxy of another host or boot, a clock that disagrees with
  `ndt`'s); the kernel's flow dispatcher says it is not running; the kernel's process ends or changes
  during the wait, or no live kernel is recorded; `ndt` cannot read its own clock or boot id; a channel
  could not look for the app's processes; the app's clock record changes during the wait, which leaves
  it pending; or the wait is interrupted; and after the stop that `ndt down` makes, which does not wait,
  any rule written through the API reads `NOT CHECKED` under that app's window until the app's next
  start. Of these, the wait running out while the kernel's flow dispatcher was still sending writes
  or while the proxy still had a write in progress, the kernel's process ending during the wait
  (`ndt` said the kernel did not answer), and the wait interrupted with Ctrl-C were run on a live
  fabric on 2026-12-11 (bmv2, `ndt up p4 4`, once each): the stop recorded `tail=open` for the first
  three and left `tail=pending` after Ctrl-C (the user guide, section 4.8, gives what it printed),
  and a route written through the API after the first read `NOT CHECKED`. In a second run the same
  evening, `ndt down` stopped the app without a wait and left its clock record `tail=pending`, and a
  route written through the API after `ndt up p4 4` in the same boot read `NOT CHECKED`. The others
  have not been verified on a live fabric.
  When the stop did see the writes finish, a later rule is not listed under that app, and the entry "(P4) A late write of an app whose last writes `ndt apps stop` saw finish is not listed under it"
  (under P4 and bmv2) lists what that cannot see.

An app's whole window is `NOT CHECKED` (one unanswered question, no rule attributed to it) when `ndt`
did not record it on the clock the proxy dates rules by: a record written by an older `ndt`, an app
that ended by itself or was stopped by the lab helper's own command after `ndt` started it, a start
read from a file's time, or a clock record that does not match the window, cannot be read, or has no
boot id (an app the helper started and stopped by itself is the entry "Its window is the old one",
under Apps run by `ndt`). Such a window is a question `ndt` could not answer, not a rule it could not
date: by itself it is not a `--check` problem and leaves the verdict of `orphans_verdict.sh` as it was.
To find what an app left behind in these cases, read the switch tables themselves. The user
guide describes this in section 4.5 (`doc/2026-11-05_user-guide.md`, the paragraph on the
`rules-in-window` row). On a live fabric on 2026-12-11 (bmv2, `ndt up p4 4`, once each), a host route
written back through the kernel while two apps ran read `age=UNKNOWN (P4: rewritten in place inside
this window; its first write does not date what it holds now)` under both windows, and a route
written through the API after a stop that did not see the last writes finish read `age=UNKNOWN (P4:
written after this window closed, and ndt did not see the app's last writes finish)`; `ndt apps
orphans` exited 5 both times (those runs were before a rule that could not be dated became a
`--check` problem and a `NOT CHECKED` verdict). On 2026-12-13 (bmv2, `ndt up p4 4`, once), after `nsr`
and `te` had run and been stopped with such a host route written back through the kernel inside their
windows, `ndt apps orphans` listed it under both windows as `age=UNKNOWN` and exited 5, `ndt status
--check` printed `NOT CHECKED: 1 rule(s) could not be dated, 0 question(s) unanswerable` and `check: 1
problem(s)` and exited 1, and `orphans_verdict.sh` printed `VERDICT: NOT CHECKED` and exited 3. The
same day, on a fabric brought up with `ndt up p4 --app` and the tutorials' `basic` exercise (switches
that do not run NDTwin's own pipeline), `ndt apps orphans` listed 16 rules as `age=UNKNOWN (P4:
switch N does not run NDTwin's own pipeline)` with 4 questions not answerable and exited 5, and
`--check` and the script gave the same codes as above. The other cases have not been verified on a live fabric; their tests
use a stand-in rule clock. These are the documented limits of `ndt`'s dating on P4, kept here as a limitation and
not as an open defect.
