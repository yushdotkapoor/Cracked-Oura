import { useMemo, useState } from 'react';
import { ChevronDown, ChevronRight, Info } from 'lucide-react';
import { GlassCard, SegmentedControl, Skeleton } from '@/components/glow';
import { Switch } from '@/components/ui/switch';
import type { MetricInfo, MetricsOverview } from '@/lib/data-api';
import { insightsApi, type CorrelationResult } from '@/lib/insights-api';
import { cn } from '@/lib/utils';
import { formatSigned, inSentence, metaFor, metricColor, shortLabel } from './format';
import { correlationPhrase, type Lag } from './text';
import { useLoad } from './hooks';
import { CorrelationSheet } from './CorrelationSheet';
import { MetricPicker } from './MetricPicker';
import { Caveat, InlineError, MoreButton, SectionTitle, SignificanceBadge } from './ui';

const ROWS_COLLAPSED = 10;

export interface CorrelationsExplorerProps {
    target: string;
    lag: Lag;
    onTargetChange: (id: string) => void;
    onLagChange: (lag: Lag) => void;
    params: { start?: string; end?: string } | null;
    rangeText: string;
    overview: MetricsOverview | undefined;
    catalog: Map<string, MetricInfo>;
}

export function CorrelationsExplorer({ target, lag, onTargetChange, onLagChange, params, rangeText, overview, catalog }: CorrelationsExplorerProps) {
    const [showDerived, setShowDerived] = useState(false);
    const [showAll, setShowAll] = useState(false);
    const [pickerOpen, setPickerOpen] = useState(false);
    const [pair, setPair] = useState<CorrelationResult | null>(null);
    const [pairOpen, setPairOpen] = useState(false);

    const key = params ? `corr|${target}|${lag}|${params.start ?? ''}|${params.end ?? ''}` : null;
    const loaded = useLoad(key, signal => insightsApi.correlations(target, { ...(params ?? {}), lag }, signal));
    const data = loaded.data ?? (loaded.loading ? loaded.stale : undefined);

    const targetMeta = metaFor(target, catalog);
    const rows = useMemo(() => (data?.results ?? []).filter(r => showDerived || !r.derived), [data, showDerived]);
    const significantCount = rows.filter(r => r.significant && !r.derived).length;
    const derivedCount = data?.results.filter(r => r.derived).length ?? 0;
    const shown = showAll ? rows : rows.slice(0, ROWS_COLLAPSED);
    const stale = Boolean(data && data.target !== target);

    return (
        <section aria-labelledby="corr-title">
            <SectionTitle
                id="corr-title"
                title="What moves with what"
                subtitle={`Rank correlations between ${inSentence(targetMeta.label)} and every other metric, ${rangeText}.`}
            />

            <GlassCard className="p-4 md:p-5">
                <div className="flex flex-col gap-3 md:flex-row md:flex-wrap md:items-center">
                    <button
                        type="button"
                        onClick={() => setPickerOpen(true)}
                        disabled={!overview}
                        className="flex h-12 min-w-0 items-center gap-3 rounded-2xl border border-white/[0.1] bg-white/[0.05] px-4 text-left transition-colors hover:border-white/[0.18] hover:bg-white/[0.08] focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70 md:min-w-[260px]"
                        aria-label={`Target metric: ${targetMeta.label}. Change`}
                    >
                        <span aria-hidden="true" className="h-2.5 w-2.5 shrink-0 rounded-full" style={{ background: metricColor(target, targetMeta.category), boxShadow: `0 0 10px ${metricColor(target, targetMeta.category)}` }} />
                        <span className="min-w-0 flex-1">
                            <span className="block text-[11px] font-semibold uppercase tracking-[0.08em] text-glow-faint">Target</span>
                            <span className="block truncate text-[15px] font-medium text-glow-text">{targetMeta.label}</span>
                        </span>
                        <ChevronDown className="h-4 w-4 shrink-0 text-glow-muted" aria-hidden="true" />
                    </button>
                    <SegmentedControl<'0' | '1'>
                        aria-label="Timing"
                        options={[
                            { value: '0', label: 'Same day' },
                            { value: '1', label: 'Next day' },
                        ]}
                        value={String(lag) as '0' | '1'}
                        onChange={v => onLagChange(v === '1' ? 1 : 0)}
                        fullWidth
                        className="md:w-auto"
                    />
                    <label className="flex min-h-11 cursor-pointer items-center justify-between gap-3 rounded-2xl px-1 text-sm text-glow-muted md:ml-auto">
                        <span>
                            Show same-score pairs
                            {derivedCount > 0 && <span className="text-glow-faint"> ({derivedCount})</span>}
                        </span>
                        <Switch checked={showDerived} onCheckedChange={setShowDerived} aria-label="Show same-score pairs" />
                    </label>
                </div>

                <p className="mt-4 text-[14px] leading-relaxed text-glow-muted">
                    {lag === 1 ? (
                        <>
                            Each metric on one day against <span className="text-glow-text">{inSentence(targetMeta.label)} the next day</span>: what tends to come before a better or worse day.
                        </>
                    ) : (
                        <>
                            Each metric against <span className="text-glow-text">{inSentence(targetMeta.label)} on the same day</span>. Tap a row to see the days behind it.
                        </>
                    )}
                </p>

                {loaded.error ? (
                    <InlineError className="mt-4" error={loaded.error} onRetry={loaded.retry} title="Couldn't load correlations" />
                ) : !data ? (
                    <div className="mt-4 space-y-2" role="status" aria-label="Loading correlations">
                        {Array.from({ length: 6 }, (_, i) => (
                            <Skeleton key={i} className="h-[68px] w-full rounded-2xl" />
                        ))}
                    </div>
                ) : rows.length === 0 ? (
                    <p className="mt-6 pb-2 text-sm text-glow-muted">
                        Not enough paired days for {inSentence(targetMeta.label)} in this period (at least 20 are needed). Try a longer range.
                    </p>
                ) : (
                    <div className={cn('mt-4 transition-opacity duration-200', (loaded.loading || stale) && 'opacity-60')}>
                        <p className="mb-2 px-1 text-xs text-glow-faint">
                            {significantCount} of {rows.filter(r => !r.derived).length} significant · {data.n_days} days · bars run from −1 to +1 with the 95% interval
                        </p>
                        <ul className="grid grid-cols-1 gap-1.5 lg:grid-cols-2 lg:gap-x-4">
                            {shown.map(r => (
                                <li key={r.id}>
                                    <CorrelationRow result={r} lag={lag} catalog={catalog} target={target} onOpen={() => {
                                            setPair(r);
                                            setPairOpen(true);
                                        }} />
                                </li>
                            ))}
                        </ul>
                        {rows.length > ROWS_COLLAPSED && (
                            <MoreButton className="mt-2" expanded={showAll} count={rows.length - ROWS_COLLAPSED} noun="metrics" onClick={() => setShowAll(v => !v)} />
                        )}
                    </div>
                )}

                <div className="mt-4 space-y-1.5 border-t border-white/[0.06] pt-4">
                    <Caveat icon={<Info />}>
                        Correlation isn't causation: two metrics can move together because a third thing drives both. Faded rows could be chance
                        after correcting for the {data?.results.length ?? 'many'} comparisons made.
                    </Caveat>
                </div>
            </GlassCard>

            {overview && (
                <MetricPicker
                    open={pickerOpen}
                    onOpenChange={setPickerOpen}
                    metrics={overview.metrics}
                    categories={overview.categories}
                    title="Target metric"
                    description="See what moves with it"
                    value={target}
                    onSelect={id => {
                        setShowAll(false);
                        onTargetChange(id);
                    }}
                />
            )}

            <CorrelationSheet
                open={pairOpen}
                onOpenChange={setPairOpen}
                x={pair?.id ?? null}
                significant={pair?.significant}
                y={target}
                lag={lag}
                params={params}
                catalog={catalog}
            />
        </section>
    );
}

