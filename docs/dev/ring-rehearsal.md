# Ring rehearsal on a scratch instance

> **Project research, done once. Owners skip this.** The owner's guide is [setup.md](../setup.md).
> An owner with another model or firmware follows this page instead of skipping it.

`backend/src/devtools/ring_rehearsal.py` pushes synthetic ring records through the real upload path, the same HTTP
endpoints the phone app uses, into a **scratch** instance. A scratch instance is a second data directory with its own
server on its own port. (Ring design v3, section J and work package WP8; amendment 1, J-1.) The records come from
`backend/src/devtools/synthetic_ring.py`. They are seeded and invented: no real data, nothing from Oura's scoring.

The tool only works against a scratch instance:

- `prepare` and `run` refuse a data directory whose `instance_role` marker does not say `scratch`.
- They also refuse the default data directory (`~/.local/share/CrackedOura` on Linux,
  `~/Library/Application Support/CrackedOura` on macOS), and its fallback `~/.cracked_oura`, **even when its marker
  says scratch**, and any directory inside them. Paths are compared after `~` and symlinks are resolved.
- They refuse a data directory that holds a symbolic link anywhere in it (the database, its journals, the marker, the
  export's zip, a subdirectory, any file) or a file with a second hard link. Through either, a file the backend
  writes could belong to another directory, the live one included. This is checked before any backend module is
  imported. `--data-dir` itself must be the directory, not a symbolic link to it.
- The tool itself opens three files with `O_NOFOLLOW`: the marker, each time the tool reads the role itself;
  `ring_devices.json`, in `run`'s token check; and the export's zip, which `prepare` writes to a new file
  created with `O_EXCL` and `O_NOFOLLOW` (`tempfile.mkstemp`) and removes after the import. Every other file in the
  directory is opened by path, following links:
  - the lock, by `role.take_server_lock` (`O_CREAT`);
  - the marker, when the backend reads it again (`role.read_role`);
  - the database and its journals, by `database.py` and SQLite;
  - the database, by `run`'s read-only view;
  - the export's zip, read again by path by the import (`sync.ingest_export`);
  - `last_import_report.json.tmp` and `import_state.json.tmp`, written by the import with `O_CREAT` and `O_TRUNC`
    before each is renamed into place.
  Only the link scans protect those files. `prepare` scans before the lock, after it, and before each write;
  `run` scans once, at its start.
- `prepare` repeats every check after it takes the server lock and again before each write (the import and the
  ring's registration). It holds the lock until it exits.
- `run` first asks the server at `--url` for its role (`GET /api/ring/v1/status`). It continues only when the answer
  is `scratch`. A server that answers anything else gets that one request, and never a device token.
- `run` never follows a redirect. Any 3xx answer stops the tool, so a token goes only to `--url`. `--url` must be
  `http://HOST:PORT` and nothing else: no credentials, path or query.
- The tool never prints a response body or a request header. From an error it prints only the HTTP status and the
  server's short error code. A value from a response is printed only as a number or a short word, and as `?` when
  it holds 8 or more consecutive characters of a credential the tool was given. As a second safeguard, every line
  it prints, argument errors included, passes through a filter that masks the launch token, both device tokens and
  anything that looks like a token (`cor1_…`, `Bearer …`) as `***`.
- There is **no option to post to the live instance**.

Accepted limits, by the project lead's ruling:

- A process that is actively racing the tool can swap a link in between the last scan and the backend's open of the
  lock or the database. The checks are meant for a link left there by accident.
- Binding check 1 (below) calls private helpers of `backend/src/ring/devices.py` (`_parse_token`, `_parse_bytes`,
  `_entry_accepts`), so that it reuses the backend's own token check. A test fails if their behaviour changes.
- Bind mounts are not detected. A bind mount is not a link, so the scans cannot see one inside the directory.
- The default directory is recognised by its exact spelling. On a file system that ignores letter case (macOS by
  default), a spelling in other case would not be; the tool is meant for the Linux server.
- Free-text server fields are never printed: not an error's detail, and not the decoder's `last_error`. The tool
  says only that `last_error` is set, so read it from `GET /api/ring/v1/status`.

## Commands

Run everything from the repository root. `$PY` is the backend virtualenv's python. `backend/venv` exists only in
the checkout where it was created, so in another checkout or worktree set `PY` to that venv's absolute path. Pick an
uncommon port and a scratch directory; this page uses 27537 and `/tmp/ring-scratch`. Put `CRACKED_OURA_DATA_DIR` on
every `cli` and server command line: without it, the backend opens the default (live) data directory. The rehearsal
tool takes `--data-dir` instead.

```text
# 0. The python of the backend's virtualenv (an absolute path when the venv is in another checkout)
PY=backend/venv/bin/python

# 1. A scratch data directory and two device tokens (each token is printed once; keep both)
CRACKED_OURA_DATA_DIR=/tmp/ring-scratch $PY -m backend.src.cli ring init-role scratch
CRACKED_OURA_DATA_DIR=/tmp/ring-scratch $PY -m backend.src.cli ring add-device rehearsal
CRACKED_OURA_DATA_DIR=/tmp/ring-scratch $PY -m backend.src.cli ring add-device rehearsal-second

# 2. Prepare, with no server running on that directory
$PY -m backend.src.devtools.ring_rehearsal prepare --data-dir /tmp/ring-scratch

# 3. Start the scratch server in the background of this shell (stop it with `kill %1`), with a launch token that
#    `run` uses to read the dashboard's endpoints
REHEARSAL_TOKEN=$($PY -c 'import secrets; print(secrets.token_urlsafe(32))')
CRACKED_OURA_DATA_DIR=/tmp/ring-scratch CRACKED_OURA_PORT=27537 CRACKED_OURA_API_TOKEN=$REHEARSAL_TOKEN \
    $PY -m backend.src.api.main &

# 4. Run the rehearsal
CRACKED_OURA_API_TOKEN=$REHEARSAL_TOKEN $PY -m backend.src.devtools.ring_rehearsal run \
    --data-dir /tmp/ring-scratch --url http://127.0.0.1:27537 \
    --token cor1_… --second-token cor1_… --nights 5
```

`CRACKED_OURA_PORT` (and `CRACKED_OURA_HOST`, default 127.0.0.1) exist: they set the address of
`python -m backend.src.api.main` (`backend/src/api/main.py`, module docstring and `_port`). The server takes the
data directory's server lock before it starts, so only one server can run per directory.

`prepare` sets `CRACKED_OURA_DATA_DIR` itself from `--data-dir`, before it imports any backend module, because
`backend/src/database.py` fixes the database path when it is first imported. It refuses unless the marker says
`scratch`. It takes the server lock with `role.take_server_lock()`, so it cannot run while a server uses the
directory: it then refuses with exit code 2 (exit code 1 means the re-import check failed). Then it imports the
synthetic export and authorises `SYNTHETIC0001` in-process with `store.authorise_ring` (and registers it; see the
first point below). Importing `database.py` creates an empty `oura_database.db` when there is none, before the
lock is taken. It is created in `--data-dir`, whatever `CRACKED_OURA_DATA_DIR` said before, and never in the
default directory (tested with a fake HOME). The one exception is a race again: if the directory vanished after
the checks and could not be created again, `paths.py` would fall back to `~/.cracked_oura`.

`run` never imports the database module and writes nothing to the database. **`run` proves the server uses
`--data-dir` or a copy of it**, before it sends anything but the role request:

1. both `--token` and `--second-token` are devices in that directory's `ring_devices.json`, read-only, checked
   with the backend's own token parsing and hash comparison (`backend/src/ring/devices.py`);
2. the server accepts both tokens (`GET /api/ring/v1/rings/SYNTHETIC0001`, `GET /api/ring/v1/status`), so its
   device file holds them too;
3. the server's view of the ring equals that directory's database, read-only: C, the start, the record count and
   the time of the last upload.

C and the start alone are the same for every `prepare` on the same UTC day, but tokens are random, so a directory
prepared on its own is refused at step 2 and gets no batch. A byte copy passes, which is harmless: it is still
scratch, and a live instance answers role "live" and is refused before any of this. With a copy, `run` ends with
exactly one FAIL (12 PASS, 1 FAIL at the default 5 nights): the check "the uploads are in D", because the batches
went to the copy. A copy that has diverged (other uploads) is
refused at step 3. It registers the ring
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
| (printed, not a check) the server serves the ring of D | the binding above: `run` refuses, and sends nothing more, unless both tokens are D's devices, the server accepts them, and its ring view equals D's database |
| registration over HTTP answers 200 and is an update | endpoint 3 works with a device token, and a registration never moves an existing start or its registration time |
| every batch answers 200 | the generator's ORB1 bodies pass the real parser, the size and rate limits and the store, phone and second device alike |
| re-posting a batch gives "duplicate" with its stored count | a retried upload (same batch id, same bytes) is answered 200 `duplicate`, stores nothing, and repeats the `new` of the first answer |
| a second token posting the same records gives new = 0 | a second device re-uploading every record from cursor 0, in batches of its own, adds no record: the raw store keys records by their identity, not by device or batch |
| status shows pending | an upload marks the ring for decoding (`decode.pending` in `GET /api/ring/v1/status`) |
| status then shows last_ok, decode.pending false | the server's decode loop picked the ring up and finished a run that covered every upload (`decode.last_ok_at_ms` after the last upload's `server_time_ms`, `last_error` null). It ticks every 30 s; `run` waits up to 180 s |
| the uploads are in D | after the uploads, the server's ring view (record count, last upload time) still equals `--data-dir`'s database, read-only: the batches went into that directory and the checks are about it. Against a server on a copy of D this fails, because the batches went to the copy |
| Today opens on the newest ring day | `GET /api/day/latest`, the request the Today page makes with no day in its URL (`frontend/src/pages/TodayPage.tsx`, `dayQ`), answers the local date of the last synthetic night's end |
| Today shows the ring tiles of F3 | the same response's `metrics`: HRV, lowest heart rate, total sleep, efficiency and latency are filled. Deep sleep, REM, breathing rate, steps and Oura's temperature deviation are empty, and so are the three Oura scores. The temperature tile's stand-in, `body.skin_temp_deviation`, is empty for the first 7 ring nights and filled from the 8th (`frontend/src/components/today/data.ts`, `backend/src/raw_metrics.py`) |
| the ring's temperature readings give a skin temperature for every ring night | the decoder read the ring's temperature records (0x46, 0x75): `GET /api/metrics/series?ids=body.skin_temp` for the rehearsed nights, the daily series the Compare page reads (`frontend/src/components/compare/TagCompare.tsx`), has a value on every night. The Today temperature tile cannot show this before the 8th night, so without this check a run of fewer nights would pass with no temperature decoded at all |
| Sleep shows the ring night with its two charts | `GET /api/nights/latest`, the Sleep page's request (`frontend/src/pages/SleepPage.tsx`, `nightQ`): the main session is the ring's (`ring-SYNTHETIC0001-…`), on the newest ring day, and its `heart_rate` and `hrv` series, the two lines of the night chart (`NightPanels.tsx`), are not empty |
| Sleep shows "Stages are not available for this night." | the main session's deep, REM and light durations are all null. That is the condition under which `StageBreakdown.tsx` shows that text instead of percentages |

The Today page also calls `GET /api/nights/{day}`, `/api/insights/baselines`, `/api/insights/anomalies` and
`/api/insights/summary`, and the Sleep page `GET /api/day/{day}` and `/api/insights/baseline-series`. `run` does
not check those.

### In the browser

The checks above read the data the pages read. To see the pages themselves:

1. Build the web UI once: `cd frontend && npm run build:web`. The server serves `frontend/dist` at `/`. (Not
   `npm run build`: that is the desktop app's build, which deletes `frontend/dist` first and then needs
   PyInstaller.)
2. Set a password for the scratch instance (it prompts):
   `CRACKED_OURA_DATA_DIR=/tmp/ring-scratch $PY -m backend.src.cli set-password`.
3. Open `http://127.0.0.1:27537/` on the same machine and log in.
4. **Today**: it opens on the newest ring day, the date `run` printed. Under "Key metrics" the tiles **HRV**,
   **Resting HR**, **Total sleep**, **Efficiency** and **Fell asleep in** have values. **Deep sleep**, **REM
   sleep**, **Temperature**, **Breathing rate** and **Steps** show `–` (Temperature is filled from the 8th ring
   night), and so do the three scores, **Sleep**, **Readiness** and **Activity**.
5. **Sleep**: the night chart shows the HR and HRV lines. Its four stage rows (Awake, REM, Light, Deep) are
   there but empty, with no bars. The "Stages" card reads "Stages are not available for this night." with
   the totals it has.

## The re-import check

Re-importing the synthetic export must leave every ring row unchanged. Every ring row means the raw store, the
ring's own tables, and the readings and sessions the decoder wrote. On a ring that has readings, `prepare`
imports an export that runs up to the ring's newest day. So this import overlaps every ring reading, and that
overlap is what exercises the import guard (WP4). `prepare` prints the ring rows' count and digest before the
import and a `PASS`/`FAIL` line after it.

Two digests, computed by `digest` in the tool:

- **A, all rows** (`all_rows`): every table but `schema_meta` and `sqlite_sequence`, the export's included, for crash equality; never compared across a re-import.
- **B, ring rows** (`ring_rows`): the ring's seven own tables (`RING_TABLES`; not the export's `ring_configuration`) and its rows of heart_rate, temperature, ring_battery and sleep_session, for re-import preservation.

