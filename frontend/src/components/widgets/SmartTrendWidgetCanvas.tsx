import { useMemo } from 'react';
import { useMultiOuraQuery } from '@/hooks/useMultiOuraQuery';
import { TrendChartCanvas } from './TrendChartCanvas';
import { BarChartCanvas } from './BarChartCanvas';
import { TableWidget } from './TableWidget';
import type { WidgetInstance } from '@/types';
import { subDays, subYears, format } from 'date-fns';
import { SleepTimeline, type HypnogramPoint, type Point } from '@/components/charts';

import { isIntradayKey } from "@/lib/utils";
import { aggregateDailySeries, normalizeTimeSeriesData, pickAutoAggregationInterval } from '@/lib/data-processing';
import { isHypnogramKey, stageFromCode } from './chartAdapters';

interface SmartTrendWidgetCanvasProps {
    widget: WidgetInstance;
    date: string; // End date

    chartType?: 'area' | 'bar' | 'table';
    onUpdate?: (updates: Partial<WidgetInstance>) => void;
}

const FIVE_MIN = 5 * 60 * 1000;

function addMinutes(t: string, ms: number): string {
    const m = /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})/.exec(t);
    if (!m) return t;
    const d = new Date(Date.UTC(+m[1], +m[2] - 1, +m[3], +m[4], +m[5], +m[6]) + ms);
    const p = (n: number) => String(n).padStart(2, '0');
    return `${d.getUTCFullYear()}-${p(d.getUTCMonth() + 1)}-${p(d.getUTCDate())}T${p(d.getUTCHours())}:${p(d.getUTCMinutes())}:${p(d.getUTCSeconds())}`;
}

