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
