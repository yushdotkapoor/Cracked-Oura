import { createContext, useCallback, useContext, useEffect, useRef, useState, type ChangeEvent, type FormEvent, type ReactNode } from 'react';
import { format, formatDistanceToNow, isValid, parseISO } from 'date-fns';
import {
    AlertCircle,
    CheckCircle2,
    Copy,
    Download,
    FileArchive,
    Info,
    Loader2,
    LogIn,
    LogOut,
    KeyRound,
    RefreshCw,
    ShieldCheck,
    Trash2,
    Upload,
    X,
} from "lucide-react";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { Switch } from "@/components/ui/switch";
import { Alert, AlertDescription } from "@/components/ui/alert";
import { cn } from "@/lib/utils";
import { api, ApiError, errorMessage, isRetryableError } from '@/lib/api';
import { logout, MIN_PASSWORD_LENGTH, useAuth } from '@/components/auth/auth-context';
import { HiddenUsername, PasswordInput } from '@/components/auth/AuthShell';
import { clearStoredChatHistory } from '@/hooks/useChat';
import { GlassCard, publishSyncStatus, SegmentedControl } from '@/components/glow';
import type { AutomationAction, AutomationConfigUpdate, AutomationState, AutomationStatus, DashboardConfig } from '@/types/api';

interface SettingsPanelProps {
    onClose: () => void;
}

type TabId = 'sync' | 'layout' | 'account';

const TABS: { value: TabId; label: string }[] = [
    { value: 'sync', label: 'Sync' },
    { value: 'layout', label: 'Layout' },
    { value: 'account', label: 'Account' },
];

/** "page": sections are glass cards (two columns on wide screens); "panel": a narrow side column. */
type SettingsLayout = 'page' | 'panel';
const LayoutContext = createContext<SettingsLayout>('panel');

/**
 * The settings tabs (Sync, Layout, Account). Rendered as the #/settings page and inside
 * SettingsPanel. Tabs stay mounted so drafts, the OTP field and status polling survive switching.
 */
export function SettingsView({ layout = 'page', initialTab = 'sync' }: { layout?: SettingsLayout; initialTab?: TabId }) {
    const [activeTab, setActiveTab] = useState<TabId>(initialTab);
    const idPrefix = `settings-${layout}`;

    return (
        <LayoutContext.Provider value={layout}>
            <div className={cn(layout === 'panel' ? 'px-4 pt-4 sm:px-6' : 'mb-5 sm:max-w-sm md:mb-6')}>
                <SegmentedControl
                    options={TABS}
                    value={activeTab}
                    onChange={setActiveTab}
                    aria-label="Settings sections"
                    idPrefix={idPrefix}
                    fullWidth
                />
            </div>
            {TABS.map(tab => (
                <div
                    key={tab.value}
                    id={`${idPrefix}-panel-${tab.value}`}
                    role="tabpanel"
                    aria-labelledby={`${idPrefix}-tab-${tab.value}`}
                    hidden={activeTab !== tab.value}
                    className={layout === 'panel' ? 'space-y-8 p-4 pb-10 sm:p-6' : undefined}
                >
                    {tab.value === 'sync' && <SyncTab />}
                    {tab.value === 'layout' && <LayoutTab />}
                    {tab.value === 'account' && <AccountTab />}
                </div>
            ))}
        </LayoutContext.Provider>
    );
}

/** Settings as a side panel with a close button (kept for screens that open it beside content). */
export function SettingsPanel({ onClose }: SettingsPanelProps) {
    return (
        <div className="flex h-full w-full flex-col md:w-[400px]">
            <div className="flex items-center justify-between border-b border-white/[0.06] px-4 py-3 sm:px-6">
                <h2 className="text-lg font-semibold tracking-[-0.01em]">Settings</h2>
                <Button variant="ghost" size="icon" className="h-11 w-11 rounded-full" onClick={onClose} aria-label="Close settings">
                    <X className="h-5 w-5" />
                </Button>
            </div>
            <div className="flex-1 overflow-y-auto overscroll-contain">
                <SettingsView layout="panel" />
            </div>
        </div>
    );
}

// -----------------------------------------------------------------------------
// Shared bits
// -----------------------------------------------------------------------------

type Notice = { kind: 'success' | 'error' | 'info'; text: string };

function SectionTitle({ children }: { children: ReactNode }) {
    return <h3 className="eyebrow">{children}</h3>;
}

/** A settings section: a glass card on the page, a plain block in the side panel. */
function Section({ title, children, className, as = 'section', ...rest }: {
    title?: ReactNode;
    children: ReactNode;
    className?: string;
    as?: 'section' | 'form';
    onSubmit?: (e: FormEvent<HTMLFormElement>) => void;
    noValidate?: boolean;
}) {
    const layout = useContext(LayoutContext);
    const body = (
        <>
            {title && <SectionTitle>{title}</SectionTitle>}
            {children}
        </>
    );
    if (layout === 'page') {
        return (
            <GlassCard as={as} className={cn('space-y-4 p-5 sm:p-6', className)} {...rest}>
                {body}
            </GlassCard>
        );
    }
    const Tag = as;
    return (
        <Tag className={cn('space-y-3', className)} {...rest}>
            {body}
        </Tag>
    );
}

