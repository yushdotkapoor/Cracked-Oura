/**
 * Why an answer failed, in plain words, with the one action that helps: Retry, Choose a model,
 * or the command that installs one. Also used for the page-level Ollama banner.
 */
import type { ReactNode } from 'react';
import { AlertTriangle, Cpu, Hourglass, PlugZap, RotateCcw, ServerCrash, WifiOff } from 'lucide-react';
import type { AdvisorErrorCode } from '@/lib/advisor-api';
import { cn } from '@/lib/utils';
import { CopyButton } from './CopyButton';

export const INSTALL_COMMAND = 'ollama pull gemma4:12b';

interface ErrorCopy {
    title: string;
    body: ReactNode;
    tone: 'bad' | 'warn';
    icon: ReactNode;
}

function copyFor(code: AdvisorErrorCode, message: string, host?: string | null): ErrorCopy {
    switch (code) {
        case 'unreachable':
            return {
                title: "Ollama isn't answering",
                body: (
                    <>
                        The advisor runs on Ollama on the computer that hosts Cracked Oura
                        {host ? <> (<span className="font-mono text-[0.92em]">{host}</span>)</> : null}, and it isn't
                        reachable. Start Ollama there, then try again.
                    </>
                ),
                tone: 'bad',
                icon: <PlugZap />,
            };
        case 'no_models':
            return {
                title: 'No models installed',
                body: 'Ollama is running but has no models yet. Install one on the computer that hosts Cracked Oura, then try again:',
                tone: 'bad',
                icon: <Cpu />,
            };
        case 'model_not_found':
            return { title: "That model isn't installed", body: `${message} Choose another model.`, tone: 'bad', icon: <Cpu /> };
        case 'busy':
            return {
                title: 'The advisor is busy',
                body: 'Another answer is still being written, and this computer answers one question at a time. Try again in a moment.',
                tone: 'warn',
                icon: <Hourglass />,
            };
        case 'timeout':
            return { title: 'That took too long', body: message, tone: 'warn', icon: <Hourglass /> };
        case 'offline':
            return {
                title: "Can't reach Cracked Oura",
                body: 'Check your connection to the server, then try again.',
                tone: 'bad',
                icon: <WifiOff />,
            };
        case 'dropped':
            return { title: 'The answer was cut off', body: message, tone: 'warn', icon: <ServerCrash /> };
        default:
            return { title: 'Something went wrong', body: message, tone: 'bad', icon: <AlertTriangle /> };
    }
}

export interface ErrorCardProps {
    code: AdvisorErrorCode;
    message: string;
    host?: string | null;
    onRetry?: () => void;
    onChooseModel?: () => void;
    /** Short form, when a banner on the page already explains it. */
    compact?: boolean;
    className?: string;
}

const COMPACT_BODY: Partial<Record<AdvisorErrorCode, string>> = {
    unreachable: 'Ollama is off right now (see above).',
    no_models: 'Install a model first (see above).',
};

export function ErrorCard({ code, message, host, onRetry, onChooseModel, compact = false, className }: ErrorCardProps) {
    const full = copyFor(code, message, host);
    const copy = compact && COMPACT_BODY[code] ? { ...full, body: COMPACT_BODY[code] } : full;
    const short = compact && Boolean(COMPACT_BODY[code]);
    const showChoose = onChooseModel && (code === 'model_not_found' || code === 'no_models' || code === 'timeout');
    return (
        <div
            role="alert"
            className={cn(
                'rounded-2xl border p-3.5',
                copy.tone === 'bad' ? 'border-glow-bad/25 bg-glow-bad/[0.08]' : 'border-glow-warn/25 bg-glow-warn/[0.07]',
                className,
            )}
        >
            <div className="flex gap-3">
                <span
                    aria-hidden="true"
                    className={cn(
                        'flex h-9 w-9 shrink-0 items-center justify-center rounded-xl [&_svg]:h-[18px] [&_svg]:w-[18px]',
                        copy.tone === 'bad' ? 'bg-glow-bad/15 text-[#fca5a5]' : 'bg-glow-warn/15 text-glow-warn',
                    )}
                >
                    {copy.icon}
                </span>
                <div className="min-w-0 flex-1">
                    <p className="text-[15px] font-semibold text-white">{copy.title}</p>
                    <p className="mt-0.5 text-[14px] leading-relaxed text-glow-text/90">{copy.body}</p>
                    {code === 'no_models' && !short && (
                        <div className="mt-2 flex flex-wrap items-center gap-2">
                            <code className="rounded-lg border border-white/[0.08] bg-black/30 px-2.5 py-1.5 font-mono text-[13px] text-glow-text">
                                {INSTALL_COMMAND}
                            </code>
                            <CopyButton text={INSTALL_COMMAND} />
                        </div>
                    )}
                    {(onRetry || showChoose) && (
                        <div className="mt-2.5 flex flex-wrap gap-2">
                            {onRetry && (
                                <button
                                    type="button"
                                    onClick={onRetry}
                                    className="inline-flex min-h-[40px] items-center gap-1.5 rounded-full border border-white/[0.14] bg-white/[0.06] px-3.5 text-[13px] font-semibold text-white transition-colors hover:bg-white/[0.12] focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70"
                                >
                                    <RotateCcw className="h-4 w-4" aria-hidden="true" />
                                    Try again
                                </button>
                            )}
                            {showChoose && (
                                <button
                                    type="button"
                                    onClick={onChooseModel}
                                    className="inline-flex min-h-[40px] items-center gap-1.5 rounded-full border border-white/[0.14] bg-white/[0.06] px-3.5 text-[13px] font-semibold text-white transition-colors hover:bg-white/[0.12] focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70"
                                >
                                    <Cpu className="h-4 w-4" aria-hidden="true" />
                                    Choose a model
                                </button>
                            )}
                        </div>
                    )}
                </div>
            </div>
        </div>
    );
}
