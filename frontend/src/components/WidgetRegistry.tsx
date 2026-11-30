import { ScoreGaugeCanvas } from './widgets/ScoreGaugeCanvas';
import { SmartTrendWidgetCanvas } from './widgets/SmartTrendWidgetCanvas';
import { MetricWidget } from './widgets/MetricWidget';
import { BarChartCanvas } from './widgets/BarChartCanvas';
import { RadarChartCanvas } from './widgets/RadarChartCanvas';
import { JSONWidget } from './widgets/JSONWidget';
import type { WidgetInstance } from '@/types';

interface WidgetRegistryProps {
    widget: WidgetInstance;
    data?: unknown;
    date?: string;
    onUpdate?: (updates: Partial<WidgetInstance>) => void;
}

function isRecord(v: unknown): v is Record<string, unknown> {
    return typeof v === 'object' && v !== null && !Array.isArray(v);
}

/** Contributor objects ({deep_sleep: 82, ...}) -> rows for the bar / radar charts. */
function entriesAsRows(obj: Record<string, unknown>, labelKey: string, extra?: Record<string, unknown>) {
    return Object.entries(obj).map(([key, value]) => ({ [labelKey]: key.replace(/_/g, ' '), value, ...extra }));
}

export const WidgetRegistry = ({ widget, data, date, onUpdate }: WidgetRegistryProps) => {
    // Helper to resolve dot notation
    const resolveData = (path: string): unknown => {
        if (!path || path === 'root') return data;
        let value: unknown = data;
        for (const key of path.split('.')) {
            value = isRecord(value) ? value[key] : undefined;
        }
        return value;
    };

    switch (widget.type) {
        case 'score': {
            const score = resolveData(widget.config.dataKey || '') || 0;
            const scoreLabel = widget.config.dataKey || 'Score';
            return (
                <ScoreGaugeCanvas
                    score={typeof score === 'number' ? score : 0}
                    title={scoreLabel}
                    color={widget.config.color}
                />
            );
        }
        case 'trend':
            return (
                <SmartTrendWidgetCanvas
                    widget={widget}
                    date={date || new Date().toISOString().split('T')[0]}
                    onUpdate={onUpdate}
                />
            );
        case 'metric': {
            const raw = resolveData(widget.config.dataKey || '') || 0;
            const metricValue = typeof raw === 'number' || typeof raw === 'string' ? raw : 0;
            const metricLabel = widget.config.dataKey || 'Metric';

            // Special formatting for duration (if dataKey contains 'total' or 'duration')
            let displayValue: string | number = metricValue;
            let unit = typeof widget.config.unit === "string" ? widget.config.unit : undefined;

            if ((widget.config.dataKey?.includes('sleep.total') || widget.config.dataKey?.includes('duration')) && typeof metricValue === 'number') {
                const hours = Math.floor(metricValue / 60);
                const mins = metricValue % 60;
                displayValue = `${hours}h ${mins}m`;
                unit = ""; // Unit is built-in
            }

            return (
                <MetricWidget
                    value={displayValue}
                    label={metricLabel}
                    unit={unit}
                    color={widget.config.color}
                />
            );
        }
        case 'bar': {
            const barData = resolveData(widget.config.dataKey || '') || [];

            // A plain object (raw contributors) is a static bar chart. An intraday object (has an
            // 'items' array) or anything else goes through the time-series widget.
            const isIntradayObject = isRecord(barData) && Array.isArray(barData.items);

            if (isRecord(barData) && !isIntradayObject) {
                return (
                    <BarChartCanvas
                        data={entriesAsRows(barData, 'name')}
                        dataKey="value"
                        categoryKey="name"
                        color={widget.config.color}
                    />
                );
            }

            return <SmartTrendWidgetCanvas widget={widget} date={date || new Date().toISOString()} chartType="bar" />;
        }
        case 'table':
            return (
                <SmartTrendWidgetCanvas
                    widget={widget}
                    date={date || new Date().toISOString().split('T')[0]}
                    chartType="table"
                />
            );
        case 'radar': {
            const radarData = resolveData(widget.config.dataKey || '') || [];
            // A plain object (raw contributors) becomes one axis per key.
            const rows = isRecord(radarData)
                ? entriesAsRows(radarData, 'subject', { fullMark: 100 })
                : Array.isArray(radarData) ? radarData.filter(isRecord) : [];

            return (
                <RadarChartCanvas
                    data={rows}
                    dataKey="value"
                    axisKey="subject"
                    color={widget.config.color}
                />
            );
        }
        case 'json': {
            // If root is selected, use the date to fetch full dump; otherwise use the resolved data
            const isRoot = !widget.config.dataKey || widget.config.dataKey === 'root';
            const jsonData = resolveData(widget.config.dataKey || 'root');

            return (
                <JSONWidget
                    data={jsonData}
                    date={isRoot ? date : undefined}
                    fetchFullDump={isRoot}
                />
            );
        }
        default:
            return (
                <div className="flex items-center justify-center h-full text-muted-foreground">
                    Unknown Widget Type: {widget.type}
                </div>
            );
    }
};