/** Two columns on wide pages; a single stack in the side panel and on phones. */
function Columns({ left, right }: { left: ReactNode; right: ReactNode }) {
    const layout = useContext(LayoutContext);
    if (layout === 'panel') {
        return (
            <>
                {left}
                {right}
            </>
        );
    }
    return (
        <div className="grid gap-4 md:gap-5 xl:grid-cols-2 xl:items-start">
            <div className="space-y-4 md:space-y-5">{left}</div>
            <div className="space-y-4 md:space-y-5">{right}</div>
        </div>
    );
}

function NoticeAlert({ notice, children }: { notice: Notice; children?: ReactNode }) {
    const Icon = notice.kind === 'error' ? AlertCircle : notice.kind === 'success' ? CheckCircle2 : Info;
    return (
        <Alert
            variant={notice.kind === 'error' ? 'destructive' : 'default'}
            className={cn(
                'py-3',
                notice.kind === 'success' && 'border-glow-good/30 bg-glow-good/[0.07] [&>svg]:text-glow-good',
                notice.kind === 'info' && 'border-glow-accent/25 bg-glow-accent/[0.06] [&>svg]:text-glow-accent',
            )}
        >
            <Icon className="h-4 w-4" />
            <AlertDescription className="break-words">
                {notice.text}
                {children}
            </AlertDescription>
        </Alert>
    );
}

// -----------------------------------------------------------------------------
// Sync tab: Oura automation status, actions and schedule
// -----------------------------------------------------------------------------

const POLL_INTERVAL_MS = 3000;
const MAX_POLL_BACKOFF_MS = 30000;
const MAX_LOG_ENTRIES = 50;

/** States in which nothing changes until the user acts, so polling can stop. */
const TERMINAL_STATES: ReadonlySet<AutomationState> = new Set<AutomationState>(['idle', 'completed', 'error', 'otp_required']);

const needsPolling = (s: AutomationStatus) => s.busy || !TERMINAL_STATES.has(s.state);

type Tone = 'neutral' | 'progress' | 'attention' | 'success' | 'error';

const STATE_INFO: Record<AutomationState, { label: string; tone: Tone }> = {
    idle: { label: 'Ready', tone: 'neutral' },
    preparing: { label: 'Starting browser…', tone: 'progress' },
    logging_in: { label: 'Signing in to Oura…', tone: 'progress' },
    otp_required: { label: 'Verification code needed', tone: 'attention' },
    requesting_export: { label: 'Requesting data export…', tone: 'progress' },
    waiting_for_export: { label: 'Waiting for Oura to prepare your export…', tone: 'progress' },
    downloading: { label: 'Downloading export…', tone: 'progress' },
    ingesting: { label: 'Importing your data…', tone: 'progress' },
    completed: { label: 'Done', tone: 'success' },
    error: { label: 'Something went wrong', tone: 'error' },
};

const TONE_COLOR: Record<Tone, string> = {
    neutral: 'var(--g-neutral)',
    progress: 'var(--g-accent)',
    attention: 'var(--g-accent)',
    success: 'var(--g-good)',
    error: 'var(--g-bad)',
};

const ACTION_LABEL: Record<AutomationAction, string> = {
    sync: 'sync',
    download: 'download',
    login: 'Oura sign-in',
};

function stateInfo(status: AutomationStatus): { label: string; tone: Tone } {
    // Fall back gracefully if the backend reports a state this UI doesn't know yet.
    return STATE_INFO[status.state] ?? {
        label: String(status.state).replace(/_/g, ' '),
        tone: status.busy ? 'progress' : 'neutral',
    };
}

function formatWhen(iso: string | null): string | null {
    if (!iso) return null;
    const date = parseISO(iso);
    if (!isValid(date)) return iso;
    return `${format(date, 'PP p')} (${formatDistanceToNow(date, { addSuffix: true })})`;
}

interface LogEntry {
    at: Date;
    text: string;
}

/**
 * Loads /api/automation/status on mount and keeps polling every few seconds while a task
 * is running (busy or a non-terminal state). Polling stops on unmount.
 */
