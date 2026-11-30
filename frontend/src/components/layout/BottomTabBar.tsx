import { useState } from 'react';
import { motion, useReducedMotion } from 'motion/react';
import { ChevronRight, Ellipsis } from 'lucide-react';
import { Link, navigate, type Route } from '@/lib/router';
import { cn } from '@/lib/utils';
import { Sheet, SyncStatusPill } from '@/components/glow';
import { MORE_ITEMS, TAB_ITEMS, type NavItem } from './nav';

const MORE_DESCRIPTIONS: Record<string, string> = {
    trends: 'Your widget dashboards',
    compare: 'Week vs week, before vs after a tag',
    settings: 'Oura sync, layout and account',
};

function TabHighlight() {
    const reduceMotion = useReducedMotion();
    return (
        <motion.span
            layoutId="tabbar-active"
            aria-hidden="true"
            transition={reduceMotion ? { duration: 0 } : { type: 'spring', stiffness: 520, damping: 42 }}
            className="absolute inset-x-1 inset-y-1.5 rounded-[18px] bg-white/[0.08] shadow-[inset_0_1px_0_rgba(255,255,255,0.07)]"
        />
    );
}

function TabContent({ item, active }: { item: Pick<NavItem, 'icon' | 'label' | 'tone'>; active: boolean }) {
    const Icon = item.icon;
    return (
        <>
            {active && <TabHighlight />}
            <Icon
                aria-hidden="true"
                className="relative h-[22px] w-[22px] transition-colors"
                strokeWidth={active ? 2.2 : 1.8}
                style={active ? { color: item.tone, filter: `drop-shadow(0 0 7px ${item.tone})` } : undefined}
            />
            <span className={cn('relative text-[11px] font-medium leading-none tracking-[0.01em]', active ? 'text-glow-text' : 'text-glow-muted')}>
                {item.label}
            </span>
        </>
    );
}

const TAB_CLASS =
    'relative flex h-full w-full flex-col items-center justify-center gap-1 rounded-[18px] outline-none focus-visible:ring-2 focus-visible:ring-inset focus-visible:ring-glow-accent/70';

/** Phone navigation: a floating glass tab bar above the home indicator, plus a "More" sheet. */
export function BottomTabBar({ route, className }: { route: Route; className?: string }) {
    const [moreOpen, setMoreOpen] = useState(false);
    const moreActive = MORE_ITEMS.some(item => item.name === route.name);

    const go = (path: string) => {
        setMoreOpen(false);
        navigate(path);
    };

    return (
        <>
            <nav
                aria-label="Main"
                className={cn(
                    'glass-raised fixed inset-x-3 z-40 mx-auto max-w-md rounded-[24px] md:hidden',
                    'bottom-[var(--shell-tabbar-bottom)]',
                    className,
                )}
            >
                <ul className="flex h-[var(--g-tabbar-h)] items-stretch px-1.5">
                    {TAB_ITEMS.map(item => {
                        const active = route.name === item.name;
                        return (
                            <li key={item.name} className="flex-1">
                                <Link to={item.path} aria-current={active ? 'page' : undefined} className={TAB_CLASS}>
                                    <TabContent item={item} active={active} />
                                </Link>
                            </li>
                        );
                    })}
                    <li className="flex-1">
                        <button
                            type="button"
                            className={TAB_CLASS}
                            onClick={() => setMoreOpen(true)}
                            aria-haspopup="dialog"
                            aria-expanded={moreOpen}
                            aria-current={moreActive ? 'page' : undefined}
                        >
                            <TabContent item={{ icon: Ellipsis, label: 'More', tone: 'var(--g-text)' }} active={moreActive} />
                        </button>
                    </li>
                </ul>
            </nav>

            <Sheet open={moreOpen} onOpenChange={setMoreOpen} title="More" side="bottom">
                <ul className="space-y-2">
                    {MORE_ITEMS.map(item => {
                        const Icon = item.icon;
                        const active = route.name === item.name;
                        return (
                            <li key={item.name}>
                                <button
                                    type="button"
                                    onClick={() => go(item.path)}
                                    aria-current={active ? 'page' : undefined}
                                    className={cn(
                                        'glass glass-interactive flex min-h-[64px] w-full items-center gap-3.5 rounded-2xl px-4 py-3 text-left',
                                        active && 'border-white/[0.16]',
                                    )}
                                >
                                    <span
                                        aria-hidden="true"
                                        className="flex h-10 w-10 shrink-0 items-center justify-center rounded-xl border border-white/[0.08] bg-white/[0.05]"
                                        style={{ color: item.tone }}
                                    >
                                        <Icon className="h-5 w-5" />
                                    </span>
                                    <span className="min-w-0 flex-1">
                                        <span className="block text-[15px] font-semibold text-glow-text">{item.label}</span>
                                        <span className="block truncate text-[13px] text-glow-muted">{MORE_DESCRIPTIONS[item.name]}</span>
                                    </span>
                                    <ChevronRight className="h-5 w-5 shrink-0 text-glow-faint" aria-hidden="true" />
                                </button>
                            </li>
                        );
                    })}
                </ul>
                <div className="mt-5 flex items-center justify-between gap-3 rounded-2xl border border-white/[0.06] bg-white/[0.02] px-4 py-3">
                    <span className="text-[13px] text-glow-muted">Oura sync</span>
                    <span onClickCapture={() => setMoreOpen(false)}>
                        <SyncStatusPill />
                    </span>
                </div>
            </Sheet>
        </>
    );
}
