/**
 * Typed client for the AI advisor (backend/src/advisor, routes in backend/src/api/advisor_routes.py).
 * Local Ollama models only: nothing here talks to anything but this app's own server.
 *
 *   for await (const event of streamAdvisorChat({ messages }, signal)) { ... }
 *
 * The stream is Server-Sent Events over a POST, so it uses fetch + ReadableStream (EventSource
 * can't POST). Comment lines (": keep-alive") are skipped. Exactly one `done` or `error` event
 * ends a stream; aborting `signal` closes the connection, which cancels the generation.
 */
import { ApiError, isAbortError, notifyAuthRequired, request } from '@/lib/api';

// --- Models -------------------------------------------------------------------------------

export interface AdvisorModel {
    name: string;
    size_gb: number | null;
    parameter_size: string | null;
    family: string | null;
    /** null when Ollama didn't say. */
    supports_tools: boolean | null;
}

export interface AdvisorModels {
    /** False when Ollama isn't answering (then `models` is empty). */
    reachable: boolean;
    host: string;
    /** The model answers use (the configured one, or the recommended fallback). */
    current: string | null;
    recommended: string | null;
    models: AdvisorModel[];
}

// --- Tool results (`tool_result.data`, <= 4 KB, for mini visuals) -------------------------

export interface SeriesToolData {
    kind: 'series';
    agg: 'day' | 'week' | 'month';
    series: { id: string; label: string; unit: string; points: { t: string; v: number | null }[] }[];
    /** Set when the points were thinned to fit (every n-th point). */
    step?: number;
}

export interface TableToolData {
    kind: 'table';
    title: string;
    columns: string[];
    rows: unknown[][];
}

export interface DayToolData {
    kind: 'day';
    day: string | null;
    scores: Partial<Record<'sleep' | 'readiness' | 'activity', number | null>>;
    /** Our own scores, only when the server sent any (the owner turned them on and the day is in a ring interval). */
    own_scores?: Partial<Record<'sleep' | 'readiness', number | null>>;
}

/** stages: [start "HH:MM", stage, minutes] */
export interface NightToolData {
    kind: 'night';
    day: string | null;
    stages: [string, string, number?][];
}

export interface SummaryToolData {
    kind: 'summary';
    headline: string | null;
    sentences: string[];
}

export type ToolData = SeriesToolData | TableToolData | DayToolData | NightToolData | SummaryToolData;

// --- Stream events --------------------------------------------------------------------------

/** Codes of `error` events (backend) plus the client-side ones. */
export type AdvisorErrorCode =
    | 'unreachable'
    | 'model_not_found'
    | 'busy'
    | 'timeout'
    | 'no_models'
    | 'bad_request'
    | 'failed'
    // client side
    | 'offline'
    | 'dropped'
    | 'http';

export interface ToolCallSummary {
    id: string;
    name: string;
    arguments: Record<string, unknown>;
    ok: boolean;
    summary: string;
}

export type AdvisorEvent =
    | { type: 'status'; text: string }
    | { type: 'tool_call'; id: string; name: string; arguments: Record<string, unknown> }
    | { type: 'tool_result'; id: string; name: string; ok: boolean; summary: string; data?: ToolData }
    | { type: 'token'; text: string }
    | {
        type: 'done';
        message: string;
        model: string | null;
        mode: 'tools' | 'digest';
        tool_calls: ToolCallSummary[];
        duration_ms: number | null;
    }
    | { type: 'error'; message: string; code: AdvisorErrorCode };

export interface ChatRequestMessage {
    role: 'user' | 'assistant';
    content: string;
}

export interface ChatStreamBody {
    messages: ChatRequestMessage[];
    model?: string;
}

// --- SSE parsing ----------------------------------------------------------------------------

export interface RawSseEvent {
    event: string;
    data: string;
}

/**
 * Incremental Server-Sent Events parser: feed decoded text in any chunking, get whole events.
 * Handles \n, \r\n and \r line endings, multi-line data, comments and a missing final newline.
 */
export class SseParser {
    private buffer = '';

