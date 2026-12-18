/**
 * Mini visuals for tool results (`tool_result.data`, by kind): a chart for series, a compact
 * table, score rings for a day, a stage strip for a night, and the weekly summary. Every number
 * leads somewhere: metrics open the drill-down sheet, days open Today / Sleep.
 */
import { useMemo, useState, type ReactNode } from 'react';
import { ArrowRight, ChevronDown } from 'lucide-react';
import { ErrorBoundary } from '@/components/ErrorBoundary';
import { ScoreRing, formatDayLabel } from '@/components/glow';
import { OWN_SCORE_IDS, SCORE_IDS } from '@/components/drilldown/metrics';
import { ownCaption } from '@/components/today/text';
import { Sparkline, STAGE_COLOR, STAGE_LABEL, TimeSeriesChart, type Series, type Stage } from '@/components/charts';
import type {
    DayToolData,
    NightToolData,
    SeriesToolData,
    SummaryToolData,
    TableToolData,
    ToolData,
} from '@/lib/advisor-api';
import type { ToolStep } from '@/hooks/useChat';
import { navigate } from '@/lib/router';
import { cn } from '@/lib/utils';
import { metricByLabel, useAdvisorUi } from './context';
import {
    formatClock,
    formatHours,
    formatMetricValue,
    formatNumber,
    formatSigned,
    isClockMetric,
    metricColor,
    rangeLabel,
    shortDate,
} from './describe';

// --- Shared bits ----------------------------------------------------------------------------

function LinkOut({ children, onClick }: { children: ReactNode; onClick: () => void }) {
    return (
        <button
            type="button"
            onClick={onClick}
            className="-my-2 inline-flex min-h-[44px] items-center gap-1 rounded-lg px-1 text-[13px] font-medium text-[#b9b0ff] hover:text-white focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70"
        >
            {children}
            <ArrowRight className="h-3.5 w-3.5" aria-hidden="true" />
        </button>
    );
}

// --- Series -----------------------------------------------------------------------------------

interface SeriesStats {
    last: { t: string; v: number } | null;
    mean: number | null;
    min: { t: string; v: number } | null;
    max: { t: string; v: number } | null;
}

function seriesStats(points: { t: string; v: number | null }[]): SeriesStats {
    let last: SeriesStats['last'] = null;
    let min: SeriesStats['min'] = null;
    let max: SeriesStats['max'] = null;
    let sum = 0;
    let n = 0;
    for (const p of points) {
        if (p.v === null || !Number.isFinite(p.v)) continue;
        last = { t: p.t, v: p.v };
        if (!min || p.v < min.v) min = { t: p.t, v: p.v };
        if (!max || p.v > max.v) max = { t: p.t, v: p.v };
        sum += p.v;
        n += 1;
    }
    return { last, mean: n ? sum / n : null, min, max };
}

