# ndt serve — a local HTTP API over `ndt`

[Co-developed with claude code -- Adam]

It serves one user on `127.0.0.1` only, with no login. Besides the API that drives `ndt` it
serves the live_cells grid with a guided walk through one cell, and a page at `/` -- see "The
page" below -- built on Web-GUI's stack (React, Vite, Tailwind, i18next), refreshing itself every
10 s.
Standard-library Python and a page that is built ahead of time and committed: running it needs
nothing installed; rebuilding the page needs Node (see "The page").

## Start

```bash
ndt serve --owner adam                    # the ndt verb: drives the ndt of its own tree
python3 tools/ndt_serve/serve.py --owner adam --ndt ~/.local/bin/ndt   # from a worktree
```

It prints where it listens, which `ndt` it drives (with its sha256), where the token is, and the
page's one-time URL -- or, when stdout is not a terminal, the 0600 file it wrote that URL to.
Options: `--port` (default 8765, `0` = any free port), `--ndt` (default `~/.local/bin/ndt` —
the main checkout's, the only tree `sudo ndtwin-lab` acts in), `--state-dir` (jobs; default
`~/.local/state/ndt-serve`), `--token-file` (default `~/.config/ndt-serve/token`), `--app-root`
(where `up --app` packages may live; default `<repo>/.test_run/packages`), `--read-timeout`
(a read-only ndt call, default 60 s), `--read-queue-wait` (how long a third read waits for one of
the two read slots before 503, default 30 s), `--max-connections` (default 32; more get an
immediate 503), `--max-waiters` (`?wait=` long-polls at once, default 4), `--nonce-ttl` (how long
a one-time page URL stays good, default 600 s), `--webgui-url` (where the page's Web-GUI button
goes, default `http://localhost:3000`; http or https with a host, nothing else -- checked at start).

Every job and every read runs the file `--ndt` resolved to **when the server started**;
`/health` reports `ndt_drift` if the symlink has been re-pointed or the file edited since.

Every `NDT_*` variable of the shell that starts it is dropped, and every `ndt` call carries
`NDT_OWNER=<owner>`. Stop it with Ctrl-C or SIGTERM; running jobs are not affected.

## The API (`/api/v1/`)

Outside `/api/v1/` there is only the page: `/`, `/app.js`, `/app.css` and `/manual.html`. Every
other path answers 404 -- `static/BUILD.json` and the page's sources under `web/` included.

