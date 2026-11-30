/** The night's numbers as tiles vs your usual; tap one for the drill-down. */
import { MetricTile } from '@/components/today/KeyMetrics';
import { clockFromLocal } from '@/components/drilldown/format';
import type { MetricInfo, NightSession } from '@/lib/data-api';
import { SLEEP_TILES } from './ids';
import type { BaselineMetric } from '@/lib/insights-api';

export function SleepTiles({ session, day, baselines, byId, isMain, onOpen }: {
    session: NightSession;
    day: string;
    baselines: BaselineMetric[] | undefined;
    byId: Map<string, MetricInfo> | undefined;
    /** Naps aren't compared with your usual night. */
    isMain: boolean;
    onOpen: (id: string) => void;
}) {
    const find = (id: string) => (isMain ? baselines?.find(b => b.id === id) : undefined);
    const bedtime = find('night.bedtime');
    const span = `${clockFromLocal(session.bedtime_start)} → ${clockFromLocal(session.bedtime_end)}`;
    return (
        <section aria-labelledby="sleep-numbers">
            <h2 id="sleep-numbers" className="eyebrow mb-3 px-1">
                The numbers
            </h2>
            <div className="grid grid-cols-2 gap-3 md:grid-cols-4 lg:gap-4 xl:grid-cols-6">
                <div className="col-span-2">
                    <MetricTile
                        id="night.bedtime"
                        info={byId?.get('night.bedtime')}
                        value={isMain ? bedtime?.value ?? null : null}
                        valueOverride={span}
                        baseline={bedtime}
                        day={day}
                        onOpen={onOpen}
                        showDelta={isMain}
                        showSparkline={isMain}
                        label="Bedtime → wake"
                    />
                </div>
                {SLEEP_TILES.map(t => (
                    <MetricTile
                        key={t.id}
                        id={t.id}
                        info={byId?.get(t.id)}
                        value={t.value(session.summary)}
                        baseline={find(t.id)}
                        day={day}
                        onOpen={onOpen}
                        showDelta={isMain}
                        showSparkline={isMain}
                    />
                ))}
            </div>
        </section>
    );
}
