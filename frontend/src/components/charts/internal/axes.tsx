/* Axis and grid pieces (SVG, plot-local coordinates). */
import type { TimeTicks } from './time';
import { estimateTextWidth } from './format';

/** Horizontal hairlines at the given y positions. */
export function YGrid({ ys, plotW }: { ys: number[]; plotW: number }) {
    return (
        <g className="gchart-grid" aria-hidden="true">
            {ys.map((y, i) => {
                const yy = Math.round(y) + 0.5;
                return <line key={i} x1={0} x2={plotW} y1={yy} y2={yy} />;
            })}
        </g>
    );
}

export function YLabels({ ticks, y, format, side, plotW, color }: {
    ticks: number[];
    y: (v: number) => number;
    format: (v: number) => string;
    side: 'left' | 'right';
    plotW: number;
    color?: string;
}) {
    const x = side === 'left' ? -7 : plotW + 7;
    return (
        <g className="gchart-axis" aria-hidden="true">
            {ticks.map((t, i) => (
                <text
                    key={i}
                    x={x}
                    y={y(t)}
                    dy="0.34em"
                    textAnchor={side === 'left' ? 'end' : 'start'}
                    style={color ? { fill: color, fillOpacity: 0.9 } : undefined}
                >
                    {format(t)}
                </text>
            ))}
        </g>
    );
}

/** Time labels under the plot; drops labels that would overlap and keeps the edge ones inside. */
export function XLabels({ ticks, x, plotW, y }: { ticks: TimeTicks; x: (v: number) => number; plotW: number; y: number }) {
    const out: { px: number; text: string; anchor: 'start' | 'middle' | 'end' }[] = [];
    let lastRight = -Infinity;
    for (const t of ticks.ticks) {
        const px = x(t);
        if (px < -0.5 || px > plotW + 0.5) continue;
        const text = ticks.format(t);
        const w = estimateTextWidth(text);
        let anchor: 'start' | 'middle' | 'end' = 'middle';
        let left = px - w / 2;
        if (left < -4) { anchor = 'start'; left = px; }
        else if (px + w / 2 > plotW + 4) { anchor = 'end'; left = px - w; }
        if (left < lastRight + 8) continue;
        lastRight = left + w;
        out.push({ px, text, anchor });
    }
    return (
        <g className="gchart-axis" aria-hidden="true">
            {out.map(l => (
                <text key={l.px} x={l.px} y={y} textAnchor={l.anchor}>{l.text}</text>
            ))}
        </g>
    );
}
