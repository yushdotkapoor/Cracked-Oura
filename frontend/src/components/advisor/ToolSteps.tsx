/**
 * What the advisor looked at: one compact chip per tool call ("Looked at HRV for the last 30
 * days ✓"), spinning while it runs. Tap a chip for the result: the summary, a mini visual and
 * exactly what was asked for.
 */
import { useId, useState } from 'react';
import { AnimatePresence, motion, useReducedMotion } from 'motion/react';
import { Check, ChevronDown, Loader2, X } from 'lucide-react';
import type { ToolStep } from '@/hooks/useChat';
import { cn } from '@/lib/utils';
import { useAdvisorUi } from './context';
import { describeStep, metricName, shortDate } from './describe';
import { ToolVisual } from './ToolVisual';

function StepIcon({ state }: { state: ToolStep['state'] }) {
    if (state === 'running') return <Loader2 className="h-3.5 w-3.5 animate-spin text-[#b9b0ff] motion-reduce:animate-none" aria-hidden="true" />;
    if (state === 'failed') return <X className="h-3.5 w-3.5 text-glow-warn" aria-hidden="true" />;
    return <Check className="h-3.5 w-3.5 text-glow-good" strokeWidth={2.6} aria-hidden="true" />;
}

const ARG_LABEL: Record<string, string> = {
    metric_ids: 'Metrics',
    start: 'From',
    end: 'To',
    agg: 'Grouped by',
    day: 'Day',
    target: 'Metric',
    lag: 'Timing',
    a_start: 'Period A from',
    a_end: 'Period A to',
    b_start: 'Period B from',
    b_end: 'Period B to',
    week_end: 'Week ending',
    category: 'Category',
};

function argText(key: string, value: unknown, labels: ReadonlyMap<string, string>): string {
    if (key === 'metric_ids' || key === 'target') {
        const ids = Array.isArray(value) ? value.map(String) : [String(value)];
        return ids.map(id => metricName(id, labels)).join(', ');
    }
    if (key === 'lag') return Number(value) === 1 ? 'next day' : 'same day';
    if (typeof value === 'string' && /^\d{4}-\d{2}-\d{2}$/.test(value)) return shortDate(value);
    if (typeof value === 'string') return value;
    return JSON.stringify(value);
}

function StepDetail({ step, featured }: { step: ToolStep; featured: boolean }) {
    const { labels } = useAdvisorUi();
    const entries = Object.entries(step.args).filter(([k]) => k !== 'query');
    const query = typeof step.args.query === 'string' ? step.args.query : null;
    return (
        <div className="space-y-3">
            {step.summary && (
                <p className={cn('text-[13px] leading-relaxed', step.state === 'failed' ? 'text-glow-warn' : 'text-glow-muted')}>{step.summary}</p>
            )}
            {step.data && step.state === 'ok' && (featured
                ? <p className="text-[13px] text-glow-faint">Shown with the answer below.</p>
                : <ToolVisual step={step} data={step.data} compact />)}
            {(entries.length > 0 || query) && (
                <div>
                    <p className="eyebrow mb-1.5">Asked for</p>
                    {entries.length > 0 && (
                        <dl className="grid grid-cols-[auto_minmax(0,1fr)] gap-x-3 gap-y-1 text-[13px]">
                            {entries.map(([k, v]) => (
                                <div key={k} className="contents">
                                    <dt className="text-glow-faint">{ARG_LABEL[k] ?? k.replace(/_/g, ' ')}</dt>
                                    <dd className="min-w-0 break-words text-glow-text">{argText(k, v, labels)}</dd>
                                </div>
                            ))}
                        </dl>
                    )}
                    {query && (
                        <pre className="mt-1 overflow-x-auto rounded-xl border border-white/[0.06] bg-black/30 p-2.5 font-mono text-[12px] leading-relaxed text-glow-text">
                            {query}
                        </pre>
                    )}
                </div>
            )}
            <p className="font-mono text-[11px] text-glow-faint">{step.name}</p>
        </div>
    );
}

