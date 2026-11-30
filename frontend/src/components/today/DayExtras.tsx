/** Tags (last evening's and the day's) and workouts. Tags link to the before/after comparison. */
import { Dumbbell } from 'lucide-react';
import { GlassCard } from '@/components/glow';
import { clockFromLocal, formatHM, formatNumber } from '@/components/drilldown/format';
import type { TagRef, Workout } from '@/lib/data-api';
import { TagLink } from './TagLink';

function minutesBetween(a: string | null, b: string | null): number | null {
    if (!a || !b) return null;
    const ms = Date.parse(b) - Date.parse(a);
    return Number.isFinite(ms) && ms > 0 ? ms / 60_000 : null;
}

function titleCase(s: string): string {
    const t = s.replace(/_/g, ' ').trim();
    return t.charAt(0).toUpperCase() + t.slice(1);
}

export function DayExtras({ tags, nightTags, workouts }: { tags: TagRef[]; nightTags: TagRef[]; workouts: Workout[] }) {
    const hasTags = tags.length > 0 || nightTags.length > 0;
    return (
        <GlassCard className="flex h-full flex-col gap-4 p-4 sm:p-5">
            <section aria-labelledby="today-tags">
                <h2 id="today-tags" className="eyebrow mb-2.5">
                    Tags
                </h2>
                {hasTags ? (
                    <div className="space-y-2.5">
                        {nightTags.length > 0 && (
                            <div className="flex flex-wrap items-center gap-2">
                                <span className="text-[13px] text-glow-muted">Last evening:</span>
                                {nightTags.map(t => <TagLink key={t.id} tag={t} />)}
                            </div>
                        )}
                        {tags.length > 0 && (
                            <div className="flex flex-wrap items-center gap-2">
                                <span className="text-[13px] text-glow-muted">Logged this day:</span>
                                {tags.map(t => <TagLink key={t.id} tag={t} />)}
                            </div>
                        )}
                    </div>
                ) : (
                    <p className="text-sm text-glow-muted">
                        No tags. Tag things like alcohol or a late meal in the Oura app to see how they affect your nights.
                    </p>
                )}
            </section>
            <section aria-labelledby="today-workouts" className="border-t border-white/[0.06] pt-4">
                <h2 id="today-workouts" className="eyebrow mb-2.5">
                    Workouts
                </h2>
                {workouts.length ? (
                    <ul className="space-y-2">
                        {workouts.map(w => {
                            const mins = minutesBetween(w.start_time, w.end_time);
                            const details = [
                                w.intensity ? titleCase(w.intensity) : null,
                                mins ? formatHM(mins) : null,
                                w.calories != null ? `${formatNumber(w.calories)} kcal` : null,
                                w.distance ? `${formatNumber(w.distance / 1000, 1)} km` : null,
                            ].filter(Boolean);
                            return (
                                <li key={w.id} className="flex items-center gap-3 rounded-2xl border border-white/[0.06] bg-white/[0.03] px-3 py-2.5">
                                    <span aria-hidden="true" className="flex h-9 w-9 shrink-0 items-center justify-center rounded-xl bg-glow-activity/[0.12] text-glow-activity">
                                        <Dumbbell className="h-4 w-4" />
                                    </span>
                                    <span className="min-w-0 flex-1">
                                        <span className="block truncate text-[15px] font-medium text-glow-text">{titleCase(w.activity ?? 'Workout')}</span>
                                        <span className="block truncate text-xs text-glow-muted">{details.join(' · ')}</span>
                                    </span>
                                    <span className="shrink-0 text-xs tabular-nums text-glow-faint">{clockFromLocal(w.start_time)}</span>
                                </li>
                            );
                        })}
                    </ul>
                ) : (
                    <p className="text-sm text-glow-muted">No workouts recorded.</p>
                )}
            </section>
        </GlassCard>
    );
}
