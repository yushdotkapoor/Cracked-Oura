/* Zoom/pan math on numeric [start, end] domains. */

export type Domain = readonly [number, number];

/** Keep a domain inside bounds with a span between minSpan and the bounds' span. */
export function clampDomain(d: Domain, bounds: Domain, minSpan: number): Domain {
    const full = bounds[1] - bounds[0];
    let span = Math.min(Math.max(d[1] - d[0], Math.min(minSpan, full)), full);
    if (!(span > 0)) span = full;
    let s = d[0];
    const c = (d[0] + d[1]) / 2;
    if (d[1] - d[0] < span) s = c - span / 2;
    if (s < bounds[0]) s = bounds[0];
    if (s + span > bounds[1]) s = bounds[1] - span;
    return [s, s + span];
}

/**
 * Zoom so the value `anchor` sits at fraction `frac` (0..1) of the plot, with the span of
 * `start` divided by `ratio` (>1 zooms in).
 */
export function zoomAt(start: Domain, anchor: number, frac: number, ratio: number, bounds: Domain, minSpan: number): Domain {
    const r = Math.min(Math.max(ratio, 0.02), 50);
    const span = (start[1] - start[0]) / r;
    const s = anchor - frac * span;
    return clampDomain([s, s + span], bounds, minSpan);
}

export function panBy(d: Domain, delta: number, bounds: Domain): Domain {
    const span = d[1] - d[0];
    let s = d[0] + delta;
    if (s < bounds[0]) s = bounds[0];
    if (s + span > bounds[1]) s = bounds[1] - span;
    return [s, s + span];
}

export function isZoomed(d: Domain | null, bounds: Domain | null): boolean {
    if (!d || !bounds) return false;
    const eps = (bounds[1] - bounds[0]) * 1e-4;
    return d[0] > bounds[0] + eps || d[1] < bounds[1] - eps;
}