function SeriesVisual({ data, compact }: { data: SeriesToolData; compact: boolean }) {
    const { openMetric } = useAdvisorUi();
    const list = useMemo(
        () => data.series.filter(s => s.points.some(p => p.v !== null)).slice(0, 4),
        [data],
    );
    const chartSeries = useMemo<Series[]>(() => {
        if (list.length > 2) return [];
        return list.map((s, i) => ({
            id: s.id,
            label: s.label,
            color: metricColor(s.id, i),
            unit: s.unit,
            points: s.points,
            kind: 'line' as const,
            axis: i === 1 && s.unit !== list[0].unit ? ('right' as const) : ('left' as const),
        }));
    }, [list]);

    if (!list.length) return <p className="text-sm text-glow-muted">No values in this range.</p>;

    const per = data.agg === 'week' ? 'Weekly averages' : data.agg === 'month' ? 'Monthly averages' : null;

    return (
        <div className="space-y-3">
            <div className={cn('grid gap-2', list.length > 1 && 'sm:grid-cols-2')}>
                {list.map((s, i) => {
                    const stats = seriesStats(s.points);
                    const color = metricColor(s.id, i);
                    const fmt = (v: number | null | undefined) => formatMetricValue(v, s.unit, s.id);
                    return (
                        <button
                            key={s.id}
                            type="button"
                            onClick={() => openMetric(s.id, data.agg === 'day' ? stats.last?.t : null)}
                            className="group flex min-h-[44px] min-w-0 flex-col items-start rounded-2xl border border-white/[0.06] bg-white/[0.03] px-3.5 py-2.5 text-left transition-colors hover:border-white/[0.14] hover:bg-white/[0.06] focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70"
                            aria-label={`${s.label}: latest ${fmt(stats.last?.v)}. Open details`}
                        >
                            <span className="flex w-full items-center gap-2 text-[12px] font-medium text-glow-muted">
                                <span className="h-2 w-2 shrink-0 rounded-full" style={{ background: color, boxShadow: `0 0 8px ${color}` }} />
                                <span className="truncate">{s.label}</span>
                                <ArrowRight className="ml-auto h-3.5 w-3.5 shrink-0 opacity-0 transition-opacity group-hover:opacity-100" aria-hidden="true" />
                            </span>
                            <span className="mt-1 flex w-full flex-wrap items-baseline gap-x-2">
                                <span className="text-[22px] font-semibold leading-tight tracking-[-0.02em] text-white tabular-nums">
                                    {fmt(stats.last?.v)}
                                </span>
                                <span className="text-[12px] text-glow-muted">
                                    {stats.last ? `latest · ${shortDate(stats.last.t)}` : ''}
                                </span>
                            </span>
                            <span className="mt-0.5 text-[12px] text-glow-muted tabular-nums">
                                avg {fmt(stats.mean)} · {fmt(stats.min?.v)}–{fmt(stats.max?.v)}
                            </span>
                            {list.length > 2 && (
                                <Sparkline points={s.points} color={color} height={34} className="mt-2" ariaLabel={`${s.label} trend`} />
                            )}
                        </button>
                    );
                })}
            </div>
            {chartSeries.length > 0 && (
                <div>
                    <TimeSeriesChart
                        series={chartSeries}
                        height={compact ? 130 : 160}
                        xType="day"
                        zoomable={false}
                        showLegend={false}
                        showPoints={chartSeries[0].points.length <= 12}
                        formatValue={(v, s) => formatMetricValue(v, s.unit ?? '', s.id)}
                        formatTick={(v, axis) => {
                            const s = chartSeries.find(c => (c.axis ?? 'left') === axis) ?? chartSeries[0];
                            if (isClockMetric(s.id)) return formatClock(s.id, v);
                            if (s.unit === 'h') return `${formatNumber(v, 1)}h`;
                            return formatNumber(v, 1);
                        }}
                        ariaLabel={`${chartSeries.map(s => s.label).join(' and ')} chart`}
                    />
                    {per && <p className="mt-1 text-[12px] text-glow-faint">{per}{data.step ? ' (thinned to fit)' : ''}</p>}
                </div>
            )}
            {!chartSeries.length && per && <p className="text-[12px] text-glow-faint">{per}</p>}
        </div>
    );
}

// --- Table ------------------------------------------------------------------------------------

const COLUMN_LABEL: Record<string, string> = {
    label: 'Metric',
    metric: 'Metric',
    value: 'Value',
    baseline: 'Usual',
    low: 'Low',
    high: 'High',
    status: 'vs usual',
    rho: 'ρ',
    n: 'Days',
    strength: 'Strength',
    derived: '',
    tag: 'Tag',
    diff: 'Change',
    pct: '%',
    confidence: 'Confidence',
    a_mean: 'A',
    b_mean: 'B',
    day: 'Day',
    z: 'z',
};

const VALUE_COLUMNS = new Set(['value', 'baseline', 'low', 'high', 'a_mean', 'b_mean']);
const ROW_LIMIT = 6;

function Pill({ children, tone }: { children: ReactNode; tone: 'good' | 'bad' | 'warn' | 'muted' | 'accent' }) {
    const cls = {
        good: 'bg-glow-good/15 text-glow-good border-glow-good/25',
        bad: 'bg-glow-bad/15 text-[#fca5a5] border-glow-bad/25',
        warn: 'bg-glow-warn/15 text-glow-warn border-glow-warn/25',
        muted: 'bg-white/[0.05] text-glow-muted border-white/[0.08]',
        accent: 'bg-glow-accent/15 text-[#c4bbff] border-glow-accent/25',
    }[tone];
    return <span className={cn('inline-flex items-center rounded-full border px-2 py-0.5 text-[12px] font-medium', cls)}>{children}</span>;
}

