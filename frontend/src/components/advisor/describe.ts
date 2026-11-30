/**
 * Plain-English labels for the advisor's tool steps ("Looked at HRV for the last 30 days") and
 * number formatting for its mini visuals. Pure functions: no React, no requests.
 */
import { differenceInCalendarDays, format } from 'date-fns';
import { parseDay } from '@/components/glow';

/** Catalog labels by metric id (from GET /api/metrics); optional, ids are prettified without it. */
export type MetricLabels = ReadonlyMap<string, string>;

/** Short, sentence-friendly names for the metrics the advisor uses most. */
const SHORT_NAMES: Record<string, string> = {
    'sleep.score': 'sleep score',
    'readiness.score': 'readiness',
    'activity.score': 'activity score',
    'night.average_hrv': 'HRV',
    'night.lowest_heart_rate': 'resting heart rate',
    'night.average_heart_rate': 'night heart rate',
    'night.total_sleep': 'total sleep',
    'night.deep_sleep': 'deep sleep',
    'night.rem_sleep': 'REM sleep',
    'night.light_sleep': 'light sleep',
    'night.awake_time': 'awake time',
    'night.time_in_bed': 'time in bed',
    'night.efficiency': 'sleep efficiency',
    'night.latency': 'time to fall asleep',
    'night.bedtime': 'bedtime',
    'night.wake_time': 'wake time',
    'night.average_breath': 'respiratory rate',
    'night.restless_periods': 'restlessness',
    'readiness.temperature_deviation': 'temperature',
    'activity.steps': 'steps',
    'activity.active_calories': 'active calories',
    'activity.total_calories': 'total calories',
    'stress.stress_high': 'stress',
};

/** "HRV (night average)" -> "HRV"; "Deep sleep (contributor)" -> "deep sleep" (sentence case). */
function sentenceName(label: string): string {
    const clean = label.replace(/\s*\([^)]*\)\s*/g, ' ').trim();
    const first = clean.split(/\s+/)[0] ?? '';
    // Keep acronyms (HRV, REM, SpO2) as they are.
    if (first.length > 1 && first === first.toUpperCase()) return clean;
    if (/^[A-Z][a-z]*[A-Z]/.test(first)) return clean;
    return clean.charAt(0).toLowerCase() + clean.slice(1);
}

export function metricName(id: string, labels?: MetricLabels): string {
    if (SHORT_NAMES[id]) return SHORT_NAMES[id];
    const label = labels?.get(id);
    if (label) return sentenceName(label);
    const tail = id.split('.').pop() ?? id;
    return tail.replace(/_/g, ' ');
}

/** ["a", "b", "c"] -> "a, b and c" */
export function joinWords(words: string[]): string {
    if (words.length <= 1) return words[0] ?? '';
    return `${words.slice(0, -1).join(', ')} and ${words[words.length - 1]}`;
}

function metricList(value: unknown, labels?: MetricLabels): string {
    const ids = Array.isArray(value) ? value.map(String) : typeof value === 'string' ? value.split(',') : [];
    const names = ids.map(id => metricName(id.trim(), labels)).filter(Boolean);
    if (names.length > 3) return `${joinWords(names.slice(0, 2))} and ${names.length - 2} more`;
    return joinWords(names) || 'your data';
}

// --- Dates --------------------------------------------------------------------------------

function sameYear(date: Date): boolean {
    return date.getFullYear() === new Date().getFullYear();
}

/** "Nov 29" (adds the year when it isn't this year). */
export function shortDate(day: string): string {
    const date = parseDay(day);
    if (!date) return day;
    return format(date, sameYear(date) ? 'MMM d' : 'MMM d, yyyy');
}

/** "today", "yesterday", "Sun, Nov 29", or "your latest day" for 'latest'. */
export function dayWord(day: unknown): string {
    if (typeof day !== 'string' || !day || day === 'latest') return 'your latest day';
    const date = parseDay(day);
    if (!date) return day;
    const diff = differenceInCalendarDays(new Date(), date);
    if (diff === 0) return 'today';
    if (diff === 1) return 'yesterday';
    return format(date, sameYear(date) ? 'EEE, MMM d' : 'EEE, MMM d, yyyy');
}

