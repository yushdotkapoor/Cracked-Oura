/**
 * "Linked to": the strongest reliable (FDR-significant, not same-score-family) correlations of a
 * metric, same day and next day, in plain English. Tapping one drills into that metric.
 */
import { ChevronRight } from 'lucide-react';
import { Skeleton } from '@/components/glow';
import type { MetricInfo } from '@/lib/data-api';
import { insightsApi, type CorrelationResult } from '@/lib/insights-api';
import { cn } from '@/lib/utils';
import { fallbackInfo } from './catalog';
import { formatNumber } from './format';
import { linkSentence } from './describe';
import { accentFor, cleanLabel } from './metrics';
import { useQuery } from './query';
import { InlineError, SectionHeading } from './ui';

interface Link {
    r: CorrelationResult;
    lag: 0 | 1;
    info: MetricInfo;
    sentence: string;
}

const MAX_LINKS = 3;

const STRENGTH_TONE: Record<string, string> = {
    strong: 'border-glow-accent/40 bg-glow-accent/[0.14] text-glow-text',
    moderate: 'border-white/[0.12] bg-white/[0.07] text-glow-text',
    weak: 'border-white/[0.08] bg-white/[0.04] text-glow-muted',
};

export function LinkedMetrics({ info, byId, onDrill }: {
    info: MetricInfo;
    byId: Map<string, MetricInfo> | undefined;
    onDrill: (id: string) => void;
}) {
    const id = info.id;
    const same = useQuery(`corr:${id}:0`, signal => insightsApi.correlations(id, { lag: 0 }, signal));
    const next = useQuery(`corr:${id}:1`, signal => insightsApi.correlations(id, { lag: 1 }, signal));

    const pending = same.pending || next.pending;
    const error = (!same.data && same.error) || (!next.data && next.error);

    const links: Link[] = [];
    if (!pending) {
        const best = new Map<string, Link>();
        const add = (results: CorrelationResult[] | undefined, lag: 0 | 1) => {
            for (const r of results ?? []) {
                if (r.derived || !r.significant || r.id === id) continue;
                const prev = best.get(r.id);
                if (prev && Math.abs(prev.r.rho) >= Math.abs(r.rho)) continue;
                const other = byId?.get(r.id) ?? fallbackInfo(r.id, r.label);
                best.set(r.id, { r, lag, info: other, sentence: linkSentence(info, other, r.rho, lag) });
            }
        };
        add(same.data?.results, 0);
        add(next.data?.results, 1);
        links.push(...Array.from(best.values()).sort((a, b) => Math.abs(b.r.rho) - Math.abs(a.r.rho)).slice(0, MAX_LINKS));
    }
    const nDays = same.data?.n_days ?? next.data?.n_days ?? 0;

    return (
        <section aria-labelledby={`linked-${id}`}>
            <SectionHeading id={`linked-${id}`}>Linked to</SectionHeading>
            {error ? (
                <InlineError
                    error={error}
                    what="links"
                    onRetry={() => {
                        if (!same.data) same.reload();
                        if (!next.data) next.reload();
                    }}
                />
            ) : pending ? (
                <div className="space-y-2">
                    <Skeleton className="h-14 w-full rounded-2xl" />
                    <Skeleton className="h-14 w-full rounded-2xl" />
                </div>
            ) : links.length === 0 ? (
                <p className="rounded-2xl border border-white/[0.06] bg-white/[0.03] px-3.5 py-3 text-sm leading-relaxed text-glow-muted">
                    Nothing is clearly linked yet. Links show up here once there's enough data
                    {nDays ? ` (${nDays} days so far)` : ''} to rule out chance.
                </p>
            ) : (
                <ul className="space-y-2">
                    {links.map(link => (
                        <li key={link.r.id}>
                            <button
                                type="button"
                                onClick={() => onDrill(link.r.id)}
                                className="flex min-h-11 w-full items-center gap-3 rounded-2xl border border-white/[0.06] bg-white/[0.03] px-3.5 py-2.5 text-left transition-colors hover:border-white/[0.12] hover:bg-white/[0.06] focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70"
                            >
                                <span
                                    aria-hidden="true"
                                    className="h-2 w-2 shrink-0 rounded-full"
                                    style={{ background: accentFor(link.r.id), boxShadow: `0 0 10px ${accentFor(link.r.id)}` }}
                                />
                                <span className="min-w-0 flex-1">
                                    <span className="block text-[15px] leading-snug text-glow-text">{link.sentence}</span>
                                    <span className="mt-0.5 block text-xs text-glow-faint">
                                        {cleanLabel(link.info.label)} · {link.r.n} days · ρ {formatNumber(link.r.rho, 2)}
                                    </span>
                                </span>
                                <span
                                    className={cn(
                                        'shrink-0 rounded-full border px-2 py-0.5 text-[11px] font-medium capitalize',
                                        STRENGTH_TONE[link.r.strength] ?? STRENGTH_TONE.weak,
                                    )}
                                >
                                    {link.r.strength}
                                </span>
                                <ChevronRight className="h-4 w-4 shrink-0 text-glow-faint" aria-hidden="true" />
                            </button>
                        </li>
                    ))}
                </ul>
            )}
            <p className="mt-2 text-xs leading-relaxed text-glow-faint">
                Patterns in your own data over the last 90 days, not proof that one causes the other.
            </p>
        </section>
    );
}
