-- Device rows M 6, M 8, M 10 and M 24, and the live tail's tags, from the server's raw store
-- (docs/dev/ring-device-tests.md, "The device measurements"). Adapted from the pre-reset audit's m-rows.sql
-- (critic fu-server-m-row-queries). Every statement only reads. Run it from the checkout with the database
-- opened read-only:
--
--   sqlite3 -readonly -header -column "$DATA/oura_database.db" < docs/dev/ring-m-rows.sql > ~/m-rows-$(date +%F-%H%M).txt
--
-- One ring is assumed (add "AND ring_id = N" otherwise). Times are ms; ring_ms is the ring's own counter.
-- Re-deliveries of a record are not stored (the raw store keeps the first copy), but each batch still counts them
-- (record_count - new_count) and keeps the last record's ring_ms in cursor_end_ms.

-- M 6. One fetch = the non-final batches of a session with one cursor_start_ms (a fetch split into parts shares
-- it). prev_cursor = the cursor before that fetch: the cursor_end_ms of the batch before the fetch's first part, in
-- session order. back_off = prev_cursor - fetch start:
--   0           the fetch from exactly the marker's ring_ms returned the marker: the start is inclusive (and one
--               that is not a multiple of 100 was honoured or rounded down; see prev_mod100)
--   100, 1000   found only after that back-off; = prev_cursor: a re-read from 0
-- first_back_off = prev_cursor - the session's first fetch start (the final batch's cursor_start_ms): the back-off
-- kept from earlier sessions. back_off > first_back_off: this session had to back off further.
.print '== Q6 fetch start per accepting fetch (M 6)'
WITH ordered AS (
  SELECT b.*, ROW_NUMBER() OVER (ORDER BY (SELECT MIN(id) FROM ring_upload_batch x WHERE x.session_id = b.session_id),
                                          b.session_seq) AS k
  FROM ring_upload_batch b),
prevd AS (
  SELECT o.*, LAG(o.cursor_end_ms) OVER (ORDER BY o.k) AS prev_cursor,
         LAG(o.session_id) OVER (ORDER BY o.k) AS prev_sess, LAG(o.cursor_start_ms) OVER (ORDER BY o.k) AS prev_start,
         LAG(o.final) OVER (ORDER BY o.k) AS prev_final
  FROM ordered o)
SELECT p.id, substr(p.session_id, -4) AS sess, p.cursor_start_ms AS fetch_start, p.prev_cursor,
       p.prev_cursor % 100 AS prev_mod100, p.prev_cursor - p.cursor_start_ms AS back_off,
       CASE WHEN p.prev_sess IS NOT p.session_id THEN
         p.prev_cursor - (SELECT f.cursor_start_ms FROM ring_upload_batch f
                            WHERE f.session_id = p.session_id AND f.final = 1) END AS first_back_off
FROM prevd p
WHERE p.final = 0 AND p.prev_cursor IS NOT NULL
  AND NOT (p.prev_sess = p.session_id AND p.prev_final = 0 AND p.prev_start = p.cursor_start_ms)
ORDER BY p.k;

-- M 8, storage order: a row inserted by a fetch that did not start at 0 whose ring_ms is BELOW the fetch start.
-- A ring that filters by ring_ms (filter or sorted order) never returns one.
.print '== Q8a rows below their fetch start (storage order) (M 8)'
SELECT b.id AS batch, substr(b.session_id, -4) AS sess, b.cursor_start_ms AS fetch_start,
       COUNT(*) AS rows_below, MIN(r.ring_ms) AS min_ms, MAX(r.ring_ms) AS max_ms
FROM ring_record r JOIN ring_upload_batch b ON b.id = r.batch_pk
WHERE b.final = 0 AND b.cursor_start_ms > 0 AND r.ring_ms < b.cursor_start_ms
GROUP BY b.id ORDER BY b.id;

-- M 8, storage order for re-deliveries too: a part whose last record (cursor_end_ms, kept even when every record
-- was a duplicate) lies below the fetch start.
.print '== Q8a2 parts whose last record lies below their fetch start (storage order, duplicates included) (M 8)'
SELECT b.id AS batch, substr(b.session_id, -4) AS sess, b.session_seq AS sseq, b.cursor_start_ms AS fetch_start,
       b.cursor_end_ms AS last_ms, b.record_count AS recs, b.new_count AS new
