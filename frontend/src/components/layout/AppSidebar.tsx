import { motion, useReducedMotion } from 'motion/react';
import { Link, type Route } from '@/lib/router';
import { cn } from '@/lib/utils';
import { SyncStatusPill } from '@/components/glow';
import { NAV_ITEMS, SIDEBAR_ITEMS, type NavItem } from './nav';

function SidebarLink({ item, active }: { item: NavItem; active: boolean }) {
    const reduceMotion = useReducedMotion();
    const Icon = item.icon;
    const spring = reduceMotion ? { duration: 0 } : { type: 'spring' as const, stiffness: 520, damping: 44 };
    return (
        <Link
            to={item.path}
            aria-current={active ? 'page' : undefined}
            aria-label={item.label}
            title={item.label}
            className={cn(
                'group relative flex h-11 items-center justify-center gap-3 rounded-xl px-3 text-sm font-medium outline-none transition-colors lg:justify-start',
                'focus-visible:ring-2 focus-visible:ring-glow-accent/70',
                active ? 'text-glow-text' : 'text-glow-muted hover:bg-white/[0.04] hover:text-glow-text',
            )}
        >
            {active && (
                <>
                    <motion.span
                        layoutId="sidebar-active"
                        transition={spring}
                        aria-hidden="true"
                        className="absolute inset-0 rounded-xl border border-white/[0.08] bg-white/[0.07] shadow-[inset_0_1px_0_rgba(255,255,255,0.06)]"
                    />
                    <motion.span
                        layoutId="sidebar-active-bar"
                        transition={spring}
                        aria-hidden="true"
                        className="absolute -left-3 top-1/2 h-5 w-[3px] -translate-y-1/2 rounded-r-full"
                        style={{ background: item.tone, boxShadow: `0 0 12px ${item.tone}` }}
                    />
                </>
            )}
            <Icon
                aria-hidden="true"
                className="relative h-[19px] w-[19px] shrink-0 transition-colors"
                strokeWidth={active ? 2.2 : 1.9}
                style={active ? { color: item.tone, filter: `drop-shadow(0 0 6px ${item.tone})` } : undefined}
            />
            <span className="relative hidden truncate lg:inline">{item.label}</span>
        </Link>
    );
}

/**
 * Desktop navigation: a slim glass column (icons only from md, labels from lg).
 * No backdrop blur: nothing scrolls under it.
 */
export function AppSidebar({ route, className }: { route: Route; className?: string }) {
    return (
        <aside
            className={cn(
                'fixed inset-y-0 left-0 z-30 hidden w-[var(--g-sidebar-w-compact)] flex-col border-r border-white/[0.06] bg-[linear-gradient(180deg,rgba(255,255,255,0.035),rgba(255,255,255,0.015))] pb-safe pl-safe pt-safe md:flex lg:w-[var(--g-sidebar-w)]',
                className,
            )}
        >
            <Link
                to="/today"
                className="mx-3 mt-5 flex h-11 items-center justify-center gap-3 rounded-xl outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70 lg:justify-start lg:px-2"
                aria-label="Cracked Oura, go to Today"
            >
                <span className="relative flex h-9 w-9 shrink-0 items-center justify-center">
                    <span aria-hidden="true" className="absolute inset-0 rounded-xl bg-glow-accent/40 blur-md" />
                    <img src="icon.png" alt="" className="relative h-9 w-9 rounded-xl border border-white/10 object-cover" />
                </span>
                <span className="hidden text-[15px] font-semibold tracking-[-0.01em] text-glow-text lg:inline">Cracked Oura</span>
            </Link>

            <nav aria-label="Main" className="mt-8 flex-1 space-y-1 px-3">
                {SIDEBAR_ITEMS.map(item => (
                    <SidebarLink key={item.name} item={item} active={route.name === item.name} />
                ))}
            </nav>

            <div className="space-y-3 px-3 pb-5">
                <div className="flex justify-center lg:justify-start lg:px-1">
                    <SyncStatusPill className="hidden lg:inline-flex" />
                    <SyncStatusPill compact className="lg:hidden" />
                </div>
                <div className="h-px bg-white/[0.06]" />
                <SidebarLink item={NAV_ITEMS.settings} active={route.name === 'settings'} />
            </div>
        </aside>
    );
}
