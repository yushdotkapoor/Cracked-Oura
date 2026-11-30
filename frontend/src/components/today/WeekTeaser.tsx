/** The weekly summary's headline and first sentences; opens Insights. */
import { ArrowRight, Lightbulb } from 'lucide-react';
import { GlassCard, Skeleton, formatDayLabel } from '@/components/glow';
import { InlineError } from '@/components/drilldown/ui';
import type { WeeklySummary } from '@/lib/insights-api';
import { hrefFor } from '@/lib/router';

export function WeekTeaser({ summary, pending, error, onRetry }: {
    summary: WeeklySummary | undefined;
    pending: boolean;
    error: unknown;
    onRetry: () => void;
}) {
    if (error && !summary) {
        return (
            <GlassCard className="p-4 sm:p-5">
                <h2 className="eyebrow mb-3">This week</h2>
                <InlineError error={error} what="the weekly summary" onRetry={onRetry} />
            </GlassCard>
        );
    }
    const range = summary?.week_start && summary.week_end
        ? `${formatDayLabel(summary.week_start)} – ${formatDayLabel(summary.week_end)}`
        : null;
    return (
        <GlassCard
            as="a"
            href={hrefFor('/insights')}
            interactive
            glow="activity"
            className="flex h-full flex-col gap-2.5 p-4 sm:p-5"
            aria-label={summary ? `This week: ${summary.headline} Open Insights` : 'This week. Open Insights'}
        >
            <div className="flex items-center justify-between gap-3">
                <h2 className="eyebrow flex items-center gap-1.5">
                    <Lightbulb className="h-3.5 w-3.5 text-glow-activity" aria-hidden="true" />
                    This week
                </h2>
                {range && <span className="text-xs text-glow-faint">{range}</span>}
            </div>
            {pending || !summary ? (
                <div className="space-y-2">
                    <Skeleton className="h-5 w-3/4" />
                    <Skeleton className="h-4 w-full" />
                    <Skeleton className="h-4 w-5/6" />
                </div>
            ) : (
                <>
                    <p className="text-lg font-semibold leading-snug tracking-[-0.01em] text-glow-text">{summary.headline}</p>
                    {summary.sentences.slice(0, 2).map(s => (
                        <p key={s} className="text-sm leading-relaxed text-glow-muted">{s}</p>
                    ))}
                </>
            )}
            <span className="mt-auto inline-flex items-center gap-1.5 pt-1 text-[13px] font-medium text-glow-text">
                See all insights <ArrowRight className="h-4 w-4" aria-hidden="true" />
            </span>
        </GlassCard>
    );
}
