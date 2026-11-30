/**
 * The advisor conversation: a small store outside React, so an answer keeps streaming while
 * you look at another page, and the history survives reloads (localStorage, this browser only).
 *
 *   const { turns, busy, send, stop, retry, newChat } = useChat();
 *
 * Chat history contains health data: it lives only in this browser and is wiped on logout and
 * by "Clear chat history" in Settings (clearStoredChatHistory).
 */
import { useSyncExternalStore } from 'react';
import { ApiError, isAbortError } from '@/lib/api';
import {
    streamAdvisorChat,
    toToolData,
    type AdvisorErrorCode,
    type ChatRequestMessage,
    type ToolData,
} from '@/lib/advisor-api';

// --- Types ----------------------------------------------------------------------------------

export interface ToolStep {
    id: string;
    name: string;
    args: Record<string, unknown>;
    state: 'running' | 'ok' | 'failed';
    summary?: string;
    data?: ToolData;
}

export interface UserTurn {
    id: string;
    role: 'user';
    content: string;
    createdAt: number;
}

export interface AssistantTurn {
    id: string;
    role: 'assistant';
    /** Markdown, growing while streaming. */
    content: string;
    createdAt: number;
    state: 'streaming' | 'done' | 'stopped' | 'error';
    /** Latest progress text from the server ("Asking gemma4:26b…"). */
    status?: string;
    steps: ToolStep[];
    model?: string | null;
    mode?: 'tools' | 'digest';
    durationMs?: number | null;
    error?: { code: AdvisorErrorCode; message: string };
    /** The question this answers (for Retry). */
    question: string;
}

export type ChatTurn = UserTurn | AssistantTurn;

/** Old name, kept for existing imports. */
export type Message = ChatTurn;

interface ChatState {
    turns: ChatTurn[];
    /** The assistant turn being streamed, if any. */
    activeId: string | null;
}

// --- Limits ---------------------------------------------------------------------------------

/** Messages of earlier conversation sent with a new question (the backend trims further). */
export const CONTEXT_MESSAGES = 10;
const CONTEXT_MESSAGE_CHARS = 6000;
/** Kept in memory / in storage. */
const MAX_TURNS = 80;
/** Rough cap on what goes into localStorage (UTF-16 chars). */
const MAX_STORED_CHARS = 300_000;
/** Assistant turns (newest) that keep their tool visuals in storage. */
const STORED_VISUAL_TURNS = 12;
/** Token text is applied in small batches so long answers stay smooth on phones. */
const TOKEN_FLUSH_MS = 40;

const STORAGE_KEY = 'cracked-oura:advisor-chat:v2';
/** Phase 1 chat history (plain role/content list); migrated once, always cleared. */
const LEGACY_STORAGE_KEY = 'oura_chat_history';
const CLEARED_EVENT = 'cracked-oura:chat-cleared';

// --- Persistence ----------------------------------------------------------------------------

function newId(prefix: string): string {
    const random = typeof crypto !== 'undefined' && 'randomUUID' in crypto
        ? crypto.randomUUID().slice(0, 8)
        : Math.random().toString(36).slice(2, 10);
    return `${prefix}-${Date.now().toString(36)}-${random}`;
}

function isRecord(v: unknown): v is Record<string, unknown> {
    return Boolean(v) && typeof v === 'object' && !Array.isArray(v);
}

function sanitizeTurn(raw: unknown): ChatTurn | null {
    if (!isRecord(raw) || typeof raw.content !== 'string') return null;
    const id = typeof raw.id === 'string' ? raw.id : newId(String(raw.role));
    const createdAt = typeof raw.createdAt === 'number' ? raw.createdAt : 0;
    if (raw.role === 'user') return { id, role: 'user', content: raw.content, createdAt };
    if (raw.role !== 'assistant') return null;
    const steps = Array.isArray(raw.steps)
        ? raw.steps.filter(isRecord).filter(s => typeof s.name === 'string').map((s): ToolStep => ({
            id: typeof s.id === 'string' ? s.id : newId('call'),
            name: s.name as string,
            args: isRecord(s.args) ? s.args : {},
            // A step still "running" was cut off by a reload.
            state: s.state === 'ok' ? 'ok' : 'failed',
            summary: typeof s.summary === 'string' ? s.summary : undefined,
            data: toToolData(s.data),
        }))
        : [];
    const state = raw.state === 'done' || raw.state === 'stopped' || raw.state === 'error' ? raw.state : 'stopped';
    return {
        id,
        role: 'assistant',
        content: raw.content,
        createdAt,
        state,
        steps,
        model: typeof raw.model === 'string' ? raw.model : null,
        mode: raw.mode === 'digest' ? 'digest' : 'tools',
        durationMs: typeof raw.durationMs === 'number' ? raw.durationMs : null,
        error: isRecord(raw.error) && typeof raw.error.message === 'string'
            ? { code: String(raw.error.code ?? 'failed') as AdvisorErrorCode, message: raw.error.message }
            : undefined,
        question: typeof raw.question === 'string' ? raw.question : '',
    };
}

