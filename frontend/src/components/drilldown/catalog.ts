/** The metric catalog (`GET /api/metrics`), fetched once and shared. */
import { useMemo } from 'react';
import { dataApi, type MetricInfo, type MetricsOverview } from '@/lib/data-api';
import { useQuery } from './query';

export interface Catalog {
    byId: Map<string, MetricInfo>;
    /** First / last day with any data, or null for an empty database. */
    range: { first: string; last: string } | null;
}

export const CATALOG_KEY = 'metrics';

export function useCatalog() {
    const q = useQuery<MetricsOverview>(CATALOG_KEY, signal => dataApi.metrics(signal));
    const catalog = useMemo<Catalog | undefined>(() => {
        if (!q.data) return undefined;
        return { byId: new Map(q.data.metrics.map(m => [m.id, m])), range: q.data.data_range };
    }, [q.data]);
    return { ...q, catalog };
}

/** A stand-in when the catalog hasn't loaded (or doesn't know the id). */
export function fallbackInfo(id: string, label?: string): MetricInfo {
    return {
        id,
        label: label ?? id,
        unit: '',
        category: (id.split('.')[0] as MetricInfo['category']) ?? 'sleep',
        higher_is_better: null,
        decimals: 0,
        description: '',
        kind: id.endsWith('.score') ? 'score' : 'number',
    };
}
