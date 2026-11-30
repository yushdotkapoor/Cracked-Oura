/*
 * Wall-clock time helpers. A chart time is the local date/time written in the string, encoded
 * as milliseconds "as if it were UTC" so arithmetic and formatting never depend on the viewer's
 * time zone or DST. Offsets in the input are deliberately ignored (the backend stores local times).
 */
import type { XType } from '../types';

export const MINUTE = 60_000;
export const HOUR = 3_600_000;
export const DAY = 86_400_000;

const RE = /^(\d{4})-(\d{2})-(\d{2})(?:[T ](\d{2}):(\d{2})(?::(\d{2})(?:\.\d+)?)?)?/;

/** Milliseconds for 'YYYY-MM-DD' or 'YYYY-MM-DDTHH:MM[:SS][offset]'; NaN when unparseable. */
export function parseT(t: string | null | undefined): number {
    if (!t) return NaN;
    const m = RE.exec(t);
    if (!m) return NaN;
    return Date.UTC(+m[1], +m[2] - 1, +m[3], m[4] ? +m[4] : 0, m[5] ? +m[5] : 0, m[6] ? +m[6] : 0);
}

export function hasTimePart(t: string): boolean {
    return t.length > 10 && (t[10] === 'T' || t[10] === ' ');
}

const p2 = (n: number) => (n < 10 ? '0' : '') + n;

export function toDayString(ms: number): string {
    const d = new Date(ms);
    return `${d.getUTCFullYear()}-${p2(d.getUTCMonth() + 1)}-${p2(d.getUTCDate())}`;
}

export function toDateTimeString(ms: number): string {
    const d = new Date(Math.round(ms / 1000) * 1000);
    return `${toDayString(d.getTime())}T${p2(d.getUTCHours())}:${p2(d.getUTCMinutes())}:${p2(d.getUTCSeconds())}`;
}

export function toTString(ms: number, xType: XType): string {
    return xType === 'day' ? toDayString(Math.round(ms / DAY) * DAY) : toDateTimeString(ms);
}

const MONTHS = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
const WEEKDAYS = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'];

/** '01:35' */
export function fmtClock(ms: number): string {
    const d = new Date(ms);
    return `${p2(d.getUTCHours())}:${p2(d.getUTCMinutes())}`;
}

/** 'Nov 3' */
export function fmtDayShort(ms: number): string {
    const d = new Date(ms);
    return `${MONTHS[d.getUTCMonth()]} ${d.getUTCDate()}`;
}

/** 'Mon, Nov 3' (+ ' 2026' when withYear) */
export function fmtDayLong(ms: number, withYear = false): string {
    const d = new Date(ms);
    const base = `${WEEKDAYS[d.getUTCDay()]}, ${MONTHS[d.getUTCMonth()]} ${d.getUTCDate()}`;
    return withYear ? `${base} ${d.getUTCFullYear()}` : base;
}

export function fmtTooltipTime(ms: number, xType: XType, withYear: boolean): string {
    if (xType === 'day') return fmtDayLong(ms, withYear);
    return `${fmtDayShort(ms)} · ${fmtClock(ms)}`;
}

export function yearOf(ms: number): number {
    return new Date(ms).getUTCFullYear();
}

export interface TimeTicks {
    ticks: number[];
    format: (ms: number) => string;
}

const MINUTE_STEPS = [1, 2, 5, 10, 15, 30, 60, 120, 180, 240, 360, 720];

/** Calendar-aware ticks for a wall-clock domain, about one label per ~70px. */
export function timeTicks(d0: number, d1: number, plotW: number, xType: XType): TimeTicks {
    const span = d1 - d0;
    if (!(span > 0) || plotW <= 0) return { ticks: [], format: fmtDayShort };
    const target = Math.max(2, Math.floor(plotW / 70));
    const per = span / target;

    // Sub-day ticks (intraday data only)
    if (xType === 'datetime' && per < DAY * 0.75) {
        const perMin = per / MINUTE;
        const stepMin = MINUTE_STEPS.find(s => s >= perMin) ?? 720;
        const step = stepMin * MINUTE;
        const ticks: number[] = [];
        for (let t = Math.ceil(d0 / step) * step; t <= d1; t += step) ticks.push(t);
        // A single night crossing midnight keeps clock labels; longer spans label midnights with the date.
        const multiDay = span > DAY * 1.25;
        return {
            ticks,
            format: ms => (multiDay && ms % DAY === 0 ? fmtDayShort(ms) : fmtClock(ms)),
        };
    }

    const perDays = per / DAY;
    const firstDay = Math.ceil(d0 / DAY);
    const lastDay = Math.floor(d1 / DAY);
    const dayTicks = (step: number, alignMonday: boolean) => {
        const out: number[] = [];
        for (let day = firstDay; day <= lastDay; day++) {
            // Epoch day 4 (1970-01-05) is a Monday: weekly ticks land on Mondays.
            const k = alignMonday ? day - 4 : day;
            if (((k % step) + step) % step === 0) out.push(day * DAY);
        }
        return out;
    };

    if (perDays <= 1) return { ticks: dayTicks(1, false), format: fmtDayShort };
    if (perDays <= 2) return { ticks: dayTicks(2, false), format: fmtDayShort };
    if (perDays <= 7) return { ticks: dayTicks(7, true), format: fmtDayShort };
    if (perDays <= 14) return { ticks: dayTicks(14, true), format: fmtDayShort };

    // Month-based ticks
    const months = perDays <= 31 ? 1 : perDays <= 62 ? 2 : perDays <= 92 ? 3 : perDays <= 183 ? 6 : 0;
    if (months) {
        const ticks: number[] = [];
        const s = new Date(d0);
        let y = s.getUTCFullYear();
        let m = s.getUTCMonth();
        for (let guard = 0; guard < 400; guard++) {
            const t = Date.UTC(y, m, 1);
            if (t > d1) break;
            if (t >= d0 && m % months === 0) ticks.push(t);
            m++;
            if (m > 11) { m = 0; y++; }
        }
        return {
            ticks,
            format: ms => {
                const d = new Date(ms);
                return d.getUTCMonth() === 0 ? String(d.getUTCFullYear()) : MONTHS[d.getUTCMonth()];
            },
        };
    }

    const years = Math.max(1, Math.ceil(perDays / 365));
    const ticks: number[] = [];
    const y0 = new Date(d0).getUTCFullYear();
    for (let y = y0; ; y++) {
        const t = Date.UTC(y, 0, 1);
        if (t > d1) break;
        if (t >= d0 && y % years === 0) ticks.push(t);
    }
    return { ticks, format: ms => String(new Date(ms).getUTCFullYear()) };
}
