/**
 * The model chip in the page header and its sheet: every local Ollama model with the
 * recommended badge, size and whether it can look things up (tools), plus clear states when
 * Ollama is off or has no models.
 */
import { Check, ChevronDown, Loader2, RefreshCw } from 'lucide-react';
import { Sheet, Skeleton } from '@/components/glow';
import type { AdvisorModel } from '@/lib/advisor-api';
import { cn } from '@/lib/utils';
import { ErrorCard } from './ErrorCard';
import type { AdvisorModelsState } from './useAdvisorModels';

function dotClass(health: AdvisorModelsState['health']): string {
    if (health === 'ok') return 'bg-glow-good shadow-[0_0_8px_var(--g-good)]';
    if (health === 'loading') return 'bg-glow-muted';
    if (health === 'no_models') return 'bg-glow-warn shadow-[0_0_8px_var(--g-warn)]';
    return 'bg-glow-bad shadow-[0_0_8px_var(--g-bad)]';
}

export function ModelChip({ models, onOpen }: { models: AdvisorModelsState; onOpen: () => void }) {
    const { health, data } = models;
    const text =
        health === 'ok'
            ? data?.current ?? 'Choose a model'
            : health === 'unreachable'
                ? 'Ollama is off'
                : health === 'no_models'
                    ? 'No models'
                    : health === 'error'
                        ? 'Models unavailable'
                        : null;
    return (
        <button
            type="button"
            onClick={onOpen}
            aria-haspopup="dialog"
            aria-label={`Model: ${text ?? 'loading'}. Change model`}
            className="glass-raised inline-flex h-11 min-w-0 max-w-[230px] items-center gap-2 rounded-full pl-3.5 pr-3 text-[14px] font-medium text-glow-text transition-colors hover:border-white/[0.16] focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70"
        >
            <span className={cn('h-2 w-2 shrink-0 rounded-full', dotClass(health))} aria-hidden="true" />
            {text === null ? <Skeleton className="h-3.5 w-24" /> : <span className="truncate font-mono text-[13px]">{text}</span>}
            <ChevronDown className="h-4 w-4 shrink-0 text-glow-faint" aria-hidden="true" />
        </button>
    );
}

function Badge({ children, tone }: { children: string; tone: 'accent' | 'good' | 'warn' | 'muted' }) {
    return (
        <span
            className={cn(
                'inline-flex items-center rounded-full border px-2 py-0.5 text-[11px] font-semibold',
                tone === 'accent' && 'border-glow-accent/30 bg-glow-accent/15 text-[#c4bbff]',
                tone === 'good' && 'border-glow-good/25 bg-glow-good/10 text-glow-good',
                tone === 'warn' && 'border-glow-warn/25 bg-glow-warn/10 text-glow-warn',
                tone === 'muted' && 'border-white/[0.08] bg-white/[0.04] text-glow-muted',
            )}
        >
            {children}
        </span>
    );
}

function ModelRow({ model, selected, recommended, saving, disabled, onSelect }: {
    model: AdvisorModel;
    selected: boolean;
    recommended: boolean;
    saving: boolean;
    disabled: boolean;
    onSelect: () => void;
}) {
    const meta = [model.parameter_size, model.size_gb !== null ? `${model.size_gb} GB` : null, model.family].filter(Boolean).join(' · ');
    return (
        <button
            type="button"
            role="radio"
            aria-checked={selected}
            disabled={disabled}
            onClick={onSelect}
            className={cn(
                'flex min-h-[64px] w-full items-center gap-3 rounded-2xl border px-4 py-3 text-left transition-colors focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70 disabled:cursor-default',
                selected
                    ? 'border-glow-accent/50 bg-glow-accent/[0.12] shadow-[0_0_24px_-12px_var(--g-accent)]'
                    : 'border-white/[0.07] bg-white/[0.03] hover:border-white/[0.16] hover:bg-white/[0.06]',
            )}
        >
            <span className="min-w-0 flex-1">
                <span className="block truncate font-mono text-[14px] font-medium text-white">{model.name}</span>
                <span className="mt-1 flex flex-wrap items-center gap-1.5">
                    {recommended && <Badge tone="accent">Recommended</Badge>}
                    {model.supports_tools === true && <Badge tone="good">Looks up data</Badge>}
                    {model.supports_tools === false && <Badge tone="warn">Summary only</Badge>}
                    {meta && <span className="text-[12px] text-glow-muted">{meta}</span>}
                </span>
            </span>
            <span className="flex h-6 w-6 shrink-0 items-center justify-center" aria-hidden="true">
                {saving ? (
                    <Loader2 className="h-5 w-5 animate-spin text-[#b9b0ff]" />
                ) : selected ? (
                    <span className="flex h-6 w-6 items-center justify-center rounded-full bg-accent-gradient text-white">
                        <Check className="h-4 w-4" strokeWidth={2.6} />
                    </span>
                ) : (
                    <span className="h-5 w-5 rounded-full border border-white/[0.2]" />
                )}
            </span>
        </button>
    );
}

