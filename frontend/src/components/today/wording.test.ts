/**
 * The Today wording the phone app gets from the server (backend/src/app_view.py) is a port of this code:
 * describe.ts, text.ts, format.ts and the tile list of data.ts. Both sides run the cases of
 * backend/tests/fixtures/app_v1/wording_cases.json (pytest: backend/tests/test_app_wording.py), so they
 * cannot drift. The expected strings are this code's output; after a deliberate wording change, rewrite
 * them from `frontend/` with
 *
 *     WORDING_CASES_WRITE=1 npm test
 *
 * and port the change to app_view.py until pytest passes too. Loaded like RingOnlyDay.test.ts.
 */
import assert from 'node:assert/strict';
import { readFileSync, writeFileSync } from 'node:fs';
import path from 'node:path';
import { after, before, test } from 'node:test';
import { createServer, type ViteDevServer } from 'vite';

type Describe = typeof import('@/components/drilldown/describe');
type Format = typeof import('@/components/drilldown/format');
type Metrics = typeof import('@/components/drilldown/metrics');
type Text = typeof import('@/components/today/text');
type Today = typeof import('@/components/today/data');
type MetricInfo = import('@/lib/data-api').MetricInfo;

const CASES = path.resolve(process.cwd(), '../backend/tests/fixtures/app_v1/wording_cases.json');
const write = process.env.WORDING_CASES_WRITE === '1';

let vite: ViteDevServer;
let describeTs: Describe;
let format: Format;
let metrics: Metrics;
let text: Text;
let today: Today;

before(async () => {
    vite = await createServer({
        configFile: false,
        root: process.cwd(),
        resolve: { alias: { '@': path.resolve(process.cwd(), 'src') } },
        logLevel: 'error',
        appType: 'custom',
        server: { middlewareMode: true, ws: false, hmr: false, watch: null },
        optimizeDeps: { noDiscovery: true, include: [] },
    });
    describeTs = await vite.ssrLoadModule('/src/components/drilldown/describe.ts') as Describe;
    format = await vite.ssrLoadModule('/src/components/drilldown/format.ts') as Format;
    metrics = await vite.ssrLoadModule('/src/components/drilldown/metrics.ts') as Metrics;
    text = await vite.ssrLoadModule('/src/components/today/text.ts') as Text;
    today = await vite.ssrLoadModule('/src/components/today/data.ts') as Today;
});

after(async () => {
    await vite.close();
});

/** Each case's `expect` is what this code says; written back with WORDING_CASES_WRITE=1, else compared. */
test('the shared wording cases match describe.ts, text.ts, format.ts and data.ts', () => {
    const cases = JSON.parse(readFileSync(CASES, 'utf8'));
    const info = (id: string) => cases.metrics[id] as MetricInfo;
    const check = (c: { expect?: unknown }, actual: unknown) => {
        if (write) c.expect = actual;
        else assert.deepEqual(actual, c.expect, JSON.stringify(c));
    };
    for (const c of cases.vs_usual) check(c, describeTs.vsUsual(c.b));
    for (const c of cases.describe) check(c, describeTs.describeVsUsual(info(c.id), c.b));
    for (const c of cases.diff) check(c, describeTs.diffFromUsual(info(c.id), c.value, c.baseline));
    for (const c of cases.format) check(c, format.formatMetricText(info(c.id), c.v));
    for (const c of cases.range) check(c, format.formatRange(info(c.id), c.low, c.high));
    for (const c of cases.hero) check(c, text.heroSentence(c.items));
    for (const c of cases.measured) check(c, text.measuredSentence(c.items));

    const tiles = cases.tiles;
    if (write) {
        tiles.ids = [...today.TODAY_TILES];
        tiles.labels = Object.fromEntries(today.TODAY_TILES.map(id => [id, metrics.shortLabel(id)]));
    }
    assert.deepEqual([...today.TODAY_TILES], tiles.ids);
    for (const id of today.TODAY_TILES) assert.equal(metrics.shortLabel(id), tiles.labels[id]);
    // TILE_FALLBACK is not exported: each listed stand-in is used exactly when the tile's own value is missing.
    for (const id of today.TODAY_TILES) {
        const standIn = tiles.fallback[id];
        assert.equal(today.tileSource(id, { [id]: null, [standIn ?? 'x']: 1 }), standIn ?? id);
        assert.equal(today.tileSource(id, { [id]: 1, [standIn ?? 'x']: 1 }), id);
        // Every key but the tile has a value, so a stand-in data.ts has and the cases lack shows up here.
        const probe = new Proxy({}, { get: (_, key) => (key === id ? null : 1) }) as Record<string, number | null>;
        assert.equal(today.tileSource(id, probe), standIn ?? id);
    }
    if (write) writeFileSync(CASES, `${JSON.stringify(cases, null, 1)}\n`);
});

/** The own ids are not in /api/metrics; their static info must agree with the server catalogue's (pytest checks the cases). */
test('OWN_SCORE_INFO agrees with the catalogue rows of the own ids', () => {
    const cases = JSON.parse(readFileSync(CASES, 'utf8'));
    for (const id of Object.values(metrics.OWN_SCORE_IDS)) {
        const { unit, kind, decimals } = metrics.OWN_SCORE_INFO[id];
        assert.deepEqual({ id, unit, kind, decimals }, cases.metrics[id]);
    }
});

/** Web-only (the phone says "sleep (own)" from app_view): an own score is named "own" in the Today sentence. */
test('the hero sentence names our own scores, and Oura days read as before', () => {
    assert.equal(
        text.heroSentence([
            { kind: 'sleep', score: 82, where: 'above', own: true },
            { kind: 'readiness', score: null, where: 'unknown' },
            { kind: 'activity', score: 70, where: 'above' },
        ]),
        'Own sleep and activity are above your usual.',
    );
    assert.equal(
        text.heroSentence([
            { kind: 'sleep', score: 82, where: 'above', own: true },
            { kind: 'readiness', score: 60, where: 'within', own: true },
            { kind: 'activity', score: 70, where: 'below' },
        ]),
        'Own sleep is above your usual; activity is below your usual; own readiness is in its usual range.',
    );
    const oura = [
        { kind: 'sleep', score: 82, where: 'above' },
        { kind: 'readiness', score: 60, where: 'within' },
        { kind: 'activity', score: 70, where: 'above' },
    ] as const;
    assert.equal(text.heroSentence([...oura]), 'Sleep and activity are above your usual; readiness is in its usual range.');
    assert.equal(text.heroSentence(oura.map(i => ({ ...i, own: false }))), text.heroSentence([...oura]));
});
