/*
 * Pointer interaction shared by the time charts.
 *
 *  Mouse: hover scrubs; drag selects a range (brush) to zoom; ctrl/⌘ + wheel (and trackpad
 *         pinch) zooms; horizontal wheel / shift + wheel pans when zoomed; double-click resets.
 *  Touch: tap pins the crosshair; a horizontal drag, or press-and-hold then drag, scrubs without
 *         scrolling the page; a quick vertical swipe still scrolls; two fingers pinch-zoom and
 *         pan; double-tap resets the zoom.
 *
 * Positions handed to the callbacks are px from the plot's left edge. Updates are batched to
 * one per animation frame.
 */
import { useEffect, useLayoutEffect, useRef, type RefObject } from 'react';
import { useGesture } from '@use-gesture/react';

export interface ChartGestureHandlers {
    /** Crosshair at px, or null to clear. */
    onScrub(px: number | null): void;
    /** Live brush (mouse drag) in px, or null when it ends. */
    onBrush(range: [number, number] | null): void;
    onBrushEnd(a: number, b: number): void;
    onZoomStart(px: number): void;
    /** ratio > 1 zooms in, relative to the span when the gesture started; px = current focus. */
    onZoom(px: number, ratio: number): void;
    onZoomEnd(): void;
    /** Pan by a wheel delta in px (positive = later in time). */
    onPan(dpx: number): void;
    onReset(): void;
}

export interface ChartGestureOptions {
    /** px from the element's left edge to the plot area. */
    plotLeft: number;
    zoomable: boolean;
    zoomed: boolean;
}

const HOLD_MS = 180;
const SLOP_PX = 7;
const DOUBLE_TAP_MS = 320;

