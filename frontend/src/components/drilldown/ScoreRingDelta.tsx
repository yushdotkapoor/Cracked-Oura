/**
 * A ScoreRing with its change vs your usual (28-day median) underneath. The chip is green /
 * red only when the score is outside your usual range (25th–75th percentile), so it always
 * agrees with the plain-English sentence next to it.
 */
import { DeltaChip, ScoreRing, type ScoreKind, type ScoreRingProps } from '@/components/glow';
import type { BaselineMetric } from '@/lib/insights-api';
import { vsUsual } from './describe';

export function ScoreRingDelta({ kind, value, baseline, size, onClick, className }: {
    kind: ScoreKind;
    value: number | null;
    baseline: BaselineMetric | null | undefined;
    size?: ScoreRingProps['size'];
    onClick?: () => void;
    className?: string;
}) {
    const delta = value != null && baseline?.baseline != null ? Math.round(value - baseline.baseline) : null;
    const where = vsUsual(baseline ? { ...baseline, value } : null);
    const good = where === 'above' || where === 'well-above' ? true : where === 'below' || where === 'well-below' ? false : null;
    return (
        <div className="flex flex-col items-center gap-1.5">
            <ScoreRing kind={kind} value={value} size={size} onClick={onClick} className={className} />
            {delta != null ? (
                <span title="Change vs your usual (28-day median)">
                    <DeltaChip value={delta} good={good} />
                </span>
            ) : (
                <span className="h-6" aria-hidden="true" />
            )}
        </div>
    );
}
