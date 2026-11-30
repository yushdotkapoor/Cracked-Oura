/**
 * 30-night sleep schedule: bedtime and wake time as clock times (evening at the top, morning at
 * the bottom), the time in bed shaded between them, your usual bedtime / wake ranges, and tags.
 * Drag to read a night; tap (or click, or Enter) to open it.
 */
import { useCallback, useMemo, useRef, type KeyboardEvent, type MouseEvent, type PointerEvent } from 'react';
import { CalendarClock } from 'lucide-react';
import { TimeSeriesChart, type Band, type Marker, type Series } from '@/components/charts';
import { GlassCard, Skeleton, shiftDay } from '@/components/glow';
import { formatClock } from '@/components/drilldown/format';
import { useQuery } from '@/components/drilldown/query';
import { InlineError } from '@/components/drilldown/ui';
import { dataApi } from '@/lib/data-api';
import { insightsApi } from '@/lib/insights-api';

const NIGHTS = 30;
/** Wake time is in hours after midnight; bedtime in hours after 18:00. Plot both after 18:00. */
const WAKE_SHIFT = 6;
const clock = (v: number) => formatClock(18 + v);

export function SleepSchedule({ day, onOpenNight }: { day: string; onOpenNight: (day: string) => void }) {
    const start = shiftDay(day, -(NIGHTS - 1));
    const bedQ = useQuery(`bseries:night.bedtime:${start}:${day}`, signal => insightsApi.baselineSeries('night.bedtime', { start, end: day }, signal));
    const wakeQ = useQuery(`bseries:night.wake_time:${start}:${day}`, signal => insightsApi.baselineSeries('night.wake_time', { start, end: day }, signal));
    const tagStart = shiftDay(start, -1);
    const tagsQ = useQuery(`tags:${tagStart}:${day}`, signal => dataApi.tags({ start: tagStart, end: day }, signal));

    const chart = useMemo(() => {
        const bed = bedQ.data?.points ?? [];
        const wake = wakeQ.data?.points ?? [];
        const plus = (v: number | null) => (v == null ? null : v + WAKE_SHIFT);
        const wakeByDay = new Map(wake.map(p => [p.t, p.v]));
        const series: Series[] = [
            { id: 'bed', label: 'Bedtime', color: 'var(--g-sleep)', points: bed.map(p => ({ t: p.t, v: p.v })) },
            { id: 'wake', label: 'Wake time', color: 'var(--g-activity)', points: wake.map(p => ({ t: p.t, v: plus(p.v) })) },
        ];
        const bands: Band[] = [
            {
                label: 'In bed',
                color: 'var(--g-sleep-2)',
                tooltip: false,
                points: bed.map(p => ({ t: p.t, low: p.v, high: plus(wakeByDay.get(p.t) ?? null) })),
            },
            { label: 'Usual bedtime', color: 'var(--g-sleep)', formatValue: clock, points: bed.map(p => ({ t: p.t, low: p.low, high: p.high })) },
            { label: 'Usual wake', color: 'var(--g-activity)', formatValue: clock, points: wake.map(p => ({ t: p.t, low: plus(p.low), high: plus(p.high) })) },
        ];
        let lo = Infinity;
        let hi = -Infinity;
        const take = (v: number | null) => {
            if (v == null || !Number.isFinite(v)) return;
            lo = Math.min(lo, v);
            hi = Math.max(hi, v);
        };
        bed.forEach(p => { take(p.v); take(p.low); take(p.high); });
        wake.forEach(p => { take(plus(p.v)); take(plus(p.low)); take(plus(p.high)); });
        // Evening at the top: a reversed domain (bottom = latest morning hour, top = earliest evening hour).
        const yDomain: [number, number] | undefined = lo <= hi ? [Math.ceil(hi + 0.25), Math.floor(lo - 0.25)] : undefined;

        const markers: Marker[] = [];
        const seen = new Set<string>();
        for (const tag of tagsQ.data?.tags ?? []) {
            if (tag.night_day < start || tag.night_day > day || seen.has(`${tag.night_day}|${tag.label}`)) continue;
            seen.add(`${tag.night_day}|${tag.label}`);
            markers.push({ t: tag.night_day, label: tag.label, color: 'var(--g-warn)' });
        }
        markers.push({ t: day, label: 'This night', color: 'var(--g-text)' });
        const nights = bed.filter(p => p.v != null).length;
        return { series, bands, yDomain, markers, nights };
    }, [bedQ.data, wakeQ.data, tagsQ.data, start, day]);

    // Tap / click opens the night under the crosshair. The chart reports the scrubbed night just
    // before the click lands (both on pointer up), so read it on the next frame.
    const scrubbed = useRef<string | null>(null);
    const down = useRef<{ x: number; y: number } | null>(null);
    const onScrub = useCallback((t: string | null) => {
        if (t) scrubbed.current = t;
    }, []);
    const openScrubbed = () => {
        requestAnimationFrame(() => {
            const t = scrubbed.current;
            if (t && t !== day) onOpenNight(t);
        });
    };
    const onPointerDown = (event: PointerEvent<HTMLDivElement>) => {
        down.current = { x: event.clientX, y: event.clientY };
    };
    const onClick = (event: MouseEvent<HTMLDivElement>) => {
        const d = down.current;
        down.current = null;
        if ((event.target as Element).closest('button')) return;
        if (d && Math.hypot(event.clientX - d.x, event.clientY - d.y) > 8) return;
        openScrubbed();
    };
    const onKeyDown = (event: KeyboardEvent<HTMLDivElement>) => {
        if (event.key === 'Enter') openScrubbed();
    };

    const error = (!bedQ.data && bedQ.error) || (!wakeQ.data && wakeQ.error);
    const pending = bedQ.pending || wakeQ.pending;

    return (
        <GlassCard className="p-4 sm:p-5">
            <div className="mb-3 flex flex-wrap items-baseline justify-between gap-x-3 gap-y-1">
                <h2 className="flex items-center gap-2 text-[15px] font-semibold text-glow-text">
                    <CalendarClock className="h-4 w-4 text-glow-sleep" aria-hidden="true" />
                    Sleep schedule
                </h2>
                <span className="text-xs text-glow-faint">Last {NIGHTS} nights · tap a night to open it</span>
            </div>
            {error ? (
                <InlineError
                    error={error}
                    what="the schedule"
                    onRetry={() => {
                        if (!bedQ.data) bedQ.reload();
                        if (!wakeQ.data) wakeQ.reload();
                    }}
                />
            ) : pending ? (
                <Skeleton className="h-[260px] w-full rounded-2xl" />
            ) : (
                <div onPointerDown={onPointerDown} onClick={onClick} onKeyDown={onKeyDown} className="[&_.gchart-plot]:cursor-pointer">
                    <TimeSeriesChart
                        series={chart.series}
                        bands={chart.bands}
                        markers={chart.markers}
                        yDomain={chart.yDomain}
                        height={260}
                        xType="day"
                        showPoints
                        zoomable={false}
                        formatValue={clock}
                        formatTick={clock}
                        onScrub={onScrub}
                        emptyMessage="No nights recorded in this period"
                        ariaLabel={`Bedtime and wake time over the last ${NIGHTS} nights. Enter opens the selected night`}
                    />
                </div>
            )}
            {!pending && !error && chart.nights > 0 && (
                <div className="mt-2 flex flex-wrap gap-x-4 gap-y-1 text-xs text-glow-faint">
                    <span className="inline-flex items-center gap-1.5">
                        <span aria-hidden="true" className="h-2.5 w-4 rounded-sm bg-glow-sleep-2/25" />
                        Time in bed
                    </span>
                    <span className="inline-flex items-center gap-1.5">
                        <span aria-hidden="true" className="h-2.5 w-4 rounded-sm border border-dashed border-glow-sleep/50 bg-glow-sleep/10" />
                        Your usual bedtime / wake time
                    </span>
                    <span className="inline-flex items-center gap-1.5">
                        <span aria-hidden="true" className="h-2 w-2 rounded-full bg-glow-warn" />
                        Tags
                    </span>
                </div>
            )}
        </GlassCard>
    );
}
