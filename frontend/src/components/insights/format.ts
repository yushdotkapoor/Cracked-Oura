/**
 * Formatting and plain-English helpers shared by the Insights and Compare pages.
 * Values arrive in display units (see MetricInfo.unit): durations in hours ("h") or minutes
 * ("min"), `night.bedtime` as hours after 18:00 and `night.wake_time` as hours after midnight.
 */
import { differenceInCalendarDays, format } from 'date-fns';
import { parseDay } from '@/components/glow';
import type { MetricCategory, MetricInfo, MetricKind } from '@/lib/data-api';

/** What the helpers need to know about a metric (the catalog entry, or a best guess without it). */
export interface MetricMeta {
    id: string;
    label: string;
    unit: string;
    decimals: number;
    kind: MetricKind;
    higherIsBetter: boolean | null;
    category: MetricCategory | null;
}

/** Key metrics (the insights engine's defaults), in display order. */
export const KEY_METRICS = [
    'sleep.score',
    'readiness.score',
    'activity.score',
    'night.average_hrv',
    'night.lowest_heart_rate',
    'night.total_sleep',
    'night.deep_sleep',
    'night.rem_sleep',
    'night.efficiency',
    'night.latency',
    'readiness.temperature_deviation',
    'night.average_breath',
    'activity.steps',
] as const;

export const CATEGORY_LABEL: Record<MetricCategory, string> = {
    sleep: 'Sleep',
    readiness: 'Readiness',
    activity: 'Activity',
    night: 'Night',
    body: 'Body',
    stress: 'Stress & resilience',
};

const CLOCK_METRICS = new Set(['night.bedtime', 'night.wake_time']);

/** Catalog entry -> meta; falls back to a guess from the id and unit. */
export function metaFor(
    id: string,
    catalog?: Map<string, MetricInfo> | null,
    fallback?: { label?: string; unit?: string },
): MetricMeta {
    const info = catalog?.get(id);
    if (info) {
        return {
            id,
            label: info.label,
            unit: info.unit,
            decimals: info.decimals,
            kind: info.kind,
            higherIsBetter: info.higher_is_better,
            category: info.category,
        };
    }
    const unit = fallback?.unit ?? '';
    const prefix = id.split('.')[0] as MetricCategory;
    return {
        id,
        label: fallback?.label ?? id,
        unit,
        decimals: unit === 'h' ? 2 : unit === '°C' ? 2 : 0,
        kind: CLOCK_METRICS.has(id) ? 'time_of_day' : unit === 'h' || unit === 'min' ? 'duration' : id.endsWith('.score') ? 'score' : 'number',
        higherIsBetter: null,
        category: (['sleep', 'readiness', 'activity', 'night', 'body', 'stress'] as const).includes(prefix) ? prefix : null,
    };
}

// --- Numbers ---------------------------------------------------------------------------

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

export const MINUS = '−';

export function formatNumber(v: number, decimals = 0): string {
    if (!Number.isFinite(v)) return '–';
    const out = nf(decimals).format(v);
    if (/^-0(\.0+)?$/.test(out)) return out.slice(1);
    return out.replace('-', MINUS);
}

export function formatSigned(v: number, decimals = 0): string {
    if (!Number.isFinite(v)) return '–';
    const body = nf(decimals).format(Math.abs(v));
    if (Number(body.replace(/,/g, '')) === 0) return body;
    return `${v > 0 ? '+' : MINUS}${body}`;
}

/** 444 -> "7h 24m", 45 -> "45m", 120 -> "2h". */
export function formatMinutesHM(minutes: number): string {
    const total = Math.round(Math.abs(minutes));
    const h = Math.floor(total / 60);
    const m = total % 60;
    const sign = minutes < 0 && total > 0 ? MINUS : '';
    if (h === 0) return `${sign}${m}m`;
    return m ? `${sign}${h}h ${m}m` : `${sign}${h}h`;
}

const clockFormat = new Intl.DateTimeFormat(undefined, { hour: 'numeric', minute: '2-digit' });

/** Clock time for the clock metrics (bedtime = hours after 18:00, wake time = hours after midnight). */
export function formatClock(hours: number, id: string): string {
    const base = id === 'night.bedtime' ? 18 : 0;
    let minutes = Math.round((base + hours) * 60) % (24 * 60);
    if (minutes < 0) minutes += 24 * 60;
    const date = new Date(2000, 0, 1, Math.floor(minutes / 60), minutes % 60);
    return clockFormat.format(date);
}

