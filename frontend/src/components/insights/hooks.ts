/**
 * Data hooks for the Insights and Compare pages: an abortable loader, the shared metric
 * catalog, the page-wide range presets and URL query state.
 */
import { useCallback, useEffect, useEffectEvent, useMemo, useState } from 'react';
import { isAbortError } from '@/lib/api';
import { dataApi, type MetricInfo, type MetricsOverview } from '@/lib/data-api';
import { insightsApi } from '@/lib/insights-api';
import { navigate, useRoute } from '@/lib/router';
import { shiftDay } from '@/components/glow';

export interface Loaded<T> {
    /** Result for the current key (undefined while loading or after an error). */
    data: T | undefined;
    /** Last successful result for any key: keep showing it (dimmed) while the next one loads. */
    stale: T | undefined;
    error: unknown;
    loading: boolean;
    retry: () => void;
}

/**
 * Runs `load` whenever `key` changes (null = idle) and aborts the previous request.
 * State is keyed, so nothing is set synchronously inside the effect.
 */
export function useLoad<T>(key: string | null, load: (signal: AbortSignal) => Promise<T>): Loaded<T> {
    const [nonce, setNonce] = useState(0);
    const token = key === null ? null : `${key}#${nonce}`;
    const [state, setState] = useState<{ token: string | null; data?: T; error?: unknown; last?: T }>({ token: null });
    const run = useEffectEvent((signal: AbortSignal) => load(signal));

    useEffect(() => {
        if (token === null) return;
        const controller = new AbortController();
        run(controller.signal).then(
            data => {
                if (!controller.signal.aborted) setState({ token, data, last: data });
            },
            error => {
                if (controller.signal.aborted || isAbortError(error)) return;
                setState(prev => ({ token, error, last: prev.last }));
            },
        );
        return () => controller.abort();
    }, [token]);

    const settled = token !== null && state.token === token;
    const retry = useCallback(() => setNonce(n => n + 1), []);
    return {
        data: settled ? state.data : undefined,
        stale: state.last,
        error: settled ? state.error : undefined,
        loading: token !== null && !settled,
        retry,
    };
}

// --- Metric catalog (shared by both pages, cached briefly) ---------------------------------

const CATALOG_TTL_MS = 2 * 60 * 1000;
let catalogCache: { at: number; promise: Promise<MetricsOverview> } | null = null;

function loadCatalog(): Promise<MetricsOverview> {
    const now = Date.now();
    if (catalogCache && now - catalogCache.at < CATALOG_TTL_MS) return catalogCache.promise;
    // Not tied to one component's AbortSignal: several sections share the same request.
    const promise = dataApi.metrics();
    catalogCache = { at: now, promise };
    promise.catch(() => {
        if (catalogCache?.promise === promise) catalogCache = null;
    });
    return promise;
}

export interface Catalog {
    overview: MetricsOverview | undefined;
    byId: Map<string, MetricInfo>;
    loading: boolean;
    error: unknown;
    retry: () => void;
}

export function useCatalog(): Catalog {
    const loaded = useLoad('catalog', () => loadCatalog());
    const overview = loaded.data ?? loaded.stale;
    const byId = useMemo(() => new Map((overview?.metrics ?? []).map(m => [m.id, m])), [overview]);
    const { loading, error, retry } = loaded;
    const retryFresh = useCallback(() => {
        catalogCache = null;
        retry();
    }, [retry]);
    return { overview, byId, loading, error, retry: retryFresh };
}

// --- Range presets ------------------------------------------------------------------------

export type RangePreset = '30d' | '90d' | '1y' | 'all';

export const RANGE_OPTIONS: { value: RangePreset; label: string }[] = [
    { value: '30d', label: '30d' },
    { value: '90d', label: '90d' },
    { value: '1y', label: '1y' },
    { value: 'all', label: 'All' },
];

const RANGE_DAYS: Record<Exclude<RangePreset, 'all'>, number> = { '30d': 30, '90d': 90, '1y': 365 };

export function isRangePreset(v: string | undefined): v is RangePreset {
    return v === '30d' || v === '90d' || v === '1y' || v === 'all';
}

/** "the last 90 days", "all your data". */
export function rangePhrase(preset: RangePreset): string {
    switch (preset) {
        case '30d':
            return 'the last 30 days';
        case '90d':
            return 'the last 90 days';
        case '1y':
            return 'the last year';
        default:
            return 'all your data';
    }
}

/** Start/end days of a preset, ending on the last day with data. */
export function resolveRange(preset: RangePreset, dataRange: { first: string; last: string } | null | undefined) {
    if (!dataRange) return null;
    const { first, last } = dataRange;
    if (preset === 'all') return { start: first, end: last };
    const start = shiftDay(last, -(RANGE_DAYS[preset] - 1));
    return { start: start < first ? first : start, end: last };
}

/**
 * Query params for the insights endpoints. 90 days ending on the last data day is the
 * server's default for tags and correlations, so that one is sent without dates and can
 * start before the catalog (with the data range) has arrived.
 */
export function rangeParams(
    preset: RangePreset,
    dataRange: { first: string; last: string } | null | undefined,
): { start?: string; end?: string } | null {
    if (preset === '90d') return {};
    return resolveRange(preset, dataRange);
}

// --- URL query state -----------------------------------------------------------------------

/**
 * Reads and writes the current route's query (`#/insights?range=1y`). Writes replace the
 * history entry so stepping through options doesn't fill the back stack.
 */
export function useQueryState(): [Record<string, string>, (patch: Record<string, string | null | undefined>) => void] {
    const route = useRoute();
    const { query, path } = route;
    const update = useCallback(
        (patch: Record<string, string | null | undefined>) => {
            const next = new URLSearchParams(query);
            for (const [k, v] of Object.entries(patch)) {
                if (v === null || v === undefined || v === '') next.delete(k);
                else next.set(k, v);
            }
            const qs = next.toString();
            navigate(`${path}${qs ? `?${qs}` : ''}`, { replace: true });
        },
        [query, path],
    );
    return [query, update];
}

/** Tag effects for a period (insights engine). */
export function useTagImpact(params: { start?: string; end?: string } | null) {
    const key = params ? `tags|${params.start ?? ''}|${params.end ?? ''}` : null;
    return useLoad(key, signal => insightsApi.tags(params ?? {}, signal));
}
