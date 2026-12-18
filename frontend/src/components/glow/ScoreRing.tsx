import { useEffect, type CSSProperties } from 'react';
import { animate as animateValue, motion, useMotionValue, useReducedMotion, useTransform, type MotionValue } from 'motion/react';
import { cn } from '@/lib/utils';
import { DeltaChip } from './DeltaChip';
import { SCORE_GRADIENT, SCORE_LABEL, withAlpha, type ScoreKind } from './tones';

export interface ScoreRingProps {
    /** 0-100, or null when there's no score for the day. */
    value: number | null;
    kind: ScoreKind;
    /** Shown under the ring (defaults to "Sleep" / "Readiness" / "Activity"). */
    label?: string;
    size?: 'sm' | 'md' | 'lg';
    /** Change vs a reference (e.g. yesterday or your usual); higher is better for scores. */
    delta?: number | null;
    /** Makes the ring a button (e.g. open the score drill-down). */
    onClick?: () => void;
    /** Sweep the arc and count the number up on mount/change (default true; off for reduced motion). */
    animate?: boolean;
    /** Our own score, not Oura's: a dashed stroke, and screen readers are told so. */
    own?: boolean;
    className?: string;
}

const SIZES = {
    sm: { px: 76, stroke: 7, blur: 5, number: 'text-[22px] leading-none', label: 'text-xs' },
    md: { px: 124, stroke: 10, blur: 8, number: 'text-[36px] leading-none', label: 'text-[13px]' },
    lg: { px: 184, stroke: 14, blur: 12, number: 'text-[56px] leading-none', label: 'text-sm' },
} as const;

const EASE = [0.22, 1, 0.36, 1] as const;

/** Ring-shaped mask: an annulus `stroke` px wide with anti-aliased edges. */
function ringMask(stroke: number): CSSProperties {
    const mask = `radial-gradient(farthest-side, transparent calc(100% - ${stroke + 0.75}px), #000 calc(100% - ${stroke}px), #000 calc(100% - 0.75px), transparent 100%)`;
    return { WebkitMaskImage: mask, maskImage: mask };
}

interface ArcProps {
    progress: MotionValue<number>;
    stroke: number;
    from: string;
    to: string;
}

/** The coloured sweep (conic gradient in a ring mask) plus round caps at both ends. */
function Arc({ progress, stroke, from, to }: ArcProps) {
    const sweep = useTransform(progress, p => `${(p * 100).toFixed(3)}%`);
    const rotate = useTransform(progress, p => p * 360);
    const capOpacity = useTransform(progress, p => (p > 0.002 ? 1 : 0));
    const cap: CSSProperties = {
        position: 'absolute',
        top: 0,
        left: '50%',
        width: stroke,
        height: stroke,
        marginLeft: -stroke / 2,
        borderRadius: '50%',
    };

    return (
        <div className="absolute inset-0">
            <motion.div
                className="absolute inset-0 rounded-full"
                style={{
                    ...ringMask(stroke),
                    '--sweep': sweep,
                    backgroundImage: `conic-gradient(from 0deg, ${from} 0%, ${to} var(--sweep), transparent var(--sweep))`,
                } as unknown as CSSProperties}
            />
            <motion.span aria-hidden style={{ ...cap, background: from, opacity: capOpacity }} />
            <motion.div className="absolute inset-0" style={{ rotate, opacity: capOpacity }}>
                <span aria-hidden style={{ ...cap, background: to, boxShadow: `0 0 ${stroke}px ${withAlpha(to, 70)}` }} />
            </motion.div>
        </div>
    );
}

/**
 * Glowing gradient score ring (0-100). The arc sweeps and the number counts up; both are
 * instant with reduced motion. Exposed as `role="meter"`, or as a button when clickable.
 */
