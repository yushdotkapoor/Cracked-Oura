/** Small building blocks shared by the Insights and Compare pages. */
import type { ReactNode } from 'react';
import { AlertTriangle, ChevronDown, RotateCw } from 'lucide-react';
import { motion, useReducedMotion } from 'motion/react';
import { EmptyState, GlassCard, Skeleton } from '@/components/glow';
import { Button } from '@/components/ui/button';
import { errorMessage } from '@/lib/api';
import { Link } from '@/lib/router';
import { cn } from '@/lib/utils';
import type { Confidence } from '@/lib/insights-api';

type BadgeTone = 'accent' | 'outline' | 'faint' | 'good' | 'bad' | 'warn';

const BADGE_TONE: Record<BadgeTone, string> = {
    accent: 'border-glow-accent/35 bg-glow-accent/[0.16] text-[#cfc8ff]',
    outline: 'border-glow-accent/35 bg-transparent text-[#bdb4ff]',
    faint: 'border-white/[0.08] bg-white/[0.04] text-glow-faint',
    good: 'border-glow-good/25 bg-glow-good/[0.12] text-glow-good',
    bad: 'border-glow-bad/25 bg-glow-bad/[0.12] text-glow-bad',
    warn: 'border-glow-warn/25 bg-glow-warn/[0.12] text-glow-warn',
};

export function Badge({ tone = 'faint', children, className, title }: { tone?: BadgeTone; children: ReactNode; className?: string; title?: string }) {
    return (
        <span
            title={title}
            className={cn(
                'inline-flex h-6 shrink-0 items-center gap-1 whitespace-nowrap rounded-full border px-2 text-[11px] font-semibold leading-none tracking-[0.01em]',
                BADGE_TONE[tone],
                className,
            )}
        >
            {children}
        </span>
    );
}

const CONFIDENCE_TEXT: Record<Confidence, { label: string; tone: BadgeTone; title: string }> = {
    high: {
        label: 'High confidence',
        tone: 'accent',
        title: 'At least 10 tagged days, the 95% interval excludes zero and the effect is at least medium-sized.',
    },
    medium: {
        label: 'Medium confidence',
        tone: 'outline',
        title: 'The 95% interval excludes zero, but the sample or the effect is small.',
    },
    low: {
        label: 'Unclear',
        tone: 'faint',
        title: 'The 95% interval includes zero: this could easily be chance.',
    },
};

/** Tag-effect confidence ("High confidence" / "Medium confidence" / "Unclear"). */
export function ConfidenceBadge({ confidence, short = false }: { confidence: Confidence; short?: boolean }) {
    const c = CONFIDENCE_TEXT[confidence];
    return (
        <Badge tone={c.tone} title={c.title}>
            {short ? (confidence === 'low' ? 'Unclear' : confidence === 'high' ? 'High' : 'Medium') : c.label}
        </Badge>
    );
}

/** Correlation significance after the false-discovery-rate correction. */
export function SignificanceBadge({ significant, derived }: { significant: boolean; derived?: boolean }) {
    if (derived) {
        return (
            <Badge tone="faint" title="Part of the same score: a link is expected, not a finding.">
                Same score
            </Badge>
        );
    }
    return significant ? (
        <Badge tone="accent" title="Survives a false-discovery-rate correction across every metric tested (5%).">
            Significant
        </Badge>
    ) : (
        <Badge tone="faint" title="Could be chance once every metric tested is taken into account.">
            Not significant
        </Badge>
    );
}

/** Card-level error with a retry button. */
export function InlineError({ error, onRetry, title = "Couldn't load this", className }: { error: unknown; onRetry?: () => void; title?: string; className?: string }) {
    return (
        <div role="alert" className={cn('flex flex-wrap items-center gap-3 rounded-2xl border border-glow-bad/20 bg-glow-bad/[0.07] p-4', className)}>
            <AlertTriangle className="h-5 w-5 shrink-0 text-glow-bad" aria-hidden="true" />
            <div className="min-w-0 flex-1">
                <p className="text-sm font-semibold text-glow-text">{title}</p>
                <p className="mt-0.5 break-words text-[13px] text-glow-muted">{errorMessage(error)}</p>
            </div>
            {onRetry && (
                <Button variant="secondary" size="sm" className="h-11 rounded-full px-4" onClick={onRetry}>
                    <RotateCw /> Retry
                </Button>
            )}
        </div>
    );
}

