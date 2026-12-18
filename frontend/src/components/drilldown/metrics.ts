/**
 * Presentation metadata for catalog metrics: short labels, accent colours, plain-English
 * explanations and the noun phrases used in "Higher on days with more steps".
 */
import type { DayDetail, MetricInfo, OwnScore } from '@/lib/data-api';
import type { ScoreKind } from '@/components/glow';

export const SCORE_IDS: Record<ScoreKind, string> = {
    sleep: 'sleep.score',
    readiness: 'readiness.score',
    activity: 'activity.score',
};

/** Our own scores' ids (get_day's own_scores); activity has none yet. */
export const OWN_SCORE_IDS = { sleep: 'own.sleep_score', readiness: 'own.readiness_score' } as const;

/** Static: the own ids are kept out of /api/metrics, so the catalog never knows them. */
export const OWN_SCORE_INFO: Record<string, MetricInfo> = {
    [OWN_SCORE_IDS.sleep]: {
        id: OWN_SCORE_IDS.sleep, label: 'Sleep score (own)', unit: '', category: 'sleep', higher_is_better: true,
        decimals: 0, description: '', kind: 'score',
    },
    [OWN_SCORE_IDS.readiness]: {
        id: OWN_SCORE_IDS.readiness, label: 'Readiness score (own)', unit: '', category: 'readiness', higher_is_better: true,
        decimals: 0, description: '', kind: 'score',
    },
};

export const isOwnScore = (id: string) => id in OWN_SCORE_INFO;

/** 'sleep.score' (or 'own.sleep_score') -> 'sleep'; null for anything that isn't a score ring. */
export function scoreKindOf(id: string): ScoreKind | null {
    if (id === SCORE_IDS.sleep || id === OWN_SCORE_IDS.sleep) return 'sleep';
    if (id === SCORE_IDS.readiness || id === OWN_SCORE_IDS.readiness) return 'readiness';
    if (id === SCORE_IDS.activity) return 'activity';
    return null;
}

/** Nights of own history before an own score gets a change-vs-usual chip. */
export const OWN_CHIP_MIN_NIGHTS = 7;

/** Oura's score wins; our own stands in only where Oura's is missing and the server sent one (`own` set then). */
export function shownScore(detail: DayDetail | undefined, kind: ScoreKind): { score: number | null; own: OwnScore | null } {
    const oura = detail?.scores[kind].score ?? null;
    const own = detail?.own_scores?.[kind] ?? null;
    return oura == null && own ? { score: own.score, own } : { score: oura, own: null };
}

/** The score family a contributor belongs to ('sleep.deep_sleep' -> 'sleep'). */
export function contributorFamily(info: Pick<MetricInfo, 'id' | 'kind' | 'description'>): ScoreKind | null {
    if (info.kind !== 'score' || scoreKindOf(info.id)) return null;
    if (!/contributor/i.test(info.description ?? '')) return null;
    const head = info.id.split('.')[0];
    return head === 'sleep' || head === 'readiness' || head === 'activity' ? head : null;
}

/** Catalog labels carry "(contributor)" to tell them apart from the raw metric. */
export function cleanLabel(label: string): string {
    return label.replace(/\s*\(contributor\)\s*$/i, '').trim();
}

const SHORT: Record<string, string> = {
    'night.average_hrv': 'HRV',
    'night.lowest_heart_rate': 'Resting HR',
    'night.average_heart_rate': 'Night HR',
    'night.total_sleep': 'Total sleep',
    'night.deep_sleep': 'Deep sleep',
    'night.rem_sleep': 'REM sleep',
    'night.light_sleep': 'Light sleep',
    'night.awake_time': 'Awake',
    'night.efficiency': 'Efficiency',
    'night.latency': 'Fell asleep in',
    'readiness.temperature_deviation': 'Temperature',
    'night.average_breath': 'Breathing rate',
    'activity.steps': 'Steps',
    'night.bedtime': 'Bedtime',
    'night.wake_time': 'Wake time',
};

/** A compact label for tiles and chart legends. */
export function shortLabel(id: string, info?: Pick<MetricInfo, 'label'>): string {
    return SHORT[id] ?? (info ? cleanLabel(info.label) : id);
}

