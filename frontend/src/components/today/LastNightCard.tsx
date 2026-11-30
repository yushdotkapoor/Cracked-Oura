/** "Last night": a compact hypnogram, bedtime -> wake and the stage totals; opens the Sleep page. */
import { ChevronRight, Moon } from 'lucide-react';
import { SleepTimeline, STAGE_COLOR, STAGE_LABEL, type Stage } from '@/components/charts';
import { EmptyState, GlassCard, Skeleton } from '@/components/glow';
import { clockFromLocal, formatSeconds } from '@/components/drilldown/format';
import { InlineError } from '@/components/drilldown/ui';
import type { NightDetail, NightGlance } from '@/lib/data-api';
import { hrefFor } from '@/lib/router';
import { useMediaQuery } from '@/hooks/useMediaQuery';

const STAGES: { stage: Stage; key: 'deep_s' | 'rem_s' | 'light_s' | 'awake_s' }[] = [
    { stage: 'deep', key: 'deep_s' },
    { stage: 'rem', key: 'rem_s' },
    { stage: 'light', key: 'light_s' },
    { stage: 'awake', key: 'awake_s' },
];

export function LastNightCard({ day, glance, night, nightPending, nightError, onRetry }: {
    day: string;
    /** The day's main night from /api/day (null = no night recorded). */
    glance: NightGlance | null | undefined;
    night: NightDetail | undefined;
    nightPending: boolean;
    nightError: unknown;
    onRetry: () => void;
}) {
    const href = hrefFor(`/sleep/${day}`);
    const wide = useMediaQuery('(min-width: 1024px)');
    if (glance === null) {
        return (
            <GlassCard glow="sleep" as="a" href={href} interactive className="flex h-full flex-col justify-center">
                <EmptyState
                    icon={<Moon />}
                    tone="sleep"
                    title="No night recorded"
                    body="There's no sleep for the night before this day. Wear your ring to bed and sync in the morning."
                    className="py-8"
                />
            </GlassCard>
        );
    }
    const session = night?.sessions.find(s => s.is_main) ?? night?.sessions[0];
    if (!session && nightError && !nightPending) {
        // Not a link while there's a Retry button inside.
        return (
            <GlassCard glow="sleep" className="flex h-full flex-col gap-3 p-4 sm:p-5">
                <h2 className="flex items-center gap-2 text-[15px] font-semibold text-glow-text">
                    <Moon className="h-4 w-4 text-glow-sleep" aria-hidden="true" />
                    <a href={href} className="rounded-md hover:underline focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70">
                        Last night
                    </a>
                </h2>
                <InlineError error={nightError} what="the night" onRetry={onRetry} />
            </GlassCard>
        );
    }
    const asleep = glance?.total_sleep_s ?? session?.summary.total_sleep_s ?? null;
    const efficiency = glance?.efficiency ?? session?.summary.efficiency ?? null;
    const latency = glance?.latency_s ?? session?.summary.latency_s ?? null;
    const lowest = session?.summary.lowest_heart_rate ?? null;
    const label = glance
        ? `Last night: ${clockFromLocal(glance.bedtime_start)} to ${clockFromLocal(glance.bedtime_end)}, ${asleep != null ? `${formatSeconds(asleep)} asleep` : 'no sleep total'}. Open the Sleep page`
        : 'Last night. Open the Sleep page';

    return (
        <GlassCard glow="sleep" as="a" href={href} interactive aria-label={label} className="flex h-full flex-col gap-3 p-4 sm:p-5">
            <div className="flex items-center justify-between gap-3">
                <h2 className="flex items-center gap-2 text-[15px] font-semibold text-glow-text">
                    <Moon className="h-4 w-4 text-glow-sleep" aria-hidden="true" />
                    Last night
                </h2>
                <span className="flex items-center gap-0.5 text-[13px] font-medium text-glow-muted">
                    Details
                    <ChevronRight className="h-4 w-4 text-glow-faint" aria-hidden="true" />
                </span>
            </div>

            {/* Decorative here: the full interactive timeline is on the Sleep page. */}
            <div inert className="pointer-events-none min-h-[150px]">
                {session && session.hypnogram.length > 0 ? (
                    <SleepTimeline
                        hypnogram={session.hypnogram}
                        heartRate={wide ? session.heart_rate : undefined}
                        start={session.bedtime_start ?? session.hypnogram[0].t}
                        end={session.bedtime_end ?? session.hypnogram[session.hypnogram.length - 1].t}
                        showTotals={false}
                    />
                ) : nightPending ? (
                    <Skeleton className="h-[150px] w-full rounded-2xl" />
                ) : (
                    <p className="py-10 text-center text-sm text-glow-muted">No stage data for this night.</p>
                )}
            </div>

            <div className="mt-auto grid grid-cols-4 gap-2">
                {STAGES.map(({ stage, key }) => {
                    const v = glance?.[key] ?? session?.summary[key] ?? null;
                    return (
                        <div key={stage} className="min-w-0">
                            <div className="flex items-center gap-1.5 text-[11px] text-glow-muted">
                                <span aria-hidden="true" className="h-1.5 w-1.5 shrink-0 rounded-full" style={{ background: STAGE_COLOR[stage], boxShadow: `0 0 8px ${STAGE_COLOR[stage]}` }} />
                                <span className="truncate">{STAGE_LABEL[stage]}</span>
                            </div>
                            <div className="mt-0.5 text-[15px] font-semibold tabular-nums text-glow-text">{v == null ? '–' : formatSeconds(v)}</div>
                        </div>
                    );
                })}
            </div>
            {(efficiency != null || latency != null) && (
                <p className="border-t border-white/[0.06] pt-3 text-[13px] text-glow-muted">
                    {[
                        efficiency != null ? `Efficiency ${Math.round(efficiency)}%` : null,
                        latency != null ? `fell asleep in ${formatSeconds(latency)}` : null,
                        wide && lowest != null ? `lowest HR ${Math.round(lowest)} bpm` : null,
                    ]
                        .filter(Boolean)
                        .join(' · ')}
                </p>
            )}
        </GlassCard>
    );
}
