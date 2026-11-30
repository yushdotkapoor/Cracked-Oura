/**
 * Key metrics as StatTiles: value, change vs your usual (coloured by `good`) and a 30-day
 * sparkline with the usual-range band. Tap a tile for the drill-down.
 */
import { Sparkline } from '@/components/charts';
import { StatTile, Skeleton } from '@/components/glow';
import { fallbackInfo } from '@/components/drilldown/catalog';
import { diffParts, formatMetric, formatRange } from '@/components/drilldown/format';
import { accentFor, shortLabel } from '@/components/drilldown/metrics';
import type { MetricInfo } from '@/lib/data-api';
import type { BaselineMetric } from '@/lib/insights-api';
import { TODAY_TILES, useSparkline } from './data';

export function MetricTile({ id, info, value, baseline, day, onOpen, valueOverride, showDelta = true, showSparkline = true, label }: {
    id: string;
    info: MetricInfo | undefined;
    value: number | null | undefined;
    baseline: BaselineMetric | null | undefined;
    day: string | null;
    onOpen: (id: string) => void;
    /** Pre-formatted value (e.g. "23:05 → 07:35"). */
    valueOverride?: string;
    showDelta?: boolean;
    showSparkline?: boolean;
    /** Overrides the short metric label. */
    label?: string;
}) {
    const meta = info ?? fallbackInfo(id);
    const color = accentFor(id);
    const { spark } = useSparkline(id, showSparkline ? day : null);
    const name = label ?? shortLabel(id, meta);
    const shown = formatMetric(meta, value ?? null);
    const raw = showDelta && value != null && baseline?.baseline != null ? diffParts(meta, value - baseline.baseline) : null;
    // Rate units ("/min") are long; the tile already shows the unit next to the value.
    const diff = raw && raw.suffix.startsWith('/') ? { ...raw, suffix: '' } : raw;
    const usualRange = baseline?.low != null && baseline.high != null ? formatRange(meta, baseline.low, baseline.high) : null;

    return (
        <StatTile
            label={name}
            value={valueOverride ?? (value == null ? null : shown.value)}
            unit={valueOverride ? undefined : shown.unit || undefined}
            accent={color}
            delta={diff ? { value: diff.value, suffix: diff.suffix, decimals: diff.decimals, good: baseline?.good ?? null, label: 'vs usual' } : null}
            sparkline={
                !showSparkline && !usualRange ? undefined : (
                    <>
                        {usualRange && showDelta && (
                            <div className="mb-1 truncate px-1 text-xs text-glow-faint">
                                Usual <span className="tabular-nums text-glow-muted">{usualRange}</span>
                            </div>
                        )}
                        {!showSparkline ? null : spark ? (
                            <Sparkline
                                points={spark.points}
                                band={spark.band}
                                color={color}
                                height={28}
                                ariaLabel={`${name}, last 30 days`}
                            />
                        ) : (
                            <Skeleton className="h-7 w-full rounded-lg" />
                        )}
                    </>
                )
            }
            onClick={() => onOpen(id)}
            className="h-full p-3.5 sm:p-4"
        />
    );
}

export function KeyMetrics({ day, metrics, baselines, byId, onOpen }: {
    day: string | null;
    metrics: Record<string, number | null> | undefined;
    baselines: BaselineMetric[] | undefined;
    byId: Map<string, MetricInfo> | undefined;
    onOpen: (id: string) => void;
}) {
    return (
        <section aria-labelledby="today-key-metrics">
            <h2 id="today-key-metrics" className="eyebrow mb-3 px-1">
                Key metrics
            </h2>
            <div className="grid grid-cols-2 gap-3 lg:grid-cols-5 lg:gap-4">
                {TODAY_TILES.map(id =>
                    metrics ? (
                        <MetricTile
                            key={id}
                            id={id}
                            info={byId?.get(id)}
                            value={metrics[id]}
                            baseline={baselines?.find(b => b.id === id)}
                            day={day}
                            onOpen={onOpen}
                        />
                    ) : (
                        <Skeleton key={id} className="h-[150px] rounded-card" />
                    ),
                )}
            </div>
        </section>
    );
}
