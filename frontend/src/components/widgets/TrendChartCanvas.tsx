/*
 * Trend widget chart (dashboard "trend" / "area" widgets). Same props as the chart.js version;
 * rendered with the Night glow chart kit (scrub, zoom, legend toggles).
 */
import { useMemo } from 'react';
import { TimeSeriesChart, type Series } from '@/components/charts';
import { decimalsForKey, formatSeconds, isSecondsKey, labelForKey, pointsFor, SERIES_PALETTE, unitForKey, widgetColor } from './chartAdapters';

interface TrendChartCanvasProps {
    data: ReadonlyArray<Record<string, unknown>>;
    dataKey?: string;
    dataKeys?: string[];
    title: string;
    color: string;
    showPoints?: boolean;
}

export function TrendChartCanvas({ data, dataKey, dataKeys, title, color, showPoints = false }: TrendChartCanvasProps) {
    const keys = useMemo(
        () => (dataKeys && dataKeys.length > 0 ? dataKeys : dataKey ? [dataKey] : []),
        [dataKeys, dataKey],
    );

    const series = useMemo((): Series[] => {
        const first = keys.length ? widgetColor(color, keys[0]) : '';
        // Extra series take the palette minus the first series' colour.
        const rest = SERIES_PALETTE.filter(c => c !== first);
        return keys.map((key, i) => ({
            id: key,
            label: labelForKey(key, title),
            color: i === 0 ? first : rest[(i - 1) % rest.length],
            kind: i === 0 ? 'area' : 'line',
            unit: unitForKey(key),
            decimals: decimalsForKey(key),
            points: pointsFor(data, key, i === 0),
        }));
    }, [keys, data, color, title]);

    const intraday = useMemo(() => data.some(d => typeof d.date === 'string' && d.date.includes('T')), [data]);
    const seconds = keys.length > 0 && keys.every(isSecondsKey);

    return (
        <div className="w-full h-full min-h-[100px]">
            <TimeSeriesChart
                series={series}
                fillHeight
                showPoints={showPoints}
                syncId={intraday ? 'dashboard-intraday' : 'dashboard-daily'}
                ariaLabel={title}
                formatValue={seconds ? v => formatSeconds(v) : undefined}
                formatTick={seconds ? v => `${Math.round((v / 3600) * 10) / 10}h` : undefined}
            />
        </div>
    );
}
