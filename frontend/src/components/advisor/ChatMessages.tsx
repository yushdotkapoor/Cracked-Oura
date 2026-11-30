/**
 * One question and one answer. Answers show what was looked at (step chips), the most useful
 * result as a mini visual, the streamed Markdown, and a footer with the model, time and Copy.
 */
import { memo, useEffect, useState } from 'react';
import { motion, useReducedMotion } from 'motion/react';
import { Info, RotateCcw, Sparkles } from 'lucide-react';
import { GlassCard } from '@/components/glow';
import type { AssistantTurn, UserTurn } from '@/hooks/useChat';
import { useAdvisorUi } from './context';
import { CopyButton } from './CopyButton';
import { describeStep } from './describe';
import { ErrorCard } from './ErrorCard';
import { pickFeatured } from './featured';
import { Markdown } from './Markdown';
import { ToolSteps } from './ToolSteps';
import { ToolVisual } from './ToolVisual';

export const UserMessage = memo(function UserMessage({ turn }: { turn: UserTurn }) {
    const reduceMotion = useReducedMotion();
    return (
        <motion.div
            initial={reduceMotion ? { opacity: 0 } : { opacity: 0, y: 8, scale: 0.98 }}
            animate={{ opacity: 1, y: 0, scale: 1 }}
            transition={{ duration: 0.3, ease: [0.22, 1, 0.36, 1] }}
            className="flex justify-end"
        >
            <p className="sr-only">You asked:</p>
            <div className="bg-accent-gradient max-w-[85%] whitespace-pre-wrap break-words rounded-[22px] rounded-br-lg px-4 py-2.5 text-[15px] leading-relaxed text-white shadow-[inset_0_1px_0_rgba(255,255,255,0.2),0_12px_30px_-18px_rgba(109,93,242,0.9)] md:text-base">
                {turn.content}
            </div>
        </motion.div>
    );
});

function Elapsed({ since }: { since: number }) {
    const [now, setNow] = useState(() => Date.now());
    useEffect(() => {
        const timer = setInterval(() => setNow(Date.now()), 1000);
        return () => clearInterval(timer);
    }, []);
    const seconds = Math.max(0, Math.floor((now - since) / 1000));
    return seconds >= 1 ? <span className="tabular-nums text-[13px] text-glow-faint">{seconds}s</span> : null;
}

function Thinking({ text, since }: { text: string; since: number }) {
    return (
        <div className="flex items-center gap-3 py-1" role="status">
            <span className="advisor-orb" aria-hidden="true" />
            <span className="min-w-0 flex-1 truncate text-[14px] font-medium">
                <span className="advisor-shimmer-text">{text}</span>
            </span>
            <Elapsed since={since} />
        </div>
    );
}

function formatDuration(ms: number | null | undefined): string | null {
    if (ms === null || ms === undefined) return null;
    return ms < 10_000 ? `${(ms / 1000).toFixed(1)} s` : `${Math.round(ms / 1000)} s`;
}

export interface AssistantMessageProps {
    turn: AssistantTurn;
    /** Retry is offered on the last answer only. */
    canRetry: boolean;
    onRetry: (id: string) => void;
    ollamaHost?: string | null;
    /** The page shows an Ollama banner: keep matching errors short here. */
    bannerCode?: string | null;
}

