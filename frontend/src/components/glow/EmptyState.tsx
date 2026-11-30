import type { ReactNode } from 'react';
import { cn } from '@/lib/utils';
import { TONE_COLOR, withAlpha, type GlowTone } from './tones';

export interface EmptyStateProps {
    /** An icon element, e.g. `<Moon />`. */
    icon?: ReactNode;
    title: ReactNode;
    body?: ReactNode;
    /** A button or link. */
    action?: ReactNode;
    /** Colour of the icon halo (default: the brand accent). */
    tone?: GlowTone;
    className?: string;
}

/** Centered "nothing here yet" message with a glowing icon. */
export function EmptyState({ icon, title, body, action, tone = 'none', className }: EmptyStateProps) {
    const color = tone === 'none' ? 'var(--g-accent)' : TONE_COLOR[tone];
    return (
        <div className={cn('flex flex-col items-center justify-center px-6 py-12 text-center', className)}>
            {icon && (
                <div className="relative mb-5" aria-hidden="true">
                    <div
                        className="absolute -inset-6 rounded-full blur-2xl"
                        style={{ background: `radial-gradient(closest-side, ${withAlpha(color, 35)}, transparent)` }}
                    />
                    <div
                        className="relative flex h-16 w-16 items-center justify-center rounded-[22px] border border-white/[0.10] bg-white/[0.05] shadow-[inset_0_1px_0_rgba(255,255,255,0.1)] [&_svg]:h-7 [&_svg]:w-7"
                        style={{ color }}
                    >
                        {icon}
                    </div>
                </div>
            )}
            <h2 className="text-lg font-semibold tracking-[-0.01em] text-glow-text">{title}</h2>
            {body && <div className="mt-1.5 max-w-sm text-sm leading-relaxed text-glow-muted">{body}</div>}
            {action && <div className="mt-6">{action}</div>}
        </div>
    );
}
