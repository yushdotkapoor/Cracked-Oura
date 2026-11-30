/** Plain-English text for the Today page. */
import { SCORE_LABEL, type ScoreKind } from '@/components/glow';
import type { VsUsual } from '@/components/drilldown/describe';

function joinNames(names: string[]): string {
    if (names.length <= 1) return names[0] ?? '';
    return `${names.slice(0, -1).join(', ')} and ${names[names.length - 1]}`;
}

/** "Sleep and readiness are above your usual; activity is in its usual range." */
export function heroSentence(items: { kind: ScoreKind; score: number | null; where: VsUsual }[]): string {
    const scored = items.filter(i => i.score != null);
    if (!scored.length) return 'No scores for this day yet. They appear after your ring syncs.';
    const groups: Record<'up' | 'down' | 'in', string[]> = { up: [], down: [], in: [] };
    for (const i of scored) {
        const name = SCORE_LABEL[i.kind].toLowerCase();
        if (i.where === 'well-above' || i.where === 'above') groups.up.push(name);
        else if (i.where === 'well-below' || i.where === 'below') groups.down.push(name);
        else if (i.where === 'within') groups.in.push(name);
    }
    const verb = (n: string[]) => (n.length > 1 ? 'are' : 'is');
    const clauses: string[] = [];
    if (groups.up.length) clauses.push(`${joinNames(groups.up)} ${verb(groups.up)} above your usual`);
    if (groups.down.length) clauses.push(`${joinNames(groups.down)} ${verb(groups.down)} below your usual`);
    if (groups.in.length) {
        const pron = groups.in.length > 1 ? 'their' : 'its';
        clauses.push(`${joinNames(groups.in)} ${verb(groups.in)} in ${pron} usual range`);
    }
    if (!clauses.length) return 'Your usual ranges appear after a week of data.';
    const text = clauses.join('; ');
    return `${text.charAt(0).toUpperCase()}${text.slice(1)}.`;
}
