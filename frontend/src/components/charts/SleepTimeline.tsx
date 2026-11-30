/*
 * SleepTimeline: hypnogram lanes (awake / REM / light / deep) with heart rate and HRV panels on
 * a shared time axis. Tap, hover or drag to read a moment ("01:35 · REM · HR 52 bpm · HRV 61 ms");
 * pinch, brush or ctrl/⌘ + wheel to zoom.
 */
import { memo, useCallback, useEffect, useEffectEvent, useMemo, useRef, useState, type KeyboardEvent, type ReactNode } from 'react';
import { motion, useReducedMotion } from 'motion/react';
import { scaleLinear, type ScaleLinear } from 'd3-scale';
import { area as d3area, curveMonotoneX, line as d3line } from 'd3-shape';
import type { SleepTimelineProps, Stage } from './types';
import { bisectRight, medianStep, nearestIndex, parsePoints, projectPoints, unionXs, visibleSlice } from './internal/data';
import { formatMinutes, formatNumber } from './internal/format';
import { MINUTE, fmtClock, parseT, timeTicks, toDateTimeString } from './internal/time';
import { clampDomain, isZoomed, panBy, zoomAt, type Domain } from './internal/zoom';
import { useScrubStore, useScrubValue, type ScrubStore } from './internal/scrubStore';
import { useElementSize } from './internal/useElementSize';
import { useChartGestures } from './internal/useChartGestures';
import { useSvgId } from './internal/ids';
import { XLabels } from './internal/axes';
import { EmptyMessage, GlowDot, GlowPath, ResetChip, VGradient } from './internal/ui';
import { STAGE_COLOR, STAGE_LABEL } from './internal/stages';

type Scale = ScaleLinear<number, number>;

const LANES: Stage[] = ['awake', 'rem', 'light', 'deep'];

const LANE_H = 18;
const LANE_GAP = 6;
const HYP_H = LANES.length * LANE_H + (LANES.length - 1) * LANE_GAP;
const PANEL_H = 54;
const PANEL_GAP = 16;
const LEFT = 44;
const RIGHT = 30;
const TOP = 4;
const AXIS_H = 22;
const MIN_SPAN = 30 * MINUTE;
const EASE = [0.22, 1, 0.36, 1] as const;

interface Segment {
    stage: Stage;
    x0: number;
    x1: number;
}

function laneTop(stage: Stage): number {
    return LANES.indexOf(stage) * (LANE_H + LANE_GAP);
}

function buildSegments(hyp: SleepTimelineProps['hypnogram'], endMs: number): { segs: Segment[]; xs: Float64Array } {
    const pts = (hyp ?? [])
        .map(p => ({ x: parseT(p?.t), stage: p?.stage }))
        .filter((p): p is { x: number; stage: Stage } => Number.isFinite(p.x) && LANES.includes(p.stage as Stage))
        .sort((a, b) => a.x - b.x);
    const xs = Float64Array.from(pts, p => p.x);
    const step = medianStep(xs) || 5 * MINUTE;
    const segs: Segment[] = [];
    for (let i = 0; i < pts.length; i++) {
        const x0 = pts[i].x;
        let x1 = i + 1 < pts.length ? pts[i + 1].x : x0 + step;
        if (x1 - x0 > step * 3) x1 = x0 + step; // a gap in the recording
        if (Number.isFinite(endMs) && endMs > x0) x1 = Math.min(x1, endMs);
        const last = segs[segs.length - 1];
        if (last && last.stage === pts[i].stage && Math.abs(last.x1 - x0) < 1) last.x1 = x1;
        else segs.push({ stage: pts[i].stage, x0, x1 });
    }
    return { segs, xs };
}

function stageAt(segs: Segment[], starts: Float64Array, t: number): Segment | null {
    const i = bisectRight(starts, t) - 1;
    if (i < 0) return null;
    const s = segs[i];
    return t >= s.x0 && t < s.x1 + 1 ? s : null;
}

interface Panel {
    key: 'hr' | 'hrv';
    label: string;
    unit: string;
    color: string;
    top: number;
    xs: Float64Array;
    ys: Float64Array;
    tol: number;
}

