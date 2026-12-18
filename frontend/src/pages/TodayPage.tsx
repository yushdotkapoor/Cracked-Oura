import { useEffect, useState } from 'react';
import { motion, useReducedMotion } from 'motion/react';
import { format } from 'date-fns';
import { DateNav, PageHeader, Reveal, RevealGroup, SyncStatusPill, parseDay, shiftDay } from '@/components/glow';
import { MetricDrilldownSheet } from '@/components/drilldown';
import { useCatalog } from '@/components/drilldown/catalog';
import { isNotFound, prefetchQuery, seedQuery, useQuery } from '@/components/drilldown/query';
import { EventCard, StoodOutCard } from '@/components/today/DayAlerts';
import { DayExtras } from '@/components/today/DayExtras';
import { KeyMetrics } from '@/components/today/KeyMetrics';
import { LastNightCard } from '@/components/today/LastNightCard';
import { NoDataForDay, Onboarding, PageError } from '@/components/today/PageStates';
import { ScoreHero } from '@/components/today/ScoreHero';
import { WeekTeaser } from '@/components/today/WeekTeaser';
import { useDayPager, useOwnBaselines, useRefreshOnSync, useSlideDirection } from '@/components/today/pageHooks';
import { dataApi } from '@/lib/data-api';
import { insightsApi } from '@/lib/insights-api';

const EASE = [0.22, 1, 0.36, 1] as const;

/** Days around `day` worth having ready for a swipe. */
function prefetchDay(day: string) {
    prefetchQuery(`day:${day}`, signal => dataApi.day(day, signal));
    prefetchQuery(`night:${day}`, signal => dataApi.night(day, signal));
    prefetchQuery(`baselines:${day}`, signal => insightsApi.baselines({ day }, signal));
}

/**
 * `#/today/:day?` — the morning screen: the three score rings, anything unusual, last night,
 * key metrics vs your usual, tags and workouts, and the week so far. Without a day it shows
 * the latest day with data. Swipe or use the arrows to change day; tap anything for details.
 */
