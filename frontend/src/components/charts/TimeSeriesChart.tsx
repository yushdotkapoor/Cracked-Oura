/*
 * TimeSeriesChart: glowing lines / areas / bars over time with scrub (crosshair + glass
 * tooltip), zoom (brush, pinch, ctrl/⌘ + wheel), legend toggles, dual axes, baseline bands and
 * event markers. See types.ts for the props.
 */
import { memo, useCallback, useEffect, useEffectEvent, useMemo, useRef, useState, type KeyboardEvent } from 'react';
import { motion, useReducedMotion } from 'motion/react';
import { scaleLinear, type ScaleLinear } from 'd3-scale';
import { area as d3area, curveLinear, curveMonotoneX, curveStepAfter, line as d3line } from 'd3-shape';
import type { Series, TimeRange, TimeSeriesChartProps, XType } from './types';
import {
    bisectLeft, bisectRight, inferXType, medianStep, nearestIndex, parseBand, parseMarkers, parseSeries,
    projectPoints, unionXs, visibleSlice, yExtentIn, type ParsedBand, type ParsedMarker, type ParsedSeries,
} from './internal/data';
import { alignedDomain, estimateTextWidth, formatNumber, makeTickFormat, withUnit } from './internal/format';
import { DAY, HOUR, MINUTE, fmtTooltipTime, parseT, timeTicks, toTString, yearOf } from './internal/time';
import { clampDomain, isZoomed, panBy, zoomAt, type Domain } from './internal/zoom';
import { useScrubStore, useScrubValue, type ScrubStore } from './internal/scrubStore';
import { useElementSize } from './internal/useElementSize';
import { useChartGestures } from './internal/useChartGestures';
import { useSvgId } from './internal/ids';
import { XLabels, YGrid, YLabels } from './internal/axes';
import { ChartTooltip, EmptyMessage, GlowDot, GlowPath, LegendChips, ResetChip, VGradient, type TooltipRow } from './internal/ui';
import { barPath } from './internal/paths';

type YScale = ScaleLinear<number, number>;

interface AxisInfo {
    scale: YScale;
    ticks: number[];
    format: (v: number) => string;
}

interface Geometry {
    width: number;
    height: number;
    left: number;
    right: number;
    top: number;
    bottom: number;
    plotW: number;
    plotH: number;
}

interface SeriesGeom {
    p: ParsedSeries;
    gradId: string;
    sig: string;
    line: string;
    area: string;
    bars: string;
    dots: [number, number][];
    dense: boolean;
}

const EASE = [0.22, 1, 0.36, 1] as const;
const MARGIN_TOP = 10;
const MARGIN_BOTTOM = 24;

function finiteRange(lo: number, hi: number): [number, number] | null {
    return lo <= hi && Number.isFinite(lo) && Number.isFinite(hi) ? [lo, hi] : null;
}

