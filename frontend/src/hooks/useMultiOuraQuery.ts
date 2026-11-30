import { useEffect, useMemo, useState } from 'react';

import { api, isAbortError } from '@/lib/api';

/** One merged row per date: `date`, `timestamp` and one key per requested path. */
export type MergedRow = { date: string; timestamp: string } & Record<string, unknown>;

/** Fetches several `/api/query` paths in parallel and merges them by date (oldest first). */
export function useMultiOuraQuery(paths: string[], startDate?: string, endDate?: string) {
    const [data, setData] = useState<MergedRow[]>([]);
    const [loading, setLoading] = useState(false);
    const [error, setError] = useState<string | null>(null);
    // A stable key so callers can pass a fresh array every render.
    const pathsKey = useMemo(() => JSON.stringify(paths ?? []), [paths]);

    useEffect(() => {
        const list = JSON.parse(pathsKey) as string[];
        let cancelled = false;

        const fetchData = async () => {
            if (list.length === 0) {
                setData([]);
                return;
            }
            setLoading(true);
            setError(null);
            try {
                const results = await Promise.all(
                    list.map(async path => ({ path, rows: await api.getQuery<unknown>(path, startDate, endDate) })),
                );
                const merged = new Map<string, MergedRow>();
                for (const { path, rows } of results) {
                    for (const item of rows) {
                        let entry = merged.get(item.date);
                        if (!entry) {
                            entry = { date: item.date, timestamp: item.date };
                            merged.set(item.date, entry);
                        }
                        entry[path] = item.value;
                    }
                }
                const sorted = Array.from(merged.values()).sort(
                    (a, b) => new Date(a.date).getTime() - new Date(b.date).getTime(),
                );
                if (!cancelled) setData(sorted);
            } catch (err) {
                if (cancelled || isAbortError(err)) return;
                setError(err instanceof Error ? err.message : 'Unknown error');
                console.error('Multi Query Error:', err);
            } finally {
                if (!cancelled) setLoading(false);
            }
        };

        void fetchData();
        return () => {
            cancelled = true;
        };
    }, [pathsKey, startDate, endDate]);

    return { data, loading, error };
}