export function useChartGestures(
    ref: RefObject<HTMLElement | null>,
    handlers: ChartGestureHandlers,
    options: ChartGestureOptions,
) {
    const h = useRef(handlers);
    const o = useRef(options);
    useLayoutEffect(() => {
        h.current = handlers;
        o.current = options;
    });

    // Trackpad pinch, ctrl/⌘ + wheel and Safari's gesture events come through @use-gesture.
    // Touch pinches are tracked below with our own pointer bookkeeping (one code path with the
    // scrub logic, so a finished one-finger scrub can never leave stale pinch state behind).
    const pinch = useRef({ active: false, raf: 0, px: 0, ratio: 1 });

    useGesture(
        {
            onPinch: ({ first, last, origin, movement, event }) => {
                const el = ref.current;
                const z = pinch.current;
                const type = event?.type ?? '';
                if (!el || !(type === 'wheel' || type.startsWith('gesture') || (last && z.active))) return;
                const px = origin[0] - el.getBoundingClientRect().left - o.current.plotLeft;
                if (first || !z.active) {
                    if (last) return;
                    z.active = true;
                    h.current.onScrub(null);
                    h.current.onZoomStart(px);
                }
                z.px = px;
                z.ratio = movement[0] || 1;
                if (last) {
                    if (z.raf) cancelAnimationFrame(z.raf);
                    z.raf = 0;
                    z.active = false;
                    h.current.onZoom(z.px, z.ratio);
                    h.current.onZoomEnd();
                    return;
                }
                if (!z.raf) {
                    z.raf = requestAnimationFrame(() => {
                        z.raf = 0;
                        if (z.active) h.current.onZoom(z.px, z.ratio);
                    });
                }
            },
        },
        {
            target: ref,
            eventOptions: { passive: false },
            pinch: { enabled: options.zoomable, modifierKey: ['ctrlKey', 'metaKey'] },
        },
    );

    useEffect(() => {
        const el = ref.current;
        if (!el) return;
        type Mode = 'idle' | 'mouse-down' | 'brush' | 'pending' | 'scrub' | 'multi';
        let mode: Mode = 'idle';
        const pointers = new Set<number>();
        let sx = 0;
        let sy = 0;
        let hold = 0;
        let pinned = false;
        let lastTap = { t: -1e9, x: 0, y: 0 };
        let raf = 0;
        let pendingScrub: number | null | undefined;
        let pendingBrush: [number, number] | null | undefined;
        let panAcc = 0;
        // Touch pinch: positions of the fingers on the chart and the distance at the start.
        const touches = new Map<number, { x: number; y: number }>();
        let pinchDist0 = 0;
        let pendingZoom: { px: number; ratio: number } | null = null;

        const toPx = (clientX: number) => clientX - el.getBoundingClientRect().left - o.current.plotLeft;
        const flush = () => {
            raf = 0;
            if (pendingScrub !== undefined) {
                const v = pendingScrub;
                pendingScrub = undefined;
                h.current.onScrub(v);
            }
            if (pendingBrush !== undefined) {
                const v = pendingBrush;
                pendingBrush = undefined;
                h.current.onBrush(v);
            }
            if (panAcc) {
                const v = panAcc;
                panAcc = 0;
                h.current.onPan(v);
            }
            if (pendingZoom) {
                const z = pendingZoom;
                pendingZoom = null;
                if (pinchDist0) h.current.onZoom(z.px, z.ratio);
            }
        };
        const pinchGeometry = () => {
            const [a, b] = Array.from(touches.values());
            return { dist: Math.hypot(a.x - b.x, a.y - b.y), cx: (a.x + b.x) / 2 };
        };
        const endPinch = () => {
            if (!pinchDist0) return;
            if (pendingZoom) h.current.onZoom(pendingZoom.px, pendingZoom.ratio);
            pendingZoom = null;
            pinchDist0 = 0;
            h.current.onZoomEnd();
        };
        const schedule = () => {
            if (!raf) raf = requestAnimationFrame(flush);
        };
        const scrubTo = (px: number) => {
            pendingScrub = px;
            schedule();
        };
        const clearScrub = () => {
            pinned = false;
            pendingScrub = undefined;
            h.current.onScrub(null);
        };
        const cancelHold = () => {
            if (hold) window.clearTimeout(hold);
            hold = 0;
        };

        const onDown = (e: PointerEvent) => {
            // Buttons inside the plot (reset chip) are not chart gestures.
            if ((e.target as Element | null)?.closest?.('[data-chart-ui]')) return;
            if (e.isPrimary) {
                // A new gesture: forget pointers whose up/cancel we never saw.
                pointers.clear();
                touches.clear();
                pinchDist0 = 0;
            }
            pointers.add(e.pointerId);
            if (e.pointerType !== 'mouse') touches.set(e.pointerId, { x: e.clientX, y: e.clientY });
            if (pointers.size > 1) {
                // A second finger: pinch / two-finger pan until every finger is up.
                cancelHold();
                if (mode === 'brush') h.current.onBrush(null);
                mode = 'multi';
                clearScrub();
                if (touches.size === 2 && o.current.zoomable && !pinchDist0) {
                    const g = pinchGeometry();
                    pinchDist0 = Math.max(1, g.dist);
                    h.current.onZoomStart(toPx(g.cx));
                }
                return;
            }
            sx = e.clientX;
            sy = e.clientY;
            if (e.pointerType === 'mouse') {
                if (e.button === 0) mode = 'mouse-down';
                return;
            }
            mode = 'pending';
            hold = window.setTimeout(() => {
                hold = 0;
                if (mode !== 'pending') return;
                mode = 'scrub';
                pinned = true;
                scrubTo(toPx(sx));
            }, HOLD_MS);
        };

        const onMove = (e: PointerEvent) => {
            if (touches.has(e.pointerId)) touches.set(e.pointerId, { x: e.clientX, y: e.clientY });
            if (mode === 'multi') {
                if (pinchDist0 && touches.size >= 2) {
                    const g = pinchGeometry();
                    pendingZoom = { px: toPx(g.cx), ratio: g.dist / pinchDist0 };
                    schedule();
                }
                return;
            }
            if (e.pointerType === 'mouse') {
                if (mode === 'mouse-down' && o.current.zoomable && Math.abs(e.clientX - sx) > 4) {
                    mode = 'brush';
                    try { el.setPointerCapture(e.pointerId); } catch { /* not capturable */ }
                    clearScrub();
                }
                if (mode === 'brush') {
                    pendingBrush = [toPx(sx), toPx(e.clientX)];
                    schedule();
                    return;
                }
                scrubTo(toPx(e.clientX));
                return;
            }
            if (!pointers.has(e.pointerId)) return;
            if (mode === 'pending') {
                const dx = e.clientX - sx;
                const dy = e.clientY - sy;
                if (Math.abs(dx) > SLOP_PX && Math.abs(dx) >= Math.abs(dy)) {
                    cancelHold();
                    mode = 'scrub';
                    pinned = true;
                } else if (Math.abs(dy) > SLOP_PX) {
                    // Vertical swipe: leave it to the page (and drop a pinned readout).
                    cancelHold();
                    mode = 'idle';
                    if (pinned) clearScrub();
                    return;
                }
            }
            if (mode === 'scrub') scrubTo(toPx(e.clientX));
        };

        const onUp = (e: PointerEvent) => {
            pointers.delete(e.pointerId);
            touches.delete(e.pointerId);
            if (mode === 'multi') {
                if (touches.size < 2) endPinch();
                if (!pointers.size) mode = 'idle';
                return;
            }
            cancelHold();
            if (e.pointerType === 'mouse') {
                if (mode === 'brush') {
                    pendingBrush = undefined;
                    h.current.onBrush(null);
                    h.current.onBrushEnd(toPx(sx), toPx(e.clientX));
                    scrubTo(toPx(e.clientX));
                }
                mode = 'idle';
                return;
            }
            if (mode === 'pending') {
                const isDouble = e.timeStamp - lastTap.t < DOUBLE_TAP_MS
                    && Math.hypot(e.clientX - lastTap.x, e.clientY - lastTap.y) < 32;
                if (isDouble && o.current.zoomed) {
                    lastTap = { t: -1e9, x: 0, y: 0 };
                    clearScrub();
                    h.current.onReset();
                } else {
                    lastTap = { t: e.timeStamp, x: e.clientX, y: e.clientY };
                    pinned = true;
                    scrubTo(toPx(e.clientX));
                }
            }
            mode = 'idle';
        };

        const onCancel = (e: PointerEvent) => {
            pointers.delete(e.pointerId);
            touches.delete(e.pointerId);
            if (touches.size < 2) endPinch();
            cancelHold();
            if (mode === 'brush') {
                pendingBrush = undefined;
                h.current.onBrush(null);
            }
            if (mode === 'scrub' || mode === 'pending') clearScrub();
            if (!pointers.size) mode = 'idle';
        };

        const onLeave = (e: PointerEvent) => {
            if (e.pointerType === 'mouse' && mode !== 'brush') clearScrub();
        };

        const onTouchMove = (e: TouchEvent) => {
            if (!e.cancelable) return;
            if (mode === 'scrub' || mode === 'multi' || e.touches.length > 1) e.preventDefault();
        };

        const onWheel = (e: WheelEvent) => {
            if (e.ctrlKey || e.metaKey) return; // zoom: handled by the pinch recognizer
            if (!o.current.zoomable || !o.current.zoomed) return;
            const d = Math.abs(e.deltaX) > Math.abs(e.deltaY) ? e.deltaX : e.shiftKey ? e.deltaY : 0;
            if (!d) return;
            e.preventDefault();
            panAcc += d * (e.deltaMode === 1 ? 16 : 1);
            schedule();
        };

        const onDblClick = () => {
            if (o.current.zoomed) h.current.onReset();
        };

        const onOutside = (e: PointerEvent) => {
            if (pinned && !el.contains(e.target as Node)) clearScrub();
        };

        // iOS Safari: keep a pinch on the chart from zooming the page.
        const onGesture = (e: Event) => {
            if (e.cancelable) e.preventDefault();
        };

        el.addEventListener('pointerdown', onDown);
        el.addEventListener('pointermove', onMove);
        el.addEventListener('pointerup', onUp);
        el.addEventListener('pointercancel', onCancel);
        el.addEventListener('pointerleave', onLeave);
        el.addEventListener('touchmove', onTouchMove, { passive: false });
        el.addEventListener('wheel', onWheel, { passive: false });
        el.addEventListener('dblclick', onDblClick);
        el.addEventListener('gesturestart', onGesture);
        document.addEventListener('pointerdown', onOutside, true);
        return () => {
            el.removeEventListener('pointerdown', onDown);
            el.removeEventListener('pointermove', onMove);
            el.removeEventListener('pointerup', onUp);
            el.removeEventListener('pointercancel', onCancel);
            el.removeEventListener('pointerleave', onLeave);
            el.removeEventListener('touchmove', onTouchMove);
            el.removeEventListener('wheel', onWheel);
            el.removeEventListener('dblclick', onDblClick);
            el.removeEventListener('gesturestart', onGesture);
            document.removeEventListener('pointerdown', onOutside, true);
            cancelHold();
            if (raf) cancelAnimationFrame(raf);
        };
    }, [ref]);

    useEffect(() => {
        const z = pinch.current;
        return () => {
            if (z.raf) cancelAnimationFrame(z.raf);
        };
    }, []);
}
