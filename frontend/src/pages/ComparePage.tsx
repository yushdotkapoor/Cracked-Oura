import { useCallback, useMemo, useState } from 'react';
import { ArrowLeftRight } from 'lucide-react';
import { PageHeader, Reveal, SegmentedControl, Skeleton, SyncStatusPill } from '@/components/glow';
import { PeriodCompare, TagCompare, type DayRange } from '@/components/compare';
import { MetricDrilldownSheet } from '@/components/drilldown';
import {
    InlineError,
    KEY_METRICS,
    NoDataYet,
    isRangePreset,
    useCatalog,
    useQueryState,
    type RangePreset,
} from '@/components/insights';

type Mode = 'week' | 'custom' | 'tag';

const MODE_OPTIONS: { value: Mode; label: string }[] = [
    { value: 'week', label: 'Week vs week' },
    { value: 'custom', label: 'Custom' },
    { value: 'tag', label: 'Tag' },
];

const MODE_SUBTITLE: Record<Mode, string> = {
    week: 'Seven days against the seven before, metric by metric',
    custom: 'Any two periods side by side',
    tag: 'The days after a tag against comparable days without it',
};

const DAY_RE = /^\d{4}-\d{2}-\d{2}$/;

function parseRange(value: string | undefined): DayRange | undefined {
    const [start, end] = (value ?? '').split('..');
    if (!start || !end || !DAY_RE.test(start) || !DAY_RE.test(end)) return undefined;
    return start <= end ? { start, end } : { start: end, end: start };
}

/**
 * `#/compare?mode=week|custom|tag` — week: `end=YYYY-MM-DD` (last day of A); custom:
 * `a=YYYY-MM-DD..YYYY-MM-DD&b=...`; tag: `tag=<code>&range=30d|90d|1y|all`; all modes: `ids=a,b,c`.
 */
export function ComparePage() {
    const [query, setQuery] = useQueryState();
    const catalog = useCatalog();
    const overview = catalog.overview;

    const mode: Mode = query.mode === 'custom' || query.mode === 'tag' ? query.mode : 'week';
    const weekEnd = query.end && DAY_RE.test(query.end) ? query.end : undefined;
    const customA = parseRange(query.a);
    const customB = parseRange(query.b);
    const preset: RangePreset = isRangePreset(query.range) ? query.range : '90d';

    const idsParam = query.ids ?? '';
    const ids = useMemo(() => {
        const requested = idsParam.split(',').filter(Boolean);
        // Unknown ids would make the whole request fail: drop them once the catalog is known.
        const valid = overview ? requested.filter(id => catalog.byId.has(id)) : requested;
        return valid.length ? valid.slice(0, 20) : [...KEY_METRICS];
    }, [idsParam, overview, catalog.byId]);
    const idsAreDefault = ids.length === KEY_METRICS.length && ids.every((id, i) => id === KEY_METRICS[i]);

    const [metric, setMetric] = useState<{ id: string; day?: string } | null>(null);
    const [metricOpen, setMetricOpen] = useState(false);
    const openMetric = useCallback((id: string, day?: string) => {
        setMetric({ id, day });
        setMetricOpen(true);
    }, []);

    const onIdsChange = (next: string[]) => {
        const isDefault = next.length === KEY_METRICS.length && next.every((id, i) => id === KEY_METRICS[i]);
        setQuery({ ids: isDefault ? null : next.join(',') });
    };

    const empty = overview && !overview.data_range;

    return (
        <>
            <PageHeader title="Compare" subtitle={MODE_SUBTITLE[mode]} right={<SyncStatusPill className="md:hidden" />} />

            {catalog.error && !overview ? (
                <InlineError error={catalog.error} onRetry={catalog.retry} title="Couldn't load your metrics" />
            ) : !overview ? (
                <div className="space-y-5" role="status" aria-label="Loading">
                    <Skeleton className="h-11 w-full rounded-full md:w-[420px]" />
                    <Skeleton className="h-24 w-full rounded-card" />
                    <Skeleton className="h-64 w-full rounded-card" />
                </div>
            ) : empty ? (
                <NoDataYet icon={<ArrowLeftRight />} what="Comparisons" />
            ) : (
                <Reveal className="space-y-5">
                    <SegmentedControl
                        aria-label="What to compare"
                        options={MODE_OPTIONS}
                        value={mode}
                        onChange={m => setQuery({ mode: m === 'week' ? null : m })}
                        fullWidth
                        className="md:w-auto md:min-w-[440px]"
                    />
                    {mode === 'tag' ? (
                        <TagCompare
                            tag={query.tag || undefined}
                            onTagChange={key => setQuery({ tag: key })}
                            preset={preset}
                            onPresetChange={p => setQuery({ range: p === '90d' ? null : p })}
                            ids={ids}
                            idsAreDefault={idsAreDefault}
                            onIdsChange={onIdsChange}
                            overview={overview}
                            catalog={catalog.byId}
                            onOpenMetric={openMetric}
                        />
                    ) : (
                        <PeriodCompare
                            mode={mode}
                            weekEnd={weekEnd}
                            onWeekEndChange={end => setQuery({ end: end ?? null })}
                            customA={customA}
                            customB={customB}
                            onCustomChange={(a, b) => setQuery({ a: `${a.start}..${a.end}`, b: `${b.start}..${b.end}` })}
                            ids={ids}
                            idsAreDefault={idsAreDefault}
                            onIdsChange={onIdsChange}
                            overview={overview}
                            catalog={catalog.byId}
                            onOpenMetric={openMetric}
                        />
                    )}
                </Reveal>
            )}

            <MetricDrilldownSheet metricId={metric?.id ?? null} day={metric?.day} open={metricOpen} onOpenChange={setMetricOpen} />
        </>
    );
}
