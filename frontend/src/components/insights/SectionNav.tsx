import { useEffect, useRef, useState } from 'react';
import { motion, useReducedMotion } from 'motion/react';
import { cn } from '@/lib/utils';

export interface SectionNavItem {
    id: string;
    label: string;
    count?: number | null;
}

/**
 * Sticky row of section chips: tapping scrolls to the section; the chip of the section in view
 * lights up. Sections need `id` attributes and a `scroll-mt-*` class to clear this bar.
 */
export function SectionNav({ items, className }: { items: SectionNavItem[]; className?: string }) {
    const [active, setActive] = useState(items[0]?.id ?? '');
    const reduceMotion = useReducedMotion();
    const barRef = useRef<HTMLDivElement>(null);
    const ids = items.map(i => i.id).join('|');

    useEffect(() => {
        const sections = ids
            .split('|')
            .map(id => document.getElementById(id))
            .filter((el): el is HTMLElement => Boolean(el));
        if (!sections.length || typeof IntersectionObserver === 'undefined') return;
        const visible = new Map<string, number>();
        const observer = new IntersectionObserver(
            entries => {
                for (const e of entries) visible.set(e.target.id, e.isIntersecting ? e.boundingClientRect.top : Infinity);
                // The first section whose top is in the upper part of the screen.
                let best: string | null = null;
                let bestTop = Infinity;
                for (const s of sections) {
                    const top = visible.get(s.id);
                    if (top !== undefined && top !== Infinity && top < bestTop) {
                        best = s.id;
                        bestTop = top;
                    }
                }
                if (best) setActive(best);
            },
            { rootMargin: '-90px 0px -55% 0px', threshold: 0 },
        );
        sections.forEach(s => observer.observe(s));
        return () => observer.disconnect();
    }, [ids]);

    // Keep the active chip visible in the horizontally scrolling bar.
    useEffect(() => {
        const bar = barRef.current;
        const chip = bar?.querySelector<HTMLElement>(`[data-section="${active}"]`);
        if (!bar || !chip) return;
        const left = chip.offsetLeft - 12;
        const right = chip.offsetLeft + chip.offsetWidth + 12;
        if (left < bar.scrollLeft || right > bar.scrollLeft + bar.clientWidth) {
            bar.scrollTo({ left: Math.max(0, left), behavior: reduceMotion ? 'auto' : 'smooth' });
        }
    }, [active, reduceMotion]);

    const go = (id: string) => {
        const el = document.getElementById(id);
        if (!el) return;
        setActive(id);
        el.scrollIntoView({ behavior: reduceMotion ? 'auto' : 'smooth', block: 'start' });
        // Move focus for keyboard and screen-reader users without scrolling again.
        const heading = el.querySelector<HTMLElement>('h2');
        if (heading) {
            heading.tabIndex = -1;
            heading.focus({ preventScroll: true });
        }
    };

    return (
        <nav
            aria-label="Sections"
            className={cn('sticky top-[calc(env(safe-area-inset-top,0px)+8px)] z-30 -mx-1 mb-5 md:top-4', className)}
        >
            <div ref={barRef} className="glass-raised no-scrollbar flex gap-1 overflow-x-auto rounded-full p-1">
                {items.map(item => {
                    const on = item.id === active;
                    return (
                        <button
                            type="button"
                            key={item.id}
                            data-section={item.id}
                            aria-current={on ? 'true' : undefined}
                            onClick={() => go(item.id)}
                            className={cn(
                                'relative isolate flex h-10 shrink-0 items-center gap-1.5 whitespace-nowrap rounded-full px-3.5 text-[13px] font-medium transition-colors focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-inset focus-visible:ring-glow-accent/70',
                                on ? 'text-glow-text' : 'text-glow-muted hover:text-glow-text',
                            )}
                        >
                            {on && (
                                <motion.span
                                    layoutId="insights-section-chip"
                                    aria-hidden="true"
                                    className="absolute inset-0 -z-10 rounded-full border border-white/[0.10] bg-white/[0.11]"
                                    transition={reduceMotion ? { duration: 0 } : { type: 'spring', stiffness: 520, damping: 42 }}
                                />
                            )}
                            <span className="relative">{item.label}</span>
                            {item.count != null && item.count > 0 && (
                                <span className="relative rounded-full bg-white/[0.08] px-1.5 text-[11px] tabular-nums text-glow-muted">{item.count}</span>
                            )}
                        </button>
                    );
                })}
            </div>
        </nav>
    );
}