| method | path | what runs | answer |
|---|---|---|---|
| GET | `/health` | nothing | owner, the ndt path and sha256 (and `ndt_drift`), app list, whether a job holds the slot. **The one route that needs no token** |
| GET | `/status` | `ndt status` | rc, `rc_class`, `meaning`, stdout/stderr decoded, and a `read` id whose bytes are kept |
| GET | `/status?check=1` | `ndt status --check` | same; this one is a verdict (0/1/3) |
| GET | `/apps` | `ndt apps status` | same, plus the app names ndt knows |
| GET | `/jobs[?limit=N]` | nothing | the last jobs, newest first |
| GET | `/jobs/<id>[?wait=S]` | nothing | one job; `wait` blocks up to S s (≤300) while it runs |
| GET | `/jobs/<id>/log/stdout\|stderr[?offset=&limit=]` | nothing | the raw bytes; `X-NDT-Log-Next-Offset` for polling |
| GET | `/reads/<id>/log/stdout\|stderr` | nothing | a read's output, byte for byte (the last 500 reads are kept) |
| POST | `/claim` `{"minutes":1..240,"note":"..."}` | `ndt claim M [note]` | 202 + job |
| POST | `/release` `{}` | `ndt release` | 202 + job |
| POST | `/up` `{"plane":"ovs"\|"p4","hosts":4\|128}` or `{"plane":"p4","app":"<dir>"}` | `ndt up ovs` / `up 4` / `up p4 [N]` / `up p4 --app <realpath>` | 202 + job |
| POST | `/down` `{}` | `ndt down` (never `--deep`, never `--force`) | 202 + job |
| POST | `/apps/<name>/start` `{}` | `ndt apps <name>` | 202 + job -- **only under your own claim**: inside the slot, `ndt status`'s claim line must be ndt's own form, whole, else 409 `claim` (ndt's apps verbs check no claim, so this server does) |
| POST | `/apps/<name>/stop` `{}` | `ndt apps stop <name>` | 202 + job -- only under your own claim, as `start` |
| GET | `/lab` | `ndt status` (plain) | the read, plus the `claim`, `measuring` and `declared` rows verbatim, `claim_is_yours` (ndt's own-claim form, whole), `measuring_is_nothing`, and `busy` (the job holding the slot). What the page confirms every write against |
| GET | `/measuring` | `ndt status --measuring` | the read, plus `/lab`'s `measuring` and `declared` rows verbatim and `measuring_is_nothing`, read by the same code (no `claim`). The page's probe while a measurement runs: ndt prints plain status's measuring rows alone, from the claim's measuring= and the process table -- no sudo, no request to the kernel, no OVS or bmv2 query (since 2026-10-01) |
| GET | `/meta` | nothing | the server's own tables: `up_hosts`, `max_claim_minutes`, `default_claim_minutes`, `max_note_chars`, `apps`, `owner`, `webgui_url` |
| POST | `/session` `{"nonce":"<key>"}` | nothing | the token, for a one-time key. **No token**; the `Origin` is required and must be this very origin (`http://` + the Host). A key is good once, for `--nonce-ttl` s, and only among the 8 newest |
| POST | `/session/new` `{}` | nothing | 201 + a new one-time page URL (`ndt serve url` calls this) |

**`{"dry_run": true}`** on `/up`, `/down`, `/claim`, `/release`, `/apps/<n>/start|stop`,
`/cells/<n>/run` and `/guided/<id>/next` answers 200 with the argv that write would run, its
`kind`, and how hard the page asks for a confirmation (`confirm`: `typed` or `plain`;
`needs_own_claim`) -- and runs, spawns and makes nothing. It is the only place the page gets an
argv from. Every other POST refuses the field.

A POST changes the lab, so it is a **job**: it returns at once with a job id, and only one job
may run at a time (409 `busy` names the one that does). A job runs under a detached runner and
keeps running if the server dies; a restarted server finds it again from disk.

**Every request but `GET /health` needs** the token in `X-NDT-Token` and -- if the client sends
an `Origin` -- this server's own origin; a POST also needs `Content-Type: application/json`.
The Host header must be `127.0.0.1:<port>` or `localhost:<port>`. No CORS header is ever sent.
Reads are gated too because a read is not side-effect free: `ndt status --check` POSTs three
lock probes to the kernel (ndt: lock_probe), and without the token any page in the browser could
start one with an `<img>`.

Two read-only ndt calls run at a time; a third waits up to `--read-queue-wait` seconds and then
gets 503. A read that runs past `--read-timeout` has its process group killed and answers
`rc_class: timeout`.

### curl

```bash
H='Host: 127.0.0.1:8765'; U=http://127.0.0.1:8765/api/v1
T="X-NDT-Token: $(cat ~/.config/ndt-serve/token)"; J='Content-Type: application/json'

curl -s -H "$H" -H "$T" $U/status | jq -r .stdout
curl -s -H "$H" -H "$T" -H "$J" -d '{"minutes":30,"note":"trying ndt serve"}' $U/claim
curl -s -H "$H" -H "$T" -H "$J" -d '{"plane":"ovs","hosts":4}' $U/up      # -> {"job":{"id":...}}
curl -s -H "$H" -H "$T" "$U/jobs/<id>?wait=300" | jq '.job | {state, rc, rc_class, meaning}'
curl -s -H "$H" -H "$T" $U/jobs/<id>/log/stdout
curl -s -H "$H" -H "$T" -H "$J" -d '{}' $U/apps/nsr/start
curl -s -H "$H" -H "$T" -H "$J" -d '{}' $U/down
curl -s -H "$H" -H "$T" -H "$J" -d '{}' $U/release
```

### The live_cells grid and the guided walk

The regression cells in `tools/test_workflow/live_cells/` are shown here so that a fix's red and
green can be seen directly. Everything is read from the tree of the ndt the
server drives; the cells are what `run_cells.sh --list` prints.

| method | path | what runs | answer |
|---|---|---|---|
| GET | `/cells` | `run_cells.sh --list` | the 11 cells, with CELLS.md's expected verdict and which fixtures exist |
| GET | `/cells/<name>` | same | one cell |
| GET | `/cells/<name>/old` | `<cell>.sh judge tests/fixtures/live_cells/<name>/old` | the **pre-fix red**: ASSERT rows, the CELL: line, whether the failing set equals `EXPECTED-FAILS`, `PROVENANCE.md` |
| GET | `/cells/<name>/new` | the same over `new/` | the first **green**, as it was the night of the fix |
| GET | `/cells/<name>/old/raw/<file>` | nothing | a raw file of the fixture (cannot leave it) |
| POST | `/cells/<name>/run` `{}` | `run_cells.sh --cell <name> --raw-root <state>/cells-raw/…` | 202 + job, in the one slot. A cell that needs the lab runs **only under your own claim**: inside the slot, `ndt status`'s claim line must be ndt's own form, whole -- `yours -- <n>m left (until HH:MM:SS)` -- else 409 `claim` (a foreign owner named `yours-x` is foreign; one named exactly `yours` ndt itself prints as yours). A claim that could not be read -- no read slot within `--read-queue-wait`, or `ndt status` stopped at `--read-timeout` -- is also 409 `claim`, and the note says which. A cell that writes shared state (`writes_shared_state` in `/cells`) needs `{"confirm_shared_state_write": true}`, else 400 |
| GET | `/cells/<name>/runs/<job>` | nothing | that run's ASSERT rows, and per row: red on old/, and now |
| GET | `/jobs/<job>/raw/<path>` | nothing | a raw file of a run (cannot leave its raw root) |
| POST | `/cells/<name>/guided` `{}` | nothing | 201 + a walk (a shared-state cell needs the same confirmation field) |
| GET | `/guided`, `/guided/<id>` | nothing | the walks; a walk's state is derived, a GET writes nothing |
| POST | `/guided/<id>/next` `{}` | the current step | the walk, one step further (or the same step again, if it was blocked) |
| POST | `/guided/<id>/verdict` `{"verdict":"green"\|"red","note":"..."}` | nothing | the operator's call; `next` refuses to make it |
| POST | `/guided/<id>/abort` `{}` | nothing | stops the walk, and says whether its claim is still held |

A run's `rc` is run_cells.sh's: 0 is PASS **or SKIP**, so the job carries `cell_verdict` (the
cell's own CELL: line) and `rc_class` `pass` / `skip`; 1 is `fail`; 2 is `harness` -- the harness
could not run, or the restore after the cell failed and **the lab is not restored**.

A walk, for a cell that needs the lab: `old → new → status → claim → run → release → compare →
verdict` (no status/claim/release for a `requires none` cell; no `new` where there is no new/).
Every step says where to look and what green looks like. The run step reads the claim again
inside the slot (another tab's walk may have released it). The lab is given back right after the
run -- judging reads the raw, not the lab. The walk's claim and release are the OWNER's: a walk
opened while you already hold the lab re-claims it and releases it at the end, so a claim you already held is not kept. A step that did not come out **blocks** the walk: a
refused claim never leads to a run, a failed restore never leads to a release. The verdict is
the operator's.

```bash
G=$(curl -s -H "$H" -H "$T" -H "$J" -d '{}' $U/cells/up_target_names_a_readable_model/guided | jq -r .walk.id)
curl -s -H "$H" -H "$T" -H "$J" -d '{}' $U/guided/$G/next | jq '.walk.steps[.walk.current]'   # repeat
curl -s -H "$H" -H "$T" "$U/guided/$G" | jq '.walk.steps[] | {step, state, look_at}'
curl -s -H "$H" -H "$T" -H "$J" -d '{"verdict":"green","note":"h4nl_* all flipped"}' $U/guided/$G/verdict
```

## The page

`http://127.0.0.1:<port>/`, served by the server itself: four fixed
files from `tools/ndt_serve/static/` -- the page, its script, its stylesheet and the manual
(`/manual.html`, in Chinese) -- read once at start, served with no token and running nothing.
Every answer carries a Content-Security-Policy that allows no inline script, no other origin and
no frame.

**Where it comes from**: a React app in `tools/ndt_serve/web/`, built by Vite into
`static/` and committed, so the server needs no Node. `static/BUILD.json` records the sha256 of
every source and built file; `tests/python/test_ndt_serve_web.py` checks it without Node, and
`tests/shell/rebuild_ndt_serve_web.sh` rebuilds from the lockfile and compares byte for byte.
To change the page:

```bash
cd tools/ndt_serve/web
JOBS=1 LOCK_WAIT=10800 ../../build_guard/guarded_build.sh npm ci --ignore-scripts   # once
JOBS=1 LOCK_WAIT=10800 ../../build_guard/guarded_build.sh npm run build            # writes ../static
```

Node v24.20.0 / npm 11.19.0 (`BUILD.json` names them; the rebuild gate refuses others).
`web/THIRD_PARTY.md` lists what was taken from Web-GUI.

**Getting in**: the URL the server starts with carries a ONE-TIME key in its `#fragment`
-- never the token. The page wipes the fragment from the address bar first, then trades the key
for the token (`POST /session`) and keeps the token in memory only: not in storage, a cookie or
the page. Reloading the page ends the session; for a new URL:

```bash
ndt serve url          # or: python3 tools/ndt_serve/serve.py url [--token-file F]
```

It reads the token file and `serve.json` beside it, and sends the token only after checking that
the pid `serve.json` names is the process listening on its port.

**What it shows**: A. the lab (`/lab`, the claim and measuring rows verbatim, the whole
`ndt status`, the `ndt_drift` warning); B. claim / release / up / down; C. the apps; D. the jobs,
with a live log while one you opened runs -- re-read every 2 s from its file, never by running
ndt, and stopped when the job ends, when you close the view, and while the page is hidden; E. the
cells, old/ and new/, runs and walks.
**It refreshes itself every 10 s**: one read of `/lab`, `/apps`, `/health` and `/jobs` -- two
ndt calls (plain `ndt status`, `ndt apps status`). Measured on 2026-12-18 on a VM set up from the
user guide, without ptrace (the `/proc/stat` process count around a round minus an equal idle
window, sudo through a logging shim, 7 rounds each; the raw counts are not kept in this
repository): with the lab idle a round is about 599 tasks and 9 `sudo` (7 + 2, one of them
`sudo -n -l`) in about 1.5 s; with `ndt up p4 4` up and a ping stream running, about 719 tasks and
8 `sudo` (6 + 2, one of them `sudo -n -l`) in about 1.2 s. With the kernel up, plain `ndt status`
also sends it one `GET /ndt/get_graph_data` (curl, 5 s cap). Every `sudo` is a list or status call.
The next read is armed only when the last one has finished, so it is at most six rounds a minute
(about five, with those rounds).

While the last read said measuring is not `nothing` or a measurement is declared, it pauses, and a
probe reads `/measuring` alone once every 60 s (since 2026-09-28; since 2026-10-01 the probe asks only
whether anyone is measuring). That is `ndt status --measuring`: plain status's `declared` and
measuring rows alone, printed by the same ndt function, which reads the claim file and the process
table -- no `sudo`, no request to the kernel, no OVS or bmv2 query. Measured the same way on an
idle lab: about 12 tasks (9-24) in 0.14 s, 0 `sudo`, 0 curl; 17 tasks with a declared measurement.
The measuring state was not measured; from the code, it adds one more process-table scan
(`mn_count`) and still no `sudo` or curl, and `tests/shell/test_ndt_status_measuring.sh` pins the
no-`sudo`, no-curl half with shims in eight fixture states. The probe before it was a plain
`ndt status`: 564 tasks, 6 `sudo` and one graph request per probe while measuring.

The probe that reads nothing measuring and nothing declared brings the 10 s refresh back. A probe
that lands in the gap between two runs of an undeclared measurement therefore resumes it, and one
full round (about 719 tasks and 8 `sudo`, measured as above, and one graph request) can fall inside the next run
before a read sees it measuring again; a declared measurement keeps the page paused throughout.
The "refresh now" button reads everything at any time. While the page is hidden nothing is read,
probe included. The probe changes nothing the tabs show: the top bar's "last read" is the last
full read, and while paused a "last probe" time stands beside it.

**Every write goes through one dialog**: it reads `/lab` again, asks the server for the argv
(`dry_run`), and shows the argv, the claim row and the measuring row. Cancel has the focus, Enter
does not confirm, and Confirm works once. `up`, `down` and a cell that needs the lab ask for a
typed word, and so does every write while measuring is not `nothing`. Where the server says a
write needs your claim, Confirm stays off with "claim first" until the claim is yours.
Behind the page, who refuses: `up` and `down` under somebody else's claim -- ndt (rc 5; with no
claim at all ndt lets them run, so there the page is stricter than ndt); an app start/stop and a
lab cell's run unless the claim is yours -- this server (409 `claim`), because ndt's apps verbs
check no claim at all. The typed word and the focus rules are the page's alone.

## Reading an answer

`rc` is always the integer `ndt` exited with. `rc_class` and `meaning` are a per-verb reading
of it. For `up`, `down` and `status --check` it is taken from `ndt help`; for plain `status`,
`claim`, `release` and the `apps` verbs `ndt help` says nothing, and the table was read from
ndt's code -- `verbs.RC_SOURCE` names that code by function and by its text, and a test holds
both kinds to the real ndt:

| rc_class | means |
|---|---|
| `ok` | the verb did what it says and verified it |
| `report` | plain `ndt status`: a report was printed and **nothing was judged** |
| `dirty` | ndt looked and did not like what it found (`up`/`down` rc 1) |
| `refused` | a guard said no and **nothing was done** (`up`/`down` rc 5, `claim`/`release` rc 1) |
| `nothing` | there was nothing to act on (`down` rc 3, `status --check` rc 3, `apps stop` rc 2) |
| `usage` / `failed` / `signal` / `timeout` | as named |
| `unknown` | an rc this table does not have, or a job whose rc was never recorded |

`refused` and `dirty` are never folded together: they are different questions (ndt help,
"1 AND 5 ARE DIFFERENT QUESTIONS").

Job `state`: `running`, `finished`, `orphaned` (the runner died, `ndt` is still running — it
still holds the slot), `lost` (it ended and nobody recorded its rc).

## Tests

```bash
python3 tests/python/test_ndt_serve.py        # against a stub ndt (RcProvenance reads the real ndt), no lab
python3 tests/python/test_ndt_serve_cells.py  # against a stub grid, no lab
python3 tests/python/test_ndt_serve_gui.py    # the page's server side
python3 tests/python/test_ndt_serve_web.py    # BUILD.json, a lint of the built files and of web/src
bash tests/shell/mutate_ndt_serve.sh          # 198 named mutations, each must redden its case (the G series covers the page)
# ndt's side of the probe: `ndt status --measuring` against plain status, and no sudo or curl
bash tests/shell/test_ndt_status_measuring.sh
bash tests/shell/mutate_ndt_status_measuring.sh   # 14 named mutations
# Node, only under the build guard: rebuild the page from its lockfile and compare with static/
bash tests/shell/rebuild_ndt_serve_web.sh
# the page in a real browser: headless Chrome, only under the build guard (it skips elsewhere)
JOBS=1 LOCK_WAIT=10800 tools/build_guard/guarded_build.sh python3 tests/browser/test_ndt_serve_page.py
bash tests/shell/mutate_ndt_serve_page.sh   # bare: it takes the guard itself, per build and per Chrome
```
