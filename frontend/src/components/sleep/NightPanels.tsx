/** The Sleep page's main cards: the interactive timeline, the score + stages, and the night's tags. */
import { Moon, Tag } from 'lucide-react';
import { SleepTimeline } from '@/components/charts';
import { GlassCard, SegmentedControl, Skeleton } from '@/components/glow';
import { ScoreRingDelta } from '@/components/drilldown/ScoreRingDelta';
import { describeVsUsual } from '@/components/drilldown/describe';
import { clockFromLocal, formatSeconds } from '@/components/drilldown/format';
import { OWN_SCORE_INFO, explain } from '@/components/drilldown/metrics';
import { ownCaption, ownNote } from '@/components/today/text';
import { TagLink } from '@/components/today/TagLink';
import type { MetricInfo, NightSession, OwnScore, TagRef } from '@/lib/data-api';
import type { BaselineMetric } from '@/lib/insights-api';
import { StageBreakdown } from './StageBreakdown';

function sessionLabel(s: NightSession): string {
    if (s.is_main) return 'Night';
    const kind = s.type === 'rest' ? 'Rest' : 'Nap';
    return `${kind} ${clockFromLocal(s.bedtime_start)}`;
}

export function TimelineCard({ sessions, session, onSelect }: {
    sessions: NightSession[];
    session: NightSession | undefined;
    onSelect: (id: string) => void;
}) {
    return (
        <GlassCard glow="sleep" className="flex h-full flex-col gap-3 p-4 sm:p-5">
            <div className="flex flex-wrap items-center justify-between gap-3">
                <h2 className="flex items-center gap-2 text-[15px] font-semibold text-glow-text">
                    <Moon className="h-4 w-4 text-glow-sleep" aria-hidden="true" />
                    {session ? (session.is_main ? 'Your night' : sessionLabel(session)) : 'Your night'}
                </h2>
                {sessions.length > 1 && session && (
                    <SegmentedControl
                        aria-label="Sleep session"
                        options={sessions.map(s => ({ value: s.id, label: sessionLabel(s) }))}
                        value={session.id}
                        onChange={onSelect}
                    />
                )}
            </div>
            {session ? (
                session.hypnogram.length || session.heart_rate.length ? (
                    <SleepTimeline
                        key={session.id}
                        hypnogram={session.hypnogram}
                        heartRate={session.heart_rate}
                        hrv={session.hrv}
                        start={session.bedtime_start ?? session.hypnogram[0]?.t ?? ''}
                        end={session.bedtime_end ?? session.hypnogram[session.hypnogram.length - 1]?.t ?? ''}
                        showTotals={false}
                    />
                ) : (
                    <p className="py-12 text-center text-sm text-glow-muted">
                        This session has no stage or heart-rate detail
                        {session.summary.total_sleep_s ? ` (${formatSeconds(session.summary.total_sleep_s)} asleep).` : '.'}
                    </p>
                )
            ) : (
                <Skeleton className="h-[300px] w-full rounded-2xl" />
            )}
            <p className="mt-auto text-xs text-glow-faint">Drag or tap to read any moment · pinch or drag-select to zoom · double-tap to reset</p>
        </GlassCard>
    );
}

/** `own`: our own sleep score stands in (Oura's is missing); `score` is then its score, compared with `ownBaselines`. */
export function ScoreStagesCard({ score, info: ouraInfo, baselines, own, ownBaselines, session, isMain, onOpen }: {
    score: number | null | undefined;
    info: MetricInfo | undefined;
    baselines: BaselineMetric[] | undefined;
    own?: OwnScore | null;
    ownBaselines?: BaselineMetric[] | undefined;
    session: NightSession | undefined;
    isMain: boolean;
    onOpen: (id: string) => void;
}) {
    const id = own ? own.id : 'sleep.score';
    const info = own ? OWN_SCORE_INFO[own.id] : ouraInfo;
    const b = (own ? ownBaselines : baselines)?.find(m => m.id === id) ?? null;
    return (
        <GlassCard className="flex h-full flex-col gap-4 p-4 sm:p-5">
            {isMain && (
                <div className="flex items-center gap-4">
                    {score === undefined ? (
                        <Skeleton className="h-[76px] w-[76px] shrink-0 rounded-full" />
                    ) : (
                        <ScoreRingDelta
                            kind="sleep"
                            value={score}
                            baseline={b}
                            size="sm"
                            own={!!own}
                            label={own ? ownCaption('sleep') : undefined}
                            note={own && ownNote(own)}
                            onClick={() => onOpen(id)}
                        />
                    )}
                    <div className="min-w-0 flex-1">
                        <h2 className="text-[15px] font-semibold text-glow-text">Sleep score</h2>
                        {info && b ? (
                            <p className="mt-0.5 text-[13px] leading-snug text-glow-muted">{describeVsUsual(info, { ...b, value: score ?? null })}</p>
                        ) : (
                            <p className="mt-0.5 text-[13px] leading-snug text-glow-muted">{explain(id)}</p>
                        )}
                    </div>
                </div>
            )}
            <div className={isMain ? 'border-t border-white/[0.06] pt-4' : undefined}>
                <h2 className="eyebrow mb-3">Stages</h2>
                {session ? (
                    <StageBreakdown session={session} baselines={baselines} showUsual={isMain} onOpen={onOpen} />
                ) : (
                    <Skeleton className="h-40 w-full rounded-2xl" />
                )}
            </div>
        </GlassCard>
    );
}

export function NightTagsCard({ tags }: { tags: TagRef[] | undefined }) {
    return (
        <GlassCard className="h-full p-4 sm:p-5">
            <h2 className="mb-3 flex items-center gap-2 text-[15px] font-semibold text-glow-text">
                <Tag className="h-4 w-4 text-glow-warn" aria-hidden="true" />
                Before this night
            </h2>
            {tags === undefined ? (
                <Skeleton className="h-9 w-40 rounded-full" />
            ) : tags.length ? (
                <>
                    <div className="flex flex-wrap gap-2">
                        {tags.map(t => <TagLink key={t.id} tag={t} />)}
                    </div>
                    <p className="mt-3 text-xs leading-relaxed text-glow-faint">Tap a tag to compare your nights with and without it.</p>
                </>
            ) : (
                <p className="text-sm leading-relaxed text-glow-muted">
                    No tags. Tag things like alcohol, a late meal or a hard workout in the Oura app to see how they change your nights.
                </p>
            )}
        </GlassCard>
    );
}
