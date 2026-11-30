import { useCallback, useEffect, useMemo, useRef, useState, type ReactNode } from 'react';
import { Loader2, RefreshCw } from 'lucide-react';
import { Button } from '@/components/ui/button';
import {
    api,
    AUTH_REQUIRED_EVENT,
    errorMessage,
    isAbortError,
    isRetryableError,
    type AuthRequiredDetail,
} from '@/lib/api';
import { clearStoredChatHistory } from '@/hooks/useChat';
import type { AuthStatus } from '@/types/api';
import { AuthContext, type AuthContextValue } from './auth-context';
import { AuthBackdrop, AuthShell } from './AuthShell';
import { LoginScreen } from './LoginScreen';
import { SetupScreen } from './SetupScreen';

type GateState =
    | { kind: 'checking' }
    /** Backend unreachable (desktop app still booting, or server down): retrying with backoff. */
    | { kind: 'starting'; attempts: number }
    | { kind: 'error'; message: string }
    | { kind: 'setup' }
    | { kind: 'login'; notice?: string }
    | { kind: 'ready'; status: AuthStatus };

const RETRY_BASE_MS = 500;
const RETRY_MAX_MS = 5000;
/** After this many failed attempts (~10s) explain that startup is slow and offer "Retry now". */
const SLOW_START_ATTEMPTS = 5;
/** After this many (~1 min) suggest the server may not be running. */
const STUCK_ATTEMPTS = 15;

const NOTICE_SIGNED_OUT = "You've been signed out.";
const NOTICE_SESSION_ENDED = 'Your session has ended. Please sign in again.';
const NOTICE_COOKIE_BLOCKED =
    "You signed in, but this browser didn't keep the session. Make sure cookies are allowed for this site and try again.";

function isAuthStatus(value: unknown): value is AuthStatus {
    return !!value && typeof value === 'object' && typeof (value as AuthStatus).authenticated === 'boolean';
}

/**
 * Renders the app only for an authenticated viewer. Otherwise shows first-run setup,
 * the login screen, or a "starting" screen while the backend can't be reached.
 */
export function AuthGate({ children }: { children: ReactNode }) {
    const [state, setState] = useState<GateState>({ kind: 'checking' });
    const kindRef = useRef<GateState['kind']>('checking');
    const attemptsRef = useRef(0);
    const retryTimerRef = useRef<number | undefined>(undefined);
    const controllerRef = useRef<AbortController | null>(null);
    const checkRef = useRef<(notice?: string) => Promise<void>>(async () => {});

    useEffect(() => {
        kindRef.current = state.kind;
    }, [state.kind]);

    /** Reads /api/auth/status and moves the gate to the matching screen. */
    const check = useCallback(async (notice?: string) => {
        window.clearTimeout(retryTimerRef.current);
        controllerRef.current?.abort();
        const controller = new AbortController();
        controllerRef.current = controller;

        try {
            const status = await api.getAuthStatus(controller.signal);
            if (!isAuthStatus(status)) {
                setState({ kind: 'error', message: 'The server gave an unexpected response. Is this a Cracked Oura server with sign-in support?' });
                return;
            }
            attemptsRef.current = 0;
            if (status.authenticated) {
                setState({ kind: 'ready', status });
                return;
            }
            // Signed out: don't leave health data (chat history) behind in this browser.
            clearStoredChatHistory();
            setState(status.setup_required ? { kind: 'setup' } : { kind: 'login', notice });
        } catch (err) {
            if (isAbortError(err)) return;
            if (!isRetryableError(err)) {
                setState({ kind: 'error', message: errorMessage(err, "Couldn't check your sign-in status.") });
                return;
            }
            // Keep the app on screen if a re-check (after a 401) hits a network blip.
            if (kindRef.current === 'ready') return;
            attemptsRef.current += 1;
            const attempts = attemptsRef.current;
            setState({ kind: 'starting', attempts });
            const delay = Math.min(RETRY_BASE_MS * 2 ** (attempts - 1), RETRY_MAX_MS);
            retryTimerRef.current = window.setTimeout(() => void checkRef.current(notice), delay);
        }
    }, []);

    useEffect(() => {
        checkRef.current = check;
    }, [check]);

    // Initial check (via the ref: state is only set once the request settles); cancel pending work on unmount.
    useEffect(() => {
        void checkRef.current();
        return () => {
            window.clearTimeout(retryTimerRef.current);
            controllerRef.current?.abort();
        };
    }, []);

    // Any API call that gets a 401 (or an explicit logout) lands here.
    useEffect(() => {
        const onAuthRequired = (event: Event) => {
            if (kindRef.current !== 'ready') return;
            const detail = (event as CustomEvent<AuthRequiredDetail | null>).detail;
            void checkRef.current(detail?.reason === 'logout' ? NOTICE_SIGNED_OUT : NOTICE_SESSION_ENDED);
        };
        window.addEventListener(AUTH_REQUIRED_EVENT, onAuthRequired);
        return () => window.removeEventListener(AUTH_REQUIRED_EVENT, onAuthRequired);
    }, []);

    const contextValue = useMemo<AuthContextValue | null>(
        () => (state.kind === 'ready' ? { status: state.status, refresh: () => void check() } : null),
        [state, check],
    );

    switch (state.kind) {
        case 'ready':
            return <AuthContext.Provider value={contextValue}>{children}</AuthContext.Provider>;
        case 'setup':
            return <SetupScreen onComplete={() => check(NOTICE_COOKIE_BLOCKED)} onAlreadySetUp={() => void check()} />;
        case 'login':
            return (
                <LoginScreen
                    notice={state.notice}
                    onSuccess={() => check(NOTICE_COOKIE_BLOCKED)}
                    onSetupRequired={() => void check()}
                />
            );
        case 'starting':
            return <StartingScreen attempts={state.attempts} onRetry={() => void check()} />;
        case 'error':
            return (
                <AuthShell title="Can't open Cracked Oura" description={state.message}>
                    <Button className="h-12 w-full text-base" onClick={() => void check()}>
                        <RefreshCw /> Try again
                    </Button>
                </AuthShell>
            );
        default:
            return (
                <div className="flex min-h-dvh items-center justify-center" role="status" aria-label="Loading">
                    <AuthBackdrop />
                    <Loader2 className="h-6 w-6 animate-spin text-glow-muted" />
                </div>
            );
    }
}

function StartingScreen({ attempts, onRetry }: { attempts: number; onRetry: () => void }) {
    const slow = attempts >= SLOW_START_ATTEMPTS;
    const stuck = attempts >= STUCK_ATTEMPTS;
    return (
        <AuthShell>
            <div className="flex flex-col items-center gap-4 py-4 text-center" role="status" aria-live="polite">
                <Loader2 className="h-8 w-8 animate-spin text-glow-accent" />
                <div className="space-y-1.5">
                    <p className="text-base font-semibold">Starting Cracked Oura…</p>
                    <p className="text-sm text-glow-muted">
                        {stuck
                            ? "Still can't reach the server. Make sure Cracked Oura is running; we'll keep trying."
                            : slow
                                ? 'This is taking a little longer than usual. The first launch can take up to a minute.'
                                : 'Waiting for the local server to come up.'}
                    </p>
                </div>
                {slow && (
                    <Button variant="outline" className="h-11 w-full" onClick={onRetry}>
                        <RefreshCw /> Retry now
                    </Button>
                )}
            </div>
        </AuthShell>
    );
}
