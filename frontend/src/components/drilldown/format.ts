/**
 * Display formatting for catalog metrics (values arrive in display units, see MetricInfo.unit):
 * durations as "7h 24m", bedtime / wake time as clock times, temperature signed, etc.
 */
import type { MetricInfo } from '@/lib/data-api';

export type MetricLike = Pick<MetricInfo, 'id' | 'unit' | 'kind' | 'decimals'> & Partial<Pick<MetricInfo, 'label' | 'higher_is_better'>>;

const MINUS = '−';

const nfCache = new Map<number, Intl.NumberFormat>();
function nf(decimals: number): Intl.NumberFormat {
    const d = Math.max(0, Math.min(4, decimals));
    let f = nfCache.get(d);
    if (!f) {
        f = new Intl.NumberFormat('en-US', { minimumFractionDigits: d, maximumFractionDigits: d });
        nfCache.set(d, f);
    }
    return f;
}

export function formatNumber(v: number, decimals = 0): string {
    if (!Number.isFinite(v)) return '–';
    const out = nf(decimals).format(v);
    return out === '-0' || /^-0[.,]0+$/.test(out) ? out.slice(1) : out.replace('-', MINUS);
}

export function formatSigned(v: number, decimals = 0): string {
    const magnitude = formatNumber(Math.abs(v), decimals);
    if (magnitude === formatNumber(0, decimals)) return magnitude;
    return `${v > 0 ? '+' : MINUS}${magnitude}`;
}

/** "7h 24m", "45m", "0m" from minutes. */
export function formatHM(minutes: number): string {
    if (!Number.isFinite(minutes)) return '–';
    const total = Math.round(Math.abs(minutes));
    const h = Math.floor(total / 60);
    const m = total % 60;
    const sign = minutes < 0 && total > 0 ? MINUS : '';
    if (h === 0) return `${sign}${m}m`;
    return m ? `${sign}${h}h ${m}m` : `${sign}${h}h`;
}

export const formatHours = (hours: number) => formatHM(hours * 60);
export const formatSeconds = (seconds: number) => formatHM(seconds / 60);

/** "23:05" for hours after midnight (wraps past 24 and below 0). */
export function formatClock(hoursAfterMidnight: number): string {
    if (!Number.isFinite(hoursAfterMidnight)) return '–';
    const totalMin = Math.round(hoursAfterMidnight * 60);
    const wrapped = ((totalMin % 1440) + 1440) % 1440;
    const h = Math.floor(wrapped / 60);
    const m = wrapped % 60;
    return `${h < 10 ? '0' : ''}${h}:${m < 10 ? '0' : ''}${m}`;
}

/** "23:05" from a local wall-clock 'YYYY-MM-DDTHH:MM:SS' (no time-zone conversion). */
export function clockFromLocal(t: string | null | undefined): string {
    const m = t ? /T(\d{2}):(\d{2})/.exec(t) : null;
    return m ? `${m[1]}:${m[2]}` : '–';
}

/** Hours since 18:00 (bedtime) or since midnight (wake time) -> hours after midnight. */
export function clockHours(info: Pick<MetricInfo, 'id'>, v: number): number {
    return isBedtime(info.id) ? 18 + v : v;
}

export function isBedtime(id: string): boolean {
    return id === 'night.bedtime' || id.endsWith('.bedtime');
}

/** Temperature deviations cross zero and are shown signed, including the raw `body.skin_temp_deviation`. */
export function isTemperature(id: string): boolean {
    return id.includes('temperature_deviation') || id.includes('skin_temp_deviation');
}

const RESILIENCE = ['Limited', 'Adequate', 'Solid', 'Strong', 'Exceptional'];

export interface Formatted {
    /** The number part ("7h 24m", "52", "23:05"). */
    value: string;
    /** Unit shown after it ("ms"), or ''. */
    unit: string;
}

