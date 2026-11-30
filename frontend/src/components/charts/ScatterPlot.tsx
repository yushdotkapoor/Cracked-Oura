/*
 * ScatterPlot: glowing dots with an optional least-squares trend line. Hover or tap a dot to
 * read it; click / tap / Enter selects it (onPointSelect). Arrow keys walk the points by x.
 */
import { useMemo, useRef, useState, type KeyboardEvent, type PointerEvent as ReactPointerEvent } from 'react';
import { motion, useReducedMotion } from 'motion/react';
import { scaleLinear } from 'd3-scale';
import type { ScatterPlotProps, ScatterPoint } from './types';
import { estimateTextWidth, formatAuto, formatNumber, makeTickFormat } from './internal/format';
import { fmtDayLong, parseT } from './internal/time';
import { useElementSize } from './internal/useElementSize';
import { useSvgId } from './internal/ids';
import { XLabels, YGrid, YLabels } from './internal/axes';
import { ChartTooltip, EmptyMessage, GlowDot, GlowPath } from './internal/ui';

const TOP = 22;
const BOTTOM = 40;
const RIGHT = 12;
const EASE = [0.22, 1, 0.36, 1] as const;

function fit(points: ScatterPoint[]): { slope: number; intercept: number; r: number } | null {
    const n = points.length;
    if (n < 3) return null;
    let sx = 0, sy = 0;
    for (const p of points) { sx += p.x; sy += p.y; }
    const mx = sx / n;
    const my = sy / n;
    let sxx = 0, syy = 0, sxy = 0;
    for (const p of points) {
        const dx = p.x - mx;
        const dy = p.y - my;
        sxx += dx * dx;
        syy += dy * dy;
        sxy += dx * dy;
    }
    if (sxx === 0) return null;
    const slope = sxy / sxx;
    return { slope, intercept: my - slope * mx, r: syy === 0 ? 0 : sxy / Math.sqrt(sxx * syy) };
}

function padDomain(lo: number, hi: number): [number, number] {
    let a: number, b: number;
    if (lo === hi) {
        const p = Math.abs(lo) * 0.1 || 1;
        [a, b] = [lo - p, hi + p];
    } else {
        const p = (hi - lo) * 0.06;
        [a, b] = [lo - p, hi + p];
    }
    // Never pad a non-negative quantity (steps, minutes, scores) below zero.
    if (lo >= 0 && a < 0) a = 0;
    return [a, b];
}

