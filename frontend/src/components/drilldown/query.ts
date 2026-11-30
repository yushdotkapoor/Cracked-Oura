/**
 * A tiny keyed request cache for the Today / Sleep pages and the drill-down sheet.
 *
 *   const day = useQuery(`day:${d}`, signal => dataApi.day(d, signal));
 *
 * - Results are shared by key and kept for a few minutes, so stepping back to a day (or opening
 *   the same drill-down twice) renders instantly.
 * - Every in-flight request has an AbortController: when the last component using a key unmounts
 *   (or switches to another key) before it finished, the request is aborted.
 * - `invalidateQueries()` refetches what's on screen (keeping the old data until the new arrives)
 *   and forgets the rest; pages call it when a sync finishes.
 */
import { useCallback, useEffect, useLayoutEffect, useRef, useSyncExternalStore } from 'react';
import { ApiError, isAbortError } from '@/lib/api';

export type QueryStatus = 'loading' | 'success' | 'error';

interface Snapshot {
    status: QueryStatus;
    data?: unknown;
    error?: unknown;
    /** When `data` arrived (ms). */
    at: number;
}

type Fetcher<T> = (signal: AbortSignal) => Promise<T>;

const FRESH_MS = 5 * 60_000;
const MAX_IDLE_ENTRIES = 160;

const snapshots = new Map<string, Snapshot>();
const controllers = new Map<string, AbortController>();
const users = new Map<string, number>();
const fetchers = new Map<string, Fetcher<unknown>>();
const listeners = new Set<() => void>();

function emit() {
    for (const listener of listeners) listener();
}

function subscribe(listener: () => void) {
    listeners.add(listener);
    return () => {
        listeners.delete(listener);
    };
}

/** Drop the oldest unused entries once the cache grows past its cap. */
function prune() {
    if (snapshots.size <= MAX_IDLE_ENTRIES) return;
    for (const key of snapshots.keys()) {
        if (snapshots.size <= MAX_IDLE_ENTRIES) break;
        if ((users.get(key) ?? 0) === 0 && !controllers.has(key)) {
            snapshots.delete(key);
            fetchers.delete(key);
        }
    }
}

function run(key: string, fetcher: Fetcher<unknown>) {
    controllers.get(key)?.abort();
    const controller = new AbortController();
    controllers.set(key, controller);
    fetchers.set(key, fetcher);
    const previous = snapshots.get(key);
    // Keep showing the previous data while refreshing it.
    snapshots.set(key, { status: 'loading', data: previous?.data, at: previous?.at ?? 0 });
    emit();

    let promise: Promise<unknown>;
    try {
        promise = fetcher(controller.signal);
    } catch (error) {
        promise = Promise.reject(error);
    }
    promise.then(
        data => {
            if (controllers.get(key) !== controller) return;
            controllers.delete(key);
            snapshots.set(key, { status: 'success', data, at: Date.now() });
            prune();
            emit();
        },
        error => {
            if (controllers.get(key) !== controller) return;
            controllers.delete(key);
            if (isAbortError(error)) {
                snapshots.delete(key);
            } else {
                const prev = snapshots.get(key);
                snapshots.set(key, { status: 'error', error, data: prev?.data, at: prev?.at ?? 0 });
            }
            emit();
        },
    );
}

function needsFetch(snap: Snapshot | undefined): boolean {
    if (!snap) return true;
    if (snap.status === 'loading') return false;
    if (snap.status === 'error') return true;
    return Date.now() - snap.at > FRESH_MS;
}

function acquire(key: string, fetcher: Fetcher<unknown>) {
    users.set(key, (users.get(key) ?? 0) + 1);
    if (needsFetch(snapshots.get(key)) && !controllers.has(key)) run(key, fetcher);
}

function release(key: string) {
    const left = (users.get(key) ?? 1) - 1;
    if (left > 0) {
        users.set(key, left);
        return;
    }
    users.delete(key);
    const controller = controllers.get(key);
    if (controller) {
        // Nobody wants it any more: stop the request and forget the half-finished entry.
        controllers.delete(key);
        controller.abort();
        const snap = snapshots.get(key);
        if (snap && snap.data === undefined) snapshots.delete(key);
        else if (snap) snapshots.set(key, { ...snap, status: snap.at ? 'success' : 'error' });
        emit();
    }
}

/** Fetch `key` in the background (no-op when it's cached and fresh, or already loading). */
export function prefetchQuery<T>(key: string, fetcher: Fetcher<T>) {
    if (needsFetch(snapshots.get(key)) && !controllers.has(key)) run(key, fetcher as Fetcher<unknown>);
}

/** Store data fetched under another key (e.g. `day:latest` -> `day:2026-11-30`) unless it's already cached. */
export function seedQuery<T>(key: string, data: T) {
    const snap = snapshots.get(key);
    if (snap?.status === 'success' && Date.now() - snap.at < FRESH_MS) return;
    if (controllers.has(key)) return;
    snapshots.set(key, { status: 'success', data, at: Date.now() });
    emit();
}

/** Refetch every query that's on screen (matching `match`), forget the others. */
export function invalidateQueries(match: (key: string) => boolean = () => true) {
    for (const key of Array.from(snapshots.keys())) {
        if (!match(key)) continue;
        const fetcher = fetchers.get(key);
        if ((users.get(key) ?? 0) > 0 && fetcher) run(key, fetcher);
        else if (!controllers.has(key)) {
            snapshots.delete(key);
            fetchers.delete(key);
        }
    }
    emit();
}

export interface QueryResult<T> {
    data: T | undefined;
    error: unknown;
    status: QueryStatus | 'idle';
    /** No data yet and a request is (about to be) in flight. */
    pending: boolean;
    /** Refetch now (e.g. a Retry button). */
    reload: () => void;
}

/**
 * Data for `key` (null = don't fetch). `fetcher` must return the same data for the same key;
 * it is called with an AbortSignal.
 */
export function useQuery<T>(key: string | null, fetcher: Fetcher<T>): QueryResult<T> {
    const getSnapshot = useCallback(() => (key === null ? undefined : snapshots.get(key)), [key]);
    const snap = useSyncExternalStore(subscribe, getSnapshot, getSnapshot);

    const fetcherRef = useRef(fetcher);
    useLayoutEffect(() => {
        fetcherRef.current = fetcher;
    });

    useEffect(() => {
        if (key === null) return;
        acquire(key, signal => fetcherRef.current(signal));
        return () => release(key);
    }, [key]);

    const reload = useCallback(() => {
        if (key !== null) run(key, signal => fetcherRef.current(signal));
    }, [key]);

    const status: QueryResult<T>['status'] = key === null ? 'idle' : snap?.status ?? 'loading';
    return {
        data: snap?.data as T | undefined,
        error: snap?.status === 'error' ? snap.error : undefined,
        status,
        pending: key !== null && snap?.data === undefined && status === 'loading',
        reload,
    };
}

/** True for a 404 (the API's "nothing recorded for that day"). */
export function isNotFound(error: unknown): boolean {
    return error instanceof ApiError && error.status === 404;
}
