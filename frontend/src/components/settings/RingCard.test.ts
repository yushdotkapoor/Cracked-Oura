/**
 * Tests for the Settings ring card: the status fetch, what the card says for each response, the
 * rendered markup, and the signed skin-temperature format.
 *
 * Run from `frontend/`:
 *
 *     node --test src/components/settings/RingCard.test.ts
 *
 * No test runner is installed in this project, so this uses Node's own (`node:test`) and loads the
 * sources through Vite's server-side module loader (no port is opened). Nothing is fetched: the
 * responses are the fixtures of src/lib/ring-api.fixtures.ts.
 */
import assert from 'node:assert/strict';
import path from 'node:path';
import { after, before, describe, test } from 'node:test';
import { createElement } from 'react';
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

function html(state: RingCardState): string {
    return renderToStaticMarkup(createElement(card.RingCardView, { state }))
        .replace(/&#x27;/g, "'").replace(/&quot;/g, '"').replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&amp;/g, '&');
}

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
        assert.equal(fact(view.facts, 'newest-data').value, '8 Dec 2026, 08:55');
        assert.deepEqual(fact(view.facts, 'battery'), { id: 'battery', label: 'Battery', value: '82%', detail: 'Read 3 hours ago' });
        assert.equal(fact(view.facts, 'decode').value, 'Up to date');
        assert.equal(fact(view.facts, 'decode').detail, 'Last finished 8 Dec 2026, 11:40 (20 minutes ago)');
        assert.equal(fact(view.facts, 'records').value, '1,204,331');
        assert.equal(fact(view.facts, 'records').detail, '41,250 in the last 24 hours');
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
        assert.equal(fact(view.facts, 'newest-data').value, 'No data yet');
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

    test('the 36-hour warning starts just after 36 hours without ring data', () => {
        // Newest data exactly 36 hours before the server clock: no warning.
        const at36 = describeOne({ ...fx.RING_HEALTHY, last_record_local: '2026-12-07T00:00:00' });
        assert.deepEqual(at36.view.notices, []);
        // One second older: the warning, with the time of the newest data.
        const over = describeOne({ ...fx.RING_HEALTHY, last_record_local: '2026-12-06T23:59:59' });
        assert.deepEqual(over.view.notices, [{ id: 'stale-data', tone: 'problem', text: 'No new ring data since 6 Dec 2026, 23:59.' }]);
    });

    test('the 36-hour warning follows the newest data, not the last upload', () => {
        const ring = { ...fx.RING_HEALTHY, last_record_local: '2026-12-01T00:00:00', last_upload: { at_ms: fx.NOW_MS - 60_000, device: 'phone', records: 1 } };
        assert.deepEqual(ids(describeOne(ring).view.notices), ['stale-data']);
    });

    test('an ended ring and a ring without data raise no 36-hour warning', () => {
        assert.deepEqual(describeOne(fx.RING_ENDED).view.notices, []);
        assert.equal(fact(describeOne(fx.RING_ENDED).view.facts, 'interval').detail, 'Until 20 Nov 2026, 12:00');
        assert.deepEqual(describeOne({ ...fx.RING_HEALTHY, last_record_local: null }).view.notices, []);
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
        assert.deepEqual(failed.view.notices, [{ id: 'decode-error', tone: 'problem', text: 'Decoding stopped with an error: LayoutError.' }]);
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
        assert.deepEqual(oneCopy.view.notices, [{ id: 'key-warning', tone: 'problem', text: warning }]);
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
        assert.match(out, /No data yet/);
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
            'No new ring data since 6 Dec 2026, 08:00.',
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

    test('two rings are both drawn', () => {
        const out = html(ready(fx.statusWith([fx.RING_ENDED, fx.RING_HEALTHY])));
        assert.match(out, /data-ring="SYNTH0000004"/);
        assert.match(out, /data-ring="SYNTH0000002"/);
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
