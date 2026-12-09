# Ring rehearsal on a scratch instance

`backend/src/devtools/ring_rehearsal.py` pushes synthetic ring records through the real upload path, the same HTTP
endpoints the phone app uses, into a **scratch** instance. A scratch instance is a second data directory with its own
server on its own port. (Ring design v3, section J and work package WP8; amendment 1, J-1.) The records come from
`backend/src/devtools/synthetic_ring.py`. They are seeded and invented: no real data, nothing from Oura's scoring.

The tool only works against a scratch instance:

- `prepare` and `run` refuse a data directory whose `instance_role` marker does not say `scratch`.
- They also refuse the default data directory (`~/.local/share/CrackedOura` on Linux,
  `~/Library/Application Support/CrackedOura` on macOS), and its fallback `~/.cracked_oura`, **even when its marker
  says scratch**. Paths are compared after `~` and symlinks are resolved.
- `run` first asks the server at `--url` for its role (`GET /api/ring/v1/status`). It continues only when the answer
  is `scratch`. A server that answers anything else gets that one request, and never a device token.
- There is **no option to post to the live instance**.

## Commands

Run everything from the repository root. Pick an uncommon port and a scratch directory; this page uses 27537 and
`/tmp/ring-scratch`. Put `CRACKED_OURA_DATA_DIR` on every `cli` and server command line: without it, the backend
opens the default (live) data directory. The rehearsal tool takes `--data-dir` instead.

```text
# 1. A scratch data directory and two device tokens (each token is printed once; keep both)
CRACKED_OURA_DATA_DIR=/tmp/ring-scratch backend/venv/bin/python -m backend.src.cli ring init-role scratch
CRACKED_OURA_DATA_DIR=/tmp/ring-scratch backend/venv/bin/python -m backend.src.cli ring add-device rehearsal
CRACKED_OURA_DATA_DIR=/tmp/ring-scratch backend/venv/bin/python -m backend.src.cli ring add-device rehearsal-second

# 2. Prepare, with no server running on that directory
backend/venv/bin/python -m backend.src.devtools.ring_rehearsal prepare --data-dir /tmp/ring-scratch

# 3. Start the scratch server in the background of this shell (stop it with `kill %1`), with a launch token that
#    `run` uses to read the dashboard's endpoints
REHEARSAL_TOKEN=$(backend/venv/bin/python -c 'import secrets; print(secrets.token_urlsafe(32))')
CRACKED_OURA_DATA_DIR=/tmp/ring-scratch CRACKED_OURA_PORT=27537 CRACKED_OURA_API_TOKEN=$REHEARSAL_TOKEN \
    backend/venv/bin/python -m backend.src.api.main &

# 4. Run the rehearsal
CRACKED_OURA_API_TOKEN=$REHEARSAL_TOKEN backend/venv/bin/python -m backend.src.devtools.ring_rehearsal run \
    --data-dir /tmp/ring-scratch --url http://127.0.0.1:27537 \
    --token cor1_… --second-token cor1_… --nights 5
```

`CRACKED_OURA_PORT` (and `CRACKED_OURA_HOST`, default 127.0.0.1) exist: they set the address of
`python -m backend.src.api.main` (`backend/src/api/main.py`, module docstring and `_port`). The server takes the
data directory's server lock before it starts, so only one server can run per directory.

`prepare` sets `CRACKED_OURA_DATA_DIR` itself from `--data-dir`, before it imports any backend module, because
`backend/src/database.py` fixes the database path when it is first imported. It refuses unless the marker says
`scratch`. It takes the server lock with `role.take_server_lock()`, so it cannot run while a server uses the
directory. Then it imports the synthetic export and authorises `SYNTHETIC0001` in-process with
`store.authorise_ring` (and registers it; see the first point below).

`run` never imports the database module and writes nothing to the database. It registers the ring
(`PUT /api/ring/v1/rings/SYNTHETIC0001`) and uploads every batch (`POST /api/ring/v1/batches`) over HTTP. Then it
prints `PASS` or `FAIL` for each check and a `RESULT:` line, and exits 0 only when every check passed. Exit 2 means
it refused.

### Where this differs from the commands of J-1

- **The first registration happens in `prepare`, not over HTTP** (decided by the project lead). J-1 has `run`
  register the ring over HTTP, but the server would then set the ring's start to *now*, and a synthetic series in
  the past would lie wholly before it and decode to nothing. So `prepare` registers `SYNTHETIC0001` in-process
  with a past server clock C, and `run`'s `PUT` is an update that must leave the start unchanged. First
  registration over HTTP is covered by WP1's tests (`backend/tests/test_ring_api.py`), not by the rehearsal.