export function ModelSheet({ open, onOpenChange, models, busy }: {
    open: boolean;
    onOpenChange: (open: boolean) => void;
    models: AdvisorModelsState;
    /** An answer is streaming: switching applies to the next question. */
    busy: boolean;
}) {
    const { data, health, error, refreshing, saving, saveError, refresh, select } = models;
    const list = data?.models ?? [];
    const ordered = [...list].sort((a, b) => Number(b.name === data?.recommended) - Number(a.name === data?.recommended));

    return (
        <Sheet
            open={open}
            onOpenChange={onOpenChange}
            title="Model"
            description={
                <>
                    Answers come from a model in Ollama on your own computer
                    {data?.host ? <> (<span className="font-mono">{data.host.replace(/^https?:\/\//, '')}</span>)</> : null}. Nothing
                    leaves it.
                </>
            }
            footer={
                <div className="flex items-center justify-between gap-3">
                    <p className="text-[12px] leading-snug text-glow-muted">
                        Bigger models are slower. Models that look up data give exact numbers.
                    </p>
                    <button
                        type="button"
                        onClick={refresh}
                        disabled={refreshing}
                        className="inline-flex min-h-[44px] shrink-0 items-center gap-1.5 rounded-full border border-white/[0.12] bg-white/[0.04] px-3.5 text-[13px] font-medium text-glow-text hover:bg-white/[0.08] focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70 disabled:opacity-60"
                    >
                        <RefreshCw className={cn('h-4 w-4', refreshing && 'animate-spin motion-reduce:animate-none')} aria-hidden="true" />
                        Refresh
                    </button>
                </div>
            }
        >
            <div className="space-y-3">
                {health === 'loading' && (
                    <div className="space-y-2" aria-label="Loading models">
                        <Skeleton className="h-16 w-full rounded-2xl" />
                        <Skeleton className="h-16 w-full rounded-2xl" />
                        <Skeleton className="h-16 w-full rounded-2xl" />
                    </div>
                )}
                {health === 'error' && <ErrorCard code="offline" message={error ?? ''} onRetry={refresh} />}
                {health === 'unreachable' && <ErrorCard code="unreachable" message="" host={data?.host} onRetry={refresh} />}
                {health === 'no_models' && <ErrorCard code="no_models" message="" onRetry={refresh} />}
                {saveError && <ErrorCard code="failed" message={saveError} />}
                {busy && health === 'ok' && (
                    <p className="text-[13px] text-glow-muted">The answer being written finishes on its current model.</p>
                )}
                {ordered.length > 0 && (
                    <div role="radiogroup" aria-label="Models" className="space-y-2">
                        {ordered.map(model => (
                            <ModelRow
                                key={model.name}
                                model={model}
                                selected={model.name === data?.current}
                                recommended={model.name === data?.recommended}
                                saving={saving === model.name}
                                disabled={saving !== null}
                                onSelect={() => {
                                    if (model.name !== data?.current) void select(model.name);
                                }}
                            />
                        ))}
                    </div>
                )}
            </div>
        </Sheet>
    );
}
