/**
 * Client for the ring status route (`GET /api/ring/v1/status`) and everything that reads its shape.
 *
 * The route is built in another package and may be absent on this server. Every field the Settings
 * card shows is read here, in `describeRingStatus`; RingCard.tsx only draws the result. A correction
 * to the response shape is therefore a change to this file (and its fixtures) alone.
 *
 * The shapes follow the ring design: the ring object and status response of v3 A4, with the fields
 * added by amendments 1 (A4-1), 3 (C3-A4), 10 (F-4), 14 (A-4, P-2) and 15 (D-1 point 7).
 */
import { ApiError, errorMessage, isAbortError, request } from '@/lib/api';

export const RING_STATUS_PATH = '/api/ring/v1/status';

// -----------------------------------------------------------------------------
// Response shape
// -----------------------------------------------------------------------------

/** Derived on the server: no cutover yet / cutover and no end / ended. */
export type RingState = 'authorised' | 'registered' | 'ended';

export interface RingBattery {
    percent: number;
    at_ms: number;
}

export interface RingLastUpload {
    at_ms: number;
    /** Name of the device (phone) that uploaded. */
    device: string;
    records: number;
}

export interface RingDecode {
    version: number;
    pending: boolean;
    last_ok_at_ms: number | null;
    /** An exception class name, "busy" after 20 lock stops, or "import guard missing". */
    last_error: string | null;
    undated_records: number;
    outside_interval_records: number;
    approx_dated_records: number;
    ambiguous_records: number;
    /** Ring readings hidden by a reading from Oura or another ring (amendment 4, N7). */
    collided_rows: number;
    failed_records: number;
    /** Chunk start dates, 'YYYY-MM-DD'. */
    failed_chunks: string[];
    undated_windows: number;
    far_windows: number;
    /**
     * Not in the design's status shape: the design reports lock stops through `last_error` = "busy".
     * Read when a server sends it, so the count can be shown before it reaches 20.
     */
    lock_stops?: number;
}

export interface RingKey {
    escrowed: boolean;
    /** 16 hex characters. */
    fingerprint: string | null;
    verified: boolean;
    offline_copy_confirmed: boolean;
    confirmed_copies: number;
    warning: string | null;
}

export interface RingObject {
    serial: string;
    hardware_id: string | null;
    firmware: string | null;
    state: RingState;
    registered_at_ms: number | null;
    /** Local wall clock 'YYYY-MM-DDTHH:MM:SS' in the ring's own zone. */
    cutover_at: string | null;
    cutover_utc_ms: number | null;
    /** Set when registration moved the start later to clear Oura readings; the start it would have had. */
    cutover_clamped_from_ms: number | null;
    end_at: string | null;
    end_utc_ms: number | null;
    battery: RingBattery | null;
    records_total: number;
    records_24h: number;
    volume_warning: boolean;
    resume_cursor_ms: number;
    last_upload: RingLastUpload | null;
    /** Newest heart-rate timestamp of this ring, local wall clock. */
    last_record_local: string | null;
    /** Oura readings stored after this ring's start (and before its end). */
    export_rows_after_cutover: number;
    decode: RingDecode;
    key: RingKey;
}

export interface RingUploadDevice {
    id: string;
    name: string;
    /** ISO timestamp. */
    created_at: string;
    first_used_at: string | null;
    revoked: boolean;
}

export interface ImportRetryStatus {
    count: number;
    oldest_age_s: number | null;
    /** SHA-256 of the one kept export that can still be retried, if any. */
    retryable_sha256: string | null;
}

export interface RingStatus {
    contract: number;
    role: 'live' | 'scratch';
    server_time_ms: number;
    rings: RingObject[];
    backup: { last_ok_at_ms: number | null };
    /** Only for session or launch-token callers. */
    devices?: RingUploadDevice[];
    /** Kept copies of failed Oura imports. Absent on servers without that package. */
    import_retry?: ImportRetryStatus;
}

// -----------------------------------------------------------------------------
// Fetch
// -----------------------------------------------------------------------------

/** `absent`: this server has no ring routes (404). Any other failure is thrown. */
export type RingStatusResult =
    | { kind: 'ok'; status: RingStatus }
    | { kind: 'absent' };

function isRingStatus(value: unknown): value is RingStatus {
    return typeof value === 'object' && value !== null && Array.isArray((value as { rings?: unknown }).rings);
}

