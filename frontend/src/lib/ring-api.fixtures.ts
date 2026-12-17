/**
 * Typed examples of the ring status response, in exactly the shapes of the ring design (v3 A4 with
 * amendments 1, 3, 10, 14, 15, 16, 17 and 19). They stand in for the route in the card's tests
 * (src/components/settings/RingCard.test.ts), which also check their field names and kinds against
 * ring-status.captured.json, an answer of the real server on main for a synthetic ring. Nothing here
 * is real data.
 */
import type { RingDecode, RingKey, RingObject, RingStatus, SyncLogStatus } from '@/lib/ring-api';

/** 2026-12-08 12:00:00 UTC. The tests run with TZ=UTC. */
export const NOW_MS = Date.UTC(2026, 11, 8, 12, 0, 0);
const HOUR = 3_600_000;

export const DECODE_CLEAN: RingDecode = {
    version: 1,
    pending: false,
    last_ok_at_ms: NOW_MS - 20 * 60_000,
    last_error: null,
    undated_records: 0,
    outside_interval_records: 0,
    approx_dated_records: 0,
    ambiguous_records: 0,
    collided_rows: 0,
    failed_records: 0,
    failed_chunks: [],
    undated_windows: 0,
    far_windows: 0,
};

export const KEY_SAFE: RingKey = {
    escrowed: true,
    fingerprint: '0123456789abcdef',
    verified: true,
    offline_copy_confirmed: true,
    confirmed_copies: 2,
    warning: null,
};

/**
 * The key block of a server that cannot read its key file (a ruling of the project lead): the four
 * key fields null, no confirmed copy, and a warning. The warning's words are the server's; these are
 * invented.
 */
export const KEY_UNREADABLE: RingKey = {
    escrowed: null,
    fingerprint: null,
    verified: null,
    offline_copy_confirmed: null,
    confirmed_copies: 0,
    warning: 'The ring key file could not be read, so the key copies cannot be checked.',
};

/** An authorised serial the app has not registered: every nullable field is null. */
export const RING_NULLS: RingObject = {
    serial: 'SYNTH0000001',
    hardware_id: null,
    firmware: null,
    state: 'authorised',
    registered_at_ms: null,
    cutover_at: null,
    cutover_utc_ms: null,
    cutover_clamped_from_ms: null,
    end_at: null,
    end_utc_ms: null,
    battery: null,
    records_total: 0,
    records_24h: 0,
    volume_warning: false,
    resume_cursor_ms: 0,
    last_upload: null,
    last_record_local: null,
    last_new_records_received_ms: null,
    export_rows_after_cutover: 0,
    decode: { ...DECODE_CLEAN, last_ok_at_ms: null },
    key: {
        escrowed: false,
        fingerprint: null,
        verified: false,
        offline_copy_confirmed: false,
        confirmed_copies: 0,
        warning: null,
    },
};

/** A registered ring with nothing to report: no warning may appear for it. */
export const RING_HEALTHY: RingObject = {
    serial: 'SYNTH0000002',
    hardware_id: 'hw-5.0',
    firmware: '2.1.7',
    state: 'registered',
    registered_at_ms: NOW_MS - 30 * 24 * HOUR,
    cutover_at: '2026-11-08T12:00:00',
    cutover_utc_ms: NOW_MS - 30 * 24 * HOUR,
    cutover_clamped_from_ms: null,
    end_at: null,
    end_utc_ms: null,
    battery: { percent: 82, at_ms: NOW_MS - 3 * HOUR },
    records_total: 1_204_331,
    records_24h: 41_250,
    volume_warning: false,
    resume_cursor_ms: 2_592_000_000,
    last_upload: { at_ms: NOW_MS - 3 * HOUR, device: 'phone', records: 5_120 },
    last_record_local: '2026-12-08T08:55:00',
    last_new_records_received_ms: NOW_MS - 3 * HOUR,
    export_rows_after_cutover: 0,
    decode: DECODE_CLEAN,
    key: KEY_SAFE,
};