export function ScatterPlot({
    points,
    xLabel,
    yLabel,
    color = 'var(--g-sleep)',
    trend = 'linear',
    onPointSelect,
    height = 260,
    formatX,
    formatY,
    className,
    showCoefficient = true,
}: ScatterPlotProps) {
    const uid = useSvgId('sct');
    const reduceMotion = useReducedMotion();
    const [sizeRef, size] = useElementSize<HTMLDivElement>();
    const [hover, setHover] = useState<number | null>(null);
    const [selected, setSelected] = useState<number | null>(null);
    const raf = useRef(0);
    const down = useRef<{ x: number; y: number } | null>(null);

    const pts = useMemo(
        () => (points ?? []).filter(p => Number.isFinite(p?.x) && Number.isFinite(p?.y)),
        [points],
    );
    // Keyboard order: by x.
    const order = useMemo(() => pts.map((_, i) => i).sort((a, b) => pts[a].x - pts[b].x), [pts]);
    const line = useMemo(() => (trend === 'linear' ? fit(pts) : null), [pts, trend]);

    const width = size.width;
    const geo = useMemo(() => {
        if (!pts.length || width <= 0) return null;
        let x0 = Infinity, x1 = -Infinity, y0 = Infinity, y1 = -Infinity;
        for (const p of pts) {
            if (p.x < x0) x0 = p.x;
            if (p.x > x1) x1 = p.x;
            if (p.y < y0) y0 = p.y;
            if (p.y > y1) y1 = p.y;
        }
        const plotH = Math.max(40, height - TOP - BOTTOM);
        const yCount = Math.max(4, Math.round(plotH / 36));
        const ys = scaleLinear().domain(padDomain(y0, y1)).range([plotH, 0]).nice(yCount);
        const yTicks = ys.ticks(yCount);
        const yFmt = formatY ?? makeTickFormat(yTicks);
        const left = Math.ceil(Math.max(...yTicks.map(t => estimateTextWidth(yFmt(t))), 12) + 12);
        const plotW = Math.max(40, width - left - RIGHT);
        const xs = scaleLinear().domain(padDomain(x0, x1)).range([0, plotW]).nice(Math.max(3, Math.round(plotW / 80)));
        const xTicks = xs.ticks(Math.max(3, Math.round(plotW / 80)));
        const xFmt = formatX ?? makeTickFormat(xTicks);
        return { xs, ys, yTicks, xTicks, xFmt, yFmt, left, plotW, plotH };
    }, [pts, width, height, formatX, formatY]);

    const nearest = (px: number, py: number, maxDist: number): number | null => {
        if (!geo) return null;
        let best = -1;
        let bestD = maxDist * maxDist;
        for (let i = 0; i < pts.length; i++) {
            const dx = geo.xs(pts[i].x) - px;
            const dy = geo.ys(pts[i].y) - py;
            const d = dx * dx + dy * dy;
            if (d < bestD) { bestD = d; best = i; }
        }
        return best < 0 ? null : best;
    };

    const local = (e: ReactPointerEvent<HTMLDivElement>) => {
        const r = e.currentTarget.getBoundingClientRect();
        return [e.clientX - r.left - (geo?.left ?? 0), e.clientY - r.top - TOP] as const;
    };

    const onPointerMove = (e: ReactPointerEvent<HTMLDivElement>) => {
        if (e.pointerType !== 'mouse') return;
        const [px, py] = local(e);
        cancelAnimationFrame(raf.current);
        raf.current = requestAnimationFrame(() => setHover(nearest(px, py, 28)));
    };
    const onPointerUp = (e: ReactPointerEvent<HTMLDivElement>) => {
        const start = down.current;
        down.current = null;
        // A drag (e.g. the start of a scroll) is not a tap.
        if (start && Math.hypot(e.clientX - start.x, e.clientY - start.y) > 10) return;
        const [px, py] = local(e);
        const i = nearest(px, py, e.pointerType === 'mouse' ? 28 : 36);
        setHover(i);
        if (i !== null) {
            setSelected(i);
            onPointSelect?.(pts[i]);
        }
    };
    const onKeyDown = (e: KeyboardEvent<HTMLDivElement>) => {
        if (!pts.length) return;
        const cur = hover ?? selected;
        const pos = cur === null ? -1 : order.indexOf(cur);
        let next: number | null = null;
        if (e.key === 'ArrowRight' || e.key === 'ArrowUp') next = order[Math.min(order.length - 1, pos + 1)];
        else if (e.key === 'ArrowLeft' || e.key === 'ArrowDown') next = order[Math.max(0, pos < 0 ? 0 : pos - 1)];
        else if (e.key === 'Home') next = order[0];
        else if (e.key === 'End') next = order[order.length - 1];
        else if ((e.key === 'Enter' || e.key === ' ') && cur !== null) {
            e.preventDefault();
            setSelected(cur);
            onPointSelect?.(pts[cur]);
            return;
        } else if (e.key === 'Escape') {
            setHover(null);
            return;
        } else return;
        e.preventDefault();
        setHover(next ?? null);
    };

    const active = hover ?? null;
    const many = pts.length > 300;
    const tipPoint = active !== null ? pts[active] : null;
    const tipDay = tipPoint?.t ? parseT(tipPoint.t) : NaN;

    return (
        <div className={['gchart', className ?? ''].join(' ').trim()}>
            <div
                ref={sizeRef}
                className="gchart-plot gchart-plot--static"
                style={{ height, cursor: onPointSelect ? 'pointer' : 'default' }}
                tabIndex={0}
                role="group"
                aria-roledescription="scatter plot"
                aria-label={`${yLabel} against ${xLabel}, ${pts.length} points${line ? `, correlation ${formatNumber(line.r, 2)}` : ''}. Arrow keys move between points.`}
                data-no-swipe=""
                onPointerDown={e => { down.current = { x: e.clientX, y: e.clientY }; }}
                onPointerMove={onPointerMove}
                onPointerLeave={e => { if (e.pointerType === 'mouse') setHover(null); }}
                onPointerUp={onPointerUp}
                onKeyDown={onKeyDown}
                onBlur={() => setHover(null)}
            >
                {geo && (
                    <svg width={width} height={height} aria-hidden="true">
                        <g transform={`translate(${geo.left},${TOP})`}>
                            <YGrid ys={geo.yTicks.map(t => geo.ys(t))} plotW={geo.plotW} />
                            <YLabels ticks={geo.yTicks} y={geo.ys} format={geo.yFmt} side="left" plotW={geo.plotW} />
                            <XLabels
                                ticks={{ ticks: geo.xTicks, format: geo.xFmt }}
                                x={geo.xs}
                                plotW={geo.plotW}
                                y={geo.plotH + 16}
                            />
                            <text className="gchart-axis-text" x={-geo.left + 2} y={-10}>{yLabel}</text>
                            <text className="gchart-axis-text" x={geo.plotW} y={geo.plotH + 34} textAnchor="end">{xLabel}</text>
                            <defs>
                                <clipPath id={`${uid}-clip`}>
                                    <rect x={-6} y={-6} width={geo.plotW + 12} height={geo.plotH + 12} />
                                </clipPath>
                            </defs>
                            <motion.g
                                key={pts.length}
                                clipPath={`url(#${uid}-clip)`}
                                initial={reduceMotion ? false : { opacity: 0, scale: 0.98 }}
                                animate={{ opacity: 1, scale: 1 }}
                                transition={{ duration: 0.5, ease: EASE }}
                            >
                                {pts.map((p, i) => {
                                    const cx = geo.xs(p.x);
                                    const cy = geo.ys(p.y);
                                    return (
                                        <g key={i}>
                                            {!many && <circle cx={cx} cy={cy} r={7} style={{ fill: color }} fillOpacity={0.1} />}
                                            <circle cx={cx} cy={cy} r={many ? 2.5 : 3.5} style={{ fill: color }} fillOpacity={0.8} />
                                        </g>
                                    );
                                })}
                                {line && (() => {
                                    const [xa, xb] = geo.xs.domain();
                                    const d = `M${geo.xs(xa)},${geo.ys(line.slope * xa + line.intercept)}L${geo.xs(xb)},${geo.ys(line.slope * xb + line.intercept)}`;
                                    return <GlowPath d={d} color="var(--g-text)" width={1.5} opacity={0.75} />;
                                })()}
                            </motion.g>
                            {line && showCoefficient && (
                                <text className="gchart-axis-text" x={geo.plotW} y={-10} textAnchor="end">
                                    {`r ${formatNumber(line.r, 2)} · n ${pts.length}`}
                                </text>
                            )}
                            {selected !== null && pts[selected] && selected !== active && (
                                <circle
                                    cx={geo.xs(pts[selected].x)}
                                    cy={geo.ys(pts[selected].y)}
                                    r={7}
                                    fill="none"
                                    style={{ stroke: color }}
                                    strokeWidth={1.5}
                                />
                            )}
                            {tipPoint && <GlowDot cx={geo.xs(tipPoint.x)} cy={geo.ys(tipPoint.y)} color={color} r={5} />}
                        </g>
                    </svg>
                )}
                {geo && tipPoint && (
                    <ChartTooltip
                        anchorX={geo.left + geo.xs(tipPoint.x)}
                        top={Math.max(2, TOP + geo.ys(tipPoint.y) - 64)}
                        containerWidth={width}
                        title={tipPoint.label ?? (Number.isFinite(tipDay) ? fmtDayLong(tipDay) : 'Point')}
                        rows={[
                            { key: 'x', label: xLabel, value: formatX ? formatX(tipPoint.x) : formatAuto(tipPoint.x) },
                            { key: 'y', label: yLabel, value: formatY ? formatY(tipPoint.y) : formatAuto(tipPoint.y) },
                        ]}
                    />
                )}
                {!pts.length && width > 0 && <EmptyMessage>Not enough data to compare</EmptyMessage>}
            </div>
        </div>
    );
}