function panelScale(ys: Float64Array, top: number): { y: Scale; ticks: number[] } {
    let lo = Infinity, hi = -Infinity;
    ys.forEach(v => {
        if (Number.isNaN(v)) return;
        if (v < lo) lo = v;
        if (v > hi) hi = v;
    });
    if (!(lo <= hi)) { lo = 0; hi = 1; }
    if (lo === hi) { lo -= 2; hi += 2; }
    const y = scaleLinear().domain([lo - 1, hi + 1]).nice(4).range([top + PANEL_H, top + 4]);
    const [a, b] = y.domain();
    return { y, ticks: [a, b] };
}

export function SleepTimeline({ hypnogram, heartRate, hrv, start, end, onScrub, className, showTotals = true }: SleepTimelineProps) {
    const uid = useSvgId('slp');
    const reduceMotion = useReducedMotion();
    const [sizeRef, size] = useElementSize<HTMLDivElement>();
    const plotEl = useRef<HTMLDivElement | null>(null);
    const plotRef = useCallback((el: HTMLDivElement | null) => {
        plotEl.current = el;
        const cleanup = sizeRef(el);
        return () => {
            plotEl.current = null;
            cleanup?.();
        };
    }, [sizeRef]);

    const s0 = parseT(start);
    const s1 = parseT(end);
    const { segs, xs: hypXs } = useMemo(() => buildSegments(hypnogram, s1), [hypnogram, s1]);
    const segStarts = useMemo(() => Float64Array.from(segs, s => s.x0), [segs]);
    const hr = useMemo(() => parsePoints(heartRate ?? []), [heartRate]);
    const hv = useMemo(() => parsePoints(hrv ?? []), [hrv]);

    const panels = useMemo((): Panel[] => {
        const out: Panel[] = [];
        let top = HYP_H + PANEL_GAP;
        if (hr.valid > 0) {
            out.push({ key: 'hr', label: 'HR', unit: 'bpm', color: 'var(--g-hr)', top, xs: hr.xs, ys: hr.ys, tol: Math.max(MINUTE, (medianStep(hr.xs) || 5 * MINUTE) * 0.6) });
            top += PANEL_H + PANEL_GAP;
        }
        if (hv.valid > 0) {
            out.push({ key: 'hrv', label: 'HRV', unit: 'ms', color: 'var(--g-hrv)', top, xs: hv.xs, ys: hv.ys, tol: Math.max(MINUTE, (medianStep(hv.xs) || 5 * MINUTE) * 0.6) });
        }
        return out;
    }, [hr, hv]);
    const scales = useMemo(() => panels.map(p => panelScale(p.ys, p.top)), [panels]);

    const bounds = useMemo((): Domain | null => {
        if (Number.isFinite(s0) && Number.isFinite(s1) && s1 > s0) return [s0, s1];
        let lo = Infinity, hi = -Infinity;
        if (segs.length) { lo = segs[0].x0; hi = segs[segs.length - 1].x1; }
        for (const p of panels) {
            if (!p.xs.length) continue;
            lo = Math.min(lo, p.xs[0]);
            hi = Math.max(hi, p.xs[p.xs.length - 1]);
        }
        return lo < hi ? [lo, hi] : null;
    }, [s0, s1, segs, panels]);
    const boundsKey = bounds ? `${bounds[0]}:${bounds[1]}` : '';

    const [internal, setInternal] = useState<{ key: string; d: Domain } | null>(null);
    const [live, setLive] = useState<Domain | null>(null);
    const [brush, setBrush] = useState<[number, number] | null>(null);
    const [focused, setFocused] = useState(false);
    const committed = bounds
        ? (internal && internal.key === boundsKey ? clampDomain(internal.d, bounds, MIN_SPAN) : bounds)
        : null;
    const domain = live ?? committed;
    const zoomed = isZoomed(committed, bounds);

    const width = size.width;
    const plotW = Math.max(0, width - LEFT - RIGHT);
    const contentH = panels.length ? panels[panels.length - 1].top + PANEL_H : HYP_H;
    const totalH = TOP + contentH + AXIS_H;
    const d0 = domain ? domain[0] : 0;
    const d1 = domain ? domain[1] : 1;
    const x = useMemo(() => scaleLinear().domain([d0, d1]).range([0, plotW]), [d0, d1, plotW]);
    const xTicks = useMemo(() => timeTicks(d0, d1, plotW, 'datetime'), [d0, d1, plotW]);

    const hypGeom = useMemo(() => {
        if (!domain || plotW <= 0) return { blocks: [], links: '' };
        const blocks: { key: number; stage: Stage; x: number; w: number }[] = [];
        let links = '';
        let prev: Segment | null = null;
        segs.forEach((s, i) => {
            if (s.x1 < d0 || s.x0 > d1) { prev = null; return; }
            const xa = x(s.x0);
            const xb = x(s.x1);
            blocks.push({ key: i, stage: s.stage, x: xa, w: Math.max(1.25, xb - xa - 0.75) });
            if (prev && Math.abs(prev.x1 - s.x0) < 1) {
                const ya = laneTop(prev.stage) + LANE_H / 2;
                const yb = laneTop(s.stage) + LANE_H / 2;
                const lx = Math.round(xa) + 0.5;
                links += `M${lx},${Math.min(ya, yb)}V${Math.max(ya, yb)}`;
            }
            prev = s;
        });
        return { blocks, links };
    }, [domain, plotW, segs, d0, d1, x]);

    const panelGeoms = useMemo(() => {
        if (!domain || plotW <= 0) return [];
        return panels.map((p, k) => {
            const y = scales[k].y;
            const [i0, i1] = visibleSlice(p.xs, d0, d1);
            const { px, py } = projectPoints(p.xs, p.ys, i0, i1, x, y, plotW);
            const idx = Array.from({ length: px.length }, (_, i) => i);
            const def = (i: number) => !Number.isNaN(py[i]);
            const line = d3line<number>().defined(def).x(i => px[i]).y(i => py[i]).curve(curveMonotoneX)(idx) ?? '';
            const fill = d3area<number>().defined(def).x(i => px[i]).y0(p.top + PANEL_H).y1(i => py[i]).curve(curveMonotoneX)(idx) ?? '';
            return { p, line, fill, ticks: scales[k].ticks, y };
        });
    }, [domain, plotW, panels, scales, d0, d1, x]);

    const totals = useMemo(() => {
        const t: Record<Stage, number> = { awake: 0, rem: 0, light: 0, deep: 0 };
        for (const s of segs) t[s.stage] += (s.x1 - s.x0) / MINUTE;
        const asleep = t.deep + t.light + t.rem;
        return { t, asleep };
    }, [segs]);

    // --- Scrub & zoom -------------------------------------------------------------------------
    const index = useMemo(() => unionXs([hypXs, ...panels.map(p => p.xs)]), [hypXs, panels]);
    const store = useScrubStore();
    const emitScrub = useEffectEvent((v: number | null) => onScrub?.(v === null ? null : toDateTimeString(v)));
    useEffect(() => store.subscribe(() => emitScrub(store.get())), [store]);

    const commit = (d: Domain | null) => {
        setLive(null);
        setInternal(d && bounds && isZoomed(d, bounds) ? { key: boundsKey, d } : null);
    };
    const zoomRef = useRef<{ start: Domain; anchor: number; latest: Domain } | null>(null);
    useChartGestures(
        plotEl,
        {
            onScrub: px => {
                if (px === null || !index.length || plotW <= 0) {
                    store.set(null);
                    return;
                }
                store.set(index[nearestIndex(index, x.invert(Math.max(0, Math.min(plotW, px))))]);
            },
            onBrush: setBrush,
            onBrushEnd: (a, b) => {
                if (!bounds) return;
                const lo = Math.max(0, Math.min(a, b));
                const hi = Math.min(plotW, Math.max(a, b));
                if (hi - lo < 8) return;
                commit(clampDomain([x.invert(lo), x.invert(hi)], bounds, MIN_SPAN));
            },
            onZoomStart: px => {
                if (!domain) return;
                const anchor = domain[0] + (Math.max(0, Math.min(plotW, px)) / Math.max(1, plotW)) * (domain[1] - domain[0]);
                zoomRef.current = { start: domain, anchor, latest: domain };
            },
            onZoom: (px, ratio) => {
                const z = zoomRef.current;
                if (!z || !bounds || plotW <= 0) return;
                z.latest = zoomAt(z.start, z.anchor, Math.max(0, Math.min(1, px / plotW)), ratio, bounds, MIN_SPAN);
                setLive(z.latest);
            },
            onZoomEnd: () => {
                const z = zoomRef.current;
                zoomRef.current = null;
                if (z) commit(z.latest);
            },
            onPan: dpx => {
                if (!committed || !bounds || plotW <= 0) return;
                commit(panBy(committed, (dpx / plotW) * (committed[1] - committed[0]), bounds));
            },
            onReset: () => commit(null),
        },
        { plotLeft: LEFT, zoomable: !!bounds, zoomed },
    );

    const onKeyDown = (e: KeyboardEvent<HTMLDivElement>) => {
        if (!committed || !bounds || !index.length) return;
        const cur = store.get();
        const n = index.length;
        let i = cur === null ? -1 : nearestIndex(index, cur);
        const span = committed[1] - committed[0];
        switch (e.key) {
            case 'ArrowLeft':
                i = i < 0 ? 0 : Math.max(0, i - (e.shiftKey ? 6 : 1));
                break;
            case 'ArrowRight':
                i = i < 0 ? 0 : Math.min(n - 1, i + (e.shiftKey ? 6 : 1));
                break;
            case 'Home':
                i = 0;
                break;
            case 'End':
                i = n - 1;
                break;
            case 'Escape':
                if (cur !== null) store.set(null);
                else if (zoomed) commit(null);
                else return;
                e.preventDefault();
                return;
            case '+':
            case '=':
            case '-':
            case '_': {
                const anchor = cur ?? (committed[0] + committed[1]) / 2;
                const ratio = e.key === '+' || e.key === '=' ? 1.6 : 1 / 1.6;
                commit(zoomAt(committed, anchor, Math.max(0, Math.min(1, (anchor - committed[0]) / span)), ratio, bounds, MIN_SPAN));
                e.preventDefault();
                return;
            }
            case '0':
                commit(null);
                e.preventDefault();
                return;
            default:
                return;
        }
        e.preventDefault();
        const v = index[i];
        store.set(v);
        if (v < committed[0] || v > committed[1]) {
            commit(panBy(committed, v < committed[0] ? v - committed[0] - span * 0.1 : v - committed[1] + span * 0.1, bounds));
        }
    };

    const hasData = segs.length > 0 || panels.length > 0;
    const ready = hasData && width > 0 && !!domain && plotW > 0;
    const hypSig = segs.length ? `${segs.length}:${segs[0].x0}:${segs[segs.length - 1].x1}` : '0';
    const ctx: ReadoutContext = { store, segs, segStarts, panels, bounds, asleepMin: totals.asleep };

    return (
        <div className={['gchart', className ?? ''].join(' ').trim()}>
            <Readout ctx={ctx} />
            <div
                ref={plotRef}
                className="gchart-plot"
                style={{ height: totalH }}
                tabIndex={0}
                role="group"
                aria-roledescription="interactive sleep timeline"
                aria-label="Sleep stages with heart rate and HRV. Arrow keys move through the night, plus and minus zoom, 0 resets."
                data-no-swipe=""
                onKeyDown={onKeyDown}
                onFocus={() => setFocused(true)}
                onBlur={() => setFocused(false)}
            >
                {ready && (
                    <svg width={width} height={totalH} aria-hidden="true">
                        <defs>
                            {LANES.map(s => <VGradient key={s} id={`${uid}-${s}`} color={STAGE_COLOR[s]} from={1} to={0.72} />)}
                            {panels.map(p => <VGradient key={p.key} id={`${uid}-p${p.key}`} color={p.color} from={0.28} to={0} />)}
                            <clipPath id={`${uid}-clip`}>
                                <rect x={-2} y={-6} width={plotW + 4} height={contentH + 12} />
                            </clipPath>
                        </defs>
                        <g transform={`translate(${LEFT},${TOP})`}>
                            {/* Lane tracks and labels */}
                            {LANES.map(s => (
                                <g key={s}>
                                    <rect x={0} y={laneTop(s)} width={plotW} height={LANE_H} rx={LANE_H / 2} style={{ fill: 'var(--g-surface)' }} />
                                    <text className="gchart-axis-text" x={-8} y={laneTop(s) + LANE_H / 2} dy="0.34em" textAnchor="end">
                                        {STAGE_LABEL[s]}
                                    </text>
                                </g>
                            ))}
                            {panelGeoms.map(g => (
                                <g key={g.p.key} className="gchart-axis">
                                    <text x={-8} y={g.p.top + 12} textAnchor="end" style={{ fill: g.p.color, fillOpacity: 1 }}>{g.p.label}</text>
                                    <text x={-8} y={g.p.top + 25} textAnchor="end">{g.p.unit}</text>
                                    {g.ticks.map((t, k) => (
                                        <text key={k} x={plotW + 6} y={g.y(t)} dy="0.34em" textAnchor="start">{formatNumber(t, 0)}</text>
                                    ))}
                                    <line
                                        x1={0} x2={plotW}
                                        y1={Math.round(g.p.top + PANEL_H) + 0.5} y2={Math.round(g.p.top + PANEL_H) + 0.5}
                                        style={{ stroke: 'var(--g-border)' }}
                                        shapeRendering="crispEdges"
                                    />
                                </g>
                            ))}
                            <XLabels ticks={xTicks} x={x} plotW={plotW} y={contentH + 16} />
                            <g clipPath={`url(#${uid}-clip)`}>
                                <motion.g
                                    key={hypSig}
                                    initial={reduceMotion ? false : { opacity: 0 }}
                                    animate={{ opacity: 1 }}
                                    transition={{ duration: 0.6, ease: EASE }}
                                >
                                    <path d={hypGeom.links} fill="none" style={{ stroke: 'var(--g-text-muted)' }} strokeOpacity={0.28} strokeWidth={1} />
                                    {hypGeom.blocks.map(b => (
                                        <g key={b.key}>
                                            <rect
                                                x={b.x - 1.5} y={laneTop(b.stage) - 1.5} width={b.w + 3} height={LANE_H + 3}
                                                rx={Math.min(6, (b.w + 3) / 2)}
                                                style={{ fill: STAGE_COLOR[b.stage] }}
                                                fillOpacity={0.2}
                                            />
                                            <rect
                                                x={b.x} y={laneTop(b.stage)} width={b.w} height={LANE_H}
                                                rx={Math.min(4.5, b.w / 2)}
                                                fill={`url(#${uid}-${b.stage})`}
                                            />
                                        </g>
                                    ))}
                                </motion.g>
                                {panelGeoms.map(g => (
                                    <motion.g
                                        key={`${g.p.key}:${g.p.xs.length}:${g.p.xs[0]}`}
                                        initial={reduceMotion ? false : { opacity: 0 }}
                                        animate={{ opacity: 1 }}
                                        transition={{ duration: 0.6, ease: EASE, delay: 0.08 }}
                                    >
                                        <path d={g.fill} fill={`url(#${uid}-p${g.p.key})`} />
                                        <GlowPath d={g.line} color={g.p.color} width={1.75} />
                                    </motion.g>
                                ))}
                            </g>
                            {brush && (
                                <rect
                                    x={Math.max(0, Math.min(brush[0], brush[1]))}
                                    y={-2}
                                    width={Math.min(plotW, Math.max(brush[0], brush[1])) - Math.max(0, Math.min(brush[0], brush[1]))}
                                    height={contentH + 4}
                                    rx={4}
                                    style={{ fill: 'var(--g-text)', stroke: 'var(--g-border-strong)' }}
                                    fillOpacity={0.07}
                                />
                            )}
                        </g>
                    </svg>
                )}
                {ready && (
                    <TimelineCrosshair
                        store={store}
                        x={x}
                        d0={d0}
                        d1={d1}
                        width={width}
                        height={totalH}
                        contentH={contentH}
                        segs={segs}
                        segStarts={segStarts}
                        panels={panelGeoms.map(g => ({ p: g.p, y: g.y }))}
                        focused={focused}
                    />
                )}
                {ready && zoomed && <ResetChip onClick={() => commit(null)} right={RIGHT + 2} top={TOP} />}
                {!hasData && width > 0 && <EmptyMessage>No sleep data for this night</EmptyMessage>}
            </div>
            {showTotals && segs.length > 0 && (
                <div className="gchart-totals">
                    {(['deep', 'light', 'rem', 'awake'] as Stage[]).map(s => (
                        <div key={s} className="gchart-total">
                            <span className="gchart-total-name">
                                <span className="gchart-dot" style={{ color: STAGE_COLOR[s] }} aria-hidden="true" />
                                {STAGE_LABEL[s]}
                                {s !== 'awake' && totals.asleep > 0 && (
                                    <span className="gchart-total-pct">{Math.round((totals.t[s] / totals.asleep) * 100)}%</span>
                                )}
                            </span>
                            <span className="gchart-total-value">{formatMinutes(totals.t[s])}</span>
                        </div>
                    ))}
                </div>
            )}
        </div>
    );
}

