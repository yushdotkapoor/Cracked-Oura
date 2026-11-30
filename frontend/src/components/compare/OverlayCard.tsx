import { memo, useCallback, useMemo, useState } from 'react';
import { ChevronRight } from 'lucide-react';
import { TimeSeriesChart, type Series } from '@/components/charts';
import { DeltaChip, GlassCard, shiftDay, withAlpha } from '@/components/glow';
import type { CompareMetric, CompareResponse } from '@/lib/insights-api';
import { cn } from '@/lib/utils';
import {
    daysBetween,
    diffParts,
    effectSizeWord,
    formatDay,
    formatNumber,
    formatTick,
    formatValue,
    metricColor,
    shortLabel,
    type MetricMeta,
} from '@/components/insights';
import { Swatch } from './RangePicker';

type PeriodSeries = CompareResponse['series'][string];

export interface OverlayCardProps {
    metric: CompareMetric;
    meta: MetricMeta;
    series: PeriodSeries | undefined;
    a: { start: string; end: string; label: string; days: number };
    b: { start: string; end: string; label: string; days: number };
    syncId: string;
    onOpen: (id: string) => void;
}

/** One metric: A vs B means, the difference, and an overlay chart (A solid, B dashed, aligned by day). */
export function OverlayCard({ metric: m, meta, series, a, b, syncId, onOpen }: OverlayCardProps) {
    const [scrubT, setScrubT] = useState<string | null>(null);
    const color = metricColor(m.id, meta.category);
    const g = m.effect_size;
    const negligible = g == null || Math.abs(g) < 0.2;
    const diff = m.diff;

    const byOffset = useMemo(() => {
        const mapA = new Map<number, { t: string; v: number | null }>();
        const mapB = new Map<number, { t: string; v: number | null }>();
        for (const p of series?.a ?? []) mapA.set(p.offset, p);
        for (const p of series?.b ?? []) mapB.set(p.offset, p);
        return { a: mapA, b: mapB };
    }, [series]);

    const readout = (() => {
        if (!scrubT) return null;
        const offset = daysBetween(a.start, scrubT);
        const pa = byOffset.a.get(offset);
        const pb = byOffset.b.get(offset);
        return {
            day: offset + 1,
            aDay: pa?.t ?? shiftDay(a.start, offset),
            aValue: pa?.v ?? null,
            bDay: pb?.t ?? shiftDay(b.start, offset),
            bValue: pb?.v ?? null,
        };
    })();

    return (
        <GlassCard className={cn('flex h-full flex-col p-4', negligible && 'opacity-[0.88]')}>
            <button
                type="button"
                onClick={() => onOpen(m.id)}
                className="-m-2 flex items-start gap-3 rounded-2xl p-2 text-left transition-colors hover:bg-white/[0.04] focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70"
                aria-label={`${meta.label}: ${formatValue(m.a_mean, meta)} vs ${formatValue(m.b_mean, meta)}. Open details`}
            >
                <span className="min-w-0 flex-1">
                    <span className="flex items-center gap-2">
                        <span aria-hidden="true" className="h-2 w-2 shrink-0 rounded-full" style={{ background: color, boxShadow: `0 0 8px ${color}` }} />
                        <span className="truncate text-[15px] font-semibold text-glow-text">{shortLabel(meta.label)}</span>
                    </span>
                    <span className="mt-1.5 flex flex-wrap items-baseline gap-x-2 text-[13px] tabular-nums text-glow-muted">
                        <span className="text-lg font-semibold text-glow-text">{formatValue(m.a_mean, meta)}</span>
                        <span>vs {formatValue(m.b_mean, meta)}</span>
                    </span>
                </span>
                <span className="flex shrink-0 flex-col items-end gap-1.5">
                    {diff != null ? <DeltaChip {...diffParts(diff, meta)} good={negligible ? null : m.good} /> : <span className="text-xs text-glow-faint">–</span>}
                    <span className="text-[11px] tabular-nums text-glow-faint">
                        {m.pct != null && `${m.pct > 0 ? '+' : ''}${formatNumber(m.pct, Math.abs(m.pct) < 10 ? 1 : 0)}% · `}
                        {g != null ? `${effectSizeWord(g)} (d ${formatNumber(g, 2)})` : 'no effect size'}
                    </span>
                </span>
                <ChevronRight className="mt-1 h-4 w-4 shrink-0 text-glow-faint" aria-hidden="true" />
            </button>

            <div className="mt-3 flex min-h-[20px] flex-wrap items-center gap-x-3 gap-y-1 text-[12px] tabular-nums text-glow-muted" aria-live="off">
                {readout ? (
                    <>
                        <span className="text-glow-faint">Day {readout.day}</span>
                        <span className="inline-flex items-center gap-1.5">
                            <Swatch kind="solid" color={color} />
                            {formatDay(readout.aDay, { weekday: true })}: <span className="text-glow-text">{formatValue(readout.aValue, meta)}</span>
                        </span>
                        <span className="inline-flex items-center gap-1.5">
                            <Swatch kind="dashed" color={color} />
                            {formatDay(readout.bDay, { weekday: true })}: <span className="text-glow-text">{formatValue(readout.bValue, meta)}</span>
                        </span>
                    </>
                ) : (
                    <>
                        <span className="inline-flex items-center gap-1.5">
                            <Swatch kind="solid" color={color} /> {a.label}
                        </span>
                        <span className="inline-flex items-center gap-1.5">
                            <Swatch kind="dashed" color={color} /> {b.label}
                        </span>
                    </>
                )}
            </div>

            <div className="mt-2">
                <OverlayChart series={series} meta={meta} color={color} aStart={a.start} aDays={a.days} bLabel={b.label} aLabel={a.label} syncId={syncId} onScrub={setScrubT} />
            </div>
            <p className="mt-auto pt-2 text-[11px] tabular-nums text-glow-faint">
                {m.a_n} vs {m.b_n} days with data
                {b.days > a.days && ` · chart shows the first ${a.days} of ${b.days} days of ${b.label}; the averages use them all`}
            </p>
        </GlassCard>
    );
}

