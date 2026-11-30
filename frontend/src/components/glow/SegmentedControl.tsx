import { useId, useRef, type KeyboardEvent } from 'react';
import { motion, useReducedMotion } from 'motion/react';
import { cn } from '@/lib/utils';

export interface SegmentedOption<T extends string> {
    value: T;
    label: string;
}

export interface SegmentedControlProps<T extends string> {
    options: SegmentedOption<T>[];
    value: T;
    onChange: (value: T) => void;
    /** Accessible name of the group. */
    'aria-label'?: string;
    /**
     * Renders tabs (role tablist/tab) wired to panels `${idPrefix}-panel-${value}`;
     * without it the control is a radio group.
     */
    idPrefix?: string;
    /** Stretch to the container width with equal segments. */
    fullWidth?: boolean;
    size?: 'sm' | 'md';
    className?: string;
}

/** iOS-style segmented control with a sliding glass thumb. Arrow keys move the selection. */
export function SegmentedControl<T extends string>({
    options,
    value,
    onChange,
    'aria-label': ariaLabel,
    idPrefix,
    fullWidth,
    size = 'md',
    className,
}: SegmentedControlProps<T>) {
    const thumbId = useId();
    const reduceMotion = useReducedMotion();
    const buttonsRef = useRef<(HTMLButtonElement | null)[]>([]);
    const tabs = Boolean(idPrefix);

    const handleKeyDown = (event: KeyboardEvent<HTMLButtonElement>, index: number) => {
        let next = -1;
        if (event.key === 'ArrowRight' || event.key === 'ArrowDown') next = (index + 1) % options.length;
        else if (event.key === 'ArrowLeft' || event.key === 'ArrowUp') next = (index - 1 + options.length) % options.length;
        else if (event.key === 'Home') next = 0;
        else if (event.key === 'End') next = options.length - 1;
        if (next < 0) return;
        event.preventDefault();
        onChange(options[next].value);
        buttonsRef.current[next]?.focus();
    };

    return (
        <div
            role={tabs ? 'tablist' : 'radiogroup'}
            aria-label={ariaLabel}
            className={cn(
                'relative isolate rounded-full border border-white/[0.08] bg-white/[0.04] p-1 shadow-[inset_0_1px_2px_rgba(0,0,0,0.35)]',
                fullWidth ? 'flex w-full' : 'inline-flex max-w-full',
                className,
            )}
        >
            {options.map((option, index) => {
                const active = option.value === value;
                return (
                    <button
                        key={option.value}
                        ref={el => {
                            buttonsRef.current[index] = el;
                        }}
                        type="button"
                        role={tabs ? 'tab' : 'radio'}
                        id={tabs ? `${idPrefix}-tab-${option.value}` : undefined}
                        aria-controls={tabs ? `${idPrefix}-panel-${option.value}` : undefined}
                        aria-selected={tabs ? active : undefined}
                        aria-checked={tabs ? undefined : active}
                        tabIndex={active ? 0 : -1}
                        onClick={() => onChange(option.value)}
                        onKeyDown={event => handleKeyDown(event, index)}
                        className={cn(
                            'relative min-w-0 whitespace-nowrap rounded-full font-medium transition-colors duration-200 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70',
                            size === 'md' ? 'h-9 px-4 text-sm' : 'h-8 px-3 text-[13px]',
                            fullWidth && 'flex-1',
                            active ? 'text-glow-text' : 'text-glow-muted hover:text-glow-text',
                        )}
                    >
                        {active && (
                            <motion.span
                                layoutId={thumbId}
                                aria-hidden="true"
                                className="absolute inset-0 -z-10 rounded-full border border-white/[0.10] bg-white/[0.11] shadow-[inset_0_1px_0_rgba(255,255,255,0.12),0_6px_16px_-8px_rgba(0,0,0,0.7)]"
                                transition={reduceMotion ? { duration: 0 } : { type: 'spring', stiffness: 520, damping: 42 }}
                            />
                        )}
                        <span className="relative truncate">{option.label}</span>
                    </button>
                );
            })}
        </div>
    );
}
