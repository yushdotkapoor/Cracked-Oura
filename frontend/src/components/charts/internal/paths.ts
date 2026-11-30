/* Path helpers. */

/** Rounded-top bar (rounded bottom for negative values) as path data. */
export function barPath(x0: number, w: number, yTop: number, yBase: number): string {
    const f = (n: number) => Math.round(n * 10) / 10;
    const h = yBase - yTop;
    const r = Math.min(4, w / 2, Math.abs(h));
    const x1 = x0 + w;
    if (h >= 0) {
        return `M${f(x0)},${f(yBase)}V${f(yTop + r)}Q${f(x0)},${f(yTop)} ${f(x0 + r)},${f(yTop)}H${f(x1 - r)}Q${f(x1)},${f(yTop)} ${f(x1)},${f(yTop + r)}V${f(yBase)}Z`;
    }
    return `M${f(x0)},${f(yBase)}V${f(yTop - r)}Q${f(x0)},${f(yTop)} ${f(x0 + r)},${f(yTop)}H${f(x1 - r)}Q${f(x1)},${f(yTop)} ${f(x1)},${f(yTop - r)}V${f(yBase)}Z`;
}
