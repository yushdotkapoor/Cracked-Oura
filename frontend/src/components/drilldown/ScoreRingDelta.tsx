/**
 * A ScoreRing with its change vs your usual (28-day median) underneath. The chip is green /
 * red only when the score is outside your usual range (25th–75th percentile), so it always
 * agrees with the plain-English sentence next to it.
 */
import { DeltaChip, ScoreRing, type ScoreKind, type ScoreRingProps } from '@/components/glow';
import type { BaselineMetric } from '@/lib/insights-api';
import { vsUsual } from './describe';
import { OWN_CHIP_MIN_NIGHTS } from './metrics';

/**
 * `own`: our own score (its `baseline` must be the own id's), with `label` "Sleep · own" and `note` its reason or
 * "Calibrating" underneath. Its chip waits for OWN_CHIP_MIN_NIGHTS nights of own history.
 */
export function ScoreRingDelta({ kind, value, baseline: given, size, onClick, className, own, label, note }: {
    kind: ScoreKind;
    value: number | null;
    baseline: BaselineMetric | null | undefined;
    size?: ScoreRingProps['size'];
    onClick?: () => void;
    className?: string;
    own?: boolean;
    label?: string;
    note?: string | null;
}) {
    const baseline = own && (given?.n ?? 0) < OWN_CHIP_MIN_NIGHTS ? null : given;
    const delta = value != null && baseline?.baseline != null ? Math.round(value - baseline.baseline) : null;
    const where = vsUsual(baseline ? { ...baseline, value } : null);
    const good = where === 'above' || where === 'well-above' ? true : where === 'below' || where === 'well-below' ? false : null;
    return (
        <div className="flex flex-col items-center gap-1.5">
            <ScoreRing kind={kind} value={value} size={size} onClick={onClick} className={className} own={own} label={label} />
            {delta != null ? (
                <span title="Change vs your usual (28-day median)">
                    <DeltaChip value={delta} good={good} />
                </span>
            ) : (
                <span className="h-6" aria-hidden="true" />
            )}
            {note && <span className="max-w-[12rem] text-center text-xs text-glow-faint">{note}</span>}
        </div>
    );
}
