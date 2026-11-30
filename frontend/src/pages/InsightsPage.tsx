import { useCallback, useState } from 'react';
import { Lightbulb } from 'lucide-react';
import { PageHeader, Reveal, RevealGroup, SegmentedControl, Skeleton, SyncStatusPill } from '@/components/glow';
import {
    CorrelationsExplorer,
    InlineError,
    NoDataYet,
    RANGE_OPTIONS,
    SectionNav,
    SectionTitle,
    TagEffects,
    UnusualDays,
    WeeklySummaryCard,
    formatDayRange,
    isRangePreset,
    rangeParams,
    rangePhrase,
    resolveRange,
    tagKey,
    useCatalog,
    useQueryState,
    useTagImpact,
    type Lag,
    type RangePreset,
} from '@/components/insights';
import { MetricDrilldownSheet } from '@/components/drilldown';
import { navigate } from '@/lib/router';

const DEFAULT_TARGET = 'readiness.score';
const DAY_RE = /^\d{4}-\d{2}-\d{2}$/;

const SECTIONS = [
    { id: 'ins-week', label: 'This week' },
    { id: 'ins-unusual', label: 'Unusual days' },
    { id: 'ins-tags', label: 'Tags' },
    { id: 'ins-links', label: 'Correlations' },
];

/**
 * `#/insights?range=90d&week=YYYY-MM-DD&target=<metric>&lag=0|1` — weekly summary, unusual days and
 * events, tag effects and the correlations explorer. Every statistic comes from the insights engine.
 */
export function InsightsPage() {
    const [query, setQuery] = useQueryState();
    const catalog = useCatalog();
    const overview = catalog.overview;
    const dataRange = overview?.data_range;

    const preset: RangePreset = isRangePreset(query.range) ? query.range : '90d';
    const weekEnd = query.week && DAY_RE.test(query.week) ? query.week : undefined;
    const lag: Lag = query.lag === '1' ? 1 : 0;
    const requestedTarget = query.target || DEFAULT_TARGET;
    const target = overview && !catalog.byId.has(requestedTarget) ? DEFAULT_TARGET : requestedTarget;

    const range = resolveRange(preset, dataRange);
    const params = rangeParams(preset, dataRange);
    const rangeText = rangePhrase(preset);
    const tagImpact = useTagImpact(params);

    const [metric, setMetric] = useState<{ id: string; day?: string } | null>(null);
    const [metricOpen, setMetricOpen] = useState(false);
    const [openTag, setOpenTag] = useState<string | null>(null);

    const openMetric = useCallback((id: string, day?: string) => {
        setMetric({ id, day });
        setMetricOpen(true);
    }, []);
    const openDay = useCallback((day: string, kind: 'sleep' | 'today') => navigate(`/${kind}/${day}`), []);
    const tags = (tagImpact.data ?? tagImpact.stale)?.tags;
    const openTagText = useCallback(
        (text: string) => {
            const match = tags?.find(t => text.includes(t.label));
            if (!match) return false;
            setOpenTag(tagKey(match));
            return true;
        },
        [tags],
    );

    const empty = overview && !dataRange;

    return (
        <>
            <PageHeader
                title="Insights"
                subtitle={dataRange ? `Patterns in your data · ${formatDayRange(dataRange.first, dataRange.last)}` : 'Patterns in your data'}
                right={
                    <>
                        {!empty && (
                            <SegmentedControl
                                aria-label="Period for unusual days, tags and correlations"
                                options={RANGE_OPTIONS}
                                value={preset}
                                onChange={v => setQuery({ range: v === '90d' ? null : v })}
                                size="sm"
                            />
                        )}
                        <SyncStatusPill className="md:hidden" />
                    </>
                }
            />

            {catalog.error && !overview ? (
                <InlineError error={catalog.error} onRetry={catalog.retry} title="Couldn't load your metrics" />
            ) : !overview ? (
                <div className="space-y-5" role="status" aria-label="Loading insights">
                    <Skeleton className="h-12 w-full rounded-full" />
                    <Skeleton className="h-80 w-full rounded-card" />
                    <Skeleton className="h-64 w-full rounded-card" />
                </div>
            ) : empty ? (
                <NoDataYet icon={<Lightbulb />} what="Weekly summaries, unusual days, tag effects and correlations" />
            ) : (
                <>
                    <SectionNav items={SECTIONS} />
                    <RevealGroup className="space-y-12 md:space-y-14">
                        <Reveal>
                            <section id="ins-week" aria-labelledby="week-title" className="scroll-mt-20">
                                <SectionTitle id="week-title" title="Weekly summary" subtitle="Your week in plain English. Tap a highlight or a metric to dig in." />
                                <WeeklySummaryCard
                                    weekEnd={weekEnd}
                                    onWeekEndChange={w => setQuery({ week: w ?? null })}
                                    dataRange={dataRange}
                                    catalog={catalog.byId}
                                    onOpenMetric={openMetric}
                                    onOpenDay={openDay}
                                    onOpenTagText={openTagText}
                                />
                            </section>
                        </Reveal>
                        <Reveal>
                            <div id="ins-unusual" className="scroll-mt-20">
                                <UnusualDays range={range} rangeText={rangeText} catalog={catalog.byId} onOpenMetric={openMetric} />
                            </div>
                        </Reveal>
                        <Reveal>
                            <div id="ins-tags" className="scroll-mt-20">
                                <TagEffects
                                    loaded={tagImpact}
                                    preset={preset}
                                    rangeText={rangeText}
                                    catalog={catalog.byId}
                                    openTag={openTag}
                                    onOpenTagChange={setOpenTag}
                                />
                            </div>
                        </Reveal>
                        <Reveal>
                            <div id="ins-links" className="scroll-mt-20">
                                <CorrelationsExplorer
                                    target={target}
                                    lag={lag}
                                    onTargetChange={id => setQuery({ target: id === DEFAULT_TARGET ? null : id })}
                                    onLagChange={l => setQuery({ lag: l === 1 ? '1' : null })}
                                    params={params}
                                    rangeText={rangeText}
                                    overview={overview}
                                    catalog={catalog.byId}
                                />
                            </div>
                        </Reveal>
                    </RevealGroup>
                </>
            )}

            <MetricDrilldownSheet metricId={metric?.id ?? null} day={metric?.day} open={metricOpen} onOpenChange={setMetricOpen} />
        </>
    );
}