/** A metric value with its unit, e.g. "7h 24m", "52 ms", "94%", "+0.31 °C", "11:05 PM", "9,025". */
export function formatValue(v: number | null | undefined, meta: MetricMeta, opts: { decimals?: number } = {}): string {
    if (v == null || !Number.isFinite(v)) return '–';
    const dec = opts.decimals ?? meta.decimals;
    if (meta.kind === 'time_of_day') return formatClock(v, meta.id);
    switch (meta.unit) {
        case 'h':
            return formatMinutesHM(v * 60);
        case 'min':
            return Math.abs(v) >= 60 ? formatMinutesHM(v) : `${formatNumber(v, Math.abs(v) < 10 && dec > 0 ? 1 : 0)} min`;
        case '%':
            return `${formatNumber(v, dec)}%`;
        case '°C':
            return `${formatSigned(v, dec)} °C`;
        case '':
            return formatNumber(v, dec);
        default:
            return `${formatNumber(v, dec)} ${meta.unit}`;
    }
}

/** Compact value for chart ticks (no units except for durations / clock times). */
export function formatTick(v: number, meta: MetricMeta): string {
    if (meta.kind === 'time_of_day') return formatClock(v, meta.id);
    if (meta.unit === 'h') return `${formatNumber(v, Number.isInteger(v) ? 0 : 1)}h`;
    if (Math.abs(v) >= 10_000) return `${formatNumber(v / 1000, 0)}k`;
    if (Math.abs(v) >= 1000) return `${formatNumber(v / 1000, 1)}k`;
    return formatNumber(v, Number.isInteger(v) ? 0 : 1);
}

/** A difference split for <DeltaChip value suffix decimals/>. */
export interface DiffParts {
    value: number;
    suffix: string;
    decimals: number;
}

export function diffParts(d: number, meta: MetricMeta): DiffParts {
    const p = rawDiffParts(d, meta);
    // Round once here so every place showing this difference (chips, sentences) agrees.
    const f = 10 ** p.decimals;
    return { ...p, value: Math.round(p.value * f) / f };
}

function rawDiffParts(d: number, meta: MetricMeta): DiffParts {
    const small = Math.abs(d) < 10;
    if (meta.kind === 'time_of_day' || meta.unit === 'h') return { value: d * 60, suffix: ' min', decimals: 0 };
    if (meta.unit === 'min') return { value: d, suffix: ' min', decimals: small ? 1 : 0 };
    if (meta.unit === '°C') return { value: d, suffix: ' °C', decimals: 2 };
    if (meta.unit === '%' || meta.kind === 'score') return { value: d, suffix: ' pts', decimals: small ? 1 : 0 };
    if (meta.unit === '') return { value: d, suffix: '', decimals: Math.abs(d) >= 20 ? 0 : Math.min(1, Math.max(meta.decimals, small ? 1 : 0)) };
    return { value: d, suffix: ` ${meta.unit}`, decimals: Math.abs(d) >= 20 ? 0 : 1 };
}

/** Signed difference text, e.g. "−12.6 ms", "+9 min", "−1h 05m" for long durations. */
export function formatDiff(d: number | null | undefined, meta: MetricMeta): string {
    if (d == null || !Number.isFinite(d)) return '–';
    const p = diffParts(d, meta);
    if (p.suffix === ' min' && Math.abs(p.value) >= 90) {
        return `${p.value > 0 ? '+' : MINUS}${formatMinutesHM(Math.abs(p.value))}`;
    }
    return `${formatSigned(p.value, p.decimals)}${p.suffix}`;
}

/** Unsigned magnitude of a difference, e.g. "12.6 ms", "14 pts", "25 min". */
export function formatMagnitude(d: number, meta: MetricMeta): string {
    return formatDiff(Math.abs(d), meta).replace(/^\+/, '');
}

const COUNT_RE = /steps|calories/i;

export function directionWord(d: number, meta: MetricMeta): string {
    if (meta.kind === 'time_of_day') return d >= 0 ? 'later' : 'earlier';
    if (meta.kind === 'duration') return d >= 0 ? 'longer' : 'shorter';
    if (COUNT_RE.test(meta.label)) return d >= 0 ? 'more' : 'fewer';
    return d >= 0 ? 'higher' : 'lower';
}

/** Comparative for "more of" a metric without the noun: "later", "more", "higher" (or the opposite). */
export function quantityWord(meta: MetricMeta, up: boolean): string {
    if (meta.kind === 'time_of_day') return up ? 'later' : 'earlier';
    if (meta.kind === 'duration' || COUNT_RE.test(meta.label)) return up ? 'more' : 'less';
    return up ? 'higher' : 'lower';
}

/** Plural-looking labels ("Steps", "Total calories") take "are". */
export function isPlural(meta: MetricMeta): boolean {
    return COUNT_RE.test(meta.label);
}

/** true = better, false = worse, null = no direction is better. */
export function goodFor(d: number | null | undefined, meta: MetricMeta): boolean | null {
    if (d == null || !Number.isFinite(d) || d === 0 || meta.higherIsBetter == null) return null;
    return d > 0 === meta.higherIsBetter;
}

/** Colour of a good/bad/neutral value. */
export function toneColor(good: boolean | null | undefined): string {
    return good == null ? 'var(--g-text-muted)' : good ? 'var(--g-good)' : 'var(--g-bad)';
}

