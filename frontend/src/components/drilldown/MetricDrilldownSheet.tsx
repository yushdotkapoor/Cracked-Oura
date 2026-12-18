/**
 * MetricDrilldownSheet: tap any score, tile or chart to see what's behind a number.
 *
 *   <MetricDrilldownSheet metricId="sleep.score" day="2026-11-30" open={open} onOpenChange={setOpen} />
 *
 * - Scores (sleep / readiness / activity): a big ring and the contributors as glowing bars,
 *   weakest first; tap one to drill into its own history (same sheet, with a back button).
 * - Every metric: the value vs your usual range in plain English, a 30d / 90d / 1y history with
 *   the personal baseline band, tag markers and the selected day, best / toughest / average, and
 *   what it's linked to (reliable correlations, same day and next day).
 * - "Ask the advisor" links to `#/advisor?q=…`.
 *
 * Keep `metricId` set while the sheet animates closed (toggle `open`), so the content doesn't vanish.
 */
import { useRef, useState } from 'react';
import { motion, useReducedMotion } from 'motion/react';
import { ChevronLeft, Moon, Sparkles } from 'lucide-react';
import { format } from 'date-fns';
import { DeltaChip, Sheet, Skeleton, formatDayLabel, parseDay } from '@/components/glow';
import { ScoreRingDelta } from './ScoreRingDelta';
import { Button } from '@/components/ui/button';
import { dataApi, type MetricInfo } from '@/lib/data-api';
import { insightsApi } from '@/lib/insights-api';
import { navigate } from '@/lib/router';
import { cn } from '@/lib/utils';
import { fallbackInfo, useCatalog } from './catalog';
import { describeVsUsual } from './describe';
import { diffParts, formatMetric } from './format';
import { LinkedMetrics } from './LinkedMetrics';
import { MetricHistory } from './MetricHistory';
import { OWN_SCORE_INFO, accentFor, cleanLabel, contributorFamily, explain, isOwnScore, pageFor, scoreKindOf } from './metrics';
import { ownCaption, ownNote } from '@/components/today/text';
import { useQuery } from './query';
import { ContributorRow, InlineError, SectionHeading } from './ui';

export interface MetricDrilldownSheetProps {
    /** Catalog metric id (e.g. "sleep.score", "night.average_hrv"). */
    metricId: string | null;
    /** The day to explain (YYYY-MM-DD). Defaults to the latest day with data. */
    day?: string;
    open: boolean;
    onOpenChange: (open: boolean) => void;
}

interface NavState {
    root: string | null;
    stack: string[];
    /** +1 = drilled in, -1 = went back (slide direction). */
    dir: 1 | -1;
}

export function MetricDrilldownSheet({ metricId, day, open, onOpenChange }: MetricDrilldownSheetProps) {
    const { catalog } = useCatalog();
    const reduceMotion = useReducedMotion();
    const [nav, setNav] = useState<NavState>({ root: metricId, stack: metricId ? [metricId] : [], dir: 1 });
    const [wasOpen, setWasOpen] = useState(open);
    // Opening (again) starts from the metric that was tapped.
    if (open !== wasOpen) {
        setWasOpen(open);
        if (open) setNav({ root: metricId, stack: metricId ? [metricId] : [], dir: 1 });
    }
    const stack = nav.root === metricId || metricId === null ? nav.stack : [metricId];
    const current = stack[stack.length - 1] ?? null;
    const resolvedDay = day ?? catalog?.range?.last ?? null;
    const topRef = useRef<HTMLDivElement>(null);

    const infoFor = (id: string): MetricInfo => OWN_SCORE_INFO[id] ?? catalog?.byId.get(id) ?? fallbackInfo(id);
    const info = current ? infoFor(current) : null;
    const parent = stack.length > 1 ? infoFor(stack[stack.length - 2]) : null;

    const scrollTop = () => {
        // The sheet body is the nearest scrolling ancestor.
        let el: HTMLElement | null = topRef.current?.parentElement ?? null;
        while (el && !(el.scrollHeight > el.clientHeight && getComputedStyle(el).overflowY !== 'visible')) el = el.parentElement;
        el?.scrollTo({ top: 0, behavior: reduceMotion ? 'auto' : 'smooth' });
    };
    const drill = (id: string) => {
        if (id === current) return;
        setNav({ root: metricId, stack: [...stack, id], dir: 1 });
        scrollTop();
    };
    const back = () => {
        setNav({ root: metricId, stack: stack.slice(0, -1), dir: -1 });
        scrollTop();
    };

    const openDay = (target: string, page: 'today' | 'sleep') => {
        onOpenChange(false);
        navigate(`/${page}/${target}`);
    };

    const title = info ? cleanLabel(info.label) : 'Details';
    const description = resolvedDay ? sheetDayLabel(resolvedDay) : undefined;

    const footer = info && resolvedDay ? (
        <div className="flex gap-2">
            <Button
                className="h-11 flex-1 rounded-full"
                onClick={() => {
                    onOpenChange(false);
                    navigate(`/advisor?q=${encodeURIComponent(advisorQuestion(info, resolvedDay))}`);
                }}
            >
                <Sparkles /> Ask the advisor
            </Button>
            {pageFor(info.id) === 'sleep' && (
                <Button variant="secondary" className="h-11 rounded-full px-4" onClick={() => openDay(resolvedDay, 'sleep')}>
                    <Moon /> The night
                </Button>
            )}
        </div>
    ) : undefined;

    return (
        <Sheet open={open} onOpenChange={onOpenChange} title={title} description={description} footer={footer}>
            <div ref={topRef} />
            {parent && (
                <button
                    type="button"
                    onClick={back}
                    className="-ml-2 mb-2 inline-flex h-11 items-center gap-1 rounded-full pl-1 pr-3 text-sm font-medium text-glow-muted transition-colors hover:bg-white/[0.06] hover:text-glow-text focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70"
                >
                    <ChevronLeft className="h-5 w-5" aria-hidden="true" />
                    {cleanLabel(parent.label)}
                </button>
            )}
            {info && resolvedDay ? (
                <motion.div
                    key={`${info.id}|${stack.length}`}
                    initial={{ opacity: 0, x: reduceMotion ? 0 : nav.dir * 36 }}
                    animate={{ opacity: 1, x: 0 }}
                    transition={{ duration: reduceMotion ? 0.12 : 0.34, ease: [0.22, 1, 0.36, 1] }}
                >
                    <DrilldownBody
                        info={info}
                        day={resolvedDay}
                        byId={catalog?.byId}
                        onDrill={drill}
                        onOpenDay={target => openDay(target, pageFor(info.id))}
                    />
                </motion.div>
            ) : (
                <div className="space-y-4" aria-busy="true">
                    <Skeleton className="h-28 w-full rounded-2xl" />
                    <Skeleton className="h-[220px] w-full rounded-2xl" />
                </div>
            )}
        </Sheet>
    );
}

