/**
 * Tiny hash router (no dependencies). Routes live in the URL fragment (`#/sleep/2026-11-30`),
 * so the static build works from any path, behind any proxy, and from the iOS Home Screen.
 *
 *   const { name, params } = useRoute();
 *   navigate('/sleep/2026-11-29');
 *   <Link to="/trends">Trends</Link>
 */
import { createElement, forwardRef, useSyncExternalStore, type AnchorHTMLAttributes, type MouseEvent } from 'react';

export type RouteName =
    | 'today'
    | 'sleep'
    | 'trends'
    | 'insights'
    | 'compare'
    | 'advisor'
    | 'settings'
    /** Dev-only demo of the chart kit (`#/chart-lab`). */
    | 'chart-lab'
    /** Dev-only gallery of the Night glow primitives (`#/glow-lab`). */
    | 'glow-lab'
    | 'not-found';

export interface Route {
    name: RouteName;
    /** `day` (YYYY-MM-DD) for today/sleep when present in the URL. */
    params: { day?: string };
    /** The normalised path, e.g. `/today` or `/sleep/2026-11-30` (no query string). */
    path: string;
    /** Query string after the path (`#/compare?mode=tag&tag=x` -> {mode: 'tag', tag: 'x'}). */
    query: Record<string, string>;
}

export const DEFAULT_PATH = '/today';

const DAY_RE = /^\d{4}-\d{2}-\d{2}$/;

/** Routes that take an optional `/:day` segment. */
const DAY_ROUTES: ReadonlySet<RouteName> = new Set<RouteName>(['today', 'sleep']);
const SIMPLE_ROUTES: ReadonlySet<RouteName> = new Set<RouteName>([
    'trends',
    'insights',
    'compare',
    'advisor',
    'settings',
    'chart-lab',
    'glow-lab',
]);

/** Parses a location hash (`#/sleep/2026-11-30`, `#/`, ``) into a route. */
export function parseHash(hash: string): Route {
    const full = hash.replace(/^#/, '');
    const qIndex = full.indexOf('?');
    const raw = qIndex === -1 ? full : full.slice(0, qIndex);
    const query: Record<string, string> = {};
    if (qIndex !== -1) {
        for (const [k, v] of new URLSearchParams(full.slice(qIndex + 1))) query[k] = v;
    }
    return { ...parsePath(raw), query };
}

function parsePath(raw: string): Omit<Route, 'query'> {
    const segments = raw.split('/').filter(Boolean).map(s => {
        try {
            return decodeURIComponent(s);
        } catch {
            return s;
        }
    });

    if (segments.length === 0) return { name: 'today', params: {}, path: DEFAULT_PATH };

    const [head, second, ...rest] = segments;
    const name = head.toLowerCase() as RouteName;

    if (DAY_ROUTES.has(name) && rest.length === 0) {
        if (second === undefined) return { name, params: {}, path: `/${name}` };
        if (DAY_RE.test(second)) return { name, params: { day: second }, path: `/${name}/${second}` };
    }
    if (SIMPLE_ROUTES.has(name) && second === undefined) {
        return { name, params: {}, path: `/${name}` };
    }
    return { name: 'not-found', params: {}, path: `/${segments.join('/')}` };
}

// --- Store -------------------------------------------------------------------------------

const listeners = new Set<() => void>();
let cachedHash: string | null = null;
let cachedRoute: Route = parseHash('');

function currentHash(): string {
    return typeof window === 'undefined' ? '' : window.location.hash;
}

function getSnapshot(): Route {
    const hash = currentHash();
    if (hash !== cachedHash) {
        cachedHash = hash;
        cachedRoute = parseHash(hash);
    }
    return cachedRoute;
}

function emit() {
    for (const listener of listeners) listener();
}

function subscribe(listener: () => void) {
    if (listeners.size === 0) {
        window.addEventListener('hashchange', emit);
        window.addEventListener('popstate', emit);
    }
    listeners.add(listener);
    return () => {
        listeners.delete(listener);
        if (listeners.size === 0) {
            window.removeEventListener('hashchange', emit);
            window.removeEventListener('popstate', emit);
        }
    };
}

/** The current route; re-renders when the hash changes. */
export function useRoute(): Route {
    return useSyncExternalStore(subscribe, getSnapshot, getSnapshot);
}

/** The `href` for an in-app path (`/trends` -> `#/trends`). */
export function hrefFor(path: string): string {
    return `#${path.startsWith('/') ? path : `/${path}`}`;
}

/**
 * Goes to an in-app path (`/sleep/2026-11-30`). `replace` swaps the current history entry
 * instead of pushing one (use it for redirects and for stepping through days).
 */
export function navigate(path: string, options: { replace?: boolean } = {}) {
    const target = hrefFor(path);
    if (target === window.location.hash) return;
    if (options.replace) {
        // replaceState doesn't fire hashchange; tell subscribers ourselves.
        window.history.replaceState(window.history.state, '', target);
        emit();
    } else {
        window.location.hash = target;
    }
}

export interface LinkProps extends Omit<AnchorHTMLAttributes<HTMLAnchorElement>, 'href'> {
    /** In-app path, e.g. `/trends` or `/sleep/2026-11-30`. */
    to: string;
    /** Replace the current history entry instead of pushing a new one. */
    replace?: boolean;
}

/** An `<a href="#/...">`: works with middle-click/new tab, and as a plain link without JS. */
export const Link = forwardRef<HTMLAnchorElement, LinkProps>(function Link({ to, replace, onClick, ...rest }, ref) {
    const handleClick = (event: MouseEvent<HTMLAnchorElement>) => {
        onClick?.(event);
        if (event.defaultPrevented || !replace) return;
        if (event.button !== 0 || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
        event.preventDefault();
        navigate(to, { replace: true });
    };
    return createElement('a', { ...rest, ref, href: hrefFor(to), onClick: handleClick });
});
