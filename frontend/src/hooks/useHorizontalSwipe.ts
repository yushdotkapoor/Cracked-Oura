import { useRef, type TouchEvent } from "react";

interface HorizontalSwipeOptions {
    /** Finger moved right-to-left. */
    onSwipeLeft?: () => void;
    /** Finger moved left-to-right. */
    onSwipeRight?: () => void;
    enabled?: boolean;
}

const MIN_DISTANCE_PX = 70;
const MAX_DURATION_MS = 600;
// Ignore touches that start at the very edge so we don't fight the OS back/forward gestures.
const EDGE_GUARD_PX = 24;
// Elements that own their own horizontal touch interaction (charts: canvas or SVG with scrub/zoom,
// inputs, sliders...). Mark anything else with `data-no-swipe`.
const INTERACTIVE_SELECTOR =
    'canvas, svg, input, textarea, select, [contenteditable="true"], [role="slider"], [data-no-swipe]';

function isInHorizontalScroller(target: Element, boundary: Element): boolean {
    for (let el: Element | null = target; el && el !== boundary; el = el.parentElement) {
        if (el.scrollWidth > el.clientWidth + 1) {
            const overflowX = getComputedStyle(el).overflowX;
            if (overflowX === "auto" || overflowX === "scroll") return true;
        }
    }
    return false;
}

/**
 * Touch handlers that detect a quick, clearly horizontal one-finger swipe.
 * Listeners are passive (never call preventDefault), so vertical scrolling and
 * pinch-zoom keep working; swipes that start on charts, inputs or horizontally
 * scrollable content are ignored.
 */
export function useHorizontalSwipe({ onSwipeLeft, onSwipeRight, enabled = true }: HorizontalSwipeOptions) {
    const start = useRef<{ x: number; y: number; time: number } | null>(null);

    if (!enabled) return {};

    return {
        onTouchStart: (e: TouchEvent<HTMLElement>) => {
            start.current = null;
            if (e.touches.length !== 1) return;
            const touch = e.touches[0];
            const target = e.target as Element;
            if (touch.clientX < EDGE_GUARD_PX || touch.clientX > window.innerWidth - EDGE_GUARD_PX) return;
            if (target.closest(INTERACTIVE_SELECTOR)) return;
            if (isInHorizontalScroller(target, e.currentTarget)) return;
            start.current = { x: touch.clientX, y: touch.clientY, time: Date.now() };
        },
        onTouchMove: (e: TouchEvent<HTMLElement>) => {
            // A second finger means pinch-zoom, not a swipe.
            if (e.touches.length > 1) start.current = null;
        },
        onTouchEnd: (e: TouchEvent<HTMLElement>) => {
            const origin = start.current;
            start.current = null;
            if (!origin || e.changedTouches.length === 0) return;
            const touch = e.changedTouches[0];
            const dx = touch.clientX - origin.x;
            const dy = touch.clientY - origin.y;
            if (Date.now() - origin.time > MAX_DURATION_MS) return;
            if (Math.abs(dx) < MIN_DISTANCE_PX || Math.abs(dx) < Math.abs(dy) * 2) return;
            if (dx < 0) onSwipeLeft?.();
            else onSwipeRight?.();
        },
        onTouchCancel: () => {
            start.current = null;
        },
    };
}
