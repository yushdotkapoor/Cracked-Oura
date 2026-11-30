/* Helpers that turn the dashboard's widget data (rows keyed by data path) into chart-kit input. */
import type { Point, Stage } from '@/components/charts';
import { toNumber } from '@/lib/data-processing';

/** The colour every widget got by default before Night glow; widgets still carrying it get a token colour instead. */
export const LEGACY_DEFAULT_COLOR = '#8ab4f8';

/** Night glow colour for a data path, by metric family. */
export function familyColor(key: string): string {
    const k = key.toLowerCase();
    if (k.includes('hrv')) return 'var(--g-hrv)';
    if (k.includes('hr_data') || k.includes('heart_rate') || k.includes('lowest_heart') || k.includes('resting_heart')) return 'var(--g-hr)';
    if (k.includes('temperature')) return 'var(--g-temp)';
    if (k.includes('breath')) return 'var(--g-breath)';
    if (k.includes('spo2')) return 'var(--g-spo2)';
    if (k.includes('steps')) return 'var(--g-steps)';
    if (k.startsWith('readiness') || k.startsWith('resilience')) return 'var(--g-readiness)';
    if (k.startsWith('activity') || k.startsWith('workout')) return 'var(--g-activity)';
    return 'var(--g-sleep)';
}

/** The widget's configured colour, or a family colour when it is unset or the legacy default. */
export function widgetColor(color: string | undefined, key: string): string {
    if (!color || color.trim().toLowerCase() === LEGACY_DEFAULT_COLOR) return familyColor(key);
    return color;
}

/** Extra colours for the 2nd, 3rd... series of a multi-series widget. */
export const SERIES_PALETTE = [
    'var(--g-hr)',
    'var(--g-readiness)',
    'var(--g-activity)',
    'var(--g-hrv)',
    'var(--g-breath)',
    'var(--g-temp)',
    'var(--g-spo2)',
    'var(--g-activity-2)',
];

/** Friendly names, units and precision for common Oura fields (by the last path segment). */
const KNOWN_FIELDS: Record<string, { label: string; unit?: string; decimals?: number }> = {
    hr_data: { label: 'Heart rate', unit: 'bpm', decimals: 0 },
    hrv_data: { label: 'HRV', unit: 'ms', decimals: 0 },
    heart_rate: { label: 'Heart rate', unit: 'bpm', decimals: 0 },
    bpm: { label: 'Heart rate', unit: 'bpm', decimals: 0 },
    average_hrv: { label: 'Average HRV', unit: 'ms', decimals: 0 },
    average_heart_rate: { label: 'Average heart rate', unit: 'bpm', decimals: 0 },
    lowest_heart_rate: { label: 'Lowest heart rate', unit: 'bpm', decimals: 0 },
    average_breath: { label: 'Breathing rate', unit: '/min', decimals: 1 },
    average_spo2: { label: 'SpO₂', unit: '%', decimals: 1 },
    temperature_deviation: { label: 'Temperature deviation', unit: '°C', decimals: 2 },
    steps: { label: 'Steps', decimals: 0 },
    score: { label: 'Score', decimals: 0 },
    vascular_age: { label: 'Vascular age', unit: 'y', decimals: 0 },
    sleep_recovery: { label: 'Sleep recovery', decimals: 0 },
    daytime_recovery: { label: 'Daytime recovery', decimals: 0 },
    stress: { label: 'Stress', decimals: 0 },
    active_calories: { label: 'Active calories', unit: 'kcal', decimals: 0 },
    efficiency: { label: 'Efficiency', unit: '%', decimals: 0 },
};

function fieldOf(key: string): string {
    return key.split('.').pop()?.toLowerCase() ?? '';
}

/** 'sleep_session.average_hrv' -> 'Average HRV'; unknown fields: 'some_field' -> 'Some field'. */
export function labelForKey(key: string, fallback = ''): string {
    const known = KNOWN_FIELDS[fieldOf(key)];
    if (known) {
        // A bare 'score' reads better with its domain: 'Sleep score'.
        if (fieldOf(key) === 'score') {
            const domain = key.split('.')[0]?.replace(/_/g, ' ');
            return domain ? `${domain.charAt(0).toUpperCase()}${domain.slice(1)} score` : known.label;
        }
        return known.label;
    }
    const last = key.split('.').pop()?.replace(/_/g, ' ').trim();
    if (!last) return fallback;
    return prettyLabel(last);
}

/** 'rem sleep' -> 'REM sleep', 'hrv balance' -> 'HRV balance', first letter capitalised. */
export function prettyLabel(text: string): string {
    const t = text.replace(/_/g, ' ').trim()
        .replace(/\brem\b/gi, 'REM')
        .replace(/\bhrv\b/gi, 'HRV')
        .replace(/\bspo2\b/gi, 'SpO₂');
    return t.charAt(0).toUpperCase() + t.slice(1);
}

export function unitForKey(key: string): string | undefined {
    return KNOWN_FIELDS[fieldOf(key)]?.unit;
}

export function decimalsForKey(key: string): number | undefined {
    return KNOWN_FIELDS[fieldOf(key)]?.decimals;
}

/** Paths whose values are durations in seconds (Oura sleep fields). */
export function isSecondsKey(key: string): boolean {
    const k = key.toLowerCase();
    return k.includes('duration') || k.includes('time_in_bed') || k.endsWith('latency') || k.includes('awake_time');
}

export function formatSeconds(v: number): string {
    const total = Math.round(v / 60);
    const h = Math.floor(total / 60);
    const m = total % 60;
    return h > 0 ? `${h}h ${m}m` : `${m}m`;
}

export function isHypnogramKey(key: string): boolean {
    const k = key.toLowerCase();
    return k.includes('sleep_phase') || k.includes('hypnogram');
}

/** Oura hypnogram codes: 1 deep, 2 light, 3 REM, 4 awake. */
export function stageFromCode(v: unknown): Stage | null {
    const n = toNumber(v);
    if (n === 1) return 'deep';
    if (n === 2) return 'light';
    if (n === 3) return 'rem';
    if (n === 4) return 'awake';
    return null;
}

export function isDateLike(v: unknown): boolean {
    return typeof v === 'string' && /^\d{4}-\d{2}-\d{2}/.test(v);
}

/** Rows -> points for one key (the first key falls back to the row's `value`). */
export function pointsFor(rows: ReadonlyArray<Record<string, unknown>>, key: string, primary: boolean): Point[] {
    const out: Point[] = [];
    for (const row of rows) {
        const t = row.date;
        if (typeof t !== 'string') continue;
        const raw = row[key] !== undefined ? row[key] : primary ? row.value : undefined;
        out.push({ t, v: toNumber(raw) });
    }
    return out;
}
