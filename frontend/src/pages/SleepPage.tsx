import { useEffect, useState } from 'react';
import { motion, useReducedMotion } from 'motion/react';
import { format } from 'date-fns';
import { ArrowLeft, Moon } from 'lucide-react';
import { DateNav, PageHeader, Reveal, RevealGroup, SyncStatusPill, parseDay, shiftDay } from '@/components/glow';
import { MetricDrilldownSheet } from '@/components/drilldown';
import { useCatalog } from '@/components/drilldown/catalog';
import { shownScore } from '@/components/drilldown/metrics';
import { isNotFound, prefetchQuery, seedQuery, useQuery } from '@/components/drilldown/query';
import { NightTagsCard, ScoreStagesCard, TimelineCard } from '@/components/sleep/NightPanels';
import { SleepSchedule } from '@/components/sleep/SleepSchedule';
import { SleepTiles } from '@/components/sleep/SleepTiles';
import { SLEEP_BASELINE_IDS } from '@/components/sleep/ids';
import { NoDataForDay, Onboarding, PageError } from '@/components/today/PageStates';
import { useDayPager, useOwnBaselines, useRefreshOnSync, useSlideDirection } from '@/components/today/pageHooks';
import { Button } from '@/components/ui/button';
import { dataApi } from '@/lib/data-api';
import { insightsApi } from '@/lib/insights-api';
import { navigate } from '@/lib/router';

const EASE = [0.22, 1, 0.36, 1] as const;

function prefetchNight(day: string) {
    prefetchQuery(`night:${day}`, signal => dataApi.night(day, signal));
    prefetchQuery(`day:${day}`, signal => dataApi.day(day, signal));
}

/**
 * `#/sleep/:day?` — one night in detail: the interactive timeline (stages + heart rate + HRV),
 * the sleep score and stage split, the numbers vs your usual, tags, and a 30-night schedule.
 * Without a day it shows the latest night. Naps and extra sessions get a switcher.
 */
