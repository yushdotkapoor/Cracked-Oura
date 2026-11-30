import type { ReactNode } from 'react';
import { cn } from '@/lib/utils';

export interface PageHeaderProps {
    title: ReactNode;
    subtitle?: ReactNode;
    /** Actions on the right (date navigation, buttons, the sync pill). Wraps under the title on narrow screens. */
    right?: ReactNode;
    className?: string;
}

/** Large page title (the page's h1) with an optional subtitle and actions. */
export function PageHeader({ title, subtitle, right, className }: PageHeaderProps) {
    return (
        <header className={cn('mb-6 flex flex-wrap items-end justify-between gap-x-4 gap-y-3 md:mb-8', className)}>
            <div className="min-w-0 max-w-full flex-auto">
                <h1 className="truncate text-[28px] font-semibold leading-[1.15] tracking-[-0.025em] text-glow-text md:text-[32px]">
                    {title}
                </h1>
                {subtitle && <div className="mt-1 text-sm text-glow-muted">{subtitle}</div>}
            </div>
            {right && <div className="flex min-w-0 max-w-full flex-wrap items-center gap-2">{right}</div>}
        </header>
    );
}
