# Energy saving on a P4 fabric, through the kernel's API

[Co-developed with claude code -- Adam]

A small app that turns off one switch when the network is quiet, and turns it back on when the
traffic returns. It uses only the NDTwin
kernel's HTTP API on port 8000 and the Python standard library. It is written twice, with the same
policy, options and exit codes, and the same rule for a write that may have landed (it is sent
once, and the switch stays on):

| file | what it is |
|---|---|
| `energy_saving.py` | does its own HTTP, error handling, address decoding and table read-back |
| `energy_saving_sdk.py` | the same app on the `ndtwin` Python SDK (`sdk/python`) |
| `route_walk.py` | follows each pair of hosts through the planned tables; both apps use it |

The SDK version is shorter because the SDK does the plumbing; what is left in it is the policy, a
shortest-path helper and the route check of `route_walk.py`. Compare the two files to see what the
SDK takes over.

Before it writes anything, each app follows every pair of hosts of the switches that are on and
reachable, also a host behind a link that is down for now, through the tables as they will be
after its rewrites. (A switch with hosts that is off or unreachable has no table to follow; the app
says so, and does not check its hosts' routes.) On a fabric where a route reaches the switch
through another switch, moving only the entries next to it can send packets in a loop; the app
then leaves that switch on and tries the next one. The check is conservative: a packet that only
the default entry would take (even one whose action forwards), or only an lpm entry that matches
any address, counts as dropped, so a fabric that relies on either keeps every switch on.

The check follows ports, not MAC addresses. A rewritten entry takes the next hop's MAC address
from another entry of the switch that uses the new port. When none gives one, the entry keeps the
address it had and the output says so (`dstAddr unchanged`): packets then go to the new next hop
carrying the address of the old one, the switch being turned off. That is harmless on the
tutorials' pipelines, which forward on the IPv4 address alone, but wrong on a pipeline that checks
the destination MAC address (a router-MAC table, say) or with an Ethernet switch between the P4
switches: there the packets are dropped and the route check cannot see it. Read the `--dry-run`
output first, and do not run the app on such a pipeline when a line says `dstAddr unchanged`.

The app also leaves on every switch that has a host, even behind a link that is down; those are
not printed. Every switch it rejects before choosing one is printed with the reason ("s3 stays
on: ..."), including one whose links have no telemetry (see below).

The one difference in behaviour is the retry: the SDK also sends again a request that could not
connect to the kernel and a read whose connection broke; `energy_saving.py` repeats a request
only after a 502, 503 or 504 answer, and only where repeating it cannot write twice.

## Run it

Before the app can turn anything off, **traffic has to pass through every switch**. The app reads
each link's `telemetry_status` in `GET /ndt/get_graph_data`, and keeps on any switch with a link
to another switch that reads neither `live` nor `idle`:

- `silent`: the switch's sFlow agent has sent no sample within the kernel's window. On bmv2 a
  switch that no packet has reached lately reads like this.
- `unknown`: the kernel has never had a sample from it.

Such a link reads 0 %, but that is no measurement, so the app cannot tell a quiet link from one it
knows nothing about, and it keeps the switch on by design. On a fabric nobody has sent traffic
through yet every link reads like that, and the app does nothing and says why, for example:

```text
s3 stays on: no telemetry on s1->s3 silent, s2->s3 silent, s3->s1 silent, s3->s2 silent
s4 stays on: no telemetry on s1->s4 silent, s2->s4 silent, s4->s1 silent, s4->s2 silent
no switch can be turned off; s3, s4 stayed on only because their links have no telemetry samples: send traffic through every switch, then run again
```

On the `basic` pod topology, steady pings from h1 to h3 and to h4, and from h3 and h4 to h1, go
over both spines. The pings may keep running while the app runs: they are far below its limits on
link usage.

An edge leaves `silent` when the switch it leads to samples a packet, and reads `silent` again once
that switch has sampled none for 5 s (the kernel's window). A switch samples each packet it
receives with a chance of 1 in 256, but with link telemetry, which `ndt up p4 --app` uses for this
package by default, NDTwin follows a flow from its first sample on and samples it several times a
second on every link it crosses
([P4 application guide, section 6](../../doc/2026-10-31_p4-app-guide.md#6-who-programs-the-switches-and-telemetry)).
So a few seconds after the pings below start, the edges between the switches they cross stay `live`
or `idle`: read every 0.5 s from 10 s to 44 s after the start, none was `silent` in either of two
measured runs (2026-12-28). Traffic that is not followed (that section lists it) is sampled 1 in 256
only, and under light steady traffic of that kind an edge goes back and forth between `silent` and
`live` or `idle`. The pings below did that before NDTwin followed flows: in a measured minute
(2026-11-13) the two edges that lead to s4 (s1->s4 and s2->s4; the pings bring s4 about 97 packets a
second) read `silent` about one read in five.

The app keeps a switch whose edges read `silent` on, and says so. If a run names no switch because a
link reads neither `live` nor `idle` (in the first seconds of the pings, or with traffic that is not
followed), run step 2 again, a few seconds apart and while the pings last (each run reads the links
afresh, and one that names no switch writes nothing), until it names one. In
`GET /ndt/get_graph_data`, each switch-to-switch edge's `agent_last_sample_age_seconds` is how many
seconds ago the switch it leads to last sampled a packet (`-1` for never).

1. Finish the tutorials' `basic` exercise (its `solution/basic.p4` is a finished one), build it
   and bring it up. To use the finished one, copy it over the exercise's own file first:

   ```bash
   cp ~/tutorials/exercises/basic/solution/basic.p4 ~/tutorials/exercises/basic/basic.p4
   make -C ~/tutorials/exercises/basic build
   ndt up p4 --app ~/tutorials/exercises/basic
   ```

   Then start the pings, a minute of them at about fifty a second, in the background:

   ```bash
   ndt ping h1:h3,h1:h4,h3:h1,h4:h1 --for 60s --interval 0.02
   ```

   `ndt ping` needs no `mininet>` prompt and no grant beyond the user guide's helper grant, so the
   topology's pane can hold NTG's prompt as NTG ships (the user guide's section 4.12,
   `doc/2026-11-05_user-guide.md`, says what it does). It takes each host's address from the
   model `ndt up` recorded and returns at once. At a `mininet>` prompt (`ndt ntg cli` before the
   bring-up, user guide 4.7) you can type the same pings instead, for example
   `sudo ndtwin-lab topo-cmd 'h1 ping -c 3000 -i 0.02 h3 > /tmp/h1-h3.txt 2>&1 &'`.

2. Start the app about 10 s after the pings (no earlier start was measured), while they last. See
   what it would do, then do it. The real run reads the links again, so it can choose differently
   from the dry run before it:

   ```bash
   python3 examples/p4_energy_saving/energy_saving.py --dry-run
   python3 examples/p4_energy_saving/energy_saving.py
   ```

   The SDK version takes the same options. `ndt python` runs it with this checkout's SDK
   (`sdk/python`) on Python's path, so nothing needs installing (Python 3.10 or newer, no other
   package):

   ```bash
   ndt python examples/p4_energy_saving/energy_saving_sdk.py --dry-run
   ndt python examples/p4_energy_saving/energy_saving_sdk.py
   ```

   To install the SDK instead, for an editor or a debugger, follow `sdk/python/README.md`.

3. When the minute is over, read each stream's loss:

   ```bash
   ndt ping wait
   ```

   It waits for the pings to end and prints one line per stream: ping's own summary
   (`3000 sent  3000 received  0% packet loss`), or `NOT MEASURED` with the reason when a stream
   left no summary (a missing grant, an older helper, a stream that `ndt down` killed). It exits 0
   when every stream lost nothing, 1 when one lost packets, and 4 when one was not measured.

**Did it act?** The exit status of a one-shot run does not tell a run that turned a switch off from
one that did nothing: both exit 0. Read the last lines, which both apps print alike. A run turns a
switch off only when the average link usage is at or below `--max-avg-usage` and a switch with no
host passes every check above (its switch links `live` or `idle` and none above `--max-link-util`,
every host still reaching every other without it, every route holding after the rewrites); with
`--every`, also only when no power-on was sent or tried in the last `--stay-on` seconds. Then it
prints `turning off s<N> (<W> W)`, one line per rewritten entry, and last
`s<N> (<address>) power state ...` with the state it read back, which is off. With `--dry-run` it
prints the same `turning off` and rewrite lines, then `dry run`, and exits 0 without writing or
powering off anything. A one-shot run that turned nothing off ends with `no switch can be turned off`
(after an `s<N> stays on: ...` line for each switch it rejected) or `average link usage <x> is above
<limit>`, and exits 0. A failure exits 1 and ends with `error: ...` or with the step that did not
take, for example `write failed ...`, `power-off of s<N> ... may have taken effect ...`, or (only
`energy_saving.py`) a `power state` line whose state is not off. One failure comes after the switch
is off: when releasing `routing_lock` fails, the run prints the `power state` line (off), then
`error: ...`, and exits 1 with the switch off. Exit 3 means another app holds `routing_lock`.

On `basic`'s pod topology (h1 and h2 on s1, h3 and h4 on s2, s3 and s4 each joined to s1 and s2)
it usually picks s4 (the kernel's power figure for it is higher: 74.0 W against 49.1 W, synthetic
and fixed per switch under Mininet, in the fake kernel and in a live one), and picks s3 when s4's
own links read `silent` at that moment, saying so on a `s4 stays on` line. For s4 it moves s1's
route to h4 and s2's route to h2 onto s3, reads both tables back, and powers s4 off; for s3 it
moves s1's route to h3 and s2's route to h1 onto s4. On 2026-11-13, with `energy_saving_sdk.py` and
pings at the rate of step 1, it powered a switch off in 20 of 20 runs: s4 in 14 and s3 in 6. In 5
of those 6 it said s4 stays on, its links reading `silent`; in the other one, started about 8 s
after s4 had been powered back on, it gave no reason. That was before NDTwin followed flows (see
above). On 2026-12-28, with flows followed, it powered s4 off in 6 of 6 runs, each on a fresh fabric,
and no ping was lost. s4 is still not certain. `energy_saving.py` was not run in those measurements.

On 2026-10-31 an earlier version of both apps did that for s4 on a bmv2 1.15.5 fabric of that
exercise, with pings through every switch, without losing a ping; the tests show the same against a
fake kernel built from a recorded reply of that topology. On 2026-11-13 `energy_saving_sdk.py`
powered a switch off 29 times on that fabric (9 under pings at five a second, 20 at fifty a second)
with no ping lost; a control that powered s4 off without moving any route first, at fifty a
second, lost 568 pings on each of the two streams that cross s4.

Powering a bmv2 switch off or on needs the root helper `/usr/local/sbin/ndtwin-p4-power` and a
sudo grant for it (`doc/2026-01-02_ndt_api.md` §8). The installer of the user guide's section 3.1,
`sudo tools/test_workflow/ndtwin-lab-install`, installs both when the bmv2 binary the fabric runs is
there; the install command and the grant line by hand are under "P4 power control" in section 3.2
(`doc/2026-11-05_user-guide.md`). Without them the power-off
answers `500` and the app says the power-off may have taken effect, since the same `500` also
comes back when the helper signalled the switch and it had not stopped 10 s later; the routes it
moved still work, because the other spine carries them. To see which it was, read the line above
the kernel's `command failed` line in `.test_run/logs/kernel.log`: `sudo: ...: command not found`
means the helper is not installed, `sudo: a password is required` means the grant is missing, and
a line starting `ndtwin-p4-power:` is the helper's own reason.

## Stopping it, and `ndt down`

An app you start by hand is not one of the apps `ndt` starts, and `ndt down` does not stop it. A
run with `--every N` keeps going across `ndt down` and `ndt up`, remembers only the old fabric,
and acts on the next one. `ndt apps orphans` reports it as `hand-run: pid <pid>` and says
`NOT CLEAN`; `ndt status` lists it in a `hand-run` row; `ndt down` and `ndt up` print the same
pid as a warning. Stop it yourself:
`kill <pid>`, or Ctrl-C in the terminal it runs in, before you rebuild the fabric.

**Running it again.** A run that turned a switch off leaves it off and the routes it moved where it
moved them; the next run starts from there. To start again from the fabric as the bring-up made it,
read the pings first (`ndt ping wait`: a stream that `ndt down` ends is reported `NOT MEASURED`),
stop an app you started with `--every`, then take the fabric down and bring it up again:

```bash
ndt down
ndt up p4 --app ~/tutorials/exercises/basic
```

`ndt down` works with the switch still off, and the bring-up starts every switch with the package's
own entries. Then go on from the pings of step 1.

## Options

| option | default | meaning |
|---|---|---|
| `--kernel` | `http://localhost:8000` | the kernel |
| `--table`, `--match-field` | `MyIngress.ipv4_lpm`, `hdr.ipv4.dstAddr` | your forwarding table and its destination field |
| `--port-param`, `--mac-param` | `port`, `dstAddr` | the action parameters that hold the egress port and the next hop's MAC (`''` if none) |
| `--max-avg-usage` | `0.4` | do nothing above this average link usage (a 0..1 fraction, §24) |
| `--max-link-util` | `40` | never turn off a switch with a link above this utilisation (percent, §3) |
| `--lock-ttl` | `60` | seconds the `routing_lock` is taken or renewed for |
| `--settle` | `1` | seconds between rewriting the routes and the power-off |
| `--every` | `0` | repeat every N seconds; 0 runs once. Less than 15 s is refused (see "Closed-loop apps" in the API document) |
| `--wake-factor` | `2` | wake a switch turned off above this times `--max-avg-usage` (above 1) |
| `--wake-after` | `3` | passes in a row above the wake level before a wake |
| `--stay-on` | `300` | seconds after a power-on is sent or tried during which the app turns nothing off |
| `--dry-run` | | read and plan, write nothing |

Exit status: 0 done or nothing to do, 1 an error or a step that did not take, 2 an option it refuses
(for example `--every` below 15 or `--wake-factor` of 1 or less), 3 another app holds `routing_lock`.

## Waking the switch when the traffic returns

Run with `--every N` and the app remembers, in memory, the switches it turned off, in order, and
the routes it moved. If the app stops, nothing remembers them: a switch it turned off stays off
until someone powers it on. After `--wake-after` passes in a row (3 by default) with the average
link usage above `--wake-factor` (2 by default) times `--max-avg-usage`, a pass does not look for
another switch to turn off; it takes the switch it turned off last and

1. renews the lock, powers that switch on (§8) and reads its state back; a `500`, or a state
   that is not `on`, stops the pass;
2. reads the switch's forwarding table: a power-on starts the switch's bmv2 again and pushes its
   pipeline afresh, which empties its tables, and on a fabric brought up with `--app` the
   package's entries go back on (see "Powering a switch back on" in `sdk/python/README.md` for
   what else does and does not). It checks that the table is not empty, then reads the tables of
   the switches that are on and follows every pair of hosts through them as they will be with
   the routes moved back (`route_walk.py`, over the links as they were when the switch was turned
   off). An empty table, or a packet that would be dropped or loop, leaves the routes where they
   are and the switch on, still listed as one to wake;
3. renews the lock again and writes back the entries it had rewritten, as they were, and reads
   the tables back.

A failure before the writes leaves the routes around the switch, which keep working; a failed write
can leave some of them back on it, and a later wake of that switch writes them all again. The reason
line names the step that stopped. A switch whose wake fails goes to the back of the line, so the
next wake tries the one turned off before it; the links each switch remembers learn the ports of
every switch woken since, and a route may then come back onto a different switch than the one it
started on (every route is still checked first). A switch that is no longer in the topology is
forgotten, and its routes stay where they were moved. With two switches asleep, a wake takes the one
turned off last, and the next wake, after another `--wake-after` busy passes, the other: the switch
still off has no table to read, so a route that would need it reads as broken and the wake stops
there. For `--stay-on` seconds (300 by default) after a power-on is sent or tried, the app turns
nothing off, so a power-on that fails, and may still have taken effect, holds too.

Why these three: the kernel's average counts only the links that carry a reading (KNOWN-ISSUES
F-17), so it moves with the switches that are on, and it is noisy. On a bmv2 fabric one steady 52
Mbit/s flow read, at 2 s intervals, from 0.0290 to 0.0749 with one switch off (2.6 times from lowest
to highest) and from 0.0165 to 0.0681 with every switch on (4.1 times; 2026-11-11 UTC); in another
run of the same flow, with one switch off, from 0.0243 to 0.0707 (2.9 times). A wake level only
twice the limit is therefore not enough on its own to keep a switch from being turned off and on by
turns, when the limit sits inside such a range; and one reading 2 s after a power-on fell to 0.0021,
a quiet network's. Several passes in a row above the wake level filter single high readings, and
`--stay-on` bounds what is left: **no power-off comes less than `--stay-on` seconds after a power-on
is sent or tried, whatever the readings**, so the app turns switches off and on by turns at most
once per `--stay-on` seconds, across the whole fabric, and it cannot tell noise from a real change.
Pick the limit and the factor from your own fabric's readings: each pass prints the average it read,
and while a switch is asleep the reason line says what a wake needs.

With `--max-avg-usage 0.015` (wake level 0.03) on that fabric, the app turned a spine off on a quiet
network; once the flow started, the busy passes went 0, 1, 0, 1, 2, 3 and the sixth pass woke the
spine (the power-on took 1.24 s), checked the routes and moved two back; the 16 passes under load
after it turned nothing off, and four ping streams lost no packet (2026-11-11 UTC). A single hot
link is not a trigger: the switch it would wake may not relieve that link, and a later pass would
find that switch quiet and turn it off again (seen on that fabric, 16 s after a wake on a hot link).
A one-shot run (`--every 0`) knows of no switch it turned off, so it never powers one on. With
`--dry-run` it says what it would do.

The tests run against a fake kernel:
`tests/python/test_p4_energy_saving_example.py` for `energy_saving.py` and
`tests/python/test_p4_energy_saving_sdk_example.py` for `energy_saving_sdk.py`; the SDK's own tests
are `tests/python/test_ndtwin_sdk.py`.
