import { useMemo } from 'react';
import { ChevronLeft, ChevronRight, Info } from 'lucide-react';
import { GlassCard, Skeleton, shiftDay } from '@/components/glow';
import type { MetricInfo, MetricsOverview } from '@/lib/data-api';
import { insightsApi, type CompareMetric } from '@/lib/insights-api';
import { cn } from '@/lib/utils';
import {
    Caveat,
    InlineError,
    daysBetween,
    directionWord,
    effectSizeWord,
    formatDayRange,
    formatMagnitude,
    inSentence,
    metaFor,
    useLoad,
    type MetricMeta,
} from '@/components/insights';
import { MetricChips } from './MetricChips';
import { OverlayCard } from './OverlayCard';
import { RangePicker, Swatch, type DayRange } from './RangePicker';

export interface PeriodCompareProps {
    mode: 'week' | 'custom';
    /** Week mode: last day of period A (undefined = the latest data day). */
    weekEnd: string | undefined;
    onWeekEndChange: (end: string | undefined) => void;
    /** Custom mode periods (undefined = defaults). */
    customA: DayRange | undefined;
    customB: DayRange | undefined;
    onCustomChange: (a: DayRange, b: DayRange) => void;
    ids: string[];
    idsAreDefault: boolean;
    onIdsChange: (ids: string[]) => void;
    overview: MetricsOverview | undefined;
    catalog: Map<string, MetricInfo>;
    onOpenMetric: (id: string, day?: string) => void;
}

const ARROW =
    'flex h-11 w-11 shrink-0 items-center justify-center rounded-full text-glow-muted transition-colors hover:bg-white/[0.07] hover:text-glow-text focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70 disabled:pointer-events-none disabled:opacity-35';

function monthStart(day: string): string {
    return `${day.slice(0, 7)}-01`;
}

/** Custom-mode quick picks, relative to the last data day. */
function presets(last: string): { label: string; a: DayRange; b: DayRange }[] {
    const thisMonth = monthStart(last);
    const prevMonthEnd = shiftDay(thisMonth, -1);
    return [
        { label: '30 vs 30 days', a: { start: shiftDay(last, -29), end: last }, b: { start: shiftDay(last, -59), end: shiftDay(last, -30) } },
        { label: 'This month vs last', a: { start: thisMonth, end: last }, b: { start: monthStart(prevMonthEnd), end: prevMonthEnd } },
        { label: '90 vs 90 days', a: { start: shiftDay(last, -89), end: last }, b: { start: shiftDay(last, -179), end: shiftDay(last, -90) } },
    ];
}

