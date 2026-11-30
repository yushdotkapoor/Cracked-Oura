/*
 * Radar widget (score contributors, 0-100). Same props as the chart.js version; drawn as a
 * glowing SVG polygon in the Night glow style, with each axis labelled with its value.
 */
import { useMemo } from 'react';
import { motion, useReducedMotion } from 'motion/react';
import { lineRadial, curveLinearClosed } from 'd3-shape';
import { toNumber } from '@/lib/data-processing';
import { useElementSize } from '@/components/charts/internal/useElementSize';
import { useSvgId } from '@/components/charts/internal/ids';
import '@/components/charts/charts.css';
import { prettyLabel, widgetColor } from './chartAdapters';

interface RadarChartCanvasProps {
    data: ReadonlyArray<Record<string, unknown>>;
    dataKey: string;
    axisKey?: string;
    color?: string;
}

const RINGS = [25, 50, 75, 100];

/** Split a label into at most two lines of ~maxChars. */
function wrap(label: string, maxChars: number): string[] {
    const words = label.split(/\s+/).filter(Boolean);
    const lines: string[] = [];
    let cur = '';
    for (const w of words) {
        if (cur && (cur + ' ' + w).length > maxChars && lines.length < 1) {
            lines.push(cur);
            cur = w;
        } else {
            cur = cur ? `${cur} ${w}` : w;
        }
    }
    if (cur) lines.push(cur);
    return lines;
}

export function RadarChartCanvas({ data, dataKey, axisKey = 'subject', color }: RadarChartCanvasProps) {
    const [ref, size] = useElementSize<HTMLDivElement>();
    const uid = useSvgId('radar');
    const reduceMotion = useReducedMotion();
    const stroke = widgetColor(color, 'sleep');

    const axes = useMemo(() => (Array.isArray(data) ? data : []).map(d => {
        return { label: prettyLabel(String(d[axisKey] ?? '')), value: toNumber(d[dataKey]) };
    }), [data, axisKey, dataKey]);

    const w = size.width;
    const h = size.height;
    const geo = useMemo(() => {
        const n = axes.length;
        if (!n || w <= 0 || h <= 0) return null;
        const marginX = Math.min(78, Math.max(50, w * 0.2));
        const radius = Math.max(30, Math.min(w / 2 - marginX, h / 2 - 34));
        const angle = (i: number) => (i / n) * Math.PI * 2;
        const r = (v: number) => (Math.max(0, Math.min(100, v)) / 100) * radius;
        const shape = lineRadial<number>().angle((_, i) => angle(i)).radius(v => r(v)).curve(curveLinearClosed);
        const values = axes.map(a => a.value ?? 0);
        const point = (i: number, rad: number): [number, number] => [Math.sin(angle(i)) * rad, -Math.cos(angle(i)) * rad];
        return {
            radius,
            area: shape(values) ?? '',
            rings: RINGS.map(ring => shape(axes.map(() => ring)) ?? ''),
            spokes: axes.map((_, i) => point(i, radius)),
            dots: axes.map((a, i) => (a.value === null ? null : point(i, r(a.value)))),
            labels: axes.map((a, i) => {
                const [x, y] = point(i, radius + 14);
                const sin = Math.sin(angle(i));
                const anchor: 'start' | 'middle' | 'end' = Math.abs(sin) < 0.2 ? 'middle' : sin > 0 ? 'start' : 'end';
                return { x, y, anchor, lines: wrap(a.label, w < 360 ? 11 : 16), value: a.value };
            }),
        };
    }, [axes, w, h]);

    if (!axes.length) {
        return (
            <div className="flex items-center justify-center h-full text-muted-foreground text-sm">
                No data available for radar chart
            </div>
        );
    }

    const summary = axes.map(a => `${a.label} ${a.value ?? 'no data'}`).join(', ');
    return (
        <div ref={ref} className="gchart w-full h-full min-h-[200px]" role="img" aria-label={summary}>
            {geo && (
                <svg width={w} height={h} style={{ display: 'block', overflow: 'visible' }} aria-hidden="true">
                    <defs>
                        <radialGradient id={`${uid}-fill`}>
                            <stop offset="0" style={{ stopColor: stroke, stopOpacity: 0.12 }} />
                            <stop offset="1" style={{ stopColor: stroke, stopOpacity: 0.42 }} />
                        </radialGradient>
                    </defs>
                    <g transform={`translate(${w / 2},${h / 2 + 2})`}>
                        {geo.rings.map((d, i) => (
                            <path key={i} d={d} fill="none" style={{ stroke: 'var(--g-border)' }} strokeWidth={1} />
                        ))}
                        {geo.spokes.map(([x, y], i) => (
                            <line key={i} x1={0} y1={0} x2={x} y2={y} style={{ stroke: 'var(--g-border)' }} strokeWidth={1} />
                        ))}
                        <motion.g
                            initial={reduceMotion ? false : { opacity: 0, scale: 0.7 }}
                            animate={{ opacity: 1, scale: 1 }}
                            transition={{ duration: 0.6, ease: [0.22, 1, 0.36, 1] }}
                        >
                            <path d={geo.area} fill={`url(#${uid}-fill)`} />
                            <path d={geo.area} fill="none" style={{ stroke }} strokeWidth={6} strokeOpacity={0.15} strokeLinejoin="round" />
                            <path d={geo.area} fill="none" style={{ stroke }} strokeWidth={2} strokeLinejoin="round" />
                            {geo.dots.map((p, i) => p && (
                                <circle key={i} cx={p[0]} cy={p[1]} r={3} style={{ fill: stroke, stroke: 'var(--g-bg-1)' }} strokeWidth={1.5} />
                            ))}
                        </motion.g>
                        {geo.labels.map((l, i) => {
                            const total = l.lines.length + 1;
                            const y0 = l.y - ((total - 1) * 12) / 2 + (l.y < -geo.radius * 0.5 ? -6 : l.y > geo.radius * 0.5 ? 6 : 0);
                            return (
                                <text key={i} x={l.x} y={y0} textAnchor={l.anchor} className="gchart-axis-text" dy="0.34em">
                                    {l.lines.map((line, k) => (
                                        <tspan key={k} x={l.x} dy={k === 0 ? 0 : 12}>{line}</tspan>
                                    ))}
                                    <tspan x={l.x} dy={12} style={{ fill: 'var(--g-text)', fillOpacity: 1, fontWeight: 600 }}>
                                        {l.value === null ? '–' : Math.round(l.value)}
                                    </tspan>
                                </text>
                            );
                        })}
                    </g>
                </svg>
            )}
        </div>
    );
}