The re-import check requires B to be unchanged. A changes in a correct re-import, which adds the export's rows on the
ring's days. `schema_meta` and `sqlite_sequence` (`SKIPPED_TABLES`) are bookkeeping, not data.

Both digests leave out only the three columns in `DIGEST_EXCLUDED`, each of which holds the server's wall-clock
time: a batch's receive time, and the decode run's start and finish times. Every other column counts: row ids and
ring ids (ownership), retry state and counters, and completion (pending, last batch).

```text
# after `run` passed: stop the server (kill %1), then
$PY -m backend.src.devtools.ring_rehearsal prepare --data-dir /tmp/ring-scratch
#   prepare: ring rows before the import: N, sha256 X.
#   prepare: all rows before the import (every table but schema_meta, sqlite_sequence): M, sha256 Y.
#   PASS  the re-import left every ring row unchanged (N rows, sha256 X)

# start the server again (step 3), wait at least 60 s (two decode ticks), stop it, and prepare once more:
$PY -m backend.src.devtools.ring_rehearsal prepare --data-dir /tmp/ring-scratch
#   prepare: ring rows before the import: N, sha256 X.      <- the same N and X: the restart changed nothing
```

After the re-import the export's days overlap the ring's. The status then shows `export_rows_after_cutover` above
zero, and the dashboard mixes the two sources on those days. That is expected: do this check last.
`backend/tests/test_ring_rehearsal.py` automates it.

