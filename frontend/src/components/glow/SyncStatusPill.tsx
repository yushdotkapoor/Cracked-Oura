import { Loader2 } from 'lucide-react';
import { navigate } from '@/lib/router';
import { cn } from '@/lib/utils';
import { summarizeSync, useSyncStatus, type SyncKind } from './sync-status';

const DOT: Record<SyncKind, string> = {
    loading: 'bg-white/30',
    unavailable: 'bg-glow-neutral',
    syncing: 'bg-glow-accent',
    otp: 'bg-glow-accent animate-glow-pulse motion-reduce:animate-none',
    login: 'bg-glow-accent animate-glow-pulse motion-reduce:animate-none',
    error: 'bg-glow-bad',
    never: 'bg-glow-neutral',
    stale: 'bg-glow-warn',
    synced: 'bg-glow-good',
};

const GLOW: Partial<Record<SyncKind, string>> = {
    syncing: '0 0 10px var(--g-accent)',
    otp: '0 0 10px var(--g-accent)',
    login: '0 0 10px var(--g-accent)',
    error: '0 0 10px var(--g-bad)',
    stale: '0 0 8px var(--g-warn)',
    synced: '0 0 8px var(--g-good)',
};

const TEXT: Partial<Record<SyncKind, string>> = {
    otp: 'text-glow-text',
    login: 'text-glow-text',
    error: 'text-[#fca5a5]',
};

export interface SyncStatusPillProps {
    /** Dot only (collapsed sidebar). The full status is still in the accessible name and tooltip. */
    compact?: boolean;
    className?: string;
}

/**
 * Self-contained sync status ("Synced 2h ago" / "Syncing…" / "Code needed" / "Sync failed").
 * Polls /api/automation/status (shared with SyncBanner); clicking opens #/settings.
 */
export function SyncStatusPill({ compact = false, className }: SyncStatusPillProps) {
    const snap = useSyncStatus();
    const summary = summarizeSync(snap);
    const title = summary.lastSync ? `Last sync: ${summary.lastSync.toLocaleString()}` : undefined;

    return (
        <button
            type="button"
            onClick={() => navigate('/settings')}
            title={title}
            aria-label={`Sync status: ${summary.label}. Open sync settings`}
            className={cn(
                // The visible pill is 32px; the ::before extends the hit area to 44px.
                "relative inline-flex h-8 shrink-0 items-center gap-2 rounded-full border border-white/[0.08] bg-white/[0.05] text-xs font-medium text-glow-muted transition-colors before:absolute before:-inset-x-1 before:-inset-y-1.5 before:content-[''] hover:border-white/[0.14] hover:bg-white/[0.08] hover:text-glow-text focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70",
                compact ? 'w-8 justify-center' : 'pl-2.5 pr-3',
                TEXT[summary.kind],
                className,
            )}
        >
            {summary.kind === 'syncing' ? (
                <Loader2 className="h-3.5 w-3.5 shrink-0 animate-spin text-glow-accent motion-reduce:animate-none" aria-hidden="true" />
            ) : (
                <span
                    aria-hidden="true"
                    className={cn('h-2 w-2 shrink-0 rounded-full', DOT[summary.kind])}
                    style={GLOW[summary.kind] ? { boxShadow: GLOW[summary.kind] } : undefined}
                />
            )}
            {!compact && <span className="truncate whitespace-nowrap">{summary.label}</span>}
        </button>
    );
}
