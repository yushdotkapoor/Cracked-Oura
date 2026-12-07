import type {
    AuthStatus,
    AutomationConfigUpdate,
    AutomationStatus,
    DashboardConfig,
    DayData,
    MessageResponse,
    OkResponse,
    OtpResume,
    QueryPoint,
    SchemaResponse,
} from '@/types/api';

export type { AutomationStatus } from '@/types/api';

/** Dispatched on `window` whenever the backend says the caller isn't authenticated. */
export const AUTH_REQUIRED_EVENT = 'cracked-oura:auth-required';

export interface AuthRequiredDetail {
    /** 'logout' when the user signed out on purpose; otherwise the session was lost. */
    reason?: 'logout' | 'unauthenticated';
}

export function notifyAuthRequired(detail: AuthRequiredDetail = { reason: 'unauthenticated' }) {
    window.dispatchEvent(new CustomEvent<AuthRequiredDetail>(AUTH_REQUIRED_EVENT, { detail }));
}

/**
 * Error thrown for any failed API call.
 * `status` is the HTTP status, or 0 when the server couldn't be reached at all.
 */
export class ApiError extends Error {
    readonly status: number;
    readonly detail: string;
    /** Seconds from a `Retry-After` header (e.g. login rate limiting), if any. */
    readonly retryAfter: number | null;

    constructor(status: number, detail: string, retryAfter: number | null = null) {
        super(detail);
        this.name = 'ApiError';
        this.status = status;
        this.detail = detail;
        this.retryAfter = retryAfter;
    }
}

/** True for failures worth retrying: server unreachable or a 5xx. Never for 4xx (incl. 401). */
export function isRetryableError(err: unknown): boolean {
    if (err instanceof ApiError) return err.status === 0 || err.status >= 500;
    return false;
}

export function isAbortError(err: unknown): boolean {
    return err instanceof DOMException && err.name === 'AbortError';
}

/** A message suitable for showing to the user. */
export function errorMessage(err: unknown, fallback = 'Something went wrong.'): string {
    if (err instanceof ApiError) return err.detail || fallback;
    if (err instanceof Error && err.message) return err.message;
    return fallback;
}

export interface RequestOptions {
    method?: 'GET' | 'POST' | 'PUT' | 'DELETE';
    /** JSON-serialised into the body. */
    json?: unknown;
    /** Sent as-is (multipart uploads). */
    body?: FormData;
    signal?: AbortSignal;
    /**
     * Set to false where a 401 means "wrong password" rather than "not signed in"
     * (login, change-password), so it doesn't kick the user back to the login screen.
     * A 401 with the generic "Not authenticated" detail still notifies.
     */
    notifyOn401?: boolean;
}

function detailFrom(payload: unknown, res: Response): string {
    if (payload && typeof payload === 'object' && 'detail' in payload) {
        const detail = (payload as { detail: unknown }).detail;
        if (typeof detail === 'string') return detail;
        // FastAPI validation errors: [{loc, msg, type}, ...]
        if (Array.isArray(detail)) {
            const msgs = detail
                .map(d => (d && typeof d === 'object' && 'msg' in d ? String((d as { msg: unknown }).msg) : ''))
                .filter(Boolean);
            if (msgs.length) return msgs.join('; ');
        }
    }
    if (typeof payload === 'string' && payload.trim() && payload.length < 300 && !payload.trimStart().startsWith('<')) {
        return payload.trim();
    }
    return `Request failed (${res.status}${res.statusText ? ` ${res.statusText}` : ''})`;
}

async function parseBody(res: Response): Promise<unknown> {
    if (res.status === 204) return undefined;
    const text = await res.text();
    if (!text) return undefined;
    if ((res.headers.get('content-type') || '').includes('application/json')) {
        try {
            return JSON.parse(text);
        } catch {
            return text;
        }
    }
    return text;
}

