import { addDays, differenceInCalendarDays, format, isValid } from 'date-fns';

/**
 * Day helpers for `YYYY-MM-DD` strings. Days are calendar days in local time: never pass them
 * through `new Date('YYYY-MM-DD')` (that parses as UTC midnight and can shift a day).
 */
const DAY_RE = /^(\d{4})-(\d{2})-(\d{2})$/;

/** Local-midnight Date for a `YYYY-MM-DD` string, or null if it isn't one. */
export function parseDay(day: string | null | undefined): Date | null {
    const match = day ? DAY_RE.exec(day) : null;
    if (!match) return null;
    const date = new Date(Number(match[1]), Number(match[2]) - 1, Number(match[3]));
    return isValid(date) ? date : null;
}

/** `YYYY-MM-DD` for a Date (local calendar day). */
export function toDay(date: Date): string {
    return format(date, 'yyyy-MM-dd');
}

/** Today's local calendar day. */
export function todayDay(): string {
    return toDay(new Date());
}

/** `day` moved by `delta` days. */
export function shiftDay(day: string, delta: number): string {
    const date = parseDay(day);
    return date ? toDay(addDays(date, delta)) : day;
}

/** Clamp a day into [min, max] (string compare works for ISO days). */
export function clampDay(day: string, min?: string, max?: string): string {
    if (min && day < min) return min;
    if (max && day > max) return max;
    return day;
}

/** "Today", "Yesterday", "Mon, Nov 30" (adds the year when it isn't this year). */
export function formatDayLabel(day: string, options: { long?: boolean } = {}): string {
    const date = parseDay(day);
    if (!date) return day;
    const now = new Date();
    const diff = differenceInCalendarDays(now, date);
    if (diff === 0) return 'Today';
    if (diff === 1) return 'Yesterday';
    const sameYear = date.getFullYear() === now.getFullYear();
    const base = options.long ? 'EEEE, MMM d' : 'EEE, MMM d';
    return format(date, sameYear ? base : `${base}, yyyy`);
}

/** "just now", "5m ago", "3h ago", "2d ago". */
export function formatAgo(date: Date, now: Date = new Date()): string {
    const seconds = Math.max(0, Math.round((now.getTime() - date.getTime()) / 1000));
    if (seconds < 60) return 'just now';
    const minutes = Math.floor(seconds / 60);
    if (minutes < 60) return `${minutes}m ago`;
    const hours = Math.floor(minutes / 60);
    if (hours < 48) return `${hours}h ago`;
    return `${Math.floor(hours / 24)}d ago`;
}
