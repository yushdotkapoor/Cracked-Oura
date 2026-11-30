import { useMemo, useState, type ReactNode } from 'react';
import { ArrowDownRight, ArrowUpRight, ChevronDown, ChevronRight } from 'lucide-react';
import { GlassCard, Skeleton, parseDay } from '@/components/glow';
import type { MetricInfo } from '@/lib/data-api';
import { insightsApi, type Anomaly, type EventKind, type InsightEvent } from '@/lib/insights-api';
import { hrefFor } from '@/lib/router';
import { cn } from '@/lib/utils';
import { daysBetween, formatDay, formatDayRange, formatValue, metaFor, shortLabel, toneColor } from './format';
import { useLoad } from './hooks';
import { EVENT_STYLE } from './text';
import { Badge, Collapse, InlineError, MoreButton, SectionTitle } from './ui';

const UNEXPLAINED_COLLAPSED = 6;
const EVENTS_COLLAPSED = 4;
const EXPLAINED_COLLAPSED = 8;

function reasonsOf(a: Anomaly): string[] {
    const reasons = a.tags.map(t => `after ${t}`);
    if (a.event) reasons.push(`during ${EVENT_STYLE[a.event].label.toLowerCase()}`);
    return reasons;
}

export interface UnusualDaysProps {
    range: { start: string; end: string } | null;
    rangeText: string;
    catalog: Map<string, MetricInfo>;
    onOpenMetric: (id: string, day?: string) => void;
}