export function TodayPage({ day: urlDay }: { day?: string }) {
    useRefreshOnSync();
    const reduceMotion = useReducedMotion();
    const { catalog } = useCatalog();

    const dayQ = useQuery(urlDay ? `day:${urlDay}` : 'day:latest', signal => dataApi.day(urlDay ?? 'latest', signal));
    const detail = dayQ.data;
    const day = urlDay ?? detail?.day ?? null;
    const latest = catalog?.range?.last ?? (urlDay ? undefined : detail?.day);

    useEffect(() => {
        if (!urlDay && detail) seedQuery(`day:${detail.day}`, detail);
    }, [urlDay, detail]);

    // Everything else for the day, in parallel.
    const nightQ = useQuery(day ? `night:${day}` : null, signal => dataApi.night(day!, signal));
    const baseQ = useQuery(day ? `baselines:${day}` : null, signal => insightsApi.baselines({ day: day! }, signal));
    const ownBaseQ = useOwnBaselines(day, detail);
    const alertStart = day ? shiftDay(day, -30) : '';
    const alertsQ = useQuery(day ? `anomalies:${alertStart}:${day}` : null, signal =>
        insightsApi.anomalies({ start: alertStart, end: day! }, signal),
    );
    const summaryQ = useQuery(day ? `summary:${day}` : null, signal => insightsApi.summary(day!, signal));

    // Have the neighbouring days ready for a swipe.
    const prevDay = detail?.prev_day;
    const nextDay = detail?.next_day;
    useEffect(() => {
        if (!prevDay && !nextDay) return;
        const timer = window.setTimeout(() => {
            if (prevDay) prefetchDay(prevDay);
            if (nextDay) prefetchDay(nextDay);
        }, 700);
        return () => window.clearTimeout(timer);
    }, [prevDay, nextDay]);

    const pager = useDayPager('/today', day, { min: catalog?.range?.first, max: latest });
    const dir = useSlideDirection(day);
    const [sheet, setSheet] = useState<{ id: string | null; open: boolean }>({ id: null, open: false });
    const openMetric = (id: string) => setSheet({ id, open: true });

    const emptyDatabase = catalog?.range === null || (!urlDay && isNotFound(dayQ.error));
    const dayMissing = !!urlDay && isNotFound(dayQ.error);
    const failed = !detail && dayQ.error && !isNotFound(dayQ.error);

    const event = day ? alertsQ.data?.events.find(e => e.start <= day && day <= e.end) : undefined;
    const stoodOut = day
        ? (alertsQ.data?.anomalies ?? []).filter(a => a.day === day).sort((a, b) => Math.abs(b.z) - Math.abs(a.z)).slice(0, 3)
        : [];
    const nightError = nightQ.error && !isNotFound(nightQ.error) ? nightQ.error : undefined;

    let body;
    if (emptyDatabase) {
        body = <Onboarding />;
    } else if (failed) {
        body = <PageError error={dayQ.error} onRetry={dayQ.reload} />;
    } else if (dayMissing && day) {
        body = <NoDataForDay day={day} latest={latest} base="/today" />;
    } else {
        body = (
            <RevealGroup className="space-y-4 md:space-y-5" stagger={0.05}>
                {event && (
                    <Reveal>
                        <EventCard event={event} />
                    </Reveal>
                )}
                <div className="grid gap-4 md:gap-5 lg:grid-cols-12">
                    <Reveal className="lg:col-span-7">
                        <ScoreHero
                            detail={detail}
                            baselines={baseQ.data?.metrics}
                            ownBaselines={ownBaseQ.data?.metrics}
                            baselinesPending={baseQ.pending || ownBaseQ.pending}
                            onOpen={openMetric}
                        />
                    </Reveal>
                    <Reveal className="lg:col-span-5">
                        {day && (
                            <LastNightCard
                                day={day}
                                glance={detail ? detail.night : undefined}
                                night={nightQ.data}
                                nightPending={nightQ.pending}
                                nightError={nightError}
                                onRetry={nightQ.reload}
                            />
                        )}
                    </Reveal>
                </div>
                {stoodOut.length > 0 && (
                    <Reveal>
                        <StoodOutCard anomalies={stoodOut} byId={catalog?.byId} onOpen={openMetric} />
                    </Reveal>
                )}
                <Reveal>
                    <KeyMetrics day={day} metrics={detail?.metrics} baselines={baseQ.data?.metrics} byId={catalog?.byId} onOpen={openMetric} />
                </Reveal>
                <div className="grid gap-4 md:gap-5 lg:grid-cols-12">
                    <Reveal className="lg:col-span-7">
                        <WeekTeaser summary={summaryQ.data} pending={summaryQ.pending} error={summaryQ.error} onRetry={summaryQ.reload} />
                    </Reveal>
                    <Reveal className="lg:col-span-5">
                        {detail && <DayExtras tags={detail.tags} nightTags={detail.night_tags} workouts={detail.workouts} />}
                    </Reveal>
                </div>
            </RevealGroup>
        );
    }

    const date = parseDay(day);
    return (
        <>
            <PageHeader
                title="Today"
                subtitle={
                    emptyDatabase
                        ? 'No data yet'
                        : date
                            ? format(date, date.getFullYear() === new Date().getFullYear() ? 'EEEE, MMMM d' : 'EEEE, MMMM d, yyyy')
                            : '\u00a0'
                }
                right={
                    <>
                        {day && !emptyDatabase && (
                            <DateNav day={day} onChange={pager.go} min={catalog?.range?.first} max={latest} />
                        )}
                        <SyncStatusPill className="md:hidden" />
                    </>
                }
            />
            {/* Swipe left / right to change day. Clipped so the slide never causes sideways scrolling. */}
            <div {...pager.swipe} className="-mx-4 overflow-x-clip px-4">
                <motion.div
                    key={day ?? 'loading'}
                    initial={{ opacity: 0, x: reduceMotion ? 0 : dir * 28 }}
                    animate={{ opacity: 1, x: 0 }}
                    transition={{ duration: reduceMotion ? 0.12 : 0.36, ease: EASE }}
                >
                    {body}
                </motion.div>
            </div>
            <MetricDrilldownSheet
                metricId={sheet.id}
                day={day ?? undefined}
                open={sheet.open}
                onOpenChange={open => setSheet(s => ({ ...s, open }))}
            />
        </>
    );
}