- **How C and the series are chosen.** C is 00:00 UTC 14 days before the first `prepare`. It goes into
  `store.authorise_ring` and `store.register_ring` through their `now_ms` parameter, and the zone is
  Europe/Lisbon. A later `prepare` reuses that ring. It refuses a `SYNTHETIC0001` registered any other way (another
  start, another zone, or one authorised with `cli ring authorise`) and never registers it again. `run` reads the
  start with `GET /api/ring/v1/rings/SYNTHETIC0001` and prints C, the start and the series' range. It generates
  the series from one hour after the start, so the same `--nights` always gives the same batches. `run` refuses,
  before it uploads anything, when the series would end after now: 13 nights fit, or 14 late in the (UTC) day.
  Use **one `--nights` value per data directory**. Batch ids depend on the seed and the session, so another value
  sends the same batch ids with other contents (`409 batch_conflict`), and records already stored never make the
  ring pending again.
- **The synthetic export** ends 2 days before the ring's start (60 days of it), so the ring's days are ring-only
  days, and Today opens on one of them. `prepare` writes the import's rows and the ring's own tables
  (`ring_device`, `ring_timezone`). Only the decoder writes ring rows into the shared tables (amendment 10, N16-1).
- **`--second-token`** is the second device token, needed for the "new = 0" check.
- **`CRACKED_OURA_API_TOKEN`** must hold the launch token the server was started with. The Today and Sleep checks
  read the dashboard's own endpoints, and a device token is valid only under `/api/ring/v1/`. The role check uses
  the launch token too, so a device token is never sent to a server before it has answered "scratch".

## The checks of `run` and what each proves

| Line | What it proves |
|---|---|
| the server reports role "scratch" | the server at `--url` uses a data directory marked scratch (A5). Nothing else is sent before this |
| registration over HTTP answers 200 and is an update | endpoint 3 works with a device token, and a registration never moves an existing start or its registration time |
| every batch answers 200 | the generator's ORB1 bodies pass the real parser, the size and rate limits and the store, phone and second device alike |
| re-posting a batch gives "duplicate" | a retried upload (same batch id, same bytes) is answered 200 `duplicate` and stores nothing (`new = 0`) |
| a second token posting the same records gives new = 0 | a second device re-uploading every record from cursor 0, in batches of its own, adds no record: the raw store keys records by their identity, not by device or batch |
| status shows pending | an upload marks the ring for decoding (`decode.pending` in `GET /api/ring/v1/status`) |
| status then shows last_ok, decode.pending false | the server's decode loop picked the ring up and finished a run that covered every upload (`decode.last_ok_at_ms` after the last upload's `server_time_ms`, `last_error` null). It ticks every 30 s; `run` waits up to 180 s |
| Today opens on the newest ring day | `GET /api/day/latest`, the request the Today page makes with no day in its URL (`frontend/src/pages/TodayPage.tsx`, `dayQ`), answers the local date of the last synthetic night's end |
| Today shows the ring tiles of F3 | the same response's `metrics`: HRV, lowest heart rate, total sleep, efficiency and latency are filled. Deep sleep, REM, breathing rate, steps and Oura's temperature deviation are empty, and so are the three Oura scores. The temperature tile's stand-in, `body.skin_temp_deviation`, is empty for the first 7 ring nights and filled from the 8th (`frontend/src/components/today/data.ts`, `backend/src/raw_metrics.py`) |
| Sleep shows the ring night with its two charts | `GET /api/nights/latest`, the Sleep page's request (`frontend/src/pages/SleepPage.tsx`, `nightQ`): the main session is the ring's (`ring-SYNTHETIC0001-…`), on the newest ring day, and its `heart_rate` and `hrv` series, the two lines of the night chart (`NightPanels.tsx`), are not empty |
| Sleep shows "Stages are not available for this night." | the main session's deep, REM and light durations are all null. That is the condition under which `StageBreakdown.tsx` shows that text instead of percentages |

The Today page also calls `GET /api/nights/{day}`, `/api/insights/baselines`, `/api/insights/anomalies` and
`/api/insights/summary`, and the Sleep page `GET /api/day/{day}` and `/api/insights/baseline-series`. `run` does
not check those.

### In the browser

The checks above read the data the pages read. To see the pages themselves:

1. Build the web UI once: `cd frontend && npm run build`. The server serves `frontend/dist` at `/`.
2. Set a password for the scratch instance (it prompts):
   `CRACKED_OURA_DATA_DIR=/tmp/ring-scratch backend/venv/bin/python -m backend.src.cli set-password`.
3. Open `http://127.0.0.1:27537/` on the same machine and log in.
4. **Today**: it opens on the newest ring day, the date `run` printed. The tiles for HRV, lowest heart rate,
   total sleep, efficiency and latency have values. Deep sleep, REM, breathing rate, steps and temperature are
   empty (temperature is filled from the 8th ring night), and so are the three scores.
5. **Sleep**: the night chart shows the heart-rate and HRV lines and no stage band. The stage card reads
   "Stages are not available for this night." with the totals it has.

## The re-import check

Re-importing the synthetic export must leave every ring row unchanged. Every ring row means the raw store, the
ring's own tables, and the readings and sessions the decoder wrote. On a ring that has readings, `prepare`
imports an export that runs up to the ring's newest day. So this import overlaps every ring reading, and that
overlap is what exercises the import guard (WP4). `prepare` prints the ring rows' count and digest before the
import and a `PASS`/`FAIL` line after it.

