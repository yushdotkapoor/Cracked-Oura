import { createContext, useContext, type ReactNode } from 'react';
import { motion, useReducedMotion, type Variants } from 'motion/react';

const InGroup = createContext(false);
const EASE = [0.22, 1, 0.36, 1] as const;

export interface RevealProps {
    children?: ReactNode;
    /** Extra delay in seconds (on top of the group's stagger). */
    delay?: number;
    className?: string;
}

/**
 * Fades and lifts its content in on mount. Inside a <RevealGroup>, siblings stagger.
 * Reduced motion: a plain quick fade.
 */
export function Reveal({ children, delay = 0, className }: RevealProps) {
    const inGroup = useContext(InGroup);
    const reduceMotion = useReducedMotion();
    const variants: Variants = {
        hidden: { opacity: 0, y: reduceMotion ? 0 : 14 },
        show: {
            opacity: 1,
            y: 0,
            transition: { duration: reduceMotion ? 0.15 : 0.5, ease: EASE, delay },
        },
    };
    return inGroup ? (
        <motion.div className={className} variants={variants}>
            {children}
        </motion.div>
    ) : (
        <motion.div className={className} variants={variants} initial="hidden" animate="show">
            {children}
        </motion.div>
    );
}

export interface RevealGroupProps {
    children?: ReactNode;
    /** Seconds between children (default 0.06). */
    stagger?: number;
    /** Seconds before the first child. */
    delay?: number;
    className?: string;
}

/** Staggers the <Reveal> children inside it (at any depth). */
export function RevealGroup({ children, stagger = 0.06, delay = 0, className }: RevealGroupProps) {
    const reduceMotion = useReducedMotion();
    const variants: Variants = {
        hidden: {},
        show: { transition: { staggerChildren: reduceMotion ? 0 : stagger, delayChildren: delay } },
    };
    return (
        <InGroup.Provider value={true}>
            <motion.div className={className} variants={variants} initial="hidden" animate="show">
                {children}
            </motion.div>
        </InGroup.Provider>
    );
}
