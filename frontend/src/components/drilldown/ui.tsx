/** Small presentational pieces shared by the drill-down sheet and the Today / Sleep pages. */
import type { ReactNode } from 'react';
import { motion } from 'motion/react';
import { AlertTriangle, ChevronRight, RotateCw } from 'lucide-react';
import { SCORE_GRADIENT, withAlpha, type ScoreKind } from '@/components/glow';
import { cn } from '@/lib/utils';
import { errorMessage } from '@/lib/api';
import { contributorBand } from './metrics';

export function SectionHeading({ children, right, className, id }: { children: ReactNode; right?: ReactNode; className?: string; id?: string }) {
    return (
        <div className={cn('mb-3 flex min-h-6 items-center justify-between gap-3', className)}>
            <h3 id={id} className="eyebrow">
                {children}
            </h3>
            {right}
        </div>
    );
}

/** "Couldn't load …" with a Retry button; for a section that failed while the rest of the page works. */
export function InlineError({ error, what = 'this', onRetry, className }: { error: unknown; what?: string; onRetry?: () => void; className?: string }) {
    return (
        <div
            role="alert"
            className={cn(
                'flex items-center gap-3 rounded-2xl border border-glow-bad/20 bg-glow-bad/[0.07] px-3.5 py-2.5 text-sm text-glow-text',
                className,
            )}
        >
            <AlertTriangle className="h-4 w-4 shrink-0 text-glow-bad" aria-hidden="true" />
            <span className="min-w-0 flex-1">
                <span className="font-medium">Couldn't load {what}.</span>{' '}
                <span className="text-glow-muted">{errorMessage(error, 'Please try again.')}</span>
            </span>
            {onRetry && (
                <button
                    type="button"
                    onClick={onRetry}
                    className="inline-flex h-11 shrink-0 items-center gap-1.5 rounded-full px-3 text-[13px] font-medium text-glow-text transition-colors hover:bg-white/[0.08] focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70"
                >
                    <RotateCw className="h-3.5 w-3.5" aria-hidden="true" />
                    Retry
                </button>
            )}
        </div>
    );
}

const BAND_TONE = {
    good: 'text-glow-good',
    ok: 'text-glow-muted',
    attention: 'text-glow-warn',
    none: 'text-glow-faint',
} as const;

/**
 * A score contributor (0-100) as a glowing bar. A button when `onClick` is given
 * (drill into its history).
 */
export function ContributorRow({ label, value, kind, onClick, delay = 0 }: {
    label: string;
    value: number | null;
    kind: ScoreKind;
    onClick?: () => void;
    delay?: number;
}) {
    const [from, to] = SCORE_GRADIENT[kind];
    const band = contributorBand(value);
    const pct = value == null ? 0 : Math.max(2, Math.min(100, value));
    const body = (
        <>
            <div className="flex items-baseline justify-between gap-3">
                <span className="min-w-0 truncate text-[15px] text-glow-text">{label}</span>
                <span className="flex shrink-0 items-baseline gap-2">
                    <span className={cn('text-xs font-medium', BAND_TONE[band.tone])}>{band.label}</span>
                    <span className="w-7 text-right text-[15px] font-semibold tabular-nums text-glow-text">{value ?? '–'}</span>
                    {onClick && <ChevronRight className="h-4 w-4 self-center text-glow-faint" aria-hidden="true" />}
                </span>
            </div>
            <div className="mt-2 h-2 overflow-hidden rounded-full bg-white/[0.07]" aria-hidden="true">
                <motion.div
                    className="h-full origin-left rounded-full"
                    initial={{ scaleX: 0 }}
                    animate={{ scaleX: 1 }}
                    transition={{ duration: 0.8, ease: [0.22, 1, 0.36, 1], delay }}
                    style={{
                        width: `${pct}%`,
                        background: `linear-gradient(90deg, ${from}, ${to})`,
                        boxShadow: `0 0 12px ${withAlpha(to, 55)}`,
                    }}
                />
            </div>
        </>
    );
    if (!onClick) return <div className="py-2">{body}</div>;
    return (
        <button
            type="button"
            onClick={onClick}
            aria-label={`${label}: ${value ?? 'no data'} out of 100, ${band.label}. Show history`}
            className="-mx-2 block w-[calc(100%+1rem)] rounded-2xl px-2 py-2.5 text-left transition-colors hover:bg-white/[0.04] focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70 active:bg-white/[0.06]"
        >
            {body}
        </button>
    );
}

/** Label + value cell for a stats grid; a button when `onClick` is given. */
export function StatCell({ label, value, sub, onClick, ariaLabel }: {
    label: string;
    value: ReactNode;
    sub?: ReactNode;
    onClick?: () => void;
    ariaLabel?: string;
}) {
    const inner = (
        <>
            <span className="text-xs text-glow-muted">{label}</span>
            <span className="mt-0.5 text-[17px] font-semibold tabular-nums leading-tight text-glow-text">{value}</span>
            {sub && <span className="mt-0.5 truncate text-xs text-glow-faint">{sub}</span>}
        </>
    );
    const cls = 'flex min-w-0 flex-col rounded-2xl border border-white/[0.06] bg-white/[0.03] px-3 py-2.5 text-left';
    if (!onClick) return <div className={cls}>{inner}</div>;
    return (
        <button
            type="button"
            onClick={onClick}
            aria-label={ariaLabel}
            className={cn(cls, 'min-h-11 transition-colors hover:border-white/[0.12] hover:bg-white/[0.06] focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70')}
        >
            {inner}
        </button>
    );
}

/** A pill-shaped chip (tags, badges). */
export function Chip({ children, color, className, title }: { children: ReactNode; color?: string; className?: string; title?: string }) {
    return (
        <span
            title={title}
            className={cn(
                'inline-flex h-7 max-w-full items-center gap-1.5 rounded-full border border-white/[0.08] bg-white/[0.05] px-2.5 text-xs font-medium text-glow-text',
                className,
            )}
        >
            {color && <span aria-hidden="true" className="h-1.5 w-1.5 shrink-0 rounded-full" style={{ background: color, boxShadow: `0 0 8px ${color}` }} />}
            <span className="truncate">{children}</span>
        </span>
    );
}
