import { useMemo, useState } from 'react';
import { Activity, ArrowRight, ChevronLeft, ChevronRight, CloudMoon, Sparkles, Tag } from 'lucide-react';
import { DeltaChip, GlassCard, Skeleton, shiftDay } from '@/components/glow';
import { Link } from '@/lib/router';
import { insightsApi, type WeeklySummary } from '@/lib/insights-api';
import type { MetricInfo } from '@/lib/data-api';
import { cn } from '@/lib/utils';
import { useIsDesktop } from '@/hooks/useMediaQuery';
import { diffParts, formatDayRange, formatValue, metaFor, metricColor, shortLabel } from './format';
import { useLoad } from './hooks';
import { InlineError, MoreButton } from './ui';

/** |% vs usual| below this reads as "about usual" (neutral chip). */
const USUAL_PCT = 3;
const TILES_COLLAPSED = 6;
const SENTENCES_COLLAPSED = 2;
const HIGHLIGHTS_COLLAPSED = 3;

type Highlight = WeeklySummary['highlights'][number];

const HIGHLIGHT_STYLE: Record<string, { icon: typeof Sparkles; color: string; label: string }> = {
    best_night: { icon: Sparkles, color: 'var(--g-good)', label: 'Best night' },
    worst_night: { icon: CloudMoon, color: 'var(--g-bad)', label: 'Toughest night' },
    tag: { icon: Tag, color: 'var(--g-activity)', label: 'Tag' },
    anomaly: { icon: Activity, color: 'var(--g-warn)', label: 'Unusual' },
};

export interface WeeklySummaryCardProps {
    weekEnd: string | undefined;
    onWeekEndChange: (weekEnd: string | undefined) => void;
    dataRange: { first: string; last: string } | null | undefined;
    catalog: Map<string, MetricInfo>;
    onOpenMetric: (id: string, day?: string) => void;
    onOpenDay: (day: string, kind: 'sleep' | 'today') => void;
    /** A tag highlight was tapped (its sentence); return false if no tag matched. */
    onOpenTagText: (text: string) => boolean;
}