// --- Labels ----------------------------------------------------------------------------

/** "HRV (night average)" -> "HRV"; "Deep sleep (contributor)" -> "Deep sleep contributor". */
export function shortLabel(label: string): string {
    return label
        .replace(/\s*\(contributor\)\s*$/i, ' contributor')
        .replace(/\s*\([^)]*\)\s*$/, '')
        .trim();
}

/** Lower-cases the first letter unless it starts an acronym ("HRV", "REM sleep"). */
export function lowerFirst(text: string): string {
    if (text.length > 1 && text[1] === text[1].toUpperCase() && /[A-Z]/.test(text[1])) return text;
    return text.charAt(0).toLowerCase() + text.slice(1);
}

/** Lower-case short label for use inside a sentence. */
export function inSentence(label: string): string {
    return lowerFirst(shortLabel(label));
}

/** Words for "more of X": "more steps", "a later bedtime", "a higher HRV". */
export function moreOf(meta: MetricMeta): string {
    const name = inSentence(meta.label);
    if (meta.kind === 'time_of_day') return `a later ${name}`;
    if (meta.kind === 'duration' || COUNT_RE.test(meta.label)) return `more ${name}`;
    return `a higher ${name}`;
}

// --- Days ------------------------------------------------------------------------------

function sameYearAsNow(date: Date): boolean {
    return date.getFullYear() === new Date().getFullYear();
}

/** "Wed, Nov 25" (with the year when it isn't this year). */
export function formatDay(day: string, opts: { weekday?: boolean } = {}): string {
    const date = parseDay(day);
    if (!date) return day;
    const base = opts.weekday === false ? 'MMM d' : 'EEE, MMM d';
    return format(date, sameYearAsNow(date) ? base : `${base}, yyyy`);
}

/** "Nov 24 – 30", "Oct 28 – Nov 3", "Dec 29, 2025 – Jan 4, 2026". */
export function formatDayRange(start: string, end: string): string {
    const a = parseDay(start);
    const b = parseDay(end);
    if (!a || !b) return `${start} – ${end}`;
    if (start === end) return formatDay(start, { weekday: false });
    const yearA = a.getFullYear();
    const yearB = b.getFullYear();
    if (yearA !== yearB) return `${format(a, 'MMM d, yyyy')} – ${format(b, 'MMM d, yyyy')}`;
    const suffix = sameYearAsNow(b) ? '' : `, ${yearB}`;
    if (a.getMonth() === b.getMonth()) return `${format(a, 'MMM d')} – ${format(b, 'd')}${suffix}`;
    return `${format(a, 'MMM d')} – ${format(b, 'MMM d')}${suffix}`;
}

export function daysBetween(start: string, end: string): number {
    const a = parseDay(start);
    const b = parseDay(end);
    return a && b ? differenceInCalendarDays(b, a) : 0;
}

// --- Colours ---------------------------------------------------------------------------

/** A palette colour per metric (by signal, then by category). */
export function metricColor(id: string, category?: MetricCategory | null): string {
    if (id.includes('hrv')) return 'var(--g-hrv)';
    if (id.includes('heart_rate')) return 'var(--g-hr)';
    if (id.includes('temperature')) return 'var(--g-temp)';
    if (id.includes('breath')) return 'var(--g-breath)';
    if (id.includes('spo2')) return 'var(--g-spo2)';
    if (id === 'activity.steps') return 'var(--g-steps)';
    const cat = category ?? (id.split('.')[0] as MetricCategory);
    switch (cat) {
        case 'sleep':
            return 'var(--g-sleep)';
        case 'readiness':
            return 'var(--g-readiness)';
        case 'activity':
            return 'var(--g-activity)';
        case 'night':
            return 'var(--g-sleep-2)';
        case 'stress':
            return 'var(--g-activity-2)';
        case 'body':
            return 'var(--g-spo2)';
        default:
            return 'var(--g-accent)';
    }
}

// --- Statistics in words -----------------------------------------------------------------

/** Cohen's conventional thresholds for a standardised difference. */
export function effectSizeWord(g: number | null | undefined): string {
    if (g == null || !Number.isFinite(g)) return 'unknown';
    const a = Math.abs(g);
    if (a < 0.2) return 'negligible';
    if (a < 0.5) return 'small';
    if (a < 0.8) return 'medium';
    return 'large';
}

export function strengthWord(strength: string): string {
    switch (strength) {
        case 'strong':
            return 'Strong';
        case 'moderate':
            return 'Moderate';
        case 'weak':
            return 'Weak';
        default:
            return 'Very weak';
    }
}

export function formatP(p: number | null | undefined): string {
    if (p == null || !Number.isFinite(p)) return '–';
    if (p < 0.001) return '< 0.001';
    return formatNumber(p, p < 0.01 ? 3 : 2);
}
