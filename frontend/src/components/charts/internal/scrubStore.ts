/* Crosshair position store: one per chart, or shared between charts with the same syncId. */
import { useState, useSyncExternalStore } from 'react';

export interface ScrubStore {
    get(): number | null;
    set(x: number | null): void;
    subscribe(listener: () => void): () => void;
}

export function createScrubStore(): ScrubStore {
    let value: number | null = null;
    const listeners = new Set<() => void>();
    return {
        get: () => value,
        set: (x) => {
            const next = x === null || !Number.isFinite(x) ? null : x;
            if (next === value) return;
            value = next;
            listeners.forEach(l => l());
        },
        subscribe: (listener) => {
            listeners.add(listener);
            return () => { listeners.delete(listener); };
        },
    };
}

const shared = new Map<string, ScrubStore>();

function sharedStore(id: string): ScrubStore {
    let s = shared.get(id);
    if (!s) {
        s = createScrubStore();
        shared.set(id, s);
    }
    return s;
}

/** The chart's crosshair store (stable for a given syncId). */
export function useScrubStore(syncId?: string): ScrubStore {
    const [local] = useState(createScrubStore);
    return syncId ? sharedStore(syncId) : local;
}

export function useScrubValue(store: ScrubStore): number | null {
    return useSyncExternalStore(store.subscribe, store.get, store.get);
}
