/**
 * How the night split into stages: a glowing proportion bar and a row per stage vs your usual.
 * A night without stages (such as one recorded by the ring alone) shows the totals it has instead.
 */
import { ChevronRight } from 'lucide-react';
import { motion } from 'motion/react';
import { STAGE_COLOR, STAGE_LABEL, type Stage } from '@/components/charts';
import { formatSeconds } from '@/components/drilldown/format';
import type { NightSession } from '@/lib/data-api';
import type { BaselineMetric } from '@/lib/insights-api';

const ROWS: { stage: Stage; key: 'deep_s' | 'rem_s' | 'light_s' | 'awake_s'; id: string; toSeconds: number }[] = [
    { stage: 'deep', key: 'deep_s', id: 'night.deep_sleep', toSeconds: 3600 },
    { stage: 'rem', key: 'rem_s', id: 'night.rem_sleep', toSeconds: 3600 },
    { stage: 'light', key: 'light_s', id: 'night.light_sleep', toSeconds: 3600 },
    { stage: 'awake', key: 'awake_s', id: 'night.awake_time', toSeconds: 60 },
];

/** What a night without stages still has. */
const TOTALS: { label: string; key: 'total_sleep_s' | 'awake_s' | 'time_in_bed_s'; id: string; toSeconds: number }[] = [
    { label: 'Total sleep', key: 'total_sleep_s', id: 'night.total_sleep', toSeconds: 3600 },
    { label: 'Awake', key: 'awake_s', id: 'night.awake_time', toSeconds: 60 },
    { label: 'Time in bed', key: 'time_in_bed_s', id: 'night.time_in_bed', toSeconds: 3600 },
];

export function StageBreakdown({ session, baselines, showUsual, onOpen }: {
    session: NightSession;
    baselines: BaselineMetric[] | undefined;
    /** Only the main night is compared with your usual. */
    showUsual: boolean;
    onOpen: (id: string) => void;
}) {
    const s = session.summary;
    if (s.deep_s == null && s.rem_s == null && s.light_s == null) {
        return <NoStages summary={s} baselines={baselines} showUsual={showUsual} onOpen={onOpen} />;
    }
    const values = ROWS.map(r => s[r.key] ?? 0);
    const inBed = values.reduce((a, b) => a + b, 0);
    const asleep = (s.deep_s ?? 0) + (s.rem_s ?? 0) + (s.light_s ?? 0);
    if (inBed <= 0) return <p className="text-sm text-glow-muted">No stage totals for this session.</p>;

    return (
        <div>
            <div className="flex h-3 gap-[3px] overflow-hidden rounded-full" role="img" aria-label={ROWS.map((r, i) => `${STAGE_LABEL[r.stage]} ${Math.round((values[i] / inBed) * 100)}%`).join(', ')}>
                {ROWS.map((r, i) =>
                    values[i] > 0 ? (
                        <motion.span
                            key={r.stage}
                            className="h-full rounded-full"
                            style={{ background: STAGE_COLOR[r.stage], boxShadow: `0 0 12px ${STAGE_COLOR[r.stage]}` }}
                            initial={{ flexGrow: 0.0001 }}
                            animate={{ flexGrow: values[i] }}
                            transition={{ duration: 0.9, ease: [0.22, 1, 0.36, 1], delay: 0.05 * i }}
                        />
                    ) : null,
                )}
            </div>
            <ul className="mt-3 -mx-2">
                {ROWS.map((r, i) => {
                    const b = baselines?.find(m => m.id === r.id);
                    const usual = showUsual && b?.baseline != null ? formatSeconds(b.baseline * r.toSeconds) : null;
                    const share = r.stage === 'awake' ? values[i] / inBed : asleep > 0 ? values[i] / asleep : 0;
                    return (
                        <li key={r.stage}>
                            <button
                                type="button"
                                onClick={() => onOpen(r.id)}
                                className="flex min-h-11 w-full items-center gap-3 rounded-2xl px-2 py-1.5 text-left transition-colors hover:bg-white/[0.04] focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70"
                            >
                                <span aria-hidden="true" className="h-2.5 w-2.5 shrink-0 rounded-full" style={{ background: STAGE_COLOR[r.stage], boxShadow: `0 0 10px ${STAGE_COLOR[r.stage]}` }} />
                                <span className="min-w-0 flex-1">
                                    <span className="block text-[15px] text-glow-text">{STAGE_LABEL[r.stage]}</span>
                                    <span className="block text-xs text-glow-faint">
                                        {Math.round(share * 100)}% of {r.stage === 'awake' ? 'time in bed' : 'sleep'}
                                        {usual && ` · usual ${usual}`}
                                    </span>
                                </span>
                                <span className="text-[15px] font-semibold tabular-nums text-glow-text">{formatSeconds(values[i])}</span>
                                <ChevronRight className="h-4 w-4 shrink-0 text-glow-faint" aria-hidden="true" />
                            </button>
                        </li>
                    );
                })}
            </ul>
        </div>
    );
}

/** Deep, REM and light are all missing: say so, and list the totals that exist (no bar, no shares). */
function NoStages({ summary, baselines, showUsual, onOpen }: {
    summary: NightSession['summary'];
    baselines: BaselineMetric[] | undefined;
    showUsual: boolean;
    onOpen: (id: string) => void;
}) {
    const rows = TOTALS.flatMap(r => {
        const v = summary[r.key];
        return v == null ? [] : [{ ...r, v }];
    });
    return (
        <div>
            <p className="text-sm text-glow-muted">Stages are not available for this night.</p>
            {rows.length > 0 && (
                <ul className="mt-3 -mx-2">
                    {rows.map(r => {
                        const b = baselines?.find(m => m.id === r.id);
                        const usual = showUsual && b?.baseline != null ? formatSeconds(b.baseline * r.toSeconds) : null;
                        return (
                            <li key={r.key}>
                                <button
                                    type="button"
                                    onClick={() => onOpen(r.id)}
                                    className="flex min-h-11 w-full items-center gap-3 rounded-2xl px-2 py-1.5 text-left transition-colors hover:bg-white/[0.04] focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70"
                                >
                                    <span className="min-w-0 flex-1">
                                        <span className="block text-[15px] text-glow-text">{r.label}</span>
                                        {usual && <span className="block text-xs text-glow-faint">Usual {usual}</span>}
                                    </span>
                                    <span className="text-[15px] font-semibold tabular-nums text-glow-text">{formatSeconds(r.v)}</span>
                                    <ChevronRight className="h-4 w-4 shrink-0 text-glow-faint" aria-hidden="true" />
                                </button>
                            </li>
                        );
                    })}
                </ul>
            )}
        </div>
    );
}
