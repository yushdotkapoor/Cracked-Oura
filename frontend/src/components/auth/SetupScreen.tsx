import { useState, type FormEvent } from 'react';
import { Check, Circle, Loader2 } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Label } from '@/components/ui/label';
import { api, ApiError, errorMessage } from '@/lib/api';
import { cn } from '@/lib/utils';
import { AuthShell, FormMessage, HiddenUsername, PasswordInput } from './AuthShell';
import { MIN_PASSWORD_LENGTH } from './auth-context';

interface SetupScreenProps {
    /** Called after the password was created (session cookie set). */
    onComplete: () => Promise<void> | void;
    /** Called when the server says a password already exists. */
    onAlreadySetUp: () => void;
}

function setupErrorMessage(err: unknown): string {
    if (err instanceof ApiError) {
        if (err.status === 403) {
            return "That setup code isn't valid. Copy the latest code from the server console or setup_code.txt.";
        }
        if (err.status === 400) return err.detail || `Choose a password with at least ${MIN_PASSWORD_LENGTH} characters.`;
        if (err.status === 0) return "Can't reach Cracked Oura. Check that it's running and try again.";
        if (err.status >= 500) return 'The server ran into a problem. Please try again in a moment.';
    }
    return errorMessage(err, 'Setup failed. Please try again.');
}

function Requirement({ met, children }: { met: boolean; children: string }) {
    return (
        <li className={cn('flex items-center gap-2', met ? 'text-green-600 dark:text-green-500' : 'text-muted-foreground')}>
            {met ? <Check className="h-3.5 w-3.5" /> : <Circle className="h-3.5 w-3.5" />}
            <span>{children}</span>
        </li>
    );
}

export function SetupScreen({ onComplete, onAlreadySetUp }: SetupScreenProps) {
    const [setupCode, setSetupCode] = useState('');
    const [password, setPassword] = useState('');
    const [confirm, setConfirm] = useState('');
    const [submitting, setSubmitting] = useState(false);
    const [error, setError] = useState<string | null>(null);

    const longEnough = password.length >= MIN_PASSWORD_LENGTH;
    const matches = confirm.length > 0 && confirm === password;
    const canSubmit = setupCode.trim().length > 0 && longEnough && matches && !submitting;

    const handleSubmit = async (e: FormEvent<HTMLFormElement>) => {
        e.preventDefault();
        if (!canSubmit) return;

        setSubmitting(true);
        setError(null);
        try {
            await api.authSetup(setupCode.trim(), password);
        } catch (err) {
            setSubmitting(false);
            if (err instanceof ApiError && err.status === 409) {
                onAlreadySetUp();
                return;
            }
            setError(setupErrorMessage(err));
            return;
        }
        await onComplete();
        setSubmitting(false);
    };

    return (
        <AuthShell
            title="Secure your dashboard"
            description="Create a password to protect your health data. You'll use it to open Cracked Oura from this and other devices."
        >
            <form onSubmit={handleSubmit} className="space-y-5" noValidate>
                {error && <FormMessage>{error}</FormMessage>}

                <div className="space-y-2">
                    <Label htmlFor="setup-code">Setup code</Label>
                    <Input
                        id="setup-code"
                        name="setup_code"
                        autoComplete="one-time-code"
                        autoCapitalize="none"
                        autoCorrect="off"
                        spellCheck={false}
                        autoFocus
                        required
                        value={setupCode}
                        onChange={e => setSetupCode(e.target.value)}
                        readOnly={submitting}
                        className="h-12 font-mono text-base md:text-base"
                        aria-describedby="setup-code-hint"
                    />
                    <div id="setup-code-hint" className="text-xs leading-relaxed text-muted-foreground">
                        <p>
                            The code is printed in the server console when Cracked Oura starts, and saved to{' '}
                            <code className="rounded bg-muted px-1 py-0.5 font-mono text-foreground">setup_code.txt</code>{' '}
                            in the app data folder.
                        </p>
                        <details className="mt-1.5">
                            <summary className="cursor-pointer select-none py-1 text-foreground/80 hover:text-foreground">
                                Where is the app data folder?
                            </summary>
                            <ul className="mt-1 space-y-1 break-words">
                                <li>Windows: <code className="font-mono">%APPDATA%\CrackedOura</code></li>
                                <li>macOS: <code className="font-mono">~/Library/Application Support/CrackedOura</code></li>
                                <li>Linux: <code className="font-mono">~/.local/share/CrackedOura</code></li>
                                <li>Or the folder set in <code className="font-mono">CRACKED_OURA_DATA_DIR</code>.</li>
                            </ul>
                        </details>
                    </div>
                </div>

                <HiddenUsername />
                <div className="space-y-2">
                    <Label htmlFor="setup-password">New password</Label>
                    <PasswordInput
                        id="setup-password"
                        name="new-password"
                        autoComplete="new-password"
                        required
                        minLength={MIN_PASSWORD_LENGTH}
                        value={password}
                        onChange={e => setPassword(e.target.value)}
                        readOnly={submitting}
                        aria-describedby="setup-password-rules"
                    />
                </div>

                <div className="space-y-2">
                    <Label htmlFor="setup-confirm">Confirm password</Label>
                    <PasswordInput
                        id="setup-confirm"
                        name="confirm-password"
                        autoComplete="new-password"
                        required
                        value={confirm}
                        onChange={e => setConfirm(e.target.value)}
                        readOnly={submitting}
                        aria-invalid={confirm.length > 0 && !matches ? true : undefined}
                    />
                    <ul id="setup-password-rules" className="space-y-1 pt-1 text-xs">
                        <Requirement met={longEnough}>{`At least ${MIN_PASSWORD_LENGTH} characters`}</Requirement>
                        <Requirement met={matches}>Passwords match</Requirement>
                    </ul>
                </div>

                <Button type="submit" className="h-12 w-full text-base" disabled={!canSubmit}>
                    {submitting && <Loader2 className="animate-spin" />}
                    {submitting ? 'Creating password…' : 'Create password'}
                </Button>
            </form>
        </AuthShell>
    );
}
