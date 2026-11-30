/*
 * Bar widget chart. Same props as the chart.js version. Date categories render as time-series
 * bars (scrub/zoom); other categories (e.g. score contributors) as labelled horizontal bars.
 */
import { useMemo } from 'react';
import { ComparisonBars, TimeSeriesChart, type Series } from '@/components/charts';
import { toNumber } from '@/lib/data-processing';
import { decimalsForKey, formatSeconds, isDateLike, isSecondsKey, labelForKey, prettyLabel, unitForKey, widgetColor } from './chartAdapters';

interface BarChartCanvasProps {
    data: ReadonlyArray<Record<string, unknown>>;
    dataKey: string;
    categoryKey?: string;
    color?: string;
}

export function BarChartCanvas({ data, dataKey, categoryKey = 'name', color }: BarChartCanvasProps) {
    const rows = useMemo(() => (Array.isArray(data) ? data : []), [data]);
    const timeBased = rows.length > 0 && rows.every(d => isDateLike(d[categoryKey]));
    const seriesColor = widgetColor(color, dataKey);
    const seconds = isSecondsKey(dataKey);

    const series = useMemo((): Series[] => [{
        id: dataKey,
        label: labelForKey(dataKey, dataKey),
        color: seriesColor,
        kind: 'bar',
        unit: unitForKey(dataKey),
        decimals: decimalsForKey(dataKey),
        points: rows
            .filter(d => isDateLike(d[categoryKey]))
            .map(d => ({ t: String(d[categoryKey]), v: toNumber(d[dataKey] !== undefined ? d[dataKey] : d.value) })),
    }], [rows, dataKey, categoryKey, seriesColor]);

    const items = useMemo(() => rows
        .map(d => ({ label: String(d[categoryKey] ?? ''), value: toNumber(d[dataKey]) }))
        .filter((it): it is { label: string; value: number } => it.value !== null)
        .map(it => ({ ...it, label: prettyLabel(it.label), color: seriesColor })),
    [rows, categoryKey, dataKey, seriesColor]);

    if (timeBased) {
        return (
            <div className="w-full h-full min-h-[150px]">
                <TimeSeriesChart
                    series={series}
                    fillHeight
                    syncId={series[0].points.some(p => p.t.includes('T')) ? 'dashboard-intraday' : 'dashboard-daily'}
                    ariaLabel={labelForKey(dataKey, 'Bar chart')}
                    formatValue={seconds ? v => formatSeconds(v) : undefined}
                    formatTick={seconds ? v => `${Math.round((v / 3600) * 10) / 10}h` : undefined}
                />
            </div>
        );
    }

    if (!items.length) {
        return (
            <div className="flex items-center justify-center h-full text-muted-foreground text-sm">
                No data available
            </div>
        );
    }

    // Scores 0-100 (contributors) get a fixed 0-100 axis so bars compare across days.
    const isScore = items.every(it => it.value >= 0 && it.value <= 100);
    return (
        <div className="w-full h-full min-h-[150px] overflow-y-auto pr-1">
            <ComparisonBars items={items} max={isScore ? 100 : undefined} decimals={isScore ? 0 : undefined} />
        </div>
    );
}