FROM ring_upload_batch b WHERE b.final = 0 AND b.cursor_end_ms < b.cursor_start_ms ORDER BY b.id;

-- M 8 per re-read: a session's parts from its first fetch at start 0 on, joined in session_seq order (position
-- i = base + seq). Only sessions with duplicates. new_below_prev = new rows below the highest ring_ms of the
-- batches stored before the session (a counter restart).
--   new = 0                         a pure re-read: nothing new
--   tail_gap = 0                    the new rows come after every duplicate: storage-ordered delivery (filter or
--                                   storage order deliver the old boot first)
--   tail_gap > 0                    duplicates after the last new row: delivery sorted by ring_ms
-- (The audit's version counted runs by self-joins, which grows with the square of a re-read; this one reads each
-- part's first and last inserted seq through ix_ring_record_batch.)
.print '== Q8d delivery pattern per session with duplicates (M 8)'
WITH reread AS (
  SELECT b.* FROM ring_upload_batch b
  WHERE b.final = 0 AND b.session_seq >= (SELECT MIN(z.session_seq) FROM ring_upload_batch z
                                          WHERE z.session_id = b.session_id AND z.final = 0 AND z.cursor_start_ms = 0)),
parts AS MATERIALIZED (
  SELECT b.id, b.session_id, b.record_count, b.new_count,
         SUM(b.record_count) OVER (PARTITION BY b.session_id ORDER BY b.session_seq) - b.record_count AS base,
         (SELECT MIN(r.seq) FROM ring_record r WHERE r.batch_pk = b.id) AS min_seq,
         (SELECT MAX(r.seq) FROM ring_record r WHERE r.batch_pk = b.id) AS max_seq
  FROM reread b),
sess AS MATERIALIZED (
  SELECT p.session_id, MIN(p.id) AS first_batch, SUM(p.record_count) AS recs, SUM(p.new_count) AS new,
         MIN(p.base + p.min_seq) AS first_new_i, MAX(p.base + p.max_seq) AS last_new_i,
         (SELECT MAX(x.max_ring_ms) FROM ring_upload_batch x WHERE x.id < MIN(p.id)) AS prev_max
  FROM parts p GROUP BY p.session_id HAVING SUM(p.new_count) < SUM(p.record_count))
SELECT substr(s.session_id, -4) AS sess, s.first_batch, s.recs, s.new, s.recs - s.new AS dups, s.first_new_i,
       s.recs - 1 - s.last_new_i AS tail_gap,
       (SELECT COUNT(*) FROM parts q JOIN ring_record r ON r.batch_pk = q.id
          WHERE q.session_id = s.session_id AND r.ring_ms < s.prev_max) AS new_below_prev
FROM sess s ORDER BY s.first_batch;

-- M 8, sorted delivery per batch: duplicates and new rows in one batch, the new rows not one run at the end.
.print '== Q8b gap pattern in batches with duplicates and new rows (M 8)'
SELECT b.id AS batch, substr(b.session_id, -4) AS sess, b.cursor_start_ms AS fetch_start,
       b.record_count AS recs, b.new_count AS new,
       (SELECT COUNT(*) FROM ring_record r WHERE r.batch_pk = b.id
          AND NOT EXISTS (SELECT 1 FROM ring_record p WHERE p.batch_pk = b.id AND p.seq = r.seq - 1)) AS runs,
       (SELECT MIN(seq) FROM ring_record r WHERE r.batch_pk = b.id) AS first_new_seq,
       b.record_count - 1 - (SELECT MAX(seq) FROM ring_record r WHERE r.batch_pk = b.id) AS tail_gap
FROM ring_upload_batch b
WHERE b.final = 0 AND b.new_count > 0 AND b.new_count < b.record_count
ORDER BY b.id;

-- Reboots: the counter restarts, so offset_ms = unix_ms - ring_ms jumps up by about the uptime before the reboot.
-- Sources: phone anchors (FINAL batches) and own clock records (0x42 whose body[0..3] is the session's
-- clock_set.unix_s, little-endian).
.print '== Q8c unix_ms - ring_ms over time: anchors and own 0x42 records (reboots)'
WITH x42 AS MATERIALIZED (SELECT id, batch_pk, ring_ms, hex(substr(body, 1, 4)) AS secs FROM ring_record WHERE tag = 0x42),
c AS MATERIALIZED (
  SELECT unix_s, substr(printf('%08X', unix_s), 7, 2) || substr(printf('%08X', unix_s), 5, 2) ||
                 substr(printf('%08X', unix_s), 3, 2) || substr(printf('%08X', unix_s), 1, 2) AS secs
  FROM (SELECT DISTINCT json_extract(header, '$.clock_set.unix_s') AS unix_s FROM ring_upload_batch
        WHERE json_extract(header, '$.clock_set') IS NOT NULL))
SELECT 'anchor' AS src, a.batch_pk AS batch, a.ring_ms, a.unix_ms, a.unix_ms - a.ring_ms AS offset_ms
FROM ring_phone_anchor a
UNION ALL
SELECT '0x42', r.batch_pk, r.ring_ms, c.unix_s * 1000, c.unix_s * 1000 - r.ring_ms
FROM x42 r JOIN c ON c.secs = r.secs
ORDER BY 4, 2, 3;

-- M 8, envelope half: a 0x42 body stored at two ring_ms. A 0x42 carries the seconds the phone sent, so its body
-- is unique; two copies mean a reboot inside one envelope was read with rule 4 (a small absolute value taken as a
-- delta) and the same records were stored again at their true ring_ms. That fetch then hides its Q8a rows: read
-- Q8a2 and later sessions too. Decisive only on a ring that logs the clock command (M 10).
.print '== Q8e 0x42 records stored at two ring_ms (a reboot inside one envelope) (M 8)'
SELECT COUNT(*) AS copies, group_concat(r.batch_pk || '@' || r.ring_ms, ' ') AS batch_at_ring_ms
FROM ring_record r WHERE r.tag = 0x42 GROUP BY r.body HAVING COUNT(*) > 1 ORDER BY MIN(r.id);

-- The reset-day check, after R16: did the factory reset keep records of the old boot? Run it before the next
-- background sync: the server then holds only R16's sessions, and each retry of R16 adds a row. No row is not a
-- pass. Every row must pass, and their new must add up to at most one fetch (or about 1,700 for each hour from the
-- reset to R16's last attempt, when that is more; see the doc). new: the rows a session stored; a freshly reset
-- ring holds only the records written since the reset.
-- descents: ring_ms falling between consecutive stored rows of one batch (old and new boot delivered in storage
-- order in one fetch). above_own: rows more than 10 minutes above the session's own 0x42, which is written at the
-- session's start and so is the newest record; NULL when own_ms is: the own 0x42 never came (a ring that does not
-- log the clock command, or one that filters by ring_ms behind a kept buffer larger than one fetch), and then the
-- check cannot pass. Only for R16: after a later reboot the old boot's rows are duplicates and are not stored.
.print '== Q8f records of an earlier boot per session (the reset-day check, after R16)'
WITH own AS (
  SELECT b.session_id, MIN(r.ring_ms) AS own_ms
  FROM ring_upload_batch b JOIN ring_record r ON r.tag = 0x42 AND r.batch_pk = b.id
  WHERE b.final = 0 AND hex(substr(r.body, 1, 4)) =
    substr(printf('%08X', json_extract(b.header, '$.clock_set.unix_s')), 7, 2) ||
    substr(printf('%08X', json_extract(b.header, '$.clock_set.unix_s')), 5, 2) ||
    substr(printf('%08X', json_extract(b.header, '$.clock_set.unix_s')), 3, 2) ||
    substr(printf('%08X', json_extract(b.header, '$.clock_set.unix_s')), 1, 2)
  GROUP BY b.session_id)
SELECT substr(b.session_id, -4) AS sess, MIN(b.id) AS first_batch, SUM(b.new_count) AS new,
       (SELECT COUNT(*) FROM ring_upload_batch x JOIN ring_record r ON r.batch_pk = x.id
          JOIN ring_record p ON p.batch_pk = r.batch_pk AND p.seq = r.seq - 1
          WHERE x.session_id = b.session_id AND x.final = 0 AND r.ring_ms < p.ring_ms) AS descents,
       o.own_ms,
       CASE WHEN o.own_ms IS NULL THEN NULL ELSE
         (SELECT COUNT(*) FROM ring_upload_batch x JOIN ring_record r ON r.batch_pk = x.id
            WHERE x.session_id = b.session_id AND x.final = 0 AND r.ring_ms > o.own_ms + 600000) END AS above_own
FROM ring_upload_batch b LEFT JOIN own o ON o.session_id = b.session_id
WHERE b.final = 0 GROUP BY b.session_id ORDER BY MIN(b.id);

-- M 10: does every 12 09 come back as a 0x42? Per session: its clock_set, and the 0x42 with those seconds
-- (searched in every batch: a 0x42 can arrive in a later session). body[8] is printed when the body has it.
-- After a reboot on a filtering ring own_0x42 = 0 does not mean "the ring does not log the clock".
-- The 0x42 rows are read once (ring_record has no index on tag), not once per session.
.print '== Q10a own clock record per session (M 10)'
WITH x42 AS MATERIALIZED (
  SELECT id, batch_pk, ring_ms, length(body) AS len, hex(substr(body, 1, 4)) AS secs,
         CASE WHEN length(body) >= 9 THEN ' b8 ' || hex(substr(body, 9, 1)) ELSE '' END AS b8
  FROM ring_record WHERE tag = 0x42),
s AS (
  SELECT session_id, MIN(id) AS first_id, json_extract(header, '$.clock_set.unix_s') AS unix_s,
         json_extract(header, '$.clock_set.at_ms') AS at_ms
  FROM ring_upload_batch WHERE json_extract(header, '$.clock_set') IS NOT NULL
  GROUP BY session_id),
k AS (
  SELECT s.*, substr(printf('%08X', s.unix_s), 7, 2) || substr(printf('%08X', s.unix_s), 5, 2) ||
              substr(printf('%08X', s.unix_s), 3, 2) || substr(printf('%08X', s.unix_s), 1, 2) AS secs
  FROM s)
SELECT substr(k.session_id, -4) AS sess, k.unix_s, k.at_ms,
       (SELECT COUNT(*) FROM x42 WHERE x42.secs = k.secs) AS own_0x42,
       (SELECT group_concat(v, '; ') FROM (SELECT x42.batch_pk || '@' || x42.ring_ms || ' len ' || x42.len || x42.b8 AS v
                                          FROM x42 WHERE x42.secs = k.secs ORDER BY x42.id)) AS where_
FROM k
ORDER BY k.first_id;

.print '== Q10b 0x42 and 0x85 per day of server receipt (M 10 density)'
SELECT date(b.received_at_ms / 1000, 'unixepoch') AS day, printf('%02x', r.tag) AS tag, COUNT(*) AS n
FROM ring_record r JOIN ring_upload_batch b ON b.id = r.batch_pk
WHERE r.tag IN (0x42, 0x85) GROUP BY day, r.tag ORDER BY day, r.tag;

-- M 10: the 0x42 records whose seconds (body[0..3], little-endian, the bytes Q8c matches) are no session's
-- clock_set.unix_s, each with the nearest clock_set.unix_s by value, across all sessions (a missed own 0x42 can
-- arrive in a later session), diff_s = the record's seconds - that value, and the session that sent it (the
-- earlier one on a tie). A small diff_s is likely that session's own clock record with other seconds than the
-- phone sent, which the app's exact match misses. Null unix_s and nearest: a body under 4 bytes.
.print '== Q10c 0x42 records that match no clock_set, with the nearest one (M 10)'
WITH s AS (
  SELECT session_id, json_extract(header, '$.clock_set.unix_s') AS unix_s, MIN(id) AS first_id
  FROM ring_upload_batch WHERE json_extract(header, '$.clock_set') IS NOT NULL GROUP BY session_id, unix_s),
