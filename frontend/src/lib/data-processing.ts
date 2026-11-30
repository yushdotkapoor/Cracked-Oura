import { parseISO, addDays, format, startOfWeek, startOfMonth, startOfYear, differenceInDays } from 'date-fns';
import type { TimeSeriesPoint, NormalizedData } from '@/types/data';
import { DAY, parseT, toDateTimeString } from '@/components/charts/internal/time';

export type AggregationInterval = 'week' | 'month' | 'year';
export type AggregationMethod = 'avg' | 'median' | 'sum' | 'last';

type Row = Record<string, unknown>;

export function toNumber(value: unknown): number | null {
    if (typeof value === 'number' && Number.isFinite(value)) return value;
    if (typeof value === 'string' && value.trim() !== '') {
        const num = Number(value);
        return Number.isFinite(num) ? num : null;
    }
    return null;
}

function isRecord(v: unknown): v is Row {
    return typeof v === 'object' && v !== null && !Array.isArray(v);
}

/** JSON columns sometimes arrive as strings. */
function parseMaybeJson(v: unknown): unknown {
    if (typeof v !== 'string') return v;
    try {
        return JSON.parse(v);
    } catch {
        return v;
    }
}

function dateOf(row: unknown): string {
    if (!isRecord(row)) return '';
    const d = row.date;
    return typeof d === 'string' ? d : d == null ? '' : String(d);
}

function summarize(values: number[], method: AggregationMethod): number | null {
    if (!values.length) return null;

    if (method === 'sum') return values.reduce((acc, v) => acc + v, 0);
    if (method === 'avg') return values.reduce((acc, v) => acc + v, 0) / values.length;
    if (method === 'median') {
        const sorted = [...values].sort((a, b) => a - b);
        const mid = Math.floor(sorted.length / 2);
        if (sorted.length % 2 === 0) {
            return (sorted[mid - 1] + sorted[mid]) / 2;
        }
        return sorted[mid];
    }

    // "last" should be handled by caller using timestamp ordering
    return values[values.length - 1];
}

export function pickAutoAggregationInterval(data: TimeSeriesPoint[]): AggregationInterval | null {
    if (!data.length) return null;
    const first = parseISO(data[0].date);
    const last = parseISO(data[data.length - 1].date);
    if (Number.isNaN(first.getTime()) || Number.isNaN(last.getTime())) return null;

    const rangeDays = Math.max(0, differenceInDays(last, first));
    if (rangeDays >= 365 * 5) return 'year';
    if (rangeDays >= 365) return 'month';
    if (rangeDays >= 120) return 'week';
    return null;
}

export function aggregateDailySeries(
    data: TimeSeriesPoint[],
    keys: string[],
    interval: AggregationInterval,
    method: AggregationMethod = 'avg'
): TimeSeriesPoint[] {
    if (!data.length || keys.length === 0) return data;

    const buckets = new Map<string, {
        start: Date;
        values: Record<string, number[]>;
        last: Record<string, { time: number; val: number }>;
    }>();

    for (const point of data) {
        const date = parseISO(point.date);
        if (Number.isNaN(date.getTime())) continue;

        let bucketStart: Date;
        if (interval === 'week') bucketStart = startOfWeek(date, { weekStartsOn: 1 });
        else if (interval === 'month') bucketStart = startOfMonth(date);
        else bucketStart = startOfYear(date);

        for (const key of keys) {
            const rawValue = point[key] ?? (keys[0] === key ? point.value : undefined);
            const value = toNumber(rawValue);
            if (value === null) continue;

            const bucketKey = format(bucketStart, 'yyyy-MM-dd');
            let bucket = buckets.get(bucketKey);
            if (!bucket) {
                bucket = { start: bucketStart, values: {}, last: {} };
                buckets.set(bucketKey, bucket);
            }

            if (!bucket.values[key]) bucket.values[key] = [];
            bucket.values[key].push(value);

            const time = date.getTime();
            const existing = bucket.last[key];
            if (!existing || time >= existing.time) {
                bucket.last[key] = { time, val: value };
            }
        }
    }

    const sortedBuckets = Array.from(buckets.entries())
        .sort((a, b) => a[1].start.getTime() - b[1].start.getTime());

    return sortedBuckets.map(([bucketKey, bucket]) => {
        const aggregated: TimeSeriesPoint = {
            date: bucketKey,
            value: null
        };

        for (const key of keys) {
            const values = bucket.values[key] || [];
            let val: number | null;
            if (method === 'last') {
                val = bucket.last[key]?.val ?? null;
            } else {
                val = summarize(values, method);
            }

            aggregated[key] = val;
            if (key === keys[0]) {
                aggregated.value = val;
            }
        }

        return aggregated;
    });
}

