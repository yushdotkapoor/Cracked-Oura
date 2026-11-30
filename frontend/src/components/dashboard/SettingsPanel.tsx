import { useCallback, useEffect, useRef, useState, type ChangeEvent, type FormEvent, type ReactNode } from 'react';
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
    Mail,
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
import type { AutomationAction, AutomationConfigUpdate, AutomationState, AutomationStatus, DashboardConfig } from '@/types/api';

interface SettingsPanelProps {
    onClose: () => void;
}

type TabId = 'sync' | 'layout' | 'account';

const TABS: { id: TabId; label: string }[] = [
    { id: 'sync', label: 'Sync' },
    { id: 'layout', label: 'Layout' },
    { id: 'account', label: 'Account' },
];

export function SettingsPanel({ onClose }: SettingsPanelProps) {
    const [activeTab, setActiveTab] = useState<TabId>('sync');

    return (
        <div className="w-full md:w-[400px] h-full flex flex-col bg-card md:border-l">
            {/* Header */}
            <div className="flex items-center justify-between border-b px-4 py-3 sm:px-6">
                <h2 className="text-lg font-semibold">Settings</h2>
                <Button variant="ghost" size="icon" onClick={onClose} aria-label="Close settings">
                    <X className="h-5 w-5" />
                </Button>
            </div>

            {/* Tabs */}
            <div className="flex border-b" role="tablist" aria-label="Settings sections">
                {TABS.map(tab => (
                    <button
                        key={tab.id}
                        id={`settings-tab-${tab.id}`}
                        type="button"
                        role="tab"
                        aria-selected={activeTab === tab.id}
                        aria-controls={`settings-panel-${tab.id}`}
                        className={cn(
                            "flex-1 py-3 text-sm font-medium border-b-2 transition-colors",
                            activeTab === tab.id
                                ? "border-primary text-primary"
                                : "border-transparent text-muted-foreground hover:text-foreground"
                        )}
                        onClick={() => setActiveTab(tab.id)}
                    >
                        {tab.label}
                    </button>
                ))}
            </div>

            <div className="flex-1 overflow-y-auto overscroll-contain">
                {/* Tabs stay mounted so drafts, the OTP field and status polling survive switching. */}
                {TABS.map(tab => (
                    <div
                        key={tab.id}
                        id={`settings-panel-${tab.id}`}
                        role="tabpanel"
                        aria-labelledby={`settings-tab-${tab.id}`}
                        hidden={activeTab !== tab.id}
                        className="space-y-8 p-4 pb-10 sm:p-6"
                    >
                        {tab.id === 'sync' && <SyncTab />}
                        {tab.id === 'layout' && <LayoutTab />}
                        {tab.id === 'account' && <AccountTab />}
                    </div>
                ))}
            </div>
        </div>
    );
}

// -----------------------------------------------------------------------------
// Shared bits
// -----------------------------------------------------------------------------

type Notice = { kind: 'success' | 'error' | 'info'; text: string };

function SectionTitle({ children }: { children: ReactNode }) {
    return <h3 className="text-xs font-medium uppercase tracking-wider text-muted-foreground">{children}</h3>;
}

