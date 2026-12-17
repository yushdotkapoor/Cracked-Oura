/**
 * Tests for the Settings ring card: the status fetch, what the card says for each response, the
 * rendered markup, and the signed skin-temperature format.
 *
 * Run from `frontend/` with `npm test` (every test file), or this file alone:
 *
 *     node --experimental-strip-types --test src/components/settings/RingCard.test.ts
 *
 * No test runner is installed in this project, so this uses Node's own (`node:test`) and loads the
 * sources through Vite's server-side module loader (no port is opened). Nothing is fetched: the
 * responses are the fixtures of src/lib/ring-api.fixtures.ts and one response captured from the
 * real server, src/lib/ring-status.captured.json.
 *
 * There is no DOM library either. The fetching component is mounted with react-dom's own client on
 * the small stand-in document at the end of this file, which has just what React needs to draw the
 * card, run its effects and deliver a click.
 */
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import path from 'node:path';
import { after, before, describe, test } from 'node:test';
import { act, createElement } from 'react';
import { renderToStaticMarkup } from 'react-dom/server';
import { createServer, type ViteDevServer } from 'vite';

process.env.TZ = 'UTC';

type RingApi = typeof import('@/lib/ring-api');
type Fixtures = typeof import('@/lib/ring-api.fixtures');
type Api = typeof import('@/lib/api');
type Card = typeof import('@/components/settings/RingCard');
type Format = typeof import('@/components/drilldown/format');
type Settings = typeof import('@/pages/SettingsPage');
type RingObject = import('@/lib/ring-api').RingObject;
type RingStatus = import('@/lib/ring-api').RingStatus;
type RingCardState = import('@/lib/ring-api').RingCardState;

const HOUR = 3_600_000;

let vite: ViteDevServer;
let ringApi: RingApi;
let fx: Fixtures;
let api: Api;
let card: Card;
let format: Format;
let settings: Settings;

before(async () => {
    // Only the loader is wanted: no config file (its dev proxy is not used), no port, no file watcher.
    vite = await createServer({
        configFile: false,
        root: process.cwd(),
        resolve: { alias: { '@': path.resolve(process.cwd(), 'src') } },
        logLevel: 'error',
        appType: 'custom',
        server: { middlewareMode: true, ws: false, hmr: false, watch: null },
        optimizeDeps: { noDiscovery: true, include: [] },
    });
    ringApi = await vite.ssrLoadModule('/src/lib/ring-api.ts') as RingApi;
    fx = await vite.ssrLoadModule('/src/lib/ring-api.fixtures.ts') as Fixtures;
    api = await vite.ssrLoadModule('/src/lib/api.ts') as Api;
    card = await vite.ssrLoadModule('/src/components/settings/RingCard.tsx') as Card;
    format = await vite.ssrLoadModule('/src/components/drilldown/format.ts') as Format;
    settings = await vite.ssrLoadModule('/src/pages/SettingsPage.tsx') as Settings;
});

after(async () => {
    await vite.close();
});

// -----------------------------------------------------------------------------
// Helpers
// -----------------------------------------------------------------------------

function describeOne(ring: RingObject, extra: Partial<RingStatus> = {}) {
    const model = ringApi.describeRingStatus(fx.statusWith([ring], extra));
    return { model, view: model.rings[0] };
}

function ids(notices: { id: string }[]): string[] {
    return notices.map(n => n.id);
}

function textOf(notices: { id: string; text: string }[], id: string): string {
    const found = notices.find(n => n.id === id);
    assert.ok(found, `notice ${id} is missing; got ${ids(notices).join(', ') || 'none'}`);
    return found.text;
}

function fact(facts: { id: string; value: string; detail?: string }[], id: string) {
    const found = facts.find(f => f.id === id);
    assert.ok(found, `fact ${id} is missing`);
    return found;
}

/** A healthy ring with one decode counter changed. */
function withDecode(patch: Partial<RingObject['decode']>): RingObject {
    return { ...fx.RING_HEALTHY, decode: { ...fx.DECODE_CLEAN, ...patch } };
}

