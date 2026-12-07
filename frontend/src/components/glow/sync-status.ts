/**
 * One shared poller of GET /api/automation/status for every SyncStatusPill and SyncBanner
 * on screen: polls every 60 s (every 15 s while a sync runs), and again when the window
 * regains focus. It only runs while something is subscribed.
 */
import { useSyncExternalStore } from 'react';
import { parseISO, isValid } from 'date-fns';
import { api, ApiError } from '@/lib/api';
import type { AutomationState, AutomationStatus } from '@/types/api';
import { formatAgo } from './dates';

export interface SyncSnapshot {
    status: AutomationStatus | null;
    /** The last poll failed (server unreachable etc.); `status` is the last good one. */
    failed: boolean;
}

const POLL_MS = 60_000;
const BUSY_POLL_MS = 15_000;
/** A sync older than this counts as stale. */
export const STALE_AFTER_MS = 36 * 60 * 60 * 1000;

const PROGRESS_STATES: ReadonlySet<AutomationState> = new Set<AutomationState>([
    'preparing',
    'logging_in',
    'requesting_export',
    'waiting_for_export',
    'downloading',
    'ingesting',
]);

let snapshot: SyncSnapshot = { status: null, failed: false };
const listeners = new Set<() => void>();
let timer: number | undefined;
let controller: AbortController | null = null;

function emit(next: SyncSnapshot) {
    snapshot = next;
    for (const listener of listeners) listener();
}

function schedule(delay: number) {
    window.clearTimeout(timer);
    if (listeners.size > 0) timer = window.setTimeout(() => void poll(), delay);
}

async function poll() {
    controller?.abort();
    const current = new AbortController();
    controller = current;
    try {
        const status = await api.getAutomationStatus(current.signal);
        if (controller !== current) return;
        emit({ status, failed: false });
        schedule(isSyncing(status) ? BUSY_POLL_MS : POLL_MS);
    } catch (err) {
        if (controller !== current || (err instanceof DOMException && err.name === 'AbortError')) return;
        // 401 is handled by the auth gate; everything else keeps the last status and retries later.
        if (!(err instanceof ApiError && err.status === 401)) emit({ status: snapshot.status, failed: true });
        schedule(POLL_MS);
    }
}

function onFocus() {
    if (document.visibilityState === 'visible') void poll();
}

function subscribe(listener: () => void) {
    listeners.add(listener);
    if (listeners.size === 1) {
        window.addEventListener('focus', onFocus);
        document.addEventListener('visibilitychange', onFocus);
        void poll();
    }
    return () => {
        listeners.delete(listener);
        if (listeners.size === 0) {
            window.removeEventListener('focus', onFocus);
            document.removeEventListener('visibilitychange', onFocus);
            window.clearTimeout(timer);
            controller?.abort();
            controller = null;
        }
    };
}

const getSnapshot = () => snapshot;

/** Live automation status, shared by every subscriber. */
export function useSyncStatus(): SyncSnapshot {
    return useSyncExternalStore(subscribe, getSnapshot, getSnapshot);
}

/** Push a status you just received (e.g. from a settings action) to every pill and banner. */
export function publishSyncStatus(status: AutomationStatus) {
    controller?.abort();
    controller = null;
    emit({ status, failed: false });
    schedule(isSyncing(status) ? BUSY_POLL_MS : POLL_MS);
}

/** Re-poll now. */
export function refreshSyncStatus() {
    if (listeners.size > 0) void poll();
}

export function isSyncing(status: AutomationStatus): boolean {
    return status.busy || PROGRESS_STATES.has(status.state);
}

export type SyncKind = 'loading' | 'unavailable' | 'syncing' | 'otp' | 'login' | 'error' | 'never' | 'stale' | 'synced';

export interface SyncSummary {
    kind: SyncKind;
    /** Short pill text: "Synced 2h ago", "Syncing…", "Code needed". */
    label: string;
    /** Last successful sync, if any. */
    lastSync: Date | null;
}

/** Turns a status into what the pill and banner show. */
export function summarizeSync(snap: SyncSnapshot, now: Date = new Date()): SyncSummary {
    const { status } = snap;
    if (!status) {
        return snap.failed
            ? { kind: 'unavailable', label: 'Sync status unavailable', lastSync: null }
            : { kind: 'loading', label: 'Checking sync…', lastSync: null };
    }
    const parsed = status.last_run ? parseISO(status.last_run) : null;
    const lastSync = parsed && isValid(parsed) ? parsed : null;

    if (status.state === 'otp_required') return { kind: 'otp', label: 'Code needed', lastSync };
    if (isSyncing(status)) return { kind: 'syncing', label: 'Syncing…', lastSync };
    // A login code went unanswered: syncing waits for a new one.
    if (status.login_retry_action) return { kind: 'login', label: 'Sign-in needed', lastSync };
    if (status.state === 'error') return { kind: 'error', label: 'Sync failed', lastSync };
    if (!lastSync) return { kind: 'never', label: 'Not synced yet', lastSync };
    const ago = formatAgo(lastSync, now);
    const label = ago === 'just now' ? 'Synced just now' : `Synced ${ago}`;
    if (now.getTime() - lastSync.getTime() > STALE_AFTER_MS) return { kind: 'stale', label, lastSync };
    return { kind: 'synced', label, lastSync };
}
