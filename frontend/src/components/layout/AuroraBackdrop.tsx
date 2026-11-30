import type { CSSProperties } from 'react';
import { AnimatePresence, motion } from 'motion/react';

/**
 * The fixed app background: navy gradient + grain (CSS `.glow-backdrop`) and an aurora tinted
 * by the current page, crossfaded on navigation (opacity only, so it stays cheap on phones).
 */
export function AuroraBackdrop({ tones }: { tones: [string, string] }) {
    const key = tones.join('|');
    return (
        <div className="glow-backdrop" aria-hidden="true">
            <AnimatePresence initial={false}>
                <motion.div
                    key={key}
                    className="glow-aurora"
                    style={{ '--aurora-a': tones[0], '--aurora-b': tones[1] } as CSSProperties}
                    initial={{ opacity: 0 }}
                    animate={{ opacity: 1 }}
                    exit={{ opacity: 0 }}
                    transition={{ duration: 0.9, ease: 'easeInOut' }}
                />
            </AnimatePresence>
        </div>
    );
}
