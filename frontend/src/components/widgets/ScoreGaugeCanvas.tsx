/*
 * Score widget (dashboard "score" type). Same props as the old chart.js doughnut; now the Night
 * glow ScoreRing, sized to fit the widget. The ring's colour family comes from the data key
 * (sleep / readiness / activity); a custom widget colour recolours its gradient.
 */
import { useCallback, useState, type CSSProperties } from 'react';
import { ScoreRing, type ScoreKind } from '@/components/glow';
import { cn } from '@/lib/utils';
import { LEGACY_DEFAULT_COLOR, labelForKey } from './chartAdapters';

interface ScoreGaugeCanvasProps {
    score: number;
    title?: string;
    color?: string;
    className?: string;
}

/**
 * The colours the stock dashboard gave its three score widgets (and the editor's default for new
 * ones): those keep the ring's own palette. Any other colour is a choice, so it recolours the ring.
 */
const STOCK_COLOR: Record<ScoreKind, string> = { sleep: LEGACY_DEFAULT_COLOR, readiness: '#4ade80', activity: '#f87171' };

function isStock(color: string, kind: ScoreKind): boolean {
    const c = color.trim().toLowerCase();
    return c === LEGACY_DEFAULT_COLOR || c === STOCK_COLOR[kind];
}

function kindFor(key: string): ScoreKind {
    const k = key.toLowerCase();
    if (k.includes('readiness') || k.includes('resilience')) return 'readiness';
    if (k.includes('activity') || k.includes('steps') || k.includes('workout')) return 'activity';
    return 'sleep';
}

// Ring diameter + the caption under it (label + delta chip), per size.
const FIT = [
    { size: 'lg' as const, w: 196, h: 230 },
    { size: 'md' as const, w: 132, h: 160 },
    { size: 'sm' as const, w: 0, h: 0 },
];

export function ScoreGaugeCanvas({ score, title, color, className }: ScoreGaugeCanvasProps) {
    const [box, setBox] = useState({ w: 0, h: 0 });
    const ref = useCallback((el: HTMLDivElement | null) => {
        if (!el || typeof ResizeObserver === 'undefined') return;
        const ro = new ResizeObserver(entries => {
            const r = entries[entries.length - 1]?.contentRect;
            if (r) setBox(prev => (prev.w === Math.floor(r.width) && prev.h === Math.floor(r.height) ? prev : { w: Math.floor(r.width), h: Math.floor(r.height) }));
        });
        ro.observe(el);
        return () => ro.disconnect();
    }, []);

    const key = title ?? '';
    const kind = kindFor(key);
    const size = FIT.find(f => box.w >= f.w && box.h >= f.h)?.size ?? 'sm';
    const custom = color && !isStock(color, kind) ? color : null;
    // ScoreRing reads its gradient from --g-<kind> / --g-<kind>-2: override them locally for a custom colour.
    const style = custom
        ? ({
            [`--g-${kind}`]: custom,
            [`--g-${kind}-2`]: `color-mix(in srgb, ${custom} 62%, #ffffff)`,
        } as CSSProperties)
        : undefined;
    const label = key ? labelForKey(key, key).replace(/ score$/i, '') : undefined;

    return (
        <div ref={ref} className={cn('flex h-full w-full items-center justify-center overflow-hidden', className)} style={style}>
            {box.w > 0 && (
                <ScoreRing
                    value={Number.isFinite(score) ? score : null}
                    kind={kind}
                    label={label}
                    size={size}
                />
            )}
        </div>
    );
}