function loadTurns(): ChatTurn[] {
    try {
        const saved = localStorage.getItem(STORAGE_KEY);
        if (saved) {
            const parsed: unknown = JSON.parse(saved);
            const list = isRecord(parsed) && Array.isArray(parsed.turns) ? parsed.turns : [];
            return list.map(sanitizeTurn).filter((t): t is ChatTurn => t !== null).slice(-MAX_TURNS);
        }
        // One-time migration of the Phase 1 history (role + content).
        const legacy = localStorage.getItem(LEGACY_STORAGE_KEY);
        if (legacy) {
            localStorage.removeItem(LEGACY_STORAGE_KEY);
            const parsed: unknown = JSON.parse(legacy);
            if (!Array.isArray(parsed)) return [];
            let question = '';
            const turns: ChatTurn[] = [];
            for (const m of parsed) {
                if (!isRecord(m) || typeof m.content !== 'string') continue;
                if (m.role === 'user') {
                    question = m.content;
                    turns.push({ id: newId('u'), role: 'user', content: m.content, createdAt: 0 });
                } else if (m.role === 'assistant') {
                    turns.push({
                        id: newId('a'), role: 'assistant', content: m.content, createdAt: 0, state: 'done',
                        steps: [], question,
                    });
                }
            }
            const kept = turns.slice(-MAX_TURNS);
            saveTurns(kept);
            return kept;
        }
    } catch {
        // Corrupt or unavailable storage: start empty.
    }
    return [];
}

/** Drops tool visuals from older answers, then the oldest turns, until the JSON fits. */
function fitForStorage(turns: ChatTurn[]): string {
    let list = turns.slice(-MAX_TURNS);
    let assistantsSeen = 0;
    list = list
        .slice()
        .reverse()
        .map(t => {
            if (t.role !== 'assistant') return t;
            assistantsSeen += 1;
            if (assistantsSeen <= STORED_VISUAL_TURNS) return t;
            return { ...t, steps: t.steps.map(s => ({ ...s, data: undefined })) };
        })
        .reverse();
    let json = JSON.stringify({ version: 2, turns: list });
    while (json.length > MAX_STORED_CHARS && list.length > 2) {
        list = list.slice(2);
        while (list.length && list[0].role !== 'user') list = list.slice(1);
        json = JSON.stringify({ version: 2, turns: list });
    }
    return json;
}

function saveTurns(turns: ChatTurn[]) {
    try {
        if (turns.length === 0) localStorage.removeItem(STORAGE_KEY);
        else localStorage.setItem(STORAGE_KEY, fitForStorage(turns));
    } catch {
        // Quota or private mode: the chat still works for this session.
    }
}

// --- Store ----------------------------------------------------------------------------------

/** The answer being streamed: its own token buffer, so a stopped run can't leak into the next. */
interface ActiveRun {
    id: string;
    controller: AbortController;
    stopped: boolean;
    pending: string;
    timer: ReturnType<typeof setTimeout> | null;
}

let state: ChatState | null = null;
let active: ActiveRun | null = null;
const listeners = new Set<() => void>();
const EMPTY: ChatState = { turns: [], activeId: null };

function getState(): ChatState {
    if (state === null) state = { turns: loadTurns(), activeId: null };
    return state;
}

function setState(next: ChatState) {
    state = next;
    for (const listener of listeners) listener();
}

function persist() {
    saveTurns(getState().turns);
}

function updateTurn(id: string, update: (turn: AssistantTurn) => AssistantTurn) {
    const current = getState();
    let changed = false;
    const turns = current.turns.map(t => {
        if (t.id !== id || t.role !== 'assistant') return t;
        changed = true;
        return update(t);
    });
    if (changed) setState({ ...current, turns });
}

function flush(run: ActiveRun) {
    if (run.timer !== null) {
        clearTimeout(run.timer);
        run.timer = null;
    }
    if (!run.pending) return;
    const text = run.pending;
    run.pending = '';
    updateTurn(run.id, t => ({ ...t, content: t.content + text }));
}

function queueToken(run: ActiveRun, text: string) {
    run.pending += text;
    if (run.timer === null) run.timer = setTimeout(() => flush(run), TOKEN_FLUSH_MS);
}

