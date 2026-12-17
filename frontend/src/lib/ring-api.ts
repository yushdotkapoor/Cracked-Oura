/**
 * Client for the ring status route (`GET /api/ring/v1/status`) and everything that reads its shape.
 *
 * The route is built in another package and may be absent on this server. Every field the Settings
 * card shows is read here, in `describeRingStatus`; RingCard.tsx only draws the result. A correction
 * to the response shape is therefore a change to this file (and its fixtures) alone.
 *
 * The shapes follow the ring design: the ring object and status response of v3 A4, with the fields
 * added by amendments 1 (A4-1), 3 (C3-A4), 10 (F-4), 14 (A-4, P-2), 15 (D-1 point 7), 16 (S),
 * 17 (S) and 19 (S). Two shapes come from a ruling of the project lead, for a server that cannot
 * read one of its files: a key block whose four key fields are null (with a warning), and
 * `"devices": null`. Names, kinds and the null-or-absent cases were checked against the server on
 * main (ring/service.py `status()`, ring/store.py `ring_object()`, api/ring_routes.py) and against
 * a response captured from it (ring-status.captured.json).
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

/**
 * The four key fields are null when the server cannot read its key file; `confirmed_copies` is then
 * 0 and `warning` says why. Null means unknown here, never "no".
 */
export interface RingKey {
    escrowed: boolean | null;
    /** 16 hex characters. */
    fingerprint: string | null;
    verified: boolean | null;
    offline_copy_confirmed: boolean | null;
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
    /** Newest heart-rate timestamp of this ring, local wall clock. Shown, never used for a warning. */
    last_record_local: string | null;
    /**
     * When the server received the newest batch (by id) of this ring that stored a record with a tag
     * other than 0x42, the clock record of every sync (amendment 19 S). The 36-hour warning comes from
     * this field alone. Null: no such batch yet. Absent: a server older than the field; no warning.
     *
     * (`last_record_utc_ms`, withdrawn by amendment 17 S, is not read; only servers older than this
     * field still send it.)
     */
    last_new_records_received_ms?: number | null;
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
    /**
     * Age of the newest kept copy (amendment 16 S), which is the only copy that can be retryable.
     * Optional: without it the age is known only when one copy is kept (`oldest_age_s` is then its age).
     */
    retryable_age_s?: number | null;
}

/** The sync log a phone sent last (amendment 31). The phone wrote every line of `tail`: data, never markup. */
export interface SyncLogStatus {
    /** The phone's name, or its id when the server does not know the name. */
    device: string;
    received_at_ms: number;
    bytes: number;
    /** The last lines, at most 50. */
    tail: string[];
}

export interface RingStatus {
    contract: number;
    role: 'live' | 'scratch';
    server_time_ms: number;
    rings: RingObject[];
    backup: { last_ok_at_ms: number | null };
    /**
     * Only for session or launch-token callers: absent for a device token. Null when the server
     * cannot read its device list.
     */
    devices?: RingUploadDevice[] | null;
    /** Kept copies of failed Oura imports. Absent on servers without that package; null: no line (Z D-1). */
    import_retry?: ImportRetryStatus | null;
    /** Sent to the callers that get `devices`. Null: no log, or it cannot be read. Absent on older servers. */
    sync_log?: SyncLogStatus | null;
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
    /** Plain text; in the card's own lines a command is wrapped in backticks. */
    text: string;
    /**
     * True when the text carries words from the server that the card does not control (a key
     * warning, an error name). Such a line is drawn exactly as it is: a backtick in it is a
     * backtick, never the start of a command.
     */
    verbatim?: boolean;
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
    /** The phone's sync log, with its last lines; null when there is none to show. Shown even when there is no ring. */
    syncLog: { fact: RingFact; tail: string[] } | null;
}

/** The device line's value when the server cannot read its device list. */
export const DEVICES_UNREADABLE = 'The device list cannot be read.';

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

/** The furthest instant a Date can hold, either side of 1970. */
const MAX_INSTANT_MS = 8.64e15;

/** A count from the server, or 0 when it is missing or not a positive number. */
function count(value: unknown): number {
    return typeof value === 'number' && Number.isFinite(value) && value > 0 ? Math.floor(value) : 0;
}

/** A number from the server, or null when it is anything else. */
function finite(value: unknown): number | null {
    return typeof value === 'number' && Number.isFinite(value) ? value : null;
}

/** An instant (ms since 1970) from the server, or null when it is not one a date can show. */
function instant(value: unknown): number | null {
    const ms = finite(value);
    return ms !== null && Math.abs(ms) <= MAX_INSTANT_MS ? ms : null;
}