export function SmartTrendWidgetCanvas({ widget, date, chartType = 'area' }: SmartTrendWidgetCanvasProps) {
    // Calculate date range based on config
    const { startDate, endDate } = useMemo(() => {
        const primaryKey = widget.config.dataKey || '';
        if (primaryKey && isIntradayKey(primaryKey)) {
            // Force date-only format to avoid start_datetime/end_datetime queries which cause freezes
            const dateOnly = date.split('T')[0];
            return { startDate: dateOnly, endDate: dateOnly };
        }

        // For Table view, strictly fetch only the selected date to match the UI
        if (chartType === 'table') {
            const dateOnly = date.split('T')[0];
            return { startDate: dateOnly, endDate: dateOnly };
        }

        const rangeType = widget.config.dateRange?.type || 'default';
        // Local calendar day (not UTC): evenings west of UTC must not jump to tomorrow.
        const today = format(new Date(), 'yyyy-MM-dd');

        switch (rangeType) {
            case 'custom':
                return {
                    startDate: widget.config.dateRange?.startDate || format(subDays(new Date(date), 30), 'yyyy-MM-dd'),
                    endDate: widget.config.dateRange?.endDate || date
                };
            case 'relative': {
                const { value, unit, anchor } = widget.config.dateRange || {};
                const end = anchor === 'selected_date' ? new Date(date) : new Date(today);

                if (value && unit) {
                    let start = end;
                    if (unit === 'days') start = subDays(end, value);
                    else if (unit === 'years') start = subYears(end, value);

                    return {
                        startDate: format(start, 'yyyy-MM-dd'),
                        endDate: format(end, 'yyyy-MM-dd')
                    };
                }

                return {
                    startDate: format(subDays(end, 7), 'yyyy-MM-dd'),
                    endDate: format(end, 'yyyy-MM-dd')
                };
            }
            case 'to_today':
                return {
                    startDate: widget.config.dateRange?.startDate || format(subDays(new Date(today), 30), 'yyyy-MM-dd'),
                    endDate: today
                };
            case 'all':
                return { startDate: undefined, endDate: undefined };
            case 'last_90':
                return { startDate: format(subDays(new Date(today), 90), 'yyyy-MM-dd'), endDate: today };
            case 'last_30':
                return { startDate: format(subDays(new Date(today), 30), 'yyyy-MM-dd'), endDate: today };
            default:
                // Default to last 7 days relative to today for new widgets
                return { startDate: format(subDays(new Date(today), 7), 'yyyy-MM-dd'), endDate: today };
        }
    }, [widget.config.dateRange, date, widget.config.dataKey, chartType]);

    // Determine keys to fetch
    const keysToFetch = useMemo(() => {
        if (widget.config.dataKeys && widget.config.dataKeys.length > 0) {
            return widget.config.dataKeys;
        }
        return widget.config.dataKey ? [widget.config.dataKey] : [];
    }, [widget.config.dataKeys, widget.config.dataKey]);

    const { data, loading, error } = useMultiOuraQuery(keysToFetch, startDate, endDate);

    const processedData = useMemo(() => {
        if (keysToFetch.length === 0) return { data: [], isIntraday: false };

        const primaryKey = keysToFetch[0];
        // Sleep detail series (hypnogram, sleep HR/HRV) only cover the time in bed: let the data's
        // own timestamps set the range instead of the whole calendar day.
        const isSleepDetailed = (primaryKey.includes('sleep') || primaryKey.includes('hypnogram')) && isIntradayKey(primaryKey);

        return normalizeTimeSeriesData(
            data,
            primaryKey,
            null,
            isSleepDetailed ? undefined : startDate,
            isSleepDetailed ? undefined : endDate
        );
    }, [data, keysToFetch, startDate, endDate]);

    const aggregatedData = useMemo(() => {
        if (!processedData.data.length) return processedData;
        if (processedData.isIntraday) return processedData;

        const rangeType = widget.config.dateRange?.type;
        if (rangeType !== 'all') return processedData;

        const interval = pickAutoAggregationInterval(processedData.data);
        if (!interval) return processedData;

        return {
            ...processedData,
            data: aggregateDailySeries(processedData.data, keysToFetch, interval, 'avg')
        };
    }, [processedData, keysToFetch, widget.config.dateRange?.type]);

    // Hypnogram widgets render as the interactive sleep timeline, with HR / HRV overlaid when
    // the widget also selects those series.
    const night = useMemo(() => {
        const primaryKey = keysToFetch[0];
        if (!primaryKey || !isHypnogramKey(primaryKey) || !processedData.isIntraday) return null;
        const hypnogram: HypnogramPoint[] = [];
        for (const p of processedData.data) {
            const stage = stageFromCode(p.value);
            if (stage) hypnogram.push({ t: p.date, stage });
        }
        if (!hypnogram.length) return null;
        const overlay = (match: (k: string) => boolean): Point[] | undefined => {
            const key = keysToFetch.slice(1).find(match);
            if (!key) return undefined;
            return normalizeTimeSeriesData(data, key).data.map(p => ({ t: p.date, v: typeof p.value === 'number' ? p.value : null }));
        };
        return {
            hypnogram,
            heartRate: overlay(k => /hr_data|heart_rate/i.test(k) && !/hrv/i.test(k)),
            hrv: overlay(k => /hrv/i.test(k)),
            start: hypnogram[0].t,
            end: addMinutes(hypnogram[hypnogram.length - 1].t, FIVE_MIN),
        };
    }, [keysToFetch, processedData, data]);

    if (keysToFetch.length === 0) {
        return (
            <div className="flex flex-col items-center justify-center h-full text-muted-foreground p-4 text-center">
                <span className="text-sm font-medium">No data selected</span>
                <span className="text-xs opacity-70 mt-1">Edit widget to select data</span>
            </div>
        );
    }

    if (loading) return <div className="flex items-center justify-center h-full text-xs text-muted-foreground">Loading...</div>;
    if (error) return <div className="flex items-center justify-center h-full text-xs text-destructive">Error: {error}</div>;

    if (aggregatedData.data.length === 0) {
        return (
            <div className="flex flex-col items-center justify-center h-full text-muted-foreground p-4 text-center">
                <span className="text-sm font-medium">No data for this period</span>
                <span className="text-xs opacity-70 mt-1">Try selecting a different date range</span>
            </div>
        );
    }

    if (night && chartType !== 'table') {
        return (
            <div className="h-full overflow-y-auto overflow-x-hidden">
                <SleepTimeline
                    hypnogram={night.hypnogram}
                    heartRate={night.heartRate}
                    hrv={night.hrv}
                    start={night.start}
                    end={night.end}
                />
            </div>
        );
    }

    return (
        <div className="h-full flex flex-col relative group">
            {chartType === 'bar' ? (
                <BarChartCanvas
                    data={aggregatedData.data}
                    dataKey={keysToFetch[0]}
                    categoryKey="date"
                    color={widget.config.color}
                />
            ) : chartType === 'table' ? (
                <TableWidget
                    data={aggregatedData.data}
                    dataKeys={keysToFetch}
                    selectedDate={date}
                />
            ) : (
                <TrendChartCanvas
                    data={aggregatedData.data}
                    dataKey={keysToFetch[0]}
                    dataKeys={keysToFetch}
                    title={widget.title}
                    color={widget.config.color || ''}
                    showPoints={widget.config.showPoints}
                />
            )}

        </div>
    );
}