const failRunning = (steps: ToolStep[], summary?: string): ToolStep[] =>
    steps.map(s => (s.state === 'running' ? { ...s, state: 'failed', ...(summary ? { summary } : {}) } : s));

/** Earlier conversation to send along: the last few finished messages, oldest first. */
export function buildContext(turns: ChatTurn[], limit = CONTEXT_MESSAGES): ChatRequestMessage[] {
    const messages: ChatRequestMessage[] = [];
    for (const t of turns) {
        if (t.role === 'user') {
            messages.push({ role: 'user', content: t.content.slice(0, CONTEXT_MESSAGE_CHARS) });
        } else if (t.state === 'done' && t.content.trim()) {
            messages.push({ role: 'assistant', content: t.content.slice(0, CONTEXT_MESSAGE_CHARS) });
        } else {
            // A failed or stopped answer: drop its question too, it was never answered.
            const last = messages[messages.length - 1];
            if (last?.role === 'user') messages.pop();
        }
    }
    const recent = messages.slice(-limit);
    while (recent.length && recent[0].role !== 'user') recent.shift();
    return recent;
}

function clientError(err: unknown): { code: AdvisorErrorCode; message: string } {
    if (err instanceof ApiError) {
        if (err.status === 0) return { code: 'offline', message: err.detail };
        if (err.status === 401) return { code: 'http', message: 'You were signed out. Sign in again to keep chatting.' };
        return { code: 'http', message: err.detail };
    }
    return { code: 'failed', message: 'The advisor failed unexpectedly.' };
}

/** Ends the active run as "stopped" right away (the fetch is aborted; the server cancels). */
function stopActive(): boolean {
    const run = active;
    if (!run) return false;
    run.stopped = true;
    flush(run);
    active = null;
    run.controller.abort();
    const current = getState();
    setState({
        activeId: null,
        turns: current.turns.map(t =>
            t.id === run.id && t.role === 'assistant' && t.state === 'streaming'
                ? { ...t, state: 'stopped', status: undefined, steps: failRunning(t.steps, 'Stopped.') }
                : t,
        ),
    });
    persist();
    return true;
}

async function run(id: string, messages: ChatRequestMessage[], model: string | undefined) {
    const me: ActiveRun = { id, controller: new AbortController(), stopped: false, pending: '', timer: null };
    active = me;
    let ended = false;
    try {
        for await (const event of streamAdvisorChat({ messages, ...(model ? { model } : {}) }, me.controller.signal)) {
            if (me.stopped) break;
            if (event.type === 'token') {
                queueToken(me, event.text);
                continue;
            }
            flush(me);
            switch (event.type) {
                case 'status':
                    updateTurn(id, t => ({ ...t, status: event.text }));
                    break;
                case 'tool_call':
                    updateTurn(id, t => ({
                        ...t,
                        steps: [
                            ...t.steps.filter(s => s.id !== event.id),
                            { id: event.id || newId('call'), name: event.name, args: event.arguments, state: 'running' },
                        ],
                    }));
                    break;
                case 'tool_result':
                    updateTurn(id, t => {
                        const result: Partial<ToolStep> = {
                            state: event.ok ? 'ok' : 'failed',
                            summary: event.summary,
                            data: event.data,
                        };
                        return {
                            ...t,
                            steps: t.steps.some(s => s.id === event.id)
                                ? t.steps.map(s => (s.id === event.id ? { ...s, ...result } : s))
                                : [...t.steps, { id: event.id, name: event.name, args: {}, state: 'ok', ...result }],
                        };
                    });
                    break;
                case 'done':
                    ended = true;
                    updateTurn(id, t => ({
                        ...t,
                        state: 'done',
                        content: event.message || t.content,
                        model: event.model,
                        mode: event.mode,
                        durationMs: event.duration_ms,
                        status: undefined,
                        // Anything the stream didn't finish, finish from the closing summary.
                        steps: t.steps.map(s => {
                            if (s.state !== 'running') return s;
                            const call = event.tool_calls.find(c => c.id === s.id);
                            return call ? { ...s, state: call.ok ? 'ok' : 'failed', summary: call.summary } : { ...s, state: 'failed' };
                        }),
                    }));
                    break;
                case 'error':
                    ended = true;
                    updateTurn(id, t => ({
                        ...t,
                        state: 'error',
                        status: undefined,
                        error: { code: event.code, message: event.message },
                        steps: failRunning(t.steps),
                    }));
                    break;
            }
        }
        if (me.stopped) return;
        flush(me);
        if (!ended) {
            updateTurn(id, t => ({
                ...t,
                state: 'error',
                status: undefined,
                error: { code: 'dropped', message: 'The connection dropped before the answer finished.' },
                steps: failRunning(t.steps),
            }));
        }
    } catch (err) {
        if (me.stopped) return;
        flush(me);
        if (isAbortError(err)) {
            // Aborted without Stop (the chat was cleared): nothing left to update.
            return;
        }
        const error = clientError(err);
        updateTurn(id, t => ({ ...t, state: 'error', status: undefined, error, steps: failRunning(t.steps) }));
    } finally {
        if (me.timer !== null) clearTimeout(me.timer);
        if (active === me) {
            active = null;
            const current = getState();
            if (current.activeId === id) setState({ ...current, activeId: null });
            persist();
        }
    }
}

