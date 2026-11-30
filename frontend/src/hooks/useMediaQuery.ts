import { useCallback, useSyncExternalStore } from "react";

/** Tailwind's `md` breakpoint: the desktop layout starts here. */
export const DESKTOP_MEDIA_QUERY = "(min-width: 768px)";

/** Subscribes to a CSS media query and re-renders when it starts or stops matching. */
export function useMediaQuery(query: string): boolean {
    const subscribe = useCallback(
        (onChange: () => void) => {
            const mql = window.matchMedia(query);
            mql.addEventListener("change", onChange);
            return () => mql.removeEventListener("change", onChange);
        },
        [query]
    );

    return useSyncExternalStore(
        subscribe,
        () => window.matchMedia(query).matches,
        () => false
    );
}

/** True at the `md` breakpoint and up (desktop layout), false on phones. */
export function useIsDesktop(): boolean {
    return useMediaQuery(DESKTOP_MEDIA_QUERY);
}
