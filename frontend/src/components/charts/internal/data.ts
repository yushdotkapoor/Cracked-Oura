/* Data preparation for the chart kit: typed arrays, binary search, decimation. */
import type { Band, Marker, Point, Series, XType } from '../types';
import { autoDecimals } from './format';
import { hasTimePart, parseT } from './time';

export interface ParsedSeries {
    s: Series;
    /** Sorted x (wall-clock ms). */
    xs: Float64Array;
    /** y values, NaN for null. */
    ys: Float64Array;
    /** Number of finite y values. */
    valid: number;
    decimals: number;
}

function toNum(v: unknown): number {
    return typeof v === 'number' && Number.isFinite(v) ? v : NaN;
}

/** Points -> sorted typed arrays (drops unparseable t, keeps null as NaN). */
export function parsePoints(points: Point[]): { xs: Float64Array; ys: Float64Array; valid: number } {
    const n = points.length;
    let xs = new Float64Array(n);
    let ys = new Float64Array(n);
    let k = 0;
    let sorted = true;
    let valid = 0;
    for (let i = 0; i < n; i++) {
        const p = points[i];
        const x = parseT(p?.t);
        if (!Number.isFinite(x)) continue;
        const y = toNum(p.v);
        if (k > 0 && x < xs[k - 1]) sorted = false;
        xs[k] = x;
        ys[k] = y;
        if (!Number.isNaN(y)) valid++;
        k++;
    }
    if (k < n) {
        xs = xs.slice(0, k);
        ys = ys.slice(0, k);
    }
    if (!sorted) {
        const idx = Array.from({ length: k }, (_, i) => i).sort((a, b) => xs[a] - xs[b]);
        const nx = new Float64Array(k);
        const ny = new Float64Array(k);
        idx.forEach((j, i) => { nx[i] = xs[j]; ny[i] = ys[j]; });
        xs = nx;
        ys = ny;
    }
    return { xs, ys, valid };
}

export function parseSeries(s: Series): ParsedSeries {
    const { xs, ys, valid } = parsePoints(s.points ?? []);
    return { s, xs, ys, valid, decimals: s.decimals ?? autoDecimals(ys) };
}

export interface ParsedBand {
    band: Band;
    xs: Float64Array;
    lo: Float64Array;
    hi: Float64Array;
}

export function parseBand(band: Band): ParsedBand {
    const pts = (band.points ?? [])
        .map(p => ({ x: parseT(p.t), lo: toNum(p.low), hi: toNum(p.high) }))
        .filter(p => Number.isFinite(p.x))
        .sort((a, b) => a.x - b.x);
    return {
        band,
        xs: Float64Array.from(pts, p => p.x),
        lo: Float64Array.from(pts, p => p.lo),
        hi: Float64Array.from(pts, p => p.hi),
    };
}

export interface ParsedMarker {
    m: Marker;
    x: number;
}

export function parseMarkers(markers: Marker[] | undefined): ParsedMarker[] {
    return (markers ?? [])
        .map(m => ({ m, x: parseT(m.t) }))
        .filter(p => Number.isFinite(p.x))
        .sort((a, b) => a.x - b.x);
}

export function inferXType(series: Series[]): XType {
    for (const s of series) {
        for (const p of s.points ?? []) {
            if (p && typeof p.t === 'string') return hasTimePart(p.t) ? 'datetime' : 'day';
        }
    }
    return 'day';
}

/** First index with xs[i] >= x. */
export function bisectLeft(xs: ArrayLike<number>, x: number, lo = 0, hi = xs.length): number {
    while (lo < hi) {
        const mid = (lo + hi) >>> 1;
        if (xs[mid] < x) lo = mid + 1;
        else hi = mid;
    }
    return lo;
}

/** Index of the value nearest to x, or -1 for an empty array. */
export function nearestIndex(xs: ArrayLike<number>, x: number): number {
    const n = xs.length;
    if (!n) return -1;
    const i = bisectLeft(xs, x);
    if (i <= 0) return 0;
    if (i >= n) return n - 1;
    return x - xs[i - 1] <= xs[i] - x ? i - 1 : i;
}