/** The one call the card makes. Resolves to `absent` on 404; throws ApiError otherwise. */
export async function fetchRingStatus(signal?: AbortSignal): Promise<RingStatusResult> {
    let data: unknown;
    try {
        data = await request<unknown>(RING_STATUS_PATH, { signal });
    } catch (err) {
        if (err instanceof ApiError && err.status === 404) return { kind: 'absent' };
        throw err;
    }
    if (!isRingStatus(data)) throw new ApiError(502, 'The ring status answer could not be read.');
    return { kind: 'ok', status: data };
}

// -----------------------------------------------------------------------------
// What the card shows
// -----------------------------------------------------------------------------

/** `problem`: data is missing or at risk. `warning`: needs a look. `info`: worth knowing. */
export type RingNoticeTone = 'problem' | 'warning' | 'info';

export interface RingNotice {
    id: string;
    tone: RingNoticeTone;
    /** Plain text; a command is wrapped in backticks. */
    text: string;
}

export interface RingFact {
    id: string;
    label: string;
    value: string;
    /** A second, quieter line. */
    detail?: string;
}

export interface RingView {
    serial: string;
    state: RingState;
    stateLabel: string;
    facts: RingFact[];
    notices: RingNotice[];
}

export interface RingCardModel {
    /** True on a scratch instance, which never holds real data. */
    scratch: boolean;
    rings: RingView[];
    /** Lines about the server, not one ring. Shown even when there is no ring. */
    serverNotices: RingNotice[];
    /** Lines about the backup. Shown only when there is a ring. */
    backupNotices: RingNotice[];
    backupFact: RingFact;
    /** Phones allowed to upload, by name; null when the caller is not shown them. */
    devices: RingFact | null;
}

export const STALE_DATA_MS = 36 * 3_600_000;
export const STALE_BACKUP_MS = 48 * 3_600_000;

const HOUR_MS = 3_600_000;
const MONTHS = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
const STATE_LABEL: Record<RingState, string> = {
    authorised: 'Waiting for the app to register it',
    registered: 'Active',
    ended: 'Ended',
};

const nf = new Intl.NumberFormat('en-US');

/** A count from the server, or 0 when it is missing or not a positive number. */
function count(value: unknown): number {
    return typeof value === 'number' && Number.isFinite(value) && value > 0 ? Math.floor(value) : 0;
}

/** "1 record" / "1,204 records". */
function plural(n: number, one: string, many = `${one}s`): string {
    return `${nf.format(n)} ${n === 1 ? one : many}`;
}

function pad(n: number): string {
    return n < 10 ? `0${n}` : String(n);
}

interface WallClock {
    y: number; mo: number; d: number; h: number; mi: number; s: number;
}

function parseWallClock(text: string | null | undefined): WallClock | null {
    const m = typeof text === 'string' ? /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2})(?::(\d{2}))?/.exec(text) : null;
    if (!m) return null;
    return { y: +m[1], mo: +m[2], d: +m[3], h: +m[4], mi: +m[5], s: +(m[6] ?? 0) };
}

function showWallClock(w: WallClock): string {
    return `${w.d} ${MONTHS[w.mo - 1] ?? pad(w.mo)} ${w.y}, ${pad(w.h)}:${pad(w.mi)}`;
}

/** "7 Dec 2026, 23:05" from a local wall clock 'YYYY-MM-DDTHH:MM:SS'. No time-zone conversion. */
export function formatWallClock(text: string | null | undefined): string | null {
    const w = parseWallClock(text);
    return w ? showWallClock(w) : null;
}

/**
 * A local wall clock as the instant it names in the viewer's zone. The response does not say which
 * zone a ring's local times are in, so this is exact only when the viewer is in the ring's zone.
 */
export function wallClockMs(text: string | null | undefined): number | null {
    const w = parseWallClock(text);
    if (!w) return null;
    const ms = new Date(w.y, w.mo - 1, w.d, w.h, w.mi, w.s).getTime();
    return Number.isFinite(ms) ? ms : null;
}

/** "7 Dec 2026, 23:05" for an instant, in the viewer's zone. */
export function formatInstant(ms: number | null | undefined): string | null {
    if (typeof ms !== 'number' || !Number.isFinite(ms)) return null;
    const d = new Date(ms);
    if (Number.isNaN(d.getTime())) return null;
    return showWallClock({ y: d.getFullYear(), mo: d.getMonth() + 1, d: d.getDate(), h: d.getHours(), mi: d.getMinutes(), s: 0 });
}