export function UnusualDays({ range, rangeText, catalog, onOpenMetric }: UnusualDaysProps) {
    const key = range ? `anom|${range.start}|${range.end}` : null;
    const loaded = useLoad(key, signal => insightsApi.anomalies({ start: range?.start, end: range?.end, limit: 1000 }, signal));
    const data = loaded.data ?? (loaded.loading ? loaded.stale : undefined);

    const [showAllEvents, setShowAllEvents] = useState(false);
    const [showAllUnexplained, setShowAllUnexplained] = useState(false);
    const [explainedOpen, setExplainedOpen] = useState(false);
    const [showAllExplained, setShowAllExplained] = useState(false);
    const [reason, setReason] = useState<string | null>(null);
    const [eventKind, setEventKind] = useState<EventKind | null>(null);

    const unexplained = useMemo(() => data?.anomalies.filter(a => !a.explained) ?? [], [data]);
    const explained = useMemo(() => data?.anomalies.filter(a => a.explained) ?? [], [data]);
    const reasonCounts = useMemo(() => {
        const counts = new Map<string, number>();
        for (const a of explained) for (const r of reasonsOf(a)) counts.set(r, (counts.get(r) ?? 0) + 1);
        return [...counts.entries()].sort((x, y) => y[1] - x[1]);
    }, [explained]);
    const activeReason = reason && reasonCounts.some(([r]) => r === reason) ? reason : null;
    const explainedShown = useMemo(() => {
        const list = activeReason ? explained.filter(a => reasonsOf(a).includes(activeReason)) : explained;
        // Newest first reads naturally once the reasons are known.
        return [...list].sort((a, b) => (a.day < b.day ? 1 : a.day > b.day ? -1 : Math.abs(b.z) - Math.abs(a.z)));
    }, [explained, activeReason]);

    const events = data?.events ?? [];
    const kindCounts = (Object.keys(EVENT_STYLE) as EventKind[])
        .map(kind => [kind, events.filter(e => e.kind === kind).length] as const)
        .filter(([, n]) => n > 0);
    const activeKind = eventKind && kindCounts.some(([k]) => k === eventKind) ? eventKind : null;
    const shownEvents = activeKind ? events.filter(e => e.kind === activeKind) : events;
    const counts = data?.counts;

    return (
        <section aria-labelledby="unusual-title">
            <SectionTitle
                id="unusual-title"
                title="Unusual days"
                subtitle={`Days when a key metric was far outside your usual range, ${rangeText}.`}
                right={
                    counts ? (
                        <>
                            <Badge tone={counts.unexplained ? 'warn' : 'faint'}>{counts.unexplained} unexplained</Badge>
                            <Badge tone="faint">{counts.explained} explained</Badge>
                        </>
                    ) : undefined
                }
            />

            {loaded.error ? (
                <InlineError error={loaded.error} onRetry={loaded.retry} title="Couldn't load unusual days" />
            ) : !data || !range ? (
                <div className="space-y-4" role="status" aria-label="Loading unusual days">
                    <Skeleton className="h-16 w-full rounded-card" />
                    <div className="grid grid-cols-1 gap-3 md:grid-cols-2">
                        <Skeleton className="h-36 rounded-card" />
                        <Skeleton className="h-36 rounded-card" />
                    </div>
                    <Skeleton className="h-64 w-full rounded-card" />
                </div>
            ) : (
                <div className={cn('space-y-4 transition-opacity duration-200', loaded.loading && 'opacity-60')}>
                    <Timeline start={range.start} end={range.end} events={events} anomalies={data.anomalies} />

                    {events.length > 0 && (
                        <div>
                            <h3 className="eyebrow mb-2.5">Patterns over several days · {events.length}</h3>
                            {kindCounts.length > 1 && (
                                <div className="no-scrollbar -mx-4 mb-3 flex gap-2 overflow-x-auto px-4 md:mx-0 md:px-0" role="group" aria-label="Filter patterns">
                                    <ReasonChip active={!activeKind} onClick={() => setEventKind(null)}>
                                        All {events.length}
                                    </ReasonChip>
                                    {kindCounts.map(([kind, n]) => (
                                        <ReasonChip key={kind} active={activeKind === kind} onClick={() => setEventKind(activeKind === kind ? null : kind)}>
                                            <span aria-hidden="true" className="mr-1.5 inline-block h-2 w-2 rounded-full" style={{ background: EVENT_STYLE[kind].color }} />
                                            {EVENT_STYLE[kind].label} {n}
                                        </ReasonChip>
                                    ))}
                                </div>
                            )}
                            <ul className="grid grid-cols-1 gap-3 md:grid-cols-2 xl:grid-cols-3">
                                {(showAllEvents ? shownEvents : shownEvents.slice(0, EVENTS_COLLAPSED)).map(ev => (
                                    <li key={`${ev.kind}-${ev.start}`}>
                                        <EventCard event={ev} catalog={catalog} />
                                    </li>
                                ))}
                            </ul>
                            {shownEvents.length > EVENTS_COLLAPSED && (
                                <MoreButton className="mt-2" expanded={showAllEvents} count={shownEvents.length - EVENTS_COLLAPSED} noun="events" onClick={() => setShowAllEvents(v => !v)} />
                            )}
                        </div>
                    )}

                    <GlassCard className="p-2 md:p-3">
                        <div className="px-3 pb-1 pt-3">
                            <h3 className="text-[15px] font-semibold text-glow-text">Not explained by a tag or event</h3>
                            <p className="mt-0.5 text-[13px] text-glow-faint">Most unusual first. Tap one to see it against your history.</p>
                        </div>
                        {unexplained.length === 0 ? (
                            <p className="px-3 py-6 text-sm text-glow-muted">
                                {data.anomalies.length ? 'Every unusual day in this period lines up with a tag or an event.' : 'Nothing unusual in this period. Your metrics stayed within their usual ranges.'}
                            </p>
                        ) : (
                            <ul className="mt-1 grid grid-cols-1 lg:grid-cols-2 lg:gap-x-4 [&>li]:border-t [&>li]:border-white/[0.05]">
                                {(showAllUnexplained ? unexplained : unexplained.slice(0, UNEXPLAINED_COLLAPSED)).map(a => (
                                    <li key={`${a.day}-${a.id}`}>
                                        <AnomalyRow anomaly={a} catalog={catalog} onOpen={() => onOpenMetric(a.id, a.day)} />
                                    </li>
                                ))}
                            </ul>
                        )}
                        {unexplained.length > UNEXPLAINED_COLLAPSED && (
                            <MoreButton className="my-1" expanded={showAllUnexplained} count={unexplained.length - UNEXPLAINED_COLLAPSED} onClick={() => setShowAllUnexplained(v => !v)} />
                        )}

                        {explained.length > 0 && (
                            <div className="mt-1 border-t border-white/[0.06]">
                                <button
                                    type="button"
                                    aria-expanded={explainedOpen}
                                    aria-controls="explained-anomalies"
                                    onClick={() => setExplainedOpen(v => !v)}
                                    className="flex min-h-14 w-full items-center gap-3 rounded-2xl px-3 py-3 text-left transition-colors hover:bg-white/[0.04] focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70"
                                >
                                    <span className="min-w-0 flex-1">
                                        <span className="block text-[15px] font-semibold text-glow-text">Explained · {explained.length}</span>
                                        <span className="mt-0.5 block truncate text-[13px] text-glow-faint">
                                            {reasonCounts.slice(0, 3).map(([r, n]) => `${n} ${r}`).join(' · ')}
                                        </span>
                                    </span>
                                    <ChevronDown className={cn('h-5 w-5 shrink-0 text-glow-muted transition-transform', explainedOpen && 'rotate-180')} aria-hidden="true" />
                                </button>
                                <Collapse open={explainedOpen} id="explained-anomalies">
                                    <div className="no-scrollbar -mx-1 flex gap-2 overflow-x-auto px-4 pb-2 pt-1" role="group" aria-label="Filter by reason">
                                        <ReasonChip active={!activeReason} onClick={() => setReason(null)}>
                                            All {explained.length}
                                        </ReasonChip>
                                        {reasonCounts.map(([r, n]) => (
                                            <ReasonChip key={r} active={activeReason === r} onClick={() => setReason(activeReason === r ? null : r)}>
                                                {r} {n}
                                            </ReasonChip>
                                        ))}
                                    </div>
                                    <ul className="grid grid-cols-1 lg:grid-cols-2 lg:gap-x-4 [&>li]:border-t [&>li]:border-white/[0.05]">
                                        {(showAllExplained ? explainedShown : explainedShown.slice(0, EXPLAINED_COLLAPSED)).map(a => (
                                            <li key={`${a.day}-${a.id}`}>
                                                <AnomalyRow anomaly={a} catalog={catalog} onOpen={() => onOpenMetric(a.id, a.day)} reasons={reasonsOf(a)} muted />
                                            </li>
                                        ))}
                                    </ul>
                                    {explainedShown.length > EXPLAINED_COLLAPSED && (
                                        <MoreButton className="my-1" expanded={showAllExplained} count={explainedShown.length - EXPLAINED_COLLAPSED} onClick={() => setShowAllExplained(v => !v)} />
                                    )}
                                </Collapse>
                            </div>
                        )}
                    </GlassCard>
                    <p className="text-xs leading-relaxed text-glow-faint">
                        A day is flagged when a key metric is at least 2.5 robust standard deviations from your usual (z). “Explained” means a tag
                        was logged the evening before or the day falls inside one of the patterns above; it isn't a diagnosis.
                    </p>
                </div>
            )}
        </section>
    );
}