function useAutomationStatus() {
    const [status, setStatus] = useState<AutomationStatus | null>(null);
    const [loadError, setLoadError] = useState<string | null>(null);
    const [log, setLog] = useState<LogEntry[]>([]);
    const [dataUpdated, setDataUpdated] = useState(false);

    const activeRef = useRef(false);
    const timerRef = useRef<number | undefined>(undefined);
    const failuresRef = useRef(0);
    // Bumped whenever an action's response is shown; poll responses from before that are stale.
    const epochRef = useRef(0);
    const lastLogKeyRef = useRef('');
    const lastStateRef = useRef<AutomationState | null>(null);
    const pollRef = useRef<() => void>(() => {});

    const schedule = useCallback((delay: number) => {
        window.clearTimeout(timerRef.current);
        if (activeRef.current) timerRef.current = window.setTimeout(() => pollRef.current(), delay);
    }, []);

    const show = useCallback((next: AutomationStatus) => {
        if (!activeRef.current) return;
        setStatus(next);
        setLoadError(null);
        // Keep the sync pill and banner elsewhere in the app in step.
        publishSyncStatus(next);
        failuresRef.current = 0;

        if (lastStateRef.current === 'ingesting' && next.state === 'completed') setDataUpdated(true);
        lastStateRef.current = next.state;

        const key = `${next.state}|${next.message}`;
        if (key !== lastLogKeyRef.current) {
            lastLogKeyRef.current = key;
            const text = next.message || stateInfo(next).label;
            setLog(prev => [...prev.slice(-(MAX_LOG_ENTRIES - 1)), { at: new Date(), text }]);
        }

        if (needsPolling(next)) schedule(POLL_INTERVAL_MS);
        else window.clearTimeout(timerRef.current);
    }, [schedule]);

    const refresh = useCallback(async () => {
        const epoch = epochRef.current;
        try {
            const next = await api.getAutomationStatus();
            if (epoch === epochRef.current) show(next);
        } catch (err) {
            if (!activeRef.current || epoch !== epochRef.current) return;
            if (isRetryableError(err)) {
                // Server unreachable or erroring: keep trying, backing off.
                failuresRef.current += 1;
                setLoadError(errorMessage(err));
                schedule(Math.min(POLL_INTERVAL_MS * 2 ** failuresRef.current, MAX_POLL_BACKOFF_MS));
            } else {
                window.clearTimeout(timerRef.current);
                // 401 is handled by the auth gate.
                if (!(err instanceof ApiError && err.status === 401)) setLoadError(errorMessage(err));
            }
        }
    }, [schedule, show]);

    /** Show the payload an action returned; it supersedes any poll still in flight. */
    const applyResult = useCallback((next: AutomationStatus) => {
        epochRef.current += 1;
        setDataUpdated(false);
        show(next);
    }, [show]);

    useEffect(() => {
        pollRef.current = () => void refresh();
    }, [refresh]);

    // Initial load (via the ref: state is only set once the request settles); stop polling on unmount.
    useEffect(() => {
        activeRef.current = true;
        pollRef.current();
        return () => {
            activeRef.current = false;
            window.clearTimeout(timerRef.current);
        };
    }, []);

    return { status, loadError, log, dataUpdated, refresh, applyResult };
}

type PendingOp = 'save' | 'login' | 'otp' | 'resend' | 'sync' | 'download' | 'clear';

interface ConfigForm {
    email: string;
    schedule_time: string;
    is_active: boolean;
    headless: boolean;
}

const CONFIG_KEYS: (keyof ConfigForm)[] = ['email', 'schedule_time', 'is_active', 'headless'];
const EMAIL_RE = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;
const TIME_RE = /^([01]\d|2[0-3]):[0-5]\d$/;

function uploadErrorMessage(err: unknown): string {
    if (err instanceof ApiError) {
        // Only echo details the server wrote itself, not our generic "Request failed (413)".
        const detail = err.detail && !err.detail.startsWith('Request failed') ? ` (${err.detail})` : '';
        if (err.status === 400) {
            return `That file couldn't be imported. Make sure it's the ZIP you downloaded from Oura.${detail}`;
        }
        if (err.status === 413) return `That file is too large to upload.${detail}`;
    }
    return errorMessage(err, 'Upload failed.');
}

