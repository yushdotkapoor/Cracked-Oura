import { forwardRef, type CSSProperties, type ElementType, type HTMLAttributes, type KeyboardEvent, type MouseEvent, type ReactNode } from 'react';
import { cn } from '@/lib/utils';
import { TONE_COLOR, type GlowTone } from './tones';

export interface GlassCardProps extends Omit<HTMLAttributes<HTMLElement>, 'onClick'> {
    children?: ReactNode;
    className?: string;
    /** Coloured edge light + soft ambient glow in a palette colour. */
    glow?: GlowTone;
    /** Hover lift / press feedback. Implied by `onClick`. */
    interactive?: boolean;
    onClick?: (event: MouseEvent<HTMLElement>) => void;
    /** Element to render (default `div`; `section`, `article`, `button`, `a`...). */
    as?: ElementType;
    /** For `as="a"`. */
    href?: string;
    /** For `as="button"` (defaults to "button"). */
    type?: 'button' | 'submit' | 'reset';
    /** For `as="form"`. */
    noValidate?: boolean;
}

/**
 * Frosted-glass surface: translucent gradient, 1px hairline, inner top highlight.
 * With `onClick` (and no `as`) it becomes a keyboard-accessible `role="button"`,
 * so it can still contain other controls.
 */
export const GlassCard = forwardRef<HTMLElement, GlassCardProps>(function GlassCard(
    { children, className, glow = 'none', interactive, onClick, as, style, role, tabIndex, onKeyDown, ...rest },
    ref,
) {
    const Component: ElementType = as ?? 'div';
    const clickable = Boolean(onClick);
    const pressable = interactive ?? clickable;
    const pseudoButton = clickable && !as;
    const glowColor = glow !== 'none' ? TONE_COLOR[glow] : undefined;

    const handleKeyDown = (event: KeyboardEvent<HTMLElement>) => {
        onKeyDown?.(event);
        if (!pseudoButton || event.defaultPrevented || event.target !== event.currentTarget) return;
        if (event.key === 'Enter' || event.key === ' ') {
            event.preventDefault();
            onClick?.(event as unknown as MouseEvent<HTMLElement>);
        }
    };

    return (
        <Component
            ref={ref}
            className={cn(
                'glass',
                glowColor && 'glass-glow',
                pressable && 'glass-interactive',
                className,
            )}
            style={glowColor ? ({ '--glow-color': glowColor, ...style } as CSSProperties) : style}
            onClick={onClick}
            onKeyDown={handleKeyDown}
            role={role ?? (pseudoButton ? 'button' : undefined)}
            tabIndex={tabIndex ?? (pseudoButton ? 0 : undefined)}
            {...(as === 'button' && rest.type === undefined ? { type: 'button' } : null)}
            {...rest}
        >
            {children}
        </Component>
    );
});