/** "just now", "12 minutes ago", "5 hours ago", "3 days ago". Future instants read "just now". */
export function formatAge(ageMs: number): string {
    const minutes = Math.floor(Math.max(0, ageMs) / 60_000);
    if (minutes < 1) return 'just now';
    if (minutes < 60) return `${plural(minutes, 'minute')} ago`;
    const hours = Math.floor(minutes / 60);
    if (hours < 48) return `${plural(hours, 'hour')} ago`;
    return `${plural(Math.floor(hours / 24), 'day')} ago`;
}

function instantWithAge(ms: number, nowMs: number): string {
    return `${formatInstant(ms)} (${formatAge(nowMs - ms)})`;
}

function decodeNotices(ring: RingObject): RingNotice[] {
    const d = ring.decode ?? ({} as Partial<RingDecode>);
    const out: RingNotice[] = [];
    const add = (id: string, tone: RingNoticeTone, text: string) => out.push({ id, tone, text });

    const lockStops = count(d.lock_stops);
    if (d.last_error === 'busy') {
        add('decode-busy', 'warning',
            'Decoding keeps stopping because the database is busy. It is retried, and the count clears once a run finishes.');
    } else if (d.last_error) {
        add('decode-error', 'problem', `Decoding stopped with an error: ${d.last_error}.`);
    }
    if (lockStops > 0 && d.last_error !== 'busy') {
        add('lock-stops', 'info',
            `Decoding was stopped by a busy database ${lockStops === 1 ? 'once' : `${nf.format(lockStops)} times in a row`}. It is retried.`);
    }

    const chunks = Array.isArray(d.failed_chunks) ? d.failed_chunks.filter(c => typeof c === 'string') : [];
    if (chunks.length > 0) {
        add('failed-chunks', 'problem',
            `${plural(chunks.length, 'stretch', 'stretches')} of ring data could not be decoded, starting ${chunks.join(', ')}.`);
    }
    const failed = count(d.failed_records);
    if (failed > 0) add('failed-records', 'problem', `${plural(failed, 'record')} could not be decoded.`);

    const undatedWindows = count(d.undated_windows);
    if (undatedWindows > 0) {
        add('undated-windows', 'problem', undatedWindows === 1
            ? '1 bedtime record could not be dated, so its sleep session is missing.'
            : `${nf.format(undatedWindows)} bedtime records could not be dated, so their sleep sessions are missing.`);
    }
    const farWindows = count(d.far_windows);
    if (farWindows > 0) {
        add('far-windows', 'warning', `${farWindows === 1
            ? '1 bedtime record arrived far from the night it describes.'
            : `${nf.format(farWindows)} bedtime records arrived far from the night they describe.`
        } Rest and awake labels near a week boundary may be wrong.`);
    }

    const undated = count(d.undated_records);
    if (undated > 0) add('undated-records', 'warning', `${plural(undated, 'record')} could not be dated and ${undated === 1 ? 'is' : 'are'} not shown.`);
    const outside = count(d.outside_interval_records);
    if (outside > 0) {
        add('outside-interval', 'warning',
            `${plural(outside, 'record')} ${outside === 1 ? 'is' : 'are'} dated outside this ring's start and end and ${outside === 1 ? 'is' : 'are'} not shown.`);
    }
    const ambiguous = count(d.ambiguous_records);
    if (ambiguous > 0) {
        add('ambiguous-records', 'warning',
            `${plural(ambiguous, 'record')} could belong to more than one restart of the ring, so ${ambiguous === 1 ? 'its time is' : 'their times are'} a guess.`);
    }
    const collided = count(d.collided_rows);
    if (collided > 0) {
        add('collided-rows', 'warning',
            `${plural(collided, 'ring reading')} ${collided === 1 ? 'is' : 'are'} hidden by a reading from Oura or another ring.`);
    }
    const approx = count(d.approx_dated_records);
    if (approx > 0) {
        add('approx-dated', 'info',
            `${plural(approx, 'record')} ${approx === 1 ? 'is' : 'are'} dated from the phone's clock for now and may shift slightly.`);
    }
    return out;
}

