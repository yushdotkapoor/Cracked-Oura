/** Suggested questions that fit the person's data (their most-used tag, their latest day). */
import { differenceInCalendarDays, format } from 'date-fns';
import { parseDay } from '@/components/glow';
import type { AdvisorDataContext } from './useAdvisorData';

export type SuggestionIcon = 'tag' | 'trend' | 'compare' | 'readiness' | 'unusual' | 'link';

export interface Suggestion {
    text: string;
    icon: SuggestionIcon;
}

function dayPhrase(day: string): string {
    const date = parseDay(day);
    if (!date) return 'yesterday';
    const diff = differenceInCalendarDays(new Date(), date);
    if (diff === 0) return 'today';
    if (diff === 1) return 'yesterday';
    return `on ${format(date, 'EEEE, MMM d')}`;
}

/** Six questions, the four best first (phones show four). */
export function buildSuggestions(data: AdvisorDataContext | null): Suggestion[] {
    const tag = data?.topTag;
    const tagQuestion = tag
        ? tag.code === 'tag_generic_alcohol'
            ? 'How does alcohol affect my sleep?'
            : `How does ${tag.label.toLowerCase()} affect my sleep?`
        : 'How does alcohol affect my sleep?';

    const latest = data?.latest;
    let readiness = 'Why was my readiness low yesterday?';
    if (latest) {
        const when = dayPhrase(latest.day);
        const score = latest.readiness;
        readiness = score === null
            ? `How was my recovery ${when}?`
            : score < 70
                ? `Why was my readiness low ${when}?`
                : score >= 85
                    ? `What helped my readiness ${when}?`
                    : `What shaped my readiness ${when}?`;
    }

    return [
        { text: tagQuestion, icon: 'tag' },
        { text: 'What was my HRV trend this month?', icon: 'trend' },
        { text: 'Compare this week with last week', icon: 'compare' },
        { text: readiness, icon: 'readiness' },
        { text: 'Were there any unusual days in the last month?', icon: 'unusual' },
        { text: "What's linked to my deep sleep?", icon: 'link' },
    ];
}
