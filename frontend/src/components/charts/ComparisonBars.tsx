/*
 * ComparisonBars: horizontal glowing bars with optional CI whiskers. With `zero` the axis is
 * centred on zero (diverging bars for differences / effects).
 */
import { useMemo } from 'react';
import { motion, useReducedMotion } from 'motion/react';
import type { ComparisonBarsProps } from './types';
import { autoDecimals, formatNumber, formatSigned, withUnit } from './internal/format';

const EASE = [0.22, 1, 0.36, 1] as const;

export function ComparisonBars({ items, unit, zero = false, decimals, formatValue, className, max }: ComparisonBarsProps) {
    const reduceMotion = useReducedMotion();
    const rows = useMemo(() => (items ?? []).filter(it => Number.isFinite(it?.value)), [items]);
    const dec = decimals ?? autoDecimals(rows.flatMap(r => [r.value, r.low ?? NaN, r.high ?? NaN]));

    const [lo, hi] = useMemo((): [number, number] => {
        let a = 0;
        let b = 0;
        for (const r of rows) {
            for (const v of [r.value, r.low, r.high]) {
                if (v === undefined || !Number.isFinite(v)) continue;
                a = Math.min(a, v);
                b = Math.max(b, v);
            }
        }
        if (zero) {
            const m = max ?? (Math.max(Math.abs(a), Math.abs(b)) * 1.08 || 1);
            return [-m, m];
        }
        const top = max ?? (b * 1.04 || 1);
        return [a < 0 ? a * 1.04 : 0, top];
    }, [rows, zero, max]);

    const pct = (v: number) => Math.max(0, Math.min(100, ((v - lo) / (hi - lo)) * 100));
    const text = (v: number) => (formatValue ? formatValue(v) : withUnit(zero ? formatSigned(v, dec) : formatNumber(v, dec), unit));
    const base = zero ? 0 : Math.max(lo, 0);

    if (!rows.length) {
        return <div className={['gchart', className ?? ''].join(' ').trim()} style={{ color: 'var(--g-text-muted)', fontSize: 13 }}>No data to compare</div>;
    }

    return (
        <div className={['gchart', 'gchart-cmp', className ?? ''].join(' ').trim()} role="list">
            {rows.map((r, i) => {
                const color = r.color ?? 'var(--g-sleep)';
                const a = pct(Math.min(base, r.value));
                const b = pct(Math.max(base, r.value));
                const negative = r.value < base;
                const hasCi = r.low !== undefined && r.high !== undefined && Number.isFinite(r.low) && Number.isFinite(r.high);
                const ci = hasCi ? ` (range ${text(r.low as number)} to ${text(r.high as number)})` : '';
                return (
                    <div key={`${r.label}-${i}`} role="listitem" aria-label={`${r.label}${r.sublabel ? `, ${r.sublabel}` : ''}: ${text(r.value)}${ci}`}>
                        <div className="gchart-cmp-head" aria-hidden="true">
                            <span className="gchart-cmp-label">
                                {r.label}
                                {r.sublabel && <span className="gchart-cmp-sub">{r.sublabel}</span>}
                            </span>
                            <span className="gchart-cmp-value">
                                {text(r.value)}
                                {hasCi && <span className="gchart-cmp-ci">{text(r.low as number)} – {text(r.high as number)}</span>}
                            </span>
                        </div>
                        <div className="gchart-cmp-track" aria-hidden="true">
                            {zero && (
                                <div style={{ position: 'absolute', left: '50%', top: -3, bottom: -3, width: 1, background: 'var(--g-border-strong)' }} />
                            )}
                            <motion.div
                                initial={reduceMotion ? false : { scaleX: 0 }}
                                animate={{ scaleX: 1 }}
                                transition={{ duration: 0.7, ease: EASE, delay: Math.min(i * 0.05, 0.4) }}
                                style={{
                                    position: 'absolute',
                                    top: 0,
                                    bottom: 0,
                                    left: `${a}%`,
                                    width: `${Math.max(b - a, 0.8)}%`,
                                    borderRadius: 999,
                                    originX: negative ? 1 : 0,
                                    background: negative
                                        ? `linear-gradient(270deg, color-mix(in srgb, ${color} 45%, transparent), ${color})`
                                        : `linear-gradient(90deg, color-mix(in srgb, ${color} 45%, transparent), ${color})`,
                                    boxShadow: `0 0 14px -3px ${color}`,
                                }}
                            />
                            {hasCi && (
                                <div
                                    style={{
                                        position: 'absolute',
                                        top: '50%',
                                        left: `${pct(r.low as number)}%`,
                                        width: `${Math.max(0, pct(r.high as number) - pct(r.low as number))}%`,
                                        height: 0,
                                        borderTop: '1.5px solid var(--g-text)',
                                        opacity: 0.75,
                                    }}
                                >
                                    <span style={{ position: 'absolute', left: 0, top: -5.75, height: 10, width: 1.5, background: 'var(--g-text)', transform: 'translate(-50%, 0)' }} />
                                    <span style={{ position: 'absolute', right: 0, top: -5.75, height: 10, width: 1.5, background: 'var(--g-text)', transform: 'translate(50%, 0)' }} />
                                </div>
                            )}
                        </div>
                    </div>
                );
            })}
        </div>
    );
}
