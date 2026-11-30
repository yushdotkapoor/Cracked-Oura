/** Plain-English wording and small shared constants for the Insights and Compare pages. */
import type { ComparisonItem } from '@/components/charts';
import { BatteryLow, Sparkles, Thermometer } from 'lucide-react';
import { withAlpha } from '@/components/glow';
import type { MetricInfo } from '@/lib/data-api';
import type { Confidence, EventKind, TagEffect, TagImpact } from '@/lib/insights-api';
import { directionWord, formatDiff, formatMagnitude, formatSigned, inSentence, isPlural, metaFor, quantityWord, shortLabel, toneColor } from './format';

const CONFIDENCE_ALPHA: Record<Confidence, number> = { high: 100, medium: 70, low: 32 };

export function isClear(e: TagEffect): boolean {
    return e.confidence !== 'low' && e.diff != null;
}

/** {name: "readiness score", change: "14 pts lower", plural: false} */
export function effectPhrase(e: TagEffect, catalog?: Map<string, MetricInfo>): { name: string; change: string; plural: boolean } | null {
    if (e.diff == null) return null;
    const meta = metaFor(e.id, catalog, { label: e.label, unit: e.unit });
    return { name: inSentence(meta.label), change: `${formatMagnitude(e.diff, meta)} ${directionWord(e.diff, meta)}`, plural: isPlural(meta) };
}

function joinAnd(parts: string[]): string {
    if (parts.length <= 1) return parts.join('');
    return `${parts.slice(0, -1).join(', ')} and ${parts[parts.length - 1]}`;
}

/** One plain-English sentence about a tag's clearest effects. */
export function tagSentence(tag: TagImpact, catalog?: Map<string, MetricInfo>, max = 3): string {
    const clear = tag.effects.filter(isClear);
    if (!clear.length) {
        return `No clear effect of ${tag.label} yet: the differences so far are small or could be chance.`;
    }
    const phrases = clear
        .slice(0, max)
        .map(e => effectPhrase(e, catalog))
        .filter((p): p is { name: string; change: string; plural: boolean } => p !== null)
        .map((p, i) => (i === 0 ? `${p.name} ${p.plural ? 'are' : 'is'} typically ${p.change}` : `${p.name} ${p.change}`));
    return `After ${tag.label}, your ${joinAnd(phrases)}.`;
}

/**
 * Effects as % differences (comparable across units) with the CI as %, for <ComparisonBars zero>.
 * Low-confidence effects are faded; colour follows `good`.
 */
export function effectBarItems(effects: TagEffect[], catalog?: Map<string, MetricInfo>): ComparisonItem[] {
    const items: ComparisonItem[] = [];
    for (const e of effects) {
        if (e.pct == null || !Number.isFinite(e.pct) || e.diff == null) continue;
        const meta = metaFor(e.id, catalog, { label: e.label, unit: e.unit });
        const base = e.without_mean;
        const ciOk = base != null && base > 0 && e.ci_low != null && e.ci_high != null;
        items.push({
            label: shortLabel(meta.label),
            sublabel: formatDiff(e.diff, meta),
            value: e.pct,
            low: ciOk ? ((e.ci_low as number) / (base as number)) * 100 : undefined,
            high: ciOk ? ((e.ci_high as number) / (base as number)) * 100 : undefined,
            color: withAlpha(toneColor(e.good), CONFIDENCE_ALPHA[e.confidence]),
        });
    }
    return items;
}

export function formatPct(v: number): string {
    return `${formatSigned(v, Math.abs(v) < 10 ? 1 : 0)}%`;
}

/** Stable key for a tag (custom tags may have no code). */
export function tagKey(tag: { code: string | null; label: string }): string {
    return tag.code ?? `label:${tag.label}`;
}

export type Lag = 0 | 1;

/** "More steps, higher activity score" / "Higher HRV, higher readiness score the next day". Deliberately no arrow: not causal. */
export function correlationPhrase(
    r: { rho: number; id: string; label: string },
    lag: Lag,
    catalog: Map<string, MetricInfo>,
    target: { id: string; label?: string },
): string {
    const x = metaFor(r.id, catalog, { label: r.label });
    const y = metaFor(target.id, catalog, { label: target.label });
    const first = `${quantityWord(x, true)} ${inSentence(x.label)}`;
    const text = `${first}, ${quantityWord(y, r.rho >= 0)} ${inSentence(y.label)}${lag === 1 ? ' the next day' : ''}`;
    return text.charAt(0).toUpperCase() + text.slice(1);
}

export const EVENT_STYLE: Record<EventKind, { label: string; icon: typeof Sparkles; color: string }> = {
    possible_illness: { label: 'Possible illness', icon: Thermometer, color: 'var(--g-temp)' },
    poor_recovery: { label: 'Poor recovery', icon: BatteryLow, color: 'var(--g-bad)' },
    great_recovery: { label: 'Great recovery', icon: Sparkles, color: 'var(--g-good)' },
};