/** "Monday, Nov 30", with "Today" / "Yesterday" in front when it applies. */
function sheetDayLabel(day: string): string {
    const date = parseDay(day);
    if (!date) return day;
    const rel = formatDayLabel(day);
    const full = format(date, date.getFullYear() === new Date().getFullYear() ? 'EEEE, MMM d' : 'EEEE, MMM d, yyyy');
    return rel === 'Today' || rel === 'Yesterday' ? `${rel} · ${full}` : full;
}

function advisorQuestion(info: MetricInfo, day: string): string {
    const name = cleanLabel(info.label).toLowerCase();
    return `What affected my ${name} on ${day}, and how does it compare with my usual?`;
}

/** Exported for tests. */
export function DrilldownBody({ info, day, byId, onDrill, onOpenDay }: {
    info: MetricInfo;
    day: string;
    byId: Map<string, MetricInfo> | undefined;
    onDrill: (id: string) => void;
    onOpenDay: (day: string) => void;
}) {
    const kind = scoreKindOf(info.id);
    return (
        <div className="space-y-7 pb-2 pt-4">
            {kind ? <ScoreSummary info={info} kind={kind} day={day} onDrill={onDrill} /> : <ValueSummary info={info} day={day} />}
            <MetricHistory info={info} day={day} onOpenDay={onOpenDay} />
            {/* Correlations reject the own ids. */}
            {!isOwnScore(info.id) && <LinkedMetrics info={info} byId={byId} onDrill={onDrill} />}
        </div>
    );
}

function useBaseline(id: string, day: string) {
    return useQuery(`baseline:${day}:${id}`, signal => insightsApi.baselines({ day, ids: [id] }, signal));
}