function NoticeAlert({ notice, children }: { notice: Notice; children?: ReactNode }) {
    const Icon = notice.kind === 'error' ? AlertCircle : notice.kind === 'success' ? CheckCircle2 : Info;
    return (
        <Alert
            variant={notice.kind === 'error' ? 'destructive' : 'default'}
            className={cn(
                'py-3',
                notice.kind === 'success' && 'border-green-500/40 [&>svg]:text-green-500',
                notice.kind === 'error' && 'dark:text-red-400 dark:[&>svg]:text-red-400',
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

const TONE_DOT: Record<Tone, string> = {
    neutral: 'bg-muted-foreground/60',
    progress: 'bg-amber-500 animate-pulse',
    attention: 'bg-blue-500',
    success: 'bg-green-500',
    error: 'bg-red-500',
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

type PendingOp = 'save' | 'login' | 'otp' | 'sync' | 'download' | 'clear';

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

    return (
        <>
            {/* Status */}
            <section className="space-y-3">
                <SectionTitle>Status</SectionTitle>
                {!status ? (
                    loadError ? (
                        <NoticeAlert notice={{ kind: 'error', text: `Couldn't load sync status: ${loadError}` }} />
                    ) : (
                        <div className="flex items-center gap-2 rounded-lg border p-4 text-sm text-muted-foreground">
                            <Loader2 className="h-4 w-4 animate-spin" /> Loading status…
                        </div>
                    )
                ) : (
                    <div className="space-y-3 rounded-lg border bg-secondary/30 p-4" aria-live="polite">
                        <div className="flex items-start gap-3">
                            <span className={cn('mt-1.5 h-2.5 w-2.5 shrink-0 rounded-full', TONE_DOT[info.tone])} aria-hidden="true" />
                            <div className="min-w-0 flex-1 space-y-0.5">
                                <p className="text-sm font-medium">{info.label}</p>
                                {status.message && status.message !== info.label && (
                                    <p className="break-words text-sm text-muted-foreground">{status.message}</p>
                                )}
                            </div>
                            {status.busy && <Loader2 className="mt-0.5 h-4 w-4 shrink-0 animate-spin text-muted-foreground" aria-label="Working" />}
                        </div>

                        <dl className="grid grid-cols-[auto_1fr] gap-x-3 gap-y-1 text-xs">
                            <dt className="text-muted-foreground">Last sync</dt>
                            <dd className="break-words">{lastRun ?? 'Never'}</dd>
                            <dt className="text-muted-foreground">Next sync</dt>
                            <dd className="break-words">
                                {status.is_active ? (nextRun ?? 'Not scheduled') : 'Auto-sync is off'}
                            </dd>
                        </dl>

                        {status.last_error && (
                            <p className="break-words rounded-md bg-destructive/10 px-3 py-2 text-xs text-destructive dark:text-red-400">
                                <span className="font-medium">Last error:</span> {status.last_error}
                            </p>
                        )}

                        {loadError && (
                            <p className="text-xs text-muted-foreground">Connection problem ({loadError}). Retrying…</p>
                        )}

                        {dataUpdated && (
                            <Button variant="outline" size="sm" className="w-full" onClick={() => window.location.reload()}>
                                <RefreshCw /> Reload dashboard to see new data
                            </Button>
                        )}
                    </div>
                )}

                {notice && <NoticeAlert notice={notice} />}
            </section>

            {/* OTP */}
            {status?.state === 'otp_required' && (
                <form onSubmit={handleSubmitOtp} className="space-y-3 rounded-lg border border-blue-500/40 bg-blue-500/5 p-4" noValidate>
                    <div className="flex items-start gap-3">
                        <Mail className="mt-0.5 h-5 w-5 shrink-0 text-blue-500" />
                        <div className="space-y-1">
                            <p className="text-sm font-medium">Enter the code from Oura</p>
                            <p className="text-xs text-muted-foreground">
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
                        className="h-12 text-center font-mono text-lg tracking-[0.25em] placeholder:font-sans placeholder:text-sm placeholder:tracking-normal md:text-lg"
                    />
                    <Button type="submit" className="h-11 w-full" disabled={!otp.trim() || pending !== null}>
                        {pending === 'otp' && <Loader2 className="animate-spin" />}
                        Verify code
                    </Button>
                </form>
            )}

            {/* Actions */}
            <section className="space-y-3">
                <SectionTitle>Sync</SectionTitle>
                <Button className="h-11 w-full" onClick={handleSync} disabled={actionsLocked}>
                    {pending === 'sync' ? <Loader2 className="animate-spin" /> : <RefreshCw />}
                    Sync now
                </Button>
                <div className="grid grid-cols-1 gap-2">
                    <Button variant="outline" className="h-11" onClick={handleDownload} disabled={actionsLocked}>
                        {pending === 'download' ? <Loader2 className="animate-spin" /> : <Download />}
                        Download latest export
                    </Button>
                    <Button variant="outline" className="h-11" onClick={handleLogin} disabled={actionsLocked || !form.email.trim()}>
                        {pending === 'login' ? <Loader2 className="animate-spin" /> : <LogIn />}
                        {pending === 'login' ? 'Signing in…' : 'Sign in to Oura'}
                    </Button>
                </div>
                <p className="text-xs leading-relaxed text-muted-foreground">
                    <span className="font-medium text-foreground/80">Sync now</span> asks Oura for a fresh export, waits for it, then imports it.{' '}
                    <span className="font-medium text-foreground/80">Download latest export</span> imports the newest export Oura already has.
                </p>
            </section>

            {/* Settings */}
            <form onSubmit={handleSaveConfig} className="space-y-4" noValidate>
                <SectionTitle>Automatic sync</SectionTitle>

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
                        className="h-11"
                    />
                    <p className="text-xs text-muted-foreground">Uses the clock of the computer running Cracked Oura.</p>
                </div>

                <div className="flex items-center justify-between gap-4 rounded-lg border p-3">
                    <div className="space-y-0.5">
                        <Label htmlFor="auto-sync">Sync automatically every day</Label>
                        <p className="text-xs text-muted-foreground">Runs at the time above.</p>
                    </div>
                    <Switch
                        id="auto-sync"
                        checked={form.is_active}
                        onCheckedChange={checked => editField('is_active', checked)}
                        disabled={!status}
                    />
                </div>

                <div className="flex items-center justify-between gap-4 rounded-lg border p-3">
                    <div className="space-y-0.5">
                        <Label htmlFor="headless">Run browser in background</Label>
                        <p className="text-xs text-muted-foreground">Turn off to watch the browser window while it signs in.</p>
                    </div>
                    <Switch
                        id="headless"
                        checked={form.headless}
                        onCheckedChange={checked => editField('headless', checked)}
                        disabled={!status}
                    />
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
            </form>

            {/* Manual import */}
            <section className="space-y-3">
                <SectionTitle>Manual import</SectionTitle>
                <p className="text-xs leading-relaxed text-muted-foreground">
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
                    <p className="break-all text-xs text-muted-foreground">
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
            </section>

            {/* Activity log */}
            {log.length > 0 && (
                <section className="space-y-3">
                    <SectionTitle>Activity</SectionTitle>
                    <ol className="max-h-40 space-y-1 overflow-y-auto rounded-md bg-muted/50 p-3 font-mono text-xs text-muted-foreground">
                        {log.map((entry, i) => (
                            <li key={i} className="break-words">
                                <span className="opacity-60">[{entry.at.toLocaleTimeString()}]</span> {entry.text}
                            </li>
                        ))}
                    </ol>
                </section>
            )}

            {/* Oura session */}
            <section className="space-y-3 border-t pt-6">
                <SectionTitle>Oura session</SectionTitle>
                <p className="text-xs leading-relaxed text-muted-foreground">
                    Cracked Oura keeps you signed in to Oura so daily syncs don't need a new email code. Clear it to sign out of Oura on this server.
                </p>
                <Button
                    variant="outline"
                    className="h-11 w-full border-destructive/50 text-destructive hover:bg-destructive/10 hover:text-destructive dark:text-red-400 dark:hover:text-red-400"
                    onClick={handleClearSession}
                    disabled={actionsLocked}
                >
                    {pending === 'clear' ? <Loader2 className="animate-spin" /> : <Trash2 />}
                    Clear Oura session
                </Button>
            </section>
        </>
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
        <section className="space-y-4">
            <SectionTitle>Layout actions</SectionTitle>

            <Button variant="outline" className="h-11 w-full" onClick={handleCopy} disabled={busy}>
                <Copy /> Copy layout to clipboard
            </Button>

            <div className="space-y-2">
                <Label htmlFor="import-layout-area">Import layout</Label>
                <textarea
                    id="import-layout-area"
                    placeholder="Paste layout JSON here..."
                    value={layoutJson}
                    onChange={e => setLayoutJson(e.target.value)}
                    spellCheck={false}
                    className="flex min-h-[150px] w-full rounded-md border border-input bg-transparent px-3 py-2 font-mono text-xs shadow-sm placeholder:text-muted-foreground focus-visible:outline-none focus-visible:ring-1 focus-visible:ring-ring disabled:cursor-not-allowed disabled:opacity-50"
                />
                <Button variant="outline" className="h-11 w-full" onClick={handleImport} disabled={busy || !layoutJson.trim()}>
                    {busy ? <Loader2 className="animate-spin" /> : <Upload />}
                    Import layout
                </Button>
                <p className="text-xs text-muted-foreground">Importing replaces your dashboards and reloads the page.</p>
            </div>

            {notice && <NoticeAlert notice={notice} />}
        </section>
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
        <>
            <section className="space-y-3">
                <SectionTitle>Signed in</SectionTitle>
                <div className="flex items-start gap-3 rounded-lg border p-4 text-sm">
                    <ShieldCheck className="mt-0.5 h-5 w-5 shrink-0 text-green-500" />
                    <p className="text-muted-foreground">
                        {method === 'token'
                            ? 'Signed in automatically by the Cracked Oura desktop app. No password is needed on this device.'
                            : 'Signed in with your Cracked Oura password on this device.'}
                    </p>
                </div>
                {notice && <NoticeAlert notice={notice} />}
            </section>

            {method === 'session' && <ChangePasswordForm />}

            <section className="space-y-3">
                <SectionTitle>Privacy</SectionTitle>
                <p className="text-xs leading-relaxed text-muted-foreground">
                    Advisor chat history is stored in this browser so it survives reloads. It's deleted when you log out.
                </p>
                <Button variant="outline" className="h-11 w-full" onClick={handleClearChat}>
                    <Trash2 /> Clear chat history
                </Button>
            </section>

            {method !== 'token' && (
                <section className="space-y-3 border-t pt-6">
                    <Button variant="outline" className="h-11 w-full" onClick={handleLogout} disabled={loggingOut}>
                        {loggingOut ? <Loader2 className="animate-spin" /> : <LogOut />}
                        Log out
                    </Button>
                    <p className="text-xs text-muted-foreground">Signs this device out and removes its chat history.</p>
                </section>
            )}
        </>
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
        <form onSubmit={handleSubmit} className="space-y-4" noValidate>
            <SectionTitle>Change password</SectionTitle>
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
                <p id="new-password-hint" className={cn('text-xs', next && !longEnough ? 'text-destructive dark:text-red-400' : 'text-muted-foreground')}>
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
                    <p className="text-xs text-destructive dark:text-red-400">Passwords don't match.</p>
                )}
            </div>
            <Button type="submit" className="h-11 w-full" disabled={!canSubmit}>
                {submitting && <Loader2 className="animate-spin" />}
                Change password
            </Button>
            {notice && <NoticeAlert notice={notice} />}
        </form>
    );
}
