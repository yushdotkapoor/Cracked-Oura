/**
 * The question box: grows with the text (16 px, so iOS doesn't zoom on focus), Enter sends
 * (Shift+Enter for a new line), and the send button turns into Stop while an answer streams.
 */
import { forwardRef, useEffect, useImperativeHandle, useRef, type KeyboardEvent } from 'react';
import { ArrowUp, Square } from 'lucide-react';
import { cn } from '@/lib/utils';

export interface ComposerHandle {
    focus: () => void;
}

export interface ComposerProps {
    value: string;
    onChange: (value: string) => void;
    onSend: () => void;
    onStop: () => void;
    busy: boolean;
    placeholder?: string;
    className?: string;
}

const MAX_HEIGHT_PX = 168;

export const Composer = forwardRef<ComposerHandle, ComposerProps>(function Composer(
    { value, onChange, onSend, onStop, busy, placeholder = 'Ask about your sleep, HRV, tags…', className },
    ref,
) {
    const areaRef = useRef<HTMLTextAreaElement>(null);
    useImperativeHandle(ref, () => ({ focus: () => areaRef.current?.focus() }), []);

    // Grow with the text, up to a few lines.
    useEffect(() => {
        const area = areaRef.current;
        if (!area) return;
        area.style.height = 'auto';
        area.style.height = `${Math.min(area.scrollHeight, MAX_HEIGHT_PX)}px`;
    }, [value]);

    const canSend = value.trim().length > 0 && !busy;

    const handleKeyDown = (event: KeyboardEvent<HTMLTextAreaElement>) => {
        if (event.key === 'Escape' && busy) {
            event.preventDefault();
            onStop();
            return;
        }
        if (event.key !== 'Enter' || event.shiftKey || event.nativeEvent.isComposing) return;
        event.preventDefault();
        if (canSend) onSend();
    };

    return (
        <form
            className={cn('glass-raised flex items-end gap-2 rounded-[26px] p-1.5 pl-4', className)}
            onSubmit={event => {
                event.preventDefault();
                if (busy) onStop();
                else if (canSend) onSend();
            }}
        >
            <label htmlFor="advisor-question" className="sr-only">
                Your question
            </label>
            <textarea
                id="advisor-question"
                ref={areaRef}
                rows={1}
                value={value}
                onChange={event => onChange(event.target.value)}
                onKeyDown={handleKeyDown}
                placeholder={placeholder}
                enterKeyHint="send"
                autoComplete="off"
                maxLength={8000}
                className="min-h-[44px] flex-1 resize-none self-center bg-transparent py-[11px] text-base leading-[22px] text-glow-text placeholder:text-glow-faint focus:outline-none"
            />
            {busy ? (
                <button
                    type="submit"
                    aria-label="Stop the answer"
                    className="flex h-11 w-11 shrink-0 items-center justify-center rounded-full border border-white/[0.16] bg-white/[0.1] text-white transition-colors hover:bg-white/[0.16] focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70"
                >
                    <Square className="h-4 w-4 fill-current" aria-hidden="true" />
                </button>
            ) : (
                <button
                    type="submit"
                    aria-label="Send"
                    disabled={!canSend}
                    className="bg-accent-gradient flex h-11 w-11 shrink-0 items-center justify-center rounded-full text-white shadow-glow-accent transition-[filter,opacity,transform] hover:brightness-110 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70 active:scale-95 disabled:opacity-40 disabled:shadow-none motion-reduce:active:scale-100"
                >
                    <ArrowUp className="h-5 w-5" strokeWidth={2.4} aria-hidden="true" />
                </button>
            )}
        </form>
    );
});
