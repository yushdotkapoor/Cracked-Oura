/** Data hooks and lists for the Today page. */
import { useMemo } from 'react';
import { shiftDay } from '@/components/glow';
import { useQuery } from '@/components/drilldown/query';
import { insightsApi } from '@/lib/insights-api';

export const TODAY_TILES = [
    'night.average_hrv',
    'night.lowest_heart_rate',
    'night.total_sleep',
    'night.deep_sleep',
    'night.rem_sleep',
    'night.efficiency',
    'night.latency',
    'readiness.temperature_deviation',
    'night.average_breath',
    'activity.steps',
] as const;

/**
 * A tile's stand-in when Oura's value is missing: a day recorded by the ring alone has no Oura
 * temperature deviation, so the tile shows the one this app computes from the ring's raw readings.
 */
const TILE_FALLBACK: Partial<Record<(typeof TODAY_TILES)[number], string>> = {
    'readiness.temperature_deviation': 'body.skin_temp_deviation',
};

/** The metric a tile shows: its own, or its stand-in when only the stand-in has a value. */
export function tileSource(id: (typeof TODAY_TILES)[number], metrics: Record<string, number | null>): string {
    const fallback = TILE_FALLBACK[id];
    return metrics[id] == null && fallback != null && metrics[fallback] != null ? fallback : id;
}

/** 30 days of the metric with its rolling usual range (same cache key as the drill-down's 30-day history). */
export function useSparkline(id: string, day: string | null) {
    const start = day ? shiftDay(day, -29) : '';
    const q = useQuery(day ? `bseries:${id}:${start}:${day}` : null, signal => insightsApi.baselineSeries(id, { start, end: day! }, signal));
    const data = useMemo(() => {
        const points = q.data?.points;
        if (!points) return null;
        return {
            points: points.map(p => ({ t: p.t, v: p.v })),
            band: { points: points.map(p => ({ t: p.t, low: p.low, high: p.high })) },
        };
    }, [q.data]);
    return { ...q, spark: data };
}