export function PeriodCompare(props: PeriodCompareProps) {
    const { mode, weekEnd, onWeekEndChange, customA, customB, onCustomChange, ids, idsAreDefault, onIdsChange, overview, catalog, onOpenMetric } = props;
    const dataRange = overview?.data_range ?? null;

    // Period dates. Week mode without an explicit end uses the server's default (the latest 7 data days).
    const periods = useMemo((): { a: DayRange; b: DayRange } | null => {
        if (mode === 'week') {
            const end = weekEnd ?? dataRange?.last;
            if (!end) return null;
            return { a: { start: shiftDay(end, -6), end }, b: { start: shiftDay(end, -13), end: shiftDay(end, -7) } };
        }
        if (customA && customB) return { a: customA, b: customB };
        if (!dataRange) return null;
        return presets(dataRange.last)[0];
    }, [mode, weekEnd, dataRange, customA, customB]);

    const explicit = mode === 'custom' || weekEnd !== undefined;
    const key = explicit
        ? periods
            ? `cmp|${periods.a.start}|${periods.a.end}|${periods.b.start}|${periods.b.end}|${ids.join(',')}`
            : null
        : `cmp|default|${ids.join(',')}`;
    const loaded = useLoad(key, signal =>
        insightsApi.compare(
            explicit && periods ? { a_start: periods.a.start, a_end: periods.a.end, b_start: periods.b.start, b_end: periods.b.end, ids } : { ids },
            signal,
        ),
    );
    const data = loaded.data ?? (loaded.loading ? loaded.stale : undefined);

    const a = data?.a ?? (periods ? { ...periods.a, days: daysBetween(periods.a.start, periods.a.end) + 1 } : null);
    const b = data?.b ?? (periods ? { ...periods.b, days: daysBetween(periods.b.start, periods.b.end) + 1 } : null);
    const aLabel = a ? formatDayRange(a.start, a.end) : '';
    const bLabel = b ? formatDayRange(b.start, b.end) : '';

    const metas = useMemo(() => {
        const map = new Map<string, MetricMeta>();
        for (const m of data?.metrics ?? []) map.set(m.id, metaFor(m.id, catalog, { label: m.label, unit: m.unit }));
        return map;
    }, [data, catalog]);

    const sorted = useMemo(() => {
        const list = [...(data?.metrics ?? [])];
        const mag = (m: CompareMetric) => (m.effect_size == null ? -1 : Math.abs(m.effect_size));
        return list.sort((x, y) => mag(y) - mag(x));
    }, [data]);

    const canPrev = Boolean(a && dataRange && a.start > dataRange.first);
    const canNext = Boolean(a && dataRange && a.end < dataRange.last);
    const stepWeek = (delta: number) => {
        if (!a) return;
        const next = shiftDay(a.end, delta);
        onWeekEndChange(dataRange && next >= dataRange.last ? undefined : next);
    };

    const short = a && b && Math.min(a.days, b.days) < 14;

    return (
        <div className="space-y-5">
            <GlassCard glow="hrv" className="p-4 md:p-5">
                {mode === 'week' ? (
                    <div className="flex flex-wrap items-center justify-between gap-3">
                        <div className="min-w-0 space-y-1.5">
                            <p className="flex items-center gap-2 text-[15px] font-medium tabular-nums text-glow-text">
                                <Swatch kind="solid" /> {a ? aLabel : '…'}
                                {a && dataRange && a.end >= dataRange.last && <span className="text-xs font-normal text-glow-faint">latest 7 days</span>}
                            </p>
                            <p className="flex items-center gap-2 text-[14px] tabular-nums text-glow-muted">
                                <Swatch kind="dashed" /> {b ? bLabel : '…'}
                                <span className="text-xs text-glow-faint">the 7 days before</span>
                            </p>
                        </div>
                        <div className="inline-flex h-11 items-center rounded-full border border-white/[0.08] bg-white/[0.04]">
                            <button type="button" className={ARROW} onClick={() => stepWeek(-7)} disabled={!canPrev || loaded.loading} aria-label="Previous week">
                                <ChevronLeft className="h-5 w-5" />
                            </button>
                            <span className="px-1 text-[13px] font-medium text-glow-muted">Week</span>
                            <button type="button" className={ARROW} onClick={() => stepWeek(7)} disabled={!canNext || loaded.loading} aria-label="Next week">
                                <ChevronRight className="h-5 w-5" />
                            </button>
                        </div>
                    </div>
                ) : periods && dataRange ? (
                    <div className="space-y-3">
                        <div className="grid grid-cols-1 gap-2.5 md:grid-cols-2">
                            <RangePicker
                                label="Period A"
                                swatch="solid"
                                value={periods.a}
                                min={dataRange.first}
                                max={dataRange.last}
                                onChange={r => onCustomChange(r, periods.b)}
                            />
                            <RangePicker
                                label="Period B"
                                swatch="dashed"
                                value={periods.b}
                                min={dataRange.first}
                                max={dataRange.last}
                                onChange={r => onCustomChange(periods.a, r)}
                            />
                        </div>
                        <div className="no-scrollbar -mx-1 flex gap-2 overflow-x-auto px-1" role="group" aria-label="Quick picks">
                            {presets(dataRange.last).map(p => {
                                const on = p.a.start === periods.a.start && p.a.end === periods.a.end && p.b.start === periods.b.start && p.b.end === periods.b.end;
                                return (
                                    <button
                                        key={p.label}
                                        type="button"
                                        aria-pressed={on}
                                        onClick={() => onCustomChange(p.a, p.b)}
                                        className={cn(
                                            'h-11 shrink-0 whitespace-nowrap rounded-full border px-3.5 text-[13px] font-medium transition-colors focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70',
                                            on ? 'border-white/[0.16] bg-white/[0.1] text-glow-text' : 'border-white/[0.07] text-glow-muted hover:text-glow-text',
                                        )}
                                    >
                                        {p.label}
                                    </button>
                                );
                            })}
                        </div>
                    </div>
                ) : (
                    <Skeleton className="h-12 w-full rounded-2xl" />
                )}
            </GlassCard>

            <MetricChips selected={ids} onChange={onIdsChange} overview={overview} catalog={catalog} isDefault={idsAreDefault} />

            {loaded.error ? (
                <InlineError error={loaded.error} onRetry={loaded.retry} title="Couldn't compare these periods" />
            ) : !data || !a || !b ? (
                <div className="grid grid-cols-1 gap-4 md:grid-cols-2 xl:grid-cols-3" role="status" aria-label="Loading comparison">
                    <Skeleton className="h-24 rounded-card md:col-span-2 xl:col-span-3" />
                    {Array.from({ length: 6 }, (_, i) => (
                        <Skeleton key={i} className="h-[248px] rounded-card" />
                    ))}
                </div>
            ) : (
                <div className={cn('space-y-4 transition-opacity duration-200', loaded.loading && 'opacity-60')}>
                    <Summary metrics={sorted} metas={metas} aLabel={aLabel} bLabel={bLabel} short={Boolean(short)} />
                    <ul className="grid grid-cols-1 gap-4 md:grid-cols-2 xl:grid-cols-3">
                        {sorted.map(m => (
                            <li key={m.id}>
                                <OverlayCard
                                    metric={m}
                                    meta={metas.get(m.id) as MetricMeta}
                                    series={data.series[m.id]}
                                    a={{ start: a.start, end: a.end, label: aLabel, days: a.days }}
                                    b={{ start: b.start, end: b.end, label: bLabel, days: b.days }}
                                    syncId="compare-periods"
                                    onOpen={id => onOpenMetric(id, a.end)}
                                />
                            </li>
                        ))}
                    </ul>
                </div>
            )}
        </div>
    );
}