function ReasonChip({ active, onClick, children }: { active: boolean; onClick: () => void; children: ReactNode }) {
    return (
        <button
            type="button"
            aria-pressed={active}
            onClick={onClick}
            className={cn(
                'inline-flex h-11 shrink-0 items-center whitespace-nowrap rounded-full border px-3.5 text-[13px] font-medium transition-colors focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70',
                active ? 'border-white/[0.16] bg-white/[0.12] text-glow-text' : 'border-white/[0.07] bg-white/[0.03] text-glow-muted hover:text-glow-text',
            )}
        >
            {children}
        </button>
    );
}

function EventCard({ event, catalog }: { event: InsightEvent; catalog: Map<string, MetricInfo> }) {
    const style = EVENT_STYLE[event.kind];
    const Icon = style.icon;
    return (
        <GlassCard
            as="a"
            href={hrefFor(`/today/${event.start}`)}
            interactive
            className="flex h-full flex-col gap-3 p-4"
            aria-label={`${style.label}, ${formatDayRange(event.start, event.end)}. ${event.summary} Open the first day.`}
        >
            <span aria-hidden="true" className="pointer-events-none absolute inset-x-6 top-0 h-px" style={{ background: `linear-gradient(90deg, transparent, ${style.color}, transparent)` }} />
            <div className="flex items-start gap-3">
                <span
                    aria-hidden="true"
                    className="flex h-10 w-10 shrink-0 items-center justify-center rounded-2xl"
                    style={{ background: `color-mix(in srgb, ${style.color} 16%, transparent)`, color: style.color, boxShadow: `0 0 22px -8px ${style.color}` }}
                >
                    <Icon className="h-5 w-5" />
                </span>
                <div className="min-w-0 flex-1">
                    <p className="text-[15px] font-semibold text-glow-text">{style.label}</p>
                    <p className="text-[13px] tabular-nums text-glow-muted">
                        {formatDayRange(event.start, event.end)} · {event.days} {event.days === 1 ? 'day' : 'days'}
                    </p>
                </div>
                <ChevronRight className="mt-1 h-4 w-4 shrink-0 text-glow-faint" aria-hidden="true" />
            </div>
            <p className="text-[14px] leading-relaxed text-glow-text/90">{event.summary}</p>
            {event.metrics.length > 0 && (
                <div className="mt-auto flex flex-wrap gap-1.5">
                    {event.metrics.map(id => (
                        <Badge key={id}>{shortLabel(metaFor(id, catalog).label)}</Badge>
                    ))}
                </div>
            )}
        </GlassCard>
    );
}

