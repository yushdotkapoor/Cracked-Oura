import { memo, useCallback, useMemo } from 'react';
import { Info, Tag } from 'lucide-react';
import { ComparisonBars, TimeSeriesChart, type Marker, type Series } from '@/components/charts';
import { DeltaChip, GlassCard, SegmentedControl, Skeleton, withAlpha } from '@/components/glow';
import { dataApi, type MetricInfo, type MetricsOverview, type TagEvent } from '@/lib/data-api';
import { insightsApi, type TagEffect } from '@/lib/insights-api';
import { Link } from '@/lib/router';
import { cn } from '@/lib/utils';
import {
    Caveat,
    ConfidenceBadge,
    InlineError,
    RANGE_OPTIONS,
    diffParts,
    effectBarItems,
    effectSizeWord,
    formatDay,
    formatDiff,
    formatNumber,
    formatPct,
    formatTick,
    formatValue,
    isClear,
    metaFor,
    metricColor,
    rangeParams,
    rangePhrase,
    resolveRange,
    shortLabel,
    tagKey,
    tagSentence,
    toneColor,
    useLoad,
    type MetricMeta,
    type RangePreset,
} from '@/components/insights';
import { MetricChips } from './MetricChips';

export interface TagCompareProps {
    tag: string | undefined;
    onTagChange: (key: string) => void;
    preset: RangePreset;
    onPresetChange: (preset: RangePreset) => void;
    ids: string[];
    idsAreDefault: boolean;
    onIdsChange: (ids: string[]) => void;
    overview: MetricsOverview | undefined;
    catalog: Map<string, MetricInfo>;
    onOpenMetric: (id: string, day?: string) => void;
}

const STRIP_MAX = 40;

/** The day a tag can affect for a metric: the same day for activity, the following night otherwise. */
function affectedDay(t: TagEvent, meta: MetricMeta): string {
    return meta.category === 'activity' ? t.day : t.night_day;
}