/**
 * Daily rows -> one row per calendar day (missing days filled with nulls). Intraday rows
 * (a JSON list of {timestamp, value} items, or flat rows with timestamps) -> a regular grid of
 * local wall-clock times 'YYYY-MM-DDTHH:MM:SS'. Timestamps are never converted between time
 * zones: their written local time is kept (the backend stores local times with an offset).
 */
export function normalizeTimeSeriesData(
    data: readonly unknown[] | null | undefined,
    primaryKey: string,
    selectedDayIndex: number | null = null,
    requestedStart?: string,
    requestedEnd?: string
): NormalizedData {
    const rows: Row[] = (data ?? []).filter(isRecord);
    if (rows.length === 0 && (!requestedStart || !requestedEnd)) {
        return { data: [], isIntraday: false };
    }

    // 1. Detect data type (daily vs intraday)
    let isIntraday = false;
    let isFlatIntraday = false;

    if (rows.length > 0) {
        const firstVal = parseMaybeJson(rows[0][primaryKey]);
        const isIntradayNested = Array.isArray(firstVal) || (isRecord(firstVal) && Array.isArray(firstVal.items));
        isFlatIntraday = dateOf(rows[0]).includes('T');
        isIntraday = isIntradayNested || isFlatIntraday;
    }

    // --- CASE 1: DAILY DATA ---
    if (!isIntraday) {
        const dayOf = (r: Row) => dateOf(r).split('T')[0];
        const sorted = [...rows].sort((a, b) => (dayOf(a) < dayOf(b) ? -1 : dayOf(a) > dayOf(b) ? 1 : 0));

        const today = format(new Date(), 'yyyy-MM-dd');
        let startDateStr = sorted.length > 0 ? dayOf(sorted[0]) : (requestedStart || today);
        let endDateStr = sorted.length > 0 ? dayOf(sorted[sorted.length - 1]) : (requestedEnd || today);

        // Override with requested dates if provided
        if (requestedStart) startDateStr = requestedStart;
        if (requestedEnd) endDateStr = requestedEnd;

        const filledData: TimeSeriesPoint[] = [];
        let current = parseISO(startDateStr);
        let dataIndex = 0;
        if (Number.isNaN(current.getTime())) return { data: [], isIntraday: false };

        for (let guard = 0; guard < 40_000; guard++) {
            const dateStr = format(current, 'yyyy-MM-dd');
            if (dateStr > endDateStr) break;

            // Skip rows before this day (e.g. before the requested start)
            while (dataIndex < sorted.length && dayOf(sorted[dataIndex]) < dateStr) dataIndex++;

            const item = sorted[dataIndex];
            if (item && dayOf(item) === dateStr) {
                filledData.push(item as TimeSeriesPoint);
                // Duplicates of the same day: keep the first
                while (dataIndex < sorted.length && dayOf(sorted[dataIndex]) === dateStr) dataIndex++;
            } else {
                filledData.push({ date: dateStr, value: null, [primaryKey]: null });
            }

            current = addDays(current, 1);
        }

        return { data: filledData, isIntraday: false };
    }

    // --- CASE 2: INTRADAY DATA ---
    let rawItems: unknown[] = [];
    let targetIndex = 0;
    let dayData: Row = {};

    if (isFlatIntraday) {
        // Flat data (e.g. heart_rate rows, one per timestamp)
        rawItems = rows
            .map(d => {
                const val = d[primaryKey];
                if (val === undefined || val === null) return null;
                if (isRecord(val)) return { ...val, timestamp: d.date };
                return { value: val, timestamp: d.date };
            })
            .filter(Boolean);
        dayData = rows[rows.length - 1] || {};
    } else {
        // Nested data (a list of {timestamp, value} items in one row)
        targetIndex = selectedDayIndex ?? rows.length - 1;
        if (targetIndex < 0) targetIndex = 0;
        if (targetIndex >= rows.length) targetIndex = rows.length - 1;

        dayData = rows[targetIndex];
        const val = parseMaybeJson(dayData[primaryKey]);
        rawItems = Array.isArray(val) ? val : isRecord(val) && Array.isArray(val.items) ? val.items : [];
    }

    if (!rawItems.length) {
        return { data: [], isIntraday: false };
    }

    const first = rawItems[0];
    const hasExplicitTimestamp = isRecord(first) && 'timestamp' in first;
    const chartData: TimeSeriesPoint[] = [];

    if (hasExplicitTimestamp) {
        // 1. Parse all items (wall-clock ms) and sort by time
        const itemsWithTime = rawItems
            .map(item => {
                const rec = isRecord(item) ? item : null;
                const time = rec && typeof rec.timestamp === 'string' ? parseT(rec.timestamp) : NaN;
                const numericVal = rec
                    ? toNumber(rec.bpm ?? rec.score ?? rec.value ?? rec.average ?? null)
                    : toNumber(item);
                return { time, val: numericVal };
            })
            .filter(i => Number.isFinite(i.time))
            .sort((a, b) => a.time - b.time);

        let startTimeMs = itemsWithTime.length > 0 ? itemsWithTime[0].time : NaN;
        let endTimeMs = itemsWithTime.length > 0 ? itemsWithTime[itemsWithTime.length - 1].time : NaN;
        if (requestedStart) startTimeMs = parseT(requestedStart);
        if (requestedEnd) endTimeMs = parseT(requestedEnd) + DAY - 1; // end of that day

        if (!Number.isFinite(startTimeMs) || !Number.isFinite(endTimeMs) || endTimeMs < startTimeMs) {
            return { data: [], isIntraday: false };
        }

        // 2. Adaptive grid: the smallest interval that keeps the series under MAX_POINTS
        const MAX_POINTS = 2000;
        const minInterval = (endTimeMs - startTimeMs) / MAX_POINTS;
        const INTERVALS = [5, 15, 30, 60, 240, 720, 1440].map(m => m * 60 * 1000);
        const INTERVAL = INTERVALS.find(i => i >= minInterval) ?? INTERVALS[INTERVALS.length - 1];

        let itemIndex = 0;
        for (let t = startTimeMs; t <= endTimeMs; t += INTERVAL) {
            // Advance to the current window and take the item within +/- half an interval
            while (itemIndex < itemsWithTime.length && itemsWithTime[itemIndex].time < t - INTERVAL / 2) {
                itemIndex++;
            }
            const candidate = itemsWithTime[itemIndex];
            const found = candidate && Math.abs(candidate.time - t) <= INTERVAL / 2 ? candidate : null;
            const v = found ? found.val : null;
            chartData.push({ date: toDateTimeString(t), value: v, [primaryKey]: v });
        }
    } else {
        console.warn('normalizeTimeSeriesData: intraday data without timestamps');
    }

    return {
        data: chartData,
        isIntraday: true,
        currentDay: dateOf(dayData),
        currentIndex: targetIndex,
        totalDays: rows.length
    };
}