export const AssistantMessage = memo(function AssistantMessage({ turn, canRetry, onRetry, ollamaHost, bannerCode }: AssistantMessageProps) {
    const { chooseModel, labels } = useAdvisorUi();
    const reduceMotion = useReducedMotion();
    const streaming = turn.state === 'streaming';
    const featured = pickFeatured(turn.steps);
    // The chips already say what's being looked up; the orb says what the model is doing.
    const thinkingText = turn.steps.some(s => s.state === 'running')
        ? 'Reading your data…'
        : turn.steps.length > 0 && turn.status !== 'Thinking…'
            ? 'Writing the answer…'
            : turn.status || 'Thinking…';
    const duration = formatDuration(turn.durationMs);
    const retry = canRetry && (turn.state === 'error' || turn.state === 'stopped') ? () => onRetry(turn.id) : undefined;

    return (
        <motion.div
            initial={reduceMotion ? { opacity: 0 } : { opacity: 0, y: 10 }}
            animate={{ opacity: 1, y: 0 }}
            transition={{ duration: 0.35, ease: [0.22, 1, 0.36, 1] }}
        >
            <GlassCard
                as="article"
                glow={streaming ? 'sleep' : 'none'}
                aria-busy={streaming}
                aria-label="Advisor answer"
                className="p-4 md:p-5"
            >
                <div className="relative space-y-4">
                    {turn.steps.length > 0 && <ToolSteps steps={turn.steps} featuredId={featured?.id} />}

                    {featured?.data && (
                        <section aria-label="What the answer is based on" className="rounded-2xl border border-white/[0.07] bg-white/[0.025] p-3.5">
                            <p className="mb-2.5 flex items-center gap-1.5 text-[12px] font-medium text-glow-muted">
                                <Sparkles className="h-3.5 w-3.5 text-[#b9b0ff]" aria-hidden="true" />
                                <span className="truncate">{describeStep(featured.name, featured.args, labels).done}</span>
                            </p>
                            <ToolVisual step={featured} data={featured.data} />
                        </section>
                    )}

                    {streaming && !turn.content && <Thinking text={thinkingText} since={turn.createdAt} />}

                    {turn.content && <Markdown text={turn.content} streaming={streaming} />}

                    {turn.state === 'stopped' && !turn.content && (
                        <p className="text-[14px] text-glow-muted">Stopped before the answer started.</p>
                    )}

                    {turn.mode === 'digest' && turn.state === 'done' && (
                        <p className="flex items-start gap-2 rounded-xl bg-glow-warn/[0.07] px-3 py-2 text-[13px] leading-snug text-glow-text/90">
                            <Info className="mt-0.5 h-4 w-4 shrink-0 text-glow-warn" aria-hidden="true" />
                            <span>
                                {turn.model ?? 'This model'} can't look up data, so this comes from a summary of your recent
                                days.{' '}
                                <button type="button" onClick={chooseModel} className="font-semibold text-white underline underline-offset-2">
                                    Choose a model
                                </button>{' '}
                                that looks things up for exact numbers.
                            </span>
                        </p>
                    )}

                    {turn.state === 'error' && turn.error && (
                        <ErrorCard
                            code={turn.error.code}
                            message={turn.error.message}
                            host={ollamaHost}
                            onRetry={retry}
                            onChooseModel={chooseModel}
                            compact={bannerCode === turn.error.code}
                        />
                    )}

                    {!streaming && (turn.state === 'stopped' || turn.model || turn.content.trim()) && (
                        <footer className="-mb-1.5 flex flex-wrap items-center justify-between gap-x-3 gap-y-1 border-t border-white/[0.06] pt-2">
                            <p className="min-w-0 truncate text-[12px] text-glow-faint">
                                {turn.state === 'stopped' ? (
                                    <span className="font-medium text-glow-warn">Stopped</span>
                                ) : turn.model ? (
                                    <>
                                        <span className="font-mono">{turn.model}</span>
                                        {duration ? ` · ${duration}` : ''}
                                    </>
                                ) : turn.state === 'done' ? 'Answer' : null}
                            </p>
                            <div className="-mr-2 flex items-center gap-1">
                                {retry && turn.state === 'stopped' && (
                                    <button
                                        type="button"
                                        onClick={retry}
                                        className="inline-flex min-h-[40px] items-center gap-1.5 rounded-full px-3 text-[13px] font-medium text-glow-muted transition-colors hover:bg-white/[0.07] hover:text-glow-text focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70"
                                    >
                                        <RotateCcw className="h-4 w-4" aria-hidden="true" />
                                        Ask again
                                    </button>
                                )}
                                {turn.content.trim() && <CopyButton text={turn.content} />}
                            </div>
                        </footer>
                    )}
                </div>
            </GlassCard>
        </motion.div>
    );
});
