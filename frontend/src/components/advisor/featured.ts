import type { TableToolData, ToolData } from '@/lib/advisor-api';
import type { AssistantTurn, ToolStep } from '@/hooks/useChat';

const FEATURE_ORDER: ToolData['kind'][] = ['series', 'table', 'night', 'day', 'summary'];

/** The one result worth showing with the answer (a trend first, then a table, a night, a day). */
export function pickFeatured(steps: ToolStep[]): ToolStep | null {
    const usable = steps.filter(s => s.state === 'ok' && s.data && s.name !== 'list_metrics');
    for (const kind of FEATURE_ORDER) {
        const hit = usable.find(s => s.data!.kind === kind && (kind !== 'table' || (s.data as TableToolData).rows.length > 0));
        if (hit) return hit;
    }
    return null;
}

/** Screen-reader-only text for a finished answer (the visible log isn't a live region). */
export function announcementFor(turn: AssistantTurn | undefined): string {
    if (!turn) return '';
    if (turn.state === 'done') return 'The answer is ready.';
    if (turn.state === 'stopped') return 'Stopped.';
    if (turn.state === 'error') return `The answer failed: ${turn.error?.message ?? ''}`;
    return '';
}