## Crash safety (step c)

The server is killed between batches, and during a decode. After a restart, the ring tables and the reading rows
must match an uninterrupted run. `backend/tests/test_ring_rehearsal.py` does this with real server processes on
copies of one prepared directory, killed with SIGKILL: between batches (after half of them), and during a decode
(after the decode's chunk is committed and before the run's last transaction). It compares all rows (every table
but `schema_meta` and `sqlite_sequence`) with the uninterrupted run, leaving out only the three wall-clock columns
of `DIGEST_EXCLUDED`.

By hand, prepare once and copy the directory three times **before any server has run on it**, so that all four
share the ring's start, the export and the tokens:

```text
$PY -m backend.src.devtools.ring_rehearsal prepare --data-dir /tmp/ring-scratch
cp -a /tmp/ring-scratch /tmp/ring-scratch-b
cp -a /tmp/ring-scratch /tmp/ring-scratch-d
cp -a /tmp/ring-scratch /tmp/ring-scratch-clean     # never started: the source of a fresh copy if a kill lands late
```

Run the uninterrupted rehearsal on `/tmp/ring-scratch` as above, and stop its server. Each kill below kills the
server listening on port 27537 with SIGKILL:

```text
server_pid() { ss -ltnp | grep '127.0.0.1:27537 ' | grep -o 'pid=[0-9]*' | cut -d= -f2; }
kill -9 $(server_pid)
```