    push(text: string): RawSseEvent[] {
        this.buffer += text;
        const events: RawSseEvent[] = [];
        // An event ends at a blank line.
        for (;;) {
            const match = /\r\n\r\n|\n\n|\r\r/.exec(this.buffer);
            if (!match) break;
            const block = this.buffer.slice(0, match.index);
            this.buffer = this.buffer.slice(match.index + match[0].length);
            const event = parseBlock(block);
            if (event) events.push(event);
        }
        return events;
    }

    /** Whatever is left when the stream ends (a final event without its blank line). */
    finish(): RawSseEvent[] {
        const rest = this.buffer;
        this.buffer = '';
        const event = rest.trim() ? parseBlock(rest) : null;
        return event ? [event] : [];
    }
}

function parseBlock(block: string): RawSseEvent | null {
    let event = 'message';
    const data: string[] = [];
    for (const line of block.split(/\r\n|\n|\r/)) {
        if (!line || line.startsWith(':')) continue;
        const colon = line.indexOf(':');
        const field = colon === -1 ? line : line.slice(0, colon);
        let value = colon === -1 ? '' : line.slice(colon + 1);
        if (value.startsWith(' ')) value = value.slice(1);
        if (field === 'event') event = value;
        else if (field === 'data') data.push(value);
    }
    return data.length ? { event, data: data.join('\n') } : null;
}

const str = (v: unknown, fallback = ''): string => (typeof v === 'string' ? v : fallback);
const obj = (v: unknown): Record<string, unknown> =>
    v && typeof v === 'object' && !Array.isArray(v) ? (v as Record<string, unknown>) : {};
const arr = (v: unknown): unknown[] => (Array.isArray(v) ? v : []);

/** `tool_result.data` checked against its kind (anything malformed is dropped, not rendered). */
export function toToolData(v: unknown): ToolData | undefined {
    const d = obj(v);
    switch (d.kind) {
        case 'series': {
            const series = arr(d.series)
                .map(obj)
                .filter(s => typeof s.id === 'string' && Array.isArray(s.points))
                .map(s => ({
                    id: s.id as string,
                    label: str(s.label, s.id as string),
                    unit: str(s.unit),
                    points: arr(s.points).map(obj).filter(p => typeof p.t === 'string')
                        .map(p => ({ t: p.t as string, v: typeof p.v === 'number' ? p.v : null })),
                }));
            const agg = d.agg === 'week' || d.agg === 'month' ? d.agg : 'day';
            return series.length ? { kind: 'series', agg, series, ...(typeof d.step === 'number' ? { step: d.step } : {}) } : undefined;
        }
        case 'table': {
            const columns = arr(d.columns).map(c => String(c));
            if (!columns.length) return undefined;
            return { kind: 'table', title: str(d.title), columns, rows: arr(d.rows).filter(Array.isArray) as unknown[][] };
        }
        case 'day': {
            const scores = obj(d.scores);
            const own = obj(d.own_scores);
            const pick = (from: Record<string, unknown>, k: string) => (typeof from[k] === 'number' ? (from[k] as number) : null);
            const ownKinds = ['sleep', 'readiness'].filter(k => k in own);
            return {
                kind: 'day',
                day: typeof d.day === 'string' ? d.day : null,
                scores: Object.fromEntries(['sleep', 'readiness', 'activity'].filter(k => k in scores).map(k => [k, pick(scores, k)])),
                ...(ownKinds.length ? { own_scores: Object.fromEntries(ownKinds.map(k => [k, pick(own, k)])) } : {}),
            };
        }
        case 'night':
            return {
                kind: 'night',
                day: typeof d.day === 'string' ? d.day : null,
                stages: arr(d.stages).filter(Array.isArray) as NightToolData['stages'],
            };
        case 'summary':
            return {
                kind: 'summary',
                headline: typeof d.headline === 'string' ? d.headline : null,
                sentences: arr(d.sentences).filter((x): x is string => typeof x === 'string'),
            };
        default:
            return undefined;
    }
}

