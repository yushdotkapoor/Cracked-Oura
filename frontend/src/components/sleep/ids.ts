/** Metric ids shown on the Sleep page. */
import type { NightSession } from '@/lib/data-api';

type Summary = NightSession['summary'];

/** Tile metric id -> its value (display units) from the session summary. */
export const SLEEP_TILES: { id: string; value: (s: Summary) => number | null }[] = [
    { id: 'night.total_sleep', value: s => (s.total_sleep_s == null ? null : s.total_sleep_s / 3600) },
    { id: 'night.deep_sleep', value: s => (s.deep_s == null ? null : s.deep_s / 3600) },
    { id: 'night.rem_sleep', value: s => (s.rem_s == null ? null : s.rem_s / 3600) },
    { id: 'night.light_sleep', value: s => (s.light_s == null ? null : s.light_s / 3600) },
    { id: 'night.awake_time', value: s => (s.awake_s == null ? null : s.awake_s / 60) },
    { id: 'night.efficiency', value: s => s.efficiency },
    { id: 'night.latency', value: s => (s.latency_s == null ? null : s.latency_s / 60) },
    { id: 'night.lowest_heart_rate', value: s => s.lowest_heart_rate },
    { id: 'night.average_hrv', value: s => s.average_hrv },
    { id: 'night.average_breath', value: s => s.average_breath },
];

export const SLEEP_BASELINE_IDS = ['night.bedtime', 'night.wake_time', 'sleep.score', ...SLEEP_TILES.map(t => t.id)];
