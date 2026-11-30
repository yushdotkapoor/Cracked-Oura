import type { Stage } from '../types';

export const STAGE_LABEL: Record<Stage, string> = { awake: 'Awake', rem: 'REM', light: 'Light', deep: 'Deep' };

/** Hypnogram colours (Night glow tokens). */
export const STAGE_COLOR: Record<Stage, string> = {
    awake: 'var(--g-stage-awake)',
    rem: 'var(--g-stage-rem)',
    light: 'var(--g-stage-light)',
    deep: 'var(--g-stage-deep)',
};