function Summary({ metrics, metas, aLabel, bLabel, short }: { metrics: CompareMetric[]; metas: Map<string, MetricMeta>; aLabel: string; bLabel: string; short: boolean }) {
    const clear = metrics.filter(m => m.effect_size != null && Math.abs(m.effect_size) >= 0.5 && m.diff != null).slice(0, 3);
    const noData = metrics.every(m => m.a_mean == null || m.b_mean == null);
    const parts = clear.map(m => {
        const meta = metas.get(m.id) as MetricMeta;
        return `${inSentence(meta.label)} ${formatMagnitude(m.diff as number, meta)} ${directionWord(m.diff as number, meta)} (${effectSizeWord(m.effect_size)})`;
    });
    return (
        <GlassCard className="p-4 md:p-5">
            <p className="text-[16px] leading-relaxed text-glow-text">
                {noData
                    ? 'One of the periods has no data for these metrics.'
                    : parts.length
                        ? `${aLabel} vs ${bLabel}: the clearest differences are ${parts.length > 1 ? `${parts.slice(0, -1).join(', ')} and ${parts[parts.length - 1]}` : parts[0]}.`
                        : `${aLabel} and ${bLabel} look alike: no metric moved by more than a small amount.`}
            </p>
            <div className="mt-2 space-y-1">
                <Caveat icon={<Info />}>
                    Sorted by effect size (the difference relative to the day-to-day spread: small ≥ 0.2, medium ≥ 0.5, large ≥ 0.8). Drag across a chart to
                    line up the same day of each period.
                    {short && ' With only a week on each side, differences below “medium” are usually ordinary week-to-week noise.'}
                </Caveat>
            </div>
        </GlassCard>
    );
}