function SyncTab() {
    const { status, loadError, log, dataUpdated, refresh, applyResult } = useAutomationStatus();
    const [pending, setPending] = useState<PendingOp | null>(null);
    const [notice, setNotice] = useState<Notice | null>(null);
    const [draft, setDraft] = useState<Partial<ConfigForm>>({});
    const [otp, setOtp] = useState('');

    const [uploading, setUploading] = useState<string | null>(null);
    const [uploadNotice, setUploadNotice] = useState<Notice | null>(null);
    const fileInputRef = useRef<HTMLInputElement>(null);

    // The form shows the server's values, overlaid with whatever the user has edited.
    const saved: ConfigForm = {
        email: status?.email ?? '',
        schedule_time: status?.schedule_time || '09:00',
        is_active: status?.is_active ?? true,
        headless: status?.headless ?? true,
    };
    const form: ConfigForm = { ...saved, ...draft };
    const changes: AutomationConfigUpdate = {};
    for (const key of CONFIG_KEYS) {
        if (draft[key] !== undefined && draft[key] !== saved[key]) {
            Object.assign(changes, { [key]: draft[key] });
        }
    }
    const dirty = Object.keys(changes).length > 0;

    const actionsLocked = !status || status.busy || pending !== null;
    const otpSentParsed = status?.otp_requested_at ? parseISO(status.otp_requested_at) : null;
    const otpSentAt = otpSentParsed && isValid(otpSentParsed) ? otpSentParsed : null;

    const editField = <K extends keyof ConfigForm>(key: K, value: ConfigForm[K]) => {
        setDraft(prev => ({ ...prev, [key]: value }));
    };

    /** Runs an automation call, shows its payload and turns HTTP errors into a notice. */
    const run = async (op: PendingOp, call: () => Promise<AutomationStatus>): Promise<AutomationStatus | null> => {
        setPending(op);
        setNotice(null);
        try {
            const next = await call();
            applyResult(next);
            return next;
        } catch (err) {
            if (err instanceof ApiError && err.status === 409) {
                setNotice({ kind: 'info', text: 'A sync is already running. Its progress is shown above.' });
                void refresh();
            } else if (!(err instanceof ApiError && err.status === 401)) {
                setNotice({ kind: 'error', text: errorMessage(err) });
            }
            return null;
        } finally {
            setPending(null);
        }
    };

    const handleSaveConfig = async (e: FormEvent<HTMLFormElement>) => {
        e.preventDefault();
        if (!dirty) return;
        if (changes.email !== undefined && changes.email.trim() && !EMAIL_RE.test(changes.email.trim())) {
            setNotice({ kind: 'error', text: 'Enter a valid email address.' });
            return;
        }
        if (changes.schedule_time !== undefined && !TIME_RE.test(changes.schedule_time)) {
            setNotice({ kind: 'error', text: 'Enter the daily sync time as HH:MM.' });
            return;
        }
        const update = changes.email !== undefined ? { ...changes, email: changes.email.trim() } : changes;
        const next = await run('save', () => api.updateAutomationConfig(update));
        if (next) {
            setDraft({});
            setNotice({ kind: 'success', text: 'Sync settings saved.' });
        }
    };

    const handleLogin = async () => {
        const email = form.email.trim();
        if (email && !EMAIL_RE.test(email)) {
            setNotice({ kind: 'error', text: 'Enter a valid email address.' });
            return;
        }
        // The login request only returns once Oura answered; poll meanwhile to show progress.
        const kick = window.setTimeout(() => void refresh(), 1500);
        const next = await run('login', () => api.login(email || undefined));
        window.clearTimeout(kick);
        if (next?.state === 'completed') {
            setNotice({ kind: 'success', text: 'Signed in to Oura.' });
        }
    };

    const handleSubmitOtp = async (e: FormEvent<HTMLFormElement>) => {
        e.preventDefault();
        const code = otp.trim();
        if (!code) return;
        // No `resume`: the server continues whatever was interrupted (pending_action).
        const next = await run('otp', () => api.submitOtp(code));
        if (next && next.state !== 'otp_required') setOtp('');
        if (next?.state === 'otp_required') {
            setNotice({ kind: 'error', text: "That code wasn't accepted. Check the latest email from Oura and try again." });
        }
    };

    const handleSync = async () => {
        const next = await run('sync', api.sync);
        if (next?.busy) {
            setNotice({ kind: 'info', text: 'Sync started. Oura can take a while to prepare the export; you can close this panel.' });
        }
    };

    const handleSendNewCode = async () => {
        setOtp('');
        const next = await run('resend', api.sendNewCode);
        if (next) setNotice({ kind: 'info', text: 'Asking Oura for a new code. Check your email in a minute.' });
    };

    const handleDownload = async () => {
        const next = await run('download', api.downloadLatest);
        if (next?.busy) setNotice({ kind: 'info', text: 'Downloading your latest Oura export…' });
    };

    const handleClearSession = async () => {
        if (!window.confirm("Clear the saved Oura login? You'll need to sign in to Oura again (with a new email code) before the next sync.")) return;
        const next = await run('clear', api.clearSession);
        if (next) setNotice({ kind: 'success', text: 'Oura session cleared.' });
    };

    const handleFileChange = async (event: ChangeEvent<HTMLInputElement>) => {
        const input = event.target;
        const file = input.files?.[0];
        input.value = '';
        if (!file) return;

        setUploadNotice(null);
        if (!file.name.toLowerCase().endsWith('.zip')) {
            setUploadNotice({ kind: 'error', text: 'Choose the .zip file you downloaded from Oura.' });
            return;
        }

        setUploading(file.name);
        try {
            const data = await api.uploadZip(file);
            setUploadNotice({ kind: 'success', text: data?.message || 'Import complete.' });
        } catch (err) {
            if (!(err instanceof ApiError && err.status === 401)) {
                setUploadNotice({ kind: 'error', text: uploadErrorMessage(err) });
            }
        } finally {
            setUploading(null);
        }
    };

    const info = status ? stateInfo(status) : STATE_INFO.idle;
    const lastRun = formatWhen(status?.last_run ?? null);
    const nextRun = formatWhen(status?.next_run ?? null);
    const toneColor = TONE_COLOR[info.tone];

    const statusSection = (
        <Section title="Status">
            {!status ? (
                loadError ? (
                    <NoticeAlert notice={{ kind: 'error', text: `Couldn't load sync status: ${loadError}` }} />
                ) : (
                    <div className="flex items-center gap-2 rounded-2xl border border-white/[0.06] bg-white/[0.03] p-4 text-sm text-glow-muted">
                        <Loader2 className="h-4 w-4 animate-spin" /> Loading status…
                    </div>
                )
            ) : (
                <div className="space-y-4 rounded-2xl border border-white/[0.06] bg-white/[0.03] p-4" aria-live="polite">
                    <div className="flex items-start gap-3">
                        <span className="relative mt-1 flex h-3 w-3 shrink-0 items-center justify-center" aria-hidden="true">
                            {info.tone === 'progress' && (
                                <span className="absolute inset-0 animate-ping rounded-full opacity-60 motion-reduce:animate-none" style={{ background: toneColor }} />
                            )}
                            <span className="relative h-2.5 w-2.5 rounded-full" style={{ background: toneColor, boxShadow: `0 0 10px ${toneColor}` }} />
                        </span>
                        <div className="min-w-0 flex-1 space-y-0.5">
                            <p className="text-[15px] font-semibold text-glow-text">{info.label}</p>
                            {status.message && status.message !== info.label && (
                                <p className="break-words text-sm text-glow-muted">{status.message}</p>
                            )}
                        </div>
                        {status.busy && <Loader2 className="mt-0.5 h-4 w-4 shrink-0 animate-spin text-glow-accent" aria-label="Working" />}
                    </div>

                    <dl className="grid grid-cols-[auto_1fr] gap-x-4 gap-y-1.5 border-t border-white/[0.06] pt-3 text-[13px]">
                        <dt className="text-glow-muted">Last sync</dt>
                        <dd className="break-words tabular-nums text-glow-text">{lastRun ?? 'Never'}</dd>
                        <dt className="text-glow-muted">Next sync</dt>
                        <dd className="break-words tabular-nums text-glow-text">
                            {status.is_active ? (nextRun ?? 'Not scheduled') : 'Auto-sync is off'}
                        </dd>
                    </dl>

                    {status.last_error && (
                        <p className="break-words rounded-xl border border-glow-bad/25 bg-glow-bad/[0.08] px-3 py-2 text-xs text-[#fca5a5]">
                            <span className="font-semibold">Last error:</span> {status.last_error}
                        </p>
                    )}

                    {loadError && (
                        <p className="text-xs text-glow-muted">Connection problem ({loadError}). Retrying…</p>
                    )}

                    {dataUpdated && (
                        <Button variant="secondary" className="h-11 w-full" onClick={() => window.location.reload()}>
                            <RefreshCw /> Reload to see new data
                        </Button>
                    )}
                </div>
            )}

            {notice && <NoticeAlert notice={notice} />}
        </Section>
    );

    const otpSection = status?.state === 'otp_required' && (
        <GlassCard
            as="form"
            glow="sleep"
            onSubmit={handleSubmitOtp}
            noValidate
            className="space-y-4 p-5 sm:p-6"
        >
            <div className="flex items-start gap-3">
                <span
                    className="flex h-10 w-10 shrink-0 items-center justify-center rounded-full bg-glow-accent/15 text-glow-accent shadow-[inset_0_0_0_1px_rgba(139,124,255,0.3)]"
                    aria-hidden="true"
                >
                    <KeyRound className="h-5 w-5" />
                </span>
                <div className="space-y-1">
                    <p className="text-[15px] font-semibold text-glow-text">Enter the code from Oura</p>
                    <p className="text-[13px] leading-relaxed text-glow-muted">
                        Oura emailed a one-time code to {status.email || 'your email address'}.
                        {status.pending_action && status.pending_action !== 'login' &&
                            ` Once it's verified, the ${ACTION_LABEL[status.pending_action] ?? status.pending_action} will continue.`}
                    </p>
                </div>
            </div>
            <Label htmlFor="oura-otp" className="sr-only">Verification code</Label>
            <Input
                id="oura-otp"
                name="otp"
                inputMode="numeric"
                autoComplete="one-time-code"
                autoFocus
                placeholder="Verification code"
                maxLength={12}
                value={otp}
                onChange={e => setOtp(e.target.value.replace(/\s+/g, ''))}
                className="h-14 rounded-2xl text-center font-mono text-xl tracking-[0.3em] placeholder:font-sans placeholder:text-sm placeholder:tracking-normal md:text-xl"
            />
            <Button type="submit" className="h-12 w-full text-[15px]" disabled={!otp.trim() || pending !== null}>
                {pending === 'otp' && <Loader2 className="animate-spin" />}
                Verify code
            </Button>
            <div className="flex flex-wrap items-center justify-center gap-x-2 text-[13px] text-glow-muted">
                {otpSentAt && <span>Code sent at {format(otpSentAt, 'p')}.</span>}
                <Button
                    type="button"
                    variant="link"
                    className="h-11 px-1 text-[13px]"
                    onClick={handleSendNewCode}
                    disabled={pending !== null}
                >
                    {pending === 'resend' && <Loader2 className="animate-spin" />}
                    Send a new code
                </Button>
            </div>
        </GlassCard>
    );

    const loginRetrySection = status && status.state !== 'otp_required' && status.login_retry_action && (
        <GlassCard glow="sleep" className="space-y-4 p-5 sm:p-6">
            <div className="flex items-start gap-3">
                <span
                    className="flex h-10 w-10 shrink-0 items-center justify-center rounded-full bg-glow-accent/15 text-glow-accent shadow-[inset_0_0_0_1px_rgba(139,124,255,0.3)]"
                    aria-hidden="true"
                >
                    <KeyRound className="h-5 w-5" />
                </span>
                <div className="space-y-1">
                    <p className="text-[15px] font-semibold text-glow-text">Oura needs a new login code</p>
                    <p className="text-[13px] leading-relaxed text-glow-muted">
                        {status.message || "The last code wasn't entered in time, so syncing is paused."}
                    </p>
                </div>
            </div>
            <Button className="h-12 w-full text-[15px]" onClick={handleSendNewCode} disabled={actionsLocked}>
                {pending === 'resend' && <Loader2 className="animate-spin" />}
                Send a new code
            </Button>
        </GlassCard>
    );

    const actionsSection = (
        <Section title="Sync">
            <Button className="h-12 w-full text-[15px]" onClick={handleSync} disabled={actionsLocked}>
                {pending === 'sync' ? <Loader2 className="animate-spin" /> : <RefreshCw />}
                Sync now
            </Button>
            <div className="grid grid-cols-1 gap-2 sm:grid-cols-2 xl:grid-cols-1 2xl:grid-cols-2">
                <Button variant="outline" className="h-11" onClick={handleDownload} disabled={actionsLocked}>
                    {pending === 'download' ? <Loader2 className="animate-spin" /> : <Download />}
                    Download latest export
                </Button>
                <Button variant="outline" className="h-11" onClick={handleLogin} disabled={actionsLocked || !form.email.trim()}>
                    {pending === 'login' ? <Loader2 className="animate-spin" /> : <LogIn />}
                    {pending === 'login' ? 'Signing in…' : 'Sign in to Oura'}
                </Button>
            </div>
            <p className="text-xs leading-relaxed text-glow-muted">
                <span className="font-medium text-glow-text">Sync now</span> asks Oura for a fresh export, waits for it, then imports it.{' '}
                <span className="font-medium text-glow-text">Download latest export</span> imports the newest export Oura already has.
            </p>
        </Section>
    );

    const scheduleSection = (
        <Section as="form" title="Automatic sync" onSubmit={handleSaveConfig} noValidate>
            <div className="space-y-2">
                <Label htmlFor="oura-email">Oura account email</Label>
                <Input
                    id="oura-email"
                    name="email"
                    type="email"
                    inputMode="email"
                    autoComplete="email"
                    autoCapitalize="none"
                    spellCheck={false}
                    placeholder="you@example.com"
                    value={form.email}
                    onChange={e => editField('email', e.target.value)}
                    disabled={!status}
                    className="h-11"
                />
            </div>

            <div className="space-y-2">
                <Label htmlFor="sync-time">Daily sync time</Label>
                <Input
                    id="sync-time"
                    name="schedule_time"
                    type="time"
                    value={form.schedule_time}
                    onChange={e => editField('schedule_time', e.target.value)}
                    disabled={!status}
                    className="h-11 tabular-nums"
                />
                <p className="text-xs text-glow-muted">Uses the clock of the computer running Cracked Oura.</p>
            </div>

            <div className="divide-y divide-white/[0.06] rounded-2xl border border-white/[0.06] bg-white/[0.02]">
                <div className="flex min-h-[64px] items-center justify-between gap-4 px-4 py-3">
                    <div className="space-y-1">
                        <Label htmlFor="auto-sync">Sync automatically every day</Label>
                        <p className="text-xs text-glow-muted">Runs at the time above.</p>
                    </div>
                    <Switch
                        id="auto-sync"
                        checked={form.is_active}
                        onCheckedChange={checked => editField('is_active', checked)}
                        disabled={!status}
                    />
                </div>

                <div className="flex min-h-[64px] items-center justify-between gap-4 px-4 py-3">
                    <div className="space-y-1">
                        <Label htmlFor="headless">Run browser in background</Label>
                        <p className="text-xs text-glow-muted">Turn off to watch the browser window while it signs in.</p>
                    </div>
                    <Switch
                        id="headless"
                        checked={form.headless}
                        onCheckedChange={checked => editField('headless', checked)}
                        disabled={!status}
                    />
                </div>
            </div>

            <div className="flex items-center gap-3">
                <Button type="submit" variant={dirty ? 'default' : 'outline'} className="h-11 flex-1" disabled={!dirty || pending !== null}>
                    {pending === 'save' && <Loader2 className="animate-spin" />}
                    Save settings
                </Button>
                {dirty && (
                    <Button type="button" variant="ghost" className="h-11" onClick={() => setDraft({})} disabled={pending !== null}>
                        Discard
                    </Button>
                )}
            </div>
        </Section>
    );

    const importSection = (
        <Section title="Manual import">
            <p className="text-xs leading-relaxed text-glow-muted">
                Already have an export? Upload the ZIP file you downloaded from Oura.
            </p>
            <input
                ref={fileInputRef}
                type="file"
                accept=".zip,application/zip,application/x-zip-compressed"
                className="hidden"
                onChange={handleFileChange}
                aria-hidden="true"
                tabIndex={-1}
            />
            <Button
                variant="outline"
                className="h-11 w-full"
                onClick={() => fileInputRef.current?.click()}
                disabled={uploading !== null}
            >
                {uploading ? <Loader2 className="animate-spin" /> : <FileArchive />}
                {uploading ? 'Uploading and importing…' : 'Choose ZIP file'}
            </Button>
            {uploading && (
                <p className="break-all text-xs text-glow-muted">
                    {uploading}: keep this page open until the import finishes.
                </p>
            )}
            {uploadNotice && (
                <NoticeAlert notice={uploadNotice}>
                    {uploadNotice.kind === 'success' && (
                        <Button variant="link" className="ml-1 h-auto p-0 text-sm" onClick={() => window.location.reload()}>
                            Reload dashboard
                        </Button>
                    )}
                </NoticeAlert>
            )}
        </Section>
    );

    const activitySection = log.length > 0 && (
        <Section title="Activity">
            <ol className="max-h-44 space-y-1 overflow-y-auto overscroll-contain rounded-xl border border-white/[0.06] bg-black/20 p-3 font-mono text-xs text-glow-muted">
                {log.map((entry, i) => (
                    <li key={i} className="break-words">
                        <span className="text-glow-faint">[{entry.at.toLocaleTimeString()}]</span> {entry.text}
                    </li>
                ))}
            </ol>
        </Section>
    );

    const sessionSection = (
        <Section title="Oura session">
            <p className="text-xs leading-relaxed text-glow-muted">
                Cracked Oura keeps you signed in to Oura so daily syncs don't need a new email code. Clear it to sign out of Oura on this server.
            </p>
            <Button
                variant="outline"
                className="h-11 w-full border-glow-bad/35 text-[#fca5a5] hover:border-glow-bad/60 hover:bg-glow-bad/10 hover:text-[#fecaca]"
                onClick={handleClearSession}
                disabled={actionsLocked}
            >
                {pending === 'clear' ? <Loader2 className="animate-spin" /> : <Trash2 />}
                Clear Oura session
            </Button>
        </Section>
    );

    return (
        <Columns
            left={
                <>
                    {statusSection}
                    {otpSection}
                    {loginRetrySection}
                    {actionsSection}
                    {activitySection}
                </>
            }
            right={
                <>
                    {scheduleSection}
                    {importSection}
                    {sessionSection}
                </>
            }
        />
    );
}

