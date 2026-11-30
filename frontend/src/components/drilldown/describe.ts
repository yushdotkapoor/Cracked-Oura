/** Plain-English sentences about a value against the personal baseline ("usual range"). */
import type { MetricInfo } from '@/lib/data-api';
import type { BaselineMetric } from '@/lib/insights-api';
import { formatDiffMagnitude, formatMetricText, formatRange } from './format';
import { directionWord, increasePhrase } from './metrics';

export type VsUsual = 'well-above' | 'above' | 'within' | 'below' | 'well-below' | 'unknown';

/** Where the value sits: "well" = |z| >= 1.5 (the engine's status), otherwise vs the 25th-75th percentile. */
export function vsUsual(b: Pick<BaselineMetric, 'value' | 'low' | 'high' | 'status'> | null | undefined): VsUsual {
    if (!b || b.value == null || b.status === 'unknown' || b.low == null || b.high == null) return 'unknown';
    if (b.status === 'above') return 'well-above';
    if (b.status === 'below') return 'well-below';
    if (b.value > b.high) return 'above';
    if (b.value < b.low) return 'below';
    return 'within';
}

function words(info: Pick<MetricInfo, 'kind'>) {
    if (info.kind === 'time_of_day') return { up: 'later than', down: 'earlier than' };
    if (info.kind === 'duration') return { up: 'longer than', down: 'shorter than' };
    return { up: 'above', down: 'below' };
}

/**
 * "67 ms is well above your usual range (49–59 ms): a good sign."
 * "Right in your usual range (49–59 ms)."
 */
export function describeVsUsual(info: MetricInfo, b: BaselineMetric | null | undefined): string {
    if (!b || b.value == null) return 'No value recorded for this day.';
    const where = vsUsual(b);
    if (where === 'unknown') {
        return `Not enough history yet for a usual range: it needs at least 7 of the previous ${28} days.`;
    }
    const value = formatMetricText(info, b.value);
    const range = formatRange(info, b.low, b.high);
    const w = words(info);
    const tail = b.good === true ? ': a good sign.' : b.good === false ? ': worth keeping an eye on.' : '.';
    switch (where) {
        case 'within':
            return `${value} is right in your usual range (${range}).`;
        case 'above':
            return `${value} is a little ${w.up} your usual range (${range}).`;
        case 'below':
            return `${value} is a little ${w.down} your usual range (${range}).`;
        case 'well-above':
            return `${value} is well ${w.up} your usual range (${range})${tail}`;
        case 'well-below':
            return `${value} is well ${w.down} your usual range (${range})${tail}`;
    }
}

/** "8 ms above your usual 55 ms" / "the same as your usual". */
export function diffFromUsual(info: MetricInfo, value: number | null, baseline: number | null): string | null {
    if (value == null || baseline == null) return null;
    const diff = value - baseline;
    const magnitude = formatDiffMagnitude(info, diff);
    const usual = formatMetricText(info, baseline);
    if (/^0(\.0+)?\D*$|^0m$/.test(magnitude)) return `the same as your usual ${usual}`;
    const w = words(info);
    return `${magnitude} ${diff > 0 ? w.up : w.down} your usual ${usual}`;
}

/** "Higher on days with more steps" / "Lower the day after a later bedtime". */
export function linkSentence(target: Pick<MetricInfo, 'kind'>, other: Pick<MetricInfo, 'id' | 'label' | 'kind'> & Partial<Pick<MetricInfo, 'description'>>, rho: number, lag: 0 | 1): string {
    const when = lag === 1 ? 'the day after' : 'on days with';
    return `${directionWord(target, rho > 0)} ${when} ${increasePhrase(other)}`;
}