/** A yes or no from the server, or null (unknown) when it is anything but true or false. */
function flag(value: unknown): boolean | null {
    return typeof value === 'boolean' ? value : null;
}

/** Text from the server, or null when it is missing, empty or not text. */
function text(value: unknown): string | null {
    return typeof value === 'string' && value !== '' ? value : null;
}

/** An object from the server, or an empty one, so a field read never throws. */
function fields<T>(value: T | null | undefined): Partial<T> {
    return typeof value === 'object' && value !== null && !Array.isArray(value) ? value : {};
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

function parseWallClock(value: unknown): WallClock | null {
    const m = typeof value === 'string' ? /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2})(?::(\d{2}))?/.exec(value) : null;
    if (!m) return null;
    const w = { y: +m[1], mo: +m[2], d: +m[3], h: +m[4], mi: +m[5], s: +(m[6] ?? 0) };
    // Not a time of day or a day of a month: nothing to show.
    if (w.mo < 1 || w.mo > 12 || w.d < 1 || w.d > 31 || w.h > 23 || w.mi > 59 || w.s > 59) return null;
    return w;
}

function showWallClock(w: WallClock): string {
    return `${w.d} ${MONTHS[w.mo - 1] ?? pad(w.mo)} ${w.y}, ${pad(w.h)}:${pad(w.mi)}`;
}

/** "7 Dec 2026, 23:05" from a local wall clock 'YYYY-MM-DDTHH:MM:SS'. No time-zone conversion. */
export function formatWallClock(value: unknown): string | null {
    const w = parseWallClock(value);
    return w ? showWallClock(w) : null;
}