/** A metric value split into value + unit for tiles (e.g. {value: "52", unit: "ms"}). */
export function formatMetric(info: MetricLike, v: number | null | undefined): Formatted {
    if (v == null || !Number.isFinite(v)) return { value: '–', unit: '' };
    if (info.kind === 'time_of_day') return { value: formatClock(clockHours(info, v)), unit: '' };
    if (info.kind === 'duration') {
        if (info.unit === 'h') return { value: formatHours(v), unit: '' };
        if (info.unit === 'min') return v >= 60 ? { value: formatHM(v), unit: '' } : { value: formatNumber(v, 0), unit: 'min' };
        if (info.unit === 's') return { value: formatSeconds(v), unit: '' };
    }
    if (info.kind === 'ordinal' && info.id === 'stress.resilience_level') {
        const level = RESILIENCE[Math.round(v) - 1];
        if (level) return { value: level, unit: '' };
    }
    if (isTemperature(info.id)) return { value: formatSigned(v, Math.min(2, info.decimals || 2)), unit: info.unit || '°C' };
    if (info.kind === 'score') return { value: formatNumber(v, 0), unit: '' };
    return { value: formatNumber(v, info.decimals ?? 0), unit: info.unit ?? '' };
}

/** The value with its unit as one string ("52 ms", "96%", "7h 24m", "+0.22°C"). */
export function formatMetricText(info: MetricLike, v: number | null | undefined): string {
    const f = formatMetric(info, v);
    if (!f.unit || f.value === '–') return f.value;
    if (f.unit === '%' || f.unit.startsWith('°') || f.unit.startsWith('/')) return `${f.value}${f.unit}`;
    return `${f.value} ${f.unit}`;
}

/** "49–59 ms" / "22:51–23:40" / "7h 0m–7h 46m". */
export function formatRange(info: MetricLike, low: number | null | undefined, high: number | null | undefined): string {
    if (low == null || high == null || !Number.isFinite(low) || !Number.isFinite(high)) return '–';
    const a = formatMetric(info, low);
    const b = formatMetric(info, high);
    const unit = b.unit;
    const joined = `${a.value}–${b.value}`;
    if (!unit) return joined;
    if (unit === '%' || unit.startsWith('°') || unit.startsWith('/')) return `${joined}${unit}`;
    return `${joined} ${unit}`;
}

export interface DiffParts {
    /** Signed change in the unit of `suffix`. */
    value: number;
    suffix: string;
    decimals: number;
}

/** A difference (value - reference) in natural units for a DeltaChip: "+52m", "−3 bpm", "+0.26°C". */
export function diffParts(info: MetricLike, diff: number): DiffParts {
    if (info.kind === 'time_of_day') return { value: diff * 60, suffix: ' min', decimals: 0 };
    if (info.kind === 'duration' && info.unit === 'h') return { value: diff * 60, suffix: 'm', decimals: 0 };
    if (info.kind === 'duration' && info.unit === 'min') return { value: diff, suffix: ' min', decimals: 0 };
    if (isTemperature(info.id)) return { value: diff, suffix: '°C', decimals: 2 };
    if (info.kind === 'score' || !info.unit) return { value: diff, suffix: '', decimals: 0 };
    if (info.unit === '%') return { value: diff, suffix: '%', decimals: Math.min(1, info.decimals ?? 0) };
    if (info.unit.startsWith('/')) return { value: diff, suffix: info.unit, decimals: Math.min(1, info.decimals ?? 0) };
    return { value: diff, suffix: ` ${info.unit}`, decimals: Math.min(1, info.decimals ?? 0) };
}

/** The difference as text: "52 min", "3 bpm", "0.26°C" (no sign). */
export function formatDiffMagnitude(info: MetricLike, diff: number): string {
    const p = diffParts(info, diff);
    if (p.suffix === 'm') return formatHM(Math.abs(p.value));
    return `${formatNumber(Math.abs(p.value), p.decimals)}${p.suffix}`;
}

/** A value for a chart axis tick. */
export function formatTickFor(info: MetricLike, v: number): string {
    if (info.kind === 'time_of_day') return formatClock(clockHours(info, v));
    if (info.kind === 'duration' && info.unit === 'h') {
        const m = Math.round(v * 60);
        return m % 60 === 0 ? `${m / 60}h` : formatHM(m);
    }
    if (isTemperature(info.id)) return formatSigned(v, 1);
    if (Math.abs(v) >= 10_000) return `${formatNumber(v / 1000, 0)}k`;
    if (Math.abs(v) >= 1000) return `${formatNumber(v / 1000, 1)}k`;
    return formatNumber(v, Number.isInteger(v) ? 0 : Math.min(2, Math.max(1, info.decimals ?? 1)));
}
