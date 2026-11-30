import { useState } from 'react';
import { ChevronLeft, ChevronRight } from 'lucide-react';
import { Calendar } from '@/components/ui/calendar';
import { Popover, PopoverContent, PopoverTrigger } from '@/components/ui/popover';
import { cn } from '@/lib/utils';
import { formatDayLabel, parseDay, shiftDay, toDay } from './dates';

export interface DateNavProps {
    /** Selected day, `YYYY-MM-DD`. */
    day: string;
    onChange: (day: string) => void;
    /** Earliest selectable day (inclusive). */
    min?: string;
    /** Latest selectable day (inclusive). */
    max?: string;
    className?: string;
}

const ARROW_CLASS =
    'flex h-11 w-11 shrink-0 items-center justify-center rounded-full text-glow-muted transition-colors hover:bg-white/[0.07] hover:text-glow-text focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70 disabled:pointer-events-none disabled:opacity-35';

/** ◀ date ▶ in a glass pill; the date opens a calendar. Swiping between days is up to the page. */
export function DateNav({ day, onChange, min, max, className }: DateNavProps) {
    const [open, setOpen] = useState(false);
    const selected = parseDay(day) ?? undefined;
    const minDate = parseDay(min) ?? undefined;
    const maxDate = parseDay(max) ?? undefined;
    const canPrev = !min || day > min;
    const canNext = !max || day < max;
    const label = formatDayLabel(day);
    const longLabel = selected ? formatDayLabel(day, { long: true }) : day;

    const disabled = [
        ...(minDate ? [{ before: minDate }] : []),
        ...(maxDate ? [{ after: maxDate }] : []),
    ];

    return (
        <div
            className={cn(
                'inline-flex h-11 max-w-full items-center rounded-full border border-white/[0.08] bg-white/[0.04] shadow-[inset_0_1px_0_rgba(255,255,255,0.04)]',
                className,
            )}
        >
            <button
                type="button"
                className={ARROW_CLASS}
                onClick={() => onChange(shiftDay(day, -1))}
                disabled={!canPrev}
                aria-label="Previous day"
            >
                <ChevronLeft className="h-5 w-5" />
            </button>

            <Popover open={open} onOpenChange={setOpen}>
                <PopoverTrigger asChild>
                    <button
                        type="button"
                        className="h-11 min-w-[7.5rem] truncate rounded-full px-2 text-center text-[15px] font-medium tabular-nums text-glow-text transition-colors hover:bg-white/[0.06] focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70"
                        aria-label={`Selected day: ${longLabel}. Choose a date`}
                    >
                        {label}
                    </button>
                </PopoverTrigger>
                <PopoverContent className="w-auto p-0" align="center" collisionPadding={12}>
                    <Calendar
                        mode="single"
                        selected={selected}
                        defaultMonth={selected}
                        disabled={disabled}
                        fromDate={minDate}
                        toDate={maxDate}
                        onSelect={date => {
                            if (!date) return;
                            onChange(toDay(date));
                            setOpen(false);
                        }}
                        initialFocus
                    />
                </PopoverContent>
            </Popover>

            <button
                type="button"
                className={ARROW_CLASS}
                onClick={() => onChange(shiftDay(day, 1))}
                disabled={!canNext}
                aria-label="Next day"
            >
                <ChevronRight className="h-5 w-5" />
            </button>
        </div>
    );
}
