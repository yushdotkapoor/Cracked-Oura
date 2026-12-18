/** Hooks shared by the Today and Sleep pages: stepping through days, refreshing after a sync. */
import { useCallback, useEffect, useState } from 'react';
import { clampDay, shiftDay, useSyncStatus } from '@/components/glow';
import { OWN_SCORE_IDS, shownScore } from '@/components/drilldown/metrics';
import { invalidateQueries, useQuery } from '@/components/drilldown/query';
import type { DayDetail } from '@/lib/data-api';
import { insightsApi } from '@/lib/insights-api';
import { useHorizontalSwipe } from '@/hooks/useHorizontalSwipe';
import { navigate } from '@/lib/router';

/** Elements whose own keyboard handling wins over the page's ← / → day stepping. */
const KEY_IGNORE = 'input, textarea, select, [contenteditable="true"], [role="slider"], [role="dialog"], [data-no-swipe], [role="tablist"], [role="radiogroup"], [role="menu"], [role="listbox"]';

/**
 * Day navigation for `base` (`/today` or `/sleep`): `go(day)` updates the URL (the latest day
 * maps to the bare base path unless `bareAtMax` is false), swipe handlers for the page body,
 * and ← / → keys on desktop.
 */
export function useDayPager(
    base: '/today' | '/sleep',
    day: string | null,
    bounds: { min?: string; max?: string; /** Map the latest day to the bare `base` path (default true). */ bareAtMax?: boolean },
) {
    const { min, max, bareAtMax = true } = bounds;
    const canPrev = !!day && (!min || day > min);
    const canNext = !!day && (!max || day < max);

    const go = useCallback(
        (next: string) => {
            const target = clampDay(next, min, max);
            navigate(bareAtMax && max && target === max ? base : `${base}/${target}`, { replace: true });
        },
        [base, min, max, bareAtMax],
    );

    const step = useCallback(
        (delta: -1 | 1) => {
            if (!day) return;
            if (delta < 0 ? !canPrev : !canNext) return;
            go(shiftDay(day, delta));
        },
        [day, canPrev, canNext, go],
    );

    const swipe = useHorizontalSwipe({
        // Finger right-to-left = forward in time (like turning a page).
        onSwipeLeft: () => step(1),
        onSwipeRight: () => step(-1),
        enabled: !!day,
    });

    useEffect(() => {
        const onKey = (event: KeyboardEvent) => {
            if (event.defaultPrevented || event.altKey || event.ctrlKey || event.metaKey || event.shiftKey) return;
            if (event.key !== 'ArrowLeft' && event.key !== 'ArrowRight') return;
            const target = event.target as Element | null;
            if (target?.closest?.(KEY_IGNORE)) return;
            if (document.querySelector('[role="dialog"]')) return;
            event.preventDefault();
            step(event.key === 'ArrowLeft' ? -1 : 1);
        };
        window.addEventListener('keydown', onKey);
        return () => window.removeEventListener('keydown', onKey);
    }, [step]);

    return { go, step, canPrev, canNext, swipe };
}

/** -1 / 0 / +1: which way the day moved since the last render (for slide transitions). */
export function useSlideDirection(day: string | null): number {
    const [state, setState] = useState<{ day: string | null; dir: number }>({ day, dir: 0 });
    if (state.day !== day) {
        const dir = state.day && day ? (day > state.day ? 1 : -1) : 0;
        setState({ day, dir });
        return dir;
    }
    return state.dir;
}

let seenLastRun: string | null | undefined;

/** When a sync finishes (the status' `last_run` changes), refetch what's on screen. */
export function useRefreshOnSync() {
    const lastRun = useSyncStatus().status?.last_run;
    useEffect(() => {
        if (lastRun === undefined) return;
        if (seenLastRun !== undefined && lastRun !== seenLastRun) invalidateQueries();
        seenLastRun = lastRun;
    }, [lastRun]);
}

/** The own scores' baselines, fetched only when `detail` (the day's get_day) shows an own ring (Oura's missing). */
export function useOwnBaselines(day: string | null, detail: DayDetail | undefined) {
    return useQuery(wantsOwnBaselines(day, detail) ? `baselines:own:${day}` : null, signal =>
        insightsApi.baselines({ day: day!, ids: Object.values(OWN_SCORE_IDS) }, signal),
    );
}

export function wantsOwnBaselines(day: string | null, detail: DayDetail | undefined): boolean {
    return !!day && detail?.day === day && (['sleep', 'readiness'] as const).some(k => shownScore(detail, k).own);
}
