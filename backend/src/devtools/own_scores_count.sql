-- WP-OS0: record counts and cadence for the own-scores design. SELECT only; reads tag, ring_ms, ring_id,
-- batch_pk, seq, the batch's receive time and three sleep_session columns, never a record body.
-- Four statements. They print counts, tags, upload days, 10-s interval bins and 0x47 jitter bins: no value,
-- no record time, no interval over 600 s.
-- Run it with own_scores_count.py, or
-- `sqlite3 -readonly -header -separator "$(printf '\t')" <database> < this file` (SQLite >= 3.25).

-- Statement 1: tag presence per upload day (the server's receive day, models.py RingUploadBatch.received_at_ms).
SELECT printf('0x%02x', r.tag) AS tag,
       CASE WHEN r.tag = 0x61 THEN 'decoded (0x24 only)'
            WHEN r.tag IN (0x42, 0x85, 0x46, 0x75, 0x5d, 0x80, 0x47, 0x76) THEN 'decoded'
            ELSE 'stored only' END AS status,
       date(b.received_at_ms / 1000, 'unixepoch', 'localtime') AS upload_day,
       COUNT(*) AS records
FROM ring_record AS r
JOIN ring_upload_batch AS b ON b.id = r.batch_pk
GROUP BY r.tag, upload_day
ORDER BY status DESC, r.tag, upload_day;

-- Statement 2: intervals between consecutive records of one tag and ring, in delivery order (batch_pk, seq),
-- not ring_ms order: ring_ms restarts at each boot. Nearest 10-s bins, plus '<=0' and '>600'; each tag shows
-- its 6 largest bins, '<=0' and '>600', and the rest summed as 'other'. WEAR_46_INTERVAL_S = the modal 0x46 bin.
WITH pairs AS (
  SELECT tag, ring_ms - LAG(ring_ms) OVER (PARTITION BY ring_id, tag ORDER BY batch_pk, seq) AS d
  FROM ring_record
),
binned AS (
  SELECT tag,
         CASE WHEN d <= 0 THEN '<=0'
              WHEN d > 600000 THEN '>600'
              ELSE CAST(((d + 5000) / 10000) * 10 AS TEXT) END AS interval_s
  FROM pairs
  WHERE d IS NOT NULL
),
counted AS (
  SELECT tag, interval_s, COUNT(*) AS pairs FROM binned GROUP BY tag, interval_s
),
ranked AS (
  SELECT tag, interval_s, pairs,
         ROW_NUMBER() OVER (PARTITION BY tag ORDER BY pairs DESC, interval_s) AS rk
  FROM counted
)
SELECT printf('0x%02x', tag) AS tag,
       CASE WHEN rk <= 6 OR interval_s IN ('>600', '<=0') THEN interval_s ELSE 'other' END AS interval_s,
       SUM(pairs) AS pairs
FROM ranked
GROUP BY tag, 2
ORDER BY tag, pairs DESC, interval_s;

-- Statement 3: ring nights whose TST is null (motion coverage below 80 %, ring/derive.py _sleep_estimate).
-- After WP-OS5a, use the winning candidate's name (ring/derive.py SLEEP_ALGORITHM_VERSION).
SELECT COUNT(*) AS ring_nights, COALESCE(SUM(total_sleep_duration IS NULL), 0) AS null_tst_nights
FROM sleep_session
WHERE sleep_algorithm_version = 'ring-motion-1' AND type = 'long_sleep';

-- Statement 4: 0x47 per-record timing jitter. Pairs as in statement 2 whose interval is 25000..35000 ms,
-- counted by |interval - 30000 ms|. Every bin prints, zero counts too.
WITH pairs AS (
  SELECT ring_ms - LAG(ring_ms) OVER (PARTITION BY ring_id ORDER BY batch_pk, seq) AS d
  FROM ring_record
  WHERE tag = 0x47
),
binned AS (
  SELECT CASE WHEN ABS(d - 30000) = 0 THEN '0'
              WHEN ABS(d - 30000) <= 10 THEN '1-10'
              WHEN ABS(d - 30000) <= 100 THEN '11-100'
              WHEN ABS(d - 30000) <= 300 THEN '101-300'
              WHEN ABS(d - 30000) <= 1000 THEN '301-1000'
              ELSE '1001-5000' END AS jitter_ms
  FROM pairs
  WHERE d BETWEEN 25000 AND 35000
),
bins(position, jitter_ms) AS (
  VALUES (1, '0'), (2, '1-10'), (3, '11-100'), (4, '101-300'), (5, '301-1000'), (6, '1001-5000')
)
SELECT '0x47' AS tag, bins.jitter_ms AS jitter_ms, COUNT(binned.jitter_ms) AS pairs
FROM bins
LEFT JOIN binned ON binned.jitter_ms = bins.jitter_ms
GROUP BY bins.position, bins.jitter_ms
ORDER BY bins.position;
