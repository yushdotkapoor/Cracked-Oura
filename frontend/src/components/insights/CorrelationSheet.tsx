import { useMemo, useState } from 'react';
import { ArrowRight, Info, Scale } from 'lucide-react';
import { ComparisonBars, ScatterPlot, type ScatterPoint } from '@/components/charts';
import { Sheet, Skeleton, shiftDay } from '@/components/glow';
import type { MetricInfo } from '@/lib/data-api';
import { insightsApi } from '@/lib/insights-api';
import { Link } from '@/lib/router';
import { formatDay, formatNumber, formatP, formatSigned, formatValue, inSentence, isPlural, metaFor, metricColor, moreOf, quantityWord, shortLabel, strengthWord } from './format';
import { useLoad } from './hooks';
import { Badge, Caveat, InlineError, SignificanceBadge } from './ui';

export interface CorrelationSheetProps {
    open: boolean;
    onOpenChange: (open: boolean) => void;
    x: string | null;
    y: string;
    lag: 0 | 1;
    params: { start?: string; end?: string } | null;
    catalog: Map<string, MetricInfo>;
    /** From the list (the detail endpoint doesn't apply the FDR correction itself). */
    significant?: boolean;
}

export function CorrelationSheet({ open, onOpenChange, x, y, lag, params, catalog, significant }: CorrelationSheetProps) {
    const [picked, setPicked] = useState<{ key: string; point: ScatterPoint } | null>(null);
    const key = open && x && params ? `pair|${x}|${y}|${lag}|${params.start ?? ''}|${params.end ?? ''}` : null;
    const loaded = useLoad(key, signal => insightsApi.correlation(x as string, y, { ...(params ?? {}), lag }, signal));

    const d = loaded.data;
    const xm = metaFor(x ?? '', catalog, { label: d?.x_label, unit: d?.x_unit });
    const ym = metaFor(y, catalog, { label: d?.y_label, unit: d?.y_unit });
    const color = metricColor(y, ym.category);

    const points = useMemo<ScatterPoint[]>(() => (d?.points ?? []).map(p => ({ x: p.x, y: p.y, t: p.t })), [d]);
    const bins = (d?.bins ?? [])
        .filter(b => b.y_mean != null)
        .map(b => ({
            label: `${formatValue(b.x_low, xm)} – ${formatValue(b.x_high, xm)}`,
            sublabel: `${b.n} days`,
            value: b.y_mean as number,
            color,
        }));
    const point = picked && picked.key === key ? picked.point : null;

    const sentence = (() => {
        if (!d || d.rho == null) return null;
        const yName = inSentence(ym.label);
        const dir = quantityWord(ym, d.rho >= 0);
        const verb = isPlural(ym) ? 'tend' : 'tends';
        const value = ym.kind === 'duration' || isPlural(ym) ? `you tend to get ${dir} ${yName}` : `your ${yName} ${verb} to be ${dir}`;
        return lag === 1 ? `The day after ${moreOf(xm)}, ${value}.` : `On days with ${moreOf(xm)}, ${value}.`;
    })();

    return (
        <Sheet
            open={open}
            onOpenChange={next => {
                if (!next) setPicked(null);
                onOpenChange(next);
            }}
            title={`${shortLabel(xm.label)} and ${inSentence(ym.label)}`}
            description={lag === 1 ? `${shortLabel(xm.label)} on one day, ${inSentence(ym.label)} the next` : 'Same day'}
        >
            {loaded.error ? (
                <InlineError error={loaded.error} onRetry={loaded.retry} />
            ) : !d ? (
                <div className="space-y-4" role="status" aria-label="Loading">
                    <Skeleton className="h-6 w-5/6" />
                    <Skeleton className="h-[280px] w-full rounded-2xl" />
                    <Skeleton className="h-32 w-full rounded-2xl" />
                </div>
            ) : d.rho == null ? (
                <p className="text-sm text-glow-muted">Not enough days with both metrics in this period to compare them.</p>
            ) : (
                <div className="space-y-6">
                    <div>
                        <p className="text-[17px] font-medium leading-snug text-glow-text">{sentence}</p>
                        <div className="mt-3 flex flex-wrap gap-1.5">
                            <Badge tone={d.strength === 'strong' || d.strength === 'moderate' ? 'accent' : 'faint'}>{strengthWord(d.strength)} link</Badge>
                            {significant !== undefined && <SignificanceBadge significant={significant} derived={d.derived} />}
                            {significant === undefined && d.derived && <SignificanceBadge significant={false} derived />}
                        </div>
                    </div>

                    <div>
                        <ScatterPlot
                            points={points}
                            xLabel={shortLabel(xm.label) + (xm.unit && xm.kind !== 'time_of_day' && xm.unit !== 'h' ? ` (${xm.unit})` : '')}
                            yLabel={shortLabel(ym.label) + (lag === 1 ? ' next day' : '')}
                            color={color}
                            height={280}
                            formatX={v => formatValue(v, xm)}
                            formatY={v => formatValue(v, ym)}
                            onPointSelect={p => setPicked({ key: key ?? '', point: p })}
                            showCoefficient={false}
                        />
                        <div className="mt-2 min-h-11 text-sm" aria-live="polite">
                            {point?.t ? (
                                <div className="flex flex-wrap items-center justify-between gap-2 rounded-2xl border border-white/[0.06] bg-white/[0.03] px-3 py-2">
                                    <span className="text-glow-muted">
                                        <span className="font-medium text-glow-text">{formatDay(point.t)}</span>: {formatValue(point.x, xm)}
                                        {' → '}
                                        {lag === 1 ? 'next day ' : ''}
                                        {formatValue(point.y, ym)}
                                    </span>
                                    <Link
                                        to={`/today/${lag === 1 ? shiftDay(point.t, 1) : point.t}`}
                                        className="inline-flex h-9 items-center gap-1 rounded-full px-2 font-medium text-glow-accent hover:bg-white/[0.06] focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70"
                                    >
                                        Open day <ArrowRight className="h-4 w-4" aria-hidden="true" />
                                    </Link>
                                </div>
                            ) : (
                                <p className="pt-2 text-xs text-glow-faint">Each dot is a day. Tap one to see it. The line is a straight-line fit; ρ below is rank-based (Spearman).</p>
                            )}
                        </div>
                    </div>

                    {bins.length > 1 && (
                        <div>
                            <p className="eyebrow mb-2">
                                Average {inSentence(ym.label)}
                                {lag === 1 ? ' next day' : ''} by {inSentence(xm.label)}
                            </p>
                            <ComparisonBars items={bins} formatValue={v => formatValue(v, ym)} />
                        </div>
                    )}

                    <dl className="grid grid-cols-2 gap-2.5">
                        <Stat label="ρ (Spearman)" value={formatSigned(d.rho, 2)} />
                        <Stat label="95% interval" value={d.ci_low != null && d.ci_high != null ? `${formatSigned(d.ci_low, 2)} to ${formatSigned(d.ci_high, 2)}` : '–'} />
                        <Stat label="Days" value={`${d.n}`} hint={`≈ ${formatNumber(d.n_eff, 0)} independent`} />
                        <Stat label="p" value={formatP(d.p)} />
                    </dl>

                    <div className="space-y-2.5 rounded-2xl border border-white/[0.06] bg-white/[0.03] p-4">
                        <Caveat icon={<Scale />}>
                            <span className="font-medium text-glow-text">Correlation isn't causation.</span> These two move together, but that
                            doesn't show one causes the other: both can follow something else (a busy week, training, illness, the season).
                            {lag === 1 && ' The next-day view shows which came first, which is suggestive, not proof.'}
                        </Caveat>
                        {d.derived && (
                            <Caveat icon={<Info />}>Both are part of the same Oura score, so a link is expected rather than a finding.</Caveat>
                        )}
                        <Caveat icon={<Info />}>
                            Neighbouring days are alike, so these {d.n} days carry about as much information as {formatNumber(d.n_eff, 0)} independent
                            ones; the interval and significance use that smaller number.
                        </Caveat>
                    </div>
                </div>
            )}
        </Sheet>
    );
}

function Stat({ label, value, hint }: { label: string; value: string; hint?: string }) {
    return (
        <div className="rounded-2xl border border-white/[0.06] bg-white/[0.03] px-3 py-2.5">
            <dt className="text-[11px] font-medium uppercase tracking-[0.06em] text-glow-faint">{label}</dt>
            <dd className="mt-1 text-[15px] font-semibold tabular-nums text-glow-text">{value}</dd>
            {hint && <dd className="mt-0.5 text-[11px] text-glow-faint">{hint}</dd>}
        </div>
    );
}