function AnomalyRow({ anomaly: a, catalog, onOpen, reasons, muted }: { anomaly: Anomaly; catalog: Map<string, MetricInfo>; onOpen: () => void; reasons?: string[]; muted?: boolean }) {
    const meta = metaFor(a.id, catalog, { label: a.label, unit: a.unit });
    const date = parseDay(a.day);
    const Arrow = a.direction === 'up' ? ArrowUpRight : ArrowDownRight;
    const color = toneColor(a.good);
    const much = Math.abs(a.z) >= 4 ? 'Much ' : '';
    const word = `${much}${a.direction === 'up' ? (meta.kind === 'duration' ? 'longer' : 'higher') : meta.kind === 'duration' ? 'shorter' : 'lower'}`;
    const spoken = `${formatDay(a.day)}: ${shortLabel(meta.label)} ${formatValue(a.value, meta)}${a.baseline != null ? `, usual ${formatValue(a.baseline, meta)}` : ''}, ${word.toLowerCase()} than usual${reasons?.length ? `, ${reasons.join(', ')}` : ''}. Open details`;
    return (
        <button
            type="button"
            onClick={onOpen}
            aria-label={spoken}
            className="flex min-h-[64px] w-full items-center gap-3 rounded-2xl px-3 py-3 text-left transition-colors hover:bg-white/[0.04] focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70"
        >
            <span className={cn('flex w-11 shrink-0 flex-col items-center rounded-xl border border-white/[0.06] bg-white/[0.04] py-1.5 leading-none', muted && 'opacity-80')}>
                <span className="text-[10px] font-semibold uppercase tracking-[0.06em] text-glow-faint">{date ? date.toLocaleDateString(undefined, { month: 'short' }) : ''}</span>
                <span className="mt-1 text-[17px] font-semibold tabular-nums text-glow-text">{date?.getDate()}</span>
                <span className="mt-1 text-[10px] text-glow-faint">{date ? date.toLocaleDateString(undefined, { weekday: 'short' }) : ''}</span>
            </span>
            <span className="min-w-0 flex-1">
                <span className={cn('block truncate text-[15px] font-medium', muted ? 'text-glow-text/85' : 'text-glow-text')}>{shortLabel(meta.label)}</span>
                <span className="mt-0.5 block text-[13px] tabular-nums text-glow-muted">
                    {formatValue(a.value, meta)}
                    {a.baseline != null && <span className="text-glow-faint"> · usual {formatValue(a.baseline, meta)}</span>}
                </span>
                {reasons && reasons.length > 0 && (
                    <span className="mt-1.5 flex flex-wrap gap-1">
                        {reasons.map(r => (
                            <Badge key={r}>{r}</Badge>
                        ))}
                    </span>
                )}
            </span>
            <span className="flex shrink-0 flex-col items-end gap-1">
                <span className="inline-flex items-center gap-0.5 text-[13px] font-semibold" style={{ color }}>
                    <Arrow className="h-4 w-4" aria-hidden="true" />
                    {word}
                </span>
                <span className="text-[11px] tabular-nums text-glow-faint" title="Robust z-score: how many typical deviations from your usual">
                    z {a.z > 0 ? '+' : '−'}
                    {Math.abs(a.z).toFixed(1)}
                </span>
            </span>
        </button>
    );
}