interface ReadoutContext {
    store: ScrubStore;
    segs: Segment[];
    segStarts: Float64Array;
    panels: Panel[];
    bounds: Domain | null;
    asleepMin: number;
}

function valueAt(p: Panel, t: number): number | null {
    const i = nearestIndex(p.xs, t);
    if (i < 0 || Math.abs(p.xs[i] - t) > p.tol) return null;
    const v = p.ys[i];
    return Number.isNaN(v) ? null : v;
}

/** The line above the timeline: the scrubbed moment, or a summary of the night. */
const Readout = memo(function Readout({ ctx }: { ctx: ReadoutContext }) {
    const t = useScrubValue(ctx.store);
    if (t === null) {
        if (!ctx.bounds) return <div className="gchart-readout" />;
        return (
            <div className="gchart-readout">
                <span><strong>{fmtClock(ctx.bounds[0])}</strong> – <strong>{fmtClock(ctx.bounds[1])}</strong></span>
                {ctx.asleepMin > 0 && (
                    <>
                        <span className="gchart-readout-sep">·</span>
                        <span><strong>{formatMinutes(ctx.asleepMin)}</strong> asleep</span>
                    </>
                )}
            </div>
        );
    }
    const seg = stageAt(ctx.segs, ctx.segStarts, t);
    const parts: { key: string; node: ReactNode }[] = [];
    if (seg) {
        parts.push({ key: 'stage', node: <strong style={{ color: STAGE_COLOR[seg.stage] }}>{STAGE_LABEL[seg.stage]}</strong> });
    }
    for (const p of ctx.panels) {
        const v = valueAt(p, t);
        parts.push({
            key: p.key,
            node: <span>{p.label} <strong>{v === null ? '–' : formatNumber(v, 0)}</strong> {p.unit}</span>,
        });
    }
    return (
        <div className="gchart-readout" aria-hidden="true">
            <strong>{fmtClock(t)}</strong>
            {parts.map(part => (
                <span key={part.key} style={{ display: 'contents' }}>
                    <span className="gchart-readout-sep">·</span>
                    {part.node}
                </span>
            ))}
        </div>
    );
});