/** A parsed SSE event as a typed advisor event, or null for unknown / malformed ones. */
export function toAdvisorEvent(raw: RawSseEvent): AdvisorEvent | null {
    let parsed: unknown;
    try {
        parsed = JSON.parse(raw.data);
    } catch {
        return null;
    }
    const d = obj(parsed);
    switch (raw.event) {
        case 'status':
            return { type: 'status', text: str(d.text) };
        case 'token':
            return typeof d.text === 'string' ? { type: 'token', text: d.text } : null;
        case 'tool_call':
            return { type: 'tool_call', id: str(d.id), name: str(d.name), arguments: obj(d.arguments) };
        case 'tool_result':
            return {
                type: 'tool_result',
                id: str(d.id),
                name: str(d.name),
                ok: d.ok !== false,
                summary: str(d.summary),
                data: toToolData(d.data),
            };
        case 'done':
            return {
                type: 'done',
                message: str(d.message),
                model: typeof d.model === 'string' ? d.model : null,
                mode: d.mode === 'digest' ? 'digest' : 'tools',
                tool_calls: Array.isArray(d.tool_calls)
                    ? d.tool_calls.map(c => {
                        const call = obj(c);
                        return {
                            id: str(call.id),
                            name: str(call.name),
                            arguments: obj(call.arguments),
                            ok: call.ok !== false,
                            summary: str(call.summary),
                        };
                    })
                    : [],
                duration_ms: typeof d.duration_ms === 'number' ? d.duration_ms : null,
            };
        case 'error':
            return {
                type: 'error',
                message: str(d.message, 'The advisor failed unexpectedly.'),
                code: (str(d.code) || 'failed') as AdvisorErrorCode,
            };
        default:
            return null;
    }
}

// --- Requests -------------------------------------------------------------------------------

async function errorFrom(res: Response): Promise<ApiError> {
    let detail = '';
    try {
        const payload: unknown = await res.json();
        const raw = obj(payload).detail;
        if (typeof raw === 'string') detail = raw;
        else if (Array.isArray(raw)) detail = raw.map(d => str(obj(d).msg)).filter(Boolean).join('; ');
    } catch {
        // Not JSON (a proxy error page): fall back to the status.
    }
    if (res.status === 401) notifyAuthRequired();
    return new ApiError(res.status, detail || `Request failed (${res.status})`);
}

/**
 * Streams an answer. Throws ApiError for HTTP failures (status 0 = server unreachable) and the
 * AbortError when `signal` aborts. Returns normally after the closing `done`/`error` event, or
 * when the connection ends early (the caller notices the missing `done`).
 */
export async function* streamAdvisorChat(body: ChatStreamBody, signal?: AbortSignal): AsyncGenerator<AdvisorEvent> {
    let res: Response;
    try {
        res = await fetch('/api/advisor/chat/stream', {
            method: 'POST',
            headers: { 'Content-Type': 'application/json', Accept: 'text/event-stream' },
            body: JSON.stringify(body),
            credentials: 'same-origin',
            cache: 'no-store',
            signal,
        });
    } catch (err) {
        if (isAbortError(err)) throw err;
        throw new ApiError(0, 'Cannot reach the Cracked Oura server.');
    }
    if (!res.ok) throw await errorFrom(res);
    if (!res.body) throw new ApiError(res.status, 'The server sent an empty answer.');

    const reader = res.body.getReader();
    const decoder = new TextDecoder();
    const parser = new SseParser();
    try {
        for (;;) {
            let chunk: ReadableStreamReadResult<Uint8Array>;
            try {
                chunk = await reader.read();
            } catch (err) {
                if (isAbortError(err) || signal?.aborted) {
                    throw err instanceof DOMException ? err : new DOMException('Aborted', 'AbortError');
                }
                return; // connection lost mid-answer
            }
            const raw = chunk.done ? parser.finish() : parser.push(decoder.decode(chunk.value, { stream: true }));
            for (const r of raw) {
                const event = toAdvisorEvent(r);
                if (!event) continue;
                yield event;
                if (event.type === 'done' || event.type === 'error') return;
            }
            if (chunk.done) return;
        }
    } finally {
        // Closing the body tells the server to stop (it cancels the Ollama request).
        reader.cancel().catch(() => undefined);
    }
}

export const advisorApi = {
    models: (signal?: AbortSignal) => request<AdvisorModels>('/api/advisor/models', { signal }),
    /** Saves the model answers use; returns the fresh models payload. 400 if it isn't installed. */
    setModel: (model: string) => request<AdvisorModels>('/api/advisor/settings', { json: { model } }),
    streamChat: streamAdvisorChat,
};