const ACCENT: Record<string, string> = {
    'sleep.score': 'var(--g-sleep)',
    'readiness.score': 'var(--g-readiness)',
    'activity.score': 'var(--g-activity)',
    'night.average_hrv': 'var(--g-hrv)',
    'night.lowest_heart_rate': 'var(--g-hr)',
    'night.average_heart_rate': 'var(--g-hr)',
    'night.total_sleep': 'var(--g-sleep)',
    'night.deep_sleep': 'var(--g-stage-deep)',
    'night.rem_sleep': 'var(--g-stage-rem)',
    'night.light_sleep': 'var(--g-stage-light)',
    'night.awake_time': 'var(--g-stage-awake)',
    'night.efficiency': 'var(--g-sleep-2)',
    'night.latency': 'var(--g-stage-light)',
    'night.time_in_bed': 'var(--g-sleep-2)',
    'night.bedtime': 'var(--g-sleep)',
    'night.wake_time': 'var(--g-activity)',
    'readiness.temperature_deviation': 'var(--g-temp)',
    'night.average_breath': 'var(--g-breath)',
    'sleep.average_spo2': 'var(--g-spo2)',
    'activity.steps': 'var(--g-steps)',
};

/** The metric's colour (CSS colour string). */
export function accentFor(id: string): string {
    if (ACCENT[id]) return ACCENT[id];
    if (id.includes('hrv')) return 'var(--g-hrv)';
    if (id.includes('heart_rate')) return 'var(--g-hr)';
    if (id.includes('temperature')) return 'var(--g-temp)';
    if (id.startsWith('readiness.') || id.startsWith('stress.')) return 'var(--g-readiness)';
    if (id.startsWith('activity.')) return 'var(--g-activity)';
    return 'var(--g-sleep)';
}

const EXPLAIN: Record<string, string> = {
    'sleep.score':
        "Oura's overall rating of your night: how long, deep and restful your sleep was, and when you slept.",
    'readiness.score':
        'How ready your body looks for the day, from overnight recovery signals (HRV, resting heart rate, temperature) and your recent sleep and activity.',
    'activity.score': 'How well you balanced movement, training and rest today and over the past week.',
    'own.sleep_score':
        "Our own rating of your night, computed by this app from your ring's data: how long, efficient and restful your sleep was, and when you slept. Not Oura's score, and not on Oura's scale.",
    'own.readiness_score':
        "Our own readiness rating, computed by this app from your ring's data: resting heart rate, HRV, temperature and your recent sleep. Not Oura's score, and not on Oura's scale.",
    'night.average_hrv':
        'Heart rate variability while you slept. It varies a lot between people, so compare it with your own usual: higher than usual often goes with being well recovered.',
    'night.lowest_heart_rate':
        "Your lowest heart rate overnight. A rise above your usual can follow alcohol, a late meal, stress, a hard workout or getting sick.",
    'night.average_heart_rate': 'Your average heart rate while asleep.',
    'night.total_sleep': 'Time actually asleep (light + deep + REM), not just time in bed.',
    'night.deep_sleep': 'The most physically restorative stage. Most of it comes in the first half of the night.',
    'night.rem_sleep': 'The dreaming stage. Most of it comes in the second half of the night, so short nights cut it first.',
    'night.light_sleep': 'Usually about half of the night. It links the other stages.',
    'night.awake_time': 'Time awake between first falling asleep and getting up. Some is normal.',
    'night.efficiency': 'The share of your time in bed that you were actually asleep.',
    'night.latency': 'How long it took you to fall asleep after going to bed.',
    'night.time_in_bed': 'From going to bed to getting up.',
    'night.bedtime': 'When you went to bed. A steady bedtime tends to go with steadier sleep.',
    'night.wake_time': 'When you got up.',
    'readiness.temperature_deviation':
        'Skin temperature compared with your long-term normal. Rises can come with illness, alcohol, a warm room or the menstrual cycle.',
    'night.average_breath': 'Breaths per minute while asleep. It is usually very stable, so a change stands out.',
    'activity.steps': 'Steps counted by your ring through the day.',
    'activity.active_calories': 'Calories burned through activity, on top of your resting burn.',
    'stress.resilience_level': 'How well you have been balancing stress and recovery over the past couple of weeks.',
    // Contributors (0-100)
    'sleep.deep_sleep': 'Rates how much deep sleep you got.',
    'sleep.efficiency': 'Rates how much of your time in bed you spent asleep.',
    'sleep.latency': 'Rates how quickly you fell asleep.',
    'sleep.rem_sleep': 'Rates how much REM sleep you got.',
    'sleep.restfulness': 'Rates how undisturbed your sleep was: wake-ups, getting up and restless moments lower it.',
    'sleep.timing': 'Rates when you slept: a sleep midpoint between about midnight and 3 am scores best.',
    'sleep.total_sleep': 'Rates how long you slept.',
    'readiness.activity_balance': 'Compares your activity over the past two weeks with your longer-term level.',
    'readiness.body_temperature': 'Rates how close your overnight temperature was to your normal.',
    'readiness.hrv_balance': 'Compares your recent HRV with your longer-term average.',
    'readiness.previous_day_activity': "Rates yesterday's activity: a very hard or very idle day lowers it.",
    'readiness.previous_night': "Last night's sleep, as it feeds into today's readiness.",
    'readiness.recovery_index': 'How early in the night your heart rate settled to its lowest.',
    'readiness.resting_heart_rate': 'Rates your overnight resting heart rate against your normal.',
    'readiness.sleep_balance': "Compares your recent sleep with what you've needed over time.",
    'activity.meet_daily_targets': 'How often you reached your daily activity goal over the past week.',
    'activity.move_every_hour': 'Whether you avoided long stretches of sitting still during the day.',
    'activity.recovery_time': "Whether you've had enough easy days to recover this week.",
    'activity.stay_active': 'How much of the day you spent moving rather than sitting.',
    'activity.training_frequency': 'How regularly you did harder exercise this week.',
    'activity.training_volume': 'How much exercise you did this week.',
};

