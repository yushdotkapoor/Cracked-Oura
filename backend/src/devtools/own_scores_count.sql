-- WP-OS0: record counts and cadence for the own-scores design. SELECT only; reads tag, ring_ms, ring_id,
-- batch_pk, seq, the batch's receive time, ring ids and serials and some sleep_session columns.
-- No body is decoded or printed; only clock anchors are decoded (ring_local's dating reads bodies into memory).
-- Five statements. They print counts, tags, upload days, 10-s interval bins, 0x47 jitter bins and
-- night places: no value, no record time, no interval over 600 s.
-- Run it with own_scores_count.py: statement 5 calls ring_local(), which only that script defines (statements
-- 1 to 4 also run under `sqlite3 -readonly`, SQLite >= 3.25).

-- Statement 1: tag presence per upload day (the server's receive day, models.py RingUploadBatch.received_at_ms).
SELECT printf('0x%02x', r.tag) AS tag,
       CASE WHEN r.tag = 0x61 THEN 'decoded (0x24 only)'
            WHEN r.tag IN (0x42, 0x85, 0x46, 0x75, 0x5d, 0x80, 0x47, 0x76, 0x72, 0x60, 0x50) THEN 'decoded'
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

-- Statement 3: ring nights whose TST is null (motion coverage below 80 %, ring/derive.py _sleep_estimate), and
-- whose resting HR or HRV the score reads as null (scores/night.py features: fewer than 6 non-zero hr_data values,
-- or lowest_heart_rate null; for HRV average_hrv null or <= 0).
-- After WP-OS5a, use the winning candidate's name (ring/derive.py SLEEP_ALGORITHM_VERSION).
SELECT COUNT(*) AS ring_nights, COALESCE(SUM(total_sleep_duration IS NULL), 0) AS null_tst_nights,
       COALESCE(SUM(hr_values < 6 OR lowest_heart_rate IS NULL), 0) AS null_rhr_nights,
       COALESCE(SUM(hr_values < 6 OR NOT COALESCE(average_hrv > 0, 0)), 0) AS null_hrv_nights
FROM (
  SELECT total_sleep_duration, lowest_heart_rate, average_hrv,
         (SELECT COUNT(*) FROM json_each(COALESCE(hr_data, '[]'))
          WHERE json_extract(value, '$.timestamp') IS NOT NULL
            AND COALESCE(json_extract(value, '$.value'), 0) != 0) AS hr_values
  FROM sleep_session
  WHERE sleep_algorithm_version LIKE 'ring-motion-%' AND type = 'long_sleep'
);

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

-- Statement 5: are 0x60 and 0x72 records written inside ring nights? ring_local(id) is the record's local time
-- (own_scores_count.py; NULL if it cannot be dated). Places: 'in a night' is inside any ring session; 'outside' is
-- dated and inside none; 'undated' is ring_local(id) NULL. 'outside' also takes in records from before the cutover,
-- after the ring's end and from nights not yet derived, so in/outside is not the share written during sleep:
-- nights_with out of ring_nights (long_sleep sessions only) is the number to decide on. All six rows print.
WITH nights AS (
  SELECT d.id AS ring_id, s.id AS night, s.type, s.bedtime_start, s.bedtime_end
  FROM sleep_session AS s
  JOIN ring_device AS d ON substr(s.id, 1, length(d.serial) + 6) = 'ring-' || d.serial || '-'
  WHERE s.sleep_algorithm_version LIKE 'ring-motion-%'
),
timed AS (
  SELECT id, ring_id, tag, ring_local(id) AS at FROM ring_record WHERE tag IN (0x60, 0x72)
),
matched AS (
  SELECT t.id, t.tag, n.night, n.type,
         CASE WHEN t.at IS NULL THEN 'undated' WHEN n.night IS NULL THEN 'outside' ELSE 'in a night' END AS place
  FROM timed AS t
  LEFT JOIN nights AS n ON n.ring_id = t.ring_id AND t.at >= n.bedtime_start AND t.at < n.bedtime_end
),
rows_out(tag, place) AS (
  VALUES (0x60, 'in a night'), (0x60, 'outside'), (0x60, 'undated'),
         (0x72, 'in a night'), (0x72, 'outside'), (0x72, 'undated')
)
SELECT printf('0x%02x', o.tag) AS tag, o.place AS place,
       (SELECT COUNT(DISTINCT m.id) FROM matched AS m
        WHERE m.tag = o.tag AND m.place = o.place) AS records,
       (SELECT COUNT(DISTINCT m.night) FROM matched AS m
        WHERE m.tag = o.tag AND m.type = 'long_sleep') AS nights_with,
       (SELECT COUNT(*) FROM nights WHERE type = 'long_sleep') AS ring_nights
FROM rows_out AS o
ORDER BY o.tag, o.place;