/** [i0, i1) covering [d0, d1] plus one neighbour on each side (so lines run to the edge). */
export function visibleSlice(xs: ArrayLike<number>, d0: number, d1: number): [number, number] {
    const i0 = Math.max(0, bisectLeft(xs, d0) - 1);
    const i1 = Math.min(xs.length, bisectRight(xs, d1) + 1);
    return [i0, Math.max(i0, i1)];
}

/** First index with xs[i] > x. */
export function bisectRight(xs: ArrayLike<number>, x: number, lo = 0, hi = xs.length): number {
    while (lo < hi) {
        const mid = (lo + hi) >>> 1;
        if (xs[mid] <= x) lo = mid + 1;
        else hi = mid;
    }
    return lo;
}

/** Median spacing between consecutive x values (0 with fewer than 2). */
export function medianStep(xs: ArrayLike<number>): number {
    const n = xs.length;
    if (n < 2) return 0;
    const step = Math.max(1, Math.floor(n / 400));
    const diffs: number[] = [];
    for (let i = step; i < n; i += step) {
        const d = (xs[i] - xs[i - step]) / step;
        if (d > 0) diffs.push(d);
    }
    if (!diffs.length) return 0;
    diffs.sort((a, b) => a - b);
    return diffs[diffs.length >> 1];
}

/** Sorted unique union of several x arrays. */
export function unionXs(arrays: ArrayLike<number>[]): Float64Array {
    let total = 0;
    for (const a of arrays) total += a.length;
    const all = new Float64Array(total);
    let k = 0;
    for (const a of arrays) for (let i = 0; i < a.length; i++) all[k++] = a[i];
    all.sort();
    let w = 0;
    for (let i = 0; i < all.length; i++) {
        if (i === 0 || all[i] !== all[w - 1]) all[w++] = all[i];
    }
    return all.slice(0, w);
}

/**
 * Pixel-space points for [i0, i1), min/max-decimated per pixel column when dense, keeping
 * NaN gaps. Returns parallel arrays of screen x and y.
 */
export function projectPoints(
    xs: Float64Array,
    ys: Float64Array,
    i0: number,
    i1: number,
    sx: (v: number) => number,
    sy: (v: number) => number,
    plotW: number,
): { px: number[]; py: number[]; decimated: boolean } {
    const count = i1 - i0;
    const px: number[] = [];
    const py: number[] = [];
    if (count <= Math.max(400, plotW * 2)) {
        for (let i = i0; i < i1; i++) {
            px.push(sx(xs[i]));
            py.push(Number.isNaN(ys[i]) ? NaN : sy(ys[i]));
        }
        return { px, py, decimated: false };
    }
    // One bucket per pixel column: first, min, max, last (in x order), gaps preserved.
    let col = NaN;
    let bucket: { x: number; y: number }[] = [];
    let gap = false;
    const flush = () => {
        if (!bucket.length) {
            if (gap) { px.push(col); py.push(NaN); }
            return;
        }
        let lo = bucket[0], hi = bucket[0];
        for (const b of bucket) {
            if (b.y < lo.y) lo = b;
            if (b.y > hi.y) hi = b;
        }
        const keep = [bucket[0], lo, hi, bucket[bucket.length - 1]]
            .filter((b, i, arr) => arr.indexOf(b) === i)
            .sort((a, b) => a.x - b.x);
        for (const b of keep) { px.push(b.x); py.push(b.y); }
        if (gap) { px.push(bucket[bucket.length - 1].x); py.push(NaN); }
    };
    for (let i = i0; i < i1; i++) {
        const x = sx(xs[i]);
        const c = Math.floor(x);
        if (c !== col) {
            flush();
            bucket = [];
            gap = false;
            col = c;
        }
        if (Number.isNaN(ys[i])) gap = true;
        else bucket.push({ x, y: sy(ys[i]) });
    }
    flush();
    return { px, py, decimated: true };
}

/** Extent of finite y values of the series within [d0, d1]. */
export function yExtentIn(xs: Float64Array, ys: Float64Array, d0: number, d1: number): [number, number] | null {
    const i0 = bisectLeft(xs, d0);
    const i1 = bisectRight(xs, d1);
    let lo = Infinity, hi = -Infinity;
    for (let i = i0; i < i1; i++) {
        const v = ys[i];
        if (Number.isNaN(v)) continue;
        if (v < lo) lo = v;
        if (v > hi) hi = v;
    }
    return lo <= hi ? [lo, hi] : null;
}