// -----------------------------------------------------------------------------
// Layout tab: export/import the dashboard configuration
// -----------------------------------------------------------------------------

function isRecord(value: unknown): value is Record<string, unknown> {
    return !!value && typeof value === 'object' && !Array.isArray(value);
}

function LayoutTab() {
    const [layoutJson, setLayoutJson] = useState('');
    const [notice, setNotice] = useState<Notice | null>(null);
    const [busy, setBusy] = useState(false);

    const handleCopy = async () => {
        setNotice(null);
        let json: string;
        try {
            json = JSON.stringify(await api.getLayout(), null, 2);
        } catch (err) {
            setNotice({ kind: 'error', text: `Couldn't load the layout: ${errorMessage(err)}` });
            return;
        }
        try {
            // The Clipboard API only exists in secure contexts (https or localhost).
            await navigator.clipboard.writeText(json);
            setNotice({ kind: 'success', text: 'Layout copied to clipboard.' });
        } catch {
            setLayoutJson(json);
            setNotice({ kind: 'info', text: "Clipboard isn't available here, so the layout was put in the box below. Select it and copy it manually." });
        }
    };

    const handleImport = async () => {
        if (!layoutJson.trim()) return;
        setNotice(null);

        let payload: unknown;
        try {
            payload = JSON.parse(layoutJson);
        } catch (err) {
            setNotice({ kind: 'error', text: `Import failed: invalid JSON (${errorMessage(err)}).` });
            return;
        }
        // Handle case where export is wrapped in "dashboard" key
        if (isRecord(payload) && isRecord(payload.dashboard) && payload.dashboard.dashboards) {
            payload = payload.dashboard;
        }
        if (!isRecord(payload) || (!payload.dashboards && !payload.widgets)) {
            setNotice({ kind: 'error', text: "Invalid layout: it must contain a 'dashboards' or 'widgets' property." });
            return;
        }

        setBusy(true);
        try {
            await api.saveLayout(payload as DashboardConfig);
            setNotice({ kind: 'success', text: 'Layout imported. Reloading…' });
            setLayoutJson('');
            window.setTimeout(() => window.location.reload(), 600);
        } catch (err) {
            setNotice({ kind: 'error', text: `Import failed: ${errorMessage(err)}` });
            setBusy(false);
        }
    };

    return (
        <div className="max-w-2xl space-y-4 md:space-y-5">
            <Section title="Back up your dashboards">
                <p className="text-xs leading-relaxed text-glow-muted">
                    Copies every Trends dashboard (widgets and layout) as JSON, so you can keep a backup or move it to another server.
                </p>
                <Button variant="outline" className="h-11 w-full" onClick={handleCopy} disabled={busy}>
                    <Copy /> Copy layout to clipboard
                </Button>
            </Section>

            <Section title="Import layout">
                <div className="space-y-2">
                    <Label htmlFor="import-layout-area" className="sr-only">Layout JSON</Label>
                    <textarea
                        id="import-layout-area"
                        placeholder="Paste layout JSON here…"
                        value={layoutJson}
                        onChange={e => setLayoutJson(e.target.value)}
                        spellCheck={false}
                        className="flex min-h-[160px] w-full rounded-xl border border-white/[0.10] bg-black/20 px-3.5 py-3 font-mono text-xs text-glow-text shadow-[inset_0_1px_2px_rgba(0,0,0,0.3)] transition-[border-color,box-shadow] placeholder:text-glow-faint hover:border-white/[0.16] focus-visible:border-glow-accent/70 focus-visible:outline-none focus-visible:ring-4 focus-visible:ring-glow-accent/20 disabled:cursor-not-allowed disabled:opacity-50"
                    />
                    <Button variant="outline" className="h-11 w-full" onClick={handleImport} disabled={busy || !layoutJson.trim()}>
                        {busy ? <Loader2 className="animate-spin" /> : <Upload />}
                        Import layout
                    </Button>
                    <p className="text-xs text-glow-muted">Importing replaces your dashboards and reloads the page.</p>
                </div>

                {notice && <NoticeAlert notice={notice} />}
            </Section>
        </div>
    );
}