/** Single entry point for every backend call. Paths are relative (`/api/...`). */
export async function request<T>(path: string, options: RequestOptions = {}): Promise<T> {
    const { json, body, signal, notifyOn401 = true } = options;
    const method = options.method ?? (json !== undefined || body ? 'POST' : 'GET');

    const headers: Record<string, string> = { Accept: 'application/json' };
    let payload: BodyInit | undefined = body;
    if (json !== undefined) {
        headers['Content-Type'] = 'application/json';
        payload = JSON.stringify(json);
    }

    let res: Response;
    try {
        res = await fetch(path, { method, headers, body: payload, signal, credentials: 'same-origin' });
    } catch (err) {
        if (isAbortError(err)) throw err;
        throw new ApiError(0, 'Cannot reach the Cracked Oura server.');
    }

    let data: unknown;
    try {
        data = await parseBody(res);
    } catch (err) {
        if (isAbortError(err)) throw err;
        data = undefined;
    }

    if (!res.ok) {
        const detail = detailFrom(data, res);
        if (res.status === 401 && (notifyOn401 || detail === 'Not authenticated')) {
            notifyAuthRequired();
        }
        const retryAfterHeader = Number(res.headers.get('Retry-After'));
        throw new ApiError(res.status, detail, Number.isFinite(retryAfterHeader) && retryAfterHeader > 0 ? retryAfterHeader : null);
    }

    return data as T;
}

function getQuery<V = number>(path: string, startDate?: string, endDate?: string) {
    const params = new URLSearchParams({ path });
    if (startDate) params.append('start_date', startDate);
    if (endDate) params.append('end_date', endDate);
    return request<QueryPoint<V>[]>(`/api/query?${params.toString()}`);
}

export const api = {
    // --- Auth (web access to this app) ---
    getAuthStatus: (signal?: AbortSignal) =>
        request<AuthStatus>('/api/auth/status', { signal }),

    authLogin: (password: string) =>
        request<OkResponse>('/api/auth/login', { json: { password }, notifyOn401: false }),

    authSetup: (setupCode: string, password: string) =>
        request<OkResponse>('/api/auth/setup', { json: { setup_code: setupCode, password } }),

    authLogout: () =>
        request<OkResponse>('/api/auth/logout', { method: 'POST' }),

    changePassword: (currentPassword: string, newPassword: string) =>
        request<OkResponse>('/api/auth/change-password', {
            json: { current_password: currentPassword, new_password: newPassword },
            notifyOn401: false,
        }),

    // --- Oura automation & sync ---
    getAutomationStatus: (signal?: AbortSignal) =>
        request<AutomationStatus>('/api/automation/status', { signal }),

    updateAutomationConfig: (config: AutomationConfigUpdate) =>
        request<AutomationStatus>('/api/automation/config', { json: config }),

    /** Signs in to Oura. Resolves once the login finished: state is otp_required, completed or error. */
    login: (email?: string) =>
        request<AutomationStatus>('/api/automation/login', { json: email ? { email } : {} }),

    /** Omit `resume` to continue the server's `pending_action`. */
    submitOtp: (otp: string, resume?: OtpResume) =>
        request<AutomationStatus>('/api/automation/submit-otp', { json: resume ? { otp, resume } : { otp } }),

    /** Ask Oura for a fresh login code and resume the flow waiting for it (background). 409 if busy or nothing waits. */
    sendNewCode: () =>
        request<AutomationStatus>('/api/automation/send-new-code', { method: 'POST' }),

    /** Request a fresh export, wait for it, download and ingest (background). 409 if already running. */
    sync: () =>
        request<AutomationStatus>('/api/automation/sync', { method: 'POST' }),

    /** Download the most recent existing export and ingest it (background). 409 if already running. */
    downloadLatest: () =>
        request<AutomationStatus>('/api/automation/download-latest', { method: 'POST' }),

    clearSession: () =>
        request<AutomationStatus>('/api/automation/clear-session', { method: 'POST' }),

    uploadZip: (file: File) => {
        const formData = new FormData();
        formData.append('file', file);
        return request<MessageResponse>('/api/ingest/zip', { body: formData });
    },

    // --- Dashboard Data ---
    getDailyData: (date: string, options: { includeDetails?: boolean; signal?: AbortSignal } = {}) => {
        const query = options.includeDetails ? '?include_details=true' : '';
        return request<DayData>(`/api/days/${encodeURIComponent(date)}${query}`, { signal: options.signal });
    },

    getQuery,

    getSchema: () => request<SchemaResponse>('/api/schema'),

    getTrends: (metric: string, startDate: string, endDate: string) =>
        getQuery(metric, startDate, endDate),

    // --- Layout ---
    getLayout: () => request<DashboardConfig>('/api/dashboard'),

    saveLayout: (layout: DashboardConfig) =>
        request<MessageResponse>('/api/dashboard', { json: layout }),

    // The advisor has its own client: src/lib/advisor-api.ts.
};