/** Every counter above zero, every flag set, every warning the design lists. */
export const RING_TROUBLED: RingObject = {
    ...RING_HEALTHY,
    serial: 'SYNTH0000003',
    cutover_clamped_from_ms: NOW_MS - 31 * 24 * HOUR,
    records_24h: 512_000,
    volume_warning: true,
    last_record_local: '2026-12-06T08:00:00',
    last_new_records_received_ms: NOW_MS - 52 * HOUR,
    export_rows_after_cutover: 216,
    decode: {
        version: 1,
        pending: true,
        last_ok_at_ms: NOW_MS - 50 * HOUR,
        last_error: 'LayoutError',
        undated_records: 12,
        outside_interval_records: 7,
        approx_dated_records: 430,
        ambiguous_records: 3,
        collided_rows: 5,
        failed_records: 9,
        failed_chunks: ['2026-11-30', '2026-12-07'],
        undated_windows: 2,
        far_windows: 4,
        lock_stops: 6,
    },
    key: {
        escrowed: true,
        fingerprint: 'fedcba9876543210',
        verified: false,
        offline_copy_confirmed: false,
        confirmed_copies: 1,
        warning: 'Only one copy of the ring key is confirmed. Write the key down and confirm it in the app.',
    },
};

/** A ring whose ownership has ended; its newest data is old by design. */
export const RING_ENDED: RingObject = {
    ...RING_HEALTHY,
    serial: 'SYNTH0000004',
    state: 'ended',
    end_at: '2026-11-20T12:00:00',
    end_utc_ms: NOW_MS - 18 * 24 * HOUR,
    last_record_local: '2026-11-20T11:59:00',
    last_new_records_received_ms: NOW_MS - 18 * 24 * HOUR + 2 * HOUR,
};

export function statusWith(rings: RingObject[], extra: Partial<RingStatus> = {}): RingStatus {
    return {
        contract: 1,
        role: 'live',
        server_time_ms: NOW_MS,
        rings,
        backup: { last_ok_at_ms: NOW_MS - 5 * HOUR },
        devices: [
            { id: 'dev-1', name: 'phone', created_at: '2026-11-08T11:00:00+00:00', first_used_at: '2026-11-08T11:05:00+00:00', revoked: false },
            { id: 'dev-2', name: 'old-phone', created_at: '2026-10-01T09:00:00+00:00', first_used_at: null, revoked: true },
        ],
        import_retry: { count: 0, oldest_age_s: null, retryable_sha256: null, retryable_age_s: null },
        ...extra,
    };
}

/** A sync log (amendment 31) the phone sent 3 hours ago. Not in `statusWith`: the captured answer is older. */
export const SYNC_LOG: SyncLogStatus = {
    device: 'phone',
    received_at_ms: NOW_MS - 3 * HOUR,
    bytes: 212_304,
    tail: [
        '2026-12-08T08:58:01.120Z drain final: replay no, replaying off, confirmation none, anchor sent',
        '2026-12-08T08:58:02.004Z upload sent 12 records',
    ],
};

/** The route answers and no serial is authorised. */
export const STATUS_NO_RINGS: RingStatus = statusWith([], { backup: { last_ok_at_ms: null }, devices: [] });

/** A server that can read neither its key file nor its device list. */
export const STATUS_UNREADABLE: RingStatus = statusWith([{ ...RING_HEALTHY, key: KEY_UNREADABLE }], { devices: null });

/** Every nullable field null, and the optional top-level keys absent (as a device-token caller sees it). */
export const STATUS_NULLS: RingStatus = {
    contract: 1,
    role: 'scratch',
    server_time_ms: NOW_MS,
    rings: [RING_NULLS],
    backup: { last_ok_at_ms: null },
};

export const STATUS_HEALTHY: RingStatus = statusWith([RING_HEALTHY]);

export const STATUS_TROUBLED: RingStatus = statusWith([RING_TROUBLED], {
    backup: { last_ok_at_ms: NOW_MS - 50 * HOUR },
    import_retry: { count: 1, oldest_age_s: 3 * 86_400 + 60, retryable_sha256: 'a'.repeat(64) },
});