export function SleepPage({ day: urlDay }: { day?: string }) {
    useRefreshOnSync();
    const reduceMotion = useReducedMotion();
    const { catalog } = useCatalog();

    const nightQ = useQuery(urlDay ? `night:${urlDay}` : 'night:latest', signal => dataApi.night(urlDay ?? 'latest', signal));
    const night = nightQ.data;
    const day = urlDay ?? night?.day ?? null;

    useEffect(() => {
        if (!urlDay && night) seedQuery(`night:${night.day}`, night);
    }, [urlDay, night]);

    const dayQ = useQuery(day ? `day:${day}` : null, signal => dataApi.day(day!, signal));
    const baseQ = useQuery(day ? `baselines:sleep:${day}` : null, signal =>
        insightsApi.baselines({ day: day!, ids: SLEEP_BASELINE_IDS }, signal),
    );
    const ownBaseQ = useOwnBaselines(day, dayQ.data);
    const sleepScore = shownScore(dayQ.data, 'sleep');
    // Shared with the schedule chart: used to find the previous night when this one is missing.
    const scheduleStart = day ? shiftDay(day, -29) : '';
    const bedQ = useQuery(day ? `bseries:night.bedtime:${scheduleStart}:${day}` : null, signal =>
        insightsApi.baselineSeries('night.bedtime', { start: scheduleStart, end: day! }, signal),
    );

    const prevNight = night?.prev_day;
    const nextNight = night?.next_day;
    useEffect(() => {
        if (!prevNight && !nextNight) return;
        const timer = window.setTimeout(() => {
            if (prevNight) prefetchNight(prevNight);
            if (nextNight) prefetchNight(nextNight);
        }, 700);
        return () => window.clearTimeout(timer);
    }, [prevNight, nextNight]);

    const latest = catalog?.range?.last ?? (urlDay ? undefined : night?.day);
    const pager = useDayPager('/sleep', day, { min: catalog?.range?.first, max: latest, bareAtMax: false });
    const dir = useSlideDirection(day);

    const [picked, setPicked] = useState<{ day: string | null; id: string | null }>({ day: null, id: null });
    const sessions = night?.sessions ?? [];
    const mainId = sessions.find(s => s.is_main)?.id ?? sessions[0]?.id;
    const selectedId = picked.day === day && sessions.some(s => s.id === picked.id) ? picked.id : mainId;
    const session = sessions.find(s => s.id === selectedId);
    const isMain = !!session && session.id === mainId;

    const [sheet, setSheet] = useState<{ id: string | null; open: boolean }>({ id: null, open: false });
    const openMetric = (id: string) => setSheet({ id, open: true });
    const openNight = (target: string) => navigate(`/sleep/${target}`, { replace: true });

    const emptyDatabase = catalog?.range === null || (!urlDay && isNotFound(nightQ.error));
    const noNight = !!urlDay && isNotFound(nightQ.error);
    const failed = !night && nightQ.error && !isNotFound(nightQ.error);

    let body;
    if (emptyDatabase) {
        body = <Onboarding tone="sleep" />;
    } else if (failed) {
        body = <PageError error={nightQ.error} onRetry={nightQ.reload} what="this night" />;
    } else if (noNight && day) {
        const previous = [...(bedQ.data?.points ?? [])].reverse().find(p => p.t < day && p.v != null)?.t;
        body = (
            <RevealGroup className="space-y-4 md:space-y-5" stagger={0.05}>
                <Reveal>
                    <NoDataForDay
                        day={day}
                        base="/sleep"
                        icon={<Moon />}
                        tone="sleep"
                        title="No night recorded"
                        body={`There's no sleep for the night before ${format(parseDay(day) ?? new Date(), 'EEEE, MMMM d')}. Your ring may not have been worn, or it hasn't synced yet.`}
                        extra={
                            previous ? (
                                <Button variant="secondary" className="h-11 rounded-full px-5" onClick={() => openNight(previous)}>
                                    <ArrowLeft /> Previous night
                                </Button>
                            ) : null
                        }
                    />
                </Reveal>
                <Reveal>
                    <SleepSchedule day={day} onOpenNight={openNight} />
                </Reveal>
            </RevealGroup>
        );
    } else {
        body = (
            <RevealGroup className="space-y-4 md:space-y-5" stagger={0.05}>
                <div className="grid gap-4 md:gap-5 lg:grid-cols-12">
                    <Reveal className="lg:col-span-8">
                        <TimelineCard
                            sessions={sessions}
                            session={session}
                            onSelect={id => setPicked({ day, id })}
                        />
                    </Reveal>
                    <Reveal className="lg:col-span-4">
                        <ScoreStagesCard
                            score={dayQ.data ? sleepScore.score : dayQ.error ? null : undefined}
                            info={catalog?.byId.get('sleep.score')}
                            baselines={baseQ.data?.metrics}
                            own={sleepScore.own}
                            ownBaselines={ownBaseQ.data?.metrics}
                            session={session}
                            isMain={isMain || !session}
                            onOpen={openMetric}
                        />
                    </Reveal>
                </div>
                <Reveal>
                    {session && day ? (
                        <SleepTiles session={session} day={day} baselines={baseQ.data?.metrics} byId={catalog?.byId} isMain={isMain} onOpen={openMetric} />
                    ) : (
                        <div className="h-[340px]" />
                    )}
                </Reveal>
                <div className="grid gap-4 md:gap-5 lg:grid-cols-12">
                    <Reveal className="lg:col-span-8">{day && <SleepSchedule day={day} onOpenNight={openNight} />}</Reveal>
                    <Reveal className="lg:col-span-4">
                        <NightTagsCard tags={dayQ.data?.night_tags ?? (dayQ.error ? [] : undefined)} />
                    </Reveal>
                </div>
            </RevealGroup>
        );
    }

    const date = parseDay(day);
    const subtitle = emptyDatabase
        ? 'No data yet'
        : date
        ? `Night of ${format(parseDay(shiftDay(day!, -1))!, 'EEE, MMM d')} → ${format(date, date.getFullYear() === new Date().getFullYear() ? 'EEE, MMM d' : 'EEE, MMM d, yyyy')}`
        : ' ';

    return (
        <>
            <PageHeader
                title="Sleep"
                subtitle={subtitle}
                right={
                    <>
                        {day && !emptyDatabase && <DateNav day={day} onChange={pager.go} min={catalog?.range?.first} max={latest} />}
                        <SyncStatusPill className="md:hidden" />
                    </>
                }
            />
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
