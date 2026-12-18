# How big and how fast the phone's Today screen is

> **Project research, done once. Owners skip this.** The owner's guide is [setup.md](../setup.md).

The iPhone app's Today screen is one request to the server, `GET /api/app/v1/today`. This command measures that
request on the Server's own data. Run it on the Server, as your own user (no sudo), with the service running:

```
cd ~/Oura
backend/venv/bin/python -m backend.src.cli app measure-today
```

It only reads. It creates and changes nothing in the data folder, and takes no database lock, so uploads go on as
usual. It prints sizes, counts and times, and no health value: the only dates are the days it measured.

One row per day: the latest, and the nearest days with data 1, 30 and 180 days before it.

| Column | Meaning |
|---|---|
| BYTES | size of the answer |
| SECTIONS, TILES | how many parts the screen has |
| COLD_MS | the first call with nothing cached; the first row also includes the process's own start-up work |
| WARM1_MS to WARM3_MS | the same call again |
| NEW_WRITE_MS | the first call after an upload (simulated in memory; nothing is written) |

The server never sends more than 40960 bytes: it cuts long tag and workout names, and if that is not enough it
sends a section as one line of text ("Tags: too much text to show for this day."). A normal day is about a third of
that. The target for COLD_MS and NEW_WRITE_MS is a few seconds (a few thousand ms). The phone gives up after
20000 ms.

- "the database changed during the measurement": an upload or an import came in. Run the command again.
- "... or a write was in progress; run it again": do that. If it fails again, the data or the code is the cause:
  send the message, which holds no health value.
- "this is not a Cracked Oura data directory": `CRACKED_OURA_DATA_DIR` points somewhere else.
- "rows still in the -wal file were not read": the newest rows are missing from the measurement. The times still count.
