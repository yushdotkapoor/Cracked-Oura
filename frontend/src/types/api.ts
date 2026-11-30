// Shapes of the backend API (see the Phase 1 contract). Keep in sync with backend/src/api.
import type { Dashboard, WidgetInstance } from './index';

type JsonRecord = Record<string, unknown>;

// --- Auth ---------------------------------------------------------------------

export type AuthMethod = 'token' | 'session';

export interface AuthStatus {
    authenticated: boolean;
    method: AuthMethod | null;
    password_set: boolean;
    /** True until a password has been created (first-run setup). */
    setup_required: boolean;
}

export interface OkResponse {
    ok: boolean;
}

// --- Automation / sync --------------------------------------------------------

export type AutomationState =
    | 'idle'
    | 'preparing'
    | 'logging_in'
    | 'otp_required'
    | 'requesting_export'
    | 'waiting_for_export'
    | 'downloading'
    | 'ingesting'
    | 'completed'
    | 'error';

export type AutomationAction = 'sync' | 'download' | 'login';

/** What to do after a successful OTP: default (omitted) resumes `pending_action`. */
export type OtpResume = 'sync' | 'download' | 'none';

/** Returned by every /api/automation/* endpoint. */
export interface AutomationStatus {
    state: AutomationState;
    message: string;
    busy: boolean;
    pending_action: AutomationAction | null;
    /** ISO-8601 */
    last_run: string | null;
    /** ISO-8601 */
    next_run: string | null;
    last_error: string | null;
    email: string;
    /** "HH:MM", local time of the machine running the backend. */
    schedule_time: string;
    is_active: boolean;
    headless: boolean;
}

export interface AutomationConfigUpdate {
    email?: string;
    schedule_time?: string;
    is_active?: boolean;
    headless?: boolean;
}

export interface MessageResponse {
    message: string;
}

// --- Data ---------------------------------------------------------------------

export interface QueryPoint<V = number> {
    date: string;
    value: V;
}

export interface SchemaField {
    name: string;
    type?: string;
    is_json?: boolean;
}

export type SchemaResponse = Record<string, SchemaField[]>;

/** Response of GET /api/days/{date}. Domain objects are passed through to widgets as-is. */
export interface DayData {
    date: string;
    sleep?: (JsonRecord & {
        total_sleep_duration?: number | null;
        average_spo2?: number | null;
        breathing_disturbance_index?: number | null;
    }) | null;
    activity?: (JsonRecord & { steps?: number | null }) | null;
    readiness?: JsonRecord | null;
    resilience?: JsonRecord | null;
    cardiovascular_age?: JsonRecord | null;
    sleep_sessions?: (JsonRecord & { total_sleep_duration?: number | null })[];
    workouts?: JsonRecord[];
    meditation?: JsonRecord[];
    ring_battery?: JsonRecord[];
    /** Only present with include_details=true. */
    heart_rate?: JsonRecord[] | null;
    temperature?: JsonRecord[] | null;
    [key: string]: unknown;
}

// --- Dashboard ----------------------------------------------------------------

export interface DashboardConfig {
    dashboards?: Dashboard[];
    activeDashboardId?: string | null;
    /** Legacy single-dashboard format. */
    widgets?: WidgetInstance[];
    layout?: Dashboard['layout'];
}

// --- Advisor chat -------------------------------------------------------------

export interface AdvisorThought {
    step: number;
    type: string; // 'tool_call' | 'tool_result' | 'error'
    tool?: string;
    /** Tool input: named params, or a bare string for single-input tools. */
    params?: Record<string, unknown> | string;
    content?: string;
}

export interface ChatMessage {
    role: 'user' | 'assistant';
    content: string;
    thoughts?: AdvisorThought[];
}

export interface ChatResponse {
    response: string;
    thoughts?: AdvisorThought[];
}
