/**
 * What the advisor page needs to know about the data (one round of parallel requests, cached
 * for a few minutes): metric labels for the step chips, the data range, the most-used tag and
 * the latest day's readiness, so the suggested questions fit this person's data.
 */
import { useEffect, useState } from 'react';
import { subDays } from 'date-fns';
import { isAbortError } from '@/lib/api';
import { dataApi, type DayDetail, type MetricInfo } from '@/lib/data-api';
import { toDay } from '@/components/glow';

export interface AdvisorDataContext {
    /** Metric labels by id. */
    labels: Map<string, string>;
    /** Metric info by lower-cased label (tables only carry labels). */
    byLabel: Map<string, MetricInfo>;
    range: { first: string; last: string } | null;
    /** The most logged tag recently (alcohol first, when logged). */
    topTag: { code: string; label: string } | null;
    latest: { day: string; readiness: number | null } | null;
}

export type AdvisorDataState =
    | { status: 'loading'; data: AdvisorDataContext | null }
    | { status: 'ready'; data: AdvisorDataContext }
    | { status: 'error'; data: AdvisorDataContext | null };

/**
 * Oura's readiness only, never our own score: the suggestions' 70 / 85 cut-offs are on Oura's scale
 * (pinned by RingOnlyDay.test.ts).
 */
export function latestReadiness(day: Pick<DayDetail, 'day' | 'scores'>): { day: string; readiness: number | null } {
    return { day: day.day, readiness: day.scores.readiness.score };
}

const CACHE_MS = 5 * 60 * 1000;
let cache: { at: number; data: AdvisorDataContext } | null = null;

async function load(signal: AbortSignal): Promise<AdvisorDataContext> {
    const tagsStart = toDay(subDays(new Date(), 120));
    const [metrics, tags] = await Promise.all([
        dataApi.metrics(signal),
        dataApi.tags({ start: tagsStart }, signal).catch(err => {
            if (isAbortError(err)) throw err;
            return null;
        }),
    ]);
    // Only with data: an empty database has no latest day (and would log a 404).
    const latest = metrics.data_range
        ? await dataApi.day(metrics.data_range.last, signal).catch(err => {
            if (isAbortError(err)) throw err;
            return null;
        })
        : null;
    const labels = new Map(metrics.metrics.map(m => [m.id, m.label] as const));
    const byLabel = new Map(metrics.metrics.map(m => [m.label.toLowerCase(), m] as const));
    const summary = (tags?.summary ?? []).filter(t => t.count >= 3).sort((a, b) => b.count - a.count);
    const pick = summary.find(t => t.code === 'tag_generic_alcohol') ?? summary[0] ?? null;
    return {
        labels,
        byLabel,
        range: metrics.data_range,
        topTag: pick ? { code: pick.code ?? '', label: pick.label } : null,
        latest: latest ? latestReadiness(latest) : null,
    };
}

function freshCache(): AdvisorDataContext | null {
    return cache && Date.now() - cache.at < CACHE_MS ? cache.data : null;
}

export function useAdvisorData(): AdvisorDataState {
    const [state, setState] = useState<AdvisorDataState>(() => {
        const fresh = freshCache();
        return fresh ? { status: 'ready', data: fresh } : { status: 'loading', data: cache?.data ?? null };
    });

    useEffect(() => {
        if (freshCache()) return;
        const controller = new AbortController();
        load(controller.signal)
            .then(data => {
                cache = { at: Date.now(), data };
                setState({ status: 'ready', data });
            })
            .catch(err => {
                if (isAbortError(err)) return;
                setState(prev => ({ status: 'error', data: prev.data }));
            });
        return () => controller.abort();
    }, []);

    return state;
}
