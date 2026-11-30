/**
 * Chat scrolling on the document (the app shell scrolls the page, not an inner box):
 * - useStickToBottom follows new content while you're at the bottom and stops the moment you
 *   scroll up (wheel, touch, keys), so it never fights you; `jump()` brings you back.
 * - useKeyboardInset reports how much of the layout viewport the on-screen keyboard covers
 *   (iOS Safari doesn't resize the page), so the composer can sit right above it.
 */
import { useCallback, useEffect, useRef, useState, type RefObject } from 'react';

const NEAR_BOTTOM_PX = 56;
const AWAY_PX = 240;

function distanceFromBottom(): number {
    const doc = document.documentElement;
    return doc.scrollHeight - (window.scrollY + window.innerHeight);
}

function scrollToBottom(behavior: ScrollBehavior) {
    window.scrollTo({ top: document.documentElement.scrollHeight, behavior });
}

export function useStickToBottom(contentRef: RefObject<HTMLElement | null>, enabled: boolean) {
    const stick = useRef(true);
    const touching = useRef(false);
    const lastY = useRef(0);
    const [away, setAway] = useState(false);

    useEffect(() => {
        lastY.current = window.scrollY;
        const onScroll = () => {
            const y = window.scrollY;
            const distance = distanceFromBottom();
            if (y < lastY.current - 2) stick.current = false; // moved up: the reader is in charge
            if (distance <= NEAR_BOTTOM_PX) stick.current = true;
            lastY.current = y;
            setAway(distance > AWAY_PX);
        };
        const onWheel = (event: WheelEvent) => {
            if (event.deltaY < 0) stick.current = false;
        };
        const onTouchStart = () => {
            touching.current = true;
        };
        const onTouchEnd = () => {
            touching.current = false;
        };
        const onKey = (event: KeyboardEvent) => {
            if (['PageUp', 'ArrowUp', 'Home'].includes(event.key) && !(event.target instanceof HTMLTextAreaElement)) stick.current = false;
        };
        window.addEventListener('scroll', onScroll, { passive: true });
        window.addEventListener('wheel', onWheel, { passive: true });
        window.addEventListener('touchstart', onTouchStart, { passive: true });
        window.addEventListener('touchend', onTouchEnd, { passive: true });
        window.addEventListener('touchcancel', onTouchEnd, { passive: true });
        window.addEventListener('keydown', onKey);
        return () => {
            window.removeEventListener('scroll', onScroll);
            window.removeEventListener('wheel', onWheel);
            window.removeEventListener('touchstart', onTouchStart);
            window.removeEventListener('touchend', onTouchEnd);
            window.removeEventListener('touchcancel', onTouchEnd);
            window.removeEventListener('keydown', onKey);
        };
    }, []);

    // Follow the content as it grows (streamed text, a chart appearing).
    useEffect(() => {
        const node = contentRef.current;
        if (!node || !enabled || typeof ResizeObserver === 'undefined') return;
        let frame = 0;
        const observer = new ResizeObserver(() => {
            if (!stick.current || touching.current) return;
            cancelAnimationFrame(frame);
            frame = requestAnimationFrame(() => {
                scrollToBottom('auto');
                lastY.current = window.scrollY;
            });
        });
        observer.observe(node);
        return () => {
            observer.disconnect();
            cancelAnimationFrame(frame);
        };
    }, [contentRef, enabled]);

    /** Scroll to the newest message and keep following. */
    const jump = useCallback((behavior: ScrollBehavior = 'smooth') => {
        stick.current = true;
        requestAnimationFrame(() => {
            scrollToBottom(behavior);
            lastY.current = window.scrollY;
        });
    }, []);

    return { away, jump };
}

export function useKeyboardInset(): number {
    const [inset, setInset] = useState(0);
    useEffect(() => {
        const vv = window.visualViewport;
        if (!vv) return;
        const coarse = window.matchMedia('(pointer: coarse)');
        let frame = 0;
        const update = () => {
            cancelAnimationFrame(frame);
            frame = requestAnimationFrame(() => {
                const covered = window.innerHeight - vv.height - vv.offsetTop;
                // Only an on-screen keyboard covers this much; ignore toolbar wobble.
                setInset(coarse.matches && covered > 120 ? Math.round(covered) : 0);
            });
        };
        vv.addEventListener('resize', update);
        vv.addEventListener('scroll', update);
        update();
        return () => {
            cancelAnimationFrame(frame);
            vv.removeEventListener('resize', update);
            vv.removeEventListener('scroll', update);
        };
    }, []);
    return inset;
}
