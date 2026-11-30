import { useMemo } from 'react';
import { ArrowLeftRight, ChevronRight, Info, Tag } from 'lucide-react';
import { ComparisonBars } from '@/components/charts';
import { GlassCard, Sheet, Skeleton } from '@/components/glow';
import { Button } from '@/components/ui/button';
import type { MetricInfo } from '@/lib/data-api';
import type { TagEffect, TagImpact, TagImpactResponse } from '@/lib/insights-api';
import { navigate } from '@/lib/router';
import { cn } from '@/lib/utils';
import { effectSizeWord, formatDiff, formatNumber, formatValue, metaFor, shortLabel } from './format';
import type { Loaded, RangePreset } from './hooks';
import { effectBarItems, formatPct, isClear, tagKey, tagSentence } from './text';
import { Badge, Caveat, ConfidenceBadge, InlineError, SectionTitle } from './ui';

const CARD_EFFECTS = 4;

export interface TagEffectsProps {
    /** From useTagImpact (the page also uses it to match tag names in the weekly summary). */
    loaded: Loaded<TagImpactResponse>;
    preset: RangePreset;
    rangeText: string;
    catalog: Map<string, MetricInfo>;
    /** Key (code) of the tag whose sheet is open. */
    openTag: string | null;
    onOpenTagChange: (key: string | null) => void;
}

export function TagEffects({ loaded, preset, rangeText, catalog, openTag, onOpenTagChange }: TagEffectsProps) {
    const data = loaded.data ?? (loaded.loading ? loaded.stale : undefined);

    const tags = useMemo(() => {
        const list = [...(data?.tags ?? [])];
        // Tags with clear effects first, then by how often they were logged.
        return list.sort((a, b) => b.effects.filter(isClear).length - a.effects.filter(isClear).length || b.count - a.count);
    }, [data]);
    const sheetTag = openTag ? tags.find(t => tagKey(t) === openTag) ?? null : null;

    return (
        <section aria-labelledby="tags-title">
            <SectionTitle
                id="tags-title"
                title="Tag effects"
                subtitle={`How the days after each tag differ from comparable days without it, ${rangeText}.`}
            />
            {loaded.error ? (
                <InlineError error={loaded.error} onRetry={loaded.retry} title="Couldn't load tag effects" />
            ) : !data ? (
                <div className="grid grid-cols-1 gap-4 lg:grid-cols-2" role="status" aria-label="Loading tag effects">
                    <Skeleton className="h-72 rounded-card" />
                    <Skeleton className="h-72 rounded-card" />
                </div>
            ) : tags.length === 0 ? (
                <GlassCard className="p-6">
                    <p className="text-[15px] font-medium text-glow-text">No tag has enough days yet</p>
                    <p className="mt-1 text-sm text-glow-muted">
                        Log tags in the Oura app (alcohol, late meal, caffeine…). A tag needs at least 3 tagged days in this period before
                        its effect can be estimated. Try a longer range.
                    </p>
                </GlassCard>
            ) : (
                <ul className={cn('grid gap-4 transition-opacity duration-200 lg:grid-cols-2', loaded.loading && 'opacity-60')}>
                    {tags.map(tag => (
                        <li key={tagKey(tag)}>
                            <TagCard tag={tag} catalog={catalog} onOpen={() => onOpenTagChange(tagKey(tag))} />
                        </li>
                    ))}
                </ul>
            )}
            <TagSheet
                tag={sheetTag}
                open={Boolean(openTag) && Boolean(data)}
                missing={Boolean(openTag) && Boolean(data) && !sheetTag}
                onOpenChange={open => !open && onOpenTagChange(null)}
                catalog={catalog}
                preset={preset}
                rangeText={rangeText}
            />
        </section>
    );
}

function TagCard({ tag, catalog, onOpen }: { tag: TagImpact; catalog: Map<string, MetricInfo>; onOpen: () => void }) {
    const clear = tag.effects.filter(isClear);
    const high = clear.filter(e => e.confidence === 'high').length;
    const items = useMemo(() => effectBarItems(tag.effects.slice(0, CARD_EFFECTS), catalog), [tag, catalog]);
    const first = tag.effects[0];
    return (
        <GlassCard
            glow={clear.length ? 'activity' : 'none'}
            onClick={onOpen}
            aria-label={`${tag.label}: ${tagSentence(tag, catalog)} Open details`}
            className="flex h-full flex-col p-5"
        >
            <div className="flex items-start gap-3">
                <span
                    aria-hidden="true"
                    className="flex h-10 w-10 shrink-0 items-center justify-center rounded-2xl bg-glow-activity/[0.14] text-glow-activity shadow-[0_0_22px_-8px_var(--g-activity)]"
                >
                    <Tag className="h-5 w-5" />
                </span>
                <div className="min-w-0 flex-1">
                    <div className="flex flex-wrap items-center gap-x-2.5 gap-y-1">
                        <h3 className="truncate text-[17px] font-semibold text-glow-text">{tag.label}</h3>
                        {clear.length ? (
                            <Badge tone={high ? 'accent' : 'outline'}>
                                {clear.length} clear {clear.length === 1 ? 'effect' : 'effects'}
                            </Badge>
                        ) : (
                            <Badge>No clear effect</Badge>
                        )}
                    </div>
                    <p className="mt-0.5 text-[13px] text-glow-muted">
                        {tag.count} tagged {tag.count === 1 ? 'day' : 'days'}
                        {tag.excluded_days > 0 && <span className="text-glow-faint"> · {tag.excluded_days} illness days left out</span>}
                    </p>
                </div>
                <ChevronRight className="mt-1 h-5 w-5 shrink-0 text-glow-faint" aria-hidden="true" />
            </div>

            <p className={cn('mt-3 text-[14px] leading-relaxed', clear.length ? 'text-glow-text/90' : 'text-glow-muted')}>{tagSentence(tag, catalog, 2)}</p>

            {items.length > 0 && (
                <div className={cn('mt-4', !clear.length && 'opacity-70')}>
                    <ComparisonBars items={items} zero formatValue={formatPct} />
                </div>
            )}

            <p className="mt-auto pt-4 text-xs tabular-nums text-glow-faint">
                {first ? `${first.n_with} days with vs ${first.n_without} without, same weekdays` : 'Compared on the same weekdays'} · bars: % difference, 95% interval
            </p>
        </GlassCard>
    );
}

