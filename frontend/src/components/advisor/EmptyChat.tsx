/**
 * A fresh conversation: what the advisor does, suggested questions that fit the data, and a
 * pointer to Settings when there's no data yet.
 */
import type { ReactNode } from 'react';
import { motion, useReducedMotion } from 'motion/react';
import { Activity, ArrowLeftRight, BatteryCharging, Link2, Sparkles, Tag, TriangleAlert, Database } from 'lucide-react';
import { GlassCard, Reveal, RevealGroup, Skeleton } from '@/components/glow';
import { Link } from '@/lib/router';
import { cn } from '@/lib/utils';
import type { Suggestion, SuggestionIcon } from './suggestions';

const ICONS: Record<SuggestionIcon, { icon: ReactNode; color: string }> = {
    tag: { icon: <Tag />, color: 'var(--g-activity)' },
    trend: { icon: <Activity />, color: 'var(--g-hrv)' },
    compare: { icon: <ArrowLeftRight />, color: 'var(--g-sleep)' },
    readiness: { icon: <BatteryCharging />, color: 'var(--g-readiness)' },
    unusual: { icon: <TriangleAlert />, color: 'var(--g-temp)' },
    link: { icon: <Link2 />, color: 'var(--g-breath)' },
};

export function SuggestionButton({ suggestion, onAsk, className }: { suggestion: Suggestion; onAsk: (q: string) => void; className?: string }) {
    const { icon, color } = ICONS[suggestion.icon];
    return (
        <button
            type="button"
            onClick={() => onAsk(suggestion.text)}
            className={cn(
                'glass glass-interactive flex min-h-[56px] w-full items-center gap-3 rounded-2xl px-3.5 py-2.5 text-left text-[15px] font-medium leading-snug text-glow-text',
                className,
            )}
        >
            <span
                aria-hidden="true"
                className="flex h-9 w-9 shrink-0 items-center justify-center rounded-xl border border-white/[0.08] bg-white/[0.05] [&_svg]:h-[18px] [&_svg]:w-[18px]"
                style={{ color }}
            >
                {icon}
            </span>
            <span className="min-w-0">{suggestion.text}</span>
        </button>
    );
}

export function EmptyChat({ suggestions, compact, onAsk, hasData }: {
    suggestions: Suggestion[];
    /** Phones: fewer suggestions so the box stays in reach. */
    compact: boolean;
    onAsk: (question: string) => void;
    /** false = the database is empty. null = still loading. */
    hasData: boolean | null;
}) {
    const reduceMotion = useReducedMotion();
    const shown = compact ? suggestions.slice(0, 4) : suggestions;
    return (
        <div className="flex flex-col items-center pt-2 text-center md:pt-6">
            <div className="relative mb-5" aria-hidden="true">
                <motion.div
                    className="absolute -inset-8 rounded-full blur-2xl"
                    style={{ background: 'radial-gradient(closest-side, color-mix(in srgb, var(--g-accent) 45%, transparent), transparent)' }}
                    animate={reduceMotion ? undefined : { opacity: [0.6, 1, 0.6], scale: [0.95, 1.05, 0.95] }}
                    transition={{ duration: 4, repeat: Infinity, ease: 'easeInOut' }}
                />
                <div className="relative flex h-16 w-16 items-center justify-center rounded-[22px] border border-white/[0.12] bg-white/[0.06] text-[#c4bbff] shadow-[inset_0_1px_0_rgba(255,255,255,0.12)]">
                    <Sparkles className="h-7 w-7" />
                </div>
            </div>
            <h2 className="text-[22px] font-semibold tracking-[-0.02em] text-white md:text-2xl">Ask about your health data</h2>
            <p className="mt-2 max-w-md text-[15px] leading-relaxed text-glow-muted">
                I look up your sleep, readiness, activity and tags, then answer with your own numbers, and show you what I
                looked at.
            </p>

            {hasData === false ? (
                <GlassCard glow="sleep" className="mt-6 w-full max-w-md p-5 text-left">
                    <div className="flex gap-3">
                        <span className="flex h-10 w-10 shrink-0 items-center justify-center rounded-xl bg-white/[0.06] text-[#c4bbff]" aria-hidden="true">
                            <Database className="h-5 w-5" />
                        </span>
                        <div>
                            <p className="font-semibold text-white">No data yet</p>
                            <p className="mt-1 text-sm leading-relaxed text-glow-muted">
                                Sync with Oura or import an export, and the advisor will have something to look at.
                            </p>
                            <Link
                                to="/settings"
                                className="bg-accent-gradient mt-3 inline-flex min-h-[44px] items-center rounded-xl px-4 text-sm font-semibold text-white shadow-glow-accent"
                            >
                                Open Settings
                            </Link>
                        </div>
                    </div>
                </GlassCard>
            ) : hasData === null ? (
                <div className="mt-6 grid w-full max-w-2xl gap-2.5 sm:grid-cols-2" aria-hidden="true">
                    {shown.map(s => (
                        <Skeleton key={s.icon} className="h-[56px] rounded-2xl" />
                    ))}
                </div>
            ) : (
                <RevealGroup className="mt-6 grid w-full max-w-2xl gap-2.5 text-left sm:grid-cols-2" delay={0.05}>
                    {shown.map(s => (
                        <Reveal key={s.text}>
                            <SuggestionButton suggestion={s} onAsk={onAsk} />
                        </Reveal>
                    ))}
                </RevealGroup>
            )}

            <p className="mt-6 max-w-md text-[12px] leading-relaxed text-glow-faint">
                Answers come from your own data, but a local model can still get things wrong. Not medical advice.
            </p>
        </div>
    );
}
