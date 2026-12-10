import type { CSSProperties, ReactNode } from 'react';
import { cn } from '@/lib/utils';
import { DeltaChip } from './DeltaChip';
import { GlassCard } from './GlassCard';

export interface StatTileDelta {
    value: number;
    /** true = improvement (green), false = decline (red), null = neutral. */
    good?: boolean | null;
    /** Context after the chip, e.g. "vs usual" or "vs last week". */
    label?: string;
    /** Appended to the number (default "%"). */
    suffix?: string;
    decimals?: number;
}

export interface StatTileProps {
    label: string;
    /** Pre-formatted value ("7h 12m", "52") or a number; null shows a dash. */
    value: string | number | null;
    unit?: string;
    delta?: StatTileDelta | null;
    /** e.g. a <Sparkline/> from the chart kit; sits at the bottom of the tile. */
    sparkline?: ReactNode;
    /** CSS colour for the label dot and edge light, e.g. "var(--g-hrv)". */
    accent?: string;
    onClick?: () => void;
    className?: string;
    /** Added to a clickable tile's accessible name, which replaces the tile's own text for screen readers. */
    description?: string;
}

/** A single metric on glass: label, big tabular number + unit, delta chip, optional sparkline. */
export function StatTile({ label, value, unit, delta, sparkline, accent, onClick, className, description }: StatTileProps) {
    const empty = value == null || value === '';
    const display = empty ? '–' : typeof value === 'number' ? value.toLocaleString() : value;

    return (
        <GlassCard
            onClick={onClick ? () => onClick() : undefined}
            aria-label={onClick ? `${label}: ${empty ? 'no data' : `${display}${unit ? ` ${unit}` : ''}`}${description ? `. ${description}` : ''}` : undefined}
            className={cn('flex min-h-[112px] flex-col gap-2 overflow-hidden p-4', className)}
            style={accent ? ({ '--glow-color': accent } as CSSProperties) : undefined}
        >
            {accent && (
                <span
                    aria-hidden="true"
                    className="pointer-events-none absolute inset-x-6 top-0 h-px opacity-80"
                    style={{ background: `linear-gradient(90deg, transparent, ${accent}, transparent)` }}
                />
            )}
            <div className="flex min-w-0 items-center gap-2">
                {accent && (
                    <span
                        aria-hidden="true"
                        className="h-2 w-2 shrink-0 rounded-full"
                        style={{ background: accent, boxShadow: `0 0 10px ${accent}` }}
                    />
                )}
                <span className="truncate text-[13px] font-medium text-glow-muted">{label}</span>
            </div>

            <div className="flex min-w-0 items-baseline gap-1">
                <span
                    className={cn(
                        'truncate text-[28px] font-semibold leading-none tracking-[-0.02em] tabular-nums',
                        empty ? 'text-glow-faint' : 'text-glow-text',
                    )}
                >
                    {display}
                </span>
                {unit && !empty && <span className="shrink-0 text-sm font-medium text-glow-muted">{unit}</span>}
            </div>

            {delta && Number.isFinite(delta.value) && (
                <div className="flex min-w-0 items-center gap-1.5">
                    <DeltaChip value={delta.value} good={delta.good} suffix={delta.suffix ?? '%'} decimals={delta.decimals} />
                    {delta.label && <span className="truncate text-xs text-glow-faint">{delta.label}</span>}
                </div>
            )}

            {sparkline && <div className="-mx-1 mt-auto pt-1">{sparkline}</div>}
        </GlassCard>
    );
}
