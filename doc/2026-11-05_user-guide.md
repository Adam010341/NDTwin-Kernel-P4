# NDTwin user guide

NDTwin is a digital twin of a network: a kernel that watches a live (or emulated) network through a
controller or a P4 proxy, keeps a model of its topology, links and flows, and serves it over a
REST API for applications. This guide is for someone who wants to run an emulated lab on one
machine: build the kernel, install what the lab needs, bring a fabric up, check it, run
applications against it and take it down again.

## 1. Where things are documented

| You want | Read |
|---|---|
| Build the kernel | section 2 of this guide; the NDTwin website, <https://ndtwin.org/>, has a fuller tutorial |
| Install and run a lab (this guide) | this file |
| The REST API the kernel serves on port 8000 | [2026-01-02_ndt_api.md](2026-01-02_ndt_api.md) |
| Run your own P4 program in the lab | [2026-10-31_p4-app-guide.md](2026-10-31_p4-app-guide.md) |
| Drive the kernel from Python | [sdk/python/README.md](../sdk/python/README.md) |
| A known defect (they are cited by entry ID, for example `B-9`) | [KNOWN-ISSUES.md](KNOWN-ISSUES.md) lists the open ones; a message may also name the code of a fixed one, which [FIXED-ISSUES.md](FIXED-ISSUES.md) explains |
| OpenFlow request examples | the two cookbooks in this directory; their first lines say they are unverified |

The lab is driven by one command, `tools/test_workflow/ndt` (written `ndt` below). Run it from the
root of the checkout as `tools/test_workflow/ndt`, or link it onto your `PATH` once (`~/.local/bin`
must be on your `PATH`): `mkdir -p ~/.local/bin && ln -s "$PWD/tools/test_workflow/ndt" ~/.local/bin/ndt`.
Its claim, records and logs go under `.test_run/` in the checkout. It also writes three one-line files in `p4_proxy/mininet/` (`host_count_override`,
`app_package_override`, `telemetry_override`) and, for `ndt ntg`, the mode line of NTG's hosts file.

## 2. Install and build

1. Get the kernel, build it and run its unit tests. It needs a C++23 compiler, CMake 3.16 or
   newer (3.20 or newer for the `ctest --test-dir` line below), Boost 1.83 or newer (`system` and
   `url`), OpenSSL and libssh; `nlohmann/json` and
   `spdlog` come with the repository, under `libs/`. The kernel also runs the `curl` command
   whenever it talks to the controller and the P4 proxy, so `curl` is needed to run it and by some of
   its unit tests. On Ubuntu 24.04, the system CI builds on, the first two lines below install
   these, with `git` and `make`:

   ```bash
   sudo apt-get update
   sudo apt-get install git make g++ cmake ninja-build libboost-system-dev libboost-url-dev libssl-dev libssh-dev curl
   git clone https://github.com/ndtwin-lab/NDTwin-Kernel-P4
   cd NDTwin-Kernel-P4
   cmake -S . -B build -DCMAKE_BUILD_TYPE=Release
   cmake --build build
   ctest --test-dir build --output-on-failure
   ```

   Every later command of this guide, apart from the bmv2 build under "Building bmv2 for
   realistic throughput", runs at the root of this checkout. `ndt` refuses to bring a
   lab up without `build/bin/ndtwin_kernel`, so keep the build in `build/` as above. Add `-j <n>`
   to `cmake --build` to compile `n` files at once (CI uses `-j"$(nproc)"`).

   The configure step downloads googletest, which the unit tests use (`FetchContent` in
   `CMakeLists.txt`, pinned to one commit). On a machine without network access, run
   `tools/ci/fetch_googletest.sh <dir>` on one that has it (the script downloads with `curl`): it
   unpacks that commit under `<dir>` and prints the directory. Copy that directory to the machine
   without network access and add
   `-DFETCHCONTENT_SOURCE_DIR_GOOGLETEST=<that directory> -DFETCHCONTENT_FULLY_DISCONNECTED=ON`
   to the configure line.

   The first configure copies `setting/AppConfig.hpp.example` to `setting/AppConfig.hpp`. A lab
   run with `ndt` needs no edit there: `ndt` gives the kernel its topology file on the command
   line, and the default controller and proxy addresses are this machine's (`localhost`). Edit
   it, and build again, only to change the defaults compiled into the kernel: the topology file it reads when you
   start it by hand without `--topology`, or a controller or P4 proxy on another machine.

   The NDTwin website, <https://ndtwin.org/>, has a fuller tutorial.
