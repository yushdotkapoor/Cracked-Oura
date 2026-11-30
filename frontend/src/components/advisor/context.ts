import { createContext, useContext } from 'react';
import type { MetricInfo } from '@/lib/data-api';

/** Page-level actions and lookups the messages and visuals share. */
export interface AdvisorUi {
    /** Metric labels by id (empty until loaded). */
    labels: ReadonlyMap<string, string>;
    /** Catalog entries by lower-cased label. */
    byLabel: ReadonlyMap<string, MetricInfo>;
    /** Opens the metric drill-down sheet. */
    openMetric: (id: string, day?: string | null) => void;
    /** Opens the model picker. */
    chooseModel: () => void;
}

const EMPTY_MAP = new Map();

export const AdvisorUiContext = createContext<AdvisorUi>({
    labels: EMPTY_MAP,
    byLabel: EMPTY_MAP,
    openMetric: () => undefined,
    chooseModel: () => undefined,
});

export function useAdvisorUi(): AdvisorUi {
    return useContext(AdvisorUiContext);
}

/** Catalog entry for a label as the tools write it ("HRV (night average)"). */
export function metricByLabel(byLabel: ReadonlyMap<string, MetricInfo>, label: unknown): MetricInfo | null {
    return typeof label === 'string' ? byLabel.get(label.toLowerCase()) ?? null : null;
}