export function TagCompare({ tag, onTagChange, preset, onPresetChange, ids, idsAreDefault, onIdsChange, overview, catalog, onOpenMetric }: TagCompareProps) {
    const dataRange = overview?.data_range ?? null;
    const range = resolveRange(preset, dataRange);
    const params = rangeParams(preset, dataRange);
    const rangeStart = range?.start;
    const rangeEnd = range?.end;

    // Every tag (for the chooser, the strip and the chart markers): one request, filtered locally.
    const allTags = useLoad('tags-all', signal => dataApi.tags({}, signal));
    const summary = allTags.data?.summary ?? [];
    const selected = (tag ? summary.find(s => tagKey(s) === tag) : undefined) ?? (tag ? undefined : summary[0]);
    const selectedKey = selected ? tagKey(selected) : tag;

    const impactKey = params ? `tagimpact|${params.start ?? ''}|${params.end ?? ''}|${ids.join(',')}` : null;
    const impact = useLoad(impactKey, signal => insightsApi.tags({ ...(params ?? {}), ids }, signal));
    const impactData = impact.data ?? (impact.loading ? impact.stale : undefined);
    const tagImpact = impactData?.tags.find(t => tagKey(t) === selectedKey) ?? null;

    const seriesKey = range ? `tagseries|${range.start}|${range.end}|${ids.join(',')}` : null;
    const series = useLoad(seriesKey, signal => dataApi.series(ids, { start: range?.start, end: range?.end }, signal));
    const seriesData = series.data ?? (series.loading ? series.stale : undefined);

    const events = useMemo(() => {
        if (!allTags.data || !selectedKey || !rangeStart || !rangeEnd) return [];
        return allTags.data.tags
            .filter(t => tagKey(t) === selectedKey && t.day >= rangeStart && t.day <= rangeEnd)
            .sort((x, y) => (x.day < y.day ? 1 : -1));
    }, [allTags.data, selectedKey, rangeStart, rangeEnd]);

    const metas = useMemo(() => new Map(ids.map(id => [id, metaFor(id, catalog)])), [ids, catalog]);
    const effects = tagImpact?.effects ?? [];
    const lead = effects.find(isClear) ?? effects[0];
    const leadMeta = lead ? metas.get(lead.id) ?? metaFor(lead.id, catalog, { label: lead.label, unit: lead.unit }) : null;
    const leadValues = new Map<string, number | null>();
    for (const p of (lead && seriesData?.series[lead.id]) || []) leadValues.set(p.t, p.v);

    const label = selected?.label ?? tagImpact?.label ?? 'this tag';
    const error = allTags.error ?? impact.error;

    return (
        <div className="space-y-5">
            <GlassCard glow="activity" className="space-y-4 p-4 md:p-5">
                <div>
                    <p className="eyebrow mb-2">Tag</p>
                    {allTags.error ? (
                        <InlineError error={allTags.error} onRetry={allTags.retry} title="Couldn't load your tags" />
                    ) : !allTags.data ? (
                        <Skeleton className="h-11 w-full rounded-full" />
                    ) : summary.length === 0 ? (
                        <p className="text-sm text-glow-muted">No tags logged yet. Add tags in the Oura app (alcohol, late meal, caffeine…) to compare the days after them.</p>
                    ) : (
                        <div className="no-scrollbar -mx-4 flex gap-2 overflow-x-auto px-4 md:mx-0 md:flex-wrap md:px-0" role="radiogroup" aria-label="Tag">
                            {summary.map(s => {
                                const on = tagKey(s) === selectedKey;
                                return (
                                    <button
                                        key={tagKey(s)}
                                        type="button"
                                        role="radio"
                                        aria-checked={on}
                                        onClick={() => onTagChange(tagKey(s))}
                                        className={cn(
                                            'inline-flex h-11 shrink-0 items-center gap-2 whitespace-nowrap rounded-full border px-4 text-sm font-medium transition-colors focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70',
                                            on
                                                ? 'border-glow-activity/40 bg-glow-activity/[0.14] text-glow-text shadow-[0_0_18px_-8px_var(--g-activity)]'
                                                : 'border-white/[0.08] text-glow-muted hover:text-glow-text',
                                        )}
                                    >
                                        <Tag className={cn('h-4 w-4', on ? 'text-glow-activity' : 'text-glow-faint')} aria-hidden="true" />
                                        {s.label}
                                        <span className="text-xs tabular-nums text-glow-faint">{s.count}</span>
                                    </button>
                                );
                            })}
                        </div>
                    )}
                </div>
                <div className="flex flex-wrap items-center justify-between gap-3">
                    <p className="text-sm text-glow-muted">Days after {label} vs the same weekdays without it, {rangePhrase(preset)}.</p>
                    <SegmentedControl aria-label="Period" options={RANGE_OPTIONS} value={preset} onChange={onPresetChange} size="sm" />
                </div>
            </GlassCard>

            <MetricChips selected={ids} onChange={onIdsChange} overview={overview} catalog={catalog} isDefault={idsAreDefault} />

            {error && !allTags.error ? (
                <InlineError error={error} onRetry={impact.retry} title="Couldn't load the tag comparison" />
            ) : !impactData || !allTags.data ? (
                <div className="grid grid-cols-1 gap-4 md:grid-cols-2 xl:grid-cols-3" role="status" aria-label="Loading tag comparison">
                    <Skeleton className="h-56 rounded-card md:col-span-2 xl:col-span-3" />
                    {Array.from({ length: 3 }, (_, i) => (
                        <Skeleton key={i} className="h-64 rounded-card" />
                    ))}
                </div>
            ) : summary.length === 0 ? null : !tagImpact ? (
                <GlassCard className="p-6">
                    <p className="text-[15px] font-medium text-glow-text">Not enough {label} days in {rangePhrase(preset)}</p>
                    <p className="mt-1 text-sm text-glow-muted">
                        A tag needs at least 3 tagged days (with data on both sides) before its effect can be estimated
                        {events.length ? ` — there ${events.length === 1 ? 'is' : 'are'} ${events.length} here` : ''}. Try a longer period.
                    </p>
                    {preset !== 'all' && (
                        <button
                            type="button"
                            onClick={() => onPresetChange('all')}
                            className="mt-3 h-11 rounded-full px-3 text-sm font-medium text-glow-accent hover:bg-white/[0.05] focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70"
                        >
                            Use all your data
                        </button>
                    )}
                </GlassCard>
            ) : (
                <div className={cn('space-y-5 transition-opacity duration-200', impact.loading && 'opacity-60')}>
                    <GlassCard className="space-y-4 p-4 md:p-5">
                        <p className="text-[16px] leading-relaxed text-glow-text">{tagSentence(tagImpact, catalog)}</p>
                        {effects.length > 0 && <ComparisonBars items={effectBarItems(effects, catalog)} zero formatValue={formatPct} />}
                        <Caveat icon={<Info />}>
                            {tagImpact.count} tagged days, each compared with days of the same weekday without {label}
                            {tagImpact.excluded_days > 0 ? `; ${tagImpact.excluded_days} days during a possible illness left out` : ''}. Bars show the % difference with its 95%
                            interval; faded bars could be chance. A comparison, not an experiment.
                        </Caveat>
                    </GlassCard>

                    {events.length > 0 && leadMeta && (
                        <div>
                            <p className="eyebrow mb-2">
                                Tagged days · {events.length}
                                {lead && ` · ${shortLabel(leadMeta.label)}`}
                            </p>
                            <ul className="no-scrollbar -mx-4 flex gap-2 overflow-x-auto px-4 pb-1 md:mx-0 md:px-0" aria-label={`Days after ${label}`}>
                                {events.slice(0, STRIP_MAX).map(ev => {
                                    const day = affectedDay(ev, leadMeta);
                                    const v = leadValues.get(day) ?? null;
                                    const d = v != null && lead?.without_mean != null ? v - lead.without_mean : null;
                                    const good = d == null || leadMeta.higherIsBetter == null ? null : d > 0 === leadMeta.higherIsBetter;
                                    return (
                                        <li key={ev.id}>
                                            <Link
                                                to={`/today/${day}`}
                                                className="flex h-[60px] w-[104px] shrink-0 flex-col justify-center rounded-2xl border border-white/[0.07] bg-white/[0.03] px-3 transition-colors hover:border-white/[0.16] hover:bg-white/[0.06] focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70"
                                                aria-label={`${formatDay(day)}: ${shortLabel(leadMeta.label)} ${formatValue(v, leadMeta)}. Open the day`}
                                            >
                                                <span className="text-[11px] font-medium text-glow-faint">{formatDay(day)}</span>
                                                <span className="mt-0.5 text-[15px] font-semibold tabular-nums" style={{ color: v == null ? 'var(--g-text-faint)' : toneColor(good) }}>
                                                    {formatValue(v, leadMeta)}
                                                </span>
                                            </Link>
                                        </li>
                                    );
                                })}
                            </ul>
                            {lead?.without_mean != null && (
                                <p className="mt-1.5 text-xs text-glow-faint">
                                    Typical without {label}: {formatValue(lead.without_mean, leadMeta)}. Tap a day to open it.
                                </p>
                            )}
                        </div>
                    )}

                    {series.error ? <InlineError error={series.error} onRetry={series.retry} title="Couldn't load the charts" /> : null}
                    <ul className="grid grid-cols-1 gap-4 md:grid-cols-2 xl:grid-cols-3">
                        {effects.map(e => {
                            const meta = metas.get(e.id) ?? metaFor(e.id, catalog, { label: e.label, unit: e.unit });
                            return (
                                <li key={e.id}>
                                    <TagEffectCard
                                        effect={e}
                                        meta={meta}
                                        points={seriesData?.series[e.id]}
                                        events={events}
                                        tagLabel={label}
                                        loading={!seriesData}
                                        onOpen={() => onOpenMetric(e.id, range?.end)}
                                    />
                                </li>
                            );
                        })}
                    </ul>
                </div>
            )}
        </div>
    );
}