export interface SendOptions {
    /** Ask with this model (else the server's current one). */
    model?: string | null;
    /** Stop the answer being written instead of ignoring the question. */
    interrupt?: boolean;
}

/** Asks a question. Ignored when blank, or while another answer streams (unless `interrupt`). */
export function sendQuestion(question: string, options: SendOptions = {}): boolean {
    const text = question.trim();
    if (!text) return false;
    if (getState().activeId !== null) {
        if (!options.interrupt) return false;
        stopActive();
    }
    const current = getState();
    const context = buildContext(current.turns);
    const now = Date.now();
    const user: UserTurn = { id: newId('u'), role: 'user', content: text, createdAt: now };
    const assistant: AssistantTurn = {
        id: newId('a'),
        role: 'assistant',
        content: '',
        createdAt: now,
        state: 'streaming',
        status: 'Sending your question…',
        steps: [],
        question: text,
    };
    setState({ turns: [...current.turns, user, assistant].slice(-MAX_TURNS), activeId: assistant.id });
    persist();
    void run(assistant.id, [...context, { role: 'user', content: text }], options.model ?? undefined);
    return true;
}

/** Stops the answer being written (keeps what arrived so far). */
export function stopAnswer() {
    stopActive();
}

/** Asks the question of a failed or stopped answer again (the last answer only). */
export function retryAnswer(assistantId: string, options: SendOptions = {}): boolean {
    const current = getState();
    if (current.activeId !== null) return false;
    const index = current.turns.findIndex(t => t.id === assistantId);
    const turn = current.turns[index];
    if (!turn || turn.role !== 'assistant' || index !== current.turns.length - 1) return false;
    const prev = current.turns[index - 1];
    const question = turn.question || (prev?.role === 'user' ? prev.content : '');
    if (!question) return false;
    const cut = prev?.role === 'user' ? index - 1 : index;
    setState({ ...current, turns: current.turns.slice(0, cut) });
    return sendQuestion(question, options);
}

/** Starts over: stops any answer and forgets the conversation. */
export function startNewChat() {
    clearStoredChatHistory();
}

/**
 * Removes the persisted chat history and resets the in-memory conversation (stopping any
 * answer). Called on logout, whenever the app finds itself signed out, and from Settings.
 */
export function clearStoredChatHistory() {
    const run = active;
    if (run) {
        active = null;
        if (run.timer !== null) clearTimeout(run.timer);
        run.controller.abort();
    }
    try {
        localStorage.removeItem(STORAGE_KEY);
        localStorage.removeItem(LEGACY_STORAGE_KEY);
    } catch {
        // Storage unavailable (private mode etc.): nothing persisted to clear.
    }
    if (state !== null) setState(EMPTY);
    window.dispatchEvent(new Event(CLEARED_EVENT));
}

function onStorage(event: StorageEvent) {
    // Another tab cleared the history (logout there, or Settings): follow it.
    if ((event.key === STORAGE_KEY || event.key === null) && event.newValue === null) {
        const current = getState();
        if (current.activeId === null && current.turns.length) setState(EMPTY);
    }
}

function subscribe(listener: () => void) {
    if (listeners.size === 0) window.addEventListener('storage', onStorage);
    listeners.add(listener);
    return () => {
        listeners.delete(listener);
        if (listeners.size === 0) window.removeEventListener('storage', onStorage);
    };
}

export interface UseChat {
    turns: ChatTurn[];
    /** True while an answer is streaming. */
    busy: boolean;
    activeId: string | null;
    send: (question: string, options?: SendOptions) => boolean;
    stop: () => void;
    retry: (assistantId: string, options?: SendOptions) => boolean;
    newChat: () => void;
    /** Old name of newChat. */
    clearHistory: () => void;
}

export function useChat(): UseChat {
    const snapshot = useSyncExternalStore(subscribe, getState, getState);
    return {
        turns: snapshot.turns,
        busy: snapshot.activeId !== null,
        activeId: snapshot.activeId,
        send: sendQuestion,
        stop: stopAnswer,
        retry: retryAnswer,
        newChat: startNewChat,
        clearHistory: startNewChat,
    };
}
