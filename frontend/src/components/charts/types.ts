/*
 * Chart kit types (Phase 3 contract). Times are plain strings: 'YYYY-MM-DD' for daily data or a
 * local wall-clock 'YYYY-MM-DDTHH:MM:SS' for intraday data. The kit never converts time zones:
 * a trailing offset (e.g. '-05:00') is ignored and the written wall-clock time is what's drawn.
 */

export type Point = { t: string; v: number | null };

export type Series = {
    id: string;
    label: string;
    /** Any CSS colour, e.g. 'var(--g-hrv)' or '#8AB4F8'. */
    color: string;
    unit?: string;
    points: Point[];
    kind?: 'line' | 'area' | 'bar' | 'step';
    axis?: 'left' | 'right';
    dashed?: boolean;
    decimals?: number;
    hidden?: boolean;
};

export type Band = {
    points: { t: string; low: number | null; high: number | null }[];
    color?: string;
    label?: string;
    // extras
    /** Tooltip text for one edge of the band (default: the left-axis series' number + unit). */
    formatValue?(v: number): string;
    /** Show the band's low–high row in the scrub tooltip (default true). */
    tooltip?: boolean;
};

export type Marker = { t: string; label: string; color?: string };

export type TimeRange = { start: string; end: string };

export type Stage = 'deep' | 'light' | 'rem' | 'awake';

export type XType = 'day' | 'datetime';

export interface TimeSeriesChartProps {
    series: Series[];
    bands?: Band[];
    markers?: Marker[];
    /** Total height in px (legend excluded). Default 220. */
    height?: number;
    /** Inferred from the data when omitted ('datetime' if any t has a time part). */
    xType?: XType;
    /**
     * Visible time range. Passing the `range` prop at all (even `undefined`) makes the zoom
     * controlled: the chart shows `range` (undefined = everything) and reports gestures through
     * `onRangeChange`. Without the prop the chart zooms on its own and only notifies.
     */
    range?: TimeRange;
    onRangeChange?(r: TimeRange | null): void;
    onScrub?(t: string | null): void;
    /** Charts with the same syncId share the crosshair position. */
    syncId?: string;
    /** Left axis domain (the right axis is always automatic unless `rightDomain` is set). */
    yDomain?: [number, number];
    /** Tooltip value text. Without it: number with the series' decimals, plus its unit. */
    formatValue?(v: number, s: Series): string;
    emptyMessage?: string;
    /** Default: shown when there is more than one series. */
    showLegend?: boolean;

    // --- Optional extras (not in the contract; safe to ignore) ---
    /** Fill the parent's height instead of using `height` (parent must have a definite height). */
    fillHeight?: boolean;
    /** Draw a dot on every point (sparse data). */
    showPoints?: boolean;
    /** Axis tick text. Default: compact numbers. */
    formatTick?(v: number, axis: 'left' | 'right'): string;
    rightDomain?: [number, number];
    /** Default true. */
    zoomable?: boolean;
    className?: string;
    ariaLabel?: string;
}

export interface SparklineProps {
    points: Point[];
    color: string;
    band?: Band;
    /** Default 32. */
    height?: number;
    /** Default '100%'. */
    width?: number | '100%';
    // extras
    /** Glowing dot on the last value (default true). */
    showLast?: boolean;
    /** Fill under the line (default true). */
    area?: boolean;
    className?: string;
    ariaLabel?: string;
}

export type HypnogramPoint = { t: string; stage: Stage };

export interface SleepTimelineProps {
    hypnogram: HypnogramPoint[];
    heartRate?: Point[];
    hrv?: Point[];
    /** Local wall-clock bounds of the night ('YYYY-MM-DDTHH:MM:SS'). */
    start: string;
    end: string;
    onScrub?(t: string | null): void;
    // extras
    className?: string;
    /** Hide the stage totals legend (default shown). */
    showTotals?: boolean;
}

export type ScatterPoint = { x: number; y: number; t?: string; label?: string };

export interface ScatterPlotProps {
    points: ScatterPoint[];
    xLabel: string;
    yLabel: string;
    color?: string;
    trend?: 'linear' | 'none';
    onPointSelect?(p: ScatterPoint): void;
    // extras
    /** Default 260. */
    height?: number;
    formatX?(v: number): string;
    formatY?(v: number): string;
    className?: string;
    /** Show the Pearson "r · n" label in the corner (default true). Hide it when the page shows its own statistic. */
    showCoefficient?: boolean;
}

export type ComparisonItem = {
    label: string;
    value: number;
    low?: number;
    high?: number;
    color?: string;
    sublabel?: string;
};

export interface ComparisonBarsProps {
    items: ComparisonItem[];
    unit?: string;
    /** Centre the axis on zero (diverging bars for differences). */
    zero?: boolean;
    // extras
    decimals?: number;
    formatValue?(v: number): string;
    className?: string;
    /** Max value of the axis (default: from the data). */
    max?: number;
}