function TableVisual({ data, step }: { data: TableToolData; step: ToolStep }) {
    const { byLabel, openMetric } = useAdvisorUi();
    const [all, setAll] = useState(false);
    const args = step.args;
    const columns = data.columns;
    // "Change" carries the % underneath, so phones don't need a sixth column.
    const pctCol = columns.includes('diff') ? columns.indexOf('pct') : -1;
    const shown = columns.map((col, index) => ({ col, index })).filter(c => c.index !== pctCol);
    const rows = all ? data.rows : data.rows.slice(0, ROW_LIMIT);
    const labelCol = columns.findIndex(c => c === 'label' || c === 'metric');
    const dayArg = typeof args.day === 'string' && args.day !== 'latest' ? args.day : null;

    const header = (col: string): string => {
        if (col === 'a_mean' && typeof args.a_start === 'string' && typeof args.a_end === 'string') return rangeLabel(args.a_start, args.a_end);
        if (col === 'b_mean' && typeof args.b_start === 'string' && typeof args.b_end === 'string') return rangeLabel(args.b_start, args.b_end);
        return COLUMN_LABEL[col] ?? col.replace(/_/g, ' ');
    };

    const cell = (col: string, value: unknown, row: unknown[]): ReactNode => {
        if (value === null || value === undefined || value === '') return <span className="text-glow-faint">–</span>;
        const metric = labelCol >= 0 ? metricByLabel(byLabel, row[labelCol]) : null;
        const rowDay = (() => {
            const i = columns.indexOf('day');
            return i >= 0 && typeof row[i] === 'string' ? (row[i] as string) : dayArg;
        })();
        if ((col === 'label' || col === 'metric') && typeof value === 'string') {
            if (!metric) return <span className="text-glow-text">{value}</span>;
            return (
                <button
                    type="button"
                    onClick={() => openMetric(metric.id, rowDay)}
                    className="-mx-1 rounded-md px-1 text-left font-medium text-glow-text underline decoration-white/20 underline-offset-[3px] hover:decoration-white/60 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70"
                >
                    {value}
                </button>
            );
        }
        if (col === 'day' && typeof value === 'string') {
            return (
                <button
                    type="button"
                    onClick={() => navigate(`/today/${value}`)}
                    className="-mx-1 rounded-md px-1 text-glow-text underline decoration-white/20 underline-offset-[3px] hover:decoration-white/60 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70"
                >
                    {formatDayLabel(value)}
                </button>
            );
        }
        if (col === 'status') {
            if (value === 'above') return <Pill tone={metric?.higher_is_better === false ? 'warn' : metric?.higher_is_better ? 'good' : 'accent'}>Above</Pill>;
            if (value === 'below') return <Pill tone={metric?.higher_is_better === false ? 'good' : metric?.higher_is_better ? 'warn' : 'accent'}>Below</Pill>;
            if (value === 'normal') return <Pill tone="muted">Usual</Pill>;
            return <Pill tone="muted">{String(value)}</Pill>;
        }
        if (col === 'confidence') {
            return <Pill tone={value === 'high' ? 'good' : value === 'medium' ? 'warn' : 'muted'}>{String(value)}</Pill>;
        }
        if (col === 'derived') return value ? <span className="text-[12px] text-glow-faint">same score</span> : null;
        if (col === 'strength') return <span className="text-glow-muted">{String(value)}</span>;
        if (typeof value !== 'number') return <span>{typeof value === 'boolean' ? (value ? 'yes' : 'no') : String(value)}</span>;
        if (col === 'pct') return formatSigned(value, 1, '%');
        if (col === 'z') return formatSigned(value, 1);
        if (col === 'rho') return formatSigned(value, 2);
        if (col === 'diff') {
            let text = formatSigned(value, 2);
            if (metric?.unit === 'h') text = `${value > 0 ? '+' : value < 0 ? '−' : ''}${formatHours(Math.abs(value))}`;
            // A change in a percentage is in points; its relative % would only confuse.
            else if (metric?.unit === '%') text = `${formatSigned(value, 1)} pts`;
            else if (metric && !isClockMetric(metric.id)) text = `${formatSigned(value, 1)}${metric.unit ? ` ${metric.unit}` : ''}`;
            const pct = pctCol >= 0 && typeof row[pctCol] === 'number' && metric?.unit !== '%' ? (row[pctCol] as number) : null;
            // Colour only changes that matter (3%+), by whether up is good for this metric.
            const better = metric?.higher_is_better;
            const matters = value !== 0 && (pct === null || Math.abs(pct) >= 3);
            const tone = better === null || better === undefined || !matters
                ? 'text-glow-text'
                : (value > 0) === better ? 'text-glow-good' : 'text-[#fca5a5]';
            return (
                <span className={cn('font-semibold', tone)}>
                    {text}
                    {pct !== null && <span className="block text-[11px] font-normal text-glow-muted">{formatSigned(pct, 1, '%')}</span>}
                </span>
            );
        }
        if (VALUE_COLUMNS.has(col) && metric) return formatMetricValue(value, metric.unit, metric.id);
        return formatNumber(value, 2);
    };

    const numeric = (col: string) => !['label', 'metric', 'tag', 'day', 'status', 'confidence', 'strength', 'derived'].includes(col);

    return (
        <div>
            <div className="-mx-1 overflow-x-auto px-1">
                <table className="w-full border-collapse text-[13px] tabular-nums">
                    <thead>
                        <tr>
                            {shown.map(({ col }) => (
                                <th
                                    key={col}
                                    scope="col"
                                    className={cn(
                                        'whitespace-nowrap border-b border-white/[0.08] px-2 pb-1.5 text-[11px] font-semibold uppercase tracking-[0.05em] text-glow-muted first:pl-0',
                                        numeric(col) ? 'text-right' : 'text-left',
                                    )}
                                >
                                    {header(col)}
                                </th>
                            ))}
                        </tr>
                    </thead>
                    <tbody>
                        {rows.map((row, r) => (
                            <tr key={r} className="border-b border-white/[0.04] last:border-0">
                                {shown.map(({ col, index: c }) => (
                                    <td
                                        key={col}
                                        className={cn(
                                            'px-2 py-1.5 align-middle first:pl-0',
                                            numeric(col) ? 'whitespace-nowrap text-right text-glow-text' : 'min-w-[7rem]',
                                        )}
                                    >
                                        {cell(col, row[c], row)}
                                    </td>
                                ))}
                            </tr>
                        ))}
                    </tbody>
                </table>
            </div>
            {data.rows.length > ROW_LIMIT && (
                <button
                    type="button"
                    onClick={() => setAll(v => !v)}
                    className="mt-1 inline-flex min-h-[44px] items-center gap-1 text-[13px] font-medium text-[#b9b0ff] hover:text-white"
                    aria-expanded={all}
                >
                    {all ? 'Show fewer' : `Show all ${data.rows.length} rows`}
                    <ChevronDown className={cn('h-4 w-4 transition-transform', all && 'rotate-180')} aria-hidden="true" />
                </button>
            )}
        </div>
    );
}

