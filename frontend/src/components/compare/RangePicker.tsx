import { useState } from 'react';
import type { DateRange } from 'react-day-picker';
import { CalendarDays } from 'lucide-react';
import { parseDay, toDay } from '@/components/glow';
import { Button } from '@/components/ui/button';
import { Calendar } from '@/components/ui/calendar';
import { Popover, PopoverContent, PopoverTrigger } from '@/components/ui/popover';
import { cn } from '@/lib/utils';
import { daysBetween, formatDayRange } from '@/components/insights';

export interface DayRange {
    start: string;
    end: string;
}

export interface RangePickerProps {
    label: string;
    value: DayRange;
    onChange: (range: DayRange) => void;
    min?: string;
    max?: string;
    /** Line style of the swatch: A is solid, B is dashed. */
    swatch: 'solid' | 'dashed';
    className?: string;
}

/** A button showing a day range; opens a range calendar. */
export function RangePicker({ label, value, onChange, min, max, swatch, className }: RangePickerProps) {
    const [open, setOpen] = useState(false);
    const [draft, setDraft] = useState<DateRange | undefined>(undefined);
    const from = parseDay(value.start) ?? undefined;
    const to = parseDay(value.end) ?? undefined;
    const minDate = parseDay(min) ?? undefined;
    const maxDate = parseDay(max) ?? undefined;
    const days = daysBetween(value.start, value.end) + 1;
    const selected = draft ?? { from, to };
    const ready = Boolean(draft?.from && draft?.to);

    return (
        <Popover
            open={open}
            onOpenChange={next => {
                setOpen(next);
                if (!next) setDraft(undefined);
            }}
        >
            <PopoverTrigger asChild>
                <button
                    type="button"
                    className={cn(
                        'flex min-h-12 w-full min-w-0 items-center gap-3 rounded-2xl border border-white/[0.1] bg-white/[0.05] px-3.5 py-2 text-left transition-colors hover:border-white/[0.18] hover:bg-white/[0.08] focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70',
                        className,
                    )}
                    aria-label={`${label}: ${formatDayRange(value.start, value.end)}, ${days} days. Change`}
                >
                    <Swatch kind={swatch} />
                    <span className="min-w-0 flex-1">
                        <span className="block text-[11px] font-semibold uppercase tracking-[0.08em] text-glow-faint">{label}</span>
                        <span className="block truncate text-[15px] font-medium tabular-nums text-glow-text">
                            {formatDayRange(value.start, value.end)} <span className="text-glow-faint">· {days}d</span>
                        </span>
                    </span>
                    <CalendarDays className="h-4 w-4 shrink-0 text-glow-muted" aria-hidden="true" />
                </button>
            </PopoverTrigger>
            <PopoverContent className="w-auto p-0" align="start" collisionPadding={12}>
                <Calendar
                    mode="range"
                    selected={selected}
                    defaultMonth={to ?? maxDate}
                    onDayClick={(day, modifiers) => {
                        if (modifiers.disabled) return;
                        // Always start a fresh range on the first tap (instead of extending the current one).
                        if (!draft?.from || draft.to) setDraft({ from: day, to: undefined });
                        else if (day < draft.from) setDraft({ from: day, to: draft.from });
                        else setDraft({ from: draft.from, to: day });
                    }}
                    disabled={[...(minDate ? [{ before: minDate }] : []), ...(maxDate ? [{ after: maxDate }] : [])]}
                    fromDate={minDate}
                    toDate={maxDate}
                    initialFocus
                />
                <div className="flex items-center justify-between gap-3 border-t border-white/[0.06] px-3 py-3">
                    <span className="text-xs text-glow-faint">{ready ? 'Ready' : draft?.from ? 'Now pick the last day' : 'Pick the first day'}</span>
                    <Button
                        size="sm"
                        className="h-10 rounded-full px-4"
                        disabled={!ready}
                        onClick={() => {
                            if (!draft?.from || !draft.to) return;
                            onChange({ start: toDay(draft.from), end: toDay(draft.to) });
                            setOpen(false);
                            setDraft(undefined);
                        }}
                    >
                        Apply
                    </Button>
                </div>
            </PopoverContent>
        </Popover>
    );
}

/** Legend swatch for period A (solid) or B (dashed). */
export function Swatch({ kind, color = 'var(--g-text)' }: { kind: 'solid' | 'dashed'; color?: string }) {
    return (
        <svg width="22" height="10" viewBox="0 0 22 10" aria-hidden="true" className="shrink-0">
            <line
                x1="1"
                y1="5"
                x2="21"
                y2="5"
                stroke={color}
                strokeWidth="2.5"
                strokeLinecap="round"
                strokeDasharray={kind === 'dashed' ? '4 4' : undefined}
                opacity={kind === 'dashed' ? 0.6 : 1}
            />
        </svg>
    );
}
