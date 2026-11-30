/* Sparkline: tiny glowing trend line with optional baseline band. No axes, no interaction. */
import { useMemo } from 'react';
import { scaleLinear } from 'd3-scale';
import { area as d3area, curveMonotoneX, line as d3line } from 'd3-shape';
import type { SparklineProps } from './types';
import { parseBand, parsePoints } from './internal/data';
import { useElementSize } from './internal/useElementSize';
import { useSvgId } from './internal/ids';
import { GlowPath, VGradient } from './internal/ui';

const PAD = 4;

export function Sparkline({ points, color, band, height = 32, width = '100%', showLast = true, area = true, className, ariaLabel }: SparklineProps) {
    const [ref, size] = useElementSize<HTMLDivElement>();
    const uid = useSvgId('spk');
    const w = width === '100%' ? size.width : width;
    const data = useMemo(() => parsePoints(points ?? []), [points]);
    const pb = useMemo(() => (band ? parseBand(band) : null), [band]);

    const geo = useMemo(() => {
        const { xs, ys } = data;
        if (w <= 0 || !xs.length) return null;
        let lo = Infinity, hi = -Infinity;
        const take = (v: number) => {
            if (!Number.isFinite(v)) return;
            if (v < lo) lo = v;
            if (v > hi) hi = v;
        };
        ys.forEach(take);
        if (pb) { pb.lo.forEach(take); pb.hi.forEach(take); }
        if (!(lo <= hi)) return { empty: true as const };
        if (lo === hi) { lo -= 1; hi += 1; }
        let x0 = xs[0];
        let x1 = xs[xs.length - 1];
        if (x0 === x1) { x0 -= 1; x1 += 1; }
        const sx = scaleLinear().domain([x0, x1]).range([PAD, w - PAD]);
        const sy = scaleLinear().domain([lo, hi]).range([height - PAD, PAD]);
        const idx = Array.from({ length: xs.length }, (_, i) => i);
        const def = (i: number) => !Number.isNaN(ys[i]);
        const line = d3line<number>().defined(def).x(i => sx(xs[i])).y(i => sy(ys[i])).curve(curveMonotoneX)(idx) ?? '';
        const fill = area
            ? d3area<number>().defined(def).x(i => sx(xs[i])).y0(height).y1(i => sy(ys[i])).curve(curveMonotoneX)(idx) ?? ''
            : '';
        let bandPath = '';
        if (pb && pb.xs.length) {
            const bi = Array.from({ length: pb.xs.length }, (_, i) => i);
            const ok = (i: number) => Number.isFinite(pb.lo[i]) && Number.isFinite(pb.hi[i]);
            bandPath = d3area<number>().defined(ok).x(i => sx(pb.xs[i])).y0(i => sy(pb.lo[i])).y1(i => sy(pb.hi[i])).curve(curveMonotoneX)(bi) ?? '';
        }
        // Isolated points (no neighbour) would be invisible as a line.
        const lone: [number, number][] = [];
        for (let i = 0; i < xs.length; i++) {
            if (def(i) && !(i > 0 && def(i - 1)) && !(i < xs.length - 1 && def(i + 1))) lone.push([sx(xs[i]), sy(ys[i])]);
        }
        let last: [number, number] | null = null;
        for (let i = xs.length - 1; i >= 0; i--) {
            if (def(i)) { last = [sx(xs[i]), sy(ys[i])]; break; }
        }
        return { empty: false as const, line, fill, bandPath, lone, last };
    }, [data, pb, w, height, area]);

    const label = ariaLabel ?? 'Trend';
    return (
        <div
            ref={width === '100%' ? ref : undefined}
            className={className}
            style={{ width: width === '100%' ? '100%' : width, height, minWidth: 0 }}
            role="img"
            aria-label={label}
        >
            {w > 0 && (
                <svg width={w} height={height} style={{ display: 'block', overflow: 'visible' }} aria-hidden="true">
                    {geo && !geo.empty ? (
                        <>
                            <defs>
                                <VGradient id={`${uid}-a`} color={color} from={0.3} to={0} />
                                {pb && <VGradient id={`${uid}-b`} color={pb.band.color ?? 'var(--g-text-muted)'} from={0.2} to={0.08} />}
                            </defs>
                            {geo.bandPath && <path d={geo.bandPath} fill={`url(#${uid}-b)`} />}
                            {geo.fill && <path d={geo.fill} fill={`url(#${uid}-a)`} />}
                            <GlowPath d={geo.line} color={color} width={1.75} />
                            {geo.lone.map(([cx, cy], i) => <circle key={i} cx={cx} cy={cy} r={2} style={{ fill: color }} />)}
                            {showLast && geo.last && (
                                <>
                                    <circle cx={geo.last[0]} cy={geo.last[1]} r={5.5} style={{ fill: color }} fillOpacity={0.22} />
                                    <circle cx={geo.last[0]} cy={geo.last[1]} r={2.5} style={{ fill: color }} />
                                </>
                            )}
                        </>
                    ) : (
                        <line
                            x1={PAD} x2={w - PAD} y1={height / 2} y2={height / 2}
                            style={{ stroke: 'var(--g-text-faint)' }}
                            strokeOpacity={0.5}
                            strokeDasharray="2 4"
                        />
                    )}
                </svg>
            )}
        </div>
    );
}
