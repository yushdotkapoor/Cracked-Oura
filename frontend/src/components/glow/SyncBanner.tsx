import { useState, type CSSProperties } from 'react';
import { AnimatePresence, motion, useReducedMotion } from 'motion/react';
import { ArrowRight, Clock, KeyRound, TriangleAlert, X } from 'lucide-react';
import { format } from 'date-fns';
import { Link } from '@/lib/router';
import { cn } from '@/lib/utils';
import { summarizeSync, useSyncStatus, type SyncSummary } from './sync-status';

interface BannerContent {
    key: string;
    tone: string;
    icon: typeof Clock;
    title: string;
    body: string;
    action: string;
}

function bannerFor(summary: SyncSummary, lastError: string | null, message: string, now: Date): BannerContent | null {
    const lastKey = summary.lastSync?.toISOString() ?? 'never';
    switch (summary.kind) {
        case 'otp':
            return {
                key: `otp:${lastKey}`,
                tone: 'var(--g-accent)',
                icon: KeyRound,
                title: 'Oura sent you a login code — enter it',
                body: "Syncing is paused until you enter the code from Oura's email.",
                action: 'Enter code',
            };
        case 'login':
            return {
                key: `login:${lastKey}:${message}`,
                tone: 'var(--g-accent)',
                icon: KeyRound,
                title: 'Oura needs a new login code',
                body: message || "The last code wasn't entered in time, so syncing is paused.",
                action: 'Send new code',
            };
        case 'error':
            return {
                key: `error:${lastKey}:${lastError ?? ''}`,
                tone: 'var(--g-bad)',
                icon: TriangleAlert,
                title: 'Sync failed',
                body: lastError ? `${lastError}` : 'The last sync with Oura did not finish.',
                action: 'Review',
            };
        case 'stale': {
            const days = summary.lastSync ? Math.max(1, Math.floor((now.getTime() - summary.lastSync.getTime()) / 86_400_000)) : 0;
            return {
                key: `stale:${lastKey}`,
                tone: 'var(--g-warn)',
                icon: Clock,
                title: `Your data is ${days === 1 ? 'a day' : `${days} days`} old`,
                body: summary.lastSync
                    ? `The last successful sync was ${format(summary.lastSync, "EEE, MMM d 'at' p")}.`
                    : 'No recent sync.',
                action: 'Sync settings',
            };
        }
        default:
            return null;
    }
}

const DISMISS_KEY = 'cracked-oura:sync-banner-dismissed';

function readDismissed(): string | null {
    try {
        return sessionStorage.getItem(DISMISS_KEY);
    } catch {
        return null;
    }
}

/**
 * Prominent glass banner when sync needs attention: an Oura login code is pending or went
 * unanswered, the last sync failed, or the last successful sync is older than 36 h. Dismissible until the reason changes.
 */
export function SyncBanner({ className }: { className?: string }) {
    const snap = useSyncStatus();
    const reduceMotion = useReducedMotion();
    const [dismissed, setDismissed] = useState<string | null>(readDismissed);
    const now = new Date();
    const content = bannerFor(summarizeSync(snap, now), snap.status?.last_error ?? null, snap.status?.message ?? '', now);
    const visible = content && content.key !== dismissed ? content : null;

    const dismiss = (key: string) => {
        setDismissed(key);
        try {
            sessionStorage.setItem(DISMISS_KEY, key);
        } catch {
            // Storage unavailable: dismissed for this page view only.
        }
    };

    return (
        <AnimatePresence initial={false}>
            {visible && (
                <motion.div
                    key={visible.key}
                    initial={reduceMotion ? { opacity: 0 } : { opacity: 0, height: 0 }}
                    animate={reduceMotion ? { opacity: 1 } : { opacity: 1, height: 'auto' }}
                    exit={reduceMotion ? { opacity: 0 } : { opacity: 0, height: 0 }}
                    transition={{ duration: 0.3, ease: [0.22, 1, 0.36, 1] }}
                    className="overflow-hidden"
                >
                    <div
                        role="status"
                        className={cn(
                            'glass glass-glow mb-5 flex items-start gap-3 rounded-[18px] p-3.5 pr-2 sm:items-center sm:p-4 sm:pr-2.5',
                            className,
                        )}
                        style={{ '--glow-color': visible.tone } as CSSProperties}
                    >
                        <span
                            aria-hidden="true"
                            className="flex h-10 w-10 shrink-0 items-center justify-center rounded-full"
                            style={{
                                background: `color-mix(in srgb, ${visible.tone} 16%, transparent)`,
                                color: visible.tone,
                                boxShadow: `inset 0 0 0 1px color-mix(in srgb, ${visible.tone} 30%, transparent)`,
                            }}
                        >
                            <visible.icon className="h-5 w-5" />
                        </span>
                        <div className="min-w-0 flex-1 sm:flex sm:items-center sm:gap-4">
                            <div className="min-w-0 flex-1">
                                <p className="text-[15px] font-semibold leading-snug text-glow-text">{visible.title}</p>
                                <p className="mt-0.5 line-clamp-2 break-words text-[13px] leading-snug text-glow-muted">{visible.body}</p>
                            </div>
                            <Link
                                to="/settings"
                                className="mt-2.5 inline-flex h-11 shrink-0 items-center gap-1.5 rounded-full bg-white/[0.08] px-4 text-sm font-semibold text-glow-text transition-colors hover:bg-white/[0.13] focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70 sm:mt-0"
                            >
                                {visible.action}
                                <ArrowRight className="h-4 w-4" aria-hidden="true" />
                            </Link>
                        </div>
                        <button
                            type="button"
                            onClick={() => dismiss(visible.key)}
                            className="flex h-11 w-11 shrink-0 items-center justify-center rounded-full text-glow-faint transition-colors hover:bg-white/[0.07] hover:text-glow-text focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70"
                            aria-label="Dismiss"
                        >
                            <X className="h-4 w-4" />
                        </button>
                    </div>
                </motion.div>
            )}
        </AnimatePresence>
    );
}