/** y domain + ticks for the series on one axis, from the values inside [d0, d1]. */
function buildAxis(
    list: ParsedSeries[],
    bands: ParsedBand[],
    d0: number,
    d1: number,
    plotH: number,
    fixed: [number, number] | undefined,
    alignTo: number | null,
    tickFormat: ((v: number) => string) | undefined,
): AxisInfo {
    let count = Math.max(2, Math.min(6, Math.round(plotH / 48)));
    let lo = Infinity;
    let hi = -Infinity;
    const take = (e: [number, number] | null) => {
        if (!e) return;
        if (e[0] < lo) lo = e[0];
        if (e[1] > hi) hi = e[1];
    };
    if (!fixed) {
        for (const p of list) take(yExtentIn(p.xs, p.ys, d0, d1));
        for (const b of bands) {
            take(yExtentIn(b.xs, b.lo, d0, d1));
            take(yExtentIn(b.xs, b.hi, d0, d1));
        }
        if (!finiteRange(lo, hi)) {
            // Nothing in view: fall back to all values so the axis doesn't jump to 0..1.
            for (const p of list) take(yExtentIn(p.xs, p.ys, -Infinity, Infinity));
        }
        if (!finiteRange(lo, hi)) { lo = 0; hi = 1; }
        if (list.some(p => p.s.kind === 'bar')) {
            lo = Math.min(lo, 0);
            hi = Math.max(hi, 0);
        }
        if (lo === hi) {
            const pad = Math.abs(lo) * 0.1 || 1;
            lo -= pad;
            hi += pad;
        } else {
            const pad = (hi - lo) * 0.08;
            if (lo !== 0) lo -= pad;
            hi += pad;
        }
    } else {
        [lo, hi] = fixed;
    }

    let scale: YScale;
    let ticks: number[];
    if (fixed) {
        scale = scaleLinear().domain(fixed).range([plotH, 0]);
        ticks = scale.ticks(count);
    } else if (alignTo !== null && alignTo > 0) {
        const [a, b] = alignedDomain(lo, hi, alignTo);
        scale = scaleLinear().domain([a, b]).range([plotH, 0]);
        ticks = Array.from({ length: alignTo + 1 }, (_, i) => a + ((b - a) * i) / alignTo);
    } else {
        scale = scaleLinear().domain([lo, hi]).range([plotH, 0]).nice(count);
        ticks = scale.ticks(count);
        // d3's tick count is approximate (it can double): keep the grid airy.
        while (ticks.length > count + 2 && count > 2) {
            count--;
            scale = scaleLinear().domain([lo, hi]).range([plotH, 0]).nice(count);
            ticks = scale.ticks(count);
        }
    }
    return { scale, ticks, format: tickFormat ?? makeTickFormat(ticks) };
}

function seriesSignature(p: ParsedSeries): string {
    const n = p.xs.length;
    return n ? `${n}:${p.xs[0]}:${p.xs[n - 1]}:${p.valid}` : '0';
}