**Between batches.** The batches all go up in about a second, too fast to kill by hand. In another terminal,
start this loop first. It waits until the server has stored the first batch, and then kills the server:

```text
server_pid() { ss -ltnp | grep '127.0.0.1:27537 ' | grep -o 'pid=[0-9]*' | cut -d= -f2; }
until python3 -c 'import sqlite3, sys
c = sqlite3.connect("file:/tmp/ring-scratch-b/oura_database.db?mode=ro", uri=True, timeout=1)
sys.exit(0 if c.execute("SELECT COUNT(*) FROM ring_upload_batch").fetchone()[0] else 1)' 2>/dev/null; do sleep 0.01; done; kill -9 $(server_pid)
```

Then start a server on `/tmp/ring-scratch-b` (step 3 with that directory) and `run` against it (step 4 with
`--data-dir /tmp/ring-scratch-b`). Give `--data-dir` the directory that server runs on. `run` refuses a server
on a directory whose tokens or ring differ, but the copies here were made from one directory and are still
equal, so it cannot tell them apart before the uploads: only its check "the uploads are in …" would show the
mix-up.

The loop kills the server while `run` uploads, and `run` reports FAIL for most checks from there on. **Read its
line `every batch answers 200 (k of 23)`**, PASS or FAIL: k batches were answered before the kill. At
`--nights 5`, the default, there are 23 batches: the first 15 are the phone's, the last 8 the second device's.

