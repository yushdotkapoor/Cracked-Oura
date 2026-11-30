import * as DialogPrimitive from "@radix-ui/react-dialog";

interface MobileNavDrawerProps {
    open: boolean;
    onOpenChange: (open: boolean) => void;
    /** Element to refocus on close (the hamburger button; it isn't a Radix Dialog.Trigger). */
    returnFocusRef?: React.RefObject<HTMLElement | null>;
    children: React.ReactNode;
}

/**
 * Slide-in navigation drawer for phones. Built on Radix Dialog, so it traps focus,
 * closes on Escape or a backdrop tap, locks background scroll and returns focus
 * to the hamburger button when it closes.
 */
export function MobileNavDrawer({ open, onOpenChange, returnFocusRef, children }: MobileNavDrawerProps) {
    return (
        <DialogPrimitive.Root open={open} onOpenChange={onOpenChange}>
            <DialogPrimitive.Portal>
                <DialogPrimitive.Overlay className="fixed inset-0 z-50 bg-black/60 data-[state=open]:animate-in data-[state=closed]:animate-out data-[state=closed]:fade-out-0 data-[state=open]:fade-in-0 motion-reduce:animate-none md:hidden" />
                <DialogPrimitive.Content
                    aria-describedby={undefined}
                    onCloseAutoFocus={(event) => {
                        event.preventDefault();
                        returnFocusRef?.current?.focus();
                    }}
                    className="fixed inset-y-0 left-0 z-50 flex w-72 max-w-[85vw] flex-col bg-card shadow-xl outline-none duration-200 data-[state=open]:animate-in data-[state=closed]:animate-out data-[state=open]:slide-in-from-left data-[state=closed]:slide-out-to-left motion-reduce:animate-none md:hidden"
                >
                    <DialogPrimitive.Title className="sr-only">Navigation</DialogPrimitive.Title>
                    {children}
                </DialogPrimitive.Content>
            </DialogPrimitive.Portal>
        </DialogPrimitive.Root>
    );
}
