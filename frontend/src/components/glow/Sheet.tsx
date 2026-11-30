import { useRef, type ReactNode } from 'react';
import * as Dialog from '@radix-ui/react-dialog';
import { AnimatePresence, motion, useDragControls, useReducedMotion, type PanInfo } from 'motion/react';
import { X } from 'lucide-react';
import { cn } from '@/lib/utils';
import { useIsDesktop } from '@/hooks/useMediaQuery';

export interface SheetProps {
    open: boolean;
    onOpenChange: (open: boolean) => void;
    title?: ReactNode;
    description?: ReactNode;
    children?: ReactNode;
    /** "auto" (default): bottom sheet on phones, right-hand drawer from the md breakpoint. */
    side?: 'auto' | 'bottom' | 'right';
    /** Pinned under the scrolling body (actions). */
    footer?: ReactNode;
    className?: string;
}

const DISMISS_OFFSET_PX = 110;
const DISMISS_VELOCITY = 650;
const SPRING = { type: 'spring', stiffness: 420, damping: 40, mass: 0.9 } as const;

/**
 * Modal sheet on Radix Dialog (focus trap, Esc, scroll lock, focus return).
 * Phones get a bottom sheet you can drag down by its handle/header to dismiss;
 * desktops get a floating glass drawer on the right.
 */
export function Sheet({ open, onOpenChange, title, description, children, side = 'auto', footer, className }: SheetProps) {
    const isDesktop = useIsDesktop();
    const reduceMotion = useReducedMotion();
    const dragControls = useDragControls();
    const placement = side === 'auto' ? (isDesktop ? 'right' : 'bottom') : side;
    // The opener isn't a Dialog.Trigger, so remember what had focus and give it back on close.
    const returnFocusRef = useRef<HTMLElement | null>(null);
    const bottom = placement === 'bottom';

    const hidden = reduceMotion
        ? { opacity: 0 }
        : bottom
            ? { y: '100%' }
            : { x: 'calc(100% + 24px)' };
    const shown = reduceMotion ? { opacity: 1 } : bottom ? { y: 0 } : { x: 0 };

    const handleDragEnd = (_event: PointerEvent | MouseEvent | TouchEvent, info: PanInfo) => {
        if (info.offset.y > DISMISS_OFFSET_PX || info.velocity.y > DISMISS_VELOCITY) onOpenChange(false);
    };

    return (
        <Dialog.Root open={open} onOpenChange={onOpenChange}>
            <AnimatePresence>
                {open && (
                    <Dialog.Portal forceMount>
                        <Dialog.Overlay asChild forceMount>
                            <motion.div
                                className="fixed inset-0 z-50 bg-[#03040b]/65"
                                initial={{ opacity: 0 }}
                                animate={{ opacity: 1 }}
                                exit={{ opacity: 0 }}
                                transition={{ duration: 0.22 }}
                            />
                        </Dialog.Overlay>
                        <Dialog.Content
                            asChild
                            forceMount
                            {...(description ? {} : { 'aria-describedby': undefined })}
                            onOpenAutoFocus={() => {
                                const active = document.activeElement;
                                returnFocusRef.current = active instanceof HTMLElement && active !== document.body ? active : null;
                            }}
                            onCloseAutoFocus={event => {
                                const target = returnFocusRef.current;
                                if (target?.isConnected) {
                                    event.preventDefault();
                                    target.focus({ preventScroll: true });
                                }
                            }}
                        >
                            <motion.div
                                className={cn(
                                    'glass-raised fixed z-50 flex flex-col text-glow-text outline-none',
                                    bottom
                                        ? 'inset-x-0 bottom-0 mx-auto max-h-[calc(100dvh-env(safe-area-inset-top)-16px)] w-full max-w-xl rounded-t-[28px] border-b-0 pb-safe'
                                        : 'bottom-2 right-2 top-2 w-[min(440px,calc(100vw-16px))] rounded-[24px]',
                                    className,
                                )}
                                initial={hidden}
                                animate={shown}
                                exit={hidden}
                                transition={reduceMotion ? { duration: 0.15 } : SPRING}
                                {...(bottom && !reduceMotion
                                    ? {
                                        drag: 'y' as const,
                                        dragListener: false,
                                        dragControls,
                                        dragConstraints: { top: 0, bottom: 0 },
                                        dragElastic: { top: 0.04, bottom: 0.85 },
                                        onDragEnd: handleDragEnd,
                                    }
                                    : {})}
                            >
                                <div
                                    className={cn('shrink-0 select-none', bottom && 'cursor-grab touch-none active:cursor-grabbing')}
                                    onPointerDown={bottom ? event => dragControls.start(event) : undefined}
                                >
                                    {bottom && (
                                        <div className="flex justify-center pb-1 pt-2.5" aria-hidden="true">
                                            <span className="h-1.5 w-10 rounded-full bg-white/25" />
                                        </div>
                                    )}
                                    <div className={cn('flex items-start gap-3 px-5', bottom ? 'pb-3 pt-1.5' : 'pb-4 pt-5')}>
                                        <div className="min-w-0 flex-1 pt-1.5">
                                            {title ? (
                                                <Dialog.Title className="text-lg font-semibold leading-tight tracking-[-0.01em]">
                                                    {title}
                                                </Dialog.Title>
                                            ) : (
                                                <Dialog.Title className="sr-only">Details</Dialog.Title>
                                            )}
                                            {description && (
                                                <Dialog.Description className="mt-1 text-sm text-glow-muted">
                                                    {description}
                                                </Dialog.Description>
                                            )}
                                        </div>
                                        <Dialog.Close
                                            className="-mr-2 flex h-11 w-11 shrink-0 items-center justify-center rounded-full text-glow-muted transition-colors hover:bg-white/[0.08] hover:text-glow-text focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70"
                                            aria-label="Close"
                                            onPointerDown={event => event.stopPropagation()}
                                        >
                                            <X className="h-5 w-5" />
                                        </Dialog.Close>
                                    </div>
                                </div>
                                <div className="min-h-0 flex-1 overflow-y-auto overscroll-contain px-5 pb-5">{children}</div>
                                {footer && <div className="shrink-0 border-t border-white/[0.06] px-5 py-4">{footer}</div>}
                            </motion.div>
                        </Dialog.Content>
                    </Dialog.Portal>
                )}
            </AnimatePresence>
        </Dialog.Root>
    );
}