export function ScoreRing({
    value,
    kind,
    label,
    size = 'md',
    delta,
    onClick,
    animate = true,
    own = false,
    className,
}: ScoreRingProps) {
    const reduceMotion = useReducedMotion();
    const dims = SIZES[size];
    const [from, to] = SCORE_GRADIENT[kind];
    const name = label ?? SCORE_LABEL[kind];
    const score = value == null || !Number.isFinite(value) ? null : Math.max(0, Math.min(100, value));
    const target = (score ?? 0) / 100;
    const instant = !animate || !!reduceMotion;

    const progress = useMotionValue(instant ? target : 0);
    useEffect(() => {
        if (instant) {
            progress.set(target);
            return;
        }
        const controls = animateValue(progress, target, { duration: 1.25, ease: EASE, delay: 0.06 });
        return () => controls.stop();
    }, [instant, progress, target]);

    const shown = useTransform(progress, p => Math.round(p * 100));

    const scoreText = score == null ? 'no data' : `${Math.round(score)} out of 100`;
    const deltaText =
        delta == null || !Number.isFinite(delta) || Math.round(delta) === 0
            ? ''
            : `, ${delta > 0 ? 'up' : 'down'} ${Math.abs(Math.round(delta))}`;
    const spokenName = own ? `Own ${SCORE_LABEL[kind].toLowerCase()} score, computed by this app, not Oura's` : `${name} score`;
    const spoken = `${spokenName}: ${scoreText}${deltaText}`;

    const ring = (
        <div className="relative shrink-0" style={{ width: dims.px, height: dims.px }} aria-hidden="true">
            {/* Ambient glow inside the ring */}
            <div
                className="absolute inset-[12%] rounded-full transition-opacity duration-500"
                style={{
                    background: `radial-gradient(closest-side, ${withAlpha(from, score == null ? 0 : 16)}, transparent)`,
                }}
            />
            {/* Track */}
            <div className="absolute inset-0 rounded-full bg-white/[0.07]" style={ringMask(dims.stroke)} />
            {own && <div className="absolute -inset-1 rounded-full border border-dashed border-white/40" />}
            {score != null && (
                <>
                    {/* Glow: a blurred copy of the arc behind the crisp one */}
                    <div
                        className={cn(
                            'absolute inset-0 opacity-60 transition-opacity duration-300',
                            onClick && 'group-hover:opacity-90',
                        )}
                        style={{ filter: `blur(${dims.blur}px)` }}
                    >
                        <Arc progress={progress} stroke={dims.stroke} from={from} to={to} />
                    </div>
                    <Arc progress={progress} stroke={dims.stroke} from={from} to={to} />
                </>
            )}
            <div className="absolute inset-0 flex items-center justify-center">
                {score == null ? (
                    <span className={cn('font-semibold tracking-tight text-glow-faint', dims.number)}>–</span>
                ) : (
                    <motion.span className={cn('font-semibold tabular-nums tracking-[-0.03em] text-glow-text', dims.number)}>
                        {shown}
                    </motion.span>
                )}
            </div>
        </div>
    );

    const caption = (
        <div className="flex flex-col items-center gap-1.5" aria-hidden="true">
            <span className={cn('font-medium text-glow-muted', dims.label)}>{name}</span>
            {delta != null && Number.isFinite(delta) && (
                <DeltaChip value={delta} good={delta > 0 ? true : delta < 0 ? false : null} />
            )}
        </div>
    );

    const rootClass = cn('group inline-flex flex-col items-center gap-2.5', className);

    if (onClick) {
        return (
            <button
                type="button"
                onClick={onClick}
                aria-label={`${spoken}. Show details`}
                className={cn(
                    rootClass,
                    '-m-1.5 rounded-[28px] p-1.5 transition-transform duration-200 ease-glow active:scale-[0.97] focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70 motion-reduce:transition-none motion-reduce:active:scale-100',
                )}
            >
                {ring}
                {caption}
            </button>
        );
    }

    if (score == null) {
        return (
            <div role="img" aria-label={spoken} className={rootClass}>
                {ring}
                {caption}
            </div>
        );
    }

    return (
        <div
            role="meter"
            aria-label={spokenName}
            aria-valuemin={0}
            aria-valuemax={100}
            aria-valuenow={Math.round(score)}
            aria-valuetext={`${scoreText}${deltaText}`}
            className={rootClass}
        >
            {ring}
            {caption}
        </div>
    );
}
