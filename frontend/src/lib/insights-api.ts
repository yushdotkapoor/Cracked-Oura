/**
 * Typed client for the insights engine (backend/src/insights, routes under /api/insights).
 * All statistics are computed on the server; the UI only presents them.
 */
import { request } from '@/lib/api';
import { buildQuery } from '@/lib/data-api';

export type BaselineStatus = 'above' | 'below' | 'normal' | 'unknown';

export interface BaselineMetric {
    id: string;
    label: string;
    unit: string;
    value: number | null;
    /** Median of the previous 28 days. */
    baseline: number | null;
    /** 25th / 75th percentile of the previous 28 days ("usual range"). */
    low: number | null;
    high: number | null;
    /** Robust z-score vs. the baseline. */
    z: number | null;
    status: BaselineStatus;
    /** true = better than usual, false = worse, null = neutral/normal/unknown. */
    good: boolean | null;
    n: number;
}

export interface BaselinesResponse {
    day: string | null;
    window_days: number;
    metrics: BaselineMetric[];
}

export interface BaselineSeries {
    id: string;
    label: string;
    unit: string;
    points: { t: string; v: number | null; baseline: number | null; low: number | null; high: number | null }[];
}

export type EventKind = 'possible_illness' | 'poor_recovery' | 'great_recovery';

export interface Anomaly {
    day: string;
    id: string;
    label: string;
    unit: string;
    value: number;
    baseline: number | null;
    z: number;
    direction: 'up' | 'down';
    good: boolean | null;
    /** Tags that plausibly explain it (labels). */
    tags: string[];
    /** Event kind it falls inside, if any. */
    event: EventKind | null;
    explained: boolean;
}

export interface InsightEvent {
    kind: EventKind;
    start: string;
    end: string;
    days: number;
    metrics: string[];
    summary: string;
}

/** Anomalies come sorted unexplained first, then by |z| (not chronologically). */
export interface AnomaliesResponse {
    anomalies: Anomaly[];
    events: InsightEvent[];
    counts: { total: number; explained: number; unexplained: number };
}

export type Strength = 'none' | 'weak' | 'moderate' | 'strong';

export interface CorrelationResult {
    id: string;
    label: string;
    rho: number;
    n: number;
    n_eff: number;
    ci_low: number;
    ci_high: number;
    p: number;
    strength: Strength | string;
    /** Same score family (e.g. a score vs. its own contributors): expected, not a finding. */
    derived: boolean;
    /** Survives the false-discovery-rate correction (using n_eff). */
    significant: boolean;
}

export interface CorrelationsResponse {
    target: string;
    lag: number;
    n_days: number;
    results: CorrelationResult[];
}

export interface CorrelationDetail {
    x: string;
    y: string;
    x_label: string;
    x_unit: string;
    y_label: string;
    y_unit: string;
    lag: number;
    rho: number | null;
    n: number;
    n_eff: number;
    ci_low: number | null;
    ci_high: number | null;
    p: number | null;
    slope: number | null;
    intercept: number | null;
    strength: Strength | string;
    derived: boolean;
    points: { t: string; x: number; y: number }[];
    bins: { x_low: number; x_high: number; y_mean: number | null; n: number }[];
}

export type Confidence = 'low' | 'medium' | 'high';

export interface TagEffect {
    id: string;
    label: string;
    unit: string;
    /** Weekday-matched means, illness days excluded. */
    with_mean: number | null;
    without_mean: number | null;
    diff: number | null;
    /** Unadjusted difference, for transparency. */
    raw_diff: number | null;
    pct: number | null;
    effect_size: number | null;
    ci_low: number | null;
    ci_high: number | null;
    n_with: number;
    n_without: number;
    confidence: Confidence;
    good: boolean | null;
}

export interface TagImpact {
    code: string | null;
    label: string;
    count: number;
    excluded_days: number;
    /** Sorted by |effect_size|. */
    effects: TagEffect[];
}

export interface TagImpactResponse {
    tags: TagImpact[];
}

export interface CompareMetric {
    id: string;
    label: string;
    unit: string;
    a_mean: number | null;
    b_mean: number | null;
    a_median: number | null;
    b_median: number | null;
    /** a - b */
    diff: number | null;
    /** relative to b */
    pct: number | null;
    effect_size: number | null;
    good: boolean | null;
    a_n: number;
    b_n: number;
}

export interface CompareResponse {
    a: { start: string; end: string; days: number };
    b: { start: string; end: string; days: number };
    metrics: CompareMetric[];
    series: Record<string, { a: { offset: number; t: string; v: number | null }[]; b: { offset: number; t: string; v: number | null }[] }>;
}

export interface WeeklySummary {
    week_start: string | null;
    week_end: string | null;
    headline: string;
    sentences: string[];
    highlights: { kind: string; text: string; day?: string; id?: string }[];
    metrics: { id: string; label: string; unit: string; mean: number | null; prev_mean: number | null; baseline: number | null; pct_vs_baseline: number | null }[];
}

type Range = { start?: string; end?: string };

export const insightsApi = {
    baselines: (opts: { day?: string; ids?: string[] } = {}, signal?: AbortSignal) =>
        request<BaselinesResponse>(`/api/insights/baselines${buildQuery({ day: opts.day, ids: opts.ids?.join(',') })}`, { signal }),

    baselineSeries: (id: string, range: Range = {}, signal?: AbortSignal) =>
        request<BaselineSeries>(`/api/insights/baseline-series${buildQuery({ id, ...range })}`, { signal }),

    anomalies: (opts: Range & { min_z?: number; limit?: number } = {}, signal?: AbortSignal) =>
        request<AnomaliesResponse>(`/api/insights/anomalies${buildQuery(opts)}`, { signal }),

    correlations: (target: string, opts: Range & { lag?: 0 | 1 } = {}, signal?: AbortSignal) =>
        request<CorrelationsResponse>(`/api/insights/correlations${buildQuery({ target, ...opts })}`, { signal }),

    correlation: (x: string, y: string, opts: Range & { lag?: 0 | 1 } = {}, signal?: AbortSignal) =>
        request<CorrelationDetail>(`/api/insights/correlation${buildQuery({ x, y, ...opts })}`, { signal }),

    tags: (opts: Range & { ids?: string[] } = {}, signal?: AbortSignal) =>
        request<TagImpactResponse>(`/api/insights/tags${buildQuery({ start: opts.start, end: opts.end, ids: opts.ids?.join(',') })}`, { signal }),

    compare: (
        opts: { a_start?: string; a_end?: string; b_start?: string; b_end?: string; ids?: string[] } = {},
        signal?: AbortSignal,
    ) =>
        request<CompareResponse>(
            `/api/insights/compare${buildQuery({ a_start: opts.a_start, a_end: opts.a_end, b_start: opts.b_start, b_end: opts.b_end, ids: opts.ids?.join(',') })}`,
            { signal },
        ),

    summary: (weekEnd?: string, signal?: AbortSignal) =>
        request<WeeklySummary>(`/api/insights/summary${buildQuery({ week_end: weekEnd })}`, { signal }),
};
