import { useEffect, useState } from 'react';
import { Check, Copy } from 'lucide-react';
import { cn } from '@/lib/utils';
import { copyText } from './clipboard';

/** Small "Copy" button with a brief "Copied" confirmation. */
export function CopyButton({ text, label = 'Copy', className }: { text: string; label?: string; className?: string }) {
    const [state, setState] = useState<'idle' | 'copied' | 'failed'>('idle');

    useEffect(() => {
        if (state === 'idle') return;
        const timer = setTimeout(() => setState('idle'), 1600);
        return () => clearTimeout(timer);
    }, [state]);

    return (
        <button
            type="button"
            onClick={async () => setState((await copyText(text)) ? 'copied' : 'failed')}
            className={cn(
                'inline-flex min-h-[40px] items-center gap-1.5 rounded-full px-3 text-[13px] font-medium text-glow-muted transition-colors hover:bg-white/[0.07] hover:text-glow-text focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70',
                className,
            )}
        >
            {state === 'copied' ? <Check className="h-4 w-4 text-glow-good" aria-hidden="true" /> : <Copy className="h-4 w-4" aria-hidden="true" />}
            <span aria-live="polite">{state === 'copied' ? 'Copied' : state === 'failed' ? "Couldn't copy" : label}</span>
        </button>
    );
}