d AS (
  SELECT x.id, x.batch_pk, x.ring_ms,
         CASE WHEN length(x.h) = 8 THEN  -- each hex digit times its weight in the little-endian u32
           (SELECT SUM((instr('0123456789ABCDEF', substr(x.h, column1, 1)) - 1) * column2)
            FROM (VALUES (1, 16), (2, 1), (3, 4096), (4, 256), (5, 1048576), (6, 65536), (7, 268435456),
                         (8, 16777216))) END AS unix_s
  FROM (SELECT id, batch_pk, ring_ms, hex(substr(body, 1, 4)) AS h FROM ring_record WHERE tag = 0x42) x),
n AS (
  SELECT d.batch_pk, d.ring_ms, d.unix_s, s.unix_s AS nearest, s.session_id,
         ROW_NUMBER() OVER (PARTITION BY d.id ORDER BY abs(d.unix_s - s.unix_s), s.first_id) AS k
  FROM d LEFT JOIN s ON d.unix_s IS NOT NULL
  WHERE NOT EXISTS (SELECT 1 FROM s e WHERE e.unix_s = d.unix_s))
SELECT n.batch_pk AS batch, n.ring_ms, n.unix_s, n.nearest AS nearest_clock_set_s, n.unix_s - n.nearest AS diff_s,
       substr(n.session_id, -4) AS near_sess
