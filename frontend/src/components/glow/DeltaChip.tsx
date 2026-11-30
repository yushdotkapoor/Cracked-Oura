import { ArrowDownRight, ArrowUpRight, Minus } from 'lucide-react';
import { cn } from '@/lib/utils';

export interface DeltaChipProps {
    /** Signed change. Its sign picks the arrow; `good` picks the colour. */
    value: number;
    /** Appended to the number, e.g. "%", " ms", " bpm". */
    suffix?: string;
    /** true = an improvement (green), false = a decline (red), null/undefined = neutral. */
    good?: boolean | null;
    /** Decimal places shown (default 0). */
    decimals?: number;
    className?: string;
}

const MINUS = '−';

/** Small pill with an arrow and a signed change: "↗ +4%", "↘ −2.5 ms". */
export function DeltaChip({ value, suffix = '', good, decimals = 0, className }: DeltaChipProps) {
    const safe = Number.isFinite(value) ? value : 0;
    const rounded = Number(safe.toFixed(decimals));
    const direction = rounded > 0 ? 'up' : rounded < 0 ? 'down' : 'flat';
    const magnitude = Math.abs(rounded).toLocaleString(undefined, {
        minimumFractionDigits: decimals,
        maximumFractionDigits: decimals,
    });
    const sign = direction === 'up' ? '+' : direction === 'down' ? MINUS : '';
    const tone = direction === 'flat' || good == null ? 'neutral' : good ? 'good' : 'bad';
    const Icon = direction === 'up' ? ArrowUpRight : direction === 'down' ? ArrowDownRight : Minus;

    const spoken =
        direction === 'flat'
            ? 'No change'
            : `${direction === 'up' ? 'Up' : 'Down'} ${magnitude}${suffix}${tone === 'good' ? ', better' : tone === 'bad' ? ', worse' : ''}`;

    return (
        <span
            className={cn(
                'inline-flex h-6 shrink-0 items-center gap-0.5 rounded-full border pl-1.5 pr-2 text-xs font-semibold tabular-nums leading-none',
                tone === 'good' && 'border-glow-good/25 bg-glow-good/[0.12] text-glow-good',
                tone === 'bad' && 'border-glow-bad/25 bg-glow-bad/[0.12] text-glow-bad',
                tone === 'neutral' && 'border-white/[0.08] bg-white/[0.06] text-glow-muted',
                className,
            )}
        >
            <Icon className="h-3.5 w-3.5 shrink-0" strokeWidth={2.5} aria-hidden="true" />
            <span aria-hidden="true">
                {sign}
                {magnitude}
                {suffix}
            </span>
            <span className="sr-only">{spoken}</span>
        </span>
    );
}