/** One-line overview of the period: event spans and unusual days as dots (decorative; the lists carry the content). */
function Timeline({ start, end, events, anomalies }: { start: string; end: string; events: InsightEvent[]; anomalies: Anomaly[] }) {
    const span = Math.max(1, daysBetween(start, end) + 1);
    const x = (day: string) => (Math.min(span, Math.max(0, daysBetween(start, day))) / span) * 100;
    const dots = useMemo(() => {
        // One dot per day and lane (unexplained above, explained below).
        const seen = new Map<string, boolean>();
        for (const a of anomalies) {
            const k = `${a.day}|${a.explained ? 1 : 0}`;
            if (!seen.has(k)) seen.set(k, a.explained);
        }
        return [...seen.entries()].map(([k, explained]) => ({ day: k.split('|')[0], explained }));
    }, [anomalies]);

    return (
        <GlassCard className="px-4 pb-3 pt-4" aria-hidden="true">
            <div className="relative h-12">
                <div className="absolute inset-x-0 top-1/2 h-px -translate-y-1/2 bg-white/[0.08]" />
                {events.map(ev => {
                    const style = EVENT_STYLE[ev.kind];
                    const left = x(ev.start);
                    const width = Math.max(1.2, ((daysBetween(ev.start, ev.end) + 1) / span) * 100);
                    return (
                        <span
                            key={`${ev.kind}-${ev.start}`}
                            className="absolute top-1/2 h-3 -translate-y-1/2 rounded-full"
                            style={{ left: `${left}%`, width: `${width}%`, background: style.color, boxShadow: `0 0 14px -2px ${style.color}` }}
                        />
                    );
                })}
                {dots.map(d => (
                    <span
                        key={`${d.day}-${d.explained}`}
                        className={cn('absolute h-1.5 w-1.5 -translate-x-1/2 rounded-full', d.explained ? 'bottom-0 bg-white/25' : 'top-0 bg-glow-warn shadow-[0_0_8px_var(--g-warn)]')}
                        style={{ left: `${x(d.day)}%` }}
                    />
                ))}
            </div>
            <div className="mt-2 flex items-center justify-between gap-3 text-[11px] tabular-nums text-glow-faint">
                <span>{formatDayRange(start, start)}</span>
                <span>{formatDayRange(end, end)}</span>
            </div>
            <div className="mt-2 flex flex-wrap gap-x-3 gap-y-1 text-[11px] text-glow-faint">
                <span className="inline-flex items-center gap-1.5"><span className="h-1.5 w-1.5 rounded-full bg-glow-warn" />unexplained</span>
                <span className="inline-flex items-center gap-1.5"><span className="h-1.5 w-1.5 rounded-full bg-white/25" />explained</span>
                <span className="inline-flex items-center gap-1.5"><span className="h-1.5 w-3 rounded-full bg-glow-temp" />possible illness</span>
                <span className="inline-flex items-center gap-1.5"><span className="h-1.5 w-3 rounded-full bg-glow-bad" />poor recovery</span>
                <span className="inline-flex items-center gap-1.5"><span className="h-1.5 w-3 rounded-full bg-glow-good" />great recovery</span>
            </div>
        </GlassCard>
    );
}