// --- Day / night / summary --------------------------------------------------------------------


function DayVisual({ data }: { data: DayToolData }) {
    const { openMetric } = useAdvisorUi();
    const kinds = (['sleep', 'readiness', 'activity'] as const).filter(k => k in data.scores);
    return (
        <div>
            <div className="flex items-center justify-between gap-3">
                <p className="text-[13px] font-medium text-glow-muted">{data.day ? formatDayLabel(data.day, { long: true }) : 'Latest day'}</p>
                {data.day && <LinkOut onClick={() => navigate(`/today/${data.day}`)}>Open day</LinkOut>}
            </div>
            <div className="mt-2 flex flex-wrap justify-around gap-2">
                {kinds.map(kind => {
                    // Oura's score wins; our own stands in, marked "own", only where Oura's is missing.
                    const oura = data.scores[kind] ?? null;
                    const own = kind !== 'activity' && oura == null ? data.own_scores?.[kind] ?? null : null;
                    return own != null && kind !== 'activity' ? (
                        <ScoreRing
                            key={kind}
                            kind={kind}
                            size="sm"
                            value={own}
                            own
                            label={ownCaption(kind)}
                            onClick={() => openMetric(OWN_SCORE_IDS[kind], data.day)}
                        />
                    ) : (
                        <ScoreRing
                            key={kind}
                            kind={kind}
                            size="sm"
                            value={oura}
                            label={kind === 'sleep' ? 'Sleep' : kind === 'readiness' ? 'Readiness' : 'Activity'}
                            onClick={() => openMetric(SCORE_IDS[kind], data.day)}
                        />
                    );
                })}
            </div>
        </div>
    );
}

const STAGES: Stage[] = ['deep', 'rem', 'light', 'awake'];