// -----------------------------------------------------------------------------
// Account tab: web sign-in for this app (not the Oura account)
// -----------------------------------------------------------------------------

function AccountTab() {
    const auth = useAuth();
    const method = auth?.status.method ?? null;
    const [loggingOut, setLoggingOut] = useState(false);
    const [notice, setNotice] = useState<Notice | null>(null);

    const handleLogout = async () => {
        setLoggingOut(true);
        setNotice(null);
        try {
            await logout();
            // The auth gate now swaps to the login screen and unmounts this panel.
        } catch (err) {
            setNotice({ kind: 'error', text: `Couldn't log out: ${errorMessage(err)}` });
            setLoggingOut(false);
        }
    };

    const handleClearChat = () => {
        if (!window.confirm('Delete the chat history stored in this browser?')) return;
        clearStoredChatHistory();
        setNotice({ kind: 'success', text: 'Chat history cleared.' });
    };

    return (
        <Columns
            left={
                <>
                    <Section title="Signed in">
                        <div className="flex items-start gap-3 rounded-2xl border border-white/[0.06] bg-white/[0.03] p-4 text-sm">
                            <span
                                className="flex h-9 w-9 shrink-0 items-center justify-center rounded-full bg-glow-good/15 text-glow-good"
                                aria-hidden="true"
                            >
                                <ShieldCheck className="h-5 w-5" />
                            </span>
                            <p className="pt-1.5 text-glow-muted">
                                {method === 'token'
                                    ? 'Signed in automatically by the Cracked Oura desktop app. No password is needed on this device.'
                                    : 'Signed in with your Cracked Oura password on this device.'}
                            </p>
                        </div>
                        {notice && <NoticeAlert notice={notice} />}
                        {method !== 'token' && (
                            <div className="space-y-2 pt-1">
                                <Button variant="outline" className="h-11 w-full" onClick={handleLogout} disabled={loggingOut}>
                                    {loggingOut ? <Loader2 className="animate-spin" /> : <LogOut />}
                                    Log out
                                </Button>
                                <p className="text-xs text-glow-muted">Signs this device out and removes its chat history.</p>
                            </div>
                        )}
                    </Section>

                    <Section title="Privacy">
                        <p className="text-xs leading-relaxed text-glow-muted">
                            Advisor chat history is stored in this browser so it survives reloads. It's deleted when you log out.
                        </p>
                        <Button variant="outline" className="h-11 w-full" onClick={handleClearChat}>
                            <Trash2 /> Clear chat history
                        </Button>
                    </Section>
                </>
            }
            right={method === 'session' ? <ChangePasswordForm /> : null}
        />
    );
}