/** "Nov 24–30", "Oct 28 – Nov 3", "Dec 29, 2025 – Jan 4, 2026". */
export function rangeLabel(start: string, end: string): string {
    const a = parseDay(start);
    const b = parseDay(end);
    if (!a || !b) return `${start} – ${end}`;
    if (start === end) return shortDate(start);
    const years = a.getFullYear() !== b.getFullYear() || !sameYear(b);
    if (!years && a.getMonth() === b.getMonth()) return `${format(a, 'MMM d')}–${format(b, 'd')}`;
    if (!years) return `${format(a, 'MMM d')} – ${format(b, 'MMM d')}`;
    return `${format(a, 'MMM d, yyyy')} – ${format(b, 'MMM d, yyyy')}`;
}

/** "for the last 30 days", "for November", "from Oct 3 to Nov 2". */
export function rangePhrase(start: unknown, end: unknown, fallback: string): string {
    const s = typeof start === 'string' ? start : '';
    const e = typeof end === 'string' ? end : '';
    if (!s && !e) return fallback;
    if (!s || !e) return s ? `since ${shortDate(s)}` : `up to ${shortDate(e)}`;
    const a = parseDay(s);
    const b = parseDay(e);
    if (!a || !b) return `from ${s} to ${e}`;
    // A whole calendar month (or this month so far).
    if (a.getDate() === 1 && a.getMonth() === b.getMonth() && a.getFullYear() === b.getFullYear()) {
        const lastOfMonth = new Date(b.getFullYear(), b.getMonth() + 1, 0).getDate();
        const thisMonth = sameYear(b) && b.getMonth() === new Date().getMonth();
        if (b.getDate() === lastOfMonth || (thisMonth && e >= shiftedToday(-1))) {
            if (thisMonth) return 'this month';
            return `for ${format(a, sameYear(a) ? 'MMMM' : 'MMMM yyyy')}`;
        }
    }
    const span = differenceInCalendarDays(b, a) + 1;
    if (e >= shiftedToday(-2) && [7, 14, 28, 30, 31, 60, 90, 180, 365].includes(span)) {
        return span === 365 ? 'for the last year' : `for the last ${span} days`;
    }
    return `from ${shortDate(s)} to ${shortDate(e)}`;
}

function shiftedToday(delta: number): string {
    const now = new Date();
    now.setDate(now.getDate() + delta);
    return format(now, 'yyyy-MM-dd');
}

// --- Tool step labels ---------------------------------------------------------------------

export interface StepLabel {
    /** "Looked at HRV for the last 30 days" */
    done: string;
    /** "Looking at HRV for the last 30 days…" */
    running: string;
}

function pair(doneVerb: string, runningVerb: string, rest: string): StepLabel {
    return { done: `${doneVerb} ${rest}`.trim(), running: `${runningVerb} ${rest}…`.trim() };
}

/** Human label for one tool call, from its name and arguments. */
export function describeStep(name: string, args: Record<string, unknown>, labels?: MetricLabels): StepLabel {
    switch (name) {
        case 'get_metric_series': {
            const agg = args.agg === 'week' ? 'weekly ' : args.agg === 'month' ? 'monthly ' : '';
            const what = `${agg}${metricList(args.metric_ids, labels)}`;
            return pair('Looked at', 'Looking at', `${what} ${rangePhrase(args.start, args.end, 'for the last 30 days')}`);
        }
        case 'get_day':
            return pair('Checked', 'Checking', `your scores for ${dayWord(args.day)}`);
        case 'get_night': {
            const word = dayWord(args.day);
            // A night belongs to the morning you woke up.
            return word === 'today'
                ? pair('Looked at', 'Looking at', "last night's sleep")
                : pair('Looked at', 'Looking at', `the night ending ${word === 'your latest day' ? 'on your latest day' : word}`);
        }
        case 'get_baselines': {
            const which = args.metric_ids ? ` (${metricList(args.metric_ids, labels)})` : '';
            return pair('Compared', 'Comparing', `${dayWord(args.day)} with your usual${which}`);
        }
        case 'find_correlations': {
            const target = typeof args.target === 'string' ? metricName(args.target, labels) : 'that';
            const lag = Number(args.lag) === 1 ? ' the next day' : '';
            return pair('Looked for', 'Looking for', `what moves with your ${target}${lag}`);
        }
        case 'tag_impact':
            return pair('Measured', 'Measuring', `how your tags affect you${args.start || args.end ? ` ${rangePhrase(args.start, args.end, '')}` : ''}`);
        case 'compare_periods': {
            const a = typeof args.a_start === 'string' && typeof args.a_end === 'string' ? rangeLabel(args.a_start, args.a_end) : 'one period';
            const b = typeof args.b_start === 'string' && typeof args.b_end === 'string' ? rangeLabel(args.b_start, args.b_end) : 'another';
            return pair('Compared', 'Comparing', `${a} with ${b}`);
        }
        case 'find_anomalies':
            return pair('Scanned', 'Scanning', `${rangePhrase(args.start, args.end, 'the last 60 days').replace(/^for /, '')} for unusual days`);
        case 'weekly_summary':
            return args.week_end
                ? pair('Read', 'Reading', `the summary of the week ending ${dayWord(args.week_end)}`)
                : pair('Read', 'Reading', "this week's summary");
        case 'list_metrics':
            return pair('Checked', 'Checking', 'which metrics you have');
        case 'run_sql':
            return pair('Queried', 'Querying', 'your database directly');
        default:
            return pair('Used', 'Using', name.replace(/_/g, ' ') || 'a tool');
    }
}