2. Install the software the fabric runs on. The installation and user manuals at
   <https://ndtwin.org/> list it; in short:
   - for both planes: `tmux`, Mininet (`mn`), `python3`;
   - for the OVS plane: Open vSwitch and Ryu in its own Python environment;
   - for the P4 plane: bmv2 (`simple_switch_grpc`), the P4 compiler `p4c-bm2-ss`, and the proxy's
     Python environment (below). Edit the last line of `p4_proxy/mininet/bmv2_binary_override`, the
     only one that is not a comment, to the absolute path of your `simple_switch_grpc`; the line in
     the repository names
     `/usr/local/bmv2-fast/bin/simple_switch_grpc`, and `ndt up p4` fails at `[1/3]` and rolls
     back unless that path, or the one you write in its place, is an executable; the topology says
     `bmv2 binary override names no executable` (see "Building bmv2 for realistic
     throughput" below);
   - for the P4 application guide and the example in `examples/p4_energy_saving/`: a checkout of
     [p4lang/tutorials](https://github.com/p4lang/tutorials), whose exercises are built with
     `make build`. The examples use it at `~/tutorials`:
     `git clone https://github.com/p4lang/tutorials ~/tutorials`.
     `ndt` has no setting for where it is: you name an exercise directory on the command line
     (`ndt up p4 --app ~/tutorials/exercises/basic`). The `basic` examples in these documents were
     run with its commit `c80d83e9`; `git -C ~/tutorials checkout c80d83e9` gives you the same
     one;
   - for the P4 plane (its topology does not start without it), `ndt ntg` and the NTG prompt: a
     checkout of Network-Traffic-Generator (NTG), for example in your home directory, where the
     example of 3.3 names it:
     `git clone https://github.com/ndtwin-lab/Network-Traffic-Generator.git ~/Network-Traffic-Generator`.
   Where each lives is declared once in `tools/test_workflow/components.env`; set the variable in
   your environment before running `ndt` to override a default (for example `RYU_MANAGER`, the
   `ryu-manager` that `ndt up ovs` starts, or `CONDA_ROOT`, from which the Ryu and app defaults are
   built). The interpreter that runs the topology is not one of them: it is `NTG_PY` in
   `/etc/ndtwin-lab.conf` (3.3); `components.env` also declares an `NTG_PY`, which `ndt apps` uses
   for the network state recorder, and exporting it does not change the topology's interpreter. The
   sibling applications used by `ndt apps` are looked up next to the kernel checkout.
3. The P4 plane also needs the proxy's Python environment and a compiled pipeline:

   ```bash
   python3 -m venv p4_proxy/venv
   p4_proxy/venv/bin/pip install -r p4_proxy/requirements.txt
   p4_proxy/venv/bin/python p4_proxy/regen_p4runtime_pb2.py
   (cd p4_proxy/p4_src && mkdir -p build && p4c-bm2-ss --arch v1model \
       -o build/ndtwin_switch.json --p4runtime-files build/ndtwin_switch.p4info.txt ndtwin_switch.p4)
   ```

   Without them `ndt up p4` stops at its pre-flight with `proxy venv missing: p4_proxy/venv/bin/python`
   or `P4 pipeline not compiled: p4_proxy/p4_src/build/ndtwin_switch.json`. Always give
   `--p4runtime-files` that exact path: without it `p4c` writes a differently named p4info, and a second,
   stale p4info in `build/` is a hazard (the proxy loads it if pointed at it, and constructs missing from
   it fail silently).
   After you recompile, take the fabric down and bring it up again; a running switch keeps the old
   pipeline. The parentheses around the last command keep its `cd` inside them, so the shell stays
   at the root of the checkout, where every later command of this guide runs (apart from the bmv2 build under
   "Building bmv2 for realistic throughput").

   The third command also writes the `p4.tmp` module that the P4 tutorials' controllers import, so
   that the same venv can run one (run on a live fabric on 2026-12-18; the P4 application guide,
   section 6). A venv you built from `p4_proxy/requirements.txt` (protobuf 5.x) before the script
   wrote `p4.tmp` needs the third command once more, with no `pip`; a venv that still has protobuf 3.x
   must be rebuilt first (`p4_proxy/requirements.txt`, "UPGRADING AN EXISTING VENV"), and on it the
   script writes nothing. On a protobuf 5.x venv the script's last line ends `and p4.tmp.` when `p4.tmp`
   is there, and it prints `replaced p4/tmp/p4config_pb2.py` on the run that adds it.
4. NTG's Python environment. The helper runs every topology script with the interpreter its
   `NTG_PY` names (3.3), and the P4 topology hands the fabric to NTG in that same process, so that
   interpreter needs NTG's packages. Use Python 3.10 or newer: CI compiles this repository's Python
   files, the topology scripts among them, with 3.10, and nothing older is checked. This repository
   has no pin list for them; NTG's own installation guide (`installation_guide/README.md` in the NTG
   checkout) lists `loguru`, `prompt_toolkit`, `nornir`, `nornir-utils`, `pyyaml`, `numpy`,
   `pandas`, `paramiko`, `requests` and `pydantic`. Mininet comes from the system: the topology
   scripts add `/usr/lib/python3/dist-packages` to their path.
   For example, in a virtual environment of the system Python:

   ```bash
   python3 -m venv ~/ntg-venv
   ~/ntg-venv/bin/pip install loguru prompt_toolkit nornir nornir-utils pyyaml numpy pandas \
       paramiko requests pydantic
   ```

   Then name `/home/<user>/ntg-venv/bin/python` as `NTG_PY` in `/etc/ndtwin-lab.conf` (3.3). An
   interpreter without `nornir` stops the P4 bring-up with `this interpreter has no 'nornir'`.

Then run the installer of 3.1 before the first `ndt up`: one command installs the helper (3.1), its
sudo grants (3.2) and the config file naming this checkout (3.3). Without 3.3 it refuses on both
planes; without the helper or its grant, `ndt up p4` refuses and `ndt up ovs` fails at `[2/4]`. What
the `ovs-vsctl` grant guards is in the table of 3.2.

### Building bmv2 for realistic throughput

The `simple_switch_grpc` that common install scripts produce is a debug build (`-O0`, every logging
macro and the event logger on). Every table lookup formats a log message that is thrown away, and
runtime options such as `--log-level off` do not remove that cost, because the arguments are
evaluated before the level is checked. The ceiling is set in packets per second, not bandwidth:
about 3.6 kpps for 64-byte and 1400-byte packets alike (roughly 40 Mbps of UDP, 24 Mbps of TCP). A
percentage-based decision on top of it, such as a 70 % congestion threshold on links declared as
1 Gbps, can never trigger. Dropped packets are lost inside the first switch process, so the
interface counters of the veth pairs do not show them.

Build a second copy into its own prefix and keep the stock one:

```bash
./configure --prefix=/usr/local/bmv2-fast --with-pi --with-thrift \
    --disable-logging-macros --disable-elogger \
    'CXXFLAGS=-O3 -g -DNDEBUG -march=native -fno-semantic-interposition' \
    'CFLAGS=-O3 -g -DNDEBUG -march=native'
make -j"$(nproc)" && sudo make install    # do NOT run ldconfig afterwards
```

- Build from a fresh clone: an existing in-tree configuration makes autoconf refuse an out-of-tree
  configure.
- Never run `ldconfig` afterwards. Both builds ship libraries with the same sonames; without
  `LD_LIBRARY_PATH=/usr/local/bmv2-fast/lib` the fast binary silently loads the debug libraries.
  Check `/proc/<pid>/maps` that nothing resolves to the old prefix.
- Re-run your functional tests against the fast binary before trusting a number from it.
- `--disable-elogger` removes the event stream some PTF tooling subscribes to; keep the elogger if
  you need it and drop only the logging macros.

Which binary a lab runs is chosen by the first non-comment line of
`p4_proxy/mininet/bmv2_binary_override`: the absolute path of the `simple_switch_grpc` to start. If
the file is missing, has no such line, or the line is not an absolute path to an executable, the
topology refuses to start rather than pick a binary. When the directory `<binary dir>/../lib` exists, it is set
as `LD_LIBRARY_PATH` for that binary (replacing any value you had). The file in the repository names
`/usr/local/bmv2-fast/bin/simple_switch_grpc`, the prefix used above: if you have not built that copy,
write the path of the binary you have (for example `/usr/local/bin/simple_switch_grpc`, the stock
build) on that line. Otherwise `ndt up p4` fails at `[1/3]` and rolls back, and the topology says
`bmv2 binary override names no executable`.

| Same fabric, same path | debug build | performance build |
|---|---|---|
| UDP delivered ceiling (1400 B) | about 40 Mbps | about 460-530 Mbps |
| TCP goodput | about 24 Mbps | about 431 Mbps |
| 64-byte packets delivered | about 3.6 kpps | about 50.8 kpps |
| Idle round trip over 3 hops | about 9 ms | about 2.8 ms |

These come from one 14-core machine; measure your own fabric before relying on them.

## 3. Lab setup

### 3.1 The helper and what it may do as root

Starting Mininet and bmv2 needs root. `ndt` does not run as root; it calls one root-owned script,
`/usr/local/sbin/ndtwin-lab`, through `sudo -n`, and that script accepts a fixed list of verbs
(`topo-start`, `ovs-topo-start`, `ovs-topo-4host`, `topo-cmd`, `topo-out`, `topo-stop`, `cleanup`,
`energy-start`, `energy-stop`, `energy-out`, `sim-start`, `sim-stop`, `sim-out`, `heartbeat`,
`host-ping`, `status`, `config`; `topo-cmd` and `topo-out` are the way into the topology pane without
root, 4.7). `host-ping <host> <ipv4> <count> <interval>` runs one ping inside a Mininet host: the
helper checks every argument, finds the host's shell itself and enters it only if root started it
(every uid 0, the machine's user namespace, a network namespace of its own). It joins that network
namespace and nothing else of the host (not its mount namespace, no `mnexec`), so it needs no
`mnexec` grant; one call is at most 600 s of ping. Install it from the checkout, once, and again after you update the checkout:

```bash
sudo tools/test_workflow/ndtwin-lab-install
```

That one command installs the helper as `/usr/local/sbin/ndtwin-lab`, writes the sudo grants of 3.2
to `/etc/sudoers.d/ndtwin-lab` for the account that ran `sudo` (`--user <name>` names another), and
writes the config file of 3.3. When the bmv2 binary that `p4_proxy/mininet/bmv2_binary_override`
names is an executable, it also installs the P4 power helper and its grant ("P4 power control" in
3.2); `--no-p4-power` leaves them out, and when the binary is not there yet it says so, with the
path the override names (or that it names none): run it again after you build bmv2 ("Building bmv2
for realistic throughput" above). `--ovs-power` and `--link-faults` add the optional lines of 3.2.
These options are not remembered: each run writes the grants its own options ask for, and names any
optional grant of the earlier file it drops. When the earlier grants file was not written by the
installer, or was written for another account, it says only how many of its rule lines the new file
does not have, and where they are kept. It refuses to start when `visudo -c` finds the sudo
configuration already broken, checks the grants with `visudo -cf` before it installs them, never
edits the file in place, and if `visudo -c` then finds the whole configuration broken it puts the
previous file back, or removes the new one when there was none; if the previous file cannot be put
back, it removes the grants file, says so, and the previous one stays in its keep file. A grants or
config file it replaces is kept beside it as `<file>.keep.1`, `.keep.2`, ... (a copy already kept is
not made twice); it says which. It never overwrites or removes these files. It refuses, before
writing anything, a path that is a symbolic link or not a regular file, and a grant names each
program at the path `type -P` finds on the installer's PATH (the PATH `sudo` gives it, under `sudo`),
as found, when that path is absolute and made only of the characters `A-Z a-z 0-9 . _ + / -`, and
only when root alone can change what it leads to: every directory on the way, the directory of every
symbolic link on the way, and the file are root-owned and not group- or other-writable. Otherwise it
names the path this guide shows, checked the same way, and says why; such a grant lets the plain
`sudo <program>` call through only when that file is the one sudo runs, as the note says. When the
guide's path fails the check too it refuses and writes nothing. It applies the same check to
`/usr/local/sbin`. A directory on the helper's path that group or others can write
(`/usr/local/sbin` itself, or one above it such as `/usr/local`) gets a warning, and the install
goes on: a member of that group (any user, when others can write it) can replace the helper that the
grants run as root, so fix it with `chown root <dir>; chmod go-w <dir>` for the directory the
warning names. A directory on that path owned by an account other than root, or a path that cannot
be read, refuses, and it names which. Run it with `sudo`, so that it looks programs up on the PATH
sudo uses. It warns when `/etc/sudoers` has no `@includedir /etc/sudoers.d` line, without which sudo
does not read the grants. It prints each file with `installed` or `unchanged`, and run again with
nothing changed it changes nothing. Check the result with `sudo ndtwin-lab config` and `ndt status`
(its `sudo grants` row). `tools/test_workflow/ndtwin-lab-install --print-sudoers` prints the grants
it would write, without root; run without `sudo` it looks programs up on your own PATH, so its paths
can differ from what a run under `sudo` writes. `sudo tools/test_workflow/ndtwin-lab-install
--uninstall` removes `/usr/local/sbin/ndtwin-lab`, `/usr/local/sbin/ndtwin-p4-power` and
`/etc/sudoers.d/ndtwin-lab` (it refuses, and removes nothing, when the grants file was not written
by the installer); `--purge` also removes `/etc/ndtwin-lab.conf` when the installer wrote it. It
never removes the `.keep` files and says where they are. A grants or config file whose first line is
the installer's is removed whole, lines added by hand included.

To install the helper alone, by hand:

```bash
sudo install -o root -g root -m 755 tools/test_workflow/ndtwin-lab /usr/local/sbin/ndtwin-lab
```

`ndt` compares the installed copy with the one in the checkout. When they differ it warns
`helper: /usr/local/sbin/ndtwin-lab is sha256 ..., tools/test_workflow/ndtwin-lab is ...` and prints
the install command; `ndt up` and `ndt down` run the installed copy, so a change you pulled does not
run until you reinstall it.

### 3.2 sudo grants

`ndt` calls `sudo -n` (never a password prompt) for two programs, and a missing grant would make
other lines of its output wrong rather than failing loudly, so `ndt status` tests both:

| Program | What happens without it |
|---|---|
| `/usr/local/sbin/ndtwin-lab` | the `ndtwin-lab status` call fails, so `ndt` cannot tell whether a topology session is running: `ndt up p4` stops before it touches the fabric (rc 5), `ndt status` shows the topo session as unknown and lists it under `--check`, and `ndt clean` and `ndt down` say they cannot tell and end non-zero (`ndt down`'s stop and sweep are refused too, and it says they did not run and keeps the `ndt up` record); the forwarding check at the end of `ndt up` and `ndt ping` cannot run either (`forwarding NOT tested`, with the line that grants it) |
| `/usr/bin/ovs-vsctl` | with a topology session present and Open vSwitch running, `ndt up p4` cannot tell whether an OVS fabric is running, so it stops with `cannot tell whether an OVS fabric is running under the topo session` (rc 5, nothing built) rather than risk destroying one, unless the session is a running P4 fabric of the size asked for that was built from the inputs this run would build it from (4.3), which it reuses without asking; with Open vSwitch running and no bmv2 switch up, `ndt status` cannot tell the data plane and its up-target block (once a record exists) shows `cannot tell (ovs-vsctl refused; see the sudo grants block)` |

The kernel itself also runs programs through `sudo`. It starts without a terminal, so sudo cannot ask
for a password, and a missing grant makes the feature below fail:

| Program | The kernel uses it for | Without it |
|---|---|---|
| `/usr/bin/ovs-vsctl` | listing bridges for switch liveness, reading and restoring sFlow records and interface lists, creating and deleting bridges on power control | OVS switch liveness stays frozen at its last known state (the kernel logs `OVS switch liveness is frozen`); sFlow samples cannot be mapped to ports; power control fails |
| `/usr/sbin/ifconfig` (package `net-tools`) | only OVS power control: bringing a switch's ports up on power-on and down on power-off, and re-addressing the sFlow agent | power-on answers HTTP 500 and the switch stays down in the twin; power-off also answers 500, after the bridge has already been deleted |
| `/usr/sbin/tc` | only the link-fault API (`sudo -n tc qdisc show\|add\|del`) | the injection is refused |
| `/usr/local/sbin/ndtwin-p4-power` | only P4 power control: powering a bmv2 switch on or off; install it as "P4 power control" below says | P4 power control fails |

Grant only what you use. The default file below holds the two `ndt` grants. Add the optional lines
that follow it only for the feature they name; they are scoped to what the kernel actually runs, so
do not widen them to the bare programs.

The installer of 3.1 writes this file, with the P4 power line when P4 power control is included and
the OVS power and link-fault lines when asked (`--ovs-power`, `--link-faults`), naming each program
at the path the installer finds it at on the PATH `sudo` gives it, when only root can change that
path, else at the path shown here (3.1). It rewrites `/etc/sudoers.d/ndtwin-lab` whole each time, so put lines of your own in a
file of your own under `/etc/sudoers.d/`, checked the same way. To write the file by hand instead,
write it somewhere safe, let `visudo` check it, and only then install it, so that a typo cannot lock
sudo:

```bash
tmp=$(mktemp)
cat > "$tmp" <<EOF
$USER ALL=(root) NOPASSWD: /usr/local/sbin/ndtwin-lab
$USER ALL=(root) NOPASSWD: /usr/bin/ovs-vsctl
EOF
sudo visudo -cf "$tmp" && sudo install -o root -g root -m 440 "$tmp" /etc/sudoers.d/ndtwin-lab
rm -f "$tmp"
```

The helper grant makes the user root on that machine, whatever the verbs look like. `topo-cmd` types
into the topology pane, and at a `mininet>` prompt (every OVS topology; a P4 one when NTG is set to
`cli`, 4.7) `sh <command>` runs any command as root. `topo-start`, `ovs-topo-start` and
`ovs-topo-4host` run the NTG Python interpreter on topology scripts from trees you can write, as root,
and `energy-start` and `sim-start` run the programs you built in `ENERGY_DIR` and `SIM_DIR`, as root.
`ovs-vsctl` is granted without restriction as well. `mnexec` is not in the default file: `ndt` does not
call it, because the forwarding check and `ndt ping` use the helper's `host-ping` verb. Give these
grants only on a lab machine, to users who may be root there.

Optional lines, added inside the same heredoc (before `EOF`) and checked by the same `visudo -cf`:

```
# OVS power control only (names Mininet interfaces only; sudo 1.9.10 and later also accept an
# anchored ^regex$ in place of these globs, which is tighter)
$USER ALL=(root) NOPASSWD: /usr/sbin/ifconfig s[0-9]*-eth[0-9]* up, /usr/sbin/ifconfig s[0-9]*-eth[0-9]* down, /usr/sbin/ifconfig s[0-9]* * up
# link-fault API only
$USER ALL=(root) NOPASSWD: /usr/sbin/tc qdisc show dev s[0-9]*-eth[0-9]*, /usr/sbin/tc qdisc add dev s[0-9]*-eth[0-9]* root netem *, /usr/sbin/tc qdisc add dev s[0-9]*-eth[0-9]* parent * netem *, /usr/sbin/tc qdisc del dev s[0-9]*-eth[0-9]* root, /usr/sbin/tc qdisc del dev s[0-9]*-eth[0-9]* parent *
# P4 power control only
$USER ALL=(root) NOPASSWD: /usr/local/sbin/ndtwin-p4-power
```

A glob in sudoers also matches spaces, so these lines pin the interface, not the whole command line.
Never grant bare `ifconfig`, bare `tc`, `sed` or `exportfs`: each of them is root on the machine.

P4 power control. Every power-off of a bmv2 switch, and every power-on of one that is off,
through the API (§8 of the [API document](2026-01-02_ndt_api.md)) or the Python client's
`power_off` and `power_on`, makes the kernel run
`sudo -n /usr/local/sbin/ndtwin-p4-power off|on <switch>`. That program is a root-owned
copy of `tools/p4_power_helper.py`. The installer of 3.1 installs it and its grant when the bmv2
binary that `p4_proxy/mininet/bmv2_binary_override` names is an executable (it says which path it
looked at). The installer's P4-power part was run on 2026-12-18 on a VM set up from this guide, with the stock bmv2 at
that override path (once): it installed the program root-owned, mode 755, the same bytes as the checkout's copy, and its
grant; `sudo -n` ran it for the account with no password; with `/usr/local/sbin` group-writable it went on and warned
twice; and on `ndt up p4 4` the Python client's `power_off` and `power_on` of s4 worked through them. Run the installer again after you build bmv2 or change that override, and when
`tools/p4_power_helper.py` changes in a checkout you update. By hand, install it with

```bash
sudo install -o root -g root -m 755 tools/p4_power_helper.py /usr/local/sbin/ndtwin-p4-power
```

and add the `P4 power control only` line above to the rule file, for the account that runs the
kernel (under `ndt up`, you). Never name the file in the checkout in that rule: whoever can edit a
file that sudo runs without a password is root. Without the program or the grant the power
command answers `500` and the switch is not touched; a caller cannot tell that `500` from the one
that comes back when the helper signalled the switch and it had not stopped 10 s later, so read
the state back. The kernel's log (`.test_run/logs/kernel.log` under `ndt`) says which, though not
in its own line: `command failed (exit code 1 (ndtwin-p4-power refused; a sudo password prompt does
this ...))` is the same whatever the cause, so read the line just above it, sudo's or the helper's:
`sudo: /usr/local/sbin/ndtwin-p4-power: command not found` means the program is not installed,
`sudo: a password is required` means the grant is missing, and a line that starts `ndtwin-p4-power:`
is the helper's own reason. OVS switches do not use it; they need the `OVS power control only` line
and `ovs-vsctl`.

Per-app NFS exports. When an application is deployed through the API, the kernel appends a line to
`/etc/exports` and reloads the NFS server, which needs root. A kernel started by `ndt` runs as you, so
it does not create the export: it logs `Per-app export line for <dir> is not active (writing
/etc/exports needs root)` and carries on, and clients can still mount through an export of the parent
directory if root has configured one. Its `sudo exportfs` and `sudo sed` calls exist only to clean up
a line that a root-run kernel left behind. Do not grant either one.

A sudoers rule must name the path the program really has; check it with `command -v ovs-vsctl`
(and `ifconfig`, `tc`, `mnexec` if you use them), remembering that sudo looks programs up in its own
`secure_path`, which can differ from your `PATH`. `ovs-ofctl` is not needed. To read a switch's flow
table without sudo, ask Ryu: `curl localhost:8080/stats/flow/1`.

`ndt status` shows the result in its `sudo grants` row: `all 2 granted`, `refused -- readings below
them are not measurements`, or `could not be tested`. For every refused grant it prints what that
costs and the line to add, indented under the row (the last line names a document where the grant is
also described; the line above it is what you need):

```
                 sudo: ovs-vsctl  REFUSED -- ovs-vsctl list-br
                    without it: ...
                    grant it:   <user> ALL=(root) NOPASSWD: /usr/bin/ovs-vsctl
                    taught in:  ...
```

When both grants are live the row reads `all 2 granted` and the lines of the two grants, the
helper's and `ovs-vsctl`'s, follow it all the same. The helper's line says what that grant amounts
to: `sudo: lab        granted -- root-equivalent: its verbs run the topology scripts and the two apps
as root (user guide 3.2)`. The verbs it means are `topo-start`, `ovs-topo-start` and
`ovs-topo-4host` (the topology scripts), `energy-start` and `sim-start` (the two apps), and
`topo-cmd`, which types into the topology's console, a root shell at a `mininet>` prompt (see the
paragraph after the default file above). When at least one of the two grants is live, `ndt status`
also reads sudo's list of your rules (`sudo -n -l`); if that list holds a rule that runs `mnexec` as
root without a password and names no arguments (the bare line at the end of this section), it adds a
line, `sudo: mnexec     granted with no limit on its arguments:
root-equivalent, and ndt does not need it -- ...`, which says to remove that rule unless you run the
maintainers' tools that need it. That line is yellow on a terminal; through a pipe, or with
`NO_COLOR` set to a non-empty value, it has no colour. Both lines were seen on 2026-12-18 on a VM set
up from this guide, with no fabric up: the helper's line with the grants of this section, and the
`mnexec` line, with no colour through a pipe and yellow on a terminal, once the bare line was added.

With `--check`, a refused or untestable grant counts as a problem; the `mnexec` line does not.
Only the two `ndt` grants are tested; the kernel's own grants are not.

Pings between hosts need no grant beyond the helper's. `ndt ping h1:h3 --for 60s` (4.12) starts them in
the background and reads each stream's loss afterwards, and `ndt ping h1:10.0.0.2 --for 2s --wait` is
one short ping you read at once.

`mnexec` is only for commands you type yourself inside a Mininet host without the Mininet CLI, and it
is not in the default file above. Mininet's host names do not resolve outside its CLI, so give an
address:

```bash
sudo -n mnexec -a <host-pid> ping -c 2 10.0.0.2
```

`<host-pid>` is the pid of the host's shell, the process whose last argument is `mininet:<host>`:

```bash
ps -eo pid=,args= | awk '$NF == "mininet:h1" {print $1; exit}'
```

To grant that, read your sudo's version first with `sudo -V | head -n 1`. From 1.9.10 on, a sudoers
rule may pin the arguments with an anchored `^...$` regular expression; add these two lines to the
rule file (inside the same heredoc, before `EOF`), which allow `ping` with these options and an IPv4
address and no other program:

```
$USER ALL=(root) NOPASSWD: /usr/bin/mnexec ^-a [0-9]+ ping -c [0-9]+ [0-9]+[.][0-9]+[.][0-9]+[.][0-9]+$
$USER ALL=(root) NOPASSWD: /usr/bin/mnexec ^-a [0-9]+ ping -q -c [0-9]+ -i [0-9]+[.][0-9]+ [0-9]+[.][0-9]+[.][0-9]+[.][0-9]+$
```

Even so, the caller picks the pid, and `mnexec -a` also joins that process's mount namespace and root
directory, so on a machine where a user can create a user namespace the user may still be able to make
root run a file of their own as `ping`. Below sudo 1.9.10 add no `mnexec` line at all: it reads `^` and
`$` as ordinary characters, so these lines would never match, and a `*` form is no narrowing, since a
`*` also matches spaces and would allow `-a 1 sh -c id ping -c 2 ...`.

The maintainers' tools that run other commands inside a host (`tools/p4_health/`, `tools/twin_audit/`,
and the `FAULTS_TC` and `FAULTS_KILL` forms in `tools/test_workflow/faults.sh`) need forms these lines
do not cover. For them the line is the bare one, `$USER ALL=(root) NOPASSWD: /usr/bin/mnexec`, and it
is root-equivalent: `mnexec -a <pid> <any command>` runs any command as root. Give it only on a lab
machine, to a user who may be root there. To take it away again, delete that line from the file
under `/etc/sudoers.d/` you added it to, editing the file with `sudo visudo -f <that file>`; `ndt`
does not need it.

### 3.3 The helper's config file `/etc/ndtwin-lab.conf`

This file must exist before the first `ndt up`. The helper has no built-in paths, so `ndt up`
refuses until the file names your checkout (`KERNEL_DIR`), and the topology does not start until it
names NTG's interpreter (`NTG_PY`, both planes) and, for the P4 plane, NTG's checkout (`NTG_DIR`).
The helper reads it as root and uses it only if root owns it; `ndt` reads `KERNEL_DIR` and `NTG_DIR`
from it too, as your user, under the same trust rules, so keep it mode 644.

The installer of 3.1 writes it: `KERNEL_DIR` is the checkout you ran it from, and each other key
comes from its option (`--ntg-py`, `--ntg-dir`, `--energy-dir`, `--sim-dir`), else from the file
already installed when the helper would use that file, else from the directory that holds the
checkout (call it D): `NTG_PY` is `D/ntg-venv/bin/python` when that is an executable, `NTG_DIR` is
`D/Network-Traffic-Generator` when it holds `network_traffic_generator.py`, `ENERGY_DIR` is
`D/Energy-Saving-App` when it holds an executable `energy_saving_app`, and `SIM_DIR` is
`D/Simulation-Platform-Manager` when it holds an executable `simulation_platform_manager`. With the
checkout cloned in your home directory, D is your home, where section 2 puts NTG and its venv;
anywhere else, give the options. It prints each key with where it came from, and a key it could not
fill as `not set`, with the option that sets it. To write the file by hand:

```bash
sudo install -o root -g root -m 644 /dev/stdin /etc/ndtwin-lab.conf <<'EOF'
KERNEL_DIR=/home/<user>/NDTwin-Kernel-P4
NTG_PY=/home/<user>/ntg-venv/bin/python
NTG_DIR=/home/<user>/Network-Traffic-Generator
EOF
sudo ndtwin-lab config      # shows what took effect
```

| Key | Meaning |
|---|---|
| `KERNEL_DIR` | the one checkout the helper acts in; it must contain `p4_proxy/mininet/ntg_bmv2_topo.py` |
| `NTG_PY` | the Python interpreter that runs the topology scripts (section 2, step 4) |
| `NTG_DIR` | the Network-Traffic-Generator checkout the P4 bridge imports its CLI from; it must contain `network_traffic_generator.py` |
| `ENERGY_DIR` | where `energy-start` runs the Energy-Saving-App |
| `SIM_DIR` | where `sim-start` runs the Simulation-Platform-Manager |

`ENERGY_DIR` and `SIM_DIR` may be omitted; an omitted key is not set, and the verb that needs it
(`energy-start`, `sim-start`, which `ndt apps energy` and `ndt apps sim` use) refuses at once and
names the key. `NTG_DIR` may be omitted too on a machine that only runs the OVS plane (and does not
use `ndt ntg`): `ovs-topo-start` never reads it. The file is parsed, not executed: one `KEY=VALUE`
per line, `#` comments, values must be absolute paths without `..`, and any other key is an error.
Reinstall the helper (3.1) before you write `NTG_DIR=`: an older helper does not know the key and
refuses the whole file.

The helper refuses to use the file, and says why in red together with `sudo rm /etc/ndtwin-lab.conf`,
when the directory or the file is not owned by root or can be written by group or others (use mode
644), when the file is a symlink, when a key is unknown or a value is not an absolute path, or when
`KERNEL_DIR` is not a directory holding the bridge script. A refused file is never half applied. The
read-only verbs `status` and `config` then still run, on the built-in defaults, which set no path;
every verb that acts (`topo-start`, `cleanup`, `*-start`, `*-stop`, ...) refuses to run;
`heartbeat stop` and `heartbeat status` also still run. Without the file no path is set: every verb
that would start something from one (`topo-start`, `ovs-topo-start`, `ovs-topo-4host`,
`energy-start`, `sim-start`) stops at once with `refusing <verb>: <KEY> is not set` (with several
keys, `refusing <verb>: <KEY> <KEY> are not set`; `sim-start` also needs `KERNEL_DIR`), and
`sudo ndtwin-lab config` shows `(not set)` for it. If `NTG_DIR` is not an NTG checkout, `topo-start`
stops at once and names the key instead of starting a pane that dies.

Why a file and not an environment variable: the helper runs as root and starts a script from
`KERNEL_DIR`, so the choice of tree must belong to whoever administers the machine, not to whatever
runs as your user. For the same reason `ndt` does not pass the tree through the environment. The
first line of `sudo ndtwin-lab status` and `topo-start`'s output tell you which tree was used.

One consequence: the helper acts in **one** tree. `ndt up` compares its own checkout with the
helper's `KERNEL_DIR` before it touches anything and refuses (rc 1) when they differ, printing both
paths and the `host_count_override` each carries. Run `ndt` from the helper's tree, or point
`KERNEL_DIR` at the checkout you work in. Two checkouts cannot be live at the same time.

## 4. Running a lab with `ndt`

### 4.1 First look

```bash
export NDT_OWNER=my-name    # every ndt command needs this, see 4.2
ndt status                  # who has the lab, what is running, which settings apply
ndt status --check          # the same, and a non-zero exit when a measurement would be untrustworthy
```

Keep the output of `ndt status --check`: the end of a session (4.10) is judged against it.

`ndt` with no verb, and `ndt help`, print the full usage and exit with 2. That is not a failure; in
a script under `set -e` write `ndt help || true`.

### 4.2 Claiming the lab: `NDT_OWNER`

Several people or scripts may share one machine. `ndt claim` reserves the lab for a while and
`ndt release` gives it back:

```bash
NDT_OWNER=my-name ndt claim 60 "measuring X"     # minutes (default 30), then a note
NDT_OWNER=my-name ndt release
```

- Set `NDT_OWNER` on **every** `ndt` command, not only `claim`. With it unset, every claim counts as
  somebody else's, including the one you just made. `ndt claim` itself answers
  `set NDT_OWNER first, so others can tell your claim from theirs` with rc 2.
- The `claim` row of `ndt status` has five forms: `yours -- 68m left (until 03:27:18)`,
  `<other owner> -- 12m left (until ...)`, `EXPIRED ... -- treated as free`,
  `malformed (no usable expires=) -- treated as free` (a file with no usable `expires=`), and `none`
  (no claim file). An expired claim is never worded like a live one.
- A second `ndt claim` on a held lab fails with rc 1. The claim is taken under a lock
  (`.test_run/lab.claim.lock`) and read back afterwards; the loser of a same-second race is told
  `beaten to it`.
- `ndt claim` keeps the claim it replaces in `.test_run/lab.claim.prev`, and `ndt release` renames
  the released claim to the same file. `ndt release` refuses while somebody else's claim is live
  (`ndt release --force` overrides), and also while the P4 host-count knob (4.4) differs from its
  value when you claimed; `ndt release --force` leaves it as it is.
- Optional declarations, set in the environment of `ndt claim`: `NDT_EXCLUSIVE_CPU=1` says no
  heavy local job (a VM, a compile) may overlap the claim; `ndt status` then shows the 1-minute load
  next to it and `--check` fails when the load shows the promise is not holding.
  `NDT_MEASURING='...'` declares a measurement in progress (below).

A claim is an agreement between `ndt` commands, not a lock. It blocks only the `ndt` verbs.
The northbound API does not refuse a write because of it: a program that calls
`/ndt/install_flow_entry` keeps getting http 200 through its own claim's expiry and after another
owner has taken the claim. What the API does is report. The reply of each flow, group, meter and
link-injection write (the twelve writes of section 0 of the [API document](2026-01-02_ndt_api.md);
`set_switches_power_state` carries none) carries a `lab_claim` object (`state`, `owner`, `expires_at`,
`note`; `POST /ndt/p4/table_entry` carries it in the `X-NDTwin-Lab-Claim` header), and the kernel logs
one line when a write finds the claim has changed. Unless the object says `active` and names you, do
not count the lab as yours. What to do then is the caller's job. `ndt status` shows
the same claim for a kernel started by `ndt up`; a kernel started by hand, or in physical mode,
answers `none`.

What the claim and a declared measurement block:

- `ndt up` refuses over somebody else's live claim, and while a measurement is in flight, on both
  planes (rc 5; nothing is built or written). The refusal prints the command to retry with the right
  owner and, last, the override: `ndt up ... --force`. Every `--force` that went past something is
  appended to `.test_run/lab.claim.overrides` (who, when, whose claim); if that line cannot be
  written the bring-up is refused. Exporting `NDT_UP_FORCE=1` does nothing: the flag must be on the
  command line. A `measuring=` declaration on your own claim never refuses `ndt up`.
- `ndt down` refuses over somebody else's claim, and over your own claim when its `measuring=` field is
  not empty (rc 5, nothing touched). `--force` is the only way past; `--deep` is not one. A forced
  `ndt down` clears `measuring=` and says so in the claim's note.
- The refusal prints `NDT_OWNER=<owner> ndt down` first, with `--force` last. Setting the right owner
  is almost always what you want; `--force` can tear down a lab somebody is using.

### 4.3 Bringing a lab up: `ndt up`

```bash
ndt up              # Ryu + OVS, 128 hosts (OVS is the default plane)
ndt up ovs          # the same
ndt up 4            # Ryu + OVS on the P4 test bed's 4-host layout
ndt up ovs4         # the same as ndt up 4
ndt up p4           # bmv2 at the current host count (see 4.4; the repository ships 128, so use
                    # `ndt up p4 4` for a first try)
ndt up p4 4         # bmv2 at 4 hosts (rewrites host_count_override)
ndt up p4 128       # bmv2 at 128 hosts
ndt up p4 --app <dir>   # bmv2 on a P4 app package or tutorials exercise (2026-10-31_p4-app-guide.md)
```

**Your own files in `/tmp`:** `ndt down` runs Mininet's clean-up (`mn -c`), and so does an `ndt up` that
builds a new P4 fabric or rolls back a fabric it started. The clean-up deletes every `/tmp/*.log` and
`/tmp/*.out` on the machine, yours included, so keep a log you want under another name or in another
directory.

- A bare `4` or `128` is an OVS size. `ndt up 4` is **not** P4; name the plane for P4.
- The OVS plane builds only 128 or 4 hosts, because each is a different helper verb. Any other number
  is a usage error (rc 2); `ndt up ovs 16` is refused. The P4 plane takes any multiple of 4 that is at
  least 4 for which a model file exists (4.4).
- One lab-changing verb at a time per checkout. `ndt up`, `ndt down` and a standalone `ndt clean` each
  keep a marker in `.test_run/` (`up.inflight`, `down.inflight`, `clean.inflight`) while they run, and
  refuse with rc 5, before they write or build anything, while another of them is running: a second
  `ndt up` would otherwise stop the first one's topology session and report ready over a lab with no
  switches. Over a running `ndt up` or `ndt clean` the refusal names its pid, command line, owner, start
  time and step, and a `kill -TERM` command (over a bring-up, `ndt` rolls back what it started and
  releases the marker; over a clean, it ends and releases it); over a running `ndt down` it names the pid
  and start time. `NDT_RUN_WAIT=<seconds>`
  makes `ndt up`, `ndt down` and `ndt clean` wait that long for the other verb first; the default is to
  refuse at once, and `ndt apps` and `ndt ntg` never wait. A marker whose process is gone is removed,
  and `ndt` says so; for a bring-up it also says how far it got, because what it started may still be up,
  and it moves the marker to `.test_run/up.unfinished` instead of dropping it. The markers belong to one checkout: a verb run
  from another checkout of the repository is not seen (see `KNOWN-ISSUES.md`). Separately, an `ndt up` does not stop a
  topology session it did not start (one started by a helper call run by hand, by a script that calls the
  helper, or by an older `ndt`). If one is there at `[1/3]` and the bring-up's decision did not see it, or if
  one makes the bring-up's own `topo-start` (P4) or `ovs-topo-start` / `ovs-topo-4host` (OVS) fail with `topo
  session already running`, the bring-up refuses with rc 5 and leaves that session running. On P4 it puts back
  what it had written (over a fabric it had already taken down to build its own, `.test_run/up.target` is
  cleared instead and the claim note says the fabric was replaced and not restored); on OVS it also rolls
  back the Ryu it had started (if that rollback cannot finish it exits 1, names what is left and the one
  command that stops only that, when there is one, and writes no unfinished record; `ndt down` would stop
  the other session too); a fabric it had already taken down to build its own stays down and is named. A session it
  already saw when it decided (a fabric of another size, say) is still replaced.
- A P4 fabric is reused only when the last `ndt up` of this checkout verified it. A bring-up that ends with
  a fabric nobody verified leaves a record, `.test_run/up.unfinished`: a killed `ndt up` (SIGKILL, the
  out-of-memory killer; its stale marker is moved there by the next verb that takes the lock), one that
  stopped by a path nothing in `ndt` handles after it had started something (a shell error, or the reader of
  its output going away, as in `ndt up p4 | less`), one whose rollback was abandoned (the third signal,
  below) or ended INCOMPLETE, one interrupted at its last step, and one whose `verify` ran and failed (`up,
  but not verified`). A rollback that finished leaves none, and neither does a refusal, nor one over a
  topology session that is not this run's, which built no fabric. `ndt status` shows
  the record in the `run` row (`an 'ndt up' (pid N) was not verified (it stopped at [2/3]) -- what it started
  may still be up; 'ndt down'`), naming the newest one, and `ndt status --check` counts it as a problem.
  While it is there the next `ndt up p4` does not reuse the running fabric, whatever it was built from: it
  rebuilds it and says why (on one machine, a bmv2 fabric in a VM, measured on 2026-12-10: that `ndt up p4`
  took about 15.5 s on 4 hosts and about 31 s on 128, where a first build took about 13 s and 25 s). A
  bring-up that verified removes the record, and so does an `ndt down` whose `verify clean` found
  none of the fabric (4.9); nothing else does. The OVS plane never reuses a fabric and does not read the
  record: `ndt up ovs` refuses only to build over a running Mininet, and one that verified removes the
  record like any other bring-up.
- Interrupting a bring-up. An INT (Ctrl-C), TERM or HUP to a running `ndt up` rolls back what it had
  started, the way a failed bring-up does (the `rollback` block, below), and exits 130, 143 or 129; the
  marker is released. At its last step (`[3/3]` on P4, `[4/4]` on OVS) nothing is rolled back: everything
  was started and the step only reads it, so the lab is left up and the run says `up, NOT verified --
  interrupted during [3/3]`, the claim note says the same, and the record above is left so that the next `ndt up p4` rebuilds. A second signal while the rollback runs is
  noted and the rollback goes on (the step it was in is reported as not done); the third abandons it and
  says what it did not undo, and `ndt down` finishes that; it also leaves the record described above. Over a topology
  session that is not this run's (the refusal described above) it names the stack command instead, when there is one,
  since `ndt down` would end that session, and writes no record. A signal to the process group (Ctrl-C, or
  `kill -TERM -- -<pgid>`) also ends the command `ndt` is running, so the rollback starts at once; a signal
  to the pid alone is held until that command returns, which for `stack.sh up` can take minutes. An `ndt up`
  started as a background job of a script ignores INT, and no signal handler can be set for a signal that was
  ignored when the program started: send it TERM. An interrupted `ndt down` says where it stopped and exits
  with the same code; it neither goes on nor rolls back, and it is safe to run again.
- The two fabrics cannot be live at once (the interface names collide). `ndt up p4` over a live OVS
  fabric stops with `an OVS fabric is running (N bridges) under the topo session ... take it down
  first:  ndt down`; the OVS bring-up likewise refuses when Mininet is already running.
- `ndt up p4 --telemetry {auto|none|cooperative|link}` chooses where a bmv2 switch's sFlow samples
  come from. `--app` and `--telemetry` are P4 flags: on the OVS plane they are usage errors (rc 2),
  not ignored arguments. With `--app`, the word is also given to the package's pre-flight: a program
  that cannot do `cooperative` is refused there (rc 5: nothing is started, and no knob file,
  `.test_run/up.target` or claim note is written; an exercise has already been converted into its
  package under `.test_run/packages/generated/`), not after the fabric is built. While the fabric
  runs, `p4_proxy/mininet/telemetry_override` holds the word when it is `none`, `cooperative` or
  `link`; no file means `auto`. `ndt down` and `ndt clean` remove the file once they find the fabric
  gone, also when you wrote it by hand (4.9). Every `ndt up p4` sets it again (it writes the word, or
  removes the file for `auto`). To start a P4 topology or proxy by hand with a source after
  `ndt down`, write that file yourself. The proxy and the topology read its first line that is neither
  blank nor a `#` line, and accept only `none`, `cooperative`, `link` or `auto` there, alone on the
  line; anything else, a trailing comment included, makes them refuse to start. `ndt status` reads only
  the first word of that line, so it can show a line as valid that the proxy refuses.
- `--force` goes past somebody else's claim or a measurement in flight, and is written down (4.2).

Progress is printed as numbered steps. P4: `[1/3] bmv2 fabric`, `[2/3] proxy + kernel`,
`[3/3] verify`. OVS: `[1/4] control plane (Ryu)`, `[2/4] data plane (OVS fabric)`,
`[3/4] proxy-less convergence + kernel`, `[4/4] verify`. The two planes start in opposite orders, and
`ndt up` encodes that: Ryu must already be listening when Mininet starts (switches dial out to it),
whereas bmv2 must already be running when the proxy starts (the proxy is the gRPC client and exits
if it cannot reach the switches).

Before it builds anything `ndt up` checks the claim, a running `ndt down`, that the helper acts in
this checkout, that the kernel binary, proxy environment and compiled pipeline exist, and that the
ports it needs are free. A port held by something that is not part of this checkout's stack is
refused (it prints `refusing to build: a port this bring-up needs is held by a process that is`,
and on the next line
`not part of this checkout's stack (nothing in .test_run/pids/ accounts for it).`). The last step,
`verify`, sends a real ping between two hosts through the helper's `host-ping` verb (3.1),
because a topology view that is all green over a network that forwards nothing has happened. It ends
with `ok  data plane: <host> -> <ip> forwards`, or with `data plane: ... cannot reach ... -- fabric is
up but not forwarding` (a failure), or with `data plane: forwarding NOT tested -- <reason>` (neither
a pass nor a failure; the usual reason is that sudo refused the helper, with the line that fixes it, or that
the installed helper is older than this checkout and has no `host-ping` verb, which reinstalling it fixes, 3.1).
With `--app` and the package's own program, a ping that does not get through is printed as a
warning (`a READING, not a verdict`) and does not fail the bring-up: whether that program forwards
plain IPv4 is the package's business, not NDTwin's.

The kernel's API is on `:8000`, the P4 proxy on `:8081` and Ryu's REST on `:8080`.

`ndt up p4` keeps a P4 fabric that is already running (`already up: 10 switches, 4 hosts, reusing`) only when
three things hold: it has the size asked for, it was built from the same inputs this run would build it from, and
the process that built it is still the one running it. The inputs are the topology model, `package.json`, each
switch's compiled program and its runtime entries file, the links the package shapes, the telemetry source each
switch resolves to (`--telemetry`, else the package's own declaration, else the `auto` rule) and the bmv2 build.
The files are compared by content, so a package edited in place is a different fabric, and a copy of a package, at
another path, is the same one. The bmv2 build is compared by the real path of the binary the override names, not by
its content: a binary rebuilt in place at the same path is not noticed, and the fabric keeps running the old one.
The comparison is made above every write, so a refusal that follows leaves the files as they were.

When something differs `ndt up p4` does not refuse. It takes the running fabric down and builds the one you asked
for, after one line that says what differed (an
exercise directory given to `--app` that now converts to a different package while a fabric built from its old
package is up is refused instead, see section 4 of the P4 application guide):

```text
  the running fabric was built from different inputs (entries/s1, links); rebuilding it
```

At most four names are given, then `and N more`. A fabric with no record of what it was built from (started by hand,
or by an `ndt` that did not write one), one whose record cannot be trusted, and one whose builder has exited are
rebuilt too, with a line that says which: `the running fabric's build record is missing (built before this check
existed, or by hand); rebuilding it`. The first `ndt up p4` after you update `ndt` therefore rebuilds a fabric that
is already running, once; later ones reuse it again. The proxy and the kernel follow the fabric: a rebuilt fabric,
or a model or package that changed, restarts them (`stack.sh`: `with a DIFFERENT command`). What a rebuild
destroys is what the fabric held: a Mininet prompt attached in the topology pane, and table entries written to its
switches through the API.

Two limits. A file that a host command names inside its command string (a script in the package directory, say)
is not covered: the command is compared, the file is not, so take the fabric down to pick up an edit to such a
file. And a recompiled `ndtwin_switch.json` under a running fabric is still refused, not rebuilt (4.6).

A bring-up that fails after it has changed the machine rolls back what it started (the `rollback` block
of its output) and puts back what it wrote. The host-count knob (`p4_proxy/mininet/host_count_override`)
goes back to the bytes it had before the run whatever it holds now, and the rollback says what it read
there (`put back to 4 (it read 64)`). The app-package and telemetry knobs, `.test_run/up.target` and the
claim note go back to the bytes they had only while each still holds what this run wrote: a file somebody
changed during the run is left, and the rollback says so. When the rollback could not finish
(`rollback INCOMPLETE`) the record is kept and the note says that.

It stops only what this run started. A fabric the run found already up and reused, a heartbeat that was
already running, and a stack component (kernel, proxy or Ryu) that was already running are left running,
and the rollback names them in the line `up before this 'ndt up', and not touched by this rollback`. When
`stack.sh` replaced a running component because its command had changed and then failed, the new one is
stopped; the old one cannot be put back, and the rollback names it as `replaced and not restored`, with its
old pid. The same line names a component that was running and is gone, and a fabric the run had to take
down to build its own because it was another size or was built from other inputs: for that one the record is cleared as well, because what
it describes is not up. The last line of the rollback tells the cases apart: `the machine is back to what it
was before this 'ndt up'` only when nothing was left running, replaced or lost; otherwise `rolled back:
<what was taken down> taken down; left running (up before this 'ndt up'): ...; replaced and not restored:
...`.

### 4.4 Host count and model files

Three layers decide what the lab looks like, and `ndt up` aligns them from the one number you give:

| Layer | Decided by |
|---|---|
| how many hosts the fabric builds | P4: `p4_proxy/mininet/host_count_override`. OVS: the verb (128 or 4) |
| the kernel's model | picked from `setting/` by host count. `NDT_TOPO=<file>` forces one on OVS; on P4 it may only name a copy of the network the fabric is built from (below) |
| Ryu's model (OVS) | set by `ndt up` to the same file as the kernel's |

Ryu's own default model is `setting/StaticNetworkTopologyMininet_10Switches.json` (the 128-host Mininet model) in the
checkout that holds the `intelligent_router.py` Ryu loads, whatever the fabric size. Only `ndt up ovs` sets
`NDTWIN_RYU_TOPO_FILE` to the model it gives the kernel; a Ryu you start by hand, or with bare `stack.sh`, uses that default: set `NDTWIN_RYU_TOPO_FILE` to your model when it is a different one. Do not export the variable yourself when you use `ndt`.

`ndt up p4 <n>` over a running fabric of another size rebuilds it, as does any other change of what the fabric is
built from (4.3).

Only `ndt up p4 <n>` and `ndt up p4 --app <dir>` write `host_count_override` (the second sets it to
the package's host count, and `ndt down` puts the previous value back). It is persistent state: the next bring-up inherits it,
so `ndt` prints `host_count_override: <old> -> <n> (persistent; affects every later run)`, and if you changed it with `ndt up p4 <n>` you are expected to write the old value back
(`echo <old> > p4_proxy/mininet/host_count_override`; `git checkout --` is not a restore). When the file already reads `<n>`, `ndt up p4 <n>` writes nothing,
prints no `host_count_override:` line and records nothing, so a value other than the round's starting value that you put there by hand stays `NOT RESTORED` after it.
`ndt status` compares the file with the value at `ndt claim` time in its `knob baseline` row; writing the round's starting value back by hand is the restore and reads
`== the value this round started with`. A value `ndt up p4 <n>` wrote is excused only while the file is still the one it wrote this round: a number you write by hand
is not excused even when it equals what `ndt up p4 <n>` wrote, unless it is the value the round started with, and neither is a number you write after `ndt down` has put
an `--app` count back. While the file is still the one an `ndt up p4 --app` wrote over the round's starting value, the row reads
`<n>, written by 'ndt up p4 --app'; the round started at <start> -- 'ndt down' puts it back`. That row, too, excuses only the file `ndt up p4 --app` wrote: a copy of the same count written by hand reads `NOT RESTORED`,
even byte for byte; `ndt down` still puts the value from before the package back over a byte-identical copy.

Model files shipped in `setting/`:

| Hosts | P4 | OVS |
|---:|---|---|
| 4 | `StaticNetworkTopologyP4_10Switches_4Hosts.json` | `StaticNetworkTopologyOVS_10Switches_4Hosts.json` |
| 8, 16, 32, 64 | none | `StaticNetworkTopologyOVS_10Switches_{8,16,32,64}Hosts.json` (not built by `ndt up`) |
| 128 | `StaticNetworkTopologyP4_10Switches_128Hosts.json` | `StaticNetworkTopologyMininet_10Switches.json` |

For another P4 size derive a model into `setting/` first, from the OVS model of the same size
(`StaticNetworkTopologyOVS_10Switches_<n>Hosts.json`) with `tools/test_workflow/derive_p4_topology_json.py`
(its arguments are printed by the `no P4 topology model in setting/ has <n> hosts` refusal): the P4 fabric is
built only from a model in `setting/` that has the asked-for host count, whatever `NDT_TOPO` says. The script
refuses an output named `..._<n>Hosts.json` for a model that declares another host count, and writes nothing.
A size with no OVS model (anything but 4, 8, 16, 32, 64 and 128 hosts) has nothing to derive from: the
refusal then prints no command and lists the sizes that ship.

On P4, `NDT_TOPO` may name a file outside `setting/`, but only one that describes the same network as the
model the fabric is built from: a copy, or a file that differs only in nicknames or declared link bandwidths.
Before anything is built `ndt up p4` compares the two and refuses (rc 5), naming the differences, when a
switch's name (device name or bridge name), brand or address differs, when a cable differs (each end is a switch
and a port, and a cable stored in one direction only differs from one stored in both), when a host's name,
address, MAC or attachment differs, when the file is a model the fabric itself would refuse (for example two
cables on one port), or when no model in `setting/` has that many hosts. Link bandwidths, nicknames, ECMP
groups and the other fields are not compared. With `--app` the fabric is built from the
package's own model, so there is nothing to compare: `NDT_TOPO` must be unset or name that same file, and any
other file, a byte copy included, is refused (rc 5) as two different files, with no differences named. On OVS the fabric is built by its own verb and `NDT_TOPO` is compared with the host count only.

### 4.5 Checking the lab: `ndt status`

```bash
ndt status                # a report; always exit 0
ndt status --check        # the same, but exit non-zero when something makes a measurement untrustworthy
ndt status --measuring    # only the rows that say whether somebody is measuring (no sudo, no kernel request)
```

The report includes these blocks:

```
lab                 claim, note, measuring, exclusive cpu, code (git commit and uncommitted files)
configuration       hosts, topology, p4 host knob, bmv2 binary, sample rate and where it was read from
running             bmv2 switches, topo session, host/switch processes, :8000 :8081 :8080, run, pidfiles
network health      switches up/enabled, links total/down, tc netem, sudo grants, apps
kernel graph        switch, host and edge counts from the kernel
proxy               (P4, only when :8081 answers) destination paths; --check fails if the count is not hosts x (hosts - 1) on NDTwin's own pipeline
up target           what the last ndt up asked for, compared with what is running
```

These are the main blocks; the report also has rows for the app package, telemetry and the heartbeat
daemon when they apply. The `run` row in `running` shows an `ndt up`, `ndt down` or `ndt clean` of this
checkout that is running (its command, owner, pid, start and step), `an 'ndt up' (pid N) was not verified
(it stopped at [2/3]) -- ...` for a bring-up that ended with a fabric nobody verified (4.3), or `none`. It only
reads: it removes and moves no marker. `--check` counts the unfinished bring-up as a problem; a verb that is
running is a row, not a problem.
`ndt status` also names a program started by hand from this checkout's `examples/` in a `hand-run` row (and when no app started by `ndt` is
running, its `apps` row says none was started by `ndt`), but `--check` does not count it: `ndt apps orphans` is the verdict for it (4.8).

`code` is the git commit and the number of uncommitted files of the source, not a statement about the
binary: it does not show that `build/bin/ndtwin_kernel` was rebuilt after you edited C++. Compare the
timestamps (`ls -la build/bin/ndtwin_kernel`) before you measure. `configuration` decides every number you
measure: copy it into your report. `sample rate` is read back from what is running (the compiled
pipeline on P4, OVSDB on OVS), not from a setting; if no sample rate can be read, `--check` is red.

`ndt status --check` compares the live lab with what the last `ndt up` asked for, recorded in
`.test_run/up.target`: data plane, host count, kernel graph and the model file's checksum.

| rc | Meaning |
|---|---|
| 0 | everything compared matches |
| 1 | a problem; the message names it |
| 3 | nothing was compared: there is no baseline (`ndt down` clears it unless `verify clean` still finds the fabric; see 4.9) |

3 is never "checked and matched". `--check` also prints a `rules-in-window` row: flow rules installed
inside an app's time window and locks still held. `none` means it asked and found none; `N rule(s)
inside an app window, M lock(s) HELD` is a problem; when something beside it could not be read or dated, up to three
lines below it say so, each only when true: `also NOT CHECKED: N rule(s) could not be dated, M question(s)
unanswerable` (M includes the flow table that could not be read and each lock probe with no answer, which the
next two lines name, so they are not more questions), `the flow table could NOT be read -- rules NOT checked (not 'none found').` and `K of 3
lock(s) could NOT be checked.  details:  ndt apps orphans` (the first of those three lines was seen once on a live
fabric on 2026-12-13, with a lock held beside one rule that could not be dated; the other two are not yet verified on a live fabric). The row that reads `NOT CHECKED: N rule(s) could not be dated, M
question(s) unanswerable` means it could not ask (flow table unreadable, a lock probe with no answer, a
lost window; with the kernel down the row reads `NOT CHECKED -- :8000 is closed` instead), or found rules it could not date (on P4 the cases below; on OVS a rule the
switch reports with no usable duration), and is **not** "clean". A rule it could not date (N above 0)
is a problem too, listed as `rules-in-window: N rule(s) could not be dated -- 'ndt apps orphans' lists
each with its reason`; a question it could not answer, with no such rule, is not. On a live fabric on
2026-12-13 (bmv2, once on each of two fabrics: `ndt up p4 4` with one such rule, and `ndt up p4 --app` with
the tutorials' `basic` exercise and 16), the row read `NOT CHECKED`, the problem was listed and `--check`
exited 1. Not verified on a live fabric: the case without a baseline (rc 3), a question it could not answer
with no such rule, and Open vSwitch. Rules found, and rules it could not date, are an rc 1 only while a baseline exists; without one the problem is listed under
"everything else this report could still check" and the rc stays 3, as does an unfinished `ndt up` (the `run` row above). `ndt` deletes none of these rules.

On a P4 fabric whose switches run NDTwin's own pipeline, `ndt status --check`, `ndt apps orphans` and
`ndt apps stop` date each rule from the proxy's `GET /p4/rule_clock` (API reference, "When each rule
was last written"), not from `duration_sec`, which on P4 counts from a rule's first write. A rule the
twin's own control plane wrote (the bring-up routes, and the route the proxy puts back for a host after
an app deletes its own route for it) is not listed. A
rule an app or an operator wrote through the API inside an app's window is listed with its age, as on
OVS. A rule is listed as `age=UNKNOWN`, the row reads `NOT CHECKED`, and the rule is a `--check`
problem as said for the `rules-in-window` row above (and, when nothing else was found, makes
`orphans_verdict.sh` print `VERDICT: NOT CHECKED`, 4.8), when:

- the proxy's rule clock does not answer, answers anything but 200, is unreadable, or is of a version
  `ndt` does not read;
- `ndt` and the proxy are not on the same host in the same boot, their clocks do not agree, a boot id
  cannot be read, or `ndt` cannot read its own clock;
- its switch could not be read by the proxy (a busy switch too), is missing from the proxy's answer,
  runs a program that is not NDTwin's own or has no pipeline record at the proxy, has an incomplete
  record at the proxy (until a pipeline push to it, or a delete of that entry, ends the doubt), has
  entries the proxy cannot show, or has entries the proxy wrote back when it re-adopted the switch;
- the proxy holds no write time for it, the outcome of its last write is unknown, or an app package or
  a writer `ndt` does not know wrote it;
- it was rewritten in place inside the window. Every route an app sets for a host is such a rule: it
  replaces the host's bring-up entry;
- it was written through the API after an app's recorded stop whose last writes `ndt` did not see
  finish: the wait of `ndt apps stop` (4.8) ran out; the kernel or the proxy did not answer, or gave an answer that
  could not be used (an error, a body `ndt` cannot read, a proxy of another host or boot, a clock that
  disagrees with `ndt`'s); the kernel's flow dispatcher said it was not running; the kernel's process
  ended or changed during the wait, or no live kernel was recorded; `ndt` could not read its own clock or
  boot id; a channel could not look for the app's processes; the app's clock record changed during the
  wait, which leaves it pending; or the wait was interrupted; or after the stop that `ndt down` makes, which does not wait.
  Then a rule anyone writes through the API reads `NOT CHECKED` under that app's window until the app's
  next start. When `ndt apps stop` did see the writes finish, a later rule is not listed under that
  app; what that cannot see is in KNOWN-ISSUES, "(P4) A late write of an app whose last writes `ndt apps stop` saw finish is not listed under it".
  On a live fabric on 2026-12-11 (bmv2, `ndt up p4 4`, once each, with `te`), a route written
  through the API after a stop that saw the writes finish was not listed under `te`, and one written
  after a stop that could not see them finish (a loop of writes through the kernel ran across it)
  was listed as `age=UNKNOWN (P4: written after this window closed, and ndt did not see the app's
  last writes finish)`, and `ndt apps orphans` exited 5. In a second run the same evening, after
  `ndt down` had stopped `te` (it printed no wait line and left `te`'s clock record `tail=pending`)
  and `ndt up p4 4` had brought the fabric up again in the same boot, a route written through the
  API was listed under `te` with that same reason, and `ndt apps orphans` exited 5. Before that,
  starting `te` again with `ndt apps te` had removed the record its earlier stop left. That a new
  start ends this has not been verified on a live fabric.

An app's window is itself `NOT CHECKED` (one unanswered question, and no rule is attributed to it) when
`ndt` did not record it on the clock the proxy uses: a record written by an older `ndt`, an app that
ended by itself or was stopped by the lab helper's own command after `ndt` started it, a start read
from a file's time, or a clock record that does not match the window, cannot be read, or has no boot id.
Such a window is a question `ndt` could not answer, not a rule it could not date: by itself it is not a
`--check` problem and does not change the verdict of `orphans_verdict.sh`.
An app the lab helper started and stopped by itself after an `ndt apps stop` is answered from that
stop's record (KNOWN-ISSUES, "Its window is the old one"). A window recorded before a reboot is never
compared with the proxy's times: no rule written through the API is listed under it, and a rule the
proxy cannot date (no write time, an unknown outcome, an app package's) still reads `age=UNKNOWN` there. The report may also print `P4:` notes where the kernel's table
differs from the proxy's read or is stale; they are not counted. On P4 these reports read every
switch's tables through the proxy, so one can take up to 15 seconds when the proxy is slow to answer.
With no app window, nothing is asked and the row is `none`, as on OVS. On a live fabric on 2026-12-11
(bmv2, `ndt up p4 4`, once each): a route written through the API inside `te`'s window was listed
with its age (`installed 55s ago` in an `ndt apps orphans` run 54 s after the window closed, which
exited 4), and no bring-up route (all written before the window opened) was listed; and a host
route written back unchanged through the kernel (`POST /ndt/modify_flow_entry`) while `nsr` and
`te` ran was listed under both windows as `age=UNKNOWN (P4: rewritten in place inside this window;
its first write does not date what it holds now)`, `ndt apps orphans` counted it once (`1 rule(s)
that could not be dated`) and exited 5, and `ndt status --check` read `NOT CHECKED: 1 rule(s) could
not be dated, 0 question(s) unanswerable` (that run was before a rule that could not be dated became a
`--check` problem). A second run the same evening gave the same outcomes,
with times of its own, and also showed a fabric with `te` running and nothing written through the
API: `ndt apps orphans` said `no flow entry arrived during that window` and exited 0, and
`ndt status --check` read `rules-in-window none -- 0 rule(s) in any app window, 0 lock(s) held`.
On 2026-12-13 (bmv2, `ndt up p4 4`, once), the same host-route write, made while `nsr` and `te` ran and
read after both had been stopped, was listed as `age=UNKNOWN`, `ndt apps orphans` exited 5, and `ndt status --check` printed
`NOT CHECKED: 1 rule(s) could not be dated, 0 question(s) unanswerable` and `check: 1 problem(s)` and exited 1.
The same day, on a fabric brought up with `ndt up p4 --app` and the tutorials' `basic` exercise (once), whose switches do not
run NDTwin's own pipeline, `ndt apps orphans` listed 16 rules as `age=UNKNOWN (P4: switch N does not run
NDTwin's own pipeline)`, counted 4 questions not answerable and exited 5, and `--check` printed `NOT CHECKED: 16
rule(s) could not be dated, 4 question(s) unanswerable` and exited 1.
The other cases of this section have not been verified on a live fabric.

A pidfile in `.test_run/pids/` whose process is gone is marked STALE; `ndt down` removes it.
For the stack's own files (kernel, proxy, Ryu), a live pid that started after the pidfile was written is a recycled number and is stale at once, without asking the process group.
With a baseline, that is a `--check` problem (rc 1); without one the answer is still 3.
For an app's pidfile the mark is informational.

What a healthy lab looks like:

| Plane | Expect |
|---|---|
| P4 | `ndt status --check` exits 0 and prints `check: ok`, as long as no rule in an app's window could not be dated: after an app rewrote a host route it exits 1 (the `rules-in-window` row above) |
| OVS | the last lines of `ndt up` say the data plane forwards. `--check` also lists links that are down; see below |

The kernel marks a link and a host up only after the controller reports it. A host is reported up
only once Ryu returns an IPv4 address for it, while the P4 proxy renders every host from its own
model with its address. If Ryu returns hosts without IPv4, the kernel's graph keeps those host links
down and `--check` lists `N link(s) are down` although traffic flows. On the OVS plane read the
`data plane` line of `ndt up` and the reported link count against what you expect, not the exit code
alone. `ndt status` also prints `/ndt/get_cpu_utilization answers -1 (not measured) in MININET mode; use cpu_probe.py`:
the kernel does not measure switch CPU in an emulated lab and answers `-1`; measure CPU with
`tools/test_workflow/cpu_probe.py`.

`ndt check` is a separate verb, a tripwire for double counting in the telemetry: it compares the
twin's link rate with `/proc/net/dev` while traffic flows. It compares inter-switch links only, on
the transmit side (`tx_bytes` of the sending interface); host-facing ports are not compared, so a
host's link that the twin reads low or high does not show in the ratio. On a P4 fabric, the twin's
figure for a link from a switch to a host is sampled before that port's queue, so packets a netem
on that port drops still count in it, and `ndt check` does not flag that link
(`KNOWN-ISSUES.md`, F-19). rc 0 inside the +/-50% band
or when there was too little traffic (under 1 Mbit/s) to compute a ratio, so read the ratio block,
not the code; rc 1 when the kernel is not up, a declared measurement was refused, or the twin could
not be read; rc 4 when double counting was printed. The 1 Mbit/s floor applies to what
`/proc/net/dev` counts sent on all the compared links together, over the window. Under it,
`ndt check` still prints the `twin  (integrated)` and `/proc/net/dev` rates, then
`under 1 Mbit/s crossing the fabric; the ratio is not meaningful yet.` in place of a ratio and a
verdict.

Under the `excluded` line, `ndt check` prints one line for each host-facing interface that sent more
than 1 MB during the window (at most four): what it sent according to `/proc/net/dev` (MB, Mbit/s
and packets), and the twin's figure for the edge leaving it, averaged over the same window as the
ratio. The lines are ordered by bytes sent, largest first. If the twin's graph has no edge leaving
the interface, the line ends with `no twin edge for it` instead: the interface carried traffic on a
link the twin does not model. If no read of the twin succeeded during the window, the line ends with
`twin not read during the window` and says nothing about zero. The twin's figure for one edge
covers about one second and comes in whole samples (API reference, `GET /ndt/get_graph_data`), so a
link carrying a few hundred packets a second reads 0 in many seconds; that is why the figure is
averaged. When the average is 0, a second
line says which of three cases it is:

- `twin models it but reports zero: N samples expected at 1/R`: at least 5 samples were expected
  (the interface's packet count divided by the sampling rate R in force), and with 5 expected,
  sampling draws none in only about 0.7% of windows. This is the case worth looking into.
- `too few packets for 1/R sampling to show in this window`: fewer than 5 were expected, too few
  for a 0 to be called a gap; sampling misses that few packets often enough on a healthy link. Send
  more traffic or check over a longer window (`NDT_CHECK_SECS`).
- `twin reads zero; not judged, the sample rate is not known: <reason>`: `ndt check` cannot tell
  the rate the switches sample at, so it does not judge. This is the case under an app package that
  runs its own pipeline on at least one switch or one it cannot read, when not every switch uses
  `cooperative` telemetry, on a fabric older than the built pipeline, when no running fabric was identified, or when the
  rate read is not one number (the reason then quotes the words of the `sample rate` line:
  `SAMPLING DISABLED`, `NO sFlow record on any bridge`, `sFlow records DISAGREE`, `UNREADABLE` or
  `unknown`). The same `not judged` line ends `the interface's packet counter went backwards` when
  that counter dropped during the window (a reset, or the interface was re-created).

R is the rate printed on the `sample rate` line under the ratio. When the rate is not known, the
`sample rate` line can still show a number (read from the built pipeline); these lines did not use
it. The exception is a fabric brought up from an app package that runs its own pipeline on at least
one switch: there the line reads `n/a (package pipeline)`, as in `ndt status`, and one line under it
says that the calibration expectation (the ratio `ndt check` otherwise gives as the expected reading
for the rate in force, measured on an OVS fabric on 2026-09-06) was not measured with this fabric's
pipeline and is not applied here. That output was seen on a live fabric on 2026-12-18 (bmv2, the
tutorials' `basic` exercise, once).
N is printed with one decimal; in the `too few packets` line it is cut, not rounded, so it never
reads 5.0 there.

### 4.6 Sampling rate and the other knobs

| Change | How | Takes effect |
|---|---|---|
| host count (P4) | `ndt up p4 <n>` | next bring-up |
| bmv2 build | `p4_proxy/mininet/bmv2_binary_override` (section 2) | next bring-up |
| package files, telemetry source (P4) | edit the package, or change `--telemetry`, and run `ndt up p4` again | that `ndt up p4` rebuilds the fabric (4.3) |
| sampling rate (P4) | the `SAMPLE_RATE` constant in `p4_proxy/p4_src/ndtwin_switch.p4`, recompile (section 2) | after recompiling **and** restarting the fabric |
| sampling rate, link telemetry (P4) | the `LINK_SAMPLE_RATE` constant in `p4_proxy/mininet/link_telemetry.py` | after `ndt down` and the next `ndt up p4` |
| low-rate flows followed, link telemetry (P4) | the `LINK_FLOW_WATCH` constant in the same file (64; 0 turns it off; P4 application guide, section 6) | after `ndt down` and the next `ndt up p4` |

There is no runtime switch for the P4 sampling rate. If you recompile while a fabric is up, `ndt
status` reads the new JSON while the switches still run the old pipeline, so its sample rate describes
a fabric that is not running. It flags `the fabric predates the current build of ndtwin_switch.json`
and `--check` is red. Take the fabric down and up again.

### 4.7 Talking to the fabric: Mininet CLI or the NTG prompt

When the topology starts, its terminal (the tmux session `topo` of the helper) either drops into
the Mininet CLI or hands control to NTG's own prompt. The choice is made at bring-up and cannot
change while the fabric runs. The choice exists only on the P4 plane (NTG's P4 bridge reads it); the
OVS topologies always end in Mininet's CLI, so `ndt ntg` changes nothing there.

```bash
ndt ntg                  # which is selected
ndt ntg cli              # Mininet's CLI (mininet>)
ndt ntg custom_command   # NTG's prompt (the older name "prompt" still works)
```

`ndt ntg <mode>` edits a file in the NTG checkout and warns that it did (`edited <file> (the hosts
file NTG reads): mode <old> -> <new>`). It prints which file it reads, and it takes effect on the next
`ndt up` after an `ndt down`; a running topology keeps its mode. An unusable file is refused and left
for you to fix by hand, with the line named. The checkout is the helper's `NTG_DIR` (3.3); if the
file cannot be found, the error shows `NTG_DIR` and where its value came from. `ndt ntg` exits 0, 1
(refused or not found) or 2 (usage). Setting a mode is refused (rc 1) while an `ndt up` or `ndt down` of
this checkout is running; showing the mode is not.

`ndt up p4` will not build a fabric for NTG to take over when NTG's config names a mode NTG does not
know or a hosts file that does not exist: NTG would fail on it, and the topology would stop and take
the switches with it after the bring-up had passed. It refuses with rc 5 before anything is built;
set a mode with `ndt ntg custom_command` (or `cli`), or fix the hosts file, and run the same `ndt up`
again.

Handy Mininet CLI commands: `nodes`, `net`, `h1 ping -c 3 h2`, `h1 ifconfig`, `iperf h1 h2`,
`sh <command>` (runs in the root namespace) and `exit` (which ends the topology, that is the whole
fabric). `pingall` over 128 hosts takes a long time. In NTG's prompt, `flow --config <file>` generates
traffic; NTG cannot interrupt an experiment (interrupting stops NTG), so wait for the finite flows to
end. Before the kernel is up NTG repeats `Failed to get hosts, retrying`; that is expected.

There are two ways into the topology's terminal:

- As root: `sudo tmux -L ndtwinlab attach -t topo`. The session is root's, and none of the
  grants of 3.2 covers `tmux`, so for an account that holds only those, sudo asks for a password
  (or, without a terminal, answers `a password is required`).
- With the grants of 3.2 only, through the helper:
  - `sudo ndtwin-lab topo-out` prints what the pane shows, plus the 60 lines above it; a number
    after it (`sudo ndtwin-lab topo-out 200`) changes the 60.
  - `sudo ndtwin-lab topo-cmd '<line>'` types the line into the pane, exactly as written, and
    presses Enter. It returns at once, without waiting for the command; read the result with
    `topo-out`. It types text, not key names: `C-c` arrives as three characters.

  Both answer `ndtwin-lab: no topo session` and exit 1 when no topology is running.

At the `mininet>` prompt, a command that runs in the foreground holds the prompt until it ends; do not
type another line meanwhile, because it would go to that host's shell. `topo-cmd` returns before the
command ends, so before the next `topo-cmd`, wait until `topo-out` shows `mininet>` as its last line.
A line typed too early can also upset that host's next command: in one run (2026-11-13), after a
line was typed during `h2 ping -c 10 -i 0.5 h1`, the pane showed the next `h2 ping -c 2 h1` back
at `mininet>` with only its `PING` line and no replies. If that has happened, do not trust what the pane shows for
that host; `ndt down` and `ndt up` start the topology again with fresh host shells.

To keep traffic running while an application works, start it in the background and send its output
to a file you read afterwards, for example steady pings for a minute from `h1` to `h3` (Mininet
resolves host names here):

```bash
sudo ndtwin-lab topo-cmd 'h1 ping -c 300 -i 0.2 h3 > /tmp/h1-h3.txt 2>&1 &'
# ... run the application ...
tail -n 2 /tmp/h1-h3.txt      # after the minute: "300 packets transmitted, ... % packet loss"
```

The hosts share the machine's file system, so the file is in the machine's `/tmp`. Do not name such a
file `.log` or `.out`: the next `ndt down`, or an `ndt up` that builds a new P4 fabric, deletes those (4.3).
Without a `mininet>` prompt (under NTG's prompt) there is nothing to type at. `ndt ping` (4.12) starts the
same pings at either prompt, with no grant beyond the helper's, and reads each stream's loss for you.

If you generate traffic with `iperf3` instead: one `iperf3` server runs one test at a time, so two clients
sending to the same host need two servers on two ports (`-p`).

### 4.8 Applications: `ndt apps`

```bash
ndt apps                  # status, then (on a terminal) a picker
ndt apps nsr te           # start these
ndt apps stop energy      # stop one;  ndt apps stop all  stops every app
ndt apps status           # status only
ndt apps trim [names]     # bound a running app's log without stopping it
ndt apps orphans          # is anything of an app's still running, or still on the network?
```

| Name | Application | Changes the network? |
|---|---|---|
| `energy` | Energy-Saving-App | yes, it powers switches down |
| `te` | Traffic-Engineering-App | yes, it installs flow rules |
| `nsr` | Network-State-Recorder | no, it reads the kernel API |
| `sim` | Simulation-Platform-Manager | no |
| `viz` | Network-Traffic-Visualizer | no; a JavaFX GUI that needs a display |

Applications are separate repositories, found next to the kernel checkout (paths in
`tools/test_workflow/components.env`). They are deliberately not part of `ndt up`: two of them change
the network, so which are running is part of an experiment's setup. Start the kernel first; the apps
read its API. `ndt down` stops apps first. Starting an app is refused (rc 1) while an `ndt up` or an
`ndt down` of this checkout is running: during a bring-up the stack is half built, and an app started under
a teardown outlives it. Their logs are `.test_run/logs/app_<name>.log`; `ndt apps`
prints each log's size and suggests `trim` when it is large.

`ndt apps <names>` exits 0 when every app it names was started or was already running as `ndt` tracks it,
and 1 when at least one was not. Already running means, for `nsr`, `viz` and `te`, exactly the one process
its pidfile names, and for `energy` and `sim`, a live process in the helper's tmux session; an app found
alive any other way is not started a second time and counts as not started. For `nsr`, `viz` and `te`,
started means the process was still alive one second after launch. When the start is not refused, every
name is tried in the order given, and if more than one was named and some did not start, the last line
names them. The picker of a bare `ndt apps` answers the same way for what was selected (a number is a
place in the list only there), and a number in its reply that names no app is said so, counts as not
started, and does not stop the others. Run on a live fabric on 2026-12-05 (bmv2, `ndt up p4 4`):
`ndt apps nsr te` and `ndt apps te nsr` with `nsr` unable to start each exited 1, started `te` and
ended with `1 of 2 app(s) did not start: nsr`; `ndt apps viz` without a display exited 1; and the
picker, answered `3 9`, started `nsr`, said `no app is numbered '9'` and exited 1. On 2026-12-10
(bmv2, `ndt up p4 4`, once each): with `te` started by hand from the checkout, `ndt apps te` said
`te is already running as pid(s) <pid>, but its pidfile does not name it`, started no second `te`
and exited 1; and the picker, answered `9 3`, said `no app is numbered '9'`, started `nsr`, ended
with `1 of 2 app(s) did not start: 9` and exited 1. Not run on a live fabric: `energy` and `sim`.
`ndt apps stop` exits 0 when it stopped something, 1 when an app could not be stopped, and 2 when there
was nothing to stop. On P4, once it has stopped an app, `ndt apps stop` waits at most 35 seconds for the
kernel and the proxy to finish the stopped apps' writes, before its report. It reads the kernel's flow
dispatcher status (`GET /ndt/get_flow_dispatch_status`) twice, 10 seconds apart, and then the proxy's
rule clock; when the dispatcher's count of finished writes stayed the same and the proxy has no write in
progress, it prints `the stopped apps' last writes have finished` (`the stopped app's` for one app), or,
when only some apps' writes were seen to finish, `the last writes of <apps> have finished`. Otherwise it
tries again while a whole attempt still fits in the 35 seconds, and then prints `could not see the last
writes of <apps> finish (<why>)`. It prints the same at once, without trying again, when an answer of the
kernel or the proxy cannot be used (no answer, an error, a body it cannot read, another kernel, host or
boot, a clock that disagrees with `ndt`'s), or when the pause between two reads was cut short. For an app one of whose channels could not look for
its processes it prints `could not tell that <apps> had stopped writing`. It records which in the app's
clock record (`.test_run/apps/<app>.window.clock`, `tail=closed` or `tail=open`), and the reports above
read it (4.5); interrupting the wait leaves the records as they were. The recorded window ends when the
wait ended, so a rule written through the API during the wait is listed under the stopped app, whether the
window was closed or left open. When the kernel's flow dispatcher status can be read, such a stop takes at
least 10 seconds longer on P4, also on an idle fabric. The exit code does not change, and
`ndt down` does not wait. On a live fabric on 2026-12-11 (bmv2, `ndt up p4 4`, once each, with `te`):
on an idle fabric `ndt apps stop te` waited 10.3 s, printed `the stopped app's last writes have
finished`, recorded `tail=closed` and exited 0; with a loop of writes through the kernel running
across the stop it printed `could not see the last writes of te finish (the kernel's flow dispatcher
was still sending writes when the 35 s ran out)`; with a delete held by a stopped switch,
`could not see the last writes of te finish (the proxy still had 1 write(s) in progress when the 35 s
ran out)`; with the kernel's process ended during the wait, `could not see the last writes of te
finish (the kernel did not answer for its flow dispatcher)`; each of these three recorded `tail=open`
and exited 0; and Ctrl-C during the wait ended it with exit 130 and left the clock record
`tail=pending`, with no temporary file beside it. A second run the same evening gave the same
outcomes, with times of its own, and also showed: a route added through the API about 0.5 s
after the stop had seen `te` stopped, and 9.8 s before its wait ended, was listed under `te` with
its age (`installed 9s ago` in the stop's own report, `installed 52s ago` in a later
`ndt apps orphans`); and `ndt down`, stopping `te`, printed no wait line and left `te`'s clock
record `tail=pending`. Not verified on a live fabric: the stop of `energy` and `sim`.
For `nsr`, `viz` and `te`, an editor or a pager that has the app's file open is not the
app and is neither counted nor stopped (one that is itself a Python or shell program is not told apart). If
`TE_PY` or `NTG_PY` names an interpreter whose file is not called `python...` or `pypy...`, `ndt` recognises
the app by its log, which it writes to when `ndt apps` started it.
For the same three apps `ndt apps stop` signals only processes it can show to be the app's: one
that runs the app's file and belongs to this checkout, one that writes to the app's log, and the app's
process group, as long as the app leads it, everything else in it was started by the app, or it is the group
`ndt` recorded when it started the app and one of its processes writes to the app's log. The number of a
group that has ended can be used again by other programs. So when nothing shows that the recorded group is
still the app's, `ndt` names its processes with their pids (`NOT stopped`), signals none of them and exits 1.
Look at them with the `ps -fp <pids>` it prints. If they are the app's, stop them with `kill <pid>`; if the
recorded group is not the app's, remove the file the number is recorded in, `.test_run/pids/app_<name>.pgid`.
A group shown not to be the app's, or one the app only runs in beside other programs, is left alone with a
line that says why, and does not count as a failure. If the app itself started a process in such a shared
group, and that process does not write to the app's log, it is named, not signalled, and the exit code is 1.
So is a process that was found because it was writing to the app's log, and that no longer holds the log open
for writing when the stop comes to it (it closed it, or the file was renamed to a name other than the log's
own, `.prev` or `.prev2`), if it is still running after a wait of up to 5 seconds, as for a process the app
started in a group shared with other programs (the stop prints nothing meanwhile, and `ndt down` waits the same
way); one that writes to the app's log again by then is stopped like any process that writes to it. Once
the app has ended, neither of these two is found again by a later `ndt apps stop` unless it writes to the
app's log, so `ndt down`, which does not show the stop's output, names it itself, whatever else it finds
(`pid <pid>, which ndt found as <app>'s, is still running and was NOT stopped`, with `ps -fp <pid>` to look
at it and `kill <pid>` to stop it) and ends with rc 1; only the `ndt down` that made the stop does.
An app `ndt` cannot look inside, for example because it belongs to another user, is named and not signalled
when neither its pidfile names it nor its log shows it, and the exit code is 1.
For `nsr`, `viz` and `te`, a group counts as empty only when the system says that no process is in it. If, at
the end, it says that one is and `/proc` does not show which, as on a machine that hides other users' processes,
`ndt apps stop` prints `process group <number>, recorded for <app>, is NOT empty`, with how to look at it, how
to stop it and how to remove the record, and exits 1. `ndt down` prints the same for an app that had already
ended, and exits 1 too. When no file records the group, the message says so instead of `recorded for <app>`,
because the next `ndt apps stop` or `ndt down` will not find that group. `ndt down` prints the message about
a group that no file records also when it found the app running, the app's own process has ended, and
processes of its group that `/proc` does show were still there after TERM and KILL.
`ndt down` signals by the same rules as `ndt apps stop`. For an app it finds running it prints none of these
messages, only `could NOT stop <app> -- rerun 'ndt apps stop <app>' to see why`, the one about a group
that no file records, and the one above about a process it found and did not stop, and it ends with rc 1
(4.9). The tests for all the rules above, about which processes and groups are signalled and when a group
counts as empty, use stand-in processes only. Some were run on a live fabric on 2026-12-10 (bmv2,
`ndt up p4 4`, once each, with `te`, and with `ndt` as it was before the P4 wait described above):
`less` on `te`'s file, started in the checkout, was not counted and was still running after
`ndt apps stop te` and `ndt down`, both rc 0; `te` started through a `TE_PY` called `tepy` was
started, not reported as untracked, and stopped (rc 0); and a process that held `te`'s log open
until `te` ended and then closed it was not named when it ended within the wait (rc 0), and when it
kept running was named `NOT stopped` by `ndt apps stop te` (rc 1) and by `ndt down` (`pid <pid>,
which ndt found as te's, is still running and was NOT stopped`, rc 1). On 2026-12-13 (bmv2, `ndt up p4 4`,
once), `less` on `nsr`'s file (`network_state_recorder.py`), started in the checkout, was not counted either and was
still running, with the same pid, after `ndt apps stop nsr` and `ndt down`, both rc 0; an editor or pager on `viz`'s
file was not run. The other rules, among them a
recorded group that is no longer the app's, a process the app started in a group shared with other
programs, an app of another user, a log renamed under a process, and a group that is not empty while
`/proc` hides who is in it, have not been verified on a live fabric.
Both `stop` and `orphans` list the flow rules and locks an app may have left on the
network, and delete none of them. `ndt apps orphans` has its own codes: 0 nothing; 1 untracked app
processes are running; 2 a liveness channel could not look (the ordinary answer when the lab helper
started an app, because it runs as root and `/proc/<pid>/fd` is unreadable); 4 processes clean but a
rule or lock is still there; 5 processes clean and the rules-in-window could not be checked (on P4,
the cases section 4.5 lists; section 4.5 says which were run on a live fabric). The
process answer wins whenever it is non-zero. Do not read this rc as a gate: read the report through
`tools/test_workflow/orphans_verdict.sh`
(`ndt apps orphans > r.log 2>&1; bash tools/test_workflow/orphans_verdict.sh r.log $?`), which prints
`VERDICT: CLEAN`, `NOT CLEAN`, `NOT CHECKED` or `UNUSABLE`, and exits with its own code (0, 1, 3 or 2,
in that order), not one of the codes above. When the report lists a rule it could not date (its
`tally:` line, which counts what the report found, says `N rule(s) that could not be dated` with N
above 0) and found nothing else, the script prints `VERDICT: NOT CHECKED -- N rule(s) could not be
dated (the report of 'ndt apps orphans' lists each with its reason); ...` and exits 3, never `CLEAN`;
when a dated rule or a held lock was found too, it prints `VERDICT: NOT CLEAN` and exits 1. On a live fabric
on 2026-12-13 (bmv2, once on each of two fabrics, with 1 and with 16 rules that could not be dated) it printed
`VERDICT: NOT CHECKED` and exited 3, and with a lock held beside the one rule it printed `VERDICT: NOT CLEAN -- 1
lock(s) held -- a lock frees itself at its TTL` and exited 1. A dated rule beside rules that could not be dated
was not run on a live fabric.

A program you start by hand from this checkout's `examples/` (for instance
`python examples/p4_energy_saving/energy_saving_sdk.py`) is not one of the five apps above, and
`ndt` did not start it. `ndt apps orphans` still reports it as `hand-run: pid <pid>`, counts it
(rc 1, so the verdict is `NOT CLEAN`), and gives the remedy `kill <pid>`; `ndt apps stop` cannot
address it. `ndt down` and `ndt up` print the same pid as a warning and do not stop it, because it
is not theirs to stop: it keeps acting on whatever fabric is up next, so stop it yourself before
you rebuild. A copy running from another checkout is listed under "seen elsewhere" and is not
counted.

Two things outside `ndt`: the Web-GUI is a Docker container on `:3000` that you start and stop with
docker, and NTG is not a process but the prompt of 4.7.

To write an application of your own, start from the Python client
([sdk/python/README.md](../sdk/python/README.md)) and the energy-saving example on a P4 fabric
([examples/p4_energy_saving/README.md](../examples/p4_energy_saving/README.md)), which uses only the
kernel's API.

### 4.9 Taking it down: `ndt down` and `ndt clean`

```bash
ndt down          # stop everything and prove the machine is clean
ndt clean         # the assertion only; it stops nothing
```

`ndt down` prints its steps: `[0/3] apps` (only if an app is running, an app that has ended left
processes running or could not be checked for them, or a program started by hand from
`examples/` is, which it names and leaves running: 4.8), `[1/3] kernel + proxy/Ryu`
(the processes registered in `.test_run/pids/`), `[2/3] topology session` (the helper's `topo-stop`,
which closes Mininet), `[3/3] sweep` (the helper's `cleanup`: stray topology and bmv2 processes, `mn -c`,
and the switch manifest), with `--deep` a `[4/4] deep sweep (--deep)` after it, then `verify clean`.
Its steps can be repeated safely: if it was interrupted, run `ndt down` again and then `ndt clean`.
When sudo refuses the helper (3.2), `[2/3]` and `[3/3]` say they did not run and print the sudoers
line, and `ndt down` ends with rc 1. `ndt down` clears the `ndt up` record (`.test_run/up.target`)
unless `verify clean` still finds the fabric itself: bmv2 switches, Mininet hosts or switches, the
topo session, or a topo session it cannot read (and removes `.test_run/up.unfinished`, the record of an
`ndt up` that was not verified, under the same condition: 4.3); it also keeps it when its own `verify clean` was
refused because another `ndt down` is running. Then it keeps the record, so `ndt status --check`
still compares against what was asked for. The next `ndt down` that finds none of the fabric clears
it, the next `ndt up` that builds a fabric replaces it (one that refuses leaves it as it is), and
once the fabric is gone you can remove it yourself (`rm .test_run/up.target`). When the topo session
could not be read, restore the sudo grant `ndt down` printed (3.2) and run `ndt down` again. Anything
else `verify clean` reports, such as a stranger holding a port, does not keep it.

The telemetry knob (`p4_proxy/mininet/telemetry_override`, the word `ndt up p4 --telemetry` or the
package chose, 4.3, or one you wrote by hand) follows the same readings. `ndt down` removes it when
`verify clean` finds no bmv2 switch, no Mininet host or switch and no topo session
(`telemetry knob cleared: <word> ...`), and keeps it, with a line that begins
`kept the telemetry knob` and names what is still there, when that verify finds any of them or is
itself refused; a standalone `ndt clean` does the same on its own readings. An `ndt down` or
`ndt clean` refused by a guard (rc 5, 4.10), or an `ndt down` interrupted before `verify clean`, leaves
the knob as it is and prints nothing about it. A fabric that goes away without a teardown in this
checkout (a reboot, a teardown by hand or from another checkout) leaves the old word in the file until
the next `ndt down` or `ndt clean` here. A knob that was absent stays
absent and nothing is printed about it. A knob that cannot be removed is said
(`could NOT remove p4_proxy/mininet/telemetry_override ...`) and does not change the exit code. Before
this, both commands left the file in place, and `ndt status` went on printing the last bring-up's word.
On a live fabric on 2026-12-18 (bmv2, `ndt up p4 4 --telemetry cooperative`, once), a standalone
`ndt clean` over the running fabric printed `kept the telemetry knob (p4_proxy/mininet/telemetry_override,
cooperative): this check did not show the fabric gone (...)` and kept the file; `ndt down` with the
helper's grant taken out, which left the fabric up, kept it the same way; and with the grant back,
`ndt down` printed `telemetry knob cleared: cooperative ...` and removed it, after which `ndt status` read
`auto`. That day an `ndt down` also removed a knob written by hand (`link`) and printed its cleared line,
once, in a check that set no expected result for it. A standalone `ndt clean` removing it, a knob that
cannot be removed, a command refused by a guard, a `verify clean` that was itself refused, an `ndt down`
interrupted before `verify clean`, a fabric gone without a teardown and a knob that was absent were not
run on a live fabric.

An app can end and leave processes it started running: the visualiser is a launcher script and the Java
programs under it, and killing only the launcher leaves those. For `nsr`, `viz` and `te`, `ndt down`
looks for such processes by the app's log and by the process group it recorded when it started the app,
and stops them as `ndt apps stop` does (`viz has ended, but what it started is still running (pid ...) --
stopping it`). Those that are not shown to be the app's are named and not signalled, with what to do about
them (4.8), and `ndt down` ends with rc 1. It ends with rc 1 too when it could not stop an app or what an app left.
The tests for this use stand-in processes only, and an app that ended and left processes running has not
been verified on a live fabric, nor has the visualiser. On a live fabric on 2026-12-10 (bmv2, `ndt up p4 4`,
once each), `ndt down` with `nsr` and `te` running stopped both under `[0/3] apps` and exited 0, and with
`te` running and a process found writing to its log that closed it and kept running, it printed
`could NOT stop te -- rerun 'ndt apps stop te' to see why`, named that process and ended with rc 1.

`ndt clean` checks bmv2 processes, host/switch processes, the `topo` session, the switch manifest and
every port in the table of `tools/test_workflow/ports.sh`; `ndt help` prints that table's size and port
list under `down --deep`, computed from the file, so they are not repeated here. Everything passing
prints `ok  ports closed: <that list>` and `clean`. When something
is left it prints `XX` lines for each. Over a fabric you started yourself it names the processes your
own `.test_run/pids/` registered under `the fabric this stack started is still up`; only holders neither
that record nor the switch manifest knows are called strangers.

`ndt down` does not touch what it did not start. A stray holding a port is reported (`:8000 is still
listening, held by ...`; `ndt clean` adds `this stack did not start it; to kill it too:  ndt down --deep`)
and left alone. `ndt down --deep` kills whatever holds any
port of the table, including processes you did not start; use it only on a machine that is yours.
`ndt clean` stops nothing and deletes no logs. When it finds no bmv2 switch, Mininet host or switch, or
topo session, it clears a selected `--app` package (`app package cleared: <dir> ...`) and the telemetry
knob (above); while any of them is there, or a topo session could not be read, it keeps the package and
says so in one line that begins `kept the app package knob` (seen on a live fabric on 2026-12-18, with the
tutorials' `basic` exercise; the `ndt down` after it cleared the package; a topo session that could not be
read was not run on a live fabric).
`ndt clean` does not check veths, OVS bridges or namespaces, and nothing in `ndt`
removes `.test_run/`. `ndt status` counts leftover netem qdiscs in its `tc netem` row
(`N qdisc(s) still shaping -- leftover fault injection?`); `ndt down` removes them along with the
interfaces. `ndt down` clears the `--app` package in its `verify clean` step, whatever that step finds,
unless that step is itself refused because another `ndt down` is running (the teardown then ends with
rc 1 and prints nothing about the package); an `ndt down` refused by a guard (rc 5), or interrupted
before `verify clean`, leaves the package as it is, as it does the telemetry knob.

Links shaped with a bandwidth, which are every link of the OVS 128-host fabric and the links of an app
package whose `bandwidth_bps` is below 1000000000, are built with Mininet's TCLink and have an htb carrying
the limit as their root qdisc. On such a link, `tc qdisc add ... root netem` replaces the htb rather than
adding a layer, and a later `tc qdisc del ... root` restores the kernel's default qdisc, not the htb: the shaping
stays gone until `ndt down` and `ndt up` rebuild the links. Attach netem under htb's default class
(`parent <handle>:<default>` from `tc qdisc show`) and delete it at that same parent, as
`tools/test_workflow/faults.sh` does; on an unshaped link `root` is fine. A package link that sets
`delay_ms` already carries a netem (at the root when it has no bandwidth, under the htb when it has one),
and `faults.sh` refuses to add a second netem to any interface that has one.
`tools/test_workflow/qdisc_snapshot.sh save` before an injection and `diff` after it show whether the
qdisc tree came back unchanged.

### 4.10 Exit codes of `up`, `down` and `clean`

`ndt up`, `ndt down` and `ndt clean` share one set of exit codes. The right-hand column is what
`ndt help` prints for that code.

<!-- NDT-RC-TABLE:BEGIN
     Source: the up, down and clean blocks of `ndt help`. The right-hand column is copied from that
     output and tests/shell/test_manual_rc_table.sh checks it against the live help.
     Keep exactly one table of these codes in this guide. -->

| rc | Meaning | `ndt help` says |
|---|---|---|
| 0 | measured, and clean | `the teardown finished and the machine verified clean` |
| 1 | measured, and dirty | `something was MEASURED and is still there` |
| 3 | **nothing to measure**: an idle machine, a lab that was already down | `THERE WAS NOTHING TO JUDGE` |
| 5 | **a guard refused and the machine was not touched** | `A GUARD REFUSED and nothing was torn down` |
| 2 | usage error | `is a usage error` |

<!-- NDT-RC-TABLE:END -->

- 3 is not "clean". On an idle machine `ndt clean` prints `nothing to judge` and exits 3, and `ndt down`
  of a lab that is already down also exits 3 ("nothing was up to tear down"): tearing down ten
  switches and proving them gone, and there never having been a lab, are different statements.
- 5 means it did not look. The lab is claimed by somebody else, the claim declares `measuring=`, a
  measurement is running, an `ndt up`, `ndt down` or `ndt clean` from this checkout is still running, or
  `NDT_TOPO` names a model of a different network (another host count, or on P4 another wiring, switch names or hosts than the model the fabric is built from, 4.4). Nothing was done. `ndt clean` also answers 5 while an
  `ndt down` of this checkout is running, because that teardown's own processes would otherwise be listed
  as residue. Read
  who refused and wait, or, when it names a missing sudo grant or NTG's config, fix what it names; 5 is
  neither clean nor dirty.
- `ndt up` exits 5 for the same refusals, and also when `--app`'s pre-flight failed, when NTG's config
  names a mode NTG does not know or a hosts file that does not exist (4.7), and when `ndt up p4` cannot
  tell whether a topology session, or an OVS fabric under one, is running because a sudo call failed
  (3.2). It never exits 3. It exits 130, 143 or 129 when it was interrupted by INT, TERM or HUP (4.3).
- `ndt down` exits 1 also when a component's recorded ending was a fatal signal (SIGKILL, SIGABRT,
  SIGSEGV) from an earlier session. That record is delivered once; the next `ndt down` is green again.
  It exits 1 too when a component it stops is still running 10 s after SIGTERM: that component is
  killed, and `[1/3]` says it `did not stop cleanly`. Measured 2026-11-09 on a Debug build in a VM
  with no fabric, `stack.sh` saw the kernel gone 0.55 to 0.56 s after SIGTERM, with no controller and
  with one that accepts and never answers (it checks every 0.5 s); it was not measured on a fabric.
  `STOP_WAIT_TICKS` (half-second ticks, default 20) changes the wait; see `tools/test_workflow/README.md`.
  Read the `[1/3]` block, which names the component. A port held at `[1/3]` is not by itself a failed
  teardown: on a live P4 fabric it can only be naming the bmv2 ports about to be removed, so those
  ports are read again after `verify clean` and the rc follows the second reading.
- `ndt down` exits 1 as well when it found an app, or processes an app left behind, and did not stop them (4.9). An app that had already exited counts as stopped.
- The codes cover only these three verbs. `ndt status --check` (4.5), `ndt check` (4.5), `ndt apps
  orphans` and `ndt apps stop` (4.8) have their own, and the same number means something else there.

<!-- NDT-RESTORE-CRITERION:BEGIN
     The only place this guide says how to decide that a lab was restored. What the rc values mean
     is in the table above; tests/shell/test_manual_rc_table.sh checks this paragraph. -->

**Deciding that a lab was restored** takes three things:

1. **`ndt clean` returns 0 or 3.** Both mean restored; a lab that was just taken down has nothing to
   judge, which is 3.
2. **`orphans_verdict.sh` prints `VERDICT: CLEAN`.** Do not read the rc of `ndt apps orphans`: its
   codes are another set (4.8).
3. **`ndt status --check` agrees with the state at the start of your work.**

All three together mean restored.

- `ndt down` itself passes with rc 0 or 3 (3 means there was nothing to tear down when it started); rc 1 means it measured something dirty, which includes an app or what an app left running that it did not stop.
- `ndt clean` returning 1 means something is still there, so the lab is not restored.
- `ndt clean` returning 5 means a guard blocked it and it checked nothing: read who is blocking, wait for it to finish, then judge again. 5 is not a pass for any of the three.
- A telemetry knob that was there when your work started, one you wrote by hand included, is removed by the `ndt down` or `ndt clean` that finds the fabric gone (4.9): write the file again after the last of them (4.3) and run `ndt status --check` again. Until then three of its rows differ from the start: `telemetry` reports the file absent; `code` counts one file with uncommitted changes fewer and no longer lists it among those that can change behaviour; and `tree vs round` lists it under `left (now matches HEAD -- which is not the same as restored)`, because it was in the uncommitted set when the round was claimed.
- On P4, a check taken while the kernel is still up meets a rule `ndt` cannot date whenever an app's
  window holds one. The usual two: an app set a route for a host (it rewrites that host's entry in
  place); and, after a stop whose last writes `ndt` did not see finish (every stop `ndt down` makes, and
  an `ndt apps stop` that could not see them finish), any rule written through the API later in the same
  boot, which is listed under that app, also after `ndt down` and `ndt up`. Section 4.5 lists the others.
  Then `ndt status --check` lists `rules-in-window: N rule(s) could not be dated -- 'ndt apps orphans'
  lists each with its reason` among its problems and exits 1 (3 with no baseline), so it no longer agrees
  with item 3 if it exited 0 at the start; and `orphans_verdict.sh`, when nothing else was found, prints
  `VERDICT: NOT CHECKED -- N rule(s) could not be dated ...` and exits 3 (a blind process half, the usual
  answer for an app the lab helper started, makes it `NOT CLEAN` instead). Neither is a pass, and neither
  is a finding: `ndt` cannot tell whether such a rule is an app's, and `ndt apps orphans` lists each one
  with its reason. After `ndt down` the fabric's rules are gone: with no app process left the script
  prints `VERDICT: CLEAN -- the process half only; the network half was NOT checked (kernel down)` and
  exits 0, and `--check` exits 3 when `ndt down` removed the baseline (4.9). With the kernel up, a rule
  stops being listed under an app once that app is started again with `ndt apps <name>` (the start
  removes the record of its last stop), until an app sets a route again; and a window recorded before a
  reboot is never compared with later writes. On a live fabric on 2026-12-13 (bmv2, once on each of two
  fabrics) a check taken before `ndt down` read as this item says, and one taken after `ndt down`, on the
  fabric running the tutorials' `basic` exercise, read as it says too. That starting the app again ends the
  listing, and the case of a reboot, were not run on a live fabric.

<!-- NDT-RESTORE-CRITERION:END -->

Over a live fabric a plain `ndt clean` returns rc 1: it is asserting that the lab is gone, and the lab
is there. Use `ndt down` to take it away.

### 4.11 Reading `ndt status`: the lab block

```
lab
  claim          alice -- 80m left (until 18:39:09)
  note           experiment: LLDP detection time at 4 vs 128 hosts
  measuring      nothing
  code           07ae07c  +4 file(s) with uncommitted changes
```

| Row | How to read it |
|---|---|
| `claim` | see 4.2 |
| `note` | a sentence the owner left; `ndt up` rewrites it to `in use: ...` and `ndt down` to `down at ... claim kept` |
| `measuring` | whether an `iperf3 -c` or similar is running. Anything but `nothing`: do not tear down |
| `declared` | what the claim's `measuring=` says is running |
| `code` | commit and uncommitted files of this checkout; record the commit with every number |
| `knob baseline` | `host_count_override` now versus at `ndt claim`. `<n> == the value this round started with` (the round starts at `ndt claim`) is fine; `<n>, written by '<command>' at <time> this round` is a warning, not a problem: the file is still the one that `ndt up p4` command left, and the row names the `ndt up` command that wrote it (a note from an older `ndt` names only `ndt up p4`); `<n>, written by 'ndt up p4 --app'; the round started at <start> -- 'ndt down' puts it back` is the same warning while the file is still the one `ndt up p4 --app` wrote, whose count `ndt down` will put back; `NOT RESTORED` means the file is neither the value the round started with nor the file `ndt up p4` left (for example a hand edit, even of the same number that command wrote, or the value `ndt down` put back after `ndt up p4 --app` when that was not the round's starting value), and makes `--check` fail |
| `tree vs round` | which uncommitted files appeared or disappeared since the claim; informational |
| `prev claim`, `override` | the claim that was replaced or released, and the last `ndt up --force` |

The knob baseline lives in `.test_run/round.baseline`; `ndt release` moves it to `round.baseline.prev`.

### 4.12 Traffic and your own apps: `ndt ping`, `ndt python`

To keep pings running between Mininet hosts while an application works, and read their loss
afterwards:

```bash
ndt ping h1:h3,h3:h1 --for 60s --interval 0.02    # starts the streams and returns
# ... run the application ...
ndt ping wait                                      # waits for them to end, then prints each one's loss
```

Each `<src>:<dst>` pair is one stream of pings from host `<src>`. `<dst>` is a host name or an IPv4
address; a name gets its address from the model the last `ndt up` of this checkout recorded, so
after an `ndt down` (or for a fabric another checkout started) give the address instead
(`h1:10.0.3.3`). `--for` is how long (1 to 600 s, written `60`, `60s` or `2m`; 60 s by default),
`--interval` the gap between pings (0.01 to 10 s; 0.2 s by default), and each stream sends about
`for / interval` pings; at most 32 streams. `--wait` starts and waits in one command:
`ndt ping h1:h3 --for 10s --interval 0.01 --wait`. `ndt ping report` prints the last run at any time,
with `RUNNING` for a stream that has not ended.

It needs no `mininet>` prompt and no pane, so it works whichever prompt the topology holds (4.7),
and no grant beyond the helper's of 3.2: each stream is one `sudo -n ndtwin-lab host-ping <host>
<address> <count> <interval>` call (3.1), whose output `ndt` writes into
`.test_run/ping/<UTC stamp>.<pid>/`, files of yours.

Each stream gets one line. A loss figure is printed only from ping's own summary line
(`3000 sent  3000 received  0% packet loss`, or ping's own figure when packets were lost). A stream
that left no summary says `NOT MEASURED` and why, never `0%` or `100%`: sudo refused the helper (the
grant line is printed under it), the installed helper is older than this checkout and has no
`host-ping` verb (reinstall it, 3.1), the helper refused (for example `no Mininet host h9`), ping
itself printed no summary (for example `ping: connect: Network is unreachable`, exit 2), ping's
summary has no loss figure, the stream was killed before it ended, or the run's own files are
incomplete (a stream with no plan file). `ndt down` kills every ping on the machine (its `mn -c` does), so a stream it ends says it
was killed. When the fabric was taken down or rebuilt during the run, the
report says so under the numbers.

A line can also end with `(ended early: 5707 of 6000 sent)`. A stream stops at its time limit, `--for`
plus 5 s, and at a short interval `ping` does not keep the pace, so the line can say this although nothing
went wrong; the loss figure is of the pings that were sent. At `--interval 0.01` (bmv2, 2026-12-24),
streams that lost next to nothing sent about 5,700 to 5,940 of 6,000, and streams that lost 12 to 19 %
sent about 4,900.

Exit codes. Starting: 0 every stream started; 2 usage; 3 no topology is running (nothing started);
4 a stream could not start (each is named, the others run); 5 refused, nothing started: the lab is
claimed by somebody else, a measurement is running, an `ndt down` is running, or the topo session
could not be read. `--force` goes past the first two and is recorded as for `ndt up` (4.2).
`wait`, `report` and `--wait`: 0 every stream ended with ping's summary and lost nothing; 1 a
stream lost packets; 3 no run is recorded in this checkout; 4 a stream has no summary. 1 outranks
4, and every stream has its own line either way.

`ndt ping` was written for the P4 plane and has not been run on an OVS fabric.

To run a Python application against the SDK of this checkout without installing it:

```bash
ndt python my_app.py --dry-run
```

`ndt python` runs `python3` with `sdk/python` first on Python's path, so the app imports the SDK of
the kernel this checkout built rather than one installed elsewhere. Arguments, input and the exit
code are the app's. It refuses a `python3` older than 3.10, and runs nothing (exit 5). With `-I` or
`-E`, Python ignores the path. An editor or a debugger that needs the SDK too needs it installed, as
`sdk/python/README.md` says.

## 5. Troubleshooting

Logs are in `.test_run/logs/` of the checkout: `kernel.log`, `p4_proxy.log`, `ryu.log`,
`topo.log` (the topology session) and `app_<name>.log`. On every start `stack.sh` moves the previous
`kernel.log`, `p4_proxy.log` and `ryu.log` aside as `<log>.<timestamp>` and keeps the newest
`NDT_LOG_KEEP` (default 5) of them, deleting older ones. `ndt down` and `ndt clean` never delete a log
there; your own `/tmp/*.log` files are another matter (4.3).
`ndt status --check` lists, in one place, every state that makes a measurement untrustworthy.

| What you see | Why, and what to do |
|---|---|
| `refusing to build: the lab is claimed by <owner>` (rc 5) | somebody holds the claim. If it is yours, set `NDT_OWNER` to that name; otherwise wait or ask. `--force` only if you know it is finished |
| `set NDT_OWNER first ...` | export `NDT_OWNER` (4.2) |
| `refusing to build: 'sudo /usr/local/sbin/ndtwin-lab' does not act in this checkout` | the helper's `KERNEL_DIR` is another tree (3.3) |
| `helper: /usr/local/sbin/ndtwin-lab is not installed` | install it (3.1) |
| `sudo: <program> REFUSED` in `ndt status` | add the printed sudoers line (3.2) |
| `/etc/ndtwin-lab.conf was REFUSED and is NOT in use` | read the reason; fix ownership and mode or `sudo rm` it (3.3) |
| `kernel binary missing: build/bin/ndtwin_kernel` | build the kernel (2) |
| `proxy venv missing` or `P4 pipeline not compiled` | section 2, step 3 |
| `refusing to build: a port this bring-up needs is held by a process that is` (the message continues on the next line: `not part of this checkout's stack (nothing in .test_run/pids/ accounts for it).`) | something else owns the port. A stack started from another checkout counts as foreign here: take it down from that checkout with `ndt down`. For a stray nobody owns, `ndt down --deep` |
| `no P4 topology model in setting/ has <n> hosts` | 4.4 |
| `host count must be a multiple of 4 and at least 4` | `ndt up p4 <n>` constraint |
| `NDT_TOPO names a model of a different network` | unset `NDT_TOPO`, ask for the host count of a `setting/` model of the same network as `NDT_TOPO`'s, or (P4) make the file describe the network of the `setting/` model the refusal names (rc 5; 4.4) |
| `refusing to build: NTG does not know mode ...` or `refusing to build: the hosts file ... is not a file NTG can load` (rc 5) | NTG's config would stop the fabric after it came up (4.7): `ndt ntg custom_command` (or `cli`), or create the hosts file, then the same `ndt up` again |
| `--app is a P4 flag` / `--telemetry is a P4 flag` | you named the OVS plane (rc 2) |
| `ndt up` ends `forwarding NOT tested` | the line under it says why: sudo refused the helper (3.2), the installed helper has no `host-ping` verb (reinstall it, 3.1), or the helper refused the host |
| a power command on a bmv2 switch answers `500` | read the line above the kernel's `command failed` line in `kernel.log`; "P4 power control" in 3.2 says what each line means (program missing, grant missing, or the helper's own reason) |
| `[2/4]` or the topology never converges, and no log mentions a port | Ryu was not listening when Mininet started: start through `ndt up`, which starts Ryu first and waits for it. `ndt up` starts Ryu with its default listeners, 6653 and 6633. If you run your own Ryu, let it listen on both 6653 and 6633 (Ryu's default when `--ofp-tcp-listen-port` is not given): the 4-host layout connects to 6653 explicitly, only the 128-host layout probes 6653 then 6633, and OVS power-on reattaches a rebuilt bridge to `tcp:127.0.0.1:6633` |
| hosts cannot reach each other although everything looks right | Ryu loaded a model of another size (4.4); use `ndt up ovs4` (or `ndt up ovs`), which sets Ryu's model, instead of starting Ryu yourself |
| flows have no paths, or fewer destination paths than hosts imply | the kernel keeps reading the controller after it starts, so a switch, host, link or destination path the controller reports late shows up by itself; its longest read interval is 60 s, so allow about a minute. What is still missing after that is missing at its source. The kernel shows only the switches, hosts and links of its topology file, and `kernel.log` names a switch whose flow table it never got or a link the file lacks. A flow whose route runs through a switch that is powered off (`admin_state` `"off"` in `/ndt/get_graph_data`) or across a link known to be down has an empty `computed_path` by design. `kernel.log` names it once at INFO (`dpid <n> is powered off (admin_state off), so paths through it stay empty`, or `the link from dpid <n> port <p> is known to be down ...`), 15 s after the first pass in which any tracked flow's walk reached that switch or link, not 15 s after the power-off; gaps shorter than 30 s do not restart that count. That line was seen on a live fabric on 2026-12-18 (bmv2, a flow crossing the switch or link: 15.6 s after a power-off, 15.3 s after a declared link failure); the empty `computed_path` was read in one run that day; that gaps shorter than 30 s do not restart that count is not yet verified on a live fabric. For anything else the controller has not learned, read `ryu.log` or `p4_proxy.log` (for hosts on OVS see 4.5). `ndt up` waits for the controller to converge before it starts the kernel. If that wait runs out, `ndt up` says so (`did not converge within <N>s`, or `control plane never answered` when nothing answered) and starts the kernel anyway; allow about a minute as above, and if the `verify` step still fails, read the lines it prints. Run on a live fabric on 2026-12-06 (bmv2, `ndt up p4 4`, with the wait cut to 0 s): `ndt up` printed `did not converge within 0s` and `starting the kernel anyway`, went on to `[3/3] verify` and ended `up. ready`. Run on a live fabric on 2026-12-10 (bmv2, `ndt up p4 4`, with the wait cut to 10 s and its probes pointed at a closed port while the P4 proxy itself was up): `ndt up` printed `control plane never answered; slept 10s without confirming`, went on to `[3/3] verify` and ended `up. ready`. The OVS plane was not run on a live fabric. |
| `no lab sessions` although the fabric is running | `tmux` needs `TERM` to be set; `ndt` sets `TERM=dumb` itself. Set it when you call `sudo ndtwin-lab status` by hand |
| `an OVS fabric is running (N bridges) under the topo session` | `ndt up p4` will not tear an OVS fabric down for you: `ndt down` first |
| `pgrep -c simple_switch_grpc` returns 0 though switches run | the process name is cut to 15 characters in `/proc`; use `pgrep -cx simple_switch_g` or `ps -eo comm= \| grep -c '^simple_switch'` |
| `ndt status` shows `an 'ndt up' (pid N) was not verified ...`, or `ndt up` says `the lab has not been verified since: that fabric is rebuilt, not reused` | an earlier `ndt up` was killed, interrupted, stopped by a shell error or by the reader of its output going away, abandoned or could not finish its rollback, or came up and did not verify, so the lab has not been verified since (4.3). `ndt down` takes it down and removes the record; or run `ndt up p4` again, which rebuilds the fabric and, once it verifies, removes the record |
| `ndt up` says `a topo session is running that this bring-up did not see when it decided to build` (rc 5) | a topology session that this `ndt up` did not start is there: one started by a helper call run by hand, by a script that calls the helper, or by an older `ndt`. It is not this run's to stop, so it was left running. The files the bring-up had written are put back (on P4, over a fabric it had already taken down to build its own, `up.target` is cleared instead and the claim note says the fabric was replaced and not restored), and on OVS the Ryu it had started is stopped; the sweep of leftover processes that ran before `[1/3]` is not undone (`KNOWN-ISSUES.md`, G-65). `ndt status` shows that a session is there (it names no owner); end it where it was started (`sudo ndtwin-lab topo-stop` for one started by hand), then run `ndt up` again (4.3) |
| `ndt down` returns 5 | read the lines it prints: another claim, a declared measurement, a measurement in flight or another teardown. They name the owner and the command to retry |
| `ndt down` returns 1 and the fabric is gone | see the note on earlier sessions in 4.10; or an app, or processes an app left behind, were not stopped, which `[0/3]` names (4.9) |
| `ndt apps ...` says `viz is a JavaFX GUI and there is no display` | `viz` needs `DISPLAY` or `WAYLAND_DISPLAY` |
| nothing helps | `ndt status --check`, then the logs above |

**Do not**

- Use `pkill -f` or `pgrep -f`: the pattern matches the shell that runs it. Use `pgrep -x`, or put the
  command in a script file.
- Mix `ndt` with bare `ndtwin-lab` or `stack.sh`. `ndt` records what it starts in `.test_run/pids/`
  and bare commands do not, so `ndt down` cannot finish the job. If `ndt` itself is broken, the
  underlying steps are `sudo -n /usr/local/sbin/ndtwin-lab topo-start`, `bash tools/test_workflow/stack.sh up p4`,
  `... stack.sh wait`, `... stack.sh down`, `sudo -n ... topo-stop`; for OVS run `stack.sh up ovs` and
  `ovs-topo-start` in two terminals. Take it down yourself afterwards.
- Run `kill` or `pkill` inside a Mininet host: Mininet isolates only the network namespace, so the
  process id space is the machine's.
- Bring a link down with `ifconfig <iface> down` on bmv2: it stops forwarding for the whole switch. Cut
  one link with `tc netem loss 100%` on both ends, attached where `tools/test_workflow/faults.sh`
  attaches it: under htb's default class on a link shaped with a bandwidth, at `root` on an unshaped
  one. A link with a declared delay already has a netem, and `faults.sh` will not add another (4.9).
- Recompile the P4 pipeline while a fabric is up (4.6).

**Protecting bmv2's Thrift port.** bmv2's Thrift server (port 9090 + the switch's dpid, so
`9091-9100` for the shipped topologies) listens on every interface and cannot be told otherwise, and
anyone who reaches it can control the switch without a password. The gRPC ports (`30051-30060`)
listen on `127.0.0.1` only (`NDTWIN_BMV2_HOST`, see `p4_proxy/mininet/SPEC.md`). On a machine reachable
from other hosts, block new outside connections to the Thrift ports in a table of your own:

```bash
sudo nft add table inet ndtwin_guard
sudo nft add chain inet ndtwin_guard input '{ type filter hook input priority 0; policy accept; }'
sudo nft add rule inet ndtwin_guard input iifname != "lo" tcp dport 9091-9100 ct state new drop
```

An app package can use any dpid; for a largest dpid `D` widen the range to `9091-(9090 + D)`. While the
table exists these ports are blocked for every program (for example node_exporter on 9100). Check with
`sudo nft list table inet ndtwin_guard`; remove with `sudo nft delete table inet ndtwin_guard`. The
rules do not survive a reboot. To make them permanent put only this table in a file of its own
(for example `/etc/ndtwin-guard.nft`) and load it with `sudo nft -f` from a systemd unit, after
deleting the table; do not add it to `/etc/nftables.conf`, which usually starts with `flush ruleset`
and would remove the other host firewall rules (container networking, VPN) on reload.

## 6. Where to go next

- Your own P4 program: [2026-10-31_p4-app-guide.md](2026-10-31_p4-app-guide.md).
- The REST API and the Python client: [2026-01-02_ndt_api.md](2026-01-02_ndt_api.md),
  [sdk/python/README.md](../sdk/python/README.md).
- Checking a running stack against the API contract:
  `bash tools/test_workflow/run_layers.sh api p4 --traffic` (or `api ovs`).
- `ndt serve` starts a local HTTP API and web page over `up`, `down`, `status`, `claim`, `release`
  and `apps`, on 127.0.0.1 only, for one user; `ndt serve --help` lists its options and
  `tools/ndt_serve/README.md` describes the API.
- A defect you hit: search [KNOWN-ISSUES.md](KNOWN-ISSUES.md) for the message you saw. A message that names a code you cannot find there names a fixed defect: look it up in [FIXED-ISSUES.md](FIXED-ISSUES.md).

[Co-developed with claude code -- Adam]
