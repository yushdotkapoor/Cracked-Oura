import { ArrowLeftRight, ChartSpline, Lightbulb, Moon, Settings, Sparkles, Sun, type LucideIcon } from 'lucide-react';
import type { RouteName } from '@/lib/router';

export interface NavItem {
    name: RouteName;
    path: string;
    label: string;
    icon: LucideIcon;
    /** Accent colour of the page (active icon tint, background aurora). */
    tone: string;
}

export const NAV_ITEMS: Record<'today' | 'sleep' | 'trends' | 'insights' | 'compare' | 'advisor' | 'settings', NavItem> = {
    today: { name: 'today', path: '/today', label: 'Today', icon: Sun, tone: 'var(--g-readiness)' },
    sleep: { name: 'sleep', path: '/sleep', label: 'Sleep', icon: Moon, tone: 'var(--g-sleep)' },
    trends: { name: 'trends', path: '/trends', label: 'Trends', icon: ChartSpline, tone: 'var(--g-hrv)' },
    insights: { name: 'insights', path: '/insights', label: 'Insights', icon: Lightbulb, tone: 'var(--g-activity)' },
    compare: { name: 'compare', path: '/compare', label: 'Compare', icon: ArrowLeftRight, tone: 'var(--g-stage-awake)' },
    advisor: { name: 'advisor', path: '/advisor', label: 'Advisor', icon: Sparkles, tone: 'var(--g-accent)' },
    settings: { name: 'settings', path: '/settings', label: 'Settings', icon: Settings, tone: 'var(--g-text-muted)' },
};

/** Desktop sidebar, top to bottom (Settings sits in the footer). */
export const SIDEBAR_ITEMS: NavItem[] = [
    NAV_ITEMS.today,
    NAV_ITEMS.sleep,
    NAV_ITEMS.trends,
    NAV_ITEMS.insights,
    NAV_ITEMS.compare,
    NAV_ITEMS.advisor,
];

/** Phone tab bar; everything else lives under "More". */
export const TAB_ITEMS: NavItem[] = [NAV_ITEMS.today, NAV_ITEMS.sleep, NAV_ITEMS.insights, NAV_ITEMS.advisor];
export const MORE_ITEMS: NavItem[] = [NAV_ITEMS.trends, NAV_ITEMS.compare, NAV_ITEMS.settings];

/** Aurora tint per route: [primary glow, secondary glow]. */
export function routeTone(name: RouteName): [string, string] {
    switch (name) {
        case 'today':
            return ['var(--g-readiness)', 'var(--g-sleep)'];
        case 'sleep':
            return ['var(--g-sleep)', 'var(--g-sleep-2)'];
        case 'trends':
            return ['var(--g-hrv)', 'var(--g-sleep)'];
        case 'insights':
            return ['var(--g-activity-2)', 'var(--g-sleep)'];
        case 'compare':
            return ['var(--g-hrv)', 'var(--g-stage-awake)'];
        case 'advisor':
            return ['var(--g-accent)', 'var(--g-readiness)'];
        default:
            return ['var(--g-sleep)', 'var(--g-readiness)'];
    }
}