/** Big ring, the plain-English verdict and the contributors, weakest first. */
function ScoreSummary({ info, kind, day, onDrill }: {
    info: MetricInfo;
    kind: 'sleep' | 'readiness' | 'activity';
    day: string;
    onDrill: (id: string) => void;
}) {
    const dayQ = useQuery(`day:${day}`, signal => dataApi.day(day, signal));
    const baseQ = useBaseline(info.id, day);
    const own = isOwnScore(info.id) ? dayQ.data?.own_scores?.[kind] ?? null : null;
    const block = own
        ? { score: own.score, contributors: own.contributors.map(c => ({ key: c.key, label: c.label, value: c.score, id: null })) }
        : isOwnScore(info.id) ? undefined : dayQ.data?.scores[kind];
    const b = baseQ.data?.metrics.find(m => m.id === info.id) ?? null;
    const score = block?.score ?? (b?.value ?? null);
    const contributors = [...(block?.contributors ?? [])].sort((x, y) => (x.value ?? 101) - (y.value ?? 101));

    return (
        <>
            <section className="flex items-center gap-5">
                {dayQ.pending ? (
                    <Skeleton className="h-[124px] w-[124px] shrink-0 rounded-full" />
                ) : (
                    <ScoreRingDelta
                        kind={kind}
                        value={score}
                        baseline={b}
                        size="md"
                        own={isOwnScore(info.id) || undefined}
                        label={isOwnScore(info.id) ? ownCaption(kind) : undefined}
                        note={own && ownNote(own)}
                    />
                )}
                <div className="min-w-0 flex-1 space-y-2">
                    {baseQ.pending ? (
                        <>
                            <Skeleton className="h-4 w-full" />
                            <Skeleton className="h-4 w-2/3" />
                        </>
                    ) : (
                        <p className="text-[15px] leading-snug text-glow-text">{describeVsUsual(info, b)}</p>
                    )}
                    <p className="text-[13px] leading-relaxed text-glow-muted">{explain(info.id, info)}</p>
                </div>
            </section>

            <section aria-labelledby={`contrib-${info.id}`}>
                <SectionHeading id={`contrib-${info.id}`} right={<span className="text-xs text-glow-faint">Weakest first</span>}>
                    What went into it
                </SectionHeading>
                {dayQ.error && !dayQ.data ? (
                    <InlineError error={dayQ.error} what="the contributors" onRetry={dayQ.reload} />
                ) : dayQ.pending ? (
                    <div className="space-y-4">
                        {[0, 1, 2, 3].map(i => <Skeleton key={i} className="h-9 w-full" />)}
                    </div>
                ) : contributors.length === 0 ? (
                    <p className="text-sm text-glow-muted">No contributors recorded for this day.</p>
                ) : (
                    <div className="space-y-0.5">
                        {contributors.map((c, i) => (
                            <ContributorRow
                                key={c.key}
                                label={c.label}
                                value={c.value}
                                kind={kind}
                                delay={0.05 + i * 0.04}
                                onClick={c.id ? () => onDrill(c.id!) : undefined}
                            />
                        ))}
                    </div>
                )}
            </section>
        </>
    );
}

/** The value, its change vs the usual and what it means. */
function ValueSummary({ info, day }: { info: MetricInfo; day: string }) {
    const baseQ = useBaseline(info.id, day);
    const dayQ = useQuery(`day:${day}`, signal => dataApi.day(day, signal));
    const b = baseQ.data?.metrics.find(m => m.id === info.id) ?? null;
    const value = b?.value ?? dayQ.data?.metrics[info.id] ?? null;
    const shown = formatMetric(info, value);
    const delta = value != null && b?.baseline != null ? diffParts(info, value - b.baseline) : null;
    const family = contributorFamily(info);
    const color = accentFor(info.id);

    return (
        <section className="space-y-2.5">
            {baseQ.pending && dayQ.pending ? (
                <Skeleton className="h-12 w-40" />
            ) : (
                <div className="flex flex-wrap items-center gap-x-3 gap-y-2">
                    <span className="flex items-baseline gap-1.5">
                        <span
                            className={cn('text-[44px] font-semibold leading-none tracking-[-0.03em] tabular-nums', value == null ? 'text-glow-faint' : 'text-glow-text')}
                            style={value == null ? undefined : { textShadow: `0 0 28px color-mix(in srgb, ${color} 45%, transparent)` }}
                        >
                            {shown.value}
                        </span>
                        {shown.unit && <span className="text-lg font-medium text-glow-muted">{shown.unit}</span>}
                        {family && value != null && <span className="text-lg font-medium text-glow-muted">/ 100</span>}
                    </span>
                    {delta && (
                        <span className="flex items-center gap-1.5">
                            <DeltaChip value={delta.value} suffix={delta.suffix} decimals={delta.decimals} good={b?.good ?? null} />
                            <span className="text-xs text-glow-faint">vs usual</span>
                        </span>
                    )}
                </div>
            )}
            {baseQ.error && !baseQ.data ? (
                <InlineError error={baseQ.error} what="your usual range" onRetry={baseQ.reload} />
            ) : baseQ.pending ? (
                <Skeleton className="h-4 w-full" />
            ) : (
                <p className="text-[15px] leading-snug text-glow-text">{describeVsUsual(info, b ?? (value != null ? { ...emptyBaseline(info), value } : null))}</p>
            )}
            <p className="text-[13px] leading-relaxed text-glow-muted">
                {explain(info.id, info)}
                {family && ` Part of your ${family} score; 85 and up counts as optimal.`}
            </p>
        </section>
    );
}

function emptyBaseline(info: MetricInfo) {
    return {
        id: info.id,
        label: info.label,
        unit: info.unit,
        value: null,
        baseline: null,
        low: null,
        high: null,
        z: null,
        status: 'unknown' as const,
        good: null,
        n: 0,
    };
}