function unescape(markup: string): string {
    return markup.replace(/&#x27;/g, "'").replace(/&quot;/g, '"').replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&amp;/g, '&');
}

function html(state: RingCardState, onRetry?: () => void): string {
    return unescape(renderToStaticMarkup(createElement(card.RingCardView, { state, onRetry })));
}

/** Only what a reader sees: the markup without its tags and attributes. */
function visibleText(state: RingCardState): string {
    return unescape(renderToStaticMarkup(createElement(card.RingCardView, { state })).replace(/<[^>]*>/g, ' '));
}

/** Runs `run` as a viewer in the given time zone, then puts the zone back. */
function inZone<T>(zone: string, run: () => T): T {
    const original = process.env.TZ;
    process.env.TZ = zone;
    try {
        return run();
    } finally {
        process.env.TZ = original;
    }
}

const ZONES = ['UTC', 'Pacific/Auckland'];

function ready(status: RingStatus): RingCardState {
    return { phase: 'ready', model: ringApi.describeRingStatus(status) };
}

/** Replaces `fetch` for one call and records what was asked. */
async function withFetch<T>(response: () => Response | Promise<Response>, run: (calls: string[]) => Promise<T>): Promise<T> {
    const original = globalThis.fetch;
    const calls: string[] = [];
    globalThis.fetch = (async (input: RequestInfo | URL) => {
        calls.push(String(input));
        return response();
    }) as typeof fetch;
    try {
        return await run(calls);
    } finally {
        globalThis.fetch = original;
    }
}

function json(status: number, body: unknown): Response {
    return new Response(JSON.stringify(body), { status, headers: { 'content-type': 'application/json' } });
}

// -----------------------------------------------------------------------------
// The fetch
// -----------------------------------------------------------------------------

describe('fetchRingStatus', () => {
    test('asks the status route once and returns the response', async () => {
        await withFetch(() => json(200, fx.STATUS_HEALTHY), async calls => {
            const result = await ringApi.fetchRingStatus();
            assert.deepEqual(calls, ['/api/ring/v1/status']);
            assert.deepEqual(result, { kind: 'ok', status: fx.STATUS_HEALTHY });
        });
    });

    test('a 404 means the server has no ring routes, not an error', async () => {
        await withFetch(() => json(404, { detail: 'Not Found' }), async () => {
            assert.deepEqual(await ringApi.fetchRingStatus(), { kind: 'absent' });
        });
    });

    test('a 500 is thrown, not reported as absent', async () => {
        await withFetch(() => json(500, { detail: 'boom' }), async () => {
            await assert.rejects(ringApi.fetchRingStatus(), (err: unknown) => err instanceof api.ApiError && err.status === 500);
        });
    });

    test('a 403 is thrown, not reported as absent', async () => {
        await withFetch(() => json(403, { detail: 'scope' }), async () => {
            await assert.rejects(ringApi.fetchRingStatus(), (err: unknown) => err instanceof api.ApiError && err.status === 403);
        });
    });

    test('an answer that is not a status object is thrown', async () => {
        await withFetch(() => new Response('<!doctype html><html></html>', { status: 200, headers: { 'content-type': 'text/html' } }), async () => {
            await assert.rejects(ringApi.fetchRingStatus(), (err: unknown) => err instanceof api.ApiError);
        });
        await withFetch(() => json(200, { contract: 1 }), async () => {
            await assert.rejects(ringApi.fetchRingStatus(), (err: unknown) => err instanceof api.ApiError);
        });
    });

    test('an unreachable server is thrown with status 0', async () => {
        await withFetch(() => Promise.reject(new TypeError('fetch failed')), async () => {
            await assert.rejects(ringApi.fetchRingStatus(), (err: unknown) => err instanceof api.ApiError && err.status === 0);
        });
    });
});

describe('loadRingCardState', () => {
    test('200 settles on the described status', async () => {
        await withFetch(() => json(200, fx.STATUS_TROUBLED), async () => {
            assert.deepEqual(await ringApi.loadRingCardState(), { phase: 'ready', model: ringApi.describeRingStatus(fx.STATUS_TROUBLED) });
        });
    });

    test('404 settles on the empty state', async () => {
        await withFetch(() => json(404, { detail: 'Not Found' }), async () => {
            assert.deepEqual(await ringApi.loadRingCardState(), { phase: 'absent' });
        });
    });

    test('a server error and an unreachable server settle on the error state, with the reason', async () => {
        await withFetch(() => json(500, { detail: 'boom' }), async () => {
            assert.deepEqual(await ringApi.loadRingCardState(), { phase: 'error', message: 'boom' });
        });
        await withFetch(() => Promise.reject(new TypeError('fetch failed')), async () => {
            assert.deepEqual(await ringApi.loadRingCardState(), { phase: 'error', message: 'Cannot reach the Cracked Oura server.' });
        });
    });

    test('a sparse response still draws, and one without a ring list settles on the error state', async () => {
        await withFetch(() => json(200, { rings: [{ serial: 'X', decode: null, key: null }], backup: null }), async () => {
            const state = await ringApi.loadRingCardState();
            assert.equal(state?.phase, 'ready');
        });
        await withFetch(() => json(200, { rings: 'none' }), async () => {
            assert.equal((await ringApi.loadRingCardState())?.phase, 'error');
        });
    });

    test('an aborted call settles on nothing', async () => {
        await withFetch(() => Promise.reject(new DOMException('aborted', 'AbortError')), async () => {
            assert.equal(await ringApi.loadRingCardState(), null);
        });
    });
});

// -----------------------------------------------------------------------------
// What the card says
// -----------------------------------------------------------------------------

describe('describeRingStatus', () => {
    test('a healthy ring has every fact and no warning at all', () => {
        const { model, view } = describeOne(fx.RING_HEALTHY);
        assert.deepEqual(view.notices, []);
        assert.deepEqual(model.backupNotices, []);
        assert.deepEqual(model.serverNotices, []);
        assert.equal(model.scratch, false);
        assert.equal(view.stateLabel, 'Active');
        assert.deepEqual(fact(view.facts, 'last-upload'), {
            id: 'last-upload', label: 'Last upload', value: '8 Dec 2026, 09:00 (3 hours ago)', detail: '5,120 records from phone',
        });
        assert.deepEqual(fact(view.facts, 'new-data-received'), {
            id: 'new-data-received', label: 'New ring data received', value: '8 Dec 2026, 09:00 (3 hours ago)',
        });
        assert.equal(fact(view.facts, 'newest-data').value, '8 Dec 2026, 08:55');
        assert.deepEqual(fact(view.facts, 'battery'), { id: 'battery', label: 'Battery', value: '82%', detail: 'Read 3 hours ago' });
        assert.equal(fact(view.facts, 'decode').value, 'Up to date');
        assert.equal(fact(view.facts, 'decode').detail, 'Last finished 8 Dec 2026, 11:40 (20 minutes ago)');
        assert.equal(fact(view.facts, 'records').value, '1,204,331');
        assert.equal(fact(view.facts, 'records').detail, '41,250 received in the last 24 hours, repeats included');
        assert.equal(fact(view.facts, 'interval').value, '8 Nov 2026, 12:00');
        assert.equal(fact(view.facts, 'key').value, '2 of 2 copies confirmed');
        assert.equal(fact(view.facts, 'key').detail, 'Server copy stored, offline copy confirmed, fingerprint 0123456789abcdef');
        assert.equal(fact(view.facts, 'hardware').value, 'Firmware 2.1.7, hardware hw-5.0');
        assert.equal(model.backupFact.value, '8 Dec 2026, 07:00 (5 hours ago)');
        assert.equal(model.devices?.value, 'phone');
    });

    test('every nullable field null: nothing throws and each fact says so', () => {
        const model = ringApi.describeRingStatus(fx.STATUS_NULLS);
        const view = model.rings[0];
        assert.equal(model.scratch, true);
        assert.equal(model.devices, null);
        assert.deepEqual(model.serverNotices, []);
        assert.equal(view.stateLabel, 'Waiting for the app to register it');
        assert.equal(fact(view.facts, 'last-upload').value, 'Nothing uploaded yet');
        assert.equal(fact(view.facts, 'new-data-received').value, 'No ring data yet');
        assert.equal(fact(view.facts, 'newest-data').value, 'No decoded reading yet');
        assert.equal(fact(view.facts, 'battery').value, 'Not reported yet');
        assert.equal(fact(view.facts, 'decode').detail, 'No run has finished yet');
        assert.equal(fact(view.facts, 'interval').value, 'Not started');
        assert.equal(fact(view.facts, 'interval').detail, undefined);
        assert.equal(fact(view.facts, 'key').value, '0 of 2 copies confirmed');
        assert.equal(fact(view.facts, 'key').detail, 'No server copy, offline copy not confirmed');
        assert.equal(view.facts.some(f => f.id === 'hardware'), false);
        // No data yet is not "no new data since": an unregistered ring raises no ring warning.
        assert.deepEqual(view.notices, []);
        assert.equal(model.backupFact.value, 'Never');
        assert.deepEqual(ids(model.backupNotices), ['backup-missing']);
    });

    test('records stored but none decoded: the newest-reading line does not claim there is no ring data', () => {
        const ring = { ...fx.RING_HEALTHY, last_record_local: null, last_new_records_received_ms: undefined };
        assert.equal(fact(describeOne(ring).view.facts, 'newest-data').value, 'No decoded reading yet');
        const seen = visibleText(ready(fx.statusWith([ring])));
        assert.match(seen, /Records stored\s+1,204,331/);
        assert.match(seen, /Newest ring data\s+No decoded reading yet/);
        assert.doesNotMatch(seen, /no (ring )?data yet/i);
    });

    test('an ended ring shows its end and no warning', () => {
        assert.deepEqual(describeOne(fx.RING_ENDED).view.notices, []);
        assert.equal(fact(describeOne(fx.RING_ENDED).view.facts, 'interval').detail, 'Until 20 Nov 2026, 12:00');
    });

    test('the backup warning starts just after 48 hours, and when there is no backup', () => {
        const at48 = describeOne(fx.RING_HEALTHY, { backup: { last_ok_at_ms: fx.NOW_MS - 48 * HOUR } });
        assert.deepEqual(at48.model.backupNotices, []);
        const over = describeOne(fx.RING_HEALTHY, { backup: { last_ok_at_ms: fx.NOW_MS - 50 * HOUR } });
        assert.deepEqual(over.model.backupNotices, [{
            id: 'backup-stale', tone: 'problem', text: 'The last backup is 50 hours old. It should run at least every 48 hours.',
        }]);
        const never = describeOne(fx.RING_HEALTHY, { backup: { last_ok_at_ms: null } });
        assert.deepEqual(never.model.backupNotices, [{ id: 'backup-missing', tone: 'problem', text: 'No backup of the server has completed yet.' }]);
    });

    test('each decode counter shows its own line only above zero', () => {
        const cases: [Partial<RingObject['decode']>, string, string][] = [
            [{ undated_windows: 3 }, 'undated-windows', '3 bedtime records could not be dated, so their sleep sessions are missing.'],
            [{ undated_windows: 1 }, 'undated-windows', '1 bedtime record could not be dated, so its sleep session is missing.'],
            [{ far_windows: 4 }, 'far-windows',
                '4 bedtime records arrived far from the night they describe. Rest and awake labels near a week boundary may be wrong.'],
            [{ far_windows: 1 }, 'far-windows',
                '1 bedtime record arrived far from the night it describes. Rest and awake labels near a week boundary may be wrong.'],
            [{ ambiguous_records: 3 }, 'ambiguous-records', '3 records could belong to more than one restart of the ring, so their times are a guess.'],
            [{ collided_rows: 5 }, 'collided-rows', '5 ring readings are hidden by a reading from Oura or another ring.'],
            [{ outside_interval_records: 7 }, 'outside-interval', "7 records are dated outside this ring's start and end and are not shown."],
            [{ undated_records: 12 }, 'undated-records', '12 records could not be dated and are not shown.'],
            [{ approx_dated_records: 1430 }, 'approx-dated', "1,430 records are dated from the phone's clock for now and may shift slightly."],
            [{ failed_records: 9 }, 'failed-records', '9 records could not be decoded.'],
            [{ failed_chunks: ['2026-11-30', '2026-12-07'] }, 'failed-chunks',
                '2 stretches of ring data could not be decoded, starting 2026-11-30, 2026-12-07.'],
            [{ lock_stops: 6 }, 'lock-stops', 'Decoding was stopped by a busy database 6 times in a row. It is retried.'],
            [{ lock_stops: 1 }, 'lock-stops', 'Decoding was stopped by a busy database once. It is retried.'],
            // Exactly one: the line is there, in the singular.
            [{ failed_chunks: ['2026-11-30'] }, 'failed-chunks', '1 stretch of ring data could not be decoded, starting 2026-11-30.'],
            [{ failed_records: 1 }, 'failed-records', '1 record could not be decoded.'],
            [{ undated_records: 1 }, 'undated-records', '1 record could not be dated and is not shown.'],
            [{ outside_interval_records: 1 }, 'outside-interval', "1 record is dated outside this ring's start and end and is not shown."],
            [{ ambiguous_records: 1 }, 'ambiguous-records', '1 record could belong to more than one restart of the ring, so its time is a guess.'],
            [{ collided_rows: 1 }, 'collided-rows', '1 ring reading is hidden by a reading from Oura or another ring.'],
            [{ approx_dated_records: 1 }, 'approx-dated', "1 record is dated from the phone's clock for now and may shift slightly."],
        ];
        for (const [patch, id, text] of cases) {
            const { view } = describeOne(withDecode(patch));
            assert.deepEqual(view.notices.map(n => [n.id, n.text]), [[id, text]], JSON.stringify(patch));
        }
        // Zero, and a server that does not send the key at all, show nothing.
        const { undated_windows: _u, far_windows: _f, ...older } = fx.DECODE_CLEAN;
        void _u; void _f;
        assert.deepEqual(describeOne({ ...fx.RING_HEALTHY, decode: older as RingObject['decode'] }).view.notices, []);
    });

    test('a last_error of "busy" is a lock message; any other is shown by name', () => {
        const busy = describeOne(withDecode({ last_error: 'busy', lock_stops: 20 }));
        assert.deepEqual(busy.view.notices, [{
            id: 'decode-busy', tone: 'warning',
            text: 'Decoding keeps stopping because the database is busy. It is retried, and the count clears once a run finishes.',
        }]);
        assert.equal(fact(busy.view.facts, 'decode').value, 'Waiting for the database');

        const failed = describeOne(withDecode({ last_error: 'LayoutError' }));
        assert.deepEqual(failed.view.notices, [{
            id: 'decode-error', tone: 'problem', text: 'Decoding stopped with an error: LayoutError.', verbatim: true,
        }]);
        assert.equal(fact(failed.view.facts, 'decode').value, 'Stopped on an error');

        assert.equal(fact(describeOne(withDecode({ pending: true })).view.facts, 'decode').value, 'New data waiting to be decoded');
    });

    test('the cutover clamp line appears only when the start was moved, with the serial in the command', () => {
        const { view } = describeOne({ ...fx.RING_HEALTHY, cutover_clamped_from_ms: fx.NOW_MS - 31 * 24 * HOUR });
        assert.deepEqual(view.notices, [{
            id: 'cutover-clamped', tone: 'info',
            text: "The ring's start was moved later so that it does not overlap readings imported from Oura. "
                + 'To move it earlier, run `cli ring set-cutover SYNTH0000002 <time> --force --allow-overlap`.',
        }]);
        // A clamp from instant 0 is still a clamp.
        assert.deepEqual(ids(describeOne({ ...fx.RING_HEALTHY, cutover_clamped_from_ms: 0 }).view.notices), ['cutover-clamped']);
    });

    test('export_rows_after_cutover shows its line only above zero', () => {
        const { view } = describeOne({ ...fx.RING_HEALTHY, export_rows_after_cutover: 216 });
        assert.deepEqual(view.notices, [{
            id: 'export-rows-after-cutover', tone: 'warning',
            text: "216 readings imported from Oura lie after this ring's start. "
                + "Run `cli ring set-cutover` to move the start if they should stay Oura's.",
        }]);
        assert.equal(textOf(describeOne({ ...fx.RING_HEALTHY, export_rows_after_cutover: 1 }).view.notices, 'export-rows-after-cutover'),
            "1 reading imported from Oura lies after this ring's start. Run `cli ring set-cutover` to move the start if they should stay Oura's.");
    });

    test('the volume warning follows the flag, not the count', () => {
        const flagged = describeOne({ ...fx.RING_HEALTHY, volume_warning: true, records_24h: 512_000 });
        assert.deepEqual(flagged.view.notices, [{
            id: 'volume', tone: 'warning', text: '512,000 records arrived in the last 24 hours, far more than a normal day.',
        }]);
        assert.deepEqual(describeOne({ ...fx.RING_HEALTHY, volume_warning: false, records_24h: 512_000 }).view.notices, []);
    });

    test('the key-copy warning is the server text; an unproven key is named only on a registered ring', () => {
        const warning = 'Only one copy of the ring key is confirmed.';
        const oneCopy = describeOne({ ...fx.RING_HEALTHY, key: { ...fx.KEY_SAFE, offline_copy_confirmed: false, confirmed_copies: 1, warning } });
        assert.deepEqual(oneCopy.view.notices, [{ id: 'key-warning', tone: 'problem', text: warning, verbatim: true }]);
        assert.equal(fact(oneCopy.view.facts, 'key').value, '1 of 2 copies confirmed');

        const unproven = describeOne({ ...fx.RING_HEALTHY, key: { ...fx.KEY_SAFE, verified: false } });
        assert.deepEqual(unproven.view.notices, [{ id: 'key-unverified', tone: 'warning', text: 'Key not yet proven on the ring.' }]);
        assert.deepEqual(describeOne({ ...fx.RING_NULLS, key: { ...fx.KEY_SAFE, verified: false } }).view.notices, []);
        assert.deepEqual(describeOne({ ...fx.RING_ENDED, key: { ...fx.KEY_SAFE, verified: false } }).view.notices, []);
    });

    test('the retry-copy line advises a retry only when a copy can be retried', () => {
        const line = (import_retry: RingStatus['import_retry']) => describeOne(fx.RING_HEALTHY, { import_retry }).model.serverNotices;
        assert.deepEqual(line({ count: 1, oldest_age_s: 3 * 86_400 + 60, retryable_sha256: 'a'.repeat(64) }), [{
            id: 'import-retry', tone: 'warning', text: 'A failed import is kept for retry (made 3 days ago). Run `cli import-retry --newest`.',
        }]);
        assert.equal(line({ count: 1, oldest_age_s: 86_400, retryable_sha256: 'a'.repeat(64) })[0].text,
            'A failed import is kept for retry (made 1 day ago). Run `cli import-retry --newest`.');
        assert.equal(line({ count: 1, oldest_age_s: 3_600, retryable_sha256: 'a'.repeat(64) })[0].text,
            'A failed import is kept for retry (made today). Run `cli import-retry --newest`.');
        // With several copies the oldest age is not the retryable copy's age, so no age is claimed.
        assert.equal(line({ count: 2, oldest_age_s: 20 * 86_400, retryable_sha256: 'a'.repeat(64) })[0].text,
            'A failed import is kept for retry. Run `cli import-retry --newest`.');
        // Kept but not retryable: never advise the retry.
        assert.deepEqual(line({ count: 2, oldest_age_s: 31 * 86_400, retryable_sha256: null }), [{
            id: 'import-retry-stale', tone: 'info',
            text: '2 failed imports are kept but will not be retried (expired, or older than the last completed import). They are removed after 30 days.',
        }]);
        assert.equal(line({ count: 1, oldest_age_s: 31 * 86_400, retryable_sha256: null })[0].text,
            '1 failed import is kept but will not be retried (expired, or older than the last completed import). It is removed after 30 days.');
        assert.deepEqual(line({ count: 0, oldest_age_s: null, retryable_sha256: null }), []);
        assert.deepEqual(line(undefined), []);
    });

    test('import_retry: null (the server could not read its kept copies) draws no retry line', () => {
        const status = fx.statusWith([fx.RING_HEALTHY], { import_retry: null });
        assert.deepEqual(ringApi.describeRingStatus(status).serverNotices, []);
        assert.doesNotMatch(visibleText(ready(status)), /failed import|import-retry/);
        assert.deepEqual(ringApi.describeRingStatus({ ...fx.STATUS_NO_RINGS, import_retry: null }).serverNotices, []);
    });

    test('the retry-copy line takes the age of the retryable copy when the server sends it', () => {
        const sha = 'a'.repeat(64);
        const text = (import_retry: RingStatus['import_retry']) => describeOne(fx.RING_HEALTHY, { import_retry }).model.serverNotices[0].text;
        // Several copies kept: the oldest is 20 days old, the retryable one 2.
        assert.equal(text({ count: 3, oldest_age_s: 20 * 86_400, retryable_sha256: sha, retryable_age_s: 2 * 86_400 + 5 }),
            'A failed import is kept for retry (made 2 days ago). Run `cli import-retry --newest`.');
        // It wins over oldest_age_s also when one copy is kept.
        assert.equal(text({ count: 1, oldest_age_s: 9 * 86_400, retryable_sha256: sha, retryable_age_s: 86_400 }),
            'A failed import is kept for retry (made 1 day ago). Run `cli import-retry --newest`.');
        assert.equal(text({ count: 2, oldest_age_s: 9 * 86_400, retryable_sha256: sha, retryable_age_s: 0 }),
            'A failed import is kept for retry (made today). Run `cli import-retry --newest`.');
        // Null or unreadable: today's behaviour.
        for (const retryable_age_s of [null, undefined, '3'] as unknown as number[]) {
            assert.equal(text({ count: 1, oldest_age_s: 3 * 86_400, retryable_sha256: sha, retryable_age_s }),
                'A failed import is kept for retry (made 3 days ago). Run `cli import-retry --newest`.');
            assert.equal(text({ count: 2, oldest_age_s: 3 * 86_400, retryable_sha256: sha, retryable_age_s }),
                'A failed import is kept for retry. Run `cli import-retry --newest`.');
        }
        // No retryable copy: the age is not used.
        assert.deepEqual(ids(describeOne(fx.RING_HEALTHY, {
            import_retry: { count: 1, oldest_age_s: 40 * 86_400, retryable_sha256: null, retryable_age_s: 86_400 },
        }).model.serverNotices), ['import-retry-stale']);
    });

    test('an upload or a battery reading without its value falls back, it is not drawn as nonsense', () => {
        const hollowUpload = { at_ms: null, device: null, records: null } as unknown as RingObject['last_upload'];
        assert.deepEqual(fact(describeOne({ ...fx.RING_HEALTHY, last_upload: hollowUpload }).view.facts, 'last-upload'),
            { id: 'last-upload', label: 'Last upload', value: 'Nothing uploaded yet' });
        const hollowBattery = { percent: null, at_ms: null } as unknown as RingObject['battery'];
        assert.deepEqual(fact(describeOne({ ...fx.RING_HEALTHY, battery: hollowBattery }).view.facts, 'battery'),
            { id: 'battery', label: 'Battery', value: 'Not reported yet' });

        // One part missing: the rest is still shown, and nothing is invented for the missing part.
        const upload = (patch: object) => fact(describeOne({
            ...fx.RING_HEALTHY, last_upload: { ...fx.RING_HEALTHY.last_upload, ...patch } as RingObject['last_upload'],
        }).view.facts, 'last-upload');
        assert.equal(upload({ at_ms: 'x' }).value, 'Nothing uploaded yet');
        assert.equal(upload({ at_ms: 1e20 }).value, 'Nothing uploaded yet');
        assert.deepEqual([upload({ records: null }).value, upload({ records: null }).detail], ['8 Dec 2026, 09:00 (3 hours ago)', 'From phone']);
        assert.equal(upload({ device: null }).detail, '5,120 records from an unnamed device');
        assert.equal(upload({ device: 7 }).detail, '5,120 records from an unnamed device');
        assert.equal(upload({ records: 1 }).detail, '1 record from phone');

        // The empty final batch of a sync (or a count that is not one) is not shown as "0 records".
        for (const records of [0, -3, '5']) {
            assert.equal(upload({ records }).detail, 'From phone', JSON.stringify(records));
            assert.doesNotMatch(visibleText(ready(fx.statusWith([{
                ...fx.RING_HEALTHY, last_upload: { ...fx.RING_HEALTHY.last_upload, records } as RingObject['last_upload'],
            }]))), /\b0 records/, JSON.stringify(records));
        }

        const battery = (patch: object) => fact(describeOne({
            ...fx.RING_HEALTHY, battery: { ...fx.RING_HEALTHY.battery, ...patch } as RingObject['battery'],
        }).view.facts, 'battery');
        assert.deepEqual(battery({ at_ms: null }), { id: 'battery', label: 'Battery', value: '82%', detail: undefined });
        assert.equal(battery({ percent: null }).value, 'Not reported yet');
        assert.equal(battery({ percent: '82' }).value, 'Not reported yet');
        assert.equal(battery({ percent: 101 }).value, 'Not reported yet');
        assert.equal(battery({ percent: -1 }).value, 'Not reported yet');
        assert.equal(battery({ percent: 0 }).value, '0%');
        assert.equal(battery({ percent: 100 }).value, '100%');
    });

    test('an instant that cannot be read is treated as missing', () => {
        for (const bad of [null, undefined, '1796731200000', 1e20, -1e20, true, {}, []] as unknown as number[]) {
            const label = JSON.stringify(bad) ?? 'undefined';
            const { model, view } = describeOne(
                { ...fx.RING_HEALTHY, cutover_clamped_from_ms: bad, decode: { ...fx.DECODE_CLEAN, last_ok_at_ms: bad } },
                { backup: { last_ok_at_ms: bad } },
            );
            assert.equal(fact(view.facts, 'decode').detail, 'No run has finished yet', label);
            assert.deepEqual(view.notices, [], label);
            assert.equal(model.backupFact.value, 'Never', label);
            assert.deepEqual(ids(model.backupNotices), ['backup-missing'], label);
            // An unreadable server clock falls back to the viewer's; the ages are then from a real clock.
            const viewerClock = ringApi.describeRingStatus({ ...fx.STATUS_HEALTHY, server_time_ms: bad });
            assert.match(viewerClock.backupFact.value, /^8 Dec 2026, 07:00 \((just now|[\d,]+ (minute|hour|day)s? ago)\)$/, label);
        }
    });

    test('server text is marked to be drawn as it is; the card\'s own lines are not', () => {
        const { view } = describeOne({
            ...fx.RING_HEALTHY,
            cutover_clamped_from_ms: 0,
            export_rows_after_cutover: 2,
            decode: { ...fx.DECODE_CLEAN, last_error: 'Layout`Error`', failed_chunks: ['2026-11-30'] },
            key: { ...fx.KEY_SAFE, warning: 'Run `rm` now' },
        });
        const verbatim = Object.fromEntries(view.notices.map(n => [n.id, n.verbatim === true]));
        assert.deepEqual(verbatim, {
            'decode-error': true, 'failed-chunks': false, 'cutover-clamped': false, 'export-rows-after-cutover': false, 'key-warning': true,
        });
        // Server values quoted inside one of the card's lines: a backtick in them makes the line verbatim.
        const odd = describeOne({
            ...fx.RING_HEALTHY, serial: 'SY`NTH', cutover_clamped_from_ms: 0, decode: { ...fx.DECODE_CLEAN, failed_chunks: ['2026`11'] },
        });
        assert.deepEqual(odd.view.notices.map(n => [n.id, n.verbatim === true]), [['failed-chunks', true], ['cutover-clamped', true]]);
    });

    test('the troubled fixture raises every line the design lists, once each', () => {
        const model = ringApi.describeRingStatus(fx.STATUS_TROUBLED);
        assert.deepEqual(ids(model.rings[0].notices).sort(), [
            'ambiguous-records', 'approx-dated', 'collided-rows', 'cutover-clamped', 'decode-error', 'export-rows-after-cutover',
            'failed-chunks', 'failed-records', 'far-windows', 'key-unverified', 'key-warning', 'lock-stops', 'outside-interval',
            'stale-data', 'undated-records', 'undated-windows', 'volume',
        ]);
        assert.deepEqual(ids(model.backupNotices), ['backup-stale']);
        assert.deepEqual(ids(model.serverNotices), ['import-retry']);
    });

    test('no ring: no ring views, and the retry-copy line is still reported', () => {
        const model = ringApi.describeRingStatus({
            ...fx.STATUS_NO_RINGS, import_retry: { count: 1, oldest_age_s: 0, retryable_sha256: 'b'.repeat(64) },
        });
        assert.deepEqual(model.rings, []);
        assert.deepEqual(ids(model.serverNotices), ['import-retry']);
        assert.equal(model.devices?.value, 'None');
    });

    test('revoked devices are not listed', () => {
        assert.equal(describeOne(fx.RING_HEALTHY).model.devices?.value, 'phone');
    });

    test('ages use the server clock of the response unless a clock is given', () => {
        const later = ringApi.describeRingStatus(fx.STATUS_HEALTHY, fx.NOW_MS + 40 * HOUR);
        assert.deepEqual(ids(later.rings[0].notices), ['stale-data']);
        assert.equal(fact(later.rings[0].facts, 'battery').detail, 'Read 43 hours ago');
    });
});

// -----------------------------------------------------------------------------
// Amendment 19, S: the 36-hour warning comes from last_new_records_received_ms alone
// -----------------------------------------------------------------------------

describe('the 36-hour warning', () => {
    /** The healthy registered ring with its field `ageMs` before the server clock, and any other change. */
    function aged(ageMs: number, patch: Record<string, unknown> = {}): RingObject {
        return { ...fx.RING_HEALTHY, last_new_records_received_ms: fx.NOW_MS - ageMs, ...patch } as RingObject;
    }

    /** The ring as a server without the field sends it: the key is not there at all. */
    function withoutField(ring: RingObject): RingObject {
        const copy: Record<string, unknown> = { ...ring };
        delete copy.last_new_records_received_ms;
        assert.equal(Object.hasOwn(copy, 'last_new_records_received_ms'), false);
        return copy as unknown as RingObject;
    }

    const stale = (text: string) => [{ id: 'stale-data', tone: 'problem', text }];

    test('35 hours: no warning. 37 hours: the warning, with the time the data arrived', () => {
        const at35 = describeOne(aged(35 * HOUR)).view;
        assert.deepEqual(at35.notices, []);
        assert.equal(fact(at35.facts, 'new-data-received').value, '7 Dec 2026, 01:00 (35 hours ago)');
        const at37 = describeOne(aged(37 * HOUR)).view;
        assert.deepEqual(at37.notices, stale('No new ring data received since 6 Dec 2026, 23:00.'));
        assert.deepEqual(fact(at37.facts, 'new-data-received'), {
            id: 'new-data-received', label: 'New ring data received', value: '6 Dec 2026, 23:00 (37 hours ago)',
        });
        assert.match(visibleText(ready(fx.statusWith([aged(37 * HOUR)]))), /No new ring data received since 6 Dec 2026, 23:00\./);
    });

    test('over 36 hours: exactly 36 is no warning, one millisecond more is', () => {
        assert.deepEqual(describeOne(aged(36 * HOUR)).view.notices, []);
        assert.deepEqual(ids(describeOne(aged(36 * HOUR + 1)).view.notices), ['stale-data']);
    });

    test('null shows "No ring data yet" and no warning, whatever the newest reading says', () => {
        for (const last_record_local of ['2026-12-08T11:00:00', '2026-11-28T00:00:00', null]) {
            const ring = { ...fx.RING_HEALTHY, last_new_records_received_ms: null, last_record_local };
            const { view } = describeOne(ring);
            assert.deepEqual(view.notices, [], String(last_record_local));
            assert.deepEqual(fact(view.facts, 'new-data-received'), {
                id: 'new-data-received', label: 'New ring data received', value: 'No ring data yet',
            });
            const seen = visibleText(ready(fx.statusWith([ring])));
            assert.match(seen, /New ring data received\s+No ring data yet/);
            assert.doesNotMatch(seen, /No new ring data received since/);
        }
    });

    test('absent shows neither "No ring data yet" nor a warning, and the newest reading cannot raise one', () => {
        // A newest reading from 10 days ago, one from an hour ago and none; with and without the
        // withdrawn last_record_utc_ms that servers older than the field send, 400 hours old.
        for (const last_record_local of ['2026-11-28T00:00:00', '2026-12-08T11:00:00', null]) {
            const plain = withoutField({ ...fx.RING_HEALTHY, last_record_local });
            const withUtc = { ...plain, last_record_utc_ms: fx.NOW_MS - 400 * HOUR } as RingObject;
            for (const ring of [plain, withUtc]) {
                for (const zone of ZONES) {
                    inZone(zone, () => {
                        const label = `${last_record_local} ${zone}`;
                        const { view } = describeOne(ring);
                        assert.deepEqual(view.notices, [], label);
                        assert.equal(view.facts.some(f => f.id === 'new-data-received'), false, label);
                        const seen = visibleText(ready(fx.statusWith([ring])));
                        assert.doesNotMatch(seen, /No ring data yet|New ring data received|No new ring data/, label);
                    });
                }
            }
        }
    });

    test('an ended ring at 37 hours shows no warning, nor does a ring not yet registered', () => {
        const ended = { ...fx.RING_ENDED, last_new_records_received_ms: fx.NOW_MS - 37 * HOUR };
        assert.deepEqual(describeOne(ended).view.notices, []);
        assert.equal(fact(describeOne(ended).view.facts, 'new-data-received').value, '6 Dec 2026, 23:00 (37 hours ago)');
        assert.deepEqual(describeOne({ ...fx.RING_NULLS, last_new_records_received_ms: fx.NOW_MS - 37 * HOUR }).view.notices, []);
        // 400 hours: still none.
        assert.deepEqual(describeOne({ ...fx.RING_ENDED, last_new_records_received_ms: fx.NOW_MS - 400 * HOUR }).view.notices, []);
    });

    test('a field 37 hours old warns whatever last_record_local says', () => {
        for (const last_record_local of ['2026-12-08T11:59:00', '2026-11-28T00:00:00', null, 'not a time']) {
            assert.deepEqual(describeOne(aged(37 * HOUR, { last_record_local })).view.notices,
                stale('No new ring data received since 6 Dec 2026, 23:00.'), String(last_record_local));
        }
        // Nor does a fresh last_record_utc_ms (withdrawn, still sent by servers older than the field) hide it.
        assert.deepEqual(ids(describeOne(aged(37 * HOUR, { last_record_utc_ms: fx.NOW_MS - 60_000 })).view.notices), ['stale-data']);
    });

    test('a field 1 hour old shows no warning whatever last_record_local says', () => {
        for (const last_record_local of ['2026-11-28T00:00:00', '2026-12-01T00:00:00', null]) {
            for (const zone of ZONES) {
                inZone(zone, () => {
                    assert.deepEqual(describeOne(aged(HOUR, { last_record_local })).view.notices, [], `${last_record_local} ${zone}`);
                    assert.deepEqual(describeOne(aged(HOUR, { last_record_local, last_record_utc_ms: fx.NOW_MS - 240 * HOUR })).view.notices, []);
                });
            }
        }
    });

    test('the warning follows the field, not the last upload', () => {
        const recentUpload = { last_upload: { at_ms: fx.NOW_MS - 60_000, device: 'phone', records: 1 } };
        assert.deepEqual(ids(describeOne(aged(37 * HOUR, recentUpload)).view.notices), ['stale-data']);
        const oldUpload = { last_upload: { at_ms: fx.NOW_MS - 100 * HOUR, device: 'phone', records: 1 } };
        assert.deepEqual(describeOne(aged(HOUR, oldUpload)).view.notices, []);
    });

    test('the age is the same for a viewer in any zone; the time is shown in the viewer\'s zone', () => {
        inZone('UTC', () => {
            assert.deepEqual(describeOne(aged(37 * HOUR)).view.notices, stale('No new ring data received since 6 Dec 2026, 23:00.'));
            assert.deepEqual(describeOne(aged(35 * HOUR)).view.notices, []);
        });
        // Auckland is UTC+13 in December.
        inZone('Pacific/Auckland', () => {
            assert.deepEqual(describeOne(aged(37 * HOUR)).view.notices, stale('No new ring data received since 7 Dec 2026, 12:00.'));
            assert.deepEqual(describeOne(aged(35 * HOUR)).view.notices, []);
        });
    });

    test('a field that is not a time is treated like an absent one', () => {
        for (const bad of ['soon', '1796731200000', 1e20, -1e20, true, {}, []]) {
            const { view } = describeOne(aged(0, { last_new_records_received_ms: bad, last_record_local: '2026-11-28T00:00:00' }));
            assert.deepEqual(view.notices, [], JSON.stringify(bad));
            assert.equal(view.facts.some(f => f.id === 'new-data-received'), false, JSON.stringify(bad));
        }
    });

    test('the age is measured from the server clock of the response', () => {
        // The response's server clock is 37 hours after the field; the viewer's clock plays no part.
        const status = fx.statusWith([aged(0)], { server_time_ms: fx.NOW_MS + 37 * HOUR });
        assert.deepEqual(ids(ringApi.describeRingStatus(status).rings[0].notices), ['stale-data']);
        assert.deepEqual(ringApi.describeRingStatus(fx.statusWith([aged(0)], { server_time_ms: fx.NOW_MS + 35 * HOUR })).rings[0].notices, []);
    });
});

// -----------------------------------------------------------------------------
// A server that cannot read one of its files (ruling of the project lead)
// -----------------------------------------------------------------------------

describe('a key file or device list the server cannot read', () => {
    const UNKNOWN_DETAIL = 'Server copy unknown, offline copy unknown, fingerprint unknown, proof on the ring unknown';
    const SAYS_NO = /No server copy|not confirmed|not yet proven|copies confirmed|Key not/;

    test('an unreadable key block: the warning is the server\'s text, and every key field is unknown', () => {
        for (const ring of [fx.RING_HEALTHY, fx.RING_NULLS, fx.RING_ENDED]) {
            const { view } = describeOne({ ...ring, key: fx.KEY_UNREADABLE });
            assert.deepEqual(view.notices.filter(n => n.id.startsWith('key')), [
                { id: 'key-warning', tone: 'problem', text: fx.KEY_UNREADABLE.warning, verbatim: true },
            ], ring.serial);
            assert.deepEqual(fact(view.facts, 'key'), {
                id: 'key', label: 'Ring key', value: 'Number of copies unknown', detail: UNKNOWN_DETAIL,
            }, ring.serial);
        }
        // On a healthy registered ring the warning is the one line, and nothing reads as "no".
        assert.deepEqual(ids(describeOne({ ...fx.RING_HEALTHY, key: fx.KEY_UNREADABLE }).view.notices), ['key-warning']);
        const seen = visibleText(ready(fx.STATUS_UNREADABLE));
        assert.ok(seen.includes(fx.KEY_UNREADABLE.warning ?? ''), seen);
        assert.ok(seen.includes('Number of copies unknown'));
        assert.doesNotMatch(seen, SAYS_NO);
    });

    test('the warning is drawn as it is, backticks and all', () => {
        const warning = 'Could not read `ring_keys.json`.';
        const out = html(ready(fx.statusWith([{ ...fx.RING_HEALTHY, key: { ...fx.KEY_UNREADABLE, warning } }])));
        assert.ok(out.includes(warning), out);
        assert.doesNotMatch(out, /<code/);
    });

    test('each key field that is unknown is unknown on its own; the known ones keep their words', () => {
        const key = (patch: Record<string, unknown>) => {
            const { view } = describeOne({ ...fx.RING_HEALTHY, key: { ...fx.KEY_SAFE, ...patch } as RingObject['key'] });
            const f = fact(view.facts, 'key');
            return [f.value, f.detail, ids(view.notices).join(' ')];
        };
        assert.deepEqual(key({ verified: null }),
            ['2 of 2 copies confirmed', 'Server copy stored, offline copy confirmed, fingerprint 0123456789abcdef, proof on the ring unknown', '']);
        assert.deepEqual(key({ verified: false }),
            ['2 of 2 copies confirmed', 'Server copy stored, offline copy confirmed, fingerprint 0123456789abcdef', 'key-unverified']);
        assert.deepEqual(key({ escrowed: null, fingerprint: null, confirmed_copies: 1 }),
            ['Number of copies unknown', 'Server copy unknown, offline copy confirmed, fingerprint unknown', '']);
        assert.deepEqual(key({ offline_copy_confirmed: null, confirmed_copies: 1 }),
            ['Number of copies unknown', 'Server copy stored, offline copy unknown, fingerprint 0123456789abcdef', '']);
        // A known "no" is still a "no".
        assert.deepEqual(key({ escrowed: false, fingerprint: null, offline_copy_confirmed: false, confirmed_copies: 0 }),
            ['0 of 2 copies confirmed', 'No server copy, offline copy not confirmed', '']);
        // Text where a yes or no belongs is not a yes or no.
        assert.deepEqual(key({ escrowed: 'yes', offline_copy_confirmed: 'true', verified: 0 }),
            ['Number of copies unknown', 'Server copy unknown, offline copy unknown, fingerprint 0123456789abcdef, proof on the ring unknown', '']);
    });

    test('"devices": null says the list cannot be read, not that it is empty', () => {
        const model = ringApi.describeRingStatus(fx.STATUS_UNREADABLE);
        assert.deepEqual(model.devices, { id: 'devices', label: 'Devices allowed to upload', value: 'The device list cannot be read.' });
        const seen = visibleText(ready(fx.STATUS_UNREADABLE));
        assert.match(seen, /Devices allowed to upload\s+The device list cannot be read\./);
        assert.doesNotMatch(seen, /\bNone\b/);
        // Any other value that is not a list cannot be read either.
        for (const devices of ['x', 0, {}, true]) {
            assert.equal(describeOne(fx.RING_HEALTHY, { devices } as unknown as Partial<RingStatus>).model.devices?.value,
                'The device list cannot be read.', JSON.stringify(devices));
        }
    });

    test('a missing devices key stays as before: no device line', () => {
        const status = fx.statusWith([fx.RING_HEALTHY]);
        delete status.devices;
        assert.equal(ringApi.describeRingStatus(status).devices, null);
        assert.doesNotMatch(visibleText(ready(status)), /Devices allowed to upload|cannot be read/);
        // An empty list is an empty list.
        assert.equal(describeOne(fx.RING_HEALTHY, { devices: [] }).model.devices?.value, 'None');
    });
});

// -----------------------------------------------------------------------------
// A response captured from the real server
// -----------------------------------------------------------------------------
//
// src/lib/ring-status.captured.json is GET /api/ring/v1/status as the server on main (525fe8d, with
// the WP1 follow-up) answered it, unedited: a scratch data directory (instance role scratch, the device
// `phone`), the serial SYNTHETIC0001 authorised and registered, three synthetic nights from
// backend/src/devtools/synthetic_ring.py (seed 7, from four days before the capture) uploaded through
// the real routes, then the status fetched with a launch token (the owner's view, so with `devices`).
// That server sends last_new_records_received_ms (amendment 19 S), here the time the nights arrived,
// and no longer sends last_record_utc_ms, which amendment 17 S withdrew.

describe('the status captured from the real server', () => {
    const captured = JSON.parse(readFileSync(path.resolve(process.cwd(), 'src/lib/ring-status.captured.json'), 'utf8')) as RingStatus;
    const copy = () => structuredClone(captured);

    type Kind = 'null' | 'boolean' | 'number' | 'string' | 'array' | 'object';
    const kindOf = (value: unknown): Kind => (value === null ? 'null' : Array.isArray(value) ? 'array' : typeof value as Kind);

    /** Every key path of a response, array places as `*`, with the kinds of value seen there. */
    function shape(value: unknown, prefix = '', out = new Map<string, Set<Kind>>()): Map<string, Set<Kind>> {
        if (typeof value !== 'object' || value === null) return out;
        const entries: [string, unknown][] = Array.isArray(value) ? value.map(v => ['*', v]) : Object.entries(value);
        for (const [key, child] of entries) {
            const at = prefix ? `${prefix}.${key}` : key;
            if (!out.has(at)) out.set(at, new Set());
            out.get(at)?.add(kindOf(child));
            shape(child, at, out);
        }
        return out;
    }

    test('it is the owner\'s view of a registered synthetic ring on a scratch server', () => {
        assert.equal(captured.role, 'scratch');
        assert.deepEqual(captured.rings.map(r => [r.serial, r.state]), [['SYNTHETIC0001', 'registered']]);
        assert.ok(Array.isArray(captured.devices));
        assert.equal(Object.hasOwn(captured.rings[0], 'last_new_records_received_ms'), true);
        assert.equal(Object.hasOwn(captured.rings[0], 'last_record_utc_ms'), false);
    });

    test('every field of the card\'s own fixtures has the name and kind the server sends', () => {
        const server = shape(captured);
        // The richest typed fixture: a registered ring with every block filled in, and devices.
        const card = shape(fx.statusWith([fx.RING_HEALTHY]));
        const onlyCard = [...card.keys()].filter(k => !server.has(k));
        const onlyServer = [...server.keys()].filter(k => !card.has(k));
        assert.deepEqual(onlyCard, []);
        assert.deepEqual(onlyServer, []);
        for (const [at, kinds] of server) {
            const theirs = [...kinds].filter(k => k !== 'null').sort();
            const ours = [...(card.get(at) ?? [])].filter(k => k !== 'null').sort();
            // Null on one side is a nullable field; otherwise the kinds must agree.
            if (theirs.length > 0 && ours.length > 0) assert.deepEqual(theirs, ours, at);
        }
    });

    test('the card draws it as it should', () => {
        const model = ringApi.describeRingStatus(captured);
        assert.equal(model.scratch, true);
        assert.equal(model.rings.length, 1);
        const view = model.rings[0];
        assert.deepEqual([view.serial, view.state, view.stateLabel], ['SYNTHETIC0001', 'registered', 'Active']);
        // The scratch server holds no key: the server's own warning, and the key is not proven.
        assert.deepEqual(view.notices, [
            { id: 'key-warning', tone: 'problem', text: "Fewer than two confirmed copies of this ring's key exist.", verbatim: true },
            { id: 'key-unverified', tone: 'warning', text: 'Key not yet proven on the ring.' },
        ]);
        assert.deepEqual(view.facts, [
            // The last batch of a session is its final one, which carries no record: no count is shown.
            { id: 'last-upload', label: 'Last upload', value: '9 Dec 2026, 08:33 (just now)', detail: 'From phone' },
            // The batch before it, the last one with records, arrived in the same second.
            { id: 'new-data-received', label: 'New ring data received', value: '9 Dec 2026, 08:33 (just now)' },
            // No decoder runs on main, so there is no heart-rate row of this ring yet.
            { id: 'newest-data', label: 'Newest ring data', value: 'No decoded reading yet' },
            // The battery reading is the synthetic phone's, from the generated nights.
            { id: 'battery', label: 'Battery', value: '70%', detail: 'Read 24 hours ago' },
            { id: 'decode', label: 'Decoding', value: 'New data waiting to be decoded', detail: 'No run has finished yet' },
            { id: 'records', label: 'Records stored', value: '15,906', detail: '15,906 received in the last 24 hours, repeats included' },
            { id: 'interval', label: 'Ring data from', value: '9 Dec 2026, 08:33', detail: undefined },
            { id: 'key', label: 'Ring key', value: '0 of 2 copies confirmed', detail: 'No server copy, offline copy not confirmed' },
            { id: 'hardware', label: 'Ring', value: 'Firmware 0.0.1-synthetic, hardware synthetic-hw' },
        ]);
        assert.deepEqual(model.backupFact, { id: 'backup', label: 'Last backup', value: 'Never' });
        assert.deepEqual(ids(model.backupNotices), ['backup-missing']);
        assert.deepEqual(model.serverNotices, []);
        assert.deepEqual(model.devices, { id: 'devices', label: 'Devices allowed to upload', value: 'phone' });

        const seen = visibleText(ready(captured));
        assert.doesNotMatch(seen, NONSENSE);
        // New data just arrived: its line, and no 36-hour warning.
        assert.match(seen, /New ring data received\s+9 Dec 2026, 08:33 \(just now\)/);
        assert.doesNotMatch(seen, /No ring data yet|No new ring data/);
        // Records are stored, so no line may read as "no data yet".
        assert.doesNotMatch(seen, /no (ring )?data yet/i);
        for (const text of ['This is a scratch instance', 'SYNTHETIC0001', 'Active', "Fewer than two confirmed copies of this ring's key exist.",
            'From phone', '15,906', 'New data waiting to be decoded', 'No backup of the server has completed yet.', 'phone']) {
            assert.ok(seen.includes(text), `missing: ${text}`);
        }
        // After the empty final batch of the sync, the card does not say "0 records".
        assert.equal(captured.rings[0].last_upload?.records, 0);
        assert.doesNotMatch(seen, /\b0 records/);
    });

    test('the same response with amendment 19\'s field null, absent, 35 hours and 37 hours old', () => {
        const withField = (value: number | null | undefined) => {
            const status = copy();
            if (value === undefined) delete status.rings[0].last_new_records_received_ms;
            else status.rings[0].last_new_records_received_ms = value;
            return ringApi.describeRingStatus(status).rings[0];
        };
        // Absent (a server older than the field): no line and no warning.
        const absent = withField(undefined);
        assert.equal(absent.facts.some(f => f.id === 'new-data-received'), false);
        assert.deepEqual(ids(absent.notices), ['key-warning', 'key-unverified']);
        const nullView = withField(null);
        assert.equal(fact(nullView.facts, 'new-data-received').value, 'No ring data yet');
        assert.deepEqual(ids(nullView.notices), ['key-warning', 'key-unverified']);
        assert.deepEqual(ids(withField(captured.server_time_ms - 35 * HOUR).notices), ['key-warning', 'key-unverified']);
        const at37 = withField(captured.server_time_ms - 37 * HOUR);
        assert.deepEqual(ids(at37.notices), ['stale-data', 'key-warning', 'key-unverified']);
        assert.equal(textOf(at37.notices, 'stale-data'), 'No new ring data received since 7 Dec 2026, 19:33.');
    });

    test('the device-token view of it (no devices key) has no device line; the unreadable shapes draw as unknown', () => {
        const deviceView = copy();
        delete deviceView.devices;
        assert.equal(ringApi.describeRingStatus(deviceView).devices, null);
        const unreadable = copy();
        unreadable.devices = null;
        unreadable.rings[0].key = fx.KEY_UNREADABLE;
        const model = ringApi.describeRingStatus(unreadable);
        assert.equal(model.devices?.value, 'The device list cannot be read.');
        assert.deepEqual(ids(model.rings[0].notices), ['key-warning']);
        assert.equal(fact(model.rings[0].facts, 'key').value, 'Number of copies unknown');
    });
});

describe('time formats', () => {
    test('wall clocks are shown without conversion', () => {
        assert.equal(ringApi.formatWallClock('2026-03-08T02:30:00'), '8 Mar 2026, 02:30');
        assert.equal(ringApi.formatWallClock(null), null);
        assert.equal(ringApi.formatWallClock('yesterday'), null);
    });

    test('ages', () => {
        assert.equal(ringApi.formatAge(59_000), 'just now');
        assert.equal(ringApi.formatAge(-5_000), 'just now');
        assert.equal(ringApi.formatAge(60_000), '1 minute ago');
        assert.equal(ringApi.formatAge(47 * HOUR), '47 hours ago');
        assert.equal(ringApi.formatAge(48 * HOUR), '2 days ago');
    });
});

// -----------------------------------------------------------------------------
// The rendered card
// -----------------------------------------------------------------------------

describe('RingCardView', () => {
    test('route absent: the empty state', () => {
        const out = html({ phase: 'absent' });
        assert.match(out, /No ring connected/);
        assert.match(out, /does not accept ring uploads yet/);
    });

    test('no ring: the empty state, without ring or backup lines', () => {
        const out = html(ready(fx.STATUS_NO_RINGS));
        assert.match(out, /No ring connected/);
        assert.match(out, /No ring is allowed to upload to this server yet/);
        assert.doesNotMatch(out, /backup/i);
        assert.doesNotMatch(out, /data-ring=/);
        // A readable list, empty or not, is not drawn before the first ring.
        assert.doesNotMatch(out, /Devices allowed to upload/);
        assert.doesNotMatch(html(ready({ ...fx.STATUS_NO_RINGS, devices: fx.statusWith([]).devices })), /Devices allowed to upload/);
    });

    test('no ring and "devices": null: the device list problem is still drawn', () => {
        const seen = visibleText(ready({ ...fx.STATUS_NO_RINGS, devices: null }));
        assert.match(seen, /No ring connected/);
        assert.match(seen, /Devices allowed to upload\s+The device list cannot be read\./);
        assert.doesNotMatch(seen, /\bNone\b|backup/i);
    });

    test('the sync log: its time, age, phone and size, and its last lines in a closed section', () => {
        for (const status of [{ ...fx.STATUS_HEALTHY, sync_log: fx.SYNC_LOG }, { ...fx.STATUS_NO_RINGS, sync_log: fx.SYNC_LOG }]) {
            const out = html(ready(status));
            assert.match(visibleText(ready(status)), /Sync log\s+8 Dec 2026, 09:00 \(3 hours ago\)\s+From phone, 212,304 bytes\s+Last lines/);
            assert.match(out, /<details><summary[^>]*>Last lines<\/summary><pre/);
            assert.ok(out.includes(`>${fx.SYNC_LOG.tail.join('\n')}</pre></details>`));
            assert.equal(out.split('data-fact="sync-log"').length, 2);
        }
    });

    test('a line of the sync log is drawn as text: no tag, no code, no link', () => {
        const line = '2026-12-08T08:58:01.120Z app <img src=x onerror="alert(1)"> `cli ring x` [a](javascript:b)';
        const sync_log = { ...fx.SYNC_LOG, device: '<b>phone</b>', tail: [line] };
        const state = ready({ ...fx.STATUS_HEALTHY, sync_log });
        const raw = renderToStaticMarkup(createElement(card.RingCardView, { state }));
        assert.doesNotMatch(raw, /<img|<b>|<a /);
        assert.match(raw, /<pre[^>]*>2026-12-08T08:58:01\.120Z app &lt;img src=x onerror=&quot;alert\(1\)&quot;&gt; `cli ring x` \[a\]\(javascript:b\)<\/pre>/);
        assert.match(raw, /From &lt;b&gt;phone&lt;\/b&gt;/);
    });

    test('no sync log, or one of a wrong shape: nothing of it is drawn', () => {
        const wrong = [null, undefined, 'x', 7, true, [], {}, [fx.SYNC_LOG], { ...fx.SYNC_LOG, received_at_ms: 'now' }, { ...fx.SYNC_LOG, received_at_ms: null }];
        for (const status of [fx.STATUS_HEALTHY, fx.STATUS_NO_RINGS]) {
            for (const sync_log of wrong) {
                const out = html(ready({ ...status, sync_log } as unknown as RingStatus));
                assert.doesNotMatch(out, /Sync log|<details|<pre/, JSON.stringify(sync_log));
            }
            assert.equal(html(ready({ ...status, sync_log: null })), html(ready(status)));
        }
        // Received, but the rest cannot be read: the time alone, and no empty section.
        for (const tail of [null, 'x', {}, [], [null, 3, {}]]) {
            const state = ready({ ...fx.STATUS_HEALTHY, sync_log: { received_at_ms: fx.SYNC_LOG.received_at_ms, tail } } as unknown as RingStatus);
            assert.match(visibleText(state), /Sync log\s+8 Dec 2026, 09:00 \(3 hours ago\)\s+From an unnamed device, 0 bytes/);
            assert.doesNotMatch(html(state), /<details/, JSON.stringify(tail));
        }
    });

    test('loading and error states', () => {
        assert.match(html({ phase: 'loading' }), /Loading ring status/);
        const out = html({ phase: 'error', message: 'Cannot reach the Cracked Oura server.' });
        assert.match(out, /Ring status is not available/);
        assert.match(out, /Cannot reach the Cracked Oura server\./);
    });

    test('every nullable field null renders', () => {
        const out = html(ready(fx.STATUS_NULLS));
        assert.match(out, /SYNTH0000001/);
        assert.match(out, /Waiting for the app to register it/);
        assert.match(out, /Nothing uploaded yet/);
        assert.match(out, /No ring data yet/);
        assert.match(out, /No decoded reading yet/);
        assert.match(out, /Not reported yet/);
        assert.match(out, /This is a scratch instance/);
        assert.match(out, /No backup of the server has completed yet\./);
        assert.doesNotMatch(out, /null|undefined|NaN/);
    });

    test('a healthy ring renders its facts and no notice', () => {
        const out = html(ready(fx.STATUS_HEALTHY));
        for (const text of ['SYNTH0000002', 'Active', 'Last upload', '5,120 records from phone', 'Newest ring data', '8 Dec 2026, 08:55',
            'Battery', '82%', 'Decoding', 'Up to date', 'Ring key', '2 of 2 copies confirmed', 'Last backup', 'Devices allowed to upload']) {
            assert.ok(out.includes(text), `missing: ${text}`);
        }
        assert.doesNotMatch(out, /data-notice=/);
        assert.doesNotMatch(out, /null|undefined|NaN/);
    });

    test('a troubled ring renders every line, with commands as code', () => {
        const out = html(ready(fx.STATUS_TROUBLED));
        const model = ringApi.describeRingStatus(fx.STATUS_TROUBLED);
        const all = [...model.rings[0].notices, ...model.backupNotices, ...model.serverNotices];
        assert.equal(all.length, 19);
        for (const notice of all) {
            assert.ok(out.includes(`data-notice="${notice.id}"`), `notice ${notice.id} is not drawn`);
        }
        for (const text of [
            'No new ring data received since 6 Dec 2026, 08:00.',
            '2 stretches of ring data could not be decoded, starting 2026-11-30, 2026-12-07.',
            'Only one copy of the ring key is confirmed.',
            'The last backup is 50 hours old.',
            '216 readings imported from Oura lie after this ring',
            '2 bedtime records could not be dated',
            '4 bedtime records arrived far from the night they describe.',
            '<code class="break-all rounded bg-white/[0.08] px-1 py-0.5 font-mono text-[12px]">cli import-retry --newest</code>',
            '>cli ring set-cutover SYNTH0000003 <time> --force --allow-overlap</code>',
        ]) {
            assert.ok(out.includes(text), `missing: ${text}`);
        }
        assert.doesNotMatch(out, /`/);
    });

    test('server text is drawn as it is: its backticks never become a command', () => {
        const out = html(ready(fx.statusWith([{
            ...fx.RING_HEALTHY,
            decode: { ...fx.DECODE_CLEAN, last_error: 'Layout`Error`' },
            key: { ...fx.KEY_SAFE, warning: 'Run `rm -rf` now, said `the server`' },
        }])));
        assert.ok(out.includes('Run `rm -rf` now, said `the server`'), out);
        assert.ok(out.includes('Decoding stopped with an error: Layout`Error`.'), out);
        assert.doesNotMatch(out, /<code/);
        // The card's own command next to them is still code.
        const mixed = html(ready(fx.statusWith([{
            ...fx.RING_HEALTHY, export_rows_after_cutover: 3, key: { ...fx.KEY_SAFE, warning: 'a `b` c' },
        }])));
        assert.ok(mixed.includes('a `b` c'));
        assert.equal(mixed.match(/<code/g)?.length, 1);
        assert.ok(mixed.includes('>cli ring set-cutover</code>'));
    });

    test('the error state is an alert, with Try again only when a retry is possible', () => {
        const state: RingCardState = { phase: 'error', message: 'boom' };
        const out = html(state, () => undefined);
        assert.match(out, /<div role="alert"><div><p[^>]*>Ring status is not available<\/p><p[^>]*>boom<\/p><\/div><\/div>/);
        assert.match(out, /<button[^>]* type="button"[^>]*>.*Try again<\/button>/);
        assert.doesNotMatch(html(state), /<button|Try again/);
        assert.doesNotMatch(html({ phase: 'loading' }, () => undefined), /<button|role="alert"/);
        assert.match(html({ phase: 'loading' }), /role="status" aria-label="Loading ring status"/);
    });

    test('lines are announced: a group with a problem as an alert, any other politely', () => {
        const groups = (out: string) => [...out.matchAll(/<div role="(alert|status)"><ul[^>]*>(.*?)<\/ul><\/div>/g)]
            .map(m => [m[1], [...m[2].matchAll(/data-notice="([^"]+)"/g)].map(n => n[1]).join(' ')]);
        // Warnings and notes only.
        assert.deepEqual(groups(html(ready(fx.statusWith([withDecode({ far_windows: 1, approx_dated_records: 1 })])))),
            [['status', 'far-windows approx-dated']]);
        // One problem among them, and a backup problem below.
        assert.deepEqual(groups(html(ready(fx.statusWith([withDecode({ far_windows: 1, failed_records: 1 })], { backup: { last_ok_at_ms: null } })))),
            [['alert', 'failed-records far-windows'], ['alert', 'backup-missing']]);
        // Every line of the card is inside one of the groups.
        const troubled = html(ready(fx.STATUS_TROUBLED));
        assert.equal(groups(troubled).flatMap(g => g[1].split(' ')).length, 19);
        assert.equal(troubled.match(/data-notice=/g)?.length, 19);
        // No line, no region.
        assert.doesNotMatch(html(ready(fx.STATUS_HEALTHY)), /role="(alert|status)"/);
    });

    test('the card can take focus from a script but is not a tab stop', () => {
        assert.match(html({ phase: 'loading' }), /^<section[^>]*tabindex="-1"[^>]*aria-label="Ring"/);
    });

    test('two rings are both drawn', () => {
        const out = html(ready(fx.statusWith([fx.RING_ENDED, fx.RING_HEALTHY])));
        assert.match(out, /data-ring="SYNTH0000004"/);
        assert.match(out, /data-ring="SYNTH0000002"/);
    });
});

// -----------------------------------------------------------------------------
// Responses that break the stated shape
// -----------------------------------------------------------------------------

type Json = null | boolean | number | string | Json[] | { [key: string]: Json };
type Path = (string | number)[];

/** Every place in a JSON value, as the keys that lead to it. The value itself (the empty path) is not listed. */
function paths(value: Json, prefix: Path = []): Path[] {
    if (typeof value !== 'object' || value === null) return [];
    const keys: (string | number)[] = Array.isArray(value) ? value.map((_, i) => i) : Object.keys(value);
    return keys.flatMap(key => {
        const here = [...prefix, key];
        return [here, ...paths((value as Record<string | number, Json>)[key], here)];
    });
}

/** A deep copy with the value at `path` replaced; `undefined` removes the key. */
function replaced(value: Json, path: Path, replacement: Json | undefined): Json {
    const copy = structuredClone(value);
    let at = copy as Record<string | number, Json>;
    for (const key of path.slice(0, -1)) at = at[key] as Record<string | number, Json>;
    const last = path[path.length - 1];
    if (replacement === undefined) delete at[last];
    else at[last] = replacement;
    return copy;
}

/** Every leaf replaced by `replacement`; objects and arrays keep their shape. */
function hollowed(value: Json, replacement: Json): Json {
    if (Array.isArray(value)) return value.map(v => hollowed(v, replacement));
    if (typeof value === 'object' && value !== null) {
        return Object.fromEntries(Object.entries(value).map(([k, v]) => [k, hollowed(v, replacement)]));
    }
    return replacement;
}

/** What must never reach a reader: a value drawn without being understood. */
const NONSENSE = /\bnull\b|undefined|NaN|Invalid|\[object|\btrue\b|\bfalse\b|Infinity/;

describe('a response that breaks the stated shape', () => {
    /** The troubled fixture with every optional addition, so that every field the card reads is present. */
    function full(): Json {
        return structuredClone(fx.statusWith([fx.RING_TROUBLED, fx.RING_ENDED], {
            backup: { last_ok_at_ms: fx.NOW_MS - 50 * HOUR },
            import_retry: { count: 2, oldest_age_s: 9 * 86_400, retryable_sha256: 'a'.repeat(64), retryable_age_s: 3 * 86_400 },
            sync_log: fx.SYNC_LOG,
        })) as unknown as Json;
    }

    /** Describes and draws a response; fails on a throw or on nonsense in what a reader sees. */
    function draw(status: Json, label: string): string {
        let seen: string;
        try {
            seen = visibleText({ phase: 'ready', model: ringApi.describeRingStatus(status as unknown as RingStatus) });
        } catch (err) {
            assert.fail(`${label}: ${String(err)}`);
        }
        assert.doesNotMatch(seen, NONSENSE, label);
        return seen;
    }

    test('the full response has every field the fuzz is meant to reach', () => {
        const all = paths(full()).map(p => p.join('.'));
        assert.equal(all.length, 126);
        for (const key of ['rings.0.last_new_records_received_ms', 'rings.1.last_new_records_received_ms', 'rings.0.last_upload.at_ms', 'rings.0.battery.percent', 'rings.0.decode.lock_stops',
            'rings.0.key.warning', 'rings.1.end_at', 'backup.last_ok_at_ms', 'devices.1.revoked', 'import_retry.retryable_age_s', 'server_time_ms', 'sync_log.tail.1']) {
            assert.ok(all.includes(key), key);
        }
        draw(full(), 'unchanged');
    });

    test('any one field null, missing or of the wrong kind: the card still draws, without nonsense', () => {
        const replacements: (Json | undefined)[] = [null, undefined, 'x', '', 0, 12, -1, 1.5, 1e20, -1e20, true, false, {}, [], [null], { at_ms: null }];
        let drawn = 0;
        for (const path of paths(full())) {
            for (const replacement of replacements) {
                draw(replaced(full(), path, replacement), `${path.join('.')} = ${JSON.stringify(replacement) ?? 'missing'}`);
                drawn += 1;
            }
        }
        assert.equal(drawn, 126 * 16);
    });

    test('every field null at once, and every field of one wrong kind at once', () => {
        for (const replacement of [null, 'x', 12, -1, 1e20, true, false] as Json[]) {
            const label = `all = ${JSON.stringify(replacement)}`;
            const status = hollowed(full(), replacement) as { rings: { serial: Json }[] };
            // With a readable serial the rings are drawn, and every fact falls back.
            status.rings.forEach((ring, i) => { ring.serial = `SYNTH000000${i}`; });
            const seen = draw(status as unknown as Json, label);
            assert.match(seen, /SYNTH0000000/, label);
            if (typeof replacement !== 'number') {
                for (const text of ['Nothing uploaded yet', 'No decoded reading yet', 'Not reported yet', 'No run has finished yet', 'Not started',
                    'Never', 'No backup of the server has completed yet.']) {
                    assert.ok(seen.includes(text), `${label}: missing "${text}"`);
                }
            }
            // Key fields that are not true or false are unknown, not "no".
            if (typeof replacement === 'boolean') {
                assert.ok(seen.includes('0 of 2 copies confirmed'), label);
            } else {
                assert.ok(seen.includes('Number of copies unknown'), label);
                assert.doesNotMatch(seen, /No server copy|not confirmed|not yet proven/, label);
            }
            if (replacement === null) {
                assert.ok(seen.includes('Server copy unknown, offline copy unknown, fingerprint unknown, proof on the ring unknown'), label);
            }
            // Null is "no ring data yet"; any other kind is not a time, so no such line.
            assert.equal(seen.includes('No ring data yet'), replacement === null, label);
            assert.doesNotMatch(seen, /No new ring data received/, label);
        }
        // Null in every field including the serials: no ring is drawn, and nothing throws.
        assert.match(draw(hollowed(full(), null), 'all null'), /No ring connected/);
    });

    test('a ring list with entries that are not rings draws the rings that are', () => {
        const status = { ...fx.STATUS_HEALTHY, rings: [null, 7, 'ring', [], {}, { serial: 9 }, { serial: '' }, fx.RING_HEALTHY] } as unknown as Json;
        const model = ringApi.describeRingStatus(status as unknown as RingStatus);
        assert.deepEqual(model.rings.map(r => r.serial), ['SYNTH0000002']);
        draw(status, 'mixed ring list');
    });

    test('a state the card does not know is shown as waiting, also one named like a built-in property', () => {
        for (const state of ['toString', 'constructor', '__proto__', 'paused', null, 3]) {
            const view = describeOne({ ...fx.RING_HEALTHY, state } as unknown as RingObject).view;
            assert.deepEqual([view.state, view.stateLabel], ['authorised', 'Waiting for the app to register it'], String(state));
        }
    });

    test('a wall clock that names no real time is not shown', () => {
        for (const bad of ['2026-13-01T00:00:00', '2026-00-10T00:00:00', '2026-12-32T00:00:00', '2026-12-08T24:00:00', '2026-12-08T10:60:00', 7, {}]) {
            assert.equal(ringApi.formatWallClock(bad), null, String(bad));
        }
        const view = describeOne({ ...fx.RING_HEALTHY, last_record_local: '2026-13-01T00:00:00', cutover_at: '2026-12-08T24:00:00' }).view;
        assert.equal(fact(view.facts, 'newest-data').value, 'No decoded reading yet');
        assert.equal(fact(view.facts, 'interval').value, 'Not started');
    });
});

// -----------------------------------------------------------------------------
// The mounted card: its effect, its retry and its error boundary
// -----------------------------------------------------------------------------

describe('RingCard, mounted', () => {
    let dom: FakeDocument;
    let createRoot: typeof import('react-dom/client').createRoot;
    const globals = globalThis as Record<string, unknown>;
    const mounted: { unmount: () => void }[] = [];

    before(async () => {
        dom = new FakeDocument();
        globals.window = dom.defaultView;
        globals.document = dom;
        globals.IS_REACT_ACT_ENVIRONMENT = true;
        // Loaded only now: react-dom's client looks for a document when it is first loaded.
        ({ createRoot } = await import('react-dom/client'));
    });

    after(() => {
        delete globals.window;
        delete globals.document;
        delete globals.IS_REACT_ACT_ENVIRONMENT;
    });

    /** Mounts the card on a page with one other line, so a test can see whether the page survives. */
    async function mount(props: Parameters<Card['RingCard']>[0] = {}) {
        const container = dom.createElement('div');
        dom.body.appendChild(container);
        const root = createRoot(container as unknown as Element);
        const render = (next: Parameters<Card['RingCard']>[0]) => act(async () => {
            root.render(createElement('div', null, createElement('p', null, 'Rest of the page'), createElement(card.RingCard, next)));
        });
        await render(props);
        const handle = {
            container,
            render,
            unmount() {
                act(() => root.unmount());
                if (container.parentNode) dom.body.removeChild(container);
            },
        };
        mounted.push(handle);
        return handle;
    }

    /** Lets pending promises and effects run until `done` holds. */
    async function settle(done: () => boolean, what: string): Promise<void> {
        for (let i = 0; i < 200 && !done(); i += 1) {
            await act(async () => { await new Promise(resolve => setTimeout(resolve, 0)); });
        }
        assert.ok(done(), `timed out waiting for: ${what}`);
    }

    /**
     * How many elements below `root` match. Elements are never handed to an assertion themselves:
     * each carries React's bookkeeping, far too large to print when a check fails.
     */
    function count(root: FakeElement, match: (element: FakeElement) => boolean): number {
        let n = 0;
        root.find(element => {
            if (match(element)) n += 1;
            return false;
        });
        return n;
    }

    function cleanup() {
        for (const m of mounted.splice(0)) m.unmount();
    }

    /** `fetch` answering each call with the next response; the last one repeats. */
    function fetchSequence(...responses: (() => Response | Promise<Response>)[]) {
        const original = globalThis.fetch;
        const calls: string[] = [];
        globalThis.fetch = (async (input: RequestInfo | URL) => {
            calls.push(String(input));
            return responses[Math.min(calls.length, responses.length) - 1]();
        }) as typeof fetch;
        return { calls, restore: () => { globalThis.fetch = original; } };
    }

    test('asks the server once when mounted and shows the answer', async () => {
        let answer: (response: Response) => void = () => undefined;
        const server = fetchSequence(() => new Promise<Response>(resolve => { answer = resolve; }));
        try {
            const { container } = await mount();
            // Before the answer: the call is out, the loading state is shown, and nothing of the ring.
            assert.deepEqual(server.calls, ['/api/ring/v1/status']);
            assert.equal(count(container, e => e.getAttribute('aria-label') === 'Loading ring status'), 1);
            assert.doesNotMatch(container.textContent, /SYNTH0000002/);
            answer(json(200, fx.STATUS_HEALTHY));
            await settle(() => container.textContent.includes('SYNTH0000002'), 'the ring to be shown');
            assert.equal(count(container, e => e.getAttribute('aria-label') === 'Loading ring status'), 0);
            assert.match(container.textContent, /5,120 records from phone/);
            assert.deepEqual(server.calls, ['/api/ring/v1/status']);
            // Drawing the answer does not ask again.
            await act(async () => { await new Promise(resolve => setTimeout(resolve, 5)); });
            assert.equal(server.calls.length, 1);
        } finally {
            cleanup();
            server.restore();
        }
    });

    test('Try again asks the server again, shows the new answer, and leaves focus on the card', async () => {
        let answer: (response: Response) => void = () => undefined;
        const server = fetchSequence(() => json(500, { detail: 'boom' }), () => new Promise<Response>(resolve => { answer = resolve; }));
        try {
            const { container } = await mount();
            await settle(() => container.textContent.includes('Ring status is not available'), 'the error state');
            assert.equal(server.calls.length, 1);
            const alert = container.find(e => e.getAttribute('role') === 'alert');
            assert.equal(alert?.textContent, 'Ring status is not availableboom');

            const button = container.find(e => e.tagName === 'BUTTON');
            assert.equal(button?.textContent, 'Try again');
            assert.ok(button);
            button.focus();
            assert.ok(dom.activeElement === button, 'the button did not take focus');
            await act(async () => { button.click(); });

            // At once, before the server answers: asked again, loading shown, the error and its button
            // gone, and focus on the card rather than nowhere.
            assert.equal(server.calls.length, 2);
            assert.equal(count(container, e => e.getAttribute('aria-label') === 'Loading ring status'), 1);
            const section = container.find(e => e.tagName === 'SECTION');
            assert.equal(section?.getAttribute('aria-label'), 'Ring');
            assert.ok(dom.activeElement === section, `focus is on ${dom.activeElement.tagName}, not on the card`);
            assert.equal(count(container, e => e.tagName === 'BUTTON'), 0);
            assert.doesNotMatch(container.textContent, /Ring status is not available/);

            answer(json(200, fx.STATUS_HEALTHY));
            await settle(() => container.textContent.includes('SYNTH0000002'), 'the ring to be shown after the retry');
            assert.equal(server.calls.length, 2);
            assert.ok(dom.activeElement === section, `focus is on ${dom.activeElement.tagName}, not on the card`);
            assert.equal(count(container, e => e.getAttribute('role') === 'alert'), 0);
        } finally {
            cleanup();
            server.restore();
        }
    });

    test('a second failure shows the error state again, with Try again', async () => {
        const server = fetchSequence(() => json(500, { detail: 'first' }), () => json(500, { detail: 'second' }));
        try {
            const { container } = await mount();
            await settle(() => container.textContent.includes('first'), 'the first error');
            await act(async () => { container.find(e => e.tagName === 'BUTTON')?.click(); });
            await settle(() => container.textContent.includes('second'), 'the second error');
            assert.equal(server.calls.length, 2);
            assert.equal(container.find(e => e.tagName === 'BUTTON')?.textContent, 'Try again');
        } finally {
            cleanup();
            server.restore();
        }
    });

    test('an answer that arrives after the card is gone is dropped, and its call is cancelled', async () => {
        const signals: AbortSignal[] = [];
        let answer: (state: RingCardState) => void = () => undefined;
        const load = (signal?: AbortSignal) => new Promise<RingCardState | null>(resolve => {
            if (signal) signals.push(signal);
            answer = resolve;
        });
        const { container, unmount } = await mount({ load });
        assert.equal(signals.length, 1);
        assert.equal(signals[0].aborted, false);
        unmount();
        assert.equal(signals[0].aborted, true);
        const errors: unknown[][] = [];
        const original = console.error;
        console.error = (...args: unknown[]) => { errors.push(args); };
        try {
            await act(async () => { answer({ phase: 'error', message: 'late' }); });
        } finally {
            console.error = original;
        }
        assert.deepEqual(errors, []);
        assert.doesNotMatch(container.textContent, /late/);
    });

    test('an answer to a call that was replaced is dropped, whenever it arrives', async () => {
        const pending: { signal?: AbortSignal; answer: (state: RingCardState) => void }[] = [];
        const loader = () => (signal?: AbortSignal) => new Promise<RingCardState | null>(answer => { pending.push({ signal, answer }); });
        try {
            const { container, render } = await mount({ load: loader() });
            await render({ load: loader() });
            assert.deepEqual(pending.map(p => p.signal?.aborted), [true, false]);
            await act(async () => { pending[1].answer(ready(fx.STATUS_HEALTHY)); });
            assert.match(container.textContent, /SYNTH0000002/);
            // The first call ignores its cancellation and answers late.
            await act(async () => { pending[0].answer({ phase: 'error', message: 'late' }); });
            assert.match(container.textContent, /SYNTH0000002/);
            assert.doesNotMatch(container.textContent, /late/);
        } finally {
            cleanup();
        }
    });

    test('a failure while drawing shows the error state and leaves the rest of the page standing', async () => {
        const broken = { phase: 'ready', model: null } as unknown as RingCardState;
        const original = console.error;
        const logged: unknown[][] = [];
        console.error = (...args: unknown[]) => { logged.push(args); };
        try {
            const { container } = await mount({ load: async () => broken });
            await settle(() => container.textContent.includes('The ring status could not be shown.'), 'the fallback');
            assert.match(container.textContent, /Rest of the page/);
            assert.match(container.textContent, /Ring status is not available/);
            assert.equal(container.find(e => e.getAttribute('role') === 'alert')?.textContent,
                'Ring status is not availableThe ring status could not be shown.');
            assert.equal(count(container, e => e.tagName === 'SECTION' && e.getAttribute('aria-label') === 'Ring'), 1);
            // The failure was reported, not swallowed.
            assert.ok(logged.length > 0);
        } finally {
            console.error = original;
            cleanup();
        }
    });
});

describe('SettingsPage', () => {
    test('renders with the ring card below the settings tabs', () => {
        const out = renderToStaticMarkup(createElement(settings.SettingsPage));
        assert.match(out, /Settings sections/);
        assert.match(out, /aria-label="Ring"/);
        assert.ok(out.indexOf('aria-label="Ring"') > out.indexOf('Settings sections'));
    });
});

// -----------------------------------------------------------------------------
// Amendment 3, N4: the raw skin temperature is shown signed
// -----------------------------------------------------------------------------

describe('skin temperature format', () => {
    const skin = { id: 'body.skin_temp_deviation', unit: '°C', kind: 'number', decimals: 2 } satisfies Parameters<Format['formatMetricText']>[0];

    test('isTemperature matches the raw skin temperature deviation and Oura\'s', () => {
        assert.equal(format.isTemperature('body.skin_temp_deviation'), true);
        assert.equal(format.isTemperature('readiness.temperature_deviation'), true);
        assert.equal(format.isTemperature('body.skin_temp'), false);
        assert.equal(format.isTemperature('night.average_hrv'), false);
    });

    test('the value, a difference and an axis tick carry the sign', () => {
        assert.equal(format.formatMetricText(skin, 0.22), '+0.22°C');
        assert.equal(format.formatMetricText(skin, -0.31), '−0.31°C');
        assert.deepEqual(format.diffParts(skin, 0.26), { value: 0.26, suffix: '°C', decimals: 2 });
        assert.equal(format.formatTickFor(skin, 0.5), '+0.5');
    });
});

// -----------------------------------------------------------------------------
// A stand-in document
// -----------------------------------------------------------------------------
//
// Just enough of the DOM for react-dom's client to draw the card, run its effects and deliver a
// click: a tree of nodes, attributes, event listeners and one focused element. No layout, no CSS,
// no parsing. It is not a general DOM and is used only by the "mounted" tests above.

type Listener = (event: FakeEvent) => void;

interface FakeEvent {
    type: string;
    target: FakeNode;
    currentTarget: FakeNode | null;
    bubbles: boolean;
    cancelable: boolean;
    defaultPrevented: boolean;
    eventPhase: number;
    timeStamp: number;
    button: number;
    detail: number;
    preventDefault(): void;
    stopPropagation(): void;
}

class FakeNode {
    nodeType = 0;
    nodeName = '';
    parentNode: FakeNode | null = null;
    childNodes: FakeNode[] = [];
    ownerDocument: FakeDocument | null = null;
    listeners: { type: string; listener: Listener; capture: boolean }[] = [];
    /** Text of a text node. */
    nodeValue: string | null = null;
    /** React keeps its own bookkeeping on the nodes it creates. */
    [key: string]: unknown;

    get firstChild(): FakeNode | null { return this.childNodes[0] ?? null; }
    get lastChild(): FakeNode | null { return this.childNodes[this.childNodes.length - 1] ?? null; }
    get nextSibling(): FakeNode | null {
        const siblings = this.parentNode?.childNodes ?? [];
        return siblings[siblings.indexOf(this) + 1] ?? null;
    }
    get previousSibling(): FakeNode | null {
        const siblings = this.parentNode?.childNodes ?? [];
        return siblings[siblings.indexOf(this) - 1] ?? null;
    }

    get textContent(): string {
        return this.nodeType === 3 ? this.nodeValue ?? '' : this.childNodes.map(c => c.textContent).join('');
    }
    set textContent(value: string) {
        if (this.nodeType === 3) {
            this.nodeValue = value;
            return;
        }
        for (const child of [...this.childNodes]) this.removeChild(child);
        if (value !== '' && this.ownerDocument) this.appendChild(this.ownerDocument.createTextNode(value));
    }

    contains(other: FakeNode | null): boolean {
        for (let node = other; node; node = node.parentNode) if (node === this) return true;
        return false;
    }

    appendChild<T extends FakeNode>(child: T): T {
        return this.insertBefore(child, null);
    }

    insertBefore<T extends FakeNode>(child: T, before: FakeNode | null): T {
        child.parentNode?.removeChild(child);
        const at = before ? this.childNodes.indexOf(before) : this.childNodes.length;
        assert.ok(at >= 0, 'insertBefore: the reference node is not a child');
        this.childNodes.splice(at, 0, child);
        child.parentNode = this;
        return child;
    }

    removeChild<T extends FakeNode>(child: T): T {
        const at = this.childNodes.indexOf(child);
        assert.ok(at >= 0, 'removeChild: not a child');
        // As in a browser: focus does not stay on an element that left the page.
        const doc = this.ownerDocument;
        if (doc && doc.activeElement !== doc.body && child.contains(doc.activeElement)) doc.activeElement = doc.body;
        this.childNodes.splice(at, 1);
        child.parentNode = null;
        return child;
    }

    addEventListener(type: string, listener: Listener, options?: boolean | { capture?: boolean }) {
        const capture = typeof options === 'boolean' ? options : options?.capture === true;
        this.listeners.push({ type, listener, capture });
    }

    removeEventListener(type: string, listener: Listener, options?: boolean | { capture?: boolean }) {
        const capture = typeof options === 'boolean' ? options : options?.capture === true;
        this.listeners = this.listeners.filter(l => !(l.type === type && l.listener === listener && l.capture === capture));
    }

    /** Delivers an event the way a browser does: down from the top (capture), then back up (bubble). */
    dispatchEvent(event: FakeEvent): boolean {
        const chain: FakeNode[] = [this];
        for (let node = this.parentNode; node; node = node.parentNode) chain.push(node);
        let stopped = false;
        event.stopPropagation = () => { stopped = true; };
        const run = (node: FakeNode, capture: boolean) => {
            event.currentTarget = node;
            for (const l of [...node.listeners]) if (l.type === event.type && l.capture === capture) l.listener(event);
        };
        event.eventPhase = 1;
        for (const node of [...chain].reverse()) if (!stopped) run(node, true);
        event.eventPhase = 3;
        for (const node of chain) if (!stopped) run(node, false);
        event.currentTarget = null;
        return !event.defaultPrevented;
    }
}

class FakeElement extends FakeNode {
    tagName: string;
    namespaceURI: string;
    attributes = new Map<string, string>();
    style: Record<string, unknown> = {
        setProperty(name: string, value: string) { this[name] = value; },
        removeProperty(name: string) { delete this[name]; },
    };

    constructor(doc: FakeDocument, name: string, namespaceURI: string) {
        super();
        this.nodeType = 1;
        this.ownerDocument = doc;
        this.namespaceURI = namespaceURI;
        this.tagName = namespaceURI === HTML_NS ? name.toUpperCase() : name;
        this.nodeName = this.tagName;
    }

    setAttribute(name: string, value: unknown) { this.attributes.set(name, String(value)); }
    setAttributeNS(_ns: string | null, name: string, value: unknown) { this.setAttribute(name, value); }
    getAttribute(name: string): string | null { return this.attributes.get(name) ?? null; }
    hasAttribute(name: string): boolean { return this.attributes.has(name); }
    removeAttribute(name: string) { this.attributes.delete(name); }
    removeAttributeNS(_ns: string | null, name: string) { this.removeAttribute(name); }

    focus() {
        if (this.ownerDocument?.contains(this)) this.ownerDocument.activeElement = this;
    }
    blur() {
        if (this.ownerDocument?.activeElement === this) this.ownerDocument.activeElement = this.ownerDocument.body;
    }

    click() {
        let prevented = false;
        this.dispatchEvent({
            type: 'click', target: this, currentTarget: null, bubbles: true, cancelable: true, eventPhase: 0,
            timeStamp: performance.now(), button: 0, detail: 1,
            get defaultPrevented() { return prevented; },
            preventDefault() { prevented = true; },
            stopPropagation() { /* replaced on dispatch */ },
        });
    }

    /** The first element below this one, in document order, that `match` accepts. */
    find(match: (element: FakeElement) => boolean): FakeElement | null {
        for (const child of this.childNodes) {
            if (!(child instanceof FakeElement)) continue;
            if (match(child)) return child;
            const below = child.find(match);
            if (below) return below;
        }
        return null;
    }
}

const HTML_NS = 'http://www.w3.org/1999/xhtml';

class FakeDocument extends FakeNode {
    documentElement: FakeElement;
    body: FakeElement;
    activeElement: FakeElement;
    /** The `window` of this document. */
    defaultView: Record<string, unknown>;

    constructor() {
        super();
        this.nodeType = 9;
        this.nodeName = '#document';
        this.documentElement = new FakeElement(this, 'html', HTML_NS);
        this.body = new FakeElement(this, 'body', HTML_NS);
        this.appendChild(this.documentElement);
        this.documentElement.appendChild(this.body);
        this.activeElement = this.body;
        const windowEvents = new FakeNode();
        this.defaultView = {
            document: this,
            // react-dom asks whether the focused element is one of these.
            HTMLIFrameElement: class {},
            addEventListener: windowEvents.addEventListener.bind(windowEvents),
            removeEventListener: windowEvents.removeEventListener.bind(windowEvents),
        };
    }

    createElement(name: string): FakeElement { return new FakeElement(this, name, HTML_NS); }
    createElementNS(namespaceURI: string, name: string): FakeElement { return new FakeElement(this, name, namespaceURI); }

    createTextNode(value: string): FakeNode {
        const node = new FakeNode();
        node.nodeType = 3;
        node.nodeName = '#text';
        node.nodeValue = String(value);
        node.ownerDocument = this;
        return node;
    }
}