// --- Values ---------------------------------------------------------------------------------

/** "7h 24m" for hours. */
export function formatHours(hours: number): string {
    const total = Math.round(Math.abs(hours) * 60);
    const h = Math.floor(total / 60);
    const m = total % 60;
    const sign = hours < 0 ? '−' : '';
    if (h === 0) return `${sign}${m}m`;
    return `${sign}${h}h ${String(m).padStart(2, '0')}m`;
}

/** Clock time for the time-of-day metrics (bedtime = hours after 18:00, wake = after midnight). */
export function formatClock(id: string, value: number): string {
    const base = id === 'night.bedtime' ? 18 : 0;
    const minutes = Math.round(((base + value) % 24) * 60);
    const h = Math.floor(minutes / 60) % 24;
    const m = minutes % 60;
    return `${String(h).padStart(2, '0')}:${String(m).padStart(2, '0')}`;
}

export function isClockMetric(id: string): boolean {
    return id === 'night.bedtime' || id === 'night.wake_time';
}

/** A plain number: up to `maxDecimals`, grouped thousands, true minus sign. */
export function formatNumber(value: number, maxDecimals = 2): string {
    const abs = Math.abs(value);
    const decimals = abs >= 100 ? 0 : abs >= 10 ? Math.min(1, maxDecimals) : maxDecimals;
    const text = new Intl.NumberFormat('en-US', { maximumFractionDigits: decimals }).format(abs);
    return value < 0 && text !== '0' ? `−${text}` : text;
}

/** A metric value in its unit ("52 ms", "7h 24m", "23:40", "8,432", "+0.21 °C"). */
export function formatMetricValue(value: number | null | undefined, unit: string, id = ''): string {
    if (value === null || value === undefined || !Number.isFinite(value)) return '–';
    if (isClockMetric(id)) return formatClock(id, value);
    if (unit === 'h') return formatHours(value);
    if (unit === 'min') return `${formatNumber(value, 0)} min`;
    if (unit === '%') return `${formatNumber(value, 1)}%`;
    if (unit === '°C') return `${value > 0 ? '+' : ''}${formatNumber(value, 2)} °C`;
    if (!unit) return formatNumber(value, 1);
    return `${formatNumber(value, 1)} ${unit}`;
}

/** Signed difference ("+2.4", "−0.3"). */
export function formatSigned(value: number, maxDecimals = 2, suffix = ''): string {
    const text = formatNumber(value, maxDecimals);
    return `${value > 0 ? '+' : ''}${text}${suffix}`;
}

// --- Colours --------------------------------------------------------------------------------

/** Chart colour for a metric id (Night glow tokens). */
export function metricColor(id: string, index = 0): string {
    if (id.includes('hrv')) return 'var(--g-hrv)';
    if (id.includes('heart_rate')) return 'var(--g-hr)';
    if (id.includes('temperature')) return 'var(--g-temp)';
    if (id.includes('breath')) return 'var(--g-breath)';
    if (id.includes('spo2')) return 'var(--g-spo2)';
    if (id.includes('steps')) return 'var(--g-steps)';
    if (id.startsWith('readiness.')) return 'var(--g-readiness)';
    if (id.startsWith('activity.')) return 'var(--g-activity)';
    if (id.startsWith('sleep.') || id.startsWith('night.')) return 'var(--g-sleep)';
    const palette = ['var(--g-accent)', 'var(--g-readiness)', 'var(--g-activity)', 'var(--g-hrv)'];
    return palette[index % palette.length];
}