function NightVisual({ data }: { data: NightToolData }) {
    const segments = data.stages
        .filter(s => Array.isArray(s) && typeof s[0] === 'string' && STAGES.includes(s[1] as Stage))
        .map(([start, stage, minutes]) => ({ start, stage: stage as Stage, minutes: typeof minutes === 'number' && minutes > 0 ? minutes : 5 }));
    const total = segments.reduce((sum, s) => sum + s.minutes, 0);
    if (!segments.length || total <= 0) return <p className="text-sm text-glow-muted">No sleep stages for this night.</p>;
    const totals = Object.fromEntries(STAGES.map(st => [st, segments.filter(s => s.stage === st).reduce((a, s) => a + s.minutes, 0)])) as Record<Stage, number>;
    const last = segments[segments.length - 1];
    const [h, m] = last.start.split(':').map(Number);
    const endMinutes = (h * 60 + m + last.minutes) % (24 * 60);
    const end = `${String(Math.floor(endMinutes / 60)).padStart(2, '0')}:${String(endMinutes % 60).padStart(2, '0')}`;

    return (
        <div>
            <div className="flex items-center justify-between gap-3">
                <p className="text-[13px] font-medium text-glow-muted">
                    {segments[0].start} → {end}
                    {data.day ? ` · ${formatDayLabel(data.day)}` : ''}
                </p>
                {data.day && <LinkOut onClick={() => navigate(`/sleep/${data.day}`)}>Open night</LinkOut>}
            </div>
            <div className="mt-2 flex h-7 w-full overflow-hidden rounded-lg bg-white/[0.04]" role="img" aria-label="Sleep stages through the night">
                {segments.map((s, i) => (
                    <span
                        key={i}
                        className="h-full"
                        style={{
                            width: `${(s.minutes / total) * 100}%`,
                            background: STAGE_COLOR[s.stage],
                            opacity: s.stage === 'awake' ? 0.85 : 1,
                            transform: `scaleY(${s.stage === 'deep' ? 1 : s.stage === 'light' ? 0.78 : s.stage === 'rem' ? 0.62 : 0.45})`,
                            transformOrigin: 'bottom',
                        }}
                        title={`${s.start} · ${STAGE_LABEL[s.stage]} · ${s.minutes} min`}
                    />
                ))}
            </div>
            <ul className="mt-2.5 grid grid-cols-2 gap-x-4 gap-y-1 text-[13px] sm:grid-cols-4">
                {STAGES.map(st => (
                    <li key={st} className="flex items-center gap-2">
                        <span className="h-2 w-2 rounded-full" style={{ background: STAGE_COLOR[st] }} aria-hidden="true" />
                        <span className="text-glow-muted">{STAGE_LABEL[st]}</span>
                        <span className="ml-auto font-semibold text-white tabular-nums sm:ml-0">{st === 'awake' ? `${totals[st]} min` : formatHours(totals[st] / 60)}</span>
                    </li>
                ))}
            </ul>
        </div>
    );
}

function SummaryVisual({ data }: { data: SummaryToolData }) {
    const [all, setAll] = useState(false);
    const sentences = all ? data.sentences : data.sentences.slice(0, 3);
    return (
        <div>
            {data.headline && <p className="text-[15px] font-semibold text-white">{data.headline}</p>}
            <ul className="mt-1.5 space-y-1 text-[14px] text-glow-text">
                {sentences.map((s, i) => (
                    <li key={i} className="flex gap-2">
                        <span className="mt-[9px] h-1 w-1 shrink-0 rounded-full bg-glow-accent" aria-hidden="true" />
                        <span>{s}</span>
                    </li>
                ))}
            </ul>
            <div className="mt-1 flex flex-wrap items-center justify-between gap-x-4">
                {data.sentences.length > 3 ? (
                    <button
                        type="button"
                        onClick={() => setAll(v => !v)}
                        className="inline-flex min-h-[44px] items-center gap-1 text-[13px] font-medium text-[#b9b0ff] hover:text-white"
                        aria-expanded={all}
                    >
                        {all ? 'Show less' : `Show all ${data.sentences.length}`}
                    </button>
                ) : <span />}
                <LinkOut onClick={() => navigate('/insights')}>Open Insights</LinkOut>
            </div>
        </div>
    );
}

// --- Entry points -----------------------------------------------------------------------------

/** A result's mini visual. A visual that fails to render leaves a note instead of breaking the chat. */
export function ToolVisual(props: { step: ToolStep; data: ToolData; compact?: boolean }) {
    return (
        <ErrorBoundary fallback={<p className="text-sm text-glow-muted">This result can't be shown.</p>}>
            <ToolVisualInner {...props} />
        </ErrorBoundary>
    );
}

function ToolVisualInner({ step, data, compact = false }: { step: ToolStep; data: ToolData; compact?: boolean }) {
    switch (data.kind) {
        case 'series':
            return <SeriesVisual data={data} compact={compact} />;
        case 'table':
            return data.rows.length ? <TableVisual data={data} step={step} /> : <p className="text-sm text-glow-muted">Nothing found.</p>;
        case 'day':
            return <DayVisual data={data} />;
        case 'night':
            return <NightVisual data={data} />;
        case 'summary':
            return <SummaryVisual data={data} />;
        default:
            return null;
    }
}
