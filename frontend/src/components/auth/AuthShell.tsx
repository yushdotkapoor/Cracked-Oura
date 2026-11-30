import { forwardRef, useState, type ComponentProps, type CSSProperties, type ReactNode } from 'react';
import { motion, useReducedMotion } from 'motion/react';
import { AlertCircle, Eye, EyeOff, Info } from 'lucide-react';
import { Alert, AlertDescription } from '@/components/ui/alert';
import { Input } from '@/components/ui/input';
import { cn } from '@/lib/utils';

interface AuthShellProps {
    title?: string;
    description?: ReactNode;
    children: ReactNode;
    footer?: ReactNode;
}

/** The Night glow background for screens outside the app shell (sign-in, startup). */
export function AuthBackdrop() {
    return (
        <div className="glow-backdrop" aria-hidden="true">
            <div
                className="glow-aurora"
                style={{ '--aurora-a': 'var(--g-sleep)', '--aurora-b': 'var(--g-readiness)' } as CSSProperties}
            />
        </div>
    );
}

/** The logo inside three glowing score arcs (sleep, readiness, activity) that draw in once. */
function BrandMark() {
    const reduceMotion = useReducedMotion();
    const rings = [
        { r: 52, color: 'var(--g-sleep)', length: 0.78, delay: 0.05 },
        { r: 44, color: 'var(--g-readiness)', length: 0.64, delay: 0.15 },
        { r: 36, color: 'var(--g-activity)', length: 0.5, delay: 0.25 },
    ];
    return (
        <div className="relative h-[120px] w-[120px]" aria-hidden="true">
            <div className="absolute inset-6 rounded-full bg-glow-accent/25 blur-2xl" />
            <svg viewBox="0 0 120 120" className="absolute inset-0 -rotate-90 overflow-visible">
                {rings.map(ring => (
                    <g key={ring.r}>
                        <circle cx="60" cy="60" r={ring.r} fill="none" stroke="rgba(255,255,255,0.06)" strokeWidth="3" />
                        <motion.circle
                            cx="60"
                            cy="60"
                            r={ring.r}
                            fill="none"
                            stroke={ring.color}
                            strokeWidth="3"
                            strokeLinecap="round"
                            style={{ filter: `drop-shadow(0 0 4px ${ring.color})` }}
                            initial={{ pathLength: reduceMotion ? ring.length : 0 }}
                            animate={{ pathLength: ring.length }}
                            transition={{ duration: 1.4, ease: [0.22, 1, 0.36, 1], delay: ring.delay }}
                        />
                    </g>
                ))}
            </svg>
            <img
                src="icon.png"
                alt=""
                className="absolute left-1/2 top-1/2 h-12 w-12 -translate-x-1/2 -translate-y-1/2 rounded-[14px] border border-white/10"
            />
        </div>
    );
}

/** Centered, phone-friendly glass card used by the login, setup and startup screens. */
export function AuthShell({ title, description, children, footer }: AuthShellProps) {
    return (
        <main className="relative flex min-h-dvh w-full items-center justify-center px-4 pb-[calc(env(safe-area-inset-bottom)+2.5rem)] pt-[calc(env(safe-area-inset-top)+2.5rem)] text-glow-text">
            <AuthBackdrop />
            <div className="w-full max-w-sm">
                <div className="mb-7 flex flex-col items-center gap-3 text-center">
                    <BrandMark />
                    <span className="text-lg font-semibold tracking-[-0.015em]">Cracked Oura</span>
                </div>
                <div className="glass glass-glow p-5 sm:p-6" style={{ '--glow-color': 'var(--g-sleep)' } as CSSProperties}>
                    {(title || description) && (
                        <div className="mb-5 space-y-1.5">
                            {title && <h1 className="text-xl font-semibold tracking-[-0.015em]">{title}</h1>}
                            {description && <div className="text-sm leading-relaxed text-glow-muted">{description}</div>}
                        </div>
                    )}
                    {children}
                </div>
                {footer && <div className="mt-6 text-center text-xs leading-relaxed text-glow-muted">{footer}</div>}
            </div>
        </main>
    );
}

type PasswordInputProps = Omit<ComponentProps<typeof Input>, 'type'>;

/** Password field with a show/hide toggle (handy on phone keyboards). */
export const PasswordInput = forwardRef<HTMLInputElement, PasswordInputProps>(({ className, ...props }, ref) => {
    const [visible, setVisible] = useState(false);
    return (
        <div className="relative">
            <Input
                ref={ref}
                type={visible ? 'text' : 'password'}
                autoCapitalize="none"
                autoCorrect="off"
                spellCheck={false}
                className={cn('h-12 pr-12 text-base md:text-base', className)}
                {...props}
            />
            <button
                type="button"
                onClick={() => setVisible(v => !v)}
                className="absolute right-1 top-1/2 flex h-10 w-10 -translate-y-1/2 items-center justify-center rounded-lg text-glow-muted transition-colors hover:text-glow-text focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70"
                aria-label={visible ? 'Hide password' : 'Show password'}
                aria-pressed={visible}
            >
                {visible ? <EyeOff className="h-5 w-5" /> : <Eye className="h-5 w-5" />}
            </button>
        </div>
    );
});
PasswordInput.displayName = 'PasswordInput';

export function FormMessage({ kind = 'error', children }: { kind?: 'error' | 'info'; children: ReactNode }) {
    const Icon = kind === 'error' ? AlertCircle : Info;
    return (
        <Alert
            variant={kind === 'error' ? 'destructive' : 'default'}
            className={cn('py-3', kind === 'info' && 'border-glow-accent/25 bg-glow-accent/[0.06] [&>svg]:text-glow-accent')}
        >
            <Icon className="h-4 w-4" />
            <AlertDescription>{children}</AlertDescription>
        </Alert>
    );
}

/** Hidden username field so password managers can file the credential under this app. */
export function HiddenUsername() {
    return (
        <input
            type="text"
            name="username"
            autoComplete="username"
            value="cracked-oura"
            readOnly
            hidden
            aria-hidden="true"
            tabIndex={-1}
        />
    );
}