interface OverlayChartProps {
    series: PeriodSeries | undefined;
    meta: MetricMeta;
    color: string;
    aStart: string;
    /** B is drawn on A's days, so only its first `aDays` days fit. */
    aDays: number;
    aLabel: string;
    bLabel: string;
    syncId: string;
    onScrub: (t: string | null) => void;
}

/** Memoised so a scrub readout update doesn't re-render the chart. */
const OverlayChart = memo(function OverlayChart({ series, meta, color, aStart, aDays, aLabel, bLabel, syncId, onScrub }: OverlayChartProps) {
    const chartSeries = useMemo<Series[]>(() => {
        const a = (series?.a ?? []).map(p => ({ t: p.t, v: p.v }));
        // B is drawn on A's days (same offset), as a ghost.
        const b = (series?.b ?? []).filter(p => p.offset < aDays).map(p => ({ t: shiftDay(aStart, p.offset), v: p.v }));
        return [
            { id: 'b', label: bLabel, color: withAlpha(color, 55), points: b, dashed: true, unit: meta.unit },
            { id: 'a', label: aLabel, color, points: a, kind: 'line', unit: meta.unit },
        ];
    }, [series, aStart, aDays, aLabel, bLabel, color, meta.unit]);
    const length = aDays;
    const fmtValue = useCallback((v: number) => formatValue(v, meta), [meta]);
    const fmtTick = useCallback((v: number) => formatTick(v, meta), [meta]);
    return (
        <TimeSeriesChart
            series={chartSeries}
            height={132}
            showLegend={false}
            showPoints={length <= 31}
            zoomable={length > 31}
            syncId={syncId}
            onScrub={onScrub}
            formatValue={fmtValue}
            formatTick={fmtTick}
            ariaLabel={`${meta.label}: ${aLabel} against ${bLabel}, aligned day by day`}
        />
    );
});