export function WeeklySummaryCard({ weekEnd, onWeekEndChange, dataRange, catalog, onOpenMetric, onOpenDay, onOpenTagText }: WeeklySummaryCardProps) {
    const [allTiles, setAllTiles] = useState(false);
    const [allSentences, setAllSentences] = useState(false);
    const [allHighlights, setAllHighlights] = useState(false);
    const isDesktop = useIsDesktop();
    const loaded = useLoad(`summary|${weekEnd ?? 'latest'}`, signal => insightsApi.summary(weekEnd, signal));
    const summary = loaded.data ?? (loaded.loading ? loaded.stale : undefined);

    const highlightTexts = useMemo(() => new Set(summary?.highlights.map(h => h.text) ?? []), [summary]);
    const overview = summary?.sentences.filter(s => !highlightTexts.has(s)) ?? [];

    const start = summary?.week_start ?? null;
    const end = summary?.week_end ?? null;
    const canPrev = Boolean(end && dataRange && start && start > dataRange.first);
    const canNext = Boolean(end && dataRange && end < dataRange.last);
    const isLatest = Boolean(end && dataRange && end >= dataRange.last);

    const step = (delta: number) => {
        if (!end) return;
        const next = shiftDay(end, delta);
        onWeekEndChange(dataRange && next >= dataRange.last ? undefined : next);
    };

    const openHighlight = (h: Highlight) => {
        if ((h.kind === 'best_night' || h.kind === 'worst_night') && h.day) return onOpenDay(h.day, 'sleep');
        if (h.kind === 'tag' && onOpenTagText(h.text)) return;
        if (h.id) return onOpenMetric(h.id, h.day);
        if (h.day) onOpenDay(h.day, 'today');
    };

    const tiles = (summary?.metrics ?? []).filter(m => m.mean != null);
    const shownTiles = allTiles ? tiles : tiles.slice(0, TILES_COLLAPSED);

    return (
        <GlassCard glow="sleep" className="p-5 md:p-7">
            <div className="flex flex-wrap items-center justify-between gap-3">
                <div className="min-w-0">
                    <p className="eyebrow">{isLatest ? 'Your latest week' : 'Week'}</p>
                    <p className="mt-0.5 text-sm font-medium tabular-nums text-glow-muted" aria-live="polite">
                        {start && end ? formatDayRange(start, end) : ' '}
                    </p>
                </div>
                <div className="inline-flex h-11 items-center rounded-full border border-white/[0.08] bg-white/[0.04]">
                    <button
                        type="button"
                        className="flex h-11 w-11 items-center justify-center rounded-full text-glow-muted transition-colors hover:bg-white/[0.07] hover:text-glow-text focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70 disabled:pointer-events-none disabled:opacity-35"
                        onClick={() => step(-7)}
                        disabled={!canPrev || loaded.loading}
                        aria-label="Previous week"
                    >
                        <ChevronLeft className="h-5 w-5" />
                    </button>
                    <span className="px-1 text-[13px] font-medium text-glow-muted">7 days</span>
                    <button
                        type="button"
                        className="flex h-11 w-11 items-center justify-center rounded-full text-glow-muted transition-colors hover:bg-white/[0.07] hover:text-glow-text focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70 disabled:pointer-events-none disabled:opacity-35"
                        onClick={() => step(7)}
                        disabled={!canNext || loaded.loading}
                        aria-label="Next week"
                    >
                        <ChevronRight className="h-5 w-5" />
                    </button>
                </div>
            </div>

            {loaded.error ? (
                <InlineError className="mt-5" error={loaded.error} onRetry={loaded.retry} title="Couldn't load the weekly summary" />
            ) : !summary ? (
                <div className="mt-5 space-y-3" role="status" aria-label="Loading weekly summary">
                    <Skeleton className="h-8 w-4/5" />
                    <Skeleton className="h-4 w-full" />
                    <Skeleton className="h-4 w-11/12" />
                    <Skeleton className="h-4 w-3/4" />
                    <div className="grid grid-cols-2 gap-3 pt-3 md:grid-cols-3">
                        {Array.from({ length: 6 }, (_, i) => (
                            <Skeleton key={i} className="h-[74px] rounded-2xl" />
                        ))}
                    </div>
                </div>
            ) : (
                <div className={cn('mt-4 transition-opacity duration-200 lg:grid lg:grid-cols-[minmax(0,1.15fr)_minmax(0,1fr)] lg:gap-8', loaded.loading && 'opacity-60')}>
                    <div className="min-w-0">
                        <h3 className="text-[22px] font-semibold leading-snug tracking-[-0.02em] text-glow-text md:text-[26px]">{summary.headline}</h3>
                        {overview.length > 0 && (
                            <ul className="mt-3 space-y-1.5">
                                {(allSentences || isDesktop ? overview : overview.slice(0, SENTENCES_COLLAPSED)).map(s => (
                                    <li key={s} className="flex gap-2.5 text-[15px] leading-relaxed text-glow-muted">
                                        <span aria-hidden="true" className="mt-[9px] h-1.5 w-1.5 shrink-0 rounded-full bg-glow-sleep/70" />
                                        <span>{s}</span>
                                    </li>
                                ))}
                            </ul>
                        )}
                        {!isDesktop && overview.length > SENTENCES_COLLAPSED && (
                            <button
                                type="button"
                                aria-expanded={allSentences}
                                onClick={() => setAllSentences(v => !v)}
                                className="-ml-2 mt-1 h-11 rounded-full px-2 text-sm font-medium text-glow-accent hover:bg-white/[0.05] focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70"
                            >
                                {allSentences ? 'Show less' : 'Read the full summary'}
                            </button>
                        )}

                        {summary.highlights.length > 0 && (
                            <ul className="mt-5 space-y-2" aria-label="Highlights">
                                {(allHighlights ? summary.highlights : summary.highlights.slice(0, HIGHLIGHTS_COLLAPSED)).map((h, i) => {
                                    const style = HIGHLIGHT_STYLE[h.kind] ?? HIGHLIGHT_STYLE.anomaly;
                                    const Icon = style.icon;
                                    const actionable = Boolean(h.day || h.id || h.kind === 'tag');
                                    return (
                                        <li key={`${h.kind}-${i}`}>
                                            <button
                                                type="button"
                                                disabled={!actionable}
                                                onClick={() => openHighlight(h)}
                                                className="group flex min-h-11 w-full items-start gap-3 rounded-2xl border border-white/[0.06] bg-white/[0.03] px-3.5 py-3 text-left transition-colors hover:border-white/[0.12] hover:bg-white/[0.06] focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70 disabled:cursor-default"
                                            >
                                                <span
                                                    aria-hidden="true"
                                                    className="mt-0.5 flex h-7 w-7 shrink-0 items-center justify-center rounded-full"
                                                    style={{ background: `color-mix(in srgb, ${style.color} 16%, transparent)`, color: style.color }}
                                                >
                                                    <Icon className="h-4 w-4" />
                                                </span>
                                                <span className="min-w-0 flex-1 text-[14px] leading-relaxed text-glow-text">{h.text}</span>
                                                {actionable && (
                                                    <ChevronRight className="mt-1 h-4 w-4 shrink-0 text-glow-faint transition-transform group-hover:translate-x-0.5" aria-hidden="true" />
                                                )}
                                            </button>
                                        </li>
                                    );
                                })}
                            </ul>
                        )}
                        {summary.highlights.length > HIGHLIGHTS_COLLAPSED && (
                            <MoreButton
                                className="mt-1"
                                expanded={allHighlights}
                                count={summary.highlights.length - HIGHLIGHTS_COLLAPSED}
                                noun={summary.highlights.length - HIGHLIGHTS_COLLAPSED === 1 ? 'highlight' : 'highlights'}
                                onClick={() => setAllHighlights(v => !v)}
                            />
                        )}
                        {overview.length === 0 && summary.highlights.length === 0 && (
                            <p className="mt-2 text-sm text-glow-muted">Nothing was recorded in these 7 days. Step back to an earlier week.</p>
                        )}
                    </div>

                    {tiles.length > 0 && (
                        <div className="mt-6 min-w-0 lg:mt-1">
                            <p className="eyebrow mb-2.5">Averages vs your usual</p>
                            <ul className="grid grid-cols-2 gap-2.5 sm:grid-cols-3 lg:grid-cols-2">
                                {shownTiles.map(m => {
                                    const meta = metaFor(m.id, catalog, { label: m.label, unit: m.unit });
                                    const color = metricColor(m.id, meta.category);
                                    const pct = m.pct_vs_baseline;
                                    const usual = pct != null && Math.abs(pct) < USUAL_PCT;
                                    const pctGood = pct == null || usual || meta.higherIsBetter == null ? null : pct > 0 === meta.higherIsBetter;
                                    const absDelta = pct == null && m.mean != null && m.baseline != null ? m.mean - m.baseline : null;
                                    return (
                                        <li key={m.id}>
                                            <button
                                                type="button"
                                                onClick={() => onOpenMetric(m.id, end ?? undefined)}
                                                aria-label={`${meta.label}: ${formatValue(m.mean, meta)} average. Open details`}
                                                className="flex h-full min-h-[78px] w-full flex-col gap-1.5 rounded-2xl border border-white/[0.06] bg-white/[0.03] p-3 text-left transition-colors hover:border-white/[0.12] hover:bg-white/[0.06] focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70"
                                            >
                                                <span className="flex min-w-0 items-center gap-1.5">
                                                    <span aria-hidden="true" className="h-1.5 w-1.5 shrink-0 rounded-full" style={{ background: color, boxShadow: `0 0 8px ${color}` }} />
                                                    <span className="truncate text-xs font-medium text-glow-muted">{shortLabel(meta.label)}</span>
                                                </span>
                                                <span className="text-lg font-semibold leading-none tabular-nums text-glow-text">{formatValue(m.mean, meta)}</span>
                                                <span className="flex flex-wrap items-center gap-1.5">
                                                    {pct != null ? (
                                                        <DeltaChip value={pct} suffix="%" decimals={Math.abs(pct) < 10 ? 1 : 0} good={pctGood} />
                                                    ) : absDelta != null ? (
                                                        <DeltaChip {...diffParts(absDelta, meta)} good={null} />
                                                    ) : (
                                                        <span className="text-xs text-glow-faint">No usual yet</span>
                                                    )}
                                                    {m.prev_mean != null && (
                                                        <span className="truncate text-[11px] text-glow-faint">prev {formatValue(m.prev_mean, meta)}</span>
                                                    )}
                                                </span>
                                            </button>
                                        </li>
                                    );
                                })}
                            </ul>
                            {tiles.length > TILES_COLLAPSED && (
                                <MoreButton className="mt-2" expanded={allTiles} count={tiles.length - TILES_COLLAPSED} noun="metrics" onClick={() => setAllTiles(v => !v)} />
                            )}
                            <p className="mt-2 text-xs leading-relaxed text-glow-faint">
                                Chips compare the week's average with your usual (the median of the 28 days before); within ±{USUAL_PCT}% shows as neutral.
                            </p>
                        </div>
                    )}
                </div>
            )}

            {summary && end && (
                <div className="mt-5 flex flex-wrap gap-2 border-t border-white/[0.06] pt-4">
                    <Link
                        to={`/compare?mode=week&end=${end}`}
                        className="inline-flex h-11 items-center gap-1.5 rounded-full px-3 text-sm font-medium text-glow-accent transition-colors hover:bg-white/[0.06] focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70"
                    >
                        Compare with the week before <ArrowRight className="h-4 w-4" aria-hidden="true" />
                    </Link>
                </div>
            )}
        </GlassCard>
    );
}