/** "7 Dec 2026, 23:05" for an instant, in the viewer's zone. */
export function formatInstant(value: unknown): string | null {
    const ms = instant(value);
    if (ms === null) return null;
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

/** "7 Dec 2026, 23:05 (3 hours ago)", or null when `value` is not an instant. */
function instantWithAge(value: unknown, nowMs: number): string | null {
    const ms = instant(value);
    const shown = formatInstant(ms);
    return ms === null || shown === null ? null : `${shown} (${formatAge(nowMs - ms)})`;
}

/** Whether a line that quotes these server values must be drawn as it is (see RingNotice.verbatim). */
function quotesBacktick(...values: string[]): boolean {
    return values.some(v => v.includes('`'));
}

function decodeNotices(ring: RingObject): RingNotice[] {
    const d = fields(ring.decode);
    const out: RingNotice[] = [];
    const add = (id: string, tone: RingNoticeTone, line: string, verbatim = false) =>
        out.push(verbatim ? { id, tone, text: line, verbatim } : { id, tone, text: line });

    const lockStops = count(d.lock_stops);
    const lastError = text(d.last_error);
    if (lastError === 'busy') {
        add('decode-busy', 'warning',
            'Decoding keeps stopping because the database is busy. It is retried, and the count clears once a run finishes.');
    } else if (lastError !== null) {
        // The error's name is the server's text.
        add('decode-error', 'problem', `Decoding stopped with an error: ${lastError}.`, true);
    }
    if (lockStops > 0 && lastError !== 'busy') {
        add('lock-stops', 'info',
            `Decoding was stopped by a busy database ${lockStops === 1 ? 'once' : `${nf.format(lockStops)} times in a row`}. It is retried.`);
    }

    const chunks = Array.isArray(d.failed_chunks) ? d.failed_chunks.filter(c => text(c) !== null) : [];
    if (chunks.length > 0) {
        add('failed-chunks', 'problem',
            `${plural(chunks.length, 'stretch', 'stretches')} of ring data could not be decoded, starting ${chunks.join(', ')}.`,
            quotesBacktick(...chunks));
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
    const state: RingState = typeof ring.state === 'string' && Object.hasOwn(STATE_LABEL, ring.state) ? ring.state : 'authorised';

    // Last upload. Without a time there is no upload to speak of.
    const up = fields(ring.last_upload);
    const uploaded = instantWithAge(up.at_ms, nowMs);
    if (uploaded === null) {
        facts.push({ id: 'last-upload', label: 'Last upload', value: 'Nothing uploaded yet' });
    } else {
        // The newest batch of a sync is usually its empty final one, so a count of 0 would be shown
        // after every sync: only a count above 0 is shown ("New ring data received" says when data came).
        const records = count(up.records);
        const device = text(up.device) ?? 'an unnamed device';
        facts.push({
            id: 'last-upload',
            label: 'Last upload',
            value: uploaded,
            detail: records > 0 ? `${plural(records, 'record')} from ${device}` : `From ${device}`,
        });
    }

    // When new ring data last arrived, and the 36-hour warning (amendment 19 S). Both come from
    // `last_new_records_received_ms` alone, never from `last_record_local`. Null: "No ring data yet"
    // and no warning. Absent (a server older than the field), or not a time: no line and no warning.
    // The warning is only for a ring in use.
    const received = ring.last_new_records_received_ms;
    const receivedMs = instant(received);
    const receivedShown = formatInstant(receivedMs);
    const receivedAge = instantWithAge(receivedMs, nowMs);
    if (received === null) {
        facts.push({ id: 'new-data-received', label: 'New ring data received', value: 'No ring data yet' });
    } else if (receivedMs !== null && receivedShown !== null && receivedAge !== null) {
        facts.push({ id: 'new-data-received', label: 'New ring data received', value: receivedAge });
        if (state === 'registered' && nowMs - receivedMs > STALE_DATA_MS) {
            notices.push({ id: 'stale-data', tone: 'problem', text: `No new ring data received since ${receivedShown}.` });
        }
    }

    // Newest ring data: the ring's own wall clock, a displayed fact only.
    const newest = formatWallClock(ring.last_record_local);
    facts.push({ id: 'newest-data', label: 'Newest ring data', value: newest ?? 'No decoded reading yet' });

    // Battery. A level outside 0 to 100 is not a level.
    const battery = fields(ring.battery);
    const percent = finite(battery.percent);
    if (percent === null || percent < 0 || percent > 100) {
        facts.push({ id: 'battery', label: 'Battery', value: 'Not reported yet' });
    } else {
        const readAt = instant(battery.at_ms);
        facts.push({
            id: 'battery',
            label: 'Battery',
            value: `${Math.round(percent)}%`,
            detail: readAt === null ? undefined : `Read ${formatAge(nowMs - readAt)}`,
        });
    }

    // Decode state
    const decode = fields(ring.decode);
    const lastError = text(decode.last_error);
    const decodeValue = lastError === 'busy'
        ? 'Waiting for the database'
        : lastError !== null
            ? 'Stopped on an error'
            : decode.pending === true ? 'New data waiting to be decoded' : 'Up to date';
    const lastOk = instantWithAge(decode.last_ok_at_ms, nowMs);
    facts.push({
        id: 'decode',
        label: 'Decoding',
        value: decodeValue,
        detail: lastOk === null ? 'No run has finished yet' : `Last finished ${lastOk}`,
    });
    notices.push(...decodeNotices(ring));

    // Stored records and volume. records_total counts records stored (new ones); records_24h counts
    // records received, so a record the phone sent again is counted again.
    facts.push({
        id: 'records',
        label: 'Records stored',
        value: nf.format(count(ring.records_total)),
        detail: `${nf.format(count(ring.records_24h))} received in the last 24 hours, repeats included`,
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
    if (instant(ring.cutover_clamped_from_ms) !== null) {
        notices.push({
            id: 'cutover-clamped',
            tone: 'info',
            text: "The ring's start was moved later so that it does not overlap readings imported from Oura. "
                + `To move it earlier, run \`cli ring set-cutover ${ring.serial} <time> --force --allow-overlap\`.`,
            // The serial is the server's text: one with a backtick in it must not end the command early.
            ...(quotesBacktick(ring.serial) ? { verbatim: true } : {}),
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

    // Key copies. A key field that is neither true nor false is unknown (the server sends null when
    // it cannot read its key file) and is shown as unknown, never as a "no".
    const key = fields(ring.key);
    const escrowed = flag(key.escrowed);
    const offline = flag(key.offline_copy_confirmed);
    const verified = flag(key.verified);
    const fingerprint = text(key.fingerprint);
    facts.push({
        id: 'key',
        label: 'Ring key',
        value: escrowed === null || offline === null
            ? 'Number of copies unknown'
            : `${nf.format(count(key.confirmed_copies))} of 2 copies confirmed`,
        detail: [
            escrowed === null ? 'Server copy unknown' : escrowed ? 'Server copy stored' : 'No server copy',
            offline === null ? 'offline copy unknown' : offline ? 'offline copy confirmed' : 'offline copy not confirmed',
            fingerprint ? `fingerprint ${fingerprint}` : escrowed === null ? 'fingerprint unknown' : null,
            verified === null ? 'proof on the ring unknown' : null,
        ].filter(Boolean).join(', '),
    });
    // The warning is the server's own sentence.
    const keyWarning = text(key.warning);
    if (keyWarning !== null) notices.push({ id: 'key-warning', tone: 'problem', text: keyWarning, verbatim: true });
    if (state === 'registered' && verified === false) {
        notices.push({ id: 'key-unverified', tone: 'warning', text: 'Key not yet proven on the ring.' });
    }

    // Device details
    const firmware = text(ring.firmware);
    const hardwareId = text(ring.hardware_id);
    const hardware = [firmware ? `firmware ${firmware}` : null, hardwareId ? `hardware ${hardwareId}` : null]
        .filter(Boolean).join(', ');
    if (hardware) facts.push({ id: 'hardware', label: 'Ring', value: hardware.charAt(0).toUpperCase() + hardware.slice(1) });

    return { serial: ring.serial, state, stateLabel: STATE_LABEL[state], facts, notices };
}

function importRetryNotices(status: ImportRetryStatus | null | undefined): RingNotice[] {
    const retry = fields(status);
    const n = count(retry.count);
    if (text(retry.retryable_sha256) !== null) {
        // The retryable copy's own age when the server sends it. Otherwise `oldest_age_s`, which is
        // that copy's age only when it is the one copy kept.
        const ageS = finite(retry.retryable_age_s) ?? (n === 1 ? finite(retry.oldest_age_s) : null);
        const days = ageS === null ? null : Math.floor(Math.max(0, ageS) / 86_400);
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

/** Null without a log, and for anything that does not say when it was received. */
function describeSyncLog(status: SyncLogStatus | null | undefined, nowMs: number): RingCardModel['syncLog'] {
    const log = fields(status);
    const received = instantWithAge(log.received_at_ms, nowMs);
    if (received === null) return null;
    return {
        fact: {
            id: 'sync-log',
            label: 'Sync log',
            value: received,
            detail: `From ${text(log.device) ?? 'an unnamed device'}, ${plural(count(log.bytes), 'byte')}`,
        },
        tail: Array.isArray(log.tail) ? log.tail.filter(line => typeof line === 'string') : [],
    };
}

/**
 * Turns a status response into the facts and warnings the card draws. `nowMs` defaults to the
 * server's own clock from the response, so ages do not depend on the viewer's clock.
 */
export function describeRingStatus(status: RingStatus, nowMs?: number): RingCardModel {
    const now = instant(nowMs) ?? instant(status.server_time_ms) ?? Date.now();
    const rings = (Array.isArray(status.rings) ? status.rings : [])
        .filter(r => typeof r === 'object' && r !== null && text(r.serial) !== null);

    // A backup time that cannot be read is treated as no backup: the warning is the safe side.
    const backupAt = instant(fields(status.backup).last_ok_at_ms);
    const backupShown = instantWithAge(backupAt, now);
    const backupNotices: RingNotice[] = [];
    let backupFact: RingFact;
    if (backupAt === null || backupShown === null) {
        backupFact = { id: 'backup', label: 'Last backup', value: 'Never' };
        backupNotices.push({ id: 'backup-missing', tone: 'problem', text: 'No backup of the server has completed yet.' });
    } else {
        backupFact = { id: 'backup', label: 'Last backup', value: backupShown };
        if (now - backupAt > STALE_BACKUP_MS) {
            backupNotices.push({
                id: 'backup-stale',
                tone: 'problem',
                text: `The last backup is ${plural(Math.floor((now - backupAt) / HOUR_MS), 'hour')} old. It should run at least every 48 hours.`,
            });
        }
    }

    // The phones allowed to upload, for the owner only. No key (a device token's view): no line.
    // Null, or anything else that is not a list: the server could not read the list, which is not
    // the same as an empty one.
    let devices: RingFact | null = null;
    if (Array.isArray(status.devices)) {
        const active = status.devices
            .filter(d => typeof d === 'object' && d !== null && !d.revoked && text(d.name) !== null)
            .map(d => d.name);
        devices = { id: 'devices', label: 'Devices allowed to upload', value: active.length ? active.join(', ') : 'None' };
    } else if (status.devices !== undefined) {
        devices = { id: 'devices', label: 'Devices allowed to upload', value: DEVICES_UNREADABLE };
    }

    return {
        scratch: status.role === 'scratch',
        rings: rings.map(r => describeRing(r, now)),
        serverNotices: importRetryNotices(status.import_retry),
        backupNotices,
        backupFact,
        devices,
        syncLog: describeSyncLog(status.sync_log, now),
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
