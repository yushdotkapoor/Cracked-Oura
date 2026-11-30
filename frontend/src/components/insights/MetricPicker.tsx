import { useMemo, useState } from 'react';
import { Check, Search } from 'lucide-react';
import { Sheet } from '@/components/glow';
import { Button } from '@/components/ui/button';
import type { MetricCategory, MetricInfo } from '@/lib/data-api';
import { cn } from '@/lib/utils';
import { CATEGORY_LABEL, metricColor } from './format';

export interface MetricPickerProps {
    open: boolean;
    onOpenChange: (open: boolean) => void;
    metrics: MetricInfo[];
    categories?: MetricCategory[];
    title: string;
    description?: string;
    /** Single choice: picks and closes. */
    value?: string;
    onSelect?: (id: string) => void;
    /** Multiple choice: toggles, "Done" closes. */
    selected?: string[];
    onToggle?: (id: string) => void;
    /** Ids not offered (e.g. the target itself). */
    exclude?: string[];
    maxSelected?: number;
}

/** Searchable metric list grouped by category, in a Sheet. */
export function MetricPicker({
    open,
    onOpenChange,
    metrics,
    categories,
    title,
    description,
    value,
    onSelect,
    selected,
    onToggle,
    exclude,
    maxSelected,
}: MetricPickerProps) {
    const [query, setQuery] = useState('');
    const multi = Boolean(onToggle);
    const selectedSet = useMemo(() => new Set(selected ?? []), [selected]);

    const groups = useMemo(() => {
        const q = query.trim().toLowerCase();
        const skip = new Set(exclude ?? []);
        const order = categories?.length ? categories : (['sleep', 'readiness', 'activity', 'night', 'body', 'stress'] as MetricCategory[]);
        return order
            .map(cat => ({
                cat,
                items: metrics.filter(
                    m =>
                        m.category === cat &&
                        !skip.has(m.id) &&
                        (!q || m.label.toLowerCase().includes(q) || m.id.toLowerCase().includes(q) || (m.description ?? '').toLowerCase().includes(q)),
                ),
            }))
            .filter(g => g.items.length > 0);
    }, [metrics, categories, query, exclude]);

    const atLimit = maxSelected !== undefined && selectedSet.size >= maxSelected;

    return (
        <Sheet
            open={open}
            onOpenChange={next => {
                if (!next) setQuery('');
                onOpenChange(next);
            }}
            title={title}
            description={description}
            footer={
                multi ? (
                    <Button className="h-11 w-full" onClick={() => onOpenChange(false)}>
                        Done{selectedSet.size ? ` · ${selectedSet.size} selected` : ''}
                    </Button>
                ) : undefined
            }
        >
            <label className="relative mb-4 block">
                <span className="sr-only">Search metrics</span>
                <Search className="pointer-events-none absolute left-3.5 top-1/2 h-4 w-4 -translate-y-1/2 text-glow-faint" aria-hidden="true" />
                <input
                    type="search"
                    value={query}
                    onChange={e => setQuery(e.target.value)}
                    placeholder="Search metrics"
                    className="h-11 w-full rounded-full border border-white/[0.1] bg-white/[0.05] pl-10 pr-4 text-[16px] text-glow-text placeholder:text-glow-faint focus:border-glow-accent/50 focus:outline-none focus:ring-2 focus:ring-glow-accent/40 md:text-sm"
                    autoComplete="off"
                />
            </label>

            {groups.length === 0 && <p className="py-8 text-center text-sm text-glow-muted">No metric matches “{query}”.</p>}

            <div className="space-y-5">
                {groups.map(group => (
                    <section key={group.cat} aria-label={CATEGORY_LABEL[group.cat]}>
                        <h3 className="eyebrow mb-1.5 px-1">{CATEGORY_LABEL[group.cat]}</h3>
                        <ul className="space-y-0.5">
                            {group.items.map(m => {
                                const active = multi ? selectedSet.has(m.id) : m.id === value;
                                const disabled = multi && !active && atLimit;
                                return (
                                    <li key={m.id}>
                                        <button
                                            type="button"
                                            disabled={disabled}
                                            aria-pressed={multi ? active : undefined}
                                            aria-current={!multi && active ? 'true' : undefined}
                                            onClick={() => {
                                                if (multi) onToggle?.(m.id);
                                                else {
                                                    onSelect?.(m.id);
                                                    setQuery('');
                                                    onOpenChange(false);
                                                }
                                            }}
                                            className={cn(
                                                'flex min-h-11 w-full items-center gap-3 rounded-xl px-3 py-2 text-left transition-colors focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70 disabled:opacity-40',
                                                active ? 'bg-white/[0.09]' : 'hover:bg-white/[0.05]',
                                            )}
                                        >
                                            <span
                                                aria-hidden="true"
                                                className="h-2 w-2 shrink-0 rounded-full"
                                                style={{ background: metricColor(m.id, m.category), boxShadow: active ? `0 0 8px ${metricColor(m.id, m.category)}` : undefined }}
                                            />
                                            <span className="min-w-0 flex-1">
                                                <span className="block truncate text-[15px] text-glow-text">{m.label}</span>
                                                {m.unit && <span className="block text-xs text-glow-faint">{m.unit}</span>}
                                            </span>
                                            {active && <Check className="h-4 w-4 shrink-0 text-glow-accent" aria-hidden="true" />}
                                        </button>
                                    </li>
                                );
                            })}
                        </ul>
                    </section>
                ))}
            </div>
        </Sheet>
    );
}
