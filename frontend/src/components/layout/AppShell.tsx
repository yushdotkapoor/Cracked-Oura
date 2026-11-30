import { useEffect, useRef, type ReactNode } from 'react';
import { motion, useReducedMotion } from 'motion/react';
import type { Route } from '@/lib/router';
import { SyncBanner } from '@/components/glow';
import { AppSidebar } from './AppSidebar';
import { AuroraBackdrop } from './AuroraBackdrop';
import { BottomTabBar } from './BottomTabBar';
import { routeTone } from './nav';

/**
 * The signed-in app frame: aurora background, desktop sidebar or phone tab bar, the sync
 * banner, and the current page. The document scrolls (not an inner div), so iOS toolbars
 * collapse and tapping the status bar scrolls to the top.
 */
export function AppShell({ route, children }: { route: Route; children: ReactNode }) {
    const reduceMotion = useReducedMotion();
    const mainRef = useRef<HTMLElement>(null);

    // New page: start at the top.
    useEffect(() => {
        window.scrollTo({ top: 0, left: 0, behavior: 'instant' as ScrollBehavior });
    }, [route.name]);

    return (
        <>
            <AuroraBackdrop tones={routeTone(route.name)} />

            <a
                href="#main"
                onClick={event => {
                    // The URL hash is the router's: focus the content without touching it.
                    event.preventDefault();
                    mainRef.current?.focus();
                }}
                className="sr-only left-4 top-4 z-[70] rounded-xl bg-white px-4 py-2 text-sm font-semibold text-[#0a0d1c] focus:not-sr-only focus:fixed"
            >
                Skip to content
            </a>

            {/* iOS Home Screen app: the status bar is translucent, so give scrolled content a scrim under it. */}
            <div
                aria-hidden="true"
                className="pointer-events-none fixed inset-x-0 top-0 z-40 h-[env(safe-area-inset-top,0px)] bg-[rgba(6,7,15,0.82)] backdrop-blur-md"
            />

            <AppSidebar route={route} />

            <div className="md:pl-[var(--g-sidebar-w-compact)] lg:pl-[var(--g-sidebar-w)]">
                <main id="main" ref={mainRef} tabIndex={-1} className="shell-main relative isolate mx-auto w-full max-w-[1320px] outline-none">
                    {route.name !== 'settings' && <SyncBanner />}
                    <motion.div
                        key={route.name}
                        initial={{ opacity: 0, y: reduceMotion ? 0 : 10 }}
                        animate={{ opacity: 1, y: 0 }}
                        transition={{ duration: reduceMotion ? 0.12 : 0.4, ease: [0.22, 1, 0.36, 1] }}
                    >
                        {children}
                    </motion.div>
                </main>
            </div>

            <BottomTabBar route={route} />
        </>
    );
}
