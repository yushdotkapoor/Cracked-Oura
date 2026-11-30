import { useState } from 'react';
import { Plus, RotateCcw } from 'lucide-react';
import type { MetricInfo, MetricsOverview } from '@/lib/data-api';
import { cn } from '@/lib/utils';
import { KEY_METRICS, MetricPicker, metaFor, metricColor, shortLabel } from '@/components/insights';

const MAX_METRICS = 20;

export interface MetricChipsProps {
    selected: string[];
    onChange: (ids: string[]) => void;
    overview: MetricsOverview | undefined;
    catalog: Map<string, MetricInfo>;
    isDefault: boolean;
}

/** Toggle chips for the key metrics (plus any extra picked from the catalog). */
export function MetricChips({ selected, onChange, overview, catalog, isDefault }: MetricChipsProps) {
    const [pickerOpen, setPickerOpen] = useState(false);
    const set = new Set(selected);
    const extras = selected.filter(id => !(KEY_METRICS as readonly string[]).includes(id));
    const chips = [...KEY_METRICS, ...extras];

    const toggle = (id: string) => {
        if (set.has(id)) {
            if (selected.length > 1) onChange(selected.filter(x => x !== id));
        } else if (selected.length < MAX_METRICS) {
            // Keep the chip order stable: key metrics first, then extras in the order picked.
            onChange(chips.filter(x => set.has(x) || x === id).concat(chips.includes(id) ? [] : [id]));
        }
    };

    return (
        <div>
            <div className="mb-2 flex items-center justify-between gap-3">
                <p className="eyebrow">
                    Metrics · {selected.length}
                </p>
                {!isDefault && (
                    <button
                        type="button"
                        onClick={() => onChange([...KEY_METRICS])}
                        className="inline-flex h-9 items-center gap-1 rounded-full px-2.5 text-xs font-medium text-glow-muted hover:bg-white/[0.06] hover:text-glow-text focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70"
                    >
                        <RotateCcw className="h-3.5 w-3.5" aria-hidden="true" /> Key metrics
                    </button>
                )}
            </div>
            <div className="no-scrollbar -mx-4 flex gap-2 overflow-x-auto px-4 pb-1 md:mx-0 md:flex-wrap md:overflow-visible md:px-0" role="group" aria-label="Metrics to compare">
                {chips.map(id => {
                    const meta = metaFor(id, catalog);
                    const on = set.has(id);
                    const color = metricColor(id, meta.category);
                    return (
                        <button
                            key={id}
                            type="button"
                            aria-pressed={on}
                            onClick={() => toggle(id)}
                            className={cn(
                                'inline-flex h-11 shrink-0 items-center gap-2 whitespace-nowrap rounded-full border px-3.5 text-[13px] font-medium transition-colors focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70',
                                on ? 'border-white/[0.16] bg-white/[0.1] text-glow-text' : 'border-white/[0.07] bg-transparent text-glow-faint hover:text-glow-muted',
                            )}
                        >
                            <span
                                aria-hidden="true"
                                className="h-2 w-2 rounded-full transition-opacity"
                                style={{ background: color, opacity: on ? 1 : 0.35, boxShadow: on ? `0 0 8px ${color}` : undefined }}
                            />
                            {shortLabel(meta.label)}
                        </button>
                    );
                })}
                <button
                    type="button"
                    onClick={() => setPickerOpen(true)}
                    disabled={!overview}
                    className="inline-flex h-11 shrink-0 items-center gap-1.5 whitespace-nowrap rounded-full border border-dashed border-white/[0.16] px-3.5 text-[13px] font-medium text-glow-muted transition-colors hover:text-glow-text focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70"
                >
                    <Plus className="h-4 w-4" aria-hidden="true" /> More metrics
                </button>
            </div>
            {overview && (
                <MetricPicker
                    open={pickerOpen}
                    onOpenChange={setPickerOpen}
                    metrics={overview.metrics}
                    categories={overview.categories}
                    title="Metrics to compare"
                    description={`Pick up to ${MAX_METRICS}`}
                    selected={selected}
                    onToggle={toggle}
                    maxSelected={MAX_METRICS}
                />
            )}
        </div>
    );
}