export function TimeSeriesChart(props: TimeSeriesChartProps) {
    const {
        series,
        bands,
        markers,
        height = 220,
        range,
        onRangeChange,
        onScrub,
        syncId,
        yDomain,
        rightDomain,
        formatValue,
        formatTick,
        emptyMessage = 'No data for this period',
        showLegend,
        fillHeight = false,
        showPoints = false,
        zoomable = true,
        className,
        ariaLabel,
    } = props;
    const controlled = Object.prototype.hasOwnProperty.call(props, 'range');
    const uid = useSvgId('tsc');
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

    const xType: XType = useMemo(() => props.xType ?? inferXType(series), [props.xType, series]);
    const parsed = useMemo(() => series.map(parseSeries), [series]);
    const [hiddenMap, setHiddenMap] = useState<Record<string, boolean>>({});
    const visible = useMemo(
        () => parsed.filter(p => !(hiddenMap[p.s.id] ?? p.s.hidden ?? false)),
        [parsed, hiddenMap],
    );
    const pBands = useMemo(() => (bands ?? []).map(parseBand), [bands]);
    // Bands live on the left axis: hide them with the last visible left-axis series.
    const hasLeftDefined = parsed.some(p => p.s.axis !== 'right');
    const bandsOn = !hasLeftDefined || visible.some(p => p.s.axis !== 'right');
    const shownBands = useMemo(() => (bandsOn ? pBands : []), [bandsOn, pBands]);
    const pMarkers = useMemo(() => parseMarkers(markers), [markers]);

    // Snap targets for the crosshair: every x of the visible series plus marker times.
    const index = useMemo(
        () => unionXs([...visible.map(p => p.xs), Float64Array.from(pMarkers, m => m.x)]),
        [visible, pMarkers],
    );
    const allIndex = useMemo(() => unionXs(parsed.map(p => p.xs)), [parsed]);
    const step = useMemo(() => medianStep(allIndex) || (xType === 'day' ? DAY : 5 * MINUTE), [allIndex, xType]);
    const hasBars = parsed.some(p => p.s.kind === 'bar');
    const edgePad = hasBars ? step / 2 : 0;
    const minSpan = xType === 'day' ? Math.max(2 * DAY, step * 2) : Math.max(step * 6, 10 * MINUTE);

    const hasAnyData = parsed.some(p => p.valid > 0) || pBands.some(b => b.lo.some(Number.isFinite));
    const dataExtent = useMemo((): Domain | null => {
        if (!hasAnyData) return null;
        let lo = Infinity;
        let hi = -Infinity;
        for (const p of parsed) {
            if (!p.xs.length) continue;
            lo = Math.min(lo, p.xs[0]);
            hi = Math.max(hi, p.xs[p.xs.length - 1]);
        }
        for (const b of pBands) {
            if (!b.xs.length) continue;
            lo = Math.min(lo, b.xs[0]);
            hi = Math.max(hi, b.xs[b.xs.length - 1]);
        }
        if (!(lo <= hi)) return null;
        if (lo === hi) {
            const pad = xType === 'day' ? DAY : HOUR / 2;
            return [lo - pad, hi + pad];
        }
        return [lo - edgePad, hi + edgePad];
    }, [hasAnyData, parsed, pBands, xType, edgePad]);

    const rStart = range?.start;
    const rEnd = range?.end;
    const rangeKey = rStart && rEnd ? `${rStart}|${rEnd}` : '';
    const rangeDomain = useMemo((): Domain | null => {
        const a = parseT(rStart);
        const b = parseT(rEnd);
        if (!Number.isFinite(a) || !Number.isFinite(b) || b < a) return null;
        return [a - edgePad, b + edgePad];
    }, [rStart, rEnd, edgePad]);

    const bounds = useMemo((): Domain | null => {
        if (!dataExtent) return null;
        if (!rangeDomain) return dataExtent;
        return [Math.min(dataExtent[0], rangeDomain[0]), Math.max(dataExtent[1], rangeDomain[1])];
    }, [dataExtent, rangeDomain]);
    const extentKey = dataExtent ? `${dataExtent[0]}:${dataExtent[1]}` : '';

    // Zoom state. `internal` is the uncontrolled zoom (forgotten when the data extent changes);
    // `emitted` keeps the unrounded domain we reported so a controlled parent echoing it back
    // doesn't snap the view; `live` is the domain during a gesture.
    const [internal, setInternal] = useState<{ key: string; d: Domain } | null>(null);
    const [emitted, setEmitted] = useState<{ key: string; d: Domain } | null>(null);
    const [live, setLive] = useState<Domain | null>(null);
    const [brush, setBrush] = useState<[number, number] | null>(null);
    const [focused, setFocused] = useState(false);

    const committed = useMemo((): Domain | null => {
        if (!bounds) return null;
        let d: Domain | null;
        if (controlled) d = rangeDomain && emitted && emitted.key === rangeKey ? emitted.d : rangeDomain;
        else d = internal && internal.key === extentKey ? internal.d : null;
        return d ? clampDomain(d, bounds, minSpan) : bounds;
    }, [bounds, controlled, rangeDomain, emitted, rangeKey, internal, extentKey, minSpan]);
    const domain = live ?? committed;
    const zoomed = isZoomed(committed, bounds);

    // --- Geometry ---------------------------------------------------------------------------
    // Right-axis series only get their own axis when something is on the left.
    const leftSeries = useMemo(() => {
        const l = visible.filter(p => p.s.axis !== 'right');
        return l.length ? l : visible;
    }, [visible]);
    const rightSeries = useMemo(
        () => (visible.some(p => p.s.axis !== 'right') ? visible.filter(p => p.s.axis === 'right') : []),
        [visible],
    );
    const width = size.width;
    const totalH = fillHeight ? size.height : height;
    const plotH = Math.max(0, totalH - MARGIN_TOP - MARGIN_BOTTOM);
    const yFrom: Domain = committed ?? [0, 1];
    const y0 = yFrom[0];
    const y1 = yFrom[1];

    const leftFmt = useMemo(() => (formatTick ? (v: number) => formatTick(v, 'left') : undefined), [formatTick]);
    const rightFmt = useMemo(() => (formatTick ? (v: number) => formatTick(v, 'right') : undefined), [formatTick]);
    const leftAxis = useMemo(
        () => buildAxis(leftSeries, shownBands, y0, y1, plotH, yDomain, null, leftFmt),
        [leftSeries, shownBands, y0, y1, plotH, yDomain, leftFmt],
    );
    const rightAxis = useMemo(() => {
        if (!rightSeries.length) return null;
        const k = leftSeries.length && !rightDomain ? leftAxis.ticks.length - 1 : null;
        return buildAxis(rightSeries, [], y0, y1, plotH, rightDomain, k, rightFmt);
    }, [rightSeries, leftSeries.length, rightDomain, leftAxis.ticks.length, y0, y1, plotH, rightFmt]);

    const showLeftAxis = leftSeries.length > 0 || shownBands.length > 0;
    const leftW = showLeftAxis ? Math.max(...leftAxis.ticks.map(t => estimateTextWidth(leftAxis.format(t))), 10) : 0;
    const rightW = rightAxis ? Math.max(...rightAxis.ticks.map(t => estimateTextWidth(rightAxis.format(t))), 10) : 0;
    const geom: Geometry = {
        width,
        height: totalH,
        left: showLeftAxis ? Math.ceil(leftW + 10) : 8,
        right: rightAxis ? Math.ceil(rightW + 10) : 10,
        top: MARGIN_TOP,
        bottom: MARGIN_BOTTOM,
        plotW: 0,
        plotH,
    };
    geom.plotW = Math.max(0, width - geom.left - geom.right);
    const plotW = geom.plotW;

    const d0 = domain ? domain[0] : 0;
    const d1 = domain ? domain[1] : 1;
    const x = useMemo(() => scaleLinear().domain([d0, d1]).range([0, plotW]), [d0, d1, plotW]);
    const xTicks = useMemo(() => timeTicks(d0, d1, plotW, xType), [d0, d1, plotW, xType]);
    const yFor = useCallback(
        (p: ParsedSeries) => (rightAxis && rightSeries.includes(p) ? rightAxis.scale : leftAxis.scale),
        [leftAxis, rightAxis, rightSeries],
    );

    const geoms = useMemo((): SeriesGeom[] => {
        if (!domain || plotW <= 0 || plotH <= 0) return [];
        const bars = visible.filter(p => p.s.kind === 'bar');
        const slot = Math.max(1, (step / (d1 - d0)) * plotW);
        const groupW = Math.min(slot * 0.72, 28 * Math.max(1, bars.length));
        const barW = bars.length ? Math.max(1, groupW / bars.length - (bars.length > 1 ? 1 : 0)) : 0;
        return visible.map((p, si) => {
            const y = yFor(p);
            const kind = p.s.kind ?? 'line';
            const gradId = `${uid}-g${si}`;
            const sig = seriesSignature(p);
            const [i0, i1] = visibleSlice(p.xs, d0, d1);
            if (kind === 'bar') {
                const j = bars.indexOf(p);
                const off = -groupW / 2 + j * (groupW / bars.length);
                const [lo, hi] = y.domain();
                const base = y(Math.min(Math.max(0, lo), hi));
                let path = '';
                for (let i = i0; i < i1; i++) {
                    const v = p.ys[i];
                    if (Number.isNaN(v)) continue;
                    path += barPath(x(p.xs[i]) + off, barW, y(v), base);
                }
                return { p, gradId, sig, line: '', area: '', bars: path, dots: [], dense: false };
            }
            const { px, py, decimated } = projectPoints(p.xs, p.ys, i0, i1, x, y, plotW);
            const curve = kind === 'step' ? curveStepAfter : decimated ? curveLinear : curveMonotoneX;
            const idx = Array.from({ length: px.length }, (_, i) => i);
            const defined = (i: number) => !Number.isNaN(py[i]);
            const line = d3line<number>().defined(defined).x(i => px[i]).y(i => py[i]).curve(curve)(idx) ?? '';
            const area = kind === 'area'
                ? d3area<number>().defined(defined).x(i => px[i]).y0(plotH).y1(i => py[i]).curve(curve)(idx) ?? ''
                : '';
            const dots: [number, number][] = [];
            const dense = px.length > plotW / 5;
            for (let i = 0; i < px.length; i++) {
                if (!defined(i)) continue;
                const lone = !(i > 0 && defined(i - 1)) && !(i < px.length - 1 && defined(i + 1));
                if (lone || (showPoints && !dense)) dots.push([px[i], py[i]]);
            }
            return { p, gradId, sig, line, area, bars: '', dots, dense: decimated || px.length > plotW / 2 };
        });
    }, [domain, plotW, plotH, visible, step, d0, d1, yFor, uid, x, showPoints]);

    const bandGeoms = useMemo(() => {
        if (!domain || plotW <= 0) return [];
        const y = leftAxis.scale;
        return shownBands.map((b, bi) => {
            const [i0, i1] = visibleSlice(b.xs, d0, d1);
            const idx: number[] = [];
            for (let i = i0; i < i1; i++) idx.push(i);
            const ok = (i: number) => Number.isFinite(b.lo[i]) && Number.isFinite(b.hi[i]);
            const fill = d3area<number>().defined(ok).x(i => x(b.xs[i])).y0(i => y(b.lo[i])).y1(i => y(b.hi[i])).curve(curveMonotoneX)(idx) ?? '';
            const edgeHi = d3line<number>().defined(ok).x(i => x(b.xs[i])).y(i => y(b.hi[i])).curve(curveMonotoneX)(idx) ?? '';
            const edgeLo = d3line<number>().defined(ok).x(i => x(b.xs[i])).y(i => y(b.lo[i])).curve(curveMonotoneX)(idx) ?? '';
            return { id: `${uid}-b${bi}`, color: b.band.color ?? 'var(--g-text-muted)', fill, edgeHi, edgeLo };
        });
    }, [domain, plotW, leftAxis.scale, shownBands, d0, d1, x, uid]);

    const markerGeoms = useMemo(
        () => (domain ? pMarkers.filter(m => m.x >= d0 && m.x <= d1).map(m => ({ m, px: x(m.x) })) : []),
        [domain, pMarkers, d0, d1, x],
    );

    // --- Scrub ------------------------------------------------------------------------------
    const store = useScrubStore(syncId);
    const emitScrub = useEffectEvent((v: number | null) => {
        onScrub?.(v === null ? null : toTString(v, xType));
    });
    useEffect(() => store.subscribe(() => emitScrub(store.get())), [store]);

    const commit = (d: Domain | null) => {
        setLive(null);
        const full = !d || !bounds || !isZoomed(d, bounds);
        const r: TimeRange | null = full || !d
            ? null
            : { start: toTString(d[0] + edgePad, xType), end: toTString(d[1] - edgePad, xType) };
        if (controlled) setEmitted(r && d ? { key: `${r.start}|${r.end}`, d } : null);
        else setInternal(full || !d ? null : { key: extentKey, d });
        onRangeChange?.(r);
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
                const v = x.invert(Math.max(0, Math.min(plotW, px)));
                store.set(index[nearestIndex(index, v)]);
            },
            onBrush: setBrush,
            onBrushEnd: (a, b) => {
                if (!bounds || plotW <= 0) return;
                const lo = Math.max(0, Math.min(a, b));
                const hi = Math.min(plotW, Math.max(a, b));
                if (hi - lo < 8) return;
                commit(clampDomain([x.invert(lo), x.invert(hi)], bounds, minSpan));
            },
            onZoomStart: px => {
                if (!domain) return;
                const anchor = domain[0] + (Math.max(0, Math.min(plotW, px)) / Math.max(1, plotW)) * (domain[1] - domain[0]);
                zoomRef.current = { start: domain, anchor, latest: domain };
            },
            onZoom: (px, ratio) => {
                const z = zoomRef.current;
                if (!z || !bounds || plotW <= 0) return;
                const frac = Math.max(0, Math.min(1, px / plotW));
                z.latest = zoomAt(z.start, z.anchor, frac, ratio, bounds, minSpan);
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
        { plotLeft: geom.left, zoomable: zoomable && !!bounds, zoomed },
    );

    const onKeyDown = (e: KeyboardEvent<HTMLDivElement>) => {
        if (!committed || !bounds || !index.length) return;
        const cur = store.get();
        const n = index.length;
        const vis0 = Math.min(n - 1, bisectLeft(index, committed[0]));
        const vis1 = Math.max(0, bisectRight(index, committed[1]) - 1);
        let i = cur === null ? -1 : nearestIndex(index, cur);
        const span = committed[1] - committed[0];
        switch (e.key) {
            case 'ArrowLeft':
                i = i < 0 ? vis1 : Math.max(0, i - (e.shiftKey ? 10 : 1));
                break;
            case 'ArrowRight':
                i = i < 0 ? vis1 : Math.min(n - 1, i + (e.shiftKey ? 10 : 1));
                break;
            case 'Home':
                i = vis0;
                break;
            case 'End':
                i = vis1;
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
                if (!zoomable) return;
                const anchor = cur ?? (committed[0] + committed[1]) / 2;
                const frac = (anchor - committed[0]) / span;
                const ratio = e.key === '+' || e.key === '=' ? 1.6 : 1 / 1.6;
                commit(zoomAt(committed, anchor, Math.max(0, Math.min(1, frac)), ratio, bounds, minSpan));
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
            const delta = v < committed[0] ? v - committed[0] - span * 0.1 : v - committed[1] + span * 0.1;
            commit(panBy(committed, delta, bounds));
        }
    };

    // --- Render ------------------------------------------------------------------------------
    const legendOn = showLegend ?? series.length > 1;
    const hasVisibleData = visible.some(p => p.valid > 0) || (visible.length > 0 && shownBands.length > 0 && hasAnyData);
    const message = !hasAnyData
        ? emptyMessage
        : !visible.length
            ? 'All series hidden'
            : !hasVisibleData
                ? 'No data for the selected series'
                : null;
    const label = ariaLabel ?? `Chart: ${series.map(s => s.label).join(', ') || 'no series'}`;
    const ready = width > 0 && plotH > 0 && !!domain && !message;
    const multiYear = dataExtent ? yearOf(dataExtent[0]) !== yearOf(dataExtent[1]) : false;
    const tol = Math.max(step * 0.5, 1);

    const overlay: OverlayContext | null = ready
        ? {
            store, x, geom, d0, d1, tol, xType, multiYear, formatValue, focused,
            rows: visible.map(p => ({ p, y: yFor(p) })),
            bands: shownBands, bandScale: leftAxis.scale, markers: pMarkers,
        }
        : null;

    return (
        <div className={['gchart', fillHeight ? 'gchart--fill' : '', className ?? ''].join(' ').trim()}>
            {legendOn && (
                <LegendChips
                    items={parsed.map(p => ({ id: p.s.id, label: p.s.label, color: p.s.color, on: !(hiddenMap[p.s.id] ?? p.s.hidden ?? false) }))}
                    onToggle={id => setHiddenMap(m => {
                        const cur = parsed.find(p => p.s.id === id);
                        const hidden = m[id] ?? cur?.s.hidden ?? false;
                        return { ...m, [id]: !hidden };
                    })}
                />
            )}
            <div
                ref={plotRef}
                className={zoomable ? 'gchart-plot' : 'gchart-plot gchart-plot--static'}
                style={fillHeight ? undefined : { height }}
                tabIndex={0}
                role="group"
                aria-roledescription="interactive chart"
                aria-label={`${label}. Arrow keys read values${zoomable ? ', plus and minus zoom, 0 resets' : ''}.`}
                data-no-swipe=""
                onKeyDown={onKeyDown}
                onFocus={() => setFocused(true)}
                onBlur={() => setFocused(false)}
            >
                {ready && domain && (
                    <svg width={width} height={totalH} aria-hidden="true">
                        <defs>
                            {geoms.map(g => (
                                <VGradient
                                    key={g.gradId}
                                    id={g.gradId}
                                    color={g.p.s.color}
                                    from={g.p.s.kind === 'bar' ? 0.95 : 0.34}
                                    to={g.p.s.kind === 'bar' ? 0.32 : 0}
                                />
                            ))}
                            {bandGeoms.map(b => <VGradient key={b.id} id={b.id} color={b.color} from={0.14} to={0.05} />)}
                            <clipPath id={`${uid}-clip`}>
                                <rect x={-5} y={-8} width={plotW + 10} height={plotH + 16} />
                            </clipPath>
                        </defs>
                        <g transform={`translate(${geom.left},${geom.top})`}>
                            <YGrid ys={leftAxis.ticks.map(t => leftAxis.scale(t))} plotW={plotW} />
                            {showLeftAxis && (
                                <YLabels
                                    ticks={leftAxis.ticks}
                                    y={leftAxis.scale}
                                    format={leftAxis.format}
                                    side="left"
                                    plotW={plotW}
                                    color={rightAxis && leftSeries.length === 1 ? leftSeries[0].s.color : undefined}
                                />
                            )}
                            {rightAxis && (
                                <YLabels
                                    ticks={rightAxis.ticks}
                                    y={rightAxis.scale}
                                    format={rightAxis.format}
                                    side="right"
                                    plotW={plotW}
                                    color={rightSeries.length === 1 ? rightSeries[0].s.color : undefined}
                                />
                            )}
                            <XLabels ticks={xTicks} x={x} plotW={plotW} y={plotH + 17} />
                            <g clipPath={`url(#${uid}-clip)`}>
                                {bandGeoms.map(b => (
                                    <g key={b.id}>
                                        <path d={b.fill} fill={`url(#${b.id})`} />
                                        <path d={b.edgeHi} fill="none" style={{ stroke: b.color }} strokeOpacity={0.3} strokeWidth={1} strokeDasharray="3 3" />
                                        <path d={b.edgeLo} fill="none" style={{ stroke: b.color }} strokeOpacity={0.3} strokeWidth={1} strokeDasharray="3 3" />
                                    </g>
                                ))}
                                {markerGeoms.map(({ m, px }) => (
                                    <line
                                        key={`ml-${m.m.t}-${m.m.label}`}
                                        x1={px} x2={px} y1={0} y2={plotH}
                                        style={{ stroke: m.m.color ?? 'var(--g-warn)' }}
                                        strokeOpacity={0.28}
                                        strokeDasharray="2 4"
                                    />
                                ))}
                                {geoms.map(g => (
                                    <motion.g
                                        key={`${g.p.s.id}|${g.sig}`}
                                        initial={reduceMotion ? false : { opacity: 0, y: 6 }}
                                        animate={{ opacity: 1, y: 0 }}
                                        transition={{ duration: 0.55, ease: EASE }}
                                    >
                                        {g.area && <path d={g.area} fill={`url(#${g.gradId})`} />}
                                        {g.bars && <path d={g.bars} fill={`url(#${g.gradId})`} />}
                                        {g.line && (
                                            <GlowPath
                                                d={g.line}
                                                color={g.p.s.color}
                                                dashed={g.p.s.dashed}
                                                width={g.dense ? 1.25 : g.p.s.kind === 'step' ? 1.75 : 2}
                                                glow={!g.dense}
                                            />
                                        )}
                                        {g.dots.map(([cx, cy], k) => (
                                            <g key={k}>
                                                <circle cx={cx} cy={cy} r={6.5} style={{ fill: g.p.s.color }} fillOpacity={0.16} />
                                                <circle cx={cx} cy={cy} r={3} style={{ fill: g.p.s.color }} />
                                            </g>
                                        ))}
                                    </motion.g>
                                ))}
                            </g>
                            {markerGeoms.map(({ m, px }) => (
                                <g key={`mp-${m.m.t}-${m.m.label}`}>
                                    <circle cx={px} cy={plotH} r={8} style={{ fill: m.m.color ?? 'var(--g-warn)' }} fillOpacity={0.2} />
                                    <circle cx={px} cy={plotH} r={3.5} style={{ fill: m.m.color ?? 'var(--g-warn)', stroke: 'var(--g-bg-1)' }} strokeWidth={1.5}>
                                        <title>{m.m.label}</title>
                                    </circle>
                                </g>
                            ))}
                            {brush && (
                                <rect
                                    x={Math.max(0, Math.min(brush[0], brush[1]))}
                                    y={0}
                                    width={Math.min(plotW, Math.max(brush[0], brush[1])) - Math.max(0, Math.min(brush[0], brush[1]))}
                                    height={plotH}
                                    rx={4}
                                    style={{ fill: 'var(--g-text)', stroke: 'var(--g-border-strong)' }}
                                    fillOpacity={0.07}
                                />
                            )}
                        </g>
                    </svg>
                )}
                {overlay && <ScrubOverlay ctx={overlay} />}
                {ready && zoomed && zoomable && <ResetChip onClick={() => commit(null)} right={geom.right + 2} top={geom.top} />}
                {message && width > 0 && <EmptyMessage>{message}</EmptyMessage>}
            </div>
        </div>
    );
}