function changePasswordErrorMessage(err: unknown): string {
    if (err instanceof ApiError) {
        if (err.status === 401 || err.status === 403) return 'Your current password is incorrect.';
        if (err.status === 429) return 'Too many attempts. Please wait a few minutes and try again.';
    }
    return errorMessage(err, "Couldn't change the password.");
}

function ChangePasswordForm() {
    const [current, setCurrent] = useState('');
    const [next, setNext] = useState('');
    const [confirm, setConfirm] = useState('');
    const [submitting, setSubmitting] = useState(false);
    const [notice, setNotice] = useState<Notice | null>(null);

    const longEnough = next.length >= MIN_PASSWORD_LENGTH;
    const matches = confirm.length > 0 && confirm === next;
    const canSubmit = current.length > 0 && longEnough && matches && !submitting;

    const handleSubmit = async (e: FormEvent<HTMLFormElement>) => {
        e.preventDefault();
        if (!canSubmit) return;
        setSubmitting(true);
        setNotice(null);
        try {
            await api.changePassword(current, next);
            setCurrent('');
            setNext('');
            setConfirm('');
            setNotice({ kind: 'success', text: 'Password changed. Other devices have been signed out.' });
        } catch (err) {
            setNotice({ kind: 'error', text: changePasswordErrorMessage(err) });
        } finally {
            setSubmitting(false);
        }
    };

    return (
        <Section as="form" title="Change password" onSubmit={handleSubmit} noValidate>
            <HiddenUsername />
            <div className="space-y-2">
                <Label htmlFor="current-password">Current password</Label>
                <PasswordInput
                    id="current-password"
                    name="current-password"
                    autoComplete="current-password"
                    value={current}
                    onChange={e => setCurrent(e.target.value)}
                    readOnly={submitting}
                    className="h-11"
                />
            </div>
            <div className="space-y-2">
                <Label htmlFor="new-password">New password</Label>
                <PasswordInput
                    id="new-password"
                    name="new-password"
                    autoComplete="new-password"
                    minLength={MIN_PASSWORD_LENGTH}
                    value={next}
                    onChange={e => setNext(e.target.value)}
                    readOnly={submitting}
                    className="h-11"
                    aria-describedby="new-password-hint"
                />
                <p id="new-password-hint" className={cn('text-xs', next && !longEnough ? 'text-[#fca5a5]' : 'text-glow-muted')}>
                    At least {MIN_PASSWORD_LENGTH} characters.
                </p>
            </div>
            <div className="space-y-2">
                <Label htmlFor="confirm-new-password">Confirm new password</Label>
                <PasswordInput
                    id="confirm-new-password"
                    name="confirm-new-password"
                    autoComplete="new-password"
                    value={confirm}
                    onChange={e => setConfirm(e.target.value)}
                    readOnly={submitting}
                    className="h-11"
                    aria-invalid={confirm.length > 0 && !matches ? true : undefined}
                />
                {confirm.length > 0 && !matches && (
                    <p className="text-xs text-[#fca5a5]">Passwords don't match.</p>
                )}
            </div>
            <Button type="submit" className="h-11 w-full" disabled={!canSubmit}>
                {submitting && <Loader2 className="animate-spin" />}
                Change password
            </Button>
            {notice && <NoticeAlert notice={notice} />}
        </Section>
    );
}