FROM n WHERE n.k = 1 ORDER BY n.batch_pk, n.ring_ms;

-- M 24 (partly; the app's `fetch:` lines give records, bytes and ms exactly): per accepting fetch, its records
-- (duplicates included), the inserted rows' batch-file bytes (12 + body), and the summary time.
.print '== Q24 per accepting fetch: records, bytes of inserted rows, summary time (M 24, partly)'
SELECT substr(b.session_id, -4) AS sess, b.cursor_start_ms AS fetch_start, COUNT(*) AS parts,
       SUM(b.record_count) AS recs, SUM(b.new_count) AS new,
       (SELECT SUM(12 + length(r.body)) FROM ring_record r JOIN ring_upload_batch x ON x.id = r.batch_pk
          WHERE x.session_id = b.session_id AND x.final = 0 AND x.cursor_start_ms = b.cursor_start_ms) AS new_bytes,
       MIN(b.captured_at_ms) AS summary_at_ms,
       MIN(b.captured_at_ms) - json_extract(MIN(b.header), '$.clock_set.at_ms') AS ms_after_clock_set
FROM ring_upload_batch b WHERE b.final = 0
GROUP BY b.session_id, b.cursor_start_ms ORDER BY MIN(b.id);

-- The live tail's tags: what the ring writes for each fetch. A tail fetch is an accepting fetch of a session (its
-- non-final batches with one cursor_start_ms, as in Q24) other than the session's first (the one holding its
-- lowest batch id), with at most 16 records, re-deliveries included (the first ring's tail fetches held 4 or 7).
-- The app's rule (fewer than 32 records at `left` 0) cannot be used here: the server does not store `left`.
-- Per session and tag, the rows those fetches stored (re-deliveries are not stored). Tags and counts only.
.print '== Q25 tags of the tail fetches per session'
WITH fetches AS (
  SELECT b.session_id, b.cursor_start_ms, MIN(b.id) AS first_id, SUM(b.record_count) AS recs,
         MIN(MIN(b.id)) OVER (PARTITION BY b.session_id) AS sess_first
  FROM ring_upload_batch b WHERE b.final = 0 GROUP BY b.session_id, b.cursor_start_ms)
SELECT substr(f.session_id, -4) AS sess, printf('%02x', r.tag) AS tag, COUNT(*) AS n
FROM fetches f
JOIN ring_upload_batch b ON b.session_id = f.session_id AND b.final = 0 AND b.cursor_start_ms = f.cursor_start_ms
JOIN ring_record r ON r.batch_pk = b.id
WHERE f.recs <= 16 AND f.first_id > f.sess_first
GROUP BY f.session_id, r.tag ORDER BY MIN(f.sess_first), r.tag;
