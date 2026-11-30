/**
 * History of one metric in the drill-down: 30d / 90d / 1y chart with the personal baseline band,
 * tag markers and the selected day, plus the range stats (best / worst / average).
 */
import { useCallback, useMemo, useState } from 'react';
import { ArrowRight } from 'lucide-react';
import { TimeSeriesChart, type Band, type Marker, type Series } from '@/components/charts';
import { SegmentedControl, Skeleton, formatDayLabel, shiftDay } from '@/components/glow';
import { dataApi, type MetricInfo } from '@/lib/data-api';
import { insightsApi } from '@/lib/insights-api';
import { formatMetricText, formatTickFor } from './format';
import { accentFor, shortLabel, tagDayFor } from './metrics';
import { useQuery } from './query';
import { InlineError, SectionHeading, StatCell } from './ui';

type RangeKey = '30d' | '90d' | '1y';
const RANGE_DAYS: Record<RangeKey, number> = { '30d': 30, '90d': 90, '1y': 365 };
const RANGE_OPTIONS: { value: RangeKey; label: string }[] = [
    { value: '30d', label: '30 days' },
    { value: '90d', label: '90 days' },
    { value: '1y', label: '1 year' },
];

interface Extreme {
    t: string;
    v: number;
}

export function MetricHistory({ info, day, onOpenDay }: {
    info: MetricInfo;
    day: string;
    /** Jump to another day (closes the sheet). */
    onOpenDay: (day: string) => void;
}) {
    const [range, setRange] = useState<RangeKey>('30d');
    const [scrubbed, setScrubbed] = useState<string | null>(null);
    const start = shiftDay(day, -(RANGE_DAYS[range] - 1));
    const id = info.id;

    const seriesQ = useQuery(`bseries:${id}:${start}:${day}`, signal => insightsApi.baselineSeries(id, { start, end: day }, signal));
    const tagStart = shiftDay(start, -1);
    const tagsQ = useQuery(`tags:${tagStart}:${day}`, signal => dataApi.tags({ start: tagStart, end: day }, signal));

    const color = accentFor(id);
    const label = shortLabel(id, info);
    const fmt = useCallback((v: number) => formatMetricText(info, v), [info]);
    const tick = useCallback((v: number) => formatTickFor(info, v), [info]);
    // Remember the last day read off the chart, for the "Open <day>" shortcut.
    const onScrub = useCallback((t: string | null) => {
        if (t) setScrubbed(t);
    }, []);

    const chart = useMemo(() => {
        const points = seriesQ.data?.points ?? [];
        const series: Series[] = [{
            id,
            label,
            color,
            unit: info.unit,
            decimals: info.decimals,
            kind: 'area',
            points: points.map(p => ({ t: p.t, v: p.v })),
        }];
        const band: Band = {
            label: 'Usual range',
            color,
            points: points.map(p => ({ t: p.t, low: p.low, high: p.high })),
            formatValue: v => formatMetricText(info, v),
        };
        const markers: Marker[] = [];
        const seen = new Set<string>();
        const key = tagDayFor(id);
        for (const tag of tagsQ.data?.tags ?? []) {
            const t = tag[key];
            if (!t || t < start || t > day || seen.has(`${t}|${tag.label}`)) continue;
            seen.add(`${t}|${tag.label}`);
            markers.push({ t, label: tag.label, color: 'var(--g-warn)' });
        }
        markers.push({ t: day, label: 'Selected day', color: 'var(--g-text)' });

        let best: Extreme | null = null;
        let worst: Extreme | null = null;
        let sum = 0;
        let n = 0;
        const better = (a: number, b: number) => (info.higher_is_better === false ? a < b : a > b);
        for (const p of points) {
            if (p.v == null || !Number.isFinite(p.v)) continue;
            sum += p.v;
            n++;
            if (!best || better(p.v, best.v)) best = { t: p.t, v: p.v };
            if (!worst || better(worst.v, p.v)) worst = { t: p.t, v: p.v };
        }
        return { series, bands: [band], markers, best, worst, mean: n ? sum / n : null, n, hasPoints: points.length > 0 };
    }, [seriesQ.data, tagsQ.data, id, label, color, info, start, day]);

    const directional = info.higher_is_better !== null && info.kind !== 'time_of_day';
    const bestLabel = directional ? 'Best' : info.kind === 'time_of_day' ? 'Latest' : 'Highest';
    const worstLabel = directional ? 'Toughest' : info.kind === 'time_of_day' ? 'Earliest' : 'Lowest';

    const openChip = scrubbed && scrubbed !== day ? scrubbed : null;

    return (
        <section aria-labelledby={`hist-${id}`}>
            <SectionHeading id={`hist-${id}`}>History</SectionHeading>
            <SegmentedControl
                aria-label="History range"
                options={RANGE_OPTIONS}
                value={range}
                onChange={setRange}
                fullWidth
                className="mb-3"
            />
            {seriesQ.error && !seriesQ.data ? (
                <InlineError error={seriesQ.error} what="the history" onRetry={seriesQ.reload} />
            ) : seriesQ.pending ? (
                <Skeleton className="h-[220px] w-full rounded-2xl" />
            ) : (
                <TimeSeriesChart
                    series={chart.series}
                    bands={chart.bands}
                    markers={chart.markers}
                    height={220}
                    xType="day"
                    showLegend={false}
                    formatValue={fmt}
                    formatTick={tick}
                    onScrub={onScrub}
                    emptyMessage="Nothing recorded in this period"
                    ariaLabel={`${label} over the last ${RANGE_OPTIONS.find(o => o.value === range)?.label}, with your usual range`}
                />
            )}
            <div className="mt-2 flex min-h-11 flex-wrap items-center justify-between gap-2 text-xs text-glow-faint">
                <span className="flex items-center gap-3">
                    <span className="inline-flex items-center gap-1.5">
                        <span aria-hidden="true" className="h-2.5 w-4 rounded-sm" style={{ background: `color-mix(in srgb, ${color} 22%, transparent)` }} />
                        Usual range
                    </span>
                    <span className="inline-flex items-center gap-1.5">
                        <span aria-hidden="true" className="h-2 w-2 rounded-full bg-glow-warn" />
                        Tags
                    </span>
                </span>
                {openChip ? (
                    <button
                        type="button"
                        onClick={() => onOpenDay(openChip)}
                        className="inline-flex h-11 items-center gap-1.5 rounded-full px-3 text-[13px] font-medium text-glow-text transition-colors hover:bg-white/[0.07] focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70"
                    >
                        Open {formatDayLabel(openChip)}
                        <ArrowRight className="h-4 w-4" aria-hidden="true" />
                    </button>
                ) : (
                    <span>Drag across the chart to read values</span>
                )}
            </div>

            {chart.n > 0 && (
                <div className="mt-2 grid grid-cols-3 gap-2">
                    {chart.best && (
                        <StatCell
                            label={bestLabel}
                            value={fmt(chart.best.v)}
                            sub={formatDayLabel(chart.best.t)}
                            onClick={() => onOpenDay(chart.best!.t)}
                            ariaLabel={`${bestLabel}: ${fmt(chart.best.v)} on ${formatDayLabel(chart.best.t, { long: true })}. Open that day`}
                        />
                    )}
                    {chart.worst && (
                        <StatCell
                            label={worstLabel}
                            value={fmt(chart.worst.v)}
                            sub={formatDayLabel(chart.worst.t)}
                            onClick={() => onOpenDay(chart.worst!.t)}
                            ariaLabel={`${worstLabel}: ${fmt(chart.worst.v)} on ${formatDayLabel(chart.worst.t, { long: true })}. Open that day`}
                        />
                    )}
                    {chart.mean != null && (
                        <StatCell label="Average" value={fmt(chart.mean)} sub={`${chart.n} day${chart.n === 1 ? '' : 's'}`} />
                    )}
                </div>
            )}
        </section>
    );
}
