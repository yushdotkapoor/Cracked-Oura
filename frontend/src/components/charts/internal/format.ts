/* Number formatting shared by the chart kit. */

const nfCache = new Map<number, Intl.NumberFormat>();

function nf(decimals: number): Intl.NumberFormat {
    let f = nfCache.get(decimals);
    if (!f) {
        f = new Intl.NumberFormat('en-US', { minimumFractionDigits: decimals, maximumFractionDigits: decimals });
        nfCache.set(decimals, f);
    }
    return f;
}

export function formatNumber(v: number, decimals: number): string {
    if (!Number.isFinite(v)) return '–';
    const out = nf(Math.max(0, Math.min(6, decimals))).format(v);
    return out === '-0' ? '0' : out;
}

/** Decimals that suit a series: 0 for integer data, else by magnitude. */
export function autoDecimals(values: ArrayLike<number>): number {
    let allInt = true;
    let maxAbs = 0;
    for (let i = 0; i < values.length; i++) {
        const v = values[i];
        if (!Number.isFinite(v)) continue;
        if (allInt && Math.abs(v - Math.round(v)) > 1e-9) allInt = false;
        const a = Math.abs(v);
        if (a > maxAbs) maxAbs = a;
    }
    if (allInt) return 0;
    if (maxAbs >= 100) return 0;
    if (maxAbs >= 10) return 1;
    return 2;
}

export function withUnit(text: string, unit?: string): string {
    if (!unit) return text;
    if (unit === '%' || unit.startsWith('°')) return text + unit;
    return `${text} ${unit}`;
}

/** Signed text, e.g. '+1.2' / '−0.4' (real minus sign). */
export function formatSigned(v: number, decimals: number): string {
    const s = formatNumber(Math.abs(v), decimals);
    if (s === formatNumber(0, decimals)) return s;
    return (v > 0 ? '+' : '−') + s;
}

/** Axis tick formatter for evenly spaced ticks: decimals from the step, compact thousands. */
export function makeTickFormat(ticks: number[]): (v: number) => string {
    const step = ticks.length > 1 ? Math.abs(ticks[1] - ticks[0]) : Math.abs(ticks[0] || 1);
    const maxAbs = ticks.reduce((m, t) => Math.max(m, Math.abs(t)), 0);
    if (maxAbs >= 10_000) {
        const unit = maxAbs >= 1_000_000 ? 1_000_000 : 1_000;
        const suffix = unit === 1_000_000 ? 'M' : 'k';
        const dec = Math.max(0, Math.min(2, -Math.floor(Math.log10(step / unit) + 1e-9)));
        return v => (v === 0 ? '0' : formatNumber(v / unit, dec) + suffix);
    }
    const dec = step > 0 ? Math.max(0, Math.min(4, -Math.floor(Math.log10(step) + 1e-9))) : 0;
    return v => formatNumber(v, dec);
}

/** '7h 22m' / '45m' from minutes. */
export function formatMinutes(min: number): string {
    const total = Math.round(min);
    const h = Math.floor(total / 60);
    const m = total % 60;
    if (h <= 0) return `${m}m`;
    return m ? `${h}h ${m}m` : `${h}h`;
}

/** Nice step: the smallest of {1, 2, 2.5, 5} x 10^k that is >= raw. */
export function niceStep(raw: number): number {
    if (!(raw > 0)) return 1;
    const p = Math.pow(10, Math.floor(Math.log10(raw)));
    for (const m of [1, 2, 2.5, 5, 10]) {
        if (m * p >= raw - 1e-12) return m * p;
    }
    return 10 * p;
}

/** Domain [lo, lo + k*step] covering [min, max] with exactly k nice intervals (for a right axis aligned to the left grid). */
export function alignedDomain(min: number, max: number, k: number): [number, number] {
    if (!(k > 0)) return [min, max];
    if (min === max) {
        const pad = Math.abs(min) * 0.1 || 1;
        min -= pad;
        max += pad;
    }
    let step = niceStep((max - min) / k);
    for (let i = 0; i < 12; i++) {
        const lo = Math.floor(min / step + 1e-9) * step;
        if (lo + k * step >= max - 1e-9) return [lo, lo + k * step];
        step = niceStep(step * 1.0001);
    }
    return [min, max];
}

/** Rough width of axis text (10.5px Inter, tabular digits). */
export function estimateTextWidth(text: string): number {
    return text.length * 6.1 + 2;
}

/** A readable number without a known precision: integers as-is, else 0-2 decimals by size. */
export function formatAuto(v: number): string {
    if (!Number.isFinite(v)) return '–';
    const a = Math.abs(v);
    const dec = Number.isInteger(v) || a >= 100 ? 0 : a >= 10 ? 1 : 2;
    return formatNumber(v, dec);
}