/** The whole page when there is no data at all. */
export function NoDataYet({ what, icon }: { what: string; icon: ReactNode }) {
    return (
        <GlassCard glow="sleep" className="overflow-hidden">
            <EmptyState
                icon={icon}
                tone="sleep"
                title="No data yet"
                body={`Sync your ring or import an Oura export in Settings. ${what} appear once a few weeks of data are in.`}
                className="py-16 md:py-24"
                action={
                    <Button asChild className="h-11 rounded-full px-5">
                        <Link to="/settings">Open Settings</Link>
                    </Button>
                }
            />
        </GlassCard>
    );
}

/** Section title row: eyebrow-sized heading, optional extras on the right. */
export function SectionTitle({ id, title, subtitle, right, className }: { id?: string; title: ReactNode; subtitle?: ReactNode; right?: ReactNode; className?: string }) {
    return (
        <div className={cn('mb-4 flex flex-wrap items-end justify-between gap-x-4 gap-y-2', className)}>
            <div className="min-w-0">
                <h2 id={id} className="text-xl font-semibold tracking-[-0.015em] text-glow-text md:text-[22px]">
                    {title}
                </h2>
                {subtitle && <div className="mt-1 text-sm text-glow-muted">{subtitle}</div>}
            </div>
            {right && <div className="flex flex-wrap items-center gap-2">{right}</div>}
        </div>
    );
}

/** "Show 12 more" / "Show less" toggle (a real button, 44 px tall). */
export function MoreButton({ expanded, count, onClick, noun = '', className }: { expanded: boolean; count: number; onClick: () => void; noun?: string; className?: string }) {
    return (
        <button
            type="button"
            onClick={onClick}
            aria-expanded={expanded}
            className={cn(
                'mx-auto flex h-11 items-center gap-1.5 rounded-full px-4 text-sm font-medium text-glow-muted transition-colors hover:bg-white/[0.06] hover:text-glow-text focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70',
                className,
            )}
        >
            {expanded ? 'Show less' : `Show ${count} more${noun ? ` ${noun}` : ''}`}
            <ChevronDown className={cn('h-4 w-4 transition-transform', expanded && 'rotate-180')} aria-hidden="true" />
        </button>
    );
}

/** Height-animated disclosure body. */
export function Collapse({ open, children, id }: { open: boolean; children: ReactNode; id?: string }) {
    const reduceMotion = useReducedMotion();
    return (
        <motion.div
            id={id}
            initial={false}
            animate={open ? { height: 'auto', opacity: 1 } : { height: 0, opacity: 0 }}
            transition={{ duration: reduceMotion ? 0 : 0.32, ease: [0.22, 1, 0.36, 1] }}
            className="overflow-hidden"
            aria-hidden={!open}
            inert={!open}
        >
            {children}
        </motion.div>
    );
}

/** Generic stacked skeleton rows for a loading list. */
export function ListSkeleton({ rows = 4, className }: { rows?: number; className?: string }) {
    return (
        <div className={cn('space-y-3', className)} role="status" aria-label="Loading">
            {Array.from({ length: rows }, (_, i) => (
                <Skeleton key={i} className="h-14 w-full rounded-2xl" />
            ))}
        </div>
    );
}

/** A plain-English caveat line with an icon. */
export function Caveat({ icon, children, className }: { icon?: ReactNode; children: ReactNode; className?: string }) {
    return (
        <p className={cn('flex gap-2 text-[13px] leading-relaxed text-glow-faint', className)}>
            {icon && <span className="mt-0.5 shrink-0 [&_svg]:h-4 [&_svg]:w-4" aria-hidden="true">{icon}</span>}
            <span>{children}</span>
        </p>
    );
}