function describeRing(ring: RingObject, nowMs: number): RingView {
    const facts: RingFact[] = [];
    const notices: RingNotice[] = [];
    const state: RingState = ring.state in STATE_LABEL ? ring.state : 'authorised';

    // Last upload
    const up = ring.last_upload;
    facts.push(up
        ? {
            id: 'last-upload',
            label: 'Last upload',
            value: instantWithAge(up.at_ms, nowMs),
            detail: `${plural(count(up.records), 'record')} from ${up.device || 'an unnamed device'}`,
        }
        : { id: 'last-upload', label: 'Last upload', value: 'Nothing uploaded yet' });

    // Newest ring data, and the 36-hour warning (only while the ring is in use)
    const newest = formatWallClock(ring.last_record_local);
    const newestMs = wallClockMs(ring.last_record_local);
    facts.push({ id: 'newest-data', label: 'Newest ring data', value: newest ?? 'No data yet' });
    if (state === 'registered' && newest !== null && newestMs !== null && nowMs - newestMs > STALE_DATA_MS) {
        notices.push({ id: 'stale-data', tone: 'problem', text: `No new ring data since ${newest}.` });
    }

    // Battery
    const battery = ring.battery;
    facts.push(battery
        ? { id: 'battery', label: 'Battery', value: `${Math.round(battery.percent)}%`, detail: `Read ${formatAge(nowMs - battery.at_ms)}` }
        : { id: 'battery', label: 'Battery', value: 'Not reported yet' });

    // Decode state
    const decode = ring.decode ?? ({} as Partial<RingDecode>);
    const decodeValue = decode.last_error === 'busy'
        ? 'Waiting for the database'
        : decode.last_error
            ? 'Stopped on an error'
            : decode.pending ? 'New data waiting to be decoded' : 'Up to date';
    facts.push({
        id: 'decode',
        label: 'Decoding',
        value: decodeValue,
        detail: typeof decode.last_ok_at_ms === 'number'
            ? `Last finished ${formatInstant(decode.last_ok_at_ms)} (${formatAge(nowMs - decode.last_ok_at_ms)})`
            : 'No run has finished yet',
    });
    notices.push(...decodeNotices(ring));

    // Stored records and volume
    facts.push({
        id: 'records',
        label: 'Records stored',
        value: nf.format(count(ring.records_total)),
        detail: `${nf.format(count(ring.records_24h))} in the last 24 hours`,
    });
    if (ring.volume_warning === true) {
        notices.push({
            id: 'volume',
            tone: 'warning',
            text: `${plural(count(ring.records_24h), 'record')} arrived in the last 24 hours, far more than a normal day.`,
        });
    }

    // Ownership interval
    const start = formatWallClock(ring.cutover_at);
    const end = formatWallClock(ring.end_at);
    facts.push({
        id: 'interval',
        label: 'Ring data from',
        value: start ?? 'Not started',
        detail: end ? `Until ${end}` : undefined,
    });
    if (typeof ring.cutover_clamped_from_ms === 'number') {
        notices.push({
            id: 'cutover-clamped',
            tone: 'info',
            text: "The ring's start was moved later so that it does not overlap readings imported from Oura. "
                + `To move it earlier, run \`cli ring set-cutover ${ring.serial} <time> --force --allow-overlap\`.`,
        });
    }
    const exportRows = count(ring.export_rows_after_cutover);
    if (exportRows > 0) {
        notices.push({
            id: 'export-rows-after-cutover',
            tone: 'warning',
            text: `${exportRows === 1 ? '1 reading imported from Oura lies' : `${nf.format(exportRows)} readings imported from Oura lie`} `
                + "after this ring's start. Run `cli ring set-cutover` to move the start if they should stay Oura's.",
        });
    }

    // Key copies
    const key = ring.key ?? ({} as Partial<RingKey>);
    const copies = count(key.confirmed_copies);
    facts.push({
        id: 'key',
        label: 'Ring key',
        value: `${copies} of 2 copies confirmed`,
        detail: [
            key.escrowed ? 'Server copy stored' : 'No server copy',
            key.offline_copy_confirmed ? 'offline copy confirmed' : 'offline copy not confirmed',
            key.fingerprint ? `fingerprint ${key.fingerprint}` : null,
        ].filter(Boolean).join(', '),
    });
    if (key.warning) notices.push({ id: 'key-warning', tone: 'problem', text: key.warning });
    if (state === 'registered' && key.verified !== true) {
        notices.push({ id: 'key-unverified', tone: 'warning', text: 'Key not yet proven on the ring.' });
    }

    // Device details
    const hardware = [ring.firmware ? `firmware ${ring.firmware}` : null, ring.hardware_id ? `hardware ${ring.hardware_id}` : null]
        .filter(Boolean).join(', ');
    if (hardware) facts.push({ id: 'hardware', label: 'Ring', value: hardware.charAt(0).toUpperCase() + hardware.slice(1) });

    return { serial: ring.serial, state, stateLabel: STATE_LABEL[state], facts, notices };
}