interface OverlayContext {
    store: ScrubStore;
    x: YScale;
    geom: Geometry;
    d0: number;
    d1: number;
    tol: number;
    xType: XType;
    multiYear: boolean;
    formatValue?: (v: number, s: Series) => string;
    focused: boolean;
    rows: { p: ParsedSeries; y: YScale }[];
    bands: ParsedBand[];
    bandScale: YScale;
    markers: ParsedMarker[];
}

/** Crosshair, dots and glass tooltip. Subscribes to the scrub store so scrubbing never re-renders the chart. */
const ScrubOverlay = memo(function ScrubOverlay({ ctx }: { ctx: OverlayContext }) {
    const sx = useScrubValue(ctx.store);
    if (sx === null || sx < ctx.d0 - ctx.tol || sx > ctx.d1 + ctx.tol) return null;
    const { geom, x } = ctx;
    const px = x(sx);
    if (px < -1 || px > geom.plotW + 1) return null;

    const tipRows: TooltipRow[] = [];
    const dots: { key: string; cy: number; color: string }[] = [];
    for (const { p, y } of ctx.rows) {
        const i = nearestIndex(p.xs, sx);
        const ok = i >= 0 && Math.abs(p.xs[i] - sx) <= ctx.tol;
        const v = ok ? p.ys[i] : NaN;
        const has = !Number.isNaN(v);
        const text = has
            ? ctx.formatValue
                ? ctx.formatValue(v, p.s)
                : withUnit(formatNumber(v, p.decimals), p.s.unit)
            : '–';
        tipRows.push({ key: p.s.id, color: p.s.color, label: p.s.label, value: text, muted: !has });
        if (has) dots.push({ key: p.s.id, cy: y(v), color: p.s.color });
    }
    ctx.bands.forEach((b, bi) => {
        if (b.band.tooltip === false) return;
        const i = nearestIndex(b.xs, sx);
        if (i < 0 || Math.abs(b.xs[i] - sx) > ctx.tol) return;
        const lo = b.lo[i];
        const hi = b.hi[i];
        if (!Number.isFinite(lo) || !Number.isFinite(hi)) return;
        const ref = ctx.rows.find(r => r.p.s.axis !== 'right');
        const dec = ref ? ref.p.decimals : 0;
        const unit = ref?.p.s.unit;
        const fmt = b.band.formatValue;
        tipRows.push({
            key: `band-${bi}`,
            label: b.band.label ?? 'Usual range',
            value: fmt ? `${fmt(lo)}–${fmt(hi)}` : withUnit(`${formatNumber(lo, dec)}–${formatNumber(hi, dec)}`, unit),
            muted: true,
        });
    });
    for (const m of ctx.markers) {
        if (Math.abs(m.x - sx) <= ctx.tol) {
            tipRows.push({ key: `m-${m.m.t}-${m.m.label}`, color: m.m.color ?? 'var(--g-warn)', label: m.m.label, value: '' });
        }
    }
    const title = fmtTooltipTime(sx, ctx.xType, ctx.multiYear);
    const pxAbs = geom.left + px;
    const lineX = Math.round(px) + 0.5;

    return (
        <>
            <svg className="gchart-overlay" width={geom.width} height={geom.height} aria-hidden="true">
                <g transform={`translate(${geom.left},${geom.top})`}>
                    <line x1={lineX} x2={lineX} y1={0} y2={geom.plotH} style={{ stroke: 'var(--g-text)' }} strokeOpacity={0.35} strokeWidth={1} />
                    {dots.map(d => <GlowDot key={d.key} cx={px} cy={d.cy} color={d.color} />)}
                </g>
            </svg>
            <ChartTooltip anchorX={pxAbs} top={geom.top + 2} containerWidth={geom.width} title={title} rows={tipRows} />
            {ctx.focused && (
                <div className="gchart-sr" aria-live="polite">
                    {`${title}: ${tipRows.map(r => `${r.label} ${r.value}`).join(', ')}`}
                </div>
            )}
        </>
    );
});