interface TagEffectCardProps {
    effect: TagEffect;
    meta: MetricMeta;
    points: { t: string; v: number | null }[] | undefined;
    events: TagEvent[];
    tagLabel: string;
    loading: boolean;
    onOpen: () => void;
}

const TagEffectCard = memo(function TagEffectCard({ effect: e, meta, points, events, tagLabel, loading, onOpen }: TagEffectCardProps) {
    const color = metricColor(e.id, meta.category);
    const low = e.confidence === 'low';
    const series = useMemo<Series[] | null>(() => {
        if (!points) return null;
        const main: Series = { id: e.id, label: shortLabel(meta.label), color, unit: meta.unit, points };
        if (e.without_mean == null) return [main];
        const typical: Series = {
            id: 'typical',
            label: `Typical without ${tagLabel}`,
            color: withAlpha('var(--g-text)', 45),
            dashed: true,
            unit: meta.unit,
            points: points.map(p => ({ t: p.t, v: e.without_mean })),
        };
        return [typical, main];
    }, [points, e.id, e.without_mean, meta, color, tagLabel]);
    const markers = useMemo<Marker[]>(
        () => events.map(ev => ({ t: affectedDay(ev, meta), label: tagLabel, color: 'var(--g-activity)' })),
        [events, meta, tagLabel],
    );
    const fmtValue = useCallback((v: number) => formatValue(v, meta), [meta]);
    const fmtTick = useCallback((v: number) => formatTick(v, meta), [meta]);

    return (
        <GlassCard className={cn('flex h-full flex-col p-4', low && 'opacity-[0.85]')}>
            <button
                type="button"
                onClick={onOpen}
                className="-m-2 flex items-start gap-3 rounded-2xl p-2 text-left transition-colors hover:bg-white/[0.04] focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70"
                aria-label={`${meta.label}: ${formatValue(e.with_mean, meta)} with vs ${formatValue(e.without_mean, meta)} without. Open details`}
            >
                <span className="min-w-0 flex-1">
                    <span className="flex items-center gap-2">
                        <span aria-hidden="true" className="h-2 w-2 shrink-0 rounded-full" style={{ background: color, boxShadow: `0 0 8px ${color}` }} />
                        <span className="truncate text-[15px] font-semibold text-glow-text">{shortLabel(meta.label)}</span>
                    </span>
                    <span className="mt-1.5 flex flex-wrap items-baseline gap-x-2 text-[13px] tabular-nums text-glow-muted">
                        <span className="text-lg font-semibold text-glow-text">{formatValue(e.with_mean, meta)}</span>
                        <span>vs {formatValue(e.without_mean, meta)} without</span>
                    </span>
                </span>
                <span className="flex shrink-0 flex-col items-end gap-1.5">
                    <ConfidenceBadge confidence={e.confidence} short />
                    {e.diff != null && <DeltaChip {...diffParts(e.diff, meta)} good={low ? null : e.good} />}
                </span>
            </button>
            <p className="mt-2 text-[11px] tabular-nums leading-relaxed text-glow-faint">
                95% interval {formatDiff(e.ci_low, meta)} to {formatDiff(e.ci_high, meta)}
                {e.pct != null && ` · ${formatPct(e.pct)}`} · {effectSizeWord(e.effect_size)}
                {e.effect_size != null && ` (g ${formatNumber(e.effect_size, 2)})`} · n {e.n_with}/{e.n_without}
            </p>
            <div className="mt-3">
                {series ? (
                    <TimeSeriesChart
                        series={series}
                        markers={markers}
                        height={140}
                        showLegend={false}
                        syncId="compare-tag"
                        formatValue={fmtValue}
                        formatTick={fmtTick}
                        ariaLabel={`${meta.label} with every ${tagLabel} day marked`}
                    />
                ) : loading ? (
                    <Skeleton className="h-[140px] w-full rounded-xl" />
                ) : null}
            </div>
            <p className="mt-auto pt-2 text-[11px] text-glow-faint">Pins: days after {tagLabel}. Dashed: typical without it.</p>
        </GlassCard>
    );
});
