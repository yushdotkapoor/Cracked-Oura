/* Small building blocks shared by the charts. */
import { useLayoutEffect, useRef, type ReactNode } from 'react';
import { RotateCcw } from 'lucide-react';

/** A line with a soft glow (two wide, faint strokes under the real one; no SVG filters, cheap to redraw). */
export function GlowPath({ d, color, width = 2, dashed = false, glow = true, opacity = 1 }: {
    d: string;
    color: string;
    width?: number;
    dashed?: boolean;
    glow?: boolean;
    opacity?: number;
}) {
    if (!d) return null;
    return (
        <g fill="none" strokeLinecap="round" strokeLinejoin="round" style={{ stroke: color }} opacity={opacity}>
            {glow && <path d={d} strokeWidth={width + 9} strokeOpacity={0.05} />}
            {glow && <path d={d} strokeWidth={width + 3.5} strokeOpacity={0.16} />}
            <path d={d} strokeWidth={width} strokeDasharray={dashed ? '5 5' : undefined} />
        </g>
    );
}

export function GlowDot({ cx, cy, color, r = 4, halo = true }: { cx: number; cy: number; color: string; r?: number; halo?: boolean }) {
    return (
        <g>
            {halo && <circle cx={cx} cy={cy} r={r + 6} style={{ fill: color }} fillOpacity={0.18} />}
            <circle cx={cx} cy={cy} r={r} style={{ fill: color, stroke: 'var(--g-bg-1)' }} strokeWidth={2} />
        </g>
    );
}

/** Two-stop vertical gradient (top -> bottom). */
export function VGradient({ id, color, from, to }: { id: string; color: string; from: number; to: number }) {
    return (
        <linearGradient id={id} x1="0" y1="0" x2="0" y2="1">
            <stop offset="0" style={{ stopColor: color, stopOpacity: from }} />
            <stop offset="1" style={{ stopColor: color, stopOpacity: to }} />
        </linearGradient>
    );
}

export function ResetChip({ onClick, label = 'Reset', right = 4, top = 4 }: { onClick: () => void; label?: string; right?: number; top?: number }) {
    return (
        <button
            type="button"
            className="gchart-reset"
            style={{ right, top }}
            onClick={onClick}
            aria-label="Reset zoom"
            data-chart-ui=""
        >
            <RotateCcw size={13} aria-hidden="true" />
            {label}
        </button>
    );
}

export interface LegendItem {
    id: string;
    label: string;
    color: string;
    on: boolean;
}

export function LegendChips({ items, onToggle }: { items: LegendItem[]; onToggle: (id: string) => void }) {
    return (
        <div className="gchart-legend" role="group" aria-label="Series">
            {items.map(it => (
                <button
                    key={it.id}
                    type="button"
                    className="gchart-chip"
                    aria-pressed={it.on}
                    onClick={() => onToggle(it.id)}
                    title={it.on ? `Hide ${it.label}` : `Show ${it.label}`}
                >
                    <span className="gchart-dot" style={{ color: it.color }} aria-hidden="true" />
                    {it.label}
                </button>
            ))}
        </div>
    );
}

export interface TooltipRow {
    key: string;
    color?: string;
    label: string;
    value: string;
    muted?: boolean;
}

interface Box {
    left: number;
    top: number;
    right: number;
    bottom: number;
}

const overlaps = (a: Box, b: Box) => a.left < b.right && a.right > b.left && a.top < b.bottom && a.bottom > b.top;

/**
 * Glass tooltip next to an anchor x (px within the container). Placed right of the anchor,
 * flipped left near the edge, clamped inside [0, containerWidth]. It never covers chart
 * chrome placed in the same container (the zoom "Reset" chip): it takes the other side of
 * the crosshair, or else drops below the chip.
 */
export function ChartTooltip({ anchorX, top, containerWidth, title, rows }: {
    anchorX: number;
    top: number;
    containerWidth: number;
    title: string;
    rows: TooltipRow[];
}) {
    const ref = useRef<HTMLDivElement>(null);
    useLayoutEffect(() => {
        const el = ref.current;
        if (!el) return;
        const w = el.offsetWidth;
        const h = el.offsetHeight;
        const gap = 14;
        const clampX = (x: number) => Math.max(2, Math.min(containerWidth - w - 2, x));
        let tx = anchorX + gap;
        if (tx + w > containerWidth - 2) tx = anchorX - gap - w;
        if (tx < 2) tx = clampX(anchorX - w / 2);
        let ty = top;
        const chrome = Array.from(el.parentElement?.querySelectorAll<HTMLElement>(':scope > [data-chart-ui]') ?? []);
        for (const c of chrome) {
            const box: Box = { left: c.offsetLeft - 4, top: c.offsetTop - 4, right: c.offsetLeft + c.offsetWidth + 4, bottom: c.offsetTop + c.offsetHeight + 4 };
            const at = (x: number, y: number): Box => ({ left: x, top: y, right: x + w, bottom: y + h });
            if (!overlaps(at(tx, ty), box)) continue;
            // The other side of the crosshair, if it fits and is clear; otherwise below the chip.
            const other = tx >= anchorX ? anchorX - gap - w : anchorX + gap;
            if (other >= 2 && other + w <= containerWidth - 2 && !overlaps(at(other, ty), box)) tx = other;
            else ty = box.bottom + 2;
        }
        el.style.transform = `translate3d(${Math.round(tx)}px, ${Math.round(ty)}px, 0)`;
        el.style.visibility = 'visible';
    });
    return (
        <div ref={ref} className="gchart-tooltip" style={{ visibility: 'hidden' }} aria-hidden="true">
            <div className="gchart-tooltip-title">{title}</div>
            {rows.map(r => (
                <div key={r.key} className={r.muted ? 'gchart-row gchart-row--muted' : 'gchart-row'}>
                    {r.color ? <span className="gchart-dot" style={{ color: r.color }} /> : null}
                    <span className="gchart-row-label">{r.label}</span>
                    <span className="gchart-row-value">{r.value}</span>
                </div>
            ))}
        </div>
    );
}

export function EmptyMessage({ children }: { children: ReactNode }) {
    return <div className="gchart-empty">{children}</div>;
}