```text
# after `run` passed: stop the server (kill %1), then
backend/venv/bin/python -m backend.src.devtools.ring_rehearsal prepare --data-dir /tmp/ring-scratch
#   prepare: ring rows before the import: N, sha256 X.
#   PASS  the re-import left every ring row unchanged (N rows, sha256 X)

# start the server again (step 3), wait at least 60 s (two decode ticks), stop it, and prepare once more:
backend/venv/bin/python -m backend.src.devtools.ring_rehearsal prepare --data-dir /tmp/ring-scratch
#   prepare: ring rows before the import: N, sha256 X.      <- the same N and X: the restart changed nothing
```

After the re-import the export's days overlap the ring's. The status then shows `export_rows_after_cutover` above
zero, and the dashboard mixes the two sources on those days. That is expected: do this check last.
`backend/tests/test_ring_rehearsal.py` automates it.

## Crash safety (step c)

The server is killed between batches, and during a decode. After a restart, the ring tables and the reading rows
must match an uninterrupted run. `backend/tests/test_ring_rehearsal.py` does this with real server processes on
copies of one prepared directory, killed with SIGKILL: between batches (after half of them), and during a decode
(after the decode's chunk is committed and before the run's last transaction). It compares every ring row with the
uninterrupted run, leaving out only the columns that hold the server's clock or run counters.

By hand, prepare once and copy the directory twice **before any server has run on it**, so that all three share
the ring's start, the export and the tokens:

```text
backend/venv/bin/python -m backend.src.devtools.ring_rehearsal prepare --data-dir /tmp/ring-scratch
cp -a /tmp/ring-scratch /tmp/ring-scratch-b
cp -a /tmp/ring-scratch /tmp/ring-scratch-d
```

Run the uninterrupted rehearsal on `/tmp/ring-scratch` as above, and stop its server. Each kill below kills the
server listening on port 27537 with SIGKILL:

```text
server_pid() { ss -ltnp | grep '127.0.0.1:27537 ' | grep -o 'pid=[0-9]*' | cut -d= -f2; }
kill -9 $(server_pid)
```

**Between batches.** Start a server on `/tmp/ring-scratch-b` (step 3 with that directory). Start `run` against it,
and kill the server while the batches are going up, within a second or two. `run` then reports FAIL for the
batches after the kill and for the checks after them. Start the server again and run `run` again. Every batch
answers 200 (those stored before the kill as `duplicate`), and every check passes.

**During a decode.** In another terminal, start this loop first. It waits until a decode run has committed
readings but has not finished, and then kills the server:

```text
server_pid() { ss -ltnp | grep '127.0.0.1:27537 ' | grep -o 'pid=[0-9]*' | cut -d= -f2; }
until python3 -c 'import sqlite3, sys
c = sqlite3.connect("file:/tmp/ring-scratch-d/oura_database.db?mode=ro", uri=True, timeout=1)
rows = c.execute("SELECT COUNT(*) FROM heart_rate WHERE ring_id IS NOT NULL").fetchone()[0]
done = c.execute("SELECT last_batch_pk >= (SELECT MAX(id) FROM ring_upload_batch) FROM ring_decode_state").fetchone()
sys.exit(0 if rows and done and not done[0] else 1)' 2>/dev/null; do sleep 0.01; done; kill -9 $(server_pid)
```

Then start a server on `/tmp/ring-scratch-d` and `run` against it. The decode runs at the decode loop's next tick
after the uploads, within 30 s, and the loop kills the server during it. `run` then reports FAIL from the last_ok
check on. Start the server again: its first tick decodes again from the ring's start. Wait until the status shows
`decode.pending` false:

```text
curl -s --noproxy '*' -H "Authorization: Bearer $REHEARSAL_TOKEN" http://127.0.0.1:27537/api/ring/v1/status \
    | python3 -c 'import json, sys; print(json.load(sys.stdin)["rings"][0]["decode"]["pending"])'
```

**Compare.** Stop the servers and run `prepare` on each of the three directories. The
`ring rows before the import: N, sha256 X` lines must be equal. (Each `prepare` then also does the re-import
check.)

## Not covered here

- **Step d**, the phone's debug-only button that posts one generated batch through the real upload client to the
  scratch instance, behind a second nginx server block, is a later step: it is iOS and deployment work. That
  button checks for role "scratch" first. This tool has no option to post to the live instance.
- **What cannot be proven before the ring is reset** (design v3 J, line 1714): the reply of a reset ring to the
  keyless probe, bonding, the install, authenticated fetch, and most of the measurements of M. This rehearsal
  also does not prove the following:
  - real ring records: the synthetic bodies are built by the same encoders the decoders read, and only the ported
    open_oura vectors are real;
  - the phone's upload client and its retries;
  - the nginx, TLS and client-certificate path: device tokens of a live instance are bound to a certificate
    fingerprint that nginx sets, and the scratch tokens here have none;
  - a registration over HTTP that sets a fresh ring's start (see "Where this differs" above);
  - a real ring's clock drift.
