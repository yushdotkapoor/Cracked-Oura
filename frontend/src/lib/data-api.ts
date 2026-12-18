/**
 * Typed client for the data API (backend/src/data_api.py, routes in backend/src/api/data_routes.py).
 * Dates are 'YYYY-MM-DD'; times are local wall-clock 'YYYY-MM-DDTHH:MM:SS' (no offset: never convert).
 */
import { request } from '@/lib/api';

export type MetricCategory = 'sleep' | 'readiness' | 'activity' | 'night' | 'body' | 'stress';
export type MetricKind = 'number' | 'score' | 'duration' | 'time_of_day' | 'ordinal';

export interface MetricInfo {
    id: string;
    label: string;
    unit: string;
    category: MetricCategory;
    higher_is_better: boolean | null;
    decimals: number;
    description: string;
    kind: MetricKind;
}

export interface MetricsOverview {
    metrics: MetricInfo[];
    categories: MetricCategory[];
    data_range: { first: string; last: string } | null;
}

export type SeriesAgg = 'day' | 'week' | 'month';

export interface SeriesPoint {
    t: string;
    v: number | null;
}

export interface SeriesResponse {
    start: string;
    end: string;
    agg: SeriesAgg;
    series: Record<string, SeriesPoint[]>;
}

export interface Contributor {
    key: string;
    label: string;
    value: number | null;
    /** Catalog metric id (e.g. "sleep.deep_sleep") or null when the key isn't in the catalog. */
    id: string | null;
}

export interface ScoreBlock {
    score: number | null;
    contributors: Contributor[];
}

/** One of our own scores (get_day's `own_scores`): computed by this app from ring data, not on Oura's scale. */
export interface OwnScore {
    /** "own.sleep_score" / "own.readiness_score"; not in /api/metrics (see OWN_SCORE_INFO). */
    id: string;
    score: number | null;
    /** Shown, but its baselines are still settling (7-13 nights). */
    calibrating: boolean;
    /** Why the score is missing or calibrating ("No night recorded", "Calibrating: 4 of 7 nights"). */
    reason: string | null;
    contributors: { key: string; label: string; score: number | null; input: number | string | null; unit: string | null }[];
}

/** Null outside ring intervals; a component the owner hasn't turned on is null. */
export interface OwnScores {
    version: string;
    sleep: OwnScore | null;
    readiness: OwnScore | null;
    activity: OwnScore | null;
}

export interface TagRef {
    id: string;
    code: string | null;
    label: string;
    start_time: string | null;
    end_time: string | null;
}

export interface Workout {
    id: string;
    activity: string | null;
    intensity: string | null;
    start_time: string | null;
    end_time: string | null;
    calories: number | null;
    distance: number | null;
}

export interface NightGlance {
    session_id: string;
    bedtime_start: string | null;
    bedtime_end: string | null;
    total_sleep_s: number | null;
    deep_s: number | null;
    rem_s: number | null;
    light_s: number | null;
    awake_s: number | null;
    efficiency: number | null;
    latency_s: number | null;
}

export type ResilienceLevel = 'limited' | 'adequate' | 'solid' | 'strong' | 'exceptional';

export interface DayDetail {
    day: string;
    prev_day: string | null;
    next_day: string | null;
    scores: {
        sleep: ScoreBlock;
        readiness: ScoreBlock & { temperature_deviation: number | null };
        activity: ScoreBlock;
    };
    /** Our own scores; absent from older servers, null outside ring intervals. Oura's `scores` win wherever present. */
    own_scores?: OwnScores | null;
    /** Metric id -> value in display units (see MetricInfo.unit). */
    metrics: Record<string, number | null>;
    night: NightGlance | null;
    /** Tags logged on this day. */
    tags: TagRef[];
    /** Tags whose effect lands on this day's night (logged the evening before). */
    night_tags: TagRef[];
    workouts: Workout[];
    resilience: ResilienceLevel | null;
}

export type Stage = 'deep' | 'light' | 'rem' | 'awake';

export interface NightSession {
    id: string;
    type: string | null;
    is_main: boolean;
    bedtime_start: string | null;
    bedtime_end: string | null;
    summary: {
        total_sleep_s: number | null;
        deep_s: number | null;
        rem_s: number | null;
        light_s: number | null;
        awake_s: number | null;
        time_in_bed_s: number | null;
        efficiency: number | null;
        latency_s: number | null;
        average_hrv: number | null;
        average_heart_rate: number | null;
        lowest_heart_rate: number | null;
        average_breath: number | null;
        restless_periods: number | null;
    };
    hypnogram: { t: string; stage: Stage }[];
    heart_rate: SeriesPoint[];
    hrv: SeriesPoint[];
    movement: SeriesPoint[];
}

export interface NightDetail {
    day: string;
    prev_day: string | null;
    next_day: string | null;
    sessions: NightSession[];
}

export interface TagEvent extends TagRef {
    day: string;
    /** The sleep/readiness day the tag can affect. */
    night_day: string;
}

export interface TagsResponse {
    tags: TagEvent[];
    summary: { code: string | null; label: string; count: number; first: string; last: string }[];
}

function query(params: Record<string, string | number | undefined | null>): string {
    const q = new URLSearchParams();
    for (const [k, v] of Object.entries(params)) {
        if (v !== undefined && v !== null && v !== '') q.set(k, String(v));
    }
    const s = q.toString();
    return s ? `?${s}` : '';
}

export const dataApi = {
    metrics: (signal?: AbortSignal) => request<MetricsOverview>('/api/metrics', { signal }),

    series: (
        ids: string[],
        opts: { start?: string; end?: string; agg?: SeriesAgg } = {},
        signal?: AbortSignal,
    ) => request<SeriesResponse>(`/api/metrics/series${query({ ids: ids.join(','), ...opts })}`, { signal }),

    /** `day` = 'YYYY-MM-DD' or 'latest'. 404 (ApiError) when the day has no data. */
    day: (day: string, signal?: AbortSignal) =>
        request<DayDetail>(`/api/day/${encodeURIComponent(day)}`, { signal }),

    /** `day` = 'YYYY-MM-DD' or 'latest'. 404 when there's no sleep session that day. */
    night: (day: string, signal?: AbortSignal) =>
        request<NightDetail>(`/api/nights/${encodeURIComponent(day)}`, { signal }),

    tags: (opts: { start?: string; end?: string } = {}, signal?: AbortSignal) =>
        request<TagsResponse>(`/api/tags${query(opts)}`, { signal }),
};

export { query as buildQuery };