/** One or two plain-English sentences about what the metric is. */
export function explain(id: string, info?: Pick<MetricInfo, 'description'>): string {
    return EXPLAIN[id] ?? info?.description ?? '';
}

/** Oura's contributor bands: 85+ optimal, 70-84 good, below 70 pay attention. */
export function contributorBand(value: number | null): { label: string; tone: 'good' | 'ok' | 'attention' | 'none' } {
    if (value == null || !Number.isFinite(value)) return { label: 'No data', tone: 'none' };
    if (value >= 85) return { label: 'Optimal', tone: 'good' };
    if (value >= 70) return { label: 'Good', tone: 'ok' };
    return { label: 'Pay attention', tone: 'attention' };
}

const NOUN: Record<string, string> = {
    'activity.steps': 'more steps',
    'night.total_sleep': 'more sleep',
    'night.deep_sleep': 'more deep sleep',
    'night.rem_sleep': 'more REM sleep',
    'night.light_sleep': 'more light sleep',
    'night.awake_time': 'more time awake at night',
    'night.time_in_bed': 'more time in bed',
    'night.latency': 'taking longer to fall asleep',
    'night.efficiency': 'higher sleep efficiency',
    'night.average_hrv': 'a higher HRV',
    'night.lowest_heart_rate': 'a higher resting heart rate',
    'night.average_heart_rate': 'a higher heart rate overnight',
    'night.average_breath': 'faster breathing overnight',
    'night.restless_periods': 'more restless sleep',
    'night.bedtime': 'a later bedtime',
    'night.wake_time': 'a later wake-up',
    'readiness.temperature_deviation': 'a higher body temperature',
    'activity.active_calories': 'more active calories',
    'activity.total_calories': 'more calories burned',
    'activity.high_activity_time': 'more intense activity',
    'activity.medium_activity_time': 'more moderate activity',
    'activity.low_activity_time': 'more light activity',
    'activity.sedentary_time': 'more time sitting',
    'stress.stress_high': 'more time stressed',
    'stress.recovery_high': 'more time in recovery',
    'stress.resilience_level': 'higher resilience',
    'sleep.average_spo2': 'higher blood oxygen',
    'sleep.breathing_disturbance_index': 'more breathing disturbances',
    'body.vascular_age': 'a higher cardiovascular age',
};

/** "more steps", "a later bedtime", "a higher sleep score". */
export function increasePhrase(info: Pick<MetricInfo, 'id' | 'label' | 'kind'> & Partial<Pick<MetricInfo, 'description'>>): string {
    if (NOUN[info.id]) return NOUN[info.id];
    // "Sleep recovery (resilience)" -> "Sleep recovery".
    const label = cleanLabel(info.label).replace(/\s*\([^)]*\)/g, '').trim();
    const lower = label.charAt(0).toLowerCase() + label.slice(1);
    const name = /^(HRV|REM)/.test(label) ? label : lower;
    if (info.kind === 'time_of_day') return `a later ${name}`;
    if (info.kind === 'duration') return `more ${name}`;
    if (info.kind === 'score' && /contributor/i.test(info.description ?? '') && !/score$/i.test(label)) return `a higher ${name} score`;
    return `a higher ${name}`;
}

/** "Higher", "Later", "Longer" (or the opposite) for the target metric. */
export function directionWord(info: Pick<MetricInfo, 'kind'>, up: boolean): string {
    if (info.kind === 'time_of_day') return up ? 'Later' : 'Earlier';
    if (info.kind === 'duration') return up ? 'Longer' : 'Shorter';
    return up ? 'Higher' : 'Lower';
}

/** Where a day-specific metric is best explored: the Sleep page for night metrics, else Today. */
export function pageFor(id: string): 'sleep' | 'today' {
    return id.startsWith('night.') ? 'sleep' : 'today';
}

/** Tags affect the night that follows: sleep/readiness/night/body/stress use `night_day`, activity `day`. */
export function tagDayFor(id: string): 'night_day' | 'day' {
    return id.startsWith('activity.') ? 'day' : 'night_day';
}
