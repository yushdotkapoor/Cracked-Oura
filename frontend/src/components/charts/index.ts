/*
 * Night glow chart kit. SVG + d3-scale/d3-shape, gestures via @use-gesture/react, motion via
 * motion/react. Colours: pass CSS colours (ideally var(--g-*) tokens) per series.
 */
import './charts.css';

export { TimeSeriesChart } from './TimeSeriesChart';
export { Sparkline } from './Sparkline';
export { SleepTimeline } from './SleepTimeline';
export { ScatterPlot } from './ScatterPlot';
export { ComparisonBars } from './ComparisonBars';
export { STAGE_COLOR, STAGE_LABEL } from './internal/stages';
export { parseT as parseChartTime, toDayString, toDateTimeString } from './internal/time';
export type {
    Point,
    Series,
    Band,
    Marker,
    TimeRange,
    Stage,
    XType,
    TimeSeriesChartProps,
    SparklineProps,
    SleepTimelineProps,
    HypnogramPoint,
    ScatterPlotProps,
    ScatterPoint,
    ComparisonBarsProps,
    ComparisonItem,
} from './types';