/** `featuredId`: the step whose visual the answer already shows (not repeated here). */
export function ToolSteps({ steps, featuredId }: { steps: ToolStep[]; featuredId?: string | null }) {
    const { labels } = useAdvisorUi();
    const [openId, setOpenId] = useState<string | null>(null);
    const reduceMotion = useReducedMotion();
    const baseId = useId();
    const open = steps.find(s => s.id === openId) ?? null;
    const running = steps.some(s => s.state === 'running');
    const done = steps.filter(s => s.state !== 'running').length;

    return (
        <div>
            <p className="eyebrow mb-2 flex items-center gap-2">
                {running ? 'Looking at your data' : `Looked at ${done} ${done === 1 ? 'thing' : 'things'}`}
            </p>
            <ul className="flex flex-wrap gap-2">
                {steps.map(step => {
                    const label = describeStep(step.name, step.args, labels);
                    const expanded = openId === step.id;
                    const text = step.state === 'running' ? label.running : label.done;
                    return (
                        <li key={step.id} className="min-w-0 max-w-full">
                            <motion.button
                                type="button"
                                layout={reduceMotion ? false : 'position'}
                                initial={reduceMotion ? false : { opacity: 0, scale: 0.94 }}
                                animate={{ opacity: 1, scale: 1 }}
                                transition={{ duration: 0.25 }}
                                onClick={() => setOpenId(expanded ? null : step.id)}
                                aria-expanded={expanded}
                                aria-controls={expanded ? `${baseId}-panel` : undefined}
                                className={cn(
                                    'relative flex min-h-[36px] max-w-full items-center gap-2 rounded-full border py-1.5 pl-2.5 pr-2 text-left text-[13px] transition-colors',
                                    'before:absolute before:-inset-y-1 before:inset-x-0 before:content-[""]',
                                    'focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70',
                                    expanded
                                        ? 'border-glow-accent/45 bg-glow-accent/15 text-white'
                                        : step.state === 'failed'
                                            ? 'border-glow-warn/25 bg-glow-warn/[0.07] text-glow-text hover:bg-glow-warn/[0.12]'
                                            : 'border-white/[0.08] bg-white/[0.04] text-glow-text hover:border-white/[0.16] hover:bg-white/[0.07]',
                                )}
                            >
                                <span className="flex h-5 w-5 shrink-0 items-center justify-center rounded-full bg-white/[0.06]">
                                    <StepIcon state={step.state} />
                                </span>
                                <span className={cn('min-w-0 truncate', step.state === 'running' && 'advisor-shimmer-text')}>{text}</span>
                                <span className="sr-only">
                                    {step.state === 'running' ? ' (in progress)' : step.state === 'failed' ? ' (failed)' : ' (done)'}
                                </span>
                                <ChevronDown
                                    className={cn('h-3.5 w-3.5 shrink-0 text-glow-faint transition-transform', expanded && 'rotate-180')}
                                    aria-hidden="true"
                                />
                            </motion.button>
                        </li>
                    );
                })}
            </ul>
            <AnimatePresence initial={false}>
                {open && (
                    <motion.div
                        key={open.id}
                        id={`${baseId}-panel`}
                        initial={reduceMotion ? { opacity: 0 } : { opacity: 0, height: 0 }}
                        animate={reduceMotion ? { opacity: 1 } : { opacity: 1, height: 'auto' }}
                        exit={reduceMotion ? { opacity: 0 } : { opacity: 0, height: 0 }}
                        transition={{ duration: 0.25, ease: [0.22, 1, 0.36, 1] }}
                        className="overflow-hidden"
                    >
                        <div className="mt-2.5 rounded-2xl border border-white/[0.08] bg-white/[0.03] p-3.5">
                            <StepDetail step={open} featured={open.id === featuredId} />
                        </div>
                    </motion.div>
                )}
            </AnimatePresence>
        </div>
    );
}
