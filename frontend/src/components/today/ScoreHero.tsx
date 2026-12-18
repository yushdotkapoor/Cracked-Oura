/** The three glowing score rings with their change vs your usual and a one-line verdict. */
import { ChevronRight, ShieldCheck } from 'lucide-react';
import { GlassCard, Skeleton, type ScoreKind } from '@/components/glow';
import { ScoreRingDelta } from '@/components/drilldown/ScoreRingDelta';
import { vsUsual } from '@/components/drilldown/describe';
import { OWN_FOOTNOTE, heroSentence, measuredSentence, ownCaption, ownNote } from './text';
import { SCORE_IDS, shownScore } from '@/components/drilldown/metrics';
import type { DayDetail, ResilienceLevel } from '@/lib/data-api';
import type { BaselineMetric } from '@/lib/insights-api';
import { useMediaQuery } from '@/hooks/useMediaQuery';

const KINDS: ScoreKind[] = ['sleep', 'readiness', 'activity'];

/** What the verdict uses when Oura's scores are missing: measured by the ring itself. */
const MEASURED: { id: string; name: string }[] = [
    { id: 'night.total_sleep', name: 'sleep time' },
    { id: 'night.average_hrv', name: 'HRV' },
    { id: 'night.lowest_heart_rate', name: 'resting heart rate' },
];

const RESILIENCE_LABEL: Record<ResilienceLevel, string> = {
    limited: 'Limited',
    adequate: 'Adequate',
    solid: 'Solid',
    strong: 'Strong',
    exceptional: 'Exceptional',
};

/** `ownBaselines`: the own ids' baselines; an own ring's chip uses only these. */
export function ScoreHero({ detail, baselines, ownBaselines, baselinesPending, onOpen }: {
    detail: DayDetail | undefined;
    baselines: BaselineMetric[] | undefined;
    ownBaselines?: BaselineMetric[] | undefined;
    baselinesPending: boolean;
    onOpen: (metricId: string) => void;
}) {
    const wide = useMediaQuery('(min-width: 1024px)');
    const items = KINDS.map(kind => {
        const { score, own } = shownScore(detail, kind);
        const id = own ? own.id : SCORE_IDS[kind];
        const b = (own ? ownBaselines : baselines)?.find(m => m.id === id) ?? null;
        return { kind, score, own, id, b, where: vsUsual(b ? { ...b, value: score } : null) };
    });
    const anyOwn = items.some(i => i.own);
    const resilience = detail?.resilience ?? null;
    const noScores = items.every(i => i.score == null);
    const named = items.map(i => ({ ...i, own: !!i.own }));
    const sentence = !noScores
        ? heroSentence(named)
        : (measuredSentence(MEASURED.map(m => ({ name: m.name, where: vsUsual(baselines?.find(b => b.id === m.id)) })))
            ?? heroSentence(named));

    return (
        <GlassCard glow="readiness" className="flex h-full flex-col p-4 sm:p-6">
            <h2 className="sr-only">Scores</h2>
            <div className="grid grid-cols-3 items-start gap-2 sm:gap-4">
                {items.map(item =>
                    detail ? (
                        <div key={item.kind} className="flex justify-center">
                            <ScoreRingDelta
                                kind={item.kind}
                                value={item.score}
                                baseline={item.b}
                                own={!!item.own}
                                label={item.own ? ownCaption(item.kind) : undefined}
                                note={item.own && ownNote(item.own)}
                                size={wide ? 'lg' : 'md'}
                                onClick={() => onOpen(item.id)}
                                // Phones: shrink the md ring to fit three across (the stroke and number keep their size).
                                className="max-sm:[&>div:first-child]:!h-[min(124px,26vw)] max-sm:[&>div:first-child]:!w-[min(124px,26vw)]"
                            />
                        </div>
                    ) : (
                        <div key={item.kind} className="flex flex-col items-center gap-3">
                            <Skeleton className="aspect-square w-[min(124px,26vw)] rounded-full sm:w-[124px] lg:w-[184px]" />
                            <Skeleton className="h-3 w-14" />
                        </div>
                    ),
                )}
            </div>
            <div className="mt-5 flex flex-1 flex-col justify-end gap-3 border-t border-white/[0.06] pt-4">
                {detail && !baselinesPending ? (
                    <p className="text-[15px] leading-snug text-glow-text">{sentence}</p>
                ) : (
                    <Skeleton className="h-4 w-4/5" />
                )}
                <div className="flex flex-wrap items-center justify-between gap-2">
                    <span className="text-xs text-glow-faint">
                        Chips show the change vs your usual (28-day median). Tap a ring for details.
                        {anyOwn && <span className="mt-1 block">{OWN_FOOTNOTE}</span>}
                    </span>
                    {resilience && (
                        <button
                            type="button"
                            onClick={() => onOpen('stress.resilience_level')}
                            className="relative inline-flex h-9 items-center gap-1.5 rounded-full border border-white/[0.08] bg-white/[0.05] pl-2.5 pr-2 text-xs font-medium text-glow-text transition-colors before:absolute before:inset-x-0 before:-inset-y-1 before:content-[''] hover:bg-white/[0.09] focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70"
                            aria-label={`Resilience: ${RESILIENCE_LABEL[resilience]}. Show details`}
                        >
                            <ShieldCheck className="h-3.5 w-3.5 text-glow-readiness" aria-hidden="true" />
                            Resilience · {RESILIENCE_LABEL[resilience]}
                            <ChevronRight className="h-3.5 w-3.5 text-glow-faint" aria-hidden="true" />
                        </button>
                    )}
                </div>
            </div>
        </GlassCard>
    );
}
