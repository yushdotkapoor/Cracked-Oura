/** Colour families of the Night glow palette, as CSS colour strings (`var(--g-…)`). */
export type GlowTone = 'sleep' | 'readiness' | 'activity' | 'hrv' | 'hr' | 'none';
export type ScoreKind = 'sleep' | 'readiness' | 'activity';

export const TONE_COLOR: Record<Exclude<GlowTone, 'none'>, string> = {
    sleep: 'var(--g-sleep)',
    readiness: 'var(--g-readiness)',
    activity: 'var(--g-activity)',
    hrv: 'var(--g-hrv)',
    hr: 'var(--g-hr)',
};

/** Gradient stops (start, end) of each score ring. */
export const SCORE_GRADIENT: Record<ScoreKind, [string, string]> = {
    sleep: ['var(--g-sleep)', 'var(--g-sleep-2)'],
    readiness: ['var(--g-readiness)', 'var(--g-readiness-2)'],
    activity: ['var(--g-activity)', 'var(--g-activity-2)'],
};

export const SCORE_LABEL: Record<ScoreKind, string> = {
    sleep: 'Sleep',
    readiness: 'Readiness',
    activity: 'Activity',
};

/** `color` at `percent` opacity (works with `var(--g-…)` values). */
export function withAlpha(color: string, percent: number): string {
    return `color-mix(in srgb, ${color} ${percent}%, transparent)`;
}
