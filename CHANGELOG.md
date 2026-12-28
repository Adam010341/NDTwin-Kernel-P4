# NDTwin Changelog

All notable changes to this project (NDTwin source code, Ryu controller program, ...) are documented in this file.

Refer to the git log for more details if you wish.

---

## Unreleased

### Added

#### P4 proxy

- With link telemetry, once one packet of a TCP, UDP or ICMP flow has been sampled, a `tc` rule for
  exactly that flow goes on every sampled interface, so a flow under 1280 packets a second that sends
  about one packet a second or more shows an `observed` `path` in nearly every second and stays in
  the default view of `GET /ndt/get_detected_flow_data`. Up to 64 flows at a time (`LINK_FLOW_WATCH` in
  `p4_proxy/mininet/link_telemetry.py`, 0 turns it off); the rules and what is not followed are in the
  P4 application guide, section 6. It needs packet-rate policing in the kernel and in `tc`. The
  emitter's statistics line gains eight fields after `enobufs`: `flows_watched` (flows with a rule
  now), `watch_added`, `watch_changed`, `watch_removed` (rule changes), `watch_refused` (tc refused),
  `watch_full` (no free place), `watch_throttled` (the second's time for tc spent) and
  `watch_errors`. Run on a live fabric on 2026-12-28 (bmv2). (#238)

### Fixed

#### Kernel

- A flow's sending rate was worked out by multiplying every sample banked in the interval by
  the sampling rate of the last sample. When one link reports the same flow at two sampling
  rates within a second (1 in 1 and 1 in 256, say), the rate came out wrong by up to 256
  times. Each sample is now counted at its own sampling rate when it arrives, for both the
  rate over the last second (`..._in_the_last_sec`) and the periodic rate
  (`..._in_the_proceeding_1sec_timeslot`), in bits and in packets. A flow sampled at one
  constant rate reads the same as before. Tested with the same flow sampled at two rates in
  either order, and run on a live fabric on 2026-12-28 together with #238 (bmv2). (#237)

#### P4 proxy

- On a host that drops IPv6 loopback packets, a connect to `[::1]` gets no answer, so an agent
  listening on `::1` went unseen and a second agent started on 127.0.0.1 (the default) or another
  address. Before it binds an address other than `0.0.0.0` or `::`, the proxy now also tries a
  throwaway bind of the port on 127.0.0.1 and `::1`, and when that address is in use refuses to
  start with `port <port> is already in use (<address>:<port> cannot be bound, though nothing
  answered a connection there)`. A connect that only times out still does not stop a start. A
  port that another program's socket still holds without SO_REUSEADDR reads as in use too, and
  the proxy then refuses the same way. Tested with the drop simulated and on one such host; not
  yet run with two agents on a live fabric. (#235)

## v4.4.0

Adds the ability to drive a P4/bmv2 data plane under Mininet alongside the existing
Open vSwitch/Ryu support. NDTwin applications and the Intent Translator are unchanged:
the P4 proxy agent impersonates Ryu's northbound API, and the proxy synthesises sFlow v5
into the kernel's existing UDP:6343 collector, so `FlowLinkUsageCollector`, `Classifier`
and every `/ndt/` metric work without modification.

Setting up and running the P4 plane, and the common setup traps: `doc/2026-11-05_user-guide.md`.
The per-phase plan and the test notes of that time are maintainer notes, kept outside this
repository.

### Upgrading

- **Reinstall the root helper** after you update the checkout:
  `sudo install -o root -g root -m 755 tools/test_workflow/ndtwin-lab /usr/local/sbin/ndtwin-lab`.
  The forwarding check at the end of `ndt up` and the new `ndt ping` use its `host-ping` verb; an
  older helper makes them print `forwarding NOT tested` or `NOT MEASURED`. `ndt` warns when the
  installed copy differs from the one in the checkout. (#71, #115, #127)
- **The root helper has no built-in paths.** Its defaults named
  the directories of one machine. Now `ndt up` without `/etc/ndtwin-lab.conf` refuses with
  `KERNEL_DIR not set` and how to set it, `ndt ntg` says `NTG_DIR not set`, `ndt apps energy` and
  `ndt apps sim` pass on the refusal of the helper verb they use. A file without `KERNEL_DIR` is
  refused whole (the helper says why, and every verb that acts refuses); in a file that sets it,
  another key it leaves out is not set, and of the helper's verbs the one that needs it
  (`topo-start`, `ovs-topo-start`, `ovs-topo-4host`, `energy-start`, `sim-start`) refuses at once
  with `refusing <verb>: <KEY> is not set`. Name every path you use in that file (user guide 3.3)
  before you reinstall the helper by hand, or run `sudo tools/test_workflow/ndtwin-lab-install`,
  which installs the helper and writes the file in one run. Run on 2026-12-18 on a VM set up from
  the user guide (once): without the file, `ndt up p4 4` refused with `KERNEL_DIR not set (no
  /etc/ndtwin-lab.conf)` and `ndt ntg` with `NTG_DIR not set`, and each of those five verbs refused
  naming its keys and started nothing; with a file that set `KERNEL_DIR` only, each named the keys
  still missing. A file without `KERNEL_DIR`, `ndt apps energy` and `ndt apps sim` were not run.
  (#224, #226)
- **sudo grants.** The default rule file in the user guide (section 3.2) now holds two lines: the
  helper and `/usr/bin/ovs-vsctl`. `ndt` no longer calls `mnexec`; a `mnexec` line is needed only
  for commands you type inside a Mininet host yourself. (#127)
- **The first `ndt up p4` after the update rebuilds a P4 fabric that is already running**, once:
  that fabric has no build record yet (`the running fabric's build record is missing ...;
  rebuilding it`). A rebuild loses table entries written to the switches through the API and a
  Mininet prompt attached in the topology pane. (#121)
- **`NDT_TOPO` on the P4 plane** must describe the network the fabric is built from. Otherwise
  `ndt up p4` refuses with rc 5 before it builds anything and names what differs. With `--app` it
  must be unset or name the package's own model. (#128)
- **One lab-changing verb at a time per checkout.** `ndt up`, `ndt down` or a standalone
  `ndt clean` started while another of them runs from the same checkout refuses with rc 5;
  `NDT_RUN_WAIT=<seconds>` makes it wait instead. (#122)
- **`ndt up p4 --app` refuses more packages at pre-flight** (rc 5, nothing started; see Fixed
  below). Run `make build` after every change to your `.p4`: where `p4c-bm2-ss` is installed, a
  `build/` that does not match the program is refused. (#62, #65, #113, #120)
- **Requests the kernel now refuses:** a flow entry carrying a key the kernel does not send, with a
  value other than the controller's default (`400 malformed flow entry`; run on live bmv2 and
  Open vSwitch fabrics on 2026-11-30, not on a package's pipeline, #133) and a call to
  `/ndt/inject_link_failure` or `/ndt/inject_link_recovery` whose ports are not the link's (`404`,
  #135). `/ndt/link_recovery_detected` no longer ends a failure made with
  `/ndt/inject_link_failure`; it answers `200` with `declaration_retained` (#88).
- **Requests the P4 proxy now refuses** with `400`: a JSON boolean or float where a match number,
  an `OUTPUT` port, a `priority` or a `dpid` belongs, and a protocol, port or `OUTPUT` port its
  field cannot hold; and `actions` given as `""` or `{}`, or with an action that is not an
  object (the strings of a flow row read back from the kernel, `"OUTPUT:2"`, among them), which
  was a `500` or, for `""` and `{}`, read as an empty action list: on `flow_5tuple` an install
  with such a value used to write a drop rule. A write the kernel passes on is still answered
  `200 queued`; the proxy's refusal shows in `GET /ndt/get_flow_dispatch_status`.
  (#90, #108, #112, #152)
- **Scripts that read `ndt status --check` or `tools/test_workflow/orphans_verdict.sh`:** a rule `ndt`
  found and could not date now makes `--check` exit 1 (3 with no baseline) where it exited 0, and
  makes `orphans_verdict.sh` exit 3 with `VERDICT: NOT CHECKED` where it exited 0 with `VERDICT: CLEAN`,
  when nothing else was found. On P4 that follows every route an app sets for a host, and every write
  through the API after a stop whose last writes `ndt` did not see finish (each stop `ndt down` makes),
  so a check taken before `ndt down` reads that way; after `ndt down` it reads as before. `ndt apps
  orphans` keeps its codes. Run on a live fabric on 2026-12-13 (bmv2, once on each of two fabrics):
  on `ndt up p4 4`, after `nsr` and `te` had run and been stopped, with one host route written back
  unchanged through the kernel inside their windows (by a client of the API, not by either app),
  `ndt status --check` exited 1 and `orphans_verdict.sh` printed `VERDICT: NOT CHECKED` and exited
  3; on `ndt up p4 --app` with the tutorials' `basic` exercise, after `te` and `nsr` had been
  started and stopped, they did the same for the exercise's own 16 routes, which `ndt` cannot date
  because those switches do not run NDTwin's own pipeline; after `ndt down` there, the script
  printed `VERDICT: CLEAN -- the process half only; the network half was NOT checked (kernel
  down)` and exited 0. `ndt apps orphans` exited 5 both times. Not verified on a live fabric: the
  exit 3 of `--check` for a rule that could not be dated, without the record of the last `ndt up`,
  a check after `ndt down` in the
  one-rule case, a write through the API after a stop whose last writes `ndt` did not see finish, and
  Open vSwitch. (#216)
- **`p4_proxy/mininet/telemetry_override` no longer outlives the fabric.** `ndt down` and
  `ndt clean` remove it, also a file you wrote by hand, once they find no bmv2 switch, no Mininet
  host or switch and no topo session. A P4 topology or proxy started by hand after an `ndt down`
  that removed it reads `auto`; after one that printed `kept the telemetry knob` it still reads the
  old word. To start one with another source, write `p4_proxy/mininet/telemetry_override` after the
  teardown: `none`, `cooperative` or `link` alone on a line. `ndt up p4` is unchanged: it sets the
  file again every time (removing it for `auto`). Run on a live fabric on 2026-12-18 (bmv2, once):
  see the entry for #227 under "Changed". (#227)
- **A standalone `ndt clean` over a running fabric no longer clears the selected `--app` package.**
  It clears it only once it finds the fabric gone. No command drops only the package while its
  fabric runs, since the package names what that fabric was built from: `ndt down` clears it in its
  `verify clean` step, also when its sweep could not remove all of the fabric, and an `ndt up`
  without `--app` replaces it. Run on a live fabric on 2026-12-18 (bmv2, once): see the entry for
  #228 under "Changed". (#228)

### Added

#### Kernel and its API

6. **Typed `SwitchKind` dispatch** (`OVS`/`BMV2`/`HARDWARE`) replacing a case-sensitive
   substring match on the topology *filename*. O(1) lookup, no per-operation deep copy of
   the graph. Unknown DPIDs log a warning and return an error instead of silently falling
   back to Ryu. Topology homogeneity is validated at load time.

<!-- -->

10. **Identity ifIndex→port mapping for all-bmv2 topologies**, skipping `ovs-vsctl`, which
    knows nothing about bmv2 interfaces. Decided lazily so it does not race the topology load.

11. **Headless startup**: `--mode`, `--topology`, `--ai`/`--no-ai` replacing interactive
    `std::cin` prompts.

12. **P4 declares its limits**: group/meter operations return `501 unsupported` rather than
    silently redirecting to Ryu.

- On a bmv2 fabric each switch node of `/ndt/get_graph_data` carries the proxy's `flow_stats`, and
  a flow row of `/ndt/get_detected_flow_data` or `/ndt/get_detected_top_k_flow_data` whose path
  crosses a switch carries `path_unconfirmed_at`: the switches on the path whose table rows the
  twin cannot read, in path order, or `[]` when there are none. (#110)
- `GET /ndt/get_flow_dispatch_status?request_id=<id>` carries that request's own `failures`, each
  with `refused_by` (`switch`, `proxy` or `controller`) and the proxy's `outcome`, `reason` and
  `remedy`, each present only when the refuser said it, so a write refused after `200 queued` can
  be traced to its request. (#110)

#### P4 proxy and pipeline

7. **Extended P4 pipeline** (`ndtwin_switch.p4`): a ternary `flow_5tuple` table with real
   priority ahead of `ipv4_lpm`, ARP/TCP/UDP/ICMP parsing, an L2 table so non-IPv4 frames
   are no longer silently dropped, a TTL guard, direct and per-port counters, and 1-in-256
   clone-to-CPU sampling for telemetry.

8. **sFlow synthesis in the proxy** (`sflow_emitter.py`), byte-layout compatible with what
   OVS emits — proven by a cross-language round trip that feeds the Python emitter's real
   output into the C++ parser the kernel actually uses.

9. **Telemetry sample path**: PRE clone session 250 programmed over P4Runtime, and samples
   separated from genuine packet-ins by a `reason` field inside `packet_in` (a third
   controller header compiles but is silently ignored by P4Runtime, which matches
   `packet_in`/`packet_out` by name).

12a. **`POST /p4/table_entry` refuses the tables NDTwin owns** with `409`
    (`error: "owned by NDTwin"`, `outcome: "owned_by_ndtwin"`). On a switch running NDTwin's own
    pipeline that is every table (`ipv4_lpm`, `l2_forward`, `flow_5tuple`); on a package
    pipeline it is the `roles.ipv4_route` table when its owner is `ndtwin`. A package's own
    runtime entries may still set that table's default action at startup.

- **Routes through a next-hop table**, where the route table's action only sets a next id and a
  second table turns the id into a port (as in fabric.p4). Name both tables with
  `--role-ipv4-route`, giving `next_id=`, `next_table=` and `next_match_field=`, and the twin
  computes flow paths through them. NDTwin only reads such tables; a route it cannot follow is
  left out and counted in `flow_stats.unrendered_entries`. See the P4 app guide, section 5. (#140)
- **`GET /p4/rule_clock`**: for every table entry on every switch, when the proxy first wrote it
  (what `duration_sec` counts from), when a later write last landed on it, or may have landed, and
  who wrote the content (`api`, `control_plane`, `package`, or null when that write's outcome is
  unknown), with the host's boot id and how many API writes are in flight. On NDTwin's P4 pipeline
  an app's route for a host replaces the host's bring-up entry in place and keeps its first age, so
  `duration_sec` alone cannot show that an app changed it. The existing routes answer as before,
  except that a rule-clock read refreshes `rules_total` on `GET /p4/switch_state` and takes one of
  the four read slots per switch that `GET /p4/table_entry` also uses. Nothing `ndt` prints
  changes. Run on a live fabric on 2026-12-10 (bmv2, `ndt up p4 4` and the tutorials' `basic`
  package, once): the route dated each of the 40 bring-up routes with writer `control_plane`, a
  host route written back unchanged through the kernel (`POST /ndt/modify_flow_entry`) with writer
  `api`, a new `content_at` and the same `first_at`, and each of the package's 16 entries with
  writer `package`; `GET /stats/flow/1` read the same before and after a rule-clock read; and
  `api_writes_in_flight` read 1 during a delete held by a stopped switch and 0 after it. The rest
  was not run on a live fabric. See the API reference, "When each rule was last written". (#205)

#### `ndt` commands

- `ndt ping h1:h3,h3:h1 --for 60s` keeps pings running between Mininet hosts in the background,
  and `ndt ping wait` prints each stream's loss, read only from ping's own summary. It needs no
  `mininet>` prompt. It has not been run on an OVS fabric. (#115)
- `ndt python my_app.py` runs `python3` (3.10 or newer) with this checkout's SDK first on the
  path, so an app needs no install. (#115)
- `ndt up p4` reuses a running P4 fabric only when it was built from the same inputs (model,
  `package.json`, programs, runtime entries, shaped links, telemetry source, bmv2 build); otherwise
  it rebuilds it and says which inputs differed. (#121)
- A bring-up that ends with a fabric nobody verified leaves `.test_run/up.unfinished`. `ndt status`
  shows it in its `run` row, `--check` counts it as a problem, and the next `ndt up p4` rebuilds
  the fabric instead of reusing it. (#125)
- A program started by hand from this checkout's `examples/` is reported by `ndt apps orphans` as
  `hand-run: pid <pid>` and counted (`N app(s) are running with nothing tracking them`, rc 1;
  `orphans_verdict.sh` reads that as `NOT CLEAN`); `ndt down` and `ndt up` warn about it without
  stopping it, and `ndt status` shows it in a `hand-run` row. (#118, #130)
- `stack.sh stop <name>...` stops only the named components (`kernel`, `p4_proxy`, `ryu`). (#119)
- `sudo tools/test_workflow/ndtwin-lab-install` installs the root helper, its sudo grants and
  `/etc/ndtwin-lab.conf` in one command, with the P4 power helper and its grant when the bmv2 binary
  is there (`--no-p4-power` leaves them out). The grants are checked with `visudo` before they are
  installed, and a second run changes nothing. A grants or config file it replaces is kept beside
  it as `<file>.keep.N` and never overwritten or removed. A grant names a program where the PATH
  sudo gives the installer finds it, only when root alone can change that path. For a directory on
  the helper's path (`/usr/local/sbin` or one above it) that root owns and group or others can
  write, it warns and installs anyway, since they can replace the helper the grants run as root
  (fix: `chown root <dir>; chmod go-w <dir>`); for one owned by another account it refuses.
  `--uninstall` removes `/usr/local/sbin/ndtwin-lab`, `/usr/local/sbin/ndtwin-p4-power` and the
  grants file it wrote; `--purge` also removes `/etc/ndtwin-lab.conf` when the installer wrote it.
  (#226)

#### Python SDK (`sdk/python`, now 1.3.0)

- **1.0.0**: the `ndtwin` package, a client for the kernel's `/ndt/...` routes that uses only the
  standard library (Python 3.10 or newer): topology, link usage, power, locks, and P4 table,
  counter and register access. (#61) Later in 1.0.0: `k.power_on(dpid)`, the twin of
  `power_off`, and `ndtwin.TableFull` for an insert a switch refuses as full. (#100)
- **1.1.0**: `k.plan_routes_off(dpid, table)` plans, and `k.move_routes_off(dpid, table)` writes,
  the moves that send every route leaving towards a switch out of another port; it raises
  `NoDetour` rather than guess. (#106)
- **1.2.0**: `k.of.write(entry, op)` writes one OVS flow entry and raises a refusal by the
  controller or the P4 proxy instead of passing it as queued; `k.of.dispatch_status(request_id)`
  reads the kernel's record. Run on live bmv2 (NDTwin's own pipeline and a package's pipeline) and
  Open vSwitch fabrics on 2026-11-30. (#131)
- **1.3.0**: `with k.link_down(link):` cuts a link between two switches for the length of the
  block and restores it when the block ends, also on an exception or Ctrl-C; `k.restore_link(link)`
  clears a cut that no block ended; `ndtwin.LinkNotRestored`; `Link.down_reason`. Run on a bmv2
  fabric on 2026-11-29; not run on an OVS fabric. (#132)

#### Examples

- `examples/p4_energy_saving/`: an app that turns one switch off when the network is quiet,
  written twice, on the raw HTTP API and on the SDK. (#61)
- The energy-saving examples power that switch back on when the average link usage stays high
  (`--wake-factor`, `--wake-after`), check every route before moving routes back, and turn nothing
  off for `--stay-on` seconds after a power-on. (#100)

#### Test tooling

13. **Layered test harness** (`tools/test_workflow/`): L0 build check, L1 unit tests
    (C++ under both ctest and direct execution, plus the P4 proxy's Python tests), L2 API
    contract, L3 component contract, L4 OVS/P4 differential, and `stack.sh` orchestration
    that starts each mode in the order that mode requires.

<!-- -->

17. **The full test stack is green in both modes** (2026-07-31, first time). L0 build check and
    L1 unit tests (141 C++ tests under ctest and direct execution, plus six Python suites);
    L2 API contract and L3 component contract at 31/36 with an *identical* failure set in OVS and
    P4 — the five remaining are pre-existing input-validation gaps, not P4 issues; the log
    allowlist check clean in both; and **L4 differential PASS**, P4 matching the OVS baseline with
    14 accepted differences. Twelve allowlist entries that existed only because P4 could not yet
    serve flow tables or resolve paths were removed, each verified obsolete against the live stack
    rather than inferred from the comparison.

### Changed

#### Kernel and its API

- A flow's `path` in `/ndt/get_detected_flow_data` and `/ndt/get_detected_top_k_flow_data` now
  follows the links the flow was sampled on. When the links sampled in the last second form exactly
  one chain from the source host to the destination host, `path` is that chain; otherwise it is the
  flow's last such chain while the flow keeps sending, or the path computed from the forwarding
  tables as before. The new `path_source` says which (`observed`, `observed_held`, `computed` or
  `none`), the new `computed_path` always carries the computed path, and `path_unconfirmed_at` now
  describes `computed_path`. A held path ends when the flow has not been sampled for 3 s, when
  another chain is seen, or when a link of it is no longer in the topology, was disabled by an
  operator, has a failure declared for it, or is enabled and not up (a link that is neither enabled
  nor up does not end it). With link telemetry, flows under about 100 packets/s on a path of three
  switches mostly keep their computed path; where samples name both ports (OVS, cooperative
  telemetry) a small flow is observed more often, which has been measured once, with cooperative
  telemetry on bmv2, and not on OVS. On a live
  fabric on 2026-12-09 a flow that a rule moved to another spine was still drawn on its old path for
  the rest of its life, about 39 s, while the links' flow sets showed the move within a second. Run
  on a live fabric on 2026-12-11 (bmv2, `ndt up p4 --app` with the tutorials' `basic` exercise, link
  telemetry, once): a UDP flow of about 1,870 packets/s (20 Mbit/s of 1,400-byte packets) moved to
  the other spine by `k.move_routes_off` read the new route as `observed` in each of the 19 polls
  from 3.09 s to 12.5 s after the move and in none before its first packet there (in that poll
  sequence, every 0.5 s, the first poll to show it came 1.42 s after the move), while
  `computed_path` followed 11.4 s after the move; a flow that was not moved read `observed` in 73
  of 73 polls; an 8-second netem loss on the moved flow's new link kept its chain as
  `observed_held`; and a failure declared on a link both flows crossed turned them from `observed`
  to `computed` 1.4 s later, and back 1.1 s after the recovery. A second run the same evening gave
  the same outcomes, with timings of its own. It has not been verified on a live
  fabric with cooperative telemetry, on OVS, in `/ndt/get_detected_top_k_flow_data`, for a link
  that is neither enabled nor up, for a held chain ended any other way than by a declared failure
  (by a link that reads down without one, for example), or for a P4 program driven by its own
  controller. (#209)
- A flow's `computed_path` in `/ndt/get_detected_flow_data` and `/ndt/get_detected_top_k_flow_data`
  no longer runs through a switch that is powered off or across a link known to be down. The walk
  of the forwarding tables ends at a switch whose `admin_state` is `"off"` and at a link that reads
  `admin_disabled`, `down_reason` `"declared"`, or enabled and not up, so `computed_path` is empty
  and `path_source` reads `none` unless an observed or held chain is shown. The walk used to read
  neither power nor link state, and ran on through a powered-off switch for as long as the
  forwarding tables it reads sent the flow there. A held chain through a powered-off switch now
  ends too. `kernel.log` names the switch or link once at INFO, 15 s after the first pass in which
  any tracked flow's walk reached it (gaps shorter than 30 s do not restart that count); the general
  `path-walk failure '<key>' cleared` line follows once no walk has reached it for 30 s. A switch's
  own reachability is not read, so a missed probe alone does not end the walk; after two topology
  polls in which the switch reads unusable, those of its links that discovery had brought up read
  down and the walk ends there. On a live fabric on 2026-12-18 (bmv2, the tutorials' `basic`
  exercise, once each), with a flow crossing s3, `kernel.log` printed the INFO line 15.6 s after s3
  was powered off and 15.3 s after a failure was declared on its link to s1, and the `cleared` line
  29.6 s after the power-on and 29.3 s after the recovery were asked. Not yet verified on a live
  fabric: `computed_path` empty, with `path_source` `none`, for a flow through the switch or the link
  while a flow that does not cross it keeps its own; a held chain through it ending; gaps shorter
  than 30 s not restarting the count; and the walk ending at a switch read unusable on two polls.
  (#225)

#### P4 proxy

- At startup the proxy pushes the pipeline only to switches that confirmed it as their primary
  controller. Any other switch is withheld (no pipeline, no routes; flow writes answer
  `409 switch not primary`) until `POST /p4/readopt/{dpid}` or a proxy restart. (#69)
- The P4 bridge and the topology scripts the helper starts write no Python bytecode, so they no
  longer leave root-owned `__pycache__` directories in your checkouts. The helper part takes
  effect once the helper is reinstalled. (#71)
- A P4 topology started by hand without `NTG_DIR` looks for NTG in the invoking user's home
  directory, also under sudo. (#87)
- `p4_proxy/venv` can now run a P4 tutorials controller through
  `tools/p4_exercise/run_external_controller.py`: `p4_proxy/regen_p4runtime_pb2.py` also writes the
  `p4.tmp` module the tutorials' `p4runtime_lib` imports; which existing venv needs it run again is in
  the P4 application guide, section 6. Run on a live fabric on 2026-12-18 (bmv2, the tutorials'
  `p4runtime` exercise with its solution controller, brought up in external mode, once): the guide's
  import check with `p4_proxy/venv/bin/python` printed nothing and exited 0; the controller, run
  through the script from that venv, printed `Installed P4 Program using
  SetForwardingPipelineConfig` for s1 and s2 and no traceback; and `ndt ping h1:h2` then received
  25 of 25. (#222)

#### `ndt` commands

- A failed `ndt up` stops only what it started and puts back what it wrote (`up.target`, the
  knobs, the claim note); a fabric, heartbeat or stack component that was already running is left
  running and named. (#63, #119)
- An INT, TERM or HUP to `ndt up` rolls back what it started and exits 130, 143 or 129. At its last
  step it leaves the lab up and says it was not verified. (#123)
- `ndt up` does not stop a topology session it did not start: it refuses with rc 5 and leaves that
  session running. (#126)
- The forwarding check at the end of `ndt up` runs through the helper's `host-ping` and takes its
  verdict from what ping printed; a refusal reads `forwarding NOT tested` with the reason. (#127)
- `ndt up p4` refuses with rc 5 when NTG's config names a mode NTG does not know or a hosts file
  that does not exist. (#76)
- When the `ndtwin-lab status` call itself fails, `ndt` says it cannot tell instead of reporting no
  session: `ndt up p4` stops before it touches the fabric (rc 5), and `ndt status`, `ndt clean` and
  `ndt down` say they cannot tell. (#73)
- When sudo refuses the helper, `ndt down` says its `[2/3]` and `[3/3]` steps did not run, prints
  the sudoers line, ends with rc 1, and keeps the `ndt up` record while the fabric is still there.
  (#80)
- `ndt up p4` stops waiting for the fabric once the P4 bridge has exited, and says so. (#67)
- `ndt down` no longer reports the fabric's own bmv2 ports as held by someone else at `[1/3]`: they
  are read again after `verify clean`. The rollback of a failed `ndt up p4` does the same. (#105,
  #114)
- For a P4 host count with no model, the advice names the OVS model of the same size to derive
  one from, or says there is none to derive from; `derive_p4_topology_json.py` refuses an output
  named for another host count. (#129)
- Ryu's own default model is `setting/StaticNetworkTopologyMininet_10Switches.json` in the
  checkout that holds the `intelligent_router.py` Ryu loads. (#97)
- `ndt help` and the user guide say what every data-plane write reply carries about the lab claim
  (`lab_claim`, and the `X-NDTwin-Lab-Claim` header on `POST /ndt/p4/table_entry`); nothing is
  refused because of it. (#101)
- The `ndt up` ready footer and the guides name `sudo ndtwin-lab topo-out` and `topo-cmd` for an
  account without root to reach the topology pane. (#102)
- `ndt check`'s lines for host-facing interfaces print the twin's figure averaged over the whole
  window, not one read taken before it, beside the packets the interface sent. `twin models it but
  reports zero` is printed only when at least 5 samples were expected at the sampling rate in force;
  with fewer the line says there were too few packets for sampling to show, and where the rate is
  not known it says so and does not judge. The ratio and the exit code are unchanged. (#155)
- On a P4 fabric whose switches run NDTwin's own pipeline, `ndt apps orphans`, `ndt apps stop` and
  `ndt status --check` date each rule from the proxy's `GET /p4/rule_clock` instead of listing every
  P4 rule as `age=UNKNOWN`. A rule written through the API inside an app's window is listed with its
  age (`ndt apps orphans` exits 4); a rule the twin's own control plane wrote is not listed, so a
  fabric with nothing else on it reads `none` (exit 0). A rule the rule clock cannot date stays
  `age=UNKNOWN` (exit 5) with its reason: among them every route an app rewrote in place, every rule
  of a switch the proxy could not answer for, and any rule written through the API after an app's
  recorded stop whose last writes `ndt` did not see finish (after `ndt apps stop`, see the next entry,
  or after the stop `ndt down` makes, until that app's next start). A window recorded by an older `ndt`, or
  of an app that ended by itself, is NOT CHECKED. `ndt apps stop` also records each stop's window on
  the monotonic clock, in `.test_run/apps/<app>.window.clock`. Reports on OVS are unchanged. Run on a
  live fabric on 2026-12-11 (bmv2, `ndt up p4 4`, once each): a route written through the API just
  before `ndt apps stop te` was listed with its age, by the stop and by a later `ndt apps orphans`
  (exit 4), and no bring-up route (all written before the window opened) was listed; a host route
  written back through the kernel while `nsr` and `te` ran was listed under both windows as
  rewritten in place, counted once, and made `ndt status --check` read `NOT CHECKED: 1 rule(s)
  could not be dated, 0 question(s) unanswerable`; and a route written through the API after a stop
  that did not see the last writes finish read `age=UNKNOWN` (exit 5). A second run the same
  evening gave the same outcomes, and also showed: with `te` running and nothing written through
  the API, `ndt apps orphans` exited 0 and `ndt status --check` read `rules-in-window none -- 0
  rule(s) in any app window, 0 lock(s) held`; starting `te` again removed its clock record; and
  after `ndt down` had stopped `te` and `ndt up p4 4` had brought the fabric up again in the same
  boot, `ndt apps orphans` listed none of the new bring-up routes (exit 0), and a route written
  through the API then read `age=UNKNOWN` under `te` (exit 5). Not verified on a live fabric: the
  other cases. See the user guide, section 4.5, and KNOWN-ISSUES, "On P4, `ndt` cannot date some
  rules". (#208)
- On P4, once `ndt apps stop` has stopped an app, it waits at most 35 s for the kernel's flow
  dispatcher and the proxy to finish the stopped apps' writes, says when it waits whether it saw them
  finish, and records `tail=closed` or `tail=open` in each stopped app's `.window.clock`. A rule written
  through the API after a stop whose writes it saw finish is not listed under that app; after one it did
  not see finish the rule reads `NOT CHECKED`, as before: the wait ran out; the kernel or the proxy did not
  answer, or gave an answer that could not be used (an error, an unreadable body, a proxy of another host
  or boot, a clock that disagrees with `ndt`'s); the kernel's flow dispatcher said it was not running; the
  kernel's process ended or changed during the wait, or no live kernel was recorded; `ndt` could not read
  its own clock or boot id; a channel could not look for the app's processes; the app's clock record
  changed during the wait (it is left pending); or the wait was interrupted. When the kernel's flow
  dispatcher status can be read, such a stop takes at least 10 s longer on P4, also on an idle fabric;
  its exit code does not change, OVS output does not change, and `ndt down` does not wait. Run on a
  live fabric on 2026-12-11 (bmv2, `ndt up p4 4`, once each, with `te`): on an idle fabric the stop
  waited 10.3 s, printed `the stopped app's last writes have finished` and recorded `tail=closed`,
  and a route written through the API after it was not listed under `te`; it recorded `tail=open`
  and printed why when a loop of writes through the kernel ran across the stop, when a delete was
  held by a stopped switch, and when the kernel's process was ended during the wait; Ctrl-C during
  the wait left the clock record `tail=pending`; and each stop that ran to its end exited 0. A
  second run the same evening gave the same outcomes, with times of its own, and also showed: a
  route added through the API about 0.5 s after the stop had seen `te` stopped, and 9.8 s before
  its wait ended, was listed under `te` with its age (`installed 52s ago` in a later
  `ndt apps orphans`); and `ndt down`, stopping `te`, printed no wait line and left its clock record
  `tail=pending`. Not verified on a live fabric: the stop of `energy` and `sim`. See the user guide,
  section 4.8, and KNOWN-ISSUES,
  "(P4) A late write of an app whose last writes `ndt apps stop` saw finish is not listed under it".
  (#210)
- `ndt help` no longer says the wait of `ndt apps stop` and the dating of rules against an app's
  window were not verified on a live fabric: the first says it was run with `te`, not with `energy`
  or `sim`, and points at the user guide, section 4.8; the second points at section 4.5 for which
  cases were run. The description of `GET /p4/rule_clock` now points at the API document for the
  cases run on a live fabric. (#213)
- `ndt help` no longer says that the problem `ndt status --check` lists for a rule it could not date,
  and the verdict of `tools/test_workflow/orphans_verdict.sh` for such a rule, were not verified on a
  live fabric: the two passages now point at the user guide, sections 4.5 and 4.8, for what was run.
  (#219)
- The warning that the P4 exercise converter and `ndt up p4 --app` print when a package's own
  program is left with no route role on NDTwin's control plane, and `ndt help` where it describes
  that case, now say that the twin will compute no flow paths (`computed_path`) for that fabric,
  not that it will show none: `path` can still show the links a flow was sampled on (that it does
  on a fabric with no route role is not yet verified on a live fabric). The P4 app guide now says
  the same where it describes a table that is shaped like a route but does not bind. (#220)
- `ndt check` on a fabric brought up from an app package that runs its own pipeline on at least one
  switch no longer prints the `source` line naming `ndtwin_switch.json`, the rate of NDTwin's own
  build or the measured ratios (0.902 at 1/256 and the other two) as the expected reading. Its
  `sample rate` line reads `n/a (package pipeline)`, as in `ndt status`, with one line under it
  saying that the calibration expectation (measured on an OVS fabric, 2026-09-06) was not measured
  with this fabric's pipeline and is not applied here. The ratio, the verdict, the exit codes and the
  output on NDTwin's own pipeline are unchanged. Run on a live fabric on 2026-12-18 (bmv2, the
  tutorials' `basic` exercise, two flows of 20 Mbit/s, once): the `sample rate` line read
  `n/a (package pipeline)` with the line under it, no `source` line and no 0.902 were printed, the
  ratio was 1.143 and the exit code 0. (#221)
- `ndt status` prints the line of each sudo grant under `sudo grants` also when both are granted,
  and the helper's line says that grant is root-equivalent: its verbs run the topology scripts and
  the two apps as root (the verbs are named in the user guide, section 3.2). When at least one of
  the two grants answers, `ndt status` also reads sudo's list of the account's rules; a rule there
  that runs `mnexec` as root without a password and names no arguments gets a line, yellow on a
  terminal, saying it is root-equivalent and not needed by `ndt`, with what to do about it (user
  guide, section 3.2); it is not a problem for `--check`. Run on 2026-12-18 on a VM set up from the
  user guide, with no fabric up (once): with the guide's grants `ndt status` printed the helper's line
  and no `mnexec` line; with a bare `mnexec` rule added it printed the `mnexec` line, with no colour
  through a pipe and yellow on a terminal, and `--check` exited with the same code and the same
  `check:` line as without it. One grant answering and the other refused was not run. (#223)
- A rule that `ndt` found and could not date (listed `age=UNKNOWN`) is now a problem for
  `ndt status --check`, on every data plane: rc 1 while the record of the last `ndt up` exists, rc 3
  without it, with the line
  `rules-in-window: N rule(s) could not be dated -- 'ndt apps orphans' lists each with its reason`
  in its list of problems; the row reads `NOT CHECKED`, or is the red one when a dated rule or a held
  lock was found too. On P4 that is every case `ndt help` lists for `age=UNKNOWN`, such as
  a route an app rewrote in place; on OVS it is a rule the switch reports with no usable duration.
  `tools/test_workflow/orphans_verdict.sh` prints `VERDICT: NOT CHECKED -- N rule(s) could not be
  dated ...` and exits 3 (its own code) for such a report instead of `CLEAN`, when nothing else was
  found; a dated rule, a held lock or a blind process half beside it still makes it `NOT CLEAN`
  (exit 1). A check taken before `ndt down` after an app set a host route on P4 therefore does not
  pass the user guide's restore criterion (section 4.10). A question that
  could not be answered, with no such rule (a lost window, a lock probe with no answer, an unreadable
  table), stays as before in both. The exit codes of `ndt apps orphans` do not change. Run on a live
  fabric on 2026-12-13 (bmv2, once on each of two fabrics). On `ndt up p4 4`, after `nsr` and `te`
  had run and been stopped, with one host route written back unchanged through the kernel inside
  their windows (by a client of the API, not by either app), `ndt apps orphans` listed that route as `age=UNKNOWN` and exited 5;
  `orphans_verdict.sh` printed `VERDICT: NOT CHECKED -- 1 rule(s) could not be dated ...` and
  exited 3; `ndt status --check` printed the row `rules-in-window NOT CHECKED: 1 rule(s) could not
  be dated, 0 question(s) unanswerable`, `check: 1 problem(s)` and the line `rules-in-window: 1
  rule(s) could not be dated -- 'ndt apps orphans' lists each with its reason`, and exited 1. On
  `ndt up p4 --app` with the tutorials' `basic` exercise, after `te` and `nsr` had been started
  and stopped, `ndt apps orphans` listed 16 rules as `age=UNKNOWN (P4: switch N does not run
  NDTwin's own pipeline)`, counted 4 questions not answerable and exited 5; the script printed
  `VERDICT: NOT CHECKED -- 16 rule(s) could not be dated ...` and exited 3; `--check` printed
  `NOT CHECKED: 16 rule(s) could not be dated, 4 question(s) unanswerable` and `check: 1
  problem(s)` with the same line for 16 rules, and exited 1. With a lock held beside the undated
  rule (the entry for #217), the script printed `VERDICT: NOT CLEAN -- 1 lock(s) held -- a lock
  frees itself at its TTL` and exited 1. After `ndt down` on the second fabric the script printed
  `VERDICT: CLEAN -- the process half only; the network half was NOT checked (kernel down)` and
  exited 0, and `--check` exited 3 with no record of an `ndt up`. Not verified on a live fabric: the
  exit 3 of `--check` for a rule that could not be dated, without the record of the last `ndt up`,
  Open vSwitch (a rule with no usable duration), a dated
  rule or a blind process half beside a rule that could not be dated, a question that could not
  be answered with no such rule, and a check after `ndt down` in the one-rule case. See the user guide, sections 4.5 and 4.8. (#216)
- The red `rules-in-window` row of `ndt status --check` now says below its counts what it could not
  read, each line only when true: `also NOT CHECKED: N rule(s) could not be dated, M question(s)
  unanswerable` (M includes an unread flow table and each lock probe with no answer), then
  `the flow table could NOT be read -- rules NOT checked (not 'none found').` and
  `K of 3 lock(s) could NOT be checked.  details:  ndt apps orphans`, which say which of those
  questions they were. Before, a held lock beside an unread
  table or unanswered lock probes read as if everything had been asked. Its first two lines, the
  list of problems and every exit code are unchanged. Seen with the test fixtures. On a live fabric
  on 2026-12-13 (bmv2, `ndt up p4 4`, once), with a lock (`routing_lock`) held through the Python
  SDK beside one rule that could not be dated, the red row read `rules-in-window 0 rule(s) inside
  an app window, 1 lock(s) HELD`, its `listed by:` line, and directly below it `also NOT CHECKED:
  1 rule(s) could not be dated, 0 question(s) unanswerable`; `check: 2 problem(s)` listed both;
  the exit code was 1. The other two lines (`the flow table could NOT be read ...` and `K of 3
  lock(s) could NOT be checked ...`) were not produced there and are not verified on a live
  fabric. (#217)
- `ndt down` and `ndt clean` remove the telemetry knob (`p4_proxy/mininet/telemetry_override`) when
  they find no bmv2 switch, no Mininet host or switch and no topo session
  (`telemetry knob cleared: <word> ...`), the readings on which `ndt down` already clears
  `.test_run/up.target`. While any of them is still there, or when the verify of `ndt down` was
  itself refused, the file stays and a line that begins `kept the telemetry knob` names what is
  left. A command refused by a guard (rc 5)
  leaves it as it is. A file that cannot be removed is said and does not change the exit code.
  Before, both left the word in place, so `ndt status` went on printing it after a restore
  (`doc/FIXED-ISSUES.md`, G-66). Run on a live fabric on 2026-12-18 (bmv2,
  `ndt up p4 4 --telemetry cooperative`, once): a standalone `ndt clean` over the running fabric
  printed `kept the telemetry knob (p4_proxy/mininet/telemetry_override, cooperative): this check
  did not show the fabric gone (...)` and kept the file; `ndt down` with the helper's grant taken
  out, which left the fabric up, kept it the same way; with the grant back, `ndt down` printed
  `telemetry knob cleared: cooperative ...` and removed it, and `ndt status` then read `auto`. That
  day an `ndt down` also removed a file written by hand (`link`), once, in a check that set no expected
  result for it. A standalone `ndt clean` removing it, a file that cannot be removed, a command
  refused by a guard, a verify of `ndt down` that was itself refused, an `ndt down` interrupted before
  its verify, a fabric gone without a teardown and a file that was absent were not run. (#227)
- A standalone `ndt clean` clears the selected `--app` package (`p4_proxy/mininet/app_package_override`)
  only when it finds no bmv2 switch, no Mininet host or switch and no topo session, the readings it
  already uses for the telemetry knob. While any of them is there, or a topo session could not be
  read, it keeps the package and prints one line that begins `kept the app package knob` and names
  what is there. Before, it removed the package at its start, before it had looked, so a check of a
  running `--app` fabric left `ndt status` and a restarted proxy describing the baseline fabric.
  `ndt down` and a rolled-back bring-up are unchanged. Run on a live fabric on 2026-12-18 (bmv2,
  the tutorials' `basic` exercise, once): a standalone `ndt clean` over the running fabric printed
  `kept the app package knob (p4_proxy/mininet/app_package_override, ...)` and kept the file,
  `ndt status` still named the package, and the `ndt down` after it printed
  `app package cleared: ...`. A topo session that could not be read was not run. (#228)

#### Examples

- The energy-saving README runs its pings at fifty a second (`-i 0.02`); at that rate the SDK app
  powered a switch off in 20 of 20 runs on 2026-11-13. (#104)

#### Test tooling

- The unit-test lane, and CI with it, only reports a mutation-gate anchor that no longer resolves:
  it prints how many cells are not ok, says the check is optional, and does not fail.
  `NDTWIN_GATE_ANCHORS=strict` makes it fail the lane, and `off` skips the check. (#163)
- `tests/shell/mutate_ndt_up_down_robust.sh` prints what the suite printed under each failed check
  it lists, and runs a behaviour-preserving control that went red once more. The `RED` line is
  printed when the first run ends; under it come both runs' failed checks and a closing line,
  `red twice` or `red once of two runs`. Either way the control counts as a survivor. (#168)
- Both long mutation gates (`mutate_ndt_up_down_robust.sh`, `mutate_ndt_app_package.sh`) print the
  failed checks of a red baseline, with what the suite printed under each (at most 40), before
  they refuse; the up/down gate now runs its baseline once. `mutate_ndt_app_package.sh` runs a
  control that went red once more, the same way the up/down gate does, and prints the detail of
  each run under its `🔴 CONTROL` line. (#171)
- In the long mutation gates' logs, a capped list of failed checks prints its `left out` line once,
  directly before the summary line. An app-package control whose run ends early with status 0 is a
  red control, not a green one, and a control whose run was not started says so. (#174)
- CI installs its apt packages through `tools/ci/apt_install.sh`, which tries `apt-get update` then
  `apt-get install` up to three times in all, starting again from `update` when either fails. This
  covers an `update` that exits 0 with an incomplete package index, after which `install` cannot
  find the packages. (#178)
- The hand-run mutation gate's controls no longer go red: the orphans suite looked for the energy
  example's README beside the copy of `ndt` under test, and now finds it from its own directory.
  It also checks that the README is there before reading it. (#181)
- The checks on the half-stack note and on the note about another checkout's processes now fail on
  a stale line left in a test's quotation of them, and on an internal label or date put back in a
  form other than the one that was removed. (#183)
- When CI's Python unit tests fail, the run keeps the full log of every suite and the lane's own
  output as an artifact for 14 days (`python-unit-test-logs-…`); a green run uploads nothing. (#193)
- In the app-residue suite (`tests/shell/test_apps_residue.sh`), the cases of a flow table that
  could not be read and of a single app window over a P4 table no longer depend on which apps run
  on the machine: the suite answers the scan for running apps there, and decoy app processes that
  the real scan does find run beside those cases to show it. The suite also checks that
  `ndt apps stop` over a flow table it could not read says so once, above the first app window.
  (#195)

#### Docs

- `doc/2026-11-05_user-guide.md`: one English guide to installing, setting up and running a lab
  with `ndt`. (#70) The dated runbooks and design notes it replaces have left the repository, and
  `doc/README.md` indexes what stays (#72); `ndt`'s sudo table points at the guide (#77).
- `doc/KNOWN-ISSUES.md` lists only open defects; fixed ones are in `doc/FIXED-ISSUES.md`. (#81)
- The API reference, the two flow-entry cookbooks and the tool READMEs are in English (#79), as
  are the comments and printed messages of several tools (#82). The API reference's text on the
  link reports and on `inject_link_recovery` matches the code (#85).
- The README is shorter: what this repository adds, a short SDK example, and a pointer to
  <https://ndtwin.org> for installing, building and running a lab. (#137)
- The guides say what an edge's usage counts under each telemetry source, and that `ndt check`
  compares inter-switch links on the transmit side only. (#117)
- The guides follow a user from the tutorials' `basic.p4` to a first app: reaching the topology
  pane without root, keeping pings running beside an app, installing the P4 power helper and
  telling apart the causes of a `500` from a power command, and cloning NTG. (#102, #103)
- A documented feature checked only by unit tests says so (`Not yet verified on a live fabric`),
  and the link routes and `k.link_down` say what was run on a bmv2 fabric on 2026-11-29. (#138,
  #139)
- A live run on a bmv2 fabric built from the public documents covered the host-facing lines of
  `ndt check`, the power report under Mininet and the `knob baseline` row of `ndt status`. `ndt
  check` judged busy host ports as consistent and printed no line in the old form. The power
  report gave each switch's figure on the first read after bring-up and followed a switch going
  off and on at once. `ndt status` read a hand-written host-count knob as `NOT RESTORED`,
  including a hand-written copy of the count `ndt up p4 --app` wrote, and `ndt down` put the
  earlier value back. (#161)
- The troubleshooting row for flows without paths and the test-workflow README no longer say the
  kernel reads the controller once at start. It re-reads the topology and the destination paths
  for its whole run, so what the controller reports late shows up by itself. (#162)
- The guides say what a refused `ndt up p4 --app` has written (no knob file, bring-up record or
  claim note; an exercise is already converted into its package), which tutorials modules an
  external controller imports, and what `ndt check` prints under its 1 Mbit/s floor; the energy
  example says how to tell a run that turned a switch off from one that did nothing (both exit 0)
  and from a failure. `doc/KNOWN-ISSUES.md` adds the telemetry knob that outlives a teardown
  (G-66), `NDTWIN_P4_TOPO_FILE` checked only at `[2/3]` when `--app` is not given (G-67), an NTG
  hosts file that is not valid YAML (G-68), and a powered-off switch's host links, and on some
  fabrics all its links, reading up for one to two topology polls (F-18). (#177)
- `doc/KNOWN-ISSUES.md` adds that, on a P4 fabric, the twin samples a switch's link to a host before
  that port's queue, so a netem loss or a shaper there still reads as traffic and `ndt check` does
  not flag it (F-19); the user guide's `ndt check` paragraph points to it. (#192)
- The fixed case of `doc/KNOWN-ISSUES.md` B-2, renewing a lock whose lease had already run out,
  now has a row of its own, B-2①, in `doc/FIXED-ISSUES.md`. (#192)
- `doc/KNOWN-ISSUES.md` F-9 no longer says a link that carries traffic was not seen reading 0. It
  now says, as the API reference and the user guide do, that a link credited no sample in a
  one-second pass reads 0 in that read, and that a lightly loaded link does so in some seconds.
  (#194)
- The B-2① row in `doc/FIXED-ISSUES.md` also names the HTTP handler that answers 412 with the
  reason `expired` and the endpoint test that checks the 412. (#194)
- The code locations in `doc/KNOWN-ISSUES.md` now refer to the current `main`; eight line
  numbers that had moved are updated. (#179)
- The user guide's section 4.8 and the entries for `ndt apps`' exit status and picker now state
  what was run on a live fabric on 2026-12-05, in place of the note that they had not been. (#182)
- The user guide's troubleshooting row for a control-plane wait that runs out, and the entry
  for it below, now state what was run on a live fabric on 2026-12-06, in place of the note
  that it had not been. (#191)
- The user guide, `doc/KNOWN-ISSUES.md` F-18 and F-19, the API reference, the SDK README and the
  entries below for #166, #173 and #198 now state what was run on 2026-12-10 on bmv2 (#198's
  check with no fabric up), in place of the notes that it had not been, or had only been read from
  the code or estimated. F-19 no longer lists the htb shaper of a package's shaped link as a case:
  on a converted exercise the edge cannot read above the shaped rate, and a live run did not show
  the case. (#206)
- The user guide's sections 4.8 and 4.9, the API reference's section on `GET /p4/rule_clock`,
  `doc/KNOWN-ISSUES.md` F-18 and F-19, and the entries for #176, #184, #186, #189, #196 to #199,
  #202, #203, #205 and #207 now state what a later live run on 2026-12-10 on bmv2, with the `nsr`
  and `te` apps, showed, in place of the notes that it had not been run; what it did not cover is
  still said to be not run. F-18 no longer says that a powered-off switch's links to other switches
  read `"declared"` whatever the polls: in one of three runs they read `"switch-unreachable"`. (#211)
- The user guide's sections 4.5 and 4.8, the API reference's section on `path`, `path_source` and
  `computed_path` and its section "Closed-loop apps: how long until a change is visible",
  `doc/FIXED-ISSUES.md` G-13, `doc/KNOWN-ISSUES.md` and the entries for #208, #209 and #210 now
  state what two live runs on 2026-12-11 on bmv2 showed, in place of the notes that they had not
  been run; the second gave the same outcomes as the first and also covered a fabric with nothing
  written in an app's window, the stop `ndt down` makes and a route written while `ndt apps stop`
  waits. What they did not cover is still said to be not run. `doc/KNOWN-ISSUES.md` F-18 now says
  which rule gives which `down_reason` for a powered-off switch's links to other switches, that the
  reason can change only from `"switch-unreachable"` to `"declared"`, and the five measurements so
  far, all made within the kernel's first 90 seconds. (#212)
- The API reference's section on `/ndt/get_sflow_stats` and the entry for #204 now state what a live
  run on 2026-12-12 on bmv2, with ONOS's `fabric.p4` and one MPLS label, showed, in place of the
  note that it had not been run; what it did not cover is still said to be not run.
  `doc/KNOWN-ISSUES.md` F-18 adds a power-off made 95 seconds after `ndt up` returned, measured on
  2026-12-11 and 2026-12-12: the switch's links to other switches read down after 11.1 seconds with
  `"declared"`, and its link to its host after 51.3 seconds with `"switch-unreachable"`. (#214)
- The P4 app guide tells a reader to read a flow's `computed_path` after changing a route, since
  that is the field that follows NDTwin's read of the table, and says what `path` and
  `path_source` show instead: at the guide's rate of about 100 packets a second, `path` mostly
  reads `computed` and can stay on the old route while a chain seen earlier is held. Its sections
  on the forwarding table and on next-hop tables now say `computed_path` where they meant the path
  NDTwin computes. (#215)
- The entries for #197, #216 and #217, `doc/KNOWN-ISSUES.md` ("On P4, `ndt` cannot date some
  rules") and the user guide's sections 4.5 and 4.8 now state what two live runs on 2026-12-13 on
  bmv2 showed, in place of the notes that they had not been run: a rule that could not be dated
  made `ndt status --check` exit 1 and `orphans_verdict.sh` print `VERDICT: NOT CHECKED` and exit 3,
  with one rule on a fabric on NDTwin's own pipeline and with 16 on a fabric running the tutorials'
  `basic` exercise; with a lock held beside one such rule, the red row's `also NOT CHECKED:` line was
  printed; and `less` on the file of `nsr` was neither counted nor stopped. What the runs did not
  cover is still said to be not run. (#218)
- The entries for #221 to #225, #227 and #228, the user guide, the P4 app guide, the API
  reference's section on `path`, `path_source` and `computed_path`, `doc/FIXED-ISSUES.md` G-7 and
  G-66, `p4_proxy/requirements.txt` and `tools/p4_exercise/run_external_controller.py` now state
  what runs on 2026-12-18 showed, in place of the notes that they had not been run: on bmv2 for
  #221, #222, #225, #226, #227 and #228, and with no fabric up for #223 and #224. What the runs did
  not cover is still said to be not run, among it the walk of #225 ending at a switch that is off
  or a link known to be down, and #220's case. The READMEs of the energy example and the Python SDK
  no longer carry their note on the installer's P4-power part, which the user guide now records;
  `ndt help` no longer carries its note on `ndt check` over a package pipeline, and its notes on the
  telemetry knob and the app package knob now point at the user guide, section 4.9. The P4 app guide
  gives the lag of a flow's `computed_path` behind the switch as three live measurements, about 10 s
  to 11.4 s, in place of "up to about 10 seconds", and the `ndt serve` README gives the cost of one
  refresh round as measured on 2026-12-18, after `ndt status` began to read sudo's list. (#230)
- The code locations in `doc/KNOWN-ISSUES.md` refer to the current `main` again; 24 line numbers
  that had moved are updated. (#231)

### Fixed

#### Kernel and its API

0. **App registration now provisions a writable workspace without root** (2026-08-15,
   `fe6a577`). `setupNFSForApp` chmods the per-app directory instead of chowning it to
   nobody — chown needs root, and on the non-root deployment its failure left the
   directory unwritable through the all_squash export: the Energy app's first simulation
   case write was denied and its decision loop wedged permanently while looking healthy.
   The per-app `/etc/exports` line is now best-effort with a truthful message (a parent
   export covers the directory here), and cleanup checks the exports file before invoking
   sudo, so a start with nothing to clean is silent. The whole non-root lifecycle
   (register → writable dir → silent destructor cleanup) is unit-tested with no root,
   sudo, or NFS server; mutation gate 4/4. Companion tooling fix from the same
   integration round: the proxy's switch-entered push retries in the background instead of
   dying once and declaring the graph permanently degraded.

1. **Fix SIGFPE crash in flow-rate calculation.** The `hopsCounter == 0` divide-by-zero
   guard had been removed; any tracked flow idle for one 1-second tick killed the process.
   Rate arithmetic extracted into `computeEstimatedRates` as a testable seam.

2. **Fix null dereference that crashed the kernel on Ryu's table-miss rule.**
   `Classifier.cpp` called `outputPorts.front()` on rules with no output action — Ryu reports
   a drop as `"actions": []`. Latent until flow tables were actually readable. Note the
   trap: the call sites are `SPDLOG_LOGGER_TRACE`, and spdlog evaluates its arguments even
   when the level is disabled.

3. **Bounds-check the sFlow parser.** It is an externally reachable input surface (anything
   that can send UDP to 6343). Verified with ASan: removing the check reproduces a
   heap-buffer-overflow.

4. **Make southbound failures visible.** Strategy methods return
   `OpResult { ok, httpStatus, message }` and capture curl's real HTTP status; a 200 whose
   body contains `{"status":"error"}` also counts as failure. Previously a dead proxy and a
   successful install were indistinguishable.

5. **Fix data race and unbounded growth** in the ifIndex→ofport map (`operator[]` without
   holding the mutex, which also mapped every unknown port to 0).

<!-- -->

14. **Fix OVS switch liveness, which reported the whole fabric dead** (`pingWorker`). Two
    independent bugs, whose combined symptom was every node red in the Web GUI with
    `is_up: 0` while traffic was demonstrably flowing:
    `ovs-vsctl list-br` *failing* was indistinguishable from it reporting *no bridges* (both
    yielded an empty vector, read as "everything is down", and `pclose`'s exit status was
    never checked) — so one dropped call marked all ten switches dead; and the branch only
    ever called `setVertexDown`, never `setVertexUp`, so "down" was permanent until Ryu
    happened to re-announce the switch on reconnect. Liveness is now a tested policy
    (`ovsLivenessFor`) over three states, where `Unknown` leaves the graph untouched: "cannot
    tell" must not be reported as "dead". Failure logging is edge-triggered — the query runs
    at 1 Hz and the first occurrence of this bug produced 3596 log lines in a single run.
    Verified live: 0/10 → 10/10 as bridges appear, one bridge deleted drops only that switch,
    and re-adding it brings it back.

15. **Fix the synthetic power figure, which was reporting 1.9x10^14 watts.** MININET mode has no
    PSU to read, so it makes the number up — with
    `uniform_int_distribution<uint64_t>(0, UINT64_MAX >> 4)`, uniform over [0, 2^60), re-rolled
    every poll. Observed: `power_consumed: 193112054821787525` mW. The Energy-Saving application
    consumes this figure, so its decisions were made on noise. There were also two independent
    copies of the RNG, so `/ndt/get_power_report` and the Intent Translator's per-device query
    disagreed about the same switch at the same instant. Now one seeded helper, giving a stable
    30–150 W per switch (measured live: 33.5–147.6 W across the ten, unchanged across polls). The
    useful signal — 0 W when a switch is powered off — is unaffected. The neighbouring synthetic
    CPU (10–59%) and temperature (25–49 °C) values were already plausible.

<!-- -->

18. **Fix three lifecycle faults in FlowDispatcher** (`d5f5bfa`), which had no tests at all:
    `stop()` iterated and cleared `workers_` unlocked while `enqueue()` inserted under the mutex; a
    lost wakeup deadlocked `stop()` itself because `running_` was written outside the mutex; and
    `enqueue()` spawned workers after `stop()` had moved the map out, leaving a joinable thread with
    no owner. Six lifecycle tests added.

19. **Connect the OpResult chain** (`8c25dbc`). Phase 2 made the routing methods return `OpResult`;
    `Controller`'s sender then discarded every one, so nothing could act on a rejected rule --
    `HttpSession`'s comment claimed otherwise. Unknown dpids are now rejected at request time with
    404 (knowable then, unlike a southbound outcome), and asynchronous outcomes are logged with the
    operation, dpid and the controller's reply. L2 31/36 -> 32/36.

20. **Lock `m_allPathMap` and `m_switchCountMap`** (`0596dd1`), whose mutex was declared and never
    used. Six accesses were unsynchronised while readers took a `shared_lock`, which protects
    readers from each other and nothing else. The periodic destination-path refresh added earlier in
    this branch turned a startup-only race into a permanent one.

21. **Recompute routes when the topology changes** (`2c81b26`). A link failure previously changed
    nothing: `intelligent_router.py` notified the twin and stopped, there was no `remove_edge`
    anywhere in the file, and `install_all_pair_paths` ran exactly once per process. Verified live
    over a full down/up cycle -- traffic moved from s5 to s6 and back.

22. **Answer 400 for a malformed query parameter** (`832d75c`) instead of 500. `?src_ip=not.an.ip`
    and `?dpid=abc` threw out of the parsers into the outermost catch. The new `tryParseUint64` is
    deliberately stricter than `stoull`, which reads "12abc" as 12 and wraps "-1" to 2^64-1.

23. **Report loop failures on their edges** (`f5281a8`). The path-walk loop warned once per
    millisecond per flow: one misconfigured port produced 270,991 lines and a 41 MB log, burying the
    one line that named the fault. `utils::KeyedFailureLog` reports a failure once it has outlasted
    a hold-off, and once more when it clears.

24. **Answer 400 for a malformed simulation case** (`05353d5`) instead of 202 Accepted.
    `/ndt/received_a_simulation_case` never parsed the body -- it went straight into a curl command
    line -- so `{not json` was "accepted" and the empty reply wrapped as `{"status":""}`. The five
    required fields are Simulation-Platform-Manager's own (`get_to(std::string)` on each), so a body
    that fails the new check would have thrown in a process with no way to answer the caller;
    `2026-01-02_ndt_api.md` §17 already documented 400. Also replaces `std::stoi` for `app_id` in
    `/ndt/simulation_completed`, where a mistyped id was a 500 and `"1abc"` silently became app 1
    under a 200 OK.

25. **Stop `powerOff` destroying the state it could not read** (`65aaa38`).
    `OVSPowerStrategy::executeListPorts` returned an empty vector both for a bridge with no ports and
    for a failed `ovs-vsctl list-ports` -- pclose's status was discarded, and a nonexistent bridge
    writes nothing and exits 1, so the status was the only difference. `powerOff` wrote that empty
    list over the graph's saved ports *before* checking anything and then deleted the bridge,
    destroying both records of what `powerOn` must reattach; the switch then came back up with no
    ports and was marked UP. Now returns `std::optional` and refuses the whole operation when the
    port list is unknown. Also moves `describeCommandStatus` into `utils` -- this class logged
    `std::system`'s raw wait status, so an exit code of 1 appeared as "status 256".

26. **Report bmv2 switch liveness from evidence** (`a8db425`) instead of asserting it.
    `pingWorker` called `setVertexUp` for every bmv2 switch once a second with no evidence at all,
    so a killed switch reported healthy again within a second and the twin could never show a
    fault -- and `is_up` gates the power, CPU and temperature reports and `getAvgLinkUsage`. The
    proxy now exposes `GET /p4/switch_state` carrying a round-tripped P4Runtime probe plus LLDP
    freshness, and the kernel applies the same three-state policy as the OVS side: Unknown leaves
    the graph alone, because one unreachable proxy must not black out all ten switches. Also
    removes the host force-up, now redundant since the proxy serves `/v1.0/topology/hosts`.
    Two bugs found while testing are fixed here too: one dead bmv2 stopped the whole proxy from
    starting (an unguarded pipeline push, fatal to uvicorn's startup event), and an empty
    `/stats/flow/<dpid>` body produced 216 unallowlisted error lines during one four-minute
    outage.

27. **P4 liveness reported from evidence** (`a8db425`). `pingWorker` called `setVertexUp` for every
    bmv2 switch once a second with no evidence at all, so a killed switch reported healthy again
    within a second. The proxy now exposes `GET /p4/switch_state` carrying a round-tripped P4Runtime
    probe plus LLDP freshness, and the kernel applies the same three-state policy as the OVS side --
    Unknown leaves the graph alone, because one unreachable proxy must not black out ten switches.

28. **The graph keeps up with the control plane** (`71d27c1`). `TopologyAndFlowMonitor::run()`
    fetched once and returned -- measured at 88 milliseconds, after which nothing re-read the
    topology for the life of the process. Whether the graph was complete depended on how long after
    Mininet the kernel happened to start. Now polls every 5s for the first 90s then every 30s, and
    reports only when the counts move.

29. **A snapshot replaces rather than accumulates** (`820c2a2`, `eb9c860`). `Classifier` skipped a
    switch reported with an empty flow table, so `updateOneSwitch`'s sweep never ran and stale rules
    survived indefinitely; `setAllPaths` never cleared its two maps, so a destination path outlived
    the control plane reporting it. Both would keep the twin computing from state that no longer
    exists -- worse than an empty answer, because it looks confident.

30. **Diagnostics that named the wrong thing** (`1b50982`, `1404183`). `describeCommandStatus`
    blamed `ovs-vsctl` for every tool's exit codes once it moved into `utils` and reached 13
    snmpget/snmpwalk call sites; `handleGetNickname` logged a bad `?dpid=` under
    `inform_switch_entered`. Neither changed behaviour; both sent the reader to the wrong place.

31. **Refusals that were wrong in either direction** (`c18b4c9`, `6e156b3`). A hex-string
    `eth_type` -- how OpenFlow tooling normally writes it -- was rejected with 400, and a `match`
    that was not an object became a 500. TESTBED `setSwitchPowerState` updated the graph to whatever
    state the caller *asked for*, regardless of whether the smart-plug gateway accepted the request.

32. **The flow-entry routes refuse keys the kernel does not send** (2026-11-25, FIXED-ISSUES
    C-10). `cookie`, `cookie_mask`, `table_id`, `hard_timeout`, `flags`, `buffer_id`, `out_port`
    and `out_group`, and `idle_timeout` on a modify or a delete, were accepted with `200 queued`
    and never reached the controller. An entry carrying one with a value other than the
    controller's own default is now a 400 `malformed flow entry`, with nothing queued.

- The flow table is looked up and updated under one lock on every sampled packet, so two sFlow
  workers can no longer lose a new flow's bytes or race the purge thread.
- A counter that went backwards no longer shows up as a bit rate of about 1.8e19: counter deltas
  stop at zero (`sflow::counterDelta`), and a flow's elephant flag clears again when it slows down.
- A malformed MAC address is refused (`tryMacToUint64`) instead of being read as a different MAC.
- A flow-table read the kernel cannot believe no longer reads as a switch with no rules: an
  unparseable reply, or an empty table from Ryu that took 0.5 s or more (Ryu's stats timeout). The
  twin keeps the switch's last known table and says it could not read it.
- Flow, group and meter writes to the controller or the P4 proxy, and requests to the simulation
  server, are run as an argument vector, not through a shell, so a quote in a request can no longer
  end the quoting (FIXED-ISSUES B-2b, B-4).
- `/ndt/link_recovery_detected` no longer brings back a link declared down through
  `/ndt/inject_link_failure`; only `/ndt/inject_link_recovery` ends an injected failure. (#88)
- `/ndt/link_failure_detected` and `/ndt/link_recovery_detected` change nothing when the reverse
  edge of the reported link is missing; they still answer `500`, now saying `nothing was changed`.
  (#109)
- `/ndt/inject_link_failure` and `/ndt/inject_link_recovery` refuse ports that are not the link's
  with `404`, and the body names the link's real ports. A wrong port used to cut another
  interface. Run on a bmv2 fabric on 2026-11-29; not run on an OVS fabric. (#135)
- Both directions of a link are written under one lock, so an injection that lands between two
  link writes can no longer leave one direction up and the other declared down. (#96, #99)
- The kernel handles SIGTERM, which `ndt down` sends, the way it handles Ctrl-C, and shuts down
  in order. `ndt down` exits 1 when a component is still running 10 s after SIGTERM
  (`STOP_WAIT_TICKS` sets the wait). (#91)
- A shutdown no longer hangs in the sFlow collector: its stop wakes the workers and cuts short a
  request to a controller that does not answer. (#94)
- Under Mininet, `/ndt/get_power_report` no longer reads 0 mW for a switch that is up. It read 0
  for every switch for up to 10 s after the kernel started, and showed a switch's old figure for
  up to 10 s after a power change; each entry now follows the switch's current state. (#157)
- A sampled frame that carries an MPLS label stack (ethertype `0x8847` or `0x8848`) is counted and
  keyed as the same packet without the labels when the bytes behind the stack start like an IPv4
  header (version 4, consistent length fields, its first 20 bytes captured) or an IPv6 header
  (version 6, its 40 bytes captured). It used to get an L2 key made of the hop's MAC addresses:
  measured on a bmv2 fabric on 2026-12-09, a stream was missing from the `flow_set` of the link
  where a P4 program had put a label on it, in both directions, for as long as the labels were
  used. A stack cut by the capture keeps the L2 key. So does a stack with no bottom label within 8
  labels. So does a stack whose payload does not start like an IPv4 or IPv6 header as above. Run on
  a live fabric on 2026-12-12 (bmv2, ONOS's `fabric.p4` brought up with `ndt up p4 --app`, link
  telemetry, once): a program written with the Python SDK put one MPLS label on an IPv4 UDP stream
  over a leaf-to-spine hop while the spine forwarded it by the label alone, first from `h2` to `h4`
  and then from `h4` to `h2`. In both directions the stream was in the labelled hop's `flow_set` in
  15 of 15 polls (one every 0.5 s), and `/ndt/get_sflow_stats` gained no row of ethertype `0x8847`
  or `0x8848`; a capture on the labelled hop held 193 and 189 frames of the stream with a label and
  none without, and one on the hop after the spine held 193 and 189 without. In the control, without
  labels while the spine had no route to the hosts, the stream was in the first hop's `flow_set` in
  15 of 15 polls and in the next hop's in none. The fabric carried much less than the 50 Mbit/s
  offered: in the two labelled runs the stream's receiver counted 19.6 and 18.2 Mbit/s over about
  30 s, and pings sent beside it lost between 3.9 % and 89 %. Not verified on a live
  fabric: cooperative telemetry, more than one label, IPv6 behind labels, TCP, a stack or IPv4
  header cut by the capture, a payload that is not IP, the flow's `path`, OVS, and a hardware sFlow
  agent. (#204)

#### `ndt`

- `ndt up p4 --app` of an external-mode package names `p4_proxy/venv/bin/python` in the line that
  says how to start the exercise's controller. Before, it named the script alone, and on a machine
  set up from the user guide the system python3 that ran it has neither grpc nor `p4.tmp`. (#229)
- `ndt status` no longer excuses a host-count knob written by hand because it equals a number an
  earlier `ndt up p4 <n>` wrote in the round, once the file is no longer the one that command
  wrote, nor a number written by hand after `ndt down` has put back the count an
  `ndt up p4 --app` wrote: such a value, other than the round's starting value, reads
  `NOT RESTORED` and `ndt status --check` fails. While the knob is still the file `ndt up p4`
  wrote, the `knob baseline` row names the `ndt up` command that wrote it, not
  `ndt up p4 <current value>`. (#158)
- `ndt status` no longer excuses a copy of the count an `ndt up p4 --app` wrote that was written
  by hand afterwards, even byte for byte: the `knob baseline` row shows the `--app` warning only
  while the knob is still the file that bring-up wrote, and otherwise reads `NOT RESTORED`, says
  that `ndt up p4 --app` wrote that count and the file has changed since, and makes
  `ndt status --check` fail. `ndt down` still puts the earlier value back over a byte-identical
  copy. (#160)
- Three messages no longer say the kernel reads the controller once and never retries. When the
  wait for the control plane times out, `tools/test_workflow/stack.sh up` says the kernel catches
  up by itself within about a minute. When the kernel's graph differs from the model file, the
  last step of `ndt up ovs` / `ndt up ovs4` says the kernel reads that file only at startup, and
  so does the problem list of `ndt status --check` for a model file edited since `ndt up`; both
  tell the user to run `ndt down`, then the same `ndt up`. (#164)
- `ndt status` and `ndt check` no longer say that `/ndt/get_cpu_utilization` returns a made-up
  constant in MININET mode: both now say it answers `-1` (not measured), which is what the kernel
  returns for every switch; the user guide says the same. Before, `ndt status` printed
  `fabricated in MININET mode` and `ndt check` printed `10 + hash(ip) % 50`. (#165)
- `ndt up` on both planes (`ndt up`, `ndt up 4`, `ndt up 128`, `ndt up ovs [4|128]`, `ndt up ovs4`,
  `ndt up p4 [<n>]`, `ndt up p4 --app <dir>`) shows every line of the warning
  `tools/test_workflow/stack.sh up` prints when its wait for the control plane times out
  (`did not converge within <N>s ...` and `starting the kernel anyway: ...`, or
  `control plane never answered ...`); it showed none of it and went on to start the kernel. A
  bring-up that converges prints what it printed before. Run on a live fabric on 2026-12-06 on
  bmv2 for the `did not converge` case, and on 2026-12-10 on bmv2 for the
  `control plane never answered` case; OVS was not. (#166)
- Ctrl-C during `ndt up` with its output piped to a reader that outlived the signal and then
  went away (a pager quit during the rollback) no longer records a rollback that finished as
  incomplete. What the run had started was taken down and the knobs were put back, but `ndt`
  could leave `.test_run/up.unfinished`, so that `ndt status` said an `ndt up` was not verified
  and `ndt status --check` failed, and it could also keep `.test_run/up.target` and write a
  claim note saying `the rollback is INCOMPLETE -- read 'ndt status'`. A line that cannot be
  written no longer counts as a failed step. Run on a live fabric on 2026-12-10 (bmv2,
  `ndt up p4 4` piped to a reader that quit on the first line of the rollback, Ctrl-C at `[2/3]`,
  three times): each time `ndt` exited 130 and put the telemetry knob back after the reader had
  gone, left neither file, wrote no INCOMPLETE claim note, and `ndt status --check` then answered
  rc 3, `check: COULD NOT CHECK` (no `ndt up` target is recorded), with no problem listed. The OVS
  plane was not run. (#173)
- `ndt apps <names>` no longer exits 0 when an app it was asked to start did not start. It
  answered with the last app's status only, so `ndt apps nsr te` exited 0 when `nsr` failed and
  `te` started, and `ndt apps viz` exited 0 when viz did not start, after printing the maven hint.
  It now exits 1 when any named app was neither started nor already running as `ndt` tracks it,
  still tries every name in order, prints the maven hint only after viz started, and when more
  than one was named and some did not start ends with a line such as
  `1 of 2 app(s) did not start: nsr`. Run on a live fabric on 2026-12-05 with `nsr`, `te` and `viz`.
  (#175)
- The picker of a bare `ndt apps` on a terminal now answers as `ndt apps <names>` does for what
  was selected. Selecting `nsr te` exited 0 when `nsr` failed and `te` started; a number past
  the end of the list was dropped without a word, and `0` printed an error of `cut`; and a word
  with `*`, `?` or `[` was expanded against the files of the current directory. It now exits 1
  when any selected app did not start, says `no app is numbered '9'` for a number that names no
  app and counts it as not started, takes such a word as it was typed, and when more than one
  was selected and some did not start ends with the same closing line as the named form. Run on
  a live fabric on 2026-12-05 for the reply `3 9`, and on 2026-12-10 (bmv2, `ndt up p4 4`; `9 3`
  once, `0` and `n*` in each of three runs) for the replies `9 3`, `0` and `n*`: `9 3` said `no app is numbered '9' (the list runs
  from 1 to 5)`, started `nsr`, ended with `1 of 2 app(s) did not start: 9` and exited 1; `0` said
  `no app is numbered '0' (the list runs from 1 to 5)` and exited 1; and `n*`, with a file named
  `nsr` in the current directory, said `unknown app: n* (known: energy sim nsr viz te)`, did not
  start `nsr` and exited 1. (#176)
- Four `ndt` messages no longer carry labels of internal records: `ndt check`'s note on a sample
  rate with no reference measurement, the refusal of `ndt up` while an `ndt down` is still
  running, the half-stack note of `ndt apps orphans`, and the note on another checkout's
  processes that `ndt apps orphans` and `ndt down` print. The half-stack note, and the half-stack
  reason of `tools/test_workflow/orphans_verdict.sh`, also no longer mention a past run. (#180)
- `ndt apps orphans` and `ndt apps stop` no longer count a rule that could not be dated once for
  every app window that lists it. On a P4 fabric where two apps had run, a 40-row flow table was
  reported as `80 rule(s) that could not be dated`, and `tools/test_workflow/orphans_verdict.sh`
  repeated the 80; `ndt status --check` prints the same count when it cannot answer whether a
  rule sits in an app window. All of them now give the number of distinct rules. Each window
  still lists what it listed, and the verdicts and exit codes are unchanged. Run on a live fabric
  on 2026-12-10 (bmv2, `ndt up p4 4`, once, before `ndt` dated P4 rules from the proxy's rule
  clock): after `nsr` and `te` had run and been stopped, each of their two windows listed the same
  40 rules, `ndt apps orphans` gave `40 rule(s) that could not be dated`, and `ndt status --check`
  gave `NOT CHECKED: 40 rule(s) could not be dated`. (#184)
- `ndt apps orphans`, `ndt apps stop` and `ndt status --check` no longer count a rule once for
  every app window that covers its install time. With two apps whose windows overlapped, one
  rule installed inside both was reported as `2 dated rule(s) in a window` (`ndt status --check`
  said `2 rule(s) inside an app window`), and `tools/test_workflow/orphans_verdict.sh` repeated
  the 2. They now give the number of distinct rules. Each window still lists what it listed, and
  the verdicts and exit codes are unchanged. Seen with the test fixtures; not run on a live
  fabric. (#185)
- `ndt apps orphans`, `ndt apps stop` and `ndt status --check` now count a flow table they could
  not read as one question that could not be answered, once per report. A table that was not
  valid JSON used to be counted once for every app window: with no window it was not counted at
  all, so `ndt apps orphans` exited 0 and `ndt status --check` said `none ... (asked, not
  assumed)`, and with two windows it was counted twice. A table that was valid JSON but not a
  list of switches with flow rows (for example `[1]`) printed a Python traceback, the window
  said `no flow entry arrived during that window`, and `ndt apps orphans` exited 0. For both
  kinds of table the report of `ndt apps orphans` and `ndt apps stop` now prints one line at
  the top, `the flow table on :8000 was not valid JSON, or not in a flow table's shape -- rules
  NOT checked`, and counts one question; `ndt status --check` says `NOT CHECKED` with 1
  question. An empty table such as `[]` or `null` still reads as an empty table. **`ndt apps
  orphans` now exits 5 where it exited 0 for a table it could not read and no app window, and
  for a table of the wrong shape.** `ndt apps stop` keeps its exit codes, and so does
  `ndt status --check` for a table it could not read. A table that was read gives what it gave
  before, with one exception: a rule inside an app window whose priority is not a number used to
  end the listing with a Python traceback, so the window read as empty; it is now listed like any
  other rule, which makes `ndt apps orphans` exit 4 and `ndt status --check` report it. No such
  priority has been seen from a kernel.
  `tools/test_workflow/orphans_verdict.sh` keeps its rule: it reports the question as a `NOTE`
  and its verdict word does not change. Seen with the test fixtures. On a live fabric on
  2026-12-10 (bmv2, `ndt up p4 4`, once, before `ndt` dated P4 rules from the proxy's rule clock),
  a table that was read printed no `was not valid JSON` line and counted no question; a table that
  could not be read was not run on a live fabric, and whether a kernel serves such a body is not
  known. (#186)
- The `NOT CHECKED: N rule(s) could not be dated, ...` row of `ndt status --check` said things that
  could be false. Under every such row it printed `this is not 'the network is clean'; it is 'this
  plane cannot answer'.` and `on P4 that is permanent: its flow stats carry no install time.`. So
  on an Open vSwitch fabric with a flow table it could not read, or with an app whose window was
  lost, it blamed the plane and talked about P4. On P4 it told the reader that the flow
  statistics carry no install time; the P4 proxy does record one for the rules it installs, and
  it is `ndt` that does not use it (`doc/KNOWN-ISSUES.md`, "On P4, `ndt` cannot tell when a rule
  was installed"). The row also always printed `the locks WERE checked`, even when a lock probe
  got no answer. The two P4 lines are now printed only on the P4 plane when a rule could not be
  dated, and they say what `ndt` cannot do: `this is not 'the network is clean': on P4, ndt
  cannot tell when a rule was installed.` and `that is so on every P4 fabric. to find leftover
  rules there, read the switch tables.`. In every other case the row prints `this is not 'the
  network is clean'. what was not checked, and why:  ndt apps orphans`, which points at the
  command that lists what was not checked. When every lock probe answered it still says `the
  locks WERE checked: N held`; when some did not, including when the kernel port closed during
  the report, it says `N of 3 lock(s) could NOT be checked` instead. The first line of the row,
  the counts, the problem list and every exit code are unchanged. Seen with the test fixtures.
  On a live fabric on 2026-12-10 (bmv2, `ndt up p4 4`, once, before `ndt` dated P4 rules from the
  proxy's rule clock), with 40 rules that could not be dated, the row printed the two P4 lines and
  `the locks WERE checked: 0 held.`, and neither old line. The Open vSwitch case and a lock probe
  that got no answer were not run on a live fabric. (#189)
- A process that ends while `ndt` looks at it is no longer reported as a running app, when `ndt`
  found it by its command line, by the port it listens on, or as a program started by hand from
  `examples/`. `ndt` first finds such a process and then asks which checkout it belongs to. A
  process that had ended in between could not be asked, and one that cannot be asked is counted as
  this checkout's. So `ndt apps orphans` could report an app that was already gone as running with
  nothing tracking it (exit 1), `ndt down`, `ndt status` and the start of an app could name it too,
  and a program started by hand was affected the same way. A process found in one of these three
  ways that is gone by then, or has ended and is waiting for its parent, is now left out: not
  counted, and not listed as another checkout's. A process found only through an app's log, process
  group or pidfile is reported as before. Nor is a process ID that went to another program in that
  moment counted as the app, when the process was found by its command line or is a program started
  by hand. A process that is alive but belongs to another user, so that `ndt` cannot see which
  checkout it is from, is still counted, with the reason. This was found by reading the code and was
  not seen on a live fabric. On a live fabric on 2026-12-10 (bmv2, `ndt up p4 4`, once), `ndt apps
  orphans` run after `nsr` and `te` had been stopped reported `no untracked app processes`; a
  process that ends while `ndt` looks at it was not produced there. (#196)
- An editor or pager that has `Traffic-engineering-App.py` or the file of `nsr` or `viz` open was counted as
  the app when it was started in the checkout, and `ndt down` ended it; it is no longer taken for the app by
  any command. For these three apps `ndt` now also looks at which program has the file as an argument: it
  has to be a Python or shell interpreter, or the file itself, or it has to write to the app's log. The log
  is for an app that `ndt apps` started with an interpreter whose file has another name (`TE_PY`, `NTG_PY`).
  An editor that is itself a Python or shell program cannot be told apart and is still counted. This was
  found by reading the code and was not seen on a live fabric. On a live fabric on 2026-12-10 (bmv2,
  `ndt up p4 4`, once each): `less` on `Traffic-engineering-App.py`, started in the checkout, was not
  counted by `ndt apps orphans` (`no untracked app processes`) and was still running, with the same
  pid, after `ndt apps stop te` and after `ndt down`, both exit 0; and `te` started with `TE_PY` naming a
  link to the virtual environment's Python called `tepy` ran under that name, `ndt apps orphans`
  reported `no untracked app processes`, and `ndt apps stop te` stopped it (exit 0). On a live fabric
  on 2026-12-13 (bmv2, `ndt up p4 4`, once), `less` on the file of `nsr`
  (`network_state_recorder.py`), started in the checkout, was not counted by `ndt apps orphans`
  (`no untracked app processes`) and was still running, with the same pid, after `ndt apps stop nsr`
  and after `ndt down`, both exit 0. An editor or pager on the file of `viz` was not run on a live
  fabric. (#197)
- `ndt apps stop`, and `ndt down` when it stops an app, signal only processes they can show to be the
  app's (`nsr`, `viz`, `te`). `ndt` writes down the number of the process group it starts an app in, and
  the system can give that number to another program's group once the app's has ended. `ndt` could then
  signal a process that was not the app's. It now signals a group only when the app leads it, when
  everything else in it was started by the app, or when it is the recorded one and a process that writes
  to the app's log is in it. When nothing shows whose the group is, none of its processes is signalled.
  `ndt apps stop` then names them, with how to look at them and which file to remove, and exits 1;
  `ndt down` says `could NOT stop <app> -- rerun 'ndt apps stop <app>' to see why`, and exits 1 (see the next
  entry). A group shown not to be the app's, or one the app only runs in beside other
  programs, is left alone and is not a failure; a process the app started in such a group is named and
  not signalled, and `ndt apps stop` exits 1, unless it writes to the app's log. Each process ID is checked
  again, with its start time, right before it is signalled, also by `ndt down --deep`. An app that cannot
  be looked inside is named and not signalled when neither its pidfile names it nor its log shows it, and
  `ndt status` says so. `ndt apps orphans` says when the processes it lists are ones that `ndt apps stop`
  will not signal. A program that writes a file whose name only begins with the log's, such as `gzip`
  writing `app_viz.log.gz`, is no longer taken for the app by any command. This was found by reading the
  code and was not seen on a live fabric. On 2026-12-10, with no fabric up, `ndt down --deep` with a
  listener of the user's own on `:9000` did what it is documented to do: it said the listener was not
  started by this stack, killed it and exited 0. Later that day it did the same over a live fabric (bmv2,
  `ndt up p4 4`, once): it took the fabric down, then said `killing` for that listener only, and exited
  0; the sweep runs after the fabric is down, so this does not show that it would spare the fabric's own
  listeners. In the same run, with `nsr` running, setting the system clock about 30 seconds ahead changed
  nothing `ndt` said of it: `ndt apps status` still showed it running, `ndt apps nsr` said it was
  already running, and `ndt apps stop nsr` stopped it (exit 0). No reused process ID was produced in
  these runs, and the rest of this entry was not run on a live fabric. (#198)
- `ndt down` no longer passes over what an app left running after it ended, and it exits 1 whenever it
  found an app's processes and did not stop them. It looked for an app by its pidfile and its command
  line only. When the visualiser's launcher had ended and its Java programs had not, it neither stopped
  nor named them, and said `clean`, while `ndt apps orphans` did report them. For `nsr`, `viz` and `te`
  it now also looks at who writes to the app's log and at the process group recorded when the app was
  started, and stops those processes as `ndt apps stop` does. Those that are not shown to be the app's are
  named and not signalled. When an app could not be stopped, any of the five, `ndt down` said so and its
  exit code did not count it; it is 1 now, also for what an ended app left. An app that had already exited
  counts as stopped. When nothing was left behind and every lookup could be made, its output and exit
  status are unchanged. This was found by reading the code and was not seen on a live fabric. On a live
  fabric on 2026-12-10 (bmv2, `ndt up p4 4`, once), `ndt down` with `nsr` and `te` running stopped both
  under `[0/3] apps`, printed no `could NOT stop` or `NOT stopped` line and exited 0, the case where
  nothing was left behind; an app that had ended and left processes running was not run on a live
  fabric. (#199)
- `ndt apps stop` could say `process group <number>: empty` while a process of the app was still running in
  that group. It happened when the app started another process at the moment it was told to end. `ndt` then
  did not end that process by force after the wait, as it does with others, and the stop failed with `STILL
  RUNNING`. In the same moment a process of the app that only the group shows (no log, port or pidfile names
  it) could be overlooked: the stop could then say that the app was stopped, `ndt down` could pass it, and
  the record of the group could be removed. `ndt` now asks the system whether anybody is in the group before
  it calls it empty, and looks again when somebody is. If, at the end, somebody is there and it cannot find
  out which process that is, `ndt apps stop` says that the group is not empty and how to look at it, and
  exits 1, and so does `ndt down` for an app that had already ended; for an app it finds running, `ndt down`
  says `could NOT stop <app>` and exits 1. The command that stops the app says and counts this also when no
  file records the group; a later command cannot find that group. `ndt apps orphans` names the group as a
  lookup that could not be made, and exits 2 when it found nothing else. The failed stop was seen in the
  tests on a busy machine, the rest was found by reading the code. None of it was seen on a live fabric, and
  the fix was not run on one either. (#200)
- `ndt down` could end with rc 0 while processes of an app it had tried to stop were still running. When
  processes of an app's group were still there after `ndt` had sent them TERM and then KILL, for example
  processes of another user, `ndt down` printed `could NOT stop <app>`, but once the app itself had ended
  and no file recorded its group, it did not look at that group again and did not count it. It now names
  the group, says that no file records it, and exits 1 when something in it is still running. A later
  `ndt down` or `ndt apps stop` will not find that group, as the message says. Nothing more is signalled
  than before, and `ndt apps stop` still exits 1 in that case, as it did. This was found by reading the code
  and was not seen on a live fabric; the fix was not run on one either. (#201)
- `ndt down` could end with rc 0 while a process of an app that it had found and not stopped was still
  running. When `ndt` found a process because it was writing to the app's log, and by the time the stop came
  to it the process no longer held the log open for writing (it had closed it, or the file had been renamed
  to a name other than the log's own, `.prev` or `.prev2`), `ndt apps stop` said that the process was NOT
  stopped and exited 1. `ndt down` did not count it, and over an app that had already ended it said that it
  had stopped what the app left running. Now `ndt down` names such a process whatever else it finds, with
  how to look at it and stop it, and exits 1 if it is still running when that `ndt down` asks; a later
  `ndt down` or `ndt apps stop` will not find it unless it writes to the app's log again. `ndt down` names
  in the same way a process that an app it found running had started in a group shared with other programs,
  which it already counted without naming. `ndt apps stop` is unchanged. Nothing more is signalled than
  before. This was found by reading the code and was not seen on a live fabric. On a live fabric on
  2026-12-10 (bmv2, `ndt up p4 4`, once), with `te` running and a process of the user's own that held
  `te`'s log open until `te` ended, then closed it and kept running, `ndt down` printed `could NOT stop
  te -- rerun 'ndt apps stop te' to see why` and `pid <pid>, which ndt found as te's, is still running and
  was NOT stopped: ...`, left that process running and exited 1. A process the app started in a group
  shared with other programs was not run on a live fabric. (#202)
- `ndt apps stop` could fail over a process that was on its way out. A process found writing to the app's log
  that, when the stop came to it, no longer held the log open for writing was called NOT stopped at once, and
  the stop exited 1, even when the process ended a moment later; `ndt down` counted it as well while it was
  still running. The stop now waits up to 5 seconds for such a process, as it already did for a process the
  app started in a group shared with other programs. One that ends meanwhile is neither named nor counted, and
  does not make the stop fail; one that writes to the app's log again by then is stopped like any other
  process that writes to it, which can take about 6 seconds more. A stop, or an `ndt down`, that meets such a
  process prints nothing while it waits. This was found by reading the code and was not seen on a live fabric.
  On a live fabric on 2026-12-10 (bmv2, `ndt up p4 4`, once each, before `ndt apps stop` waited for the
  stopped apps' writes on P4), with a process that held `te`'s log open until `te` ended and then closed it:
  when that process ended within the wait, `ndt apps stop te` named nothing and exited 0; when it kept
  running, the stop said `te: pid <pid> was NOT stopped: it was found because it was writing to
  .../app_te.log, and it no longer is`, ended about 5.1 seconds after the process had closed the log, and
  exited 1. A process that writes to the log again during the wait was not run on a live fabric. (#203)

#### P4 proxy

- A protocol or L4 port value its key cannot hold answers `400`, naming the field, instead of
  `500`. (#90)
- A JSON boolean or float in `in_port`, a protocol or a port is a `400`; `true` used to install
  protocol 1, and `80.5` port 80. (#108)
- An `OUTPUT` port that is a boolean, a float, negative, 512 or more, or not a number is a `400`
  `malformed action`, and every `OUTPUT` action of a request is checked. A boolean or float
  `priority` or `dpid` sent straight to the proxy is a `400` naming the field. (#112)
- An action that is not an object, such as the `"OUTPUT:2"` a flow row read back from the kernel
  carries, and an `actions` that is not a list are a `400` `malformed action` on install and
  modify instead of a `500`, and nothing is written; an empty string or object is no longer read
  as an empty action list. (#152)
- A delete the switch answered with an error used to keep the entry's date (the exceptions were a
  route delete answered `NOT_FOUND`, or answered `UNKNOWN` and read back gone), so a rule the delete
  had removed could pass its age to the next rule at that key. The proxy now forgets the date on
  `NOT_FOUND`, and on any other gRPC error reads the entry back: it keeps the date if the entry is
  still there or the read fails (the switch then reads `complete: false`), and forgets it otherwise.
  When no answer came back (`DEADLINE_EXCEEDED`, `UNAVAILABLE`, `CANCELLED`) and the entry is still
  there, the date is kept and the switch reads `complete: false` too, since whether the switch will
  carry the delete out is not known. A table's default entry is not read back and keeps its date. A
  pipeline push that raised used to leave the dates in place although the push may have emptied the
  switch; they are now dropped, also on the old client a failed readopt keeps (there also when the
  new client's push failed before it was sent), unless the switch refused the push with
  `PERMISSION_DENIED` or `UNAUTHENTICATED`, which is taken to mean it touched nothing. `GET
  /p4/rule_clock` answers `complete: false` for the switch after such a push until a push lands, and
  while a refused delete is in doubt. Destination-route writes and the bring-up refill now look up
  the switch's client after taking that route's lock, so one that waited through a readopt goes
  through the new client. What a delete answers is unchanged, but a delete answered with a gRPC
  error other than `NOT_FOUND` now reads the tables before it answers, except on a table's default
  entry. Run on a live fabric on 2026-12-10 (bmv2, `ndt up p4 4`, once) for one case only: a delete
  whose read-back failed. With s1's switch process stopped through the delete of a /24 route, the
  delete answered `502` after about 10 s; once the switch ran again the rule clock read s1
  `complete: false` with the entry still there and its `first_at` kept, and the same delete sent
  again answered `200`, after which s1 read `complete: true` and the entry was gone. The other cases
  of this entry were not run on a live fabric. See the API reference, "When each rule was last
  written". (#207)

#### `ndt up p4 --app` pre-flight

- Pre-flight runs before anything is built and now refuses: a switch port that two links use
  (#62); a `package.json` or runtime-file value of the wrong type, with a row naming the field
  instead of a traceback (#65); a cabled port outside 0 to 510, a cable on the CPU port, and a
  `build/` that does not match the `.p4` where `p4c-bm2-ss` is installed (#113); a program that
  cannot do the `--telemetry` word asked for (#120).

#### Examples

- `energy_saving_sdk.py` catches every SDK error (`ndtwin.NDTwinError`), not only `WriteError`,
  leaves the switch on and exits 1 (3 when another app holds `routing_lock`). (#66)

#### Docs

16. **Document the byte order of `src_ip`/`dst_ip` unambiguously** (`doc/2026-01-02_ndt_api.md`, 3 places).
    The existing note, "in network order", is correct — these fields carry `in_addr::s_addr` — but
    it is easy to misread `16777226` as `1.0.0.10` when it is `10.0.0.1`. The note now says so
    explicitly and gives the conversion. Also enumerates the legal `acquire_lock` types
    (`routing_lock`, `graph_lock`, `power_lock`), which were never documented.

---

## tag v3.1.0
Tagger: nslab RA <nslab@citi.edu.tw>
Date:   Wed Jun 25 17:33:53 2025 +0800

Major update:
- Enhanced get_graph_data with device_name, mac, and IP array
- Fixed Mininet link bandwidth field bug
- Added APIs: inform_switch_entered, modify_device_name
- Fixed flow handling (add-delete-add crash)
- Improved switch status detection via ping
- Updated host<->switch link stats (bandwidth, flow set)
- Prevented path selection with disabled switches
---

## tag v3.2.0
Tagger: nslab RA <nslab@citi.edu.tw>
Date:   Fri Jul 4 09:32:01 2025 +0800

feat: major NDT enhancements

- Use StaticNetworkTopology.json to describe the complete network topology.
  (get_graph_data API now retrieves the full topology instead of detected topology)
- Refactored ControllerAndOtherEventHandler to use async I/O.
- Store link bandwidth usage every 5 minutes for model training.
- Add device_layer and brand_name metadata at each node. (get_graph_data API can retrieve now)
- Change start_time and end_time to first_sampled_time and latest_sampled_time. (get_graph_data API)
---

## tag v4.0.0
Tagger: nslab RA <nslab@citi.edu.tw>
Date:   Tue Jul 15 12:10:51 2025 +0800

Release v4.0.0: major API and functionality updates

- Changed to preinstalled all-destination routing entries for scalability (no packet-in per flow; removed initial routing policy selection)
- Updated disable_switch to recalculate all-destination routes and return differences (see 2026-01-02_ndt_api.md)
- Renamed APIs:
    - get_openflow_flow_table -> get_switch_openflow_table_entries
    - get_flow_table_data -> get_detected_flow_data
- Added ability for modify_device_name results to be written to StaticNetworkTopology.json
- Improved get_detected_flow_data to return correct flow 5-tuple information
- Updated get_graph_data API:
    - Flows in flow_set now inserted when detected via sFlow
    - Flows removed if undetected for more than 15 seconds
---

## tag v4.0.1
Tagger: nslab RA <nslab@citi.edu.tw>
Date:   Tue Jul 22 15:55:52 2025 +0800

v4.0.1 major changes:

- Add SimulationRequestManager Module to relay messages between application and simulation server
- Add ApplicationManager Module to handle application registration and setup NFS
- Fix Bugs (like weird doubling topology after 5000s)
- Move HttpSessions function from .hpp to .cpp
- API changes: add /app_register (see 2026-01-02_ndt_api.md)
- Optimize mutex locks and request sending method

---

## tag v4.1.0
Tagger: nslab RA <nslab@citi.edu.tw>
Date:   Fri Jul 25 11:54:28 2025 +0800

v4.1.0 major changes:

- Change API parameter names ('src_port', 'dst_port', or 'port'), when they don’t denote the flow 5‑tuple ports, to 'interface' for clarity.
- Add 'received_a_simulation_case' and 'simulation_completed' APIs for applications to communicate with the simulation server.
- Fix the 'setPowerStateMininet' bug.
- Add the 'findVertexByMininetBridgeName' function for the intent‑to‑tasks translator module.
- received_a_simulation_case API can get response from simulation server.
- Change NFS server folder authority after application registration.
---

## tag v4.1.1
Tagger: nslab RA <nslab@citi.edu.tw>
Date:   Tue Aug 12 14:43:11 2025 +0800

v4.1.1 major changes:

- Add 'GET /ndt/get_nickname' to retrieve a device's alias by DPID, MAC, or name.
- Add 'POST /ndt/modify_nickname' to update a device's alias.
- Add 'GET /ndt/get_temperature' for polling switch operating temperatures.
- Add 'GET /ndt/get_path_switch_count' to calculate the number of switches between two IP addresses.
- Change to larger topology (10 switches).
---

## tag v4.2.0
Tagger: nslab RA <nslab@citi.edu.tw>
Date:   Mon Aug 25 10:21:01 2025 +0800

Release v4.2.0

1.tag v4.2.0
Tagger: nslab RA <nslab@citi.edu.tw>
Date:   Mon Aug 25 10:21:01 2025 +0800

Release v4.2.0

1. Reparse sFlow datagram for HPE 5520 switch and consider both ingress and egress sampling when calculating average sFlow sending rate.

2. In get_detected_flow_data API, change 'first_sampled_time_ms' and 'latest_sampled_time_ms' to 'first_sampled_time' and 'latest_sampled_time', and return time string.

3. Check whether there are remaining NFS folders for applications.

4. Address CORS issue.

5. Add a new API, install_flow_entries_modify_flow_entries_and_delete_flow_entries, to install/modify/delete flow entries at once (see 2026-01-02_ndt_api.md).
---


## tag v4.3.0

Tagger: nslab RA [nslab@citi.edu.tw](mailto:nslab@citi.edu.tw)
Date:   Thu Aug 28 10:21:01 2025 +0800

Release v4.3.0



1. Add new APIs for OpenFlow **group entries**:

   * **POST `/ndt/install_group_entry`**: Install a new OpenFlow group entry in a switch.
   * **POST `/ndt/delete_group_entry`**: Delete a group entry from a switch.
   * **POST `/ndt/modify_group_entry`**: Modify an existing group entry in a switch.

2. Add new APIs for OpenFlow **meter entries**:

   * **POST `/ndt/install_meter_entry`**: Install a new meter entry in a switch.
   * **POST `/ndt/delete_meter_entry`**: Delete a meter entry from a switch.
   * **POST `/ndt/modify_meter_entry`**: Modify an existing meter entry in a switch.

3. Add **GET `/ndt/get_openflow_capacity`** to retrieve supported OpenFlow capabilities (groups, meters, tables, etc.) from switches.

4. Add **GET `/ndt/historical_logging`** with query parameter `state=enable|disable` to enable or disable historical data logging.

5. Update **GET `/ndt/get_path_switch_count`**. If omitted source and destination IPs, all paths counts will be returned.

6. Fix `get_openflow_capacity` API output.

7. Fix `PurgeIdleFlows`, `flow set`, `flow sending rate` bug.

8. ICMP parsing. For ICMP flows, the 5-tuple reuses the "port" fields: src_port -> ICMP type, dst_port -> ICMP code. For non-ICMP flows, src_port/dst_port keep their usual meaning. (see 2026-01-02_ndt_api.md)
---