interface TagSheetProps {
    tag: TagImpact | null;
    open: boolean;
    /** The requested tag isn't in this period's results. */
    missing: boolean;
    onOpenChange: (open: boolean) => void;
    catalog: Map<string, MetricInfo>;
    preset: RangePreset;
    rangeText: string;
}

function TagSheet({ tag, open, missing, onOpenChange, catalog, preset, rangeText }: TagSheetProps) {
    const items = useMemo(() => (tag ? effectBarItems(tag.effects, catalog) : []), [tag, catalog]);
    const compareTo = tag ? `/compare?mode=tag&tag=${encodeURIComponent(tagKey(tag))}${preset !== '90d' ? `&range=${preset}` : ''}` : null;

    return (
        <Sheet
            open={open}
            onOpenChange={onOpenChange}
            title={tag ? tag.label : 'Tag'}
            description={tag ? `${tag.count} tagged days in ${rangeText}` : undefined}
            footer={
                compareTo ? (
                    <Button
                        className="h-11 w-full"
                        onClick={() => {
                            onOpenChange(false);
                            navigate(compareTo);
                        }}
                    >
                        <ArrowLeftRight /> Compare before/after
                    </Button>
                ) : undefined
            }
        >
            {missing || !tag ? (
                <p className="text-sm text-glow-muted">This tag doesn't have enough tagged days in {rangeText} to estimate its effects. Try a longer range.</p>
            ) : (
                <div className="space-y-6">
                    <p className="text-[16px] leading-relaxed text-glow-text">{tagSentence(tag, catalog)}</p>

                    {items.length > 0 && (
                        <div>
                            <p className="eyebrow mb-2">Difference vs days without it (%, 95% interval)</p>
                            <ComparisonBars items={items} zero formatValue={formatPct} />
                        </div>
                    )}

                    <div>
                        <p className="eyebrow mb-1">Every metric</p>
                        <ul className="divide-y divide-white/[0.06]">
                            {tag.effects.map(e => (
                                <EffectRow key={e.id} effect={e} catalog={catalog} />
                            ))}
                        </ul>
                    </div>

                    <div className="space-y-2 rounded-2xl border border-white/[0.06] bg-white/[0.03] p-4">
                        <Caveat icon={<Info />}>
                            Each day after {tag.label} is compared with days of the same weekday without it (weekday-matched), so weekend habits
                            don't masquerade as a tag effect. “Unadjusted” is the plain difference, for comparison.
                            {tag.excluded_days > 0 && ` ${tag.excluded_days} days inside a possible illness were left out.`}
                        </Caveat>
                        <Caveat icon={<Info />}>
                            This is a comparison, not an experiment: if {tag.label} tends to come with other changes (later nights, travel), their
                            effect is mixed in. About {tag.effects.length} metrics are tested per tag, so an occasional medium-confidence result
                            can be chance.
                        </Caveat>
                    </div>
                </div>
            )}
        </Sheet>
    );
}

function EffectRow({ effect: e, catalog }: { effect: TagEffect; catalog: Map<string, MetricInfo> }) {
    const meta = metaFor(e.id, catalog, { label: e.label, unit: e.unit });
    const low = e.confidence === 'low';
    return (
        <li className={cn('py-3', low && 'opacity-70')}>
            <div className="flex items-start justify-between gap-3">
                <span className="min-w-0 text-[15px] font-medium text-glow-text">{shortLabel(meta.label)}</span>
                <ConfidenceBadge confidence={e.confidence} />
            </div>
            <p className="mt-1 text-[14px] tabular-nums text-glow-muted">
                <span className="text-glow-text">{formatValue(e.with_mean, meta)}</span> with vs {formatValue(e.without_mean, meta)} without
                {e.diff != null && (
                    <>
                        {' '}
                        · <span style={{ color: low ? undefined : e.good == null ? undefined : e.good ? 'var(--g-good)' : 'var(--g-bad)' }}>{formatDiff(e.diff, meta)}</span>
                        {e.pct != null && ` (${formatPct(e.pct)})`}
                    </>
                )}
            </p>
            <p className="mt-1 text-xs tabular-nums leading-relaxed text-glow-faint">
                95% interval {formatDiff(e.ci_low, meta)} to {formatDiff(e.ci_high, meta)} · effect size{' '}
                {e.effect_size != null ? `${formatNumber(e.effect_size, 2)} (${effectSizeWord(e.effect_size)})` : '–'} · n {e.n_with} with / {e.n_without} without
                {e.raw_diff != null && ` · unadjusted ${formatDiff(e.raw_diff, meta)}`}
            </p>
        </li>
    );
}