- **k is 15 or more:** the kill came too late. Every phone batch was stored before it, so the next `run` sends
  no new phone batch: whether its "status shows pending" passes then depends on timing, and with k = 23 so
  does "status then shows last_ok". Nor did the kill test what it is for. Start over from a fresh copy. With
  the loop and the server stopped (the loop ends by itself once it has killed):

  ```text
  rm -rf /tmp/ring-scratch-b && cp -a /tmp/ring-scratch-clean /tmp/ring-scratch-b
  ```

  Then start the loop again, then the server and `run`, as above.
- **k is below 15:** start the server again and run `run` again. Every batch answers 200 (those stored before
  the kill as `duplicate`), and every check passes. If only "status shows pending" FAILs, a phone batch was
  stored just before the kill without its answer reaching `run`: start over from a fresh copy as above.

If `run` refuses with `the database of /tmp/ring-scratch-b cannot be read`, the kill interrupted a write and
no server has run on the directory since: start the server on it first, as above, then run `run`.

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

Then start a server on `/tmp/ring-scratch-d` and `run` against it with `--data-dir /tmp/ring-scratch-d`. The
decode runs at the decode loop's next tick after the uploads, within 30 s, and the loop kills the server during it.
`run` then reports FAIL from the last_ok check on. Start the server again: its first tick decodes again from the
ring's start. Wait until the status shows `decode.pending` false:

```text
curl -s --noproxy '*' -H "Authorization: Bearer $REHEARSAL_TOKEN" http://127.0.0.1:27537/api/ring/v1/status \
    | python3 -c 'import json, sys; print(json.load(sys.stdin)["rings"][0]["decode"]["pending"])'
```

**Compare.** Stop the servers and run `prepare` on each of the three directories (not on
`/tmp/ring-scratch-clean`). Its `ring rows before the import` and `all rows before the import` lines must be
equal for all three. (Each `prepare` then also does the re-import check. Compare before you do the re-import
check on any one of them: the re-import changes its export rows.)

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