const TimelineCrosshair = memo(function TimelineCrosshair({ store, x, d0, d1, width, height, contentH, segs, segStarts, panels, focused }: {
    store: ScrubStore;
    x: Scale;
    d0: number;
    d1: number;
    width: number;
    height: number;
    contentH: number;
    segs: Segment[];
    segStarts: Float64Array;
    panels: { p: Panel; y: Scale }[];
    focused: boolean;
}) {
    const t = useScrubValue(store);
    if (t === null || t < d0 || t > d1) return null;
    const px = x(t);
    const seg = stageAt(segs, segStarts, t);
    const lx = Math.round(px) + 0.5;
    const speech = [
        fmtClock(t),
        seg ? STAGE_LABEL[seg.stage] : null,
        ...panels.map(({ p }) => {
            const v = valueAt(p, t);
            return v === null ? null : `${p.label} ${formatNumber(v, 0)} ${p.unit}`;
        }),
    ].filter(Boolean).join(', ');
    return (
        <>
            <svg className="gchart-overlay" width={width} height={height} aria-hidden="true">
                <g transform={`translate(${LEFT},${TOP})`}>
                    {seg && (
                        <rect
                            x={x(Math.max(seg.x0, d0)) - 2}
                            y={laneTop(seg.stage) - 2}
                            width={Math.max(4, x(Math.min(seg.x1, d1)) - x(Math.max(seg.x0, d0)) + 4)}
                            height={LANE_H + 4}
                            rx={6}
                            fill="none"
                            style={{ stroke: STAGE_COLOR[seg.stage] }}
                            strokeWidth={1.5}
                        />
                    )}
                    <line x1={lx} x2={lx} y1={-2} y2={contentH} style={{ stroke: 'var(--g-text)' }} strokeOpacity={0.4} strokeWidth={1} />
                    {panels.map(({ p, y }) => {
                        const v = valueAt(p, t);
                        return v === null ? null : <GlowDot key={p.key} cx={px} cy={y(v)} color={p.color} r={3.5} />;
                    })}
                </g>
            </svg>
            {focused && <div className="gchart-sr" aria-live="polite">{speech}</div>}
        </>
    );
});
