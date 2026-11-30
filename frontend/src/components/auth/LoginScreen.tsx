import { useRef, useState, type FormEvent } from 'react';
import { Loader2 } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { Label } from '@/components/ui/label';
import { api, ApiError, errorMessage } from '@/lib/api';
import { AuthShell, FormMessage, HiddenUsername, PasswordInput } from './AuthShell';

interface LoginScreenProps {
    /** Shown above the form, e.g. "You've been signed out." */
    notice?: string;
    /** Called after the server accepted the password (session cookie set). */
    onSuccess: () => Promise<void> | void;
    /** Called when the server says no password exists yet. */
    onSetupRequired: () => void;
}

function formatWait(seconds: number): string {
    if (seconds < 60) return `${seconds} second${seconds === 1 ? '' : 's'}`;
    const minutes = Math.ceil(seconds / 60);
    return `${minutes} minute${minutes === 1 ? '' : 's'}`;
}

function loginErrorMessage(err: unknown): string {
    if (err instanceof ApiError) {
        if (err.status === 401) return 'Incorrect password. Please try again.';
        if (err.status === 429) {
            return err.retryAfter
                ? `Too many failed attempts. Try again in ${formatWait(err.retryAfter)}.`
                : 'Too many failed attempts. Please wait a few minutes and try again.';
        }
        if (err.status === 0) return "Can't reach Cracked Oura. Check that it's running and try again.";
        if (err.status >= 500) return 'The server ran into a problem. Please try again in a moment.';
    }
    return errorMessage(err, 'Sign-in failed. Please try again.');
}

export function LoginScreen({ notice, onSuccess, onSetupRequired }: LoginScreenProps) {
    const [password, setPassword] = useState('');
    const [submitting, setSubmitting] = useState(false);
    const [error, setError] = useState<string | null>(null);
    const inputRef = useRef<HTMLInputElement>(null);

    const handleSubmit = async (e: FormEvent<HTMLFormElement>) => {
        e.preventDefault();
        if (!password || submitting) return;

        setSubmitting(true);
        setError(null);
        try {
            await api.authLogin(password);
        } catch (err) {
            setSubmitting(false);
            if (err instanceof ApiError && err.status === 409) {
                onSetupRequired();
                return;
            }
            setError(loginErrorMessage(err));
            if (err instanceof ApiError && err.status === 401) {
                setPassword('');
                inputRef.current?.focus();
            }
            return;
        }
        // Keep the spinner up while the gate re-checks the session and swaps screens.
        await onSuccess();
        setSubmitting(false);
    };

    return (
        <AuthShell
            title="Welcome back"
            description="Enter your password to open your dashboard."
            footer={
                <>
                    Forgot your password? On the computer running Cracked Oura, run{' '}
                    <code className="whitespace-nowrap rounded-md bg-white/[0.07] px-1.5 py-0.5 font-mono text-[11px] text-glow-text">
                        python -m backend.src.cli set-password
                    </code>
                </>
            }
        >
            <form onSubmit={handleSubmit} className="space-y-5" noValidate>
                {notice && !error && <FormMessage kind="info">{notice}</FormMessage>}
                {error && <FormMessage>{error}</FormMessage>}

                <HiddenUsername />
                <div className="space-y-2">
                    <Label htmlFor="login-password">Password</Label>
                    <PasswordInput
                        id="login-password"
                        ref={inputRef}
                        name="password"
                        autoComplete="current-password"
                        autoFocus
                        required
                        value={password}
                        onChange={e => setPassword(e.target.value)}
                        readOnly={submitting}
                        aria-invalid={error ? true : undefined}
                    />
                </div>

                <Button type="submit" className="h-12 w-full text-base" disabled={!password || submitting}>
                    {submitting && <Loader2 className="animate-spin" />}
                    {submitting ? 'Signing in…' : 'Sign in'}
                </Button>
            </form>
        </AuthShell>
    );
}