function importRetryNotices(retry: ImportRetryStatus | undefined): RingNotice[] {
    if (!retry) return [];
    const n = count(retry.count);
    if (retry.retryable_sha256) {
        // `oldest_age_s` is the retryable copy's age only when it is the one copy kept.
        const days = n === 1 && typeof retry.oldest_age_s === 'number' ? Math.floor(Math.max(0, retry.oldest_age_s) / 86_400) : null;
        const made = days === null ? '' : ` (made ${days === 0 ? 'today' : `${plural(days, 'day')} ago`})`;
        return [{
            id: 'import-retry',
            tone: 'warning',
            text: `A failed import is kept for retry${made}. Run \`cli import-retry --newest\`.`,
        }];
    }
    if (n > 0) {
        return [{
            id: 'import-retry-stale',
            tone: 'info',
            text: n === 1
                ? '1 failed import is kept but will not be retried (expired, or older than the last completed import). It is removed after 30 days.'
                : `${nf.format(n)} failed imports are kept but will not be retried (expired, or older than the last completed import). They are removed after 30 days.`,
        }];
    }
    return [];
}

/**
 * Turns a status response into the facts and warnings the card draws. `nowMs` defaults to the
 * server's own clock from the response, so ages do not depend on the viewer's clock.
 */
export function describeRingStatus(status: RingStatus, nowMs?: number): RingCardModel {
    const now = typeof nowMs === 'number' ? nowMs
        : typeof status.server_time_ms === 'number' ? status.server_time_ms : Date.now();
    const rings = (Array.isArray(status.rings) ? status.rings : []).filter(r => r && typeof r.serial === 'string');

    const backupAt = status.backup?.last_ok_at_ms;
    const backupNotices: RingNotice[] = [];
    let backupFact: RingFact;
    if (typeof backupAt !== 'number') {
        backupFact = { id: 'backup', label: 'Last backup', value: 'Never' };
        backupNotices.push({ id: 'backup-missing', tone: 'problem', text: 'No backup of the server has completed yet.' });
    } else {
        backupFact = { id: 'backup', label: 'Last backup', value: instantWithAge(backupAt, now) };
        if (now - backupAt > STALE_BACKUP_MS) {
            backupNotices.push({
                id: 'backup-stale',
                tone: 'problem',
                text: `The last backup is ${plural(Math.floor((now - backupAt) / HOUR_MS), 'hour')} old. It should run at least every 48 hours.`,
            });
        }
    }

    let devices: RingFact | null = null;
    if (Array.isArray(status.devices)) {
        const active = status.devices.filter(d => d && !d.revoked).map(d => d.name);
        devices = { id: 'devices', label: 'Devices allowed to upload', value: active.length ? active.join(', ') : 'None' };
    }

    return {
        scratch: status.role === 'scratch',
        rings: rings.map(r => describeRing(r, now)),
        serverNotices: importRetryNotices(status.import_retry),
        backupNotices,
        backupFact,
        devices,
    };
}

// -----------------------------------------------------------------------------
// The card's state
// -----------------------------------------------------------------------------

/** What the card is showing. `absent`: this server has no ring routes. */
export type RingCardState =
    | { phase: 'loading' }
    | { phase: 'absent' }
    | { phase: 'error'; message: string }
    | { phase: 'ready'; model: RingCardModel };

/**
 * Fetches the status and settles on a state for the card. Never rejects: a failure, also one in
 * reading the response, becomes the `error` state. Resolves to null when the call was aborted.
 */
export async function loadRingCardState(signal?: AbortSignal): Promise<RingCardState | null> {
    try {
        const result = await fetchRingStatus(signal);
        if (result.kind === 'absent') return { phase: 'absent' };
        return { phase: 'ready', model: describeRingStatus(result.status) };
    } catch (err) {
        if (isAbortError(err)) return null;
        return { phase: 'error', message: errorMessage(err, "Couldn't load the ring status.") };
    }
}
