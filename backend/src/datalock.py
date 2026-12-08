"""
The data-write lock (design D3, amendment 1 D3-1).

It orders the export import and the ring decoder inside the server process, so that a decode chunk
never runs in the middle of an import's delete-then-insert. It is not what protects rows: another
process does not see it, and the statements themselves keep each writer off the other's rows.

Acquire it only in worker threads, never on the event loop. Code on the event loop may read
`data_write_lock.locked()` as a hint, nothing more.
"""
import threading

data_write_lock = threading.Lock()
