/**
 * Alerts for the day: an insights event it falls inside (possible illness, low / great recovery),
 * and the metrics that stood out (anomalies) that day. Patterns in the data, never a diagnosis.
 */
import { ArrowRight, BatteryLow, ChevronRight, Sparkles, Thermometer } from 'lucide-react';
import { GlassCard, formatDayLabel, type GlowTone } from '@/components/glow';
import { fallbackInfo } from '@/components/drilldown/catalog';
import { formatMetricText } from '@/components/drilldown/format';
import { accentFor, cleanLabel } from '@/components/drilldown/metrics';
import { Chip } from '@/components/drilldown/ui';
import type { MetricInfo } from '@/lib/data-api';
import type { Anomaly, EventKind, InsightEvent } from '@/lib/insights-api';
import { Link } from '@/lib/router';
import { cn } from '@/lib/utils';

const EVENT_META: Record<EventKind, { title: string; tone: GlowTone; icon: typeof Thermometer; note?: string }> = {
    possible_illness: {
        title: 'Possible illness',
        tone: 'hr',
        icon: Thermometer,
        note: "A pattern in your data, not a diagnosis. If you feel unwell, rest and look after yourself.",
    },
    poor_recovery: { title: 'Recovery has been low', tone: 'activity', icon: BatteryLow },
    great_recovery: { title: 'Great recovery', tone: 'readiness', icon: Sparkles },
};

function rangeLabel(e: InsightEvent): string {
    return e.start === e.end ? formatDayLabel(e.start) : `${formatDayLabel(e.start)} – ${formatDayLabel(e.end)}`;
}

export function EventCard({ event }: { event: InsightEvent }) {
    const meta = EVENT_META[event.kind] ?? EVENT_META.poor_recovery;
    const Icon = meta.icon;
    return (
        <GlassCard glow={meta.tone} role="status" className="flex gap-3.5 p-4 sm:p-5">
            <span
                aria-hidden="true"
                className="flex h-10 w-10 shrink-0 items-center justify-center rounded-2xl border border-white/[0.1] bg-white/[0.05]"
                style={{ color: `var(--g-${meta.tone === 'activity' ? 'warn' : meta.tone})` }}
            >
                <Icon className="h-5 w-5" />
            </span>
            <div className="min-w-0 flex-1">
                <div className="flex flex-wrap items-baseline justify-between gap-x-3 gap-y-0.5">
                    <h2 className="text-[15px] font-semibold text-glow-text">{meta.title}</h2>
                    <span className="text-xs tabular-nums text-glow-muted">
                        {rangeLabel(event)} · {event.days} day{event.days === 1 ? '' : 's'}
                    </span>
                </div>
                <p className="mt-1 text-sm leading-relaxed text-glow-text/90">{event.summary}</p>
                {meta.note && <p className="mt-1.5 text-xs text-glow-faint">{meta.note}</p>}
                <Link
                    to="/insights"
                    className="mt-2 inline-flex h-11 items-center gap-1.5 rounded-full text-[13px] font-medium text-glow-text hover:underline focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70"
                >
                    See it in Insights <ArrowRight className="h-4 w-4" aria-hidden="true" />
                </Link>
            </div>
        </GlassCard>
    );
}

export function StoodOutCard({ anomalies, byId, onOpen }: {
    anomalies: Anomaly[];
    byId: Map<string, MetricInfo> | undefined;
    onOpen: (id: string) => void;
}) {
    return (
        <GlassCard className="p-4 sm:p-5">
            <h2 className="eyebrow mb-2">Stood out</h2>
            <ul className="-mx-2">
                {anomalies.map(a => {
                    const info = byId?.get(a.id) ?? fallbackInfo(a.id, a.label);
                    const reasons = [...a.tags.map(t => `after ${t}`), ...(a.event ? [EVENT_META[a.event]?.title.toLowerCase() ?? a.event] : [])];
                    return (
                        <li key={a.id}>
                            <button
                                type="button"
                                onClick={() => onOpen(a.id)}
                                className="flex min-h-11 w-full items-center gap-3 rounded-2xl px-2 py-2 text-left transition-colors hover:bg-white/[0.04] focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70"
                            >
                                <span
                                    aria-hidden="true"
                                    className="h-2 w-2 shrink-0 rounded-full"
                                    style={{ background: accentFor(a.id), boxShadow: `0 0 10px ${accentFor(a.id)}` }}
                                />
                                <span className="min-w-0 flex-1">
                                    <span className="block text-[15px] text-glow-text">
                                        {cleanLabel(info.label)}{' '}
                                        <span className={cn('font-semibold', a.good === true ? 'text-glow-good' : a.good === false ? 'text-[#fca5a5]' : 'text-glow-text')}>
                                            {formatMetricText(info, a.value)}
                                        </span>
                                    </span>
                                    <span className="mt-0.5 flex flex-wrap items-center gap-1.5 text-xs text-glow-muted">
                                        {a.baseline != null && <span>usual {formatMetricText(info, a.baseline)}</span>}
                                        {reasons.map(r => (
                                            <Chip key={r} className="h-6 text-[11px]">{r}</Chip>
                                        ))}
                                    </span>
                                </span>
                                <ChevronRight className="h-4 w-4 shrink-0 text-glow-faint" aria-hidden="true" />
                            </button>
                        </li>
                    );
                })}
            </ul>
        </GlassCard>
    );
}