function CorrelationRow({ result: r, lag, catalog, target, onOpen }: { result: CorrelationResult; lag: Lag; catalog: Map<string, MetricInfo>; target: string; onOpen: () => void }) {
    const meta = metaFor(r.id, catalog, { label: r.label });
    const faded = !r.significant || r.derived;
    const color = r.rho >= 0 ? 'var(--g-accent)' : 'var(--g-sleep-2)';
    const pos = (v: number) => `${((Math.max(-1, Math.min(1, v)) + 1) / 2) * 100}%`;
    const from = Math.min(0, r.rho);
    const to = Math.max(0, r.rho);
    const phrase = correlationPhrase(r, lag, catalog, { id: target });
    return (
        <button
            type="button"
            onClick={onOpen}
            className="group block w-full rounded-2xl border border-transparent px-3 py-3 text-left transition-colors hover:border-white/[0.08] hover:bg-white/[0.04] focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70"
            aria-label={`${meta.label}. ${phrase}. ${r.strength} correlation, rho ${r.rho.toFixed(2)}, ${r.derived ? 'same score' : r.significant ? 'significant' : 'not significant'}. Open scatter plot`}
        >
            <span className="flex items-center justify-between gap-3">
                <span className={cn('min-w-0 truncate text-[15px] font-medium', faded ? 'text-glow-text/70' : 'text-glow-text')}>{shortLabel(meta.label)}</span>
                <SignificanceBadge significant={r.significant} derived={r.derived} />
            </span>
            <span className={cn('mt-2 flex items-center gap-3', faded && 'opacity-55')}>
                <span className="relative block h-2 flex-1 rounded-full bg-white/[0.07]" aria-hidden="true">
                    <span className="absolute inset-y-[-3px] left-1/2 w-px bg-white/20" />
                    <span
                        className="absolute inset-y-0 rounded-full"
                        style={{
                            left: pos(from),
                            right: `calc(100% - ${pos(to)})`,
                            background: `linear-gradient(${r.rho >= 0 ? 90 : 270}deg, color-mix(in srgb, ${color} 45%, transparent), ${color})`,
                            boxShadow: faded ? undefined : `0 0 12px -2px ${color}`,
                        }}
                    />
                    <span className="absolute top-1/2 h-0 border-t border-white/60" style={{ left: pos(r.ci_low), right: `calc(100% - ${pos(r.ci_high)})` }} />
                </span>
                <span className="w-14 shrink-0 text-right text-[13px] font-semibold tabular-nums text-glow-text">ρ {formatSigned(r.rho, 2)}</span>
            </span>
            <span className={cn('mt-1.5 flex items-center justify-between gap-2 text-[13px]', faded ? 'text-glow-faint' : 'text-glow-muted')}>
                <span className="min-w-0">{phrase}</span>
                <ChevronRight className="h-4 w-4 shrink-0 text-glow-faint transition-transform group-hover:translate-x-0.5" aria-hidden="true" />
            </span>
        </button>
    );
}
