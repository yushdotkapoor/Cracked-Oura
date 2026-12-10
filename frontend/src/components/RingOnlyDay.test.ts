/**
 * Tests for what a day recorded by the ring alone shows: a night without stages on the Sleep page,
 * and the Today temperature tile standing in with the deviation computed from raw readings.
 *
 * Run from `frontend/` with `npm test`. Like RingCard.test.ts this uses Node's own runner and loads
 * the sources through Vite's server-side module loader (no port is opened, nothing is fetched).
 */
import assert from 'node:assert/strict';
import path from 'node:path';
import { after, before, describe, test } from 'node:test';
import { createElement } from 'react';
import { renderToStaticMarkup } from 'react-dom/server';
import { createServer, type ViteDevServer } from 'vite';

type Stages = typeof import('@/components/sleep/StageBreakdown');
type Today = typeof import('@/components/today/data');
type Key = typeof import('@/components/today/KeyMetrics');
type NightSession = import('@/lib/data-api').NightSession;
type BaselineMetric = import('@/lib/insights-api').BaselineMetric;

let vite: ViteDevServer;
let stages: Stages;
let today: Today;
let key: Key;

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
    stages = await vite.ssrLoadModule('/src/components/sleep/StageBreakdown.tsx') as Stages;
    today = await vite.ssrLoadModule('/src/components/today/data.ts') as Today;
    key = await vite.ssrLoadModule('/src/components/today/KeyMetrics.tsx') as Key;
});

after(async () => {
    await vite.close();
});

const noop = () => {};

function night(summary: Partial<NightSession['summary']>): NightSession {
    return {
        id: 'n1', type: 'long_sleep', is_main: true, bedtime_start: null, bedtime_end: null,
        summary: {
            total_sleep_s: null, deep_s: null, rem_s: null, light_s: null, awake_s: null, time_in_bed_s: null,
            efficiency: null, latency_s: null, average_hrv: null, average_heart_rate: null, lowest_heart_rate: null,
            average_breath: null, restless_periods: null, ...summary,
        },
        hypnogram: [], heart_rate: [], hrv: [], movement: [],
    };
}

function baseline(id: string, value: number): BaselineMetric {
    return { id, label: id, unit: 'h', value, baseline: value, low: null, high: null, z: null, status: 'normal', good: null, n: 28 } as BaselineMetric;
}

function breakdown(summary: Partial<NightSession['summary']>, showUsual = false, baselines?: BaselineMetric[]): string {
    return renderToStaticMarkup(createElement(stages.StageBreakdown, { session: night(summary), baselines, showUsual, onOpen: noop }));
}

const visible = (markup: string) => markup.replace(/<[^>]*>/g, ' ').replace(/\s+/g, ' ');

describe('StageBreakdown on a night without stages', () => {
    const NO_STAGES = /Stages are not available for this night\./;

    test('a ring night (awake time, no deep, REM or light) lists its totals, with no stage bar', () => {
        const out = breakdown({ total_sleep_s: 27_000, awake_s: 1_800, time_in_bed_s: 28_800 });
        assert.match(out, NO_STAGES);
        assert.doesNotMatch(out, /role="img"/);
        assert.match(visible(out), /Total sleep 7h 30m .*Awake 30m .*Time in bed 8h /);
        assert.doesNotMatch(visible(out), /Deep|REM|Light|% of/);
    });

    test('a missing total is left out, and with none at all only the sentence is shown', () => {
        const out = visible(breakdown({ total_sleep_s: 27_000 }));
        assert.match(out, /Total sleep 7h 30m/);
        assert.doesNotMatch(out, /Awake|Time in bed/);
        const empty = breakdown({});
        assert.match(empty, NO_STAGES);
        assert.doesNotMatch(empty, /<ul/);
    });

    test('the usual is shown only when asked for', () => {
        const baselines = [baseline('night.total_sleep', 7)];
        assert.match(visible(breakdown({ total_sleep_s: 27_000 }, true, baselines)), /Total sleep Usual 7h 7h 30m/);
        assert.doesNotMatch(breakdown({ total_sleep_s: 27_000 }, false, baselines), /Usual/);
    });

    test('a night with any of deep, REM or light gets the stage bar instead', () => {
        for (const stage of ['deep_s', 'rem_s', 'light_s'] as const) {
            const out = breakdown({ [stage]: 3_600, awake_s: 600 });
            assert.doesNotMatch(out, NO_STAGES, stage);
            assert.match(out, /role="img"/, stage);
        }
    });
});

describe('the Today temperature tile', () => {
    const TEMP = 'readiness.temperature_deviation';
    const RAW = 'body.skin_temp_deviation';

    test('Oura\'s value wins; the raw-readings deviation stands in only when Oura\'s is missing', () => {
        assert.equal(today.tileSource(TEMP, { [TEMP]: 0.2, [RAW]: 0.4 }), TEMP);
        assert.equal(today.tileSource(TEMP, { [TEMP]: 0, [RAW]: 0.4 }), TEMP);
        assert.equal(today.tileSource(TEMP, { [TEMP]: null, [RAW]: 0.4 }), RAW);
        assert.equal(today.tileSource(TEMP, { [RAW]: -0.1 }), RAW);
        assert.equal(today.tileSource(TEMP, { [RAW]: 0 }), RAW);
        // Neither has a value: the tile keeps its own metric (and shows a dash).
        assert.equal(today.tileSource(TEMP, { [TEMP]: null, [RAW]: null }), TEMP);
        assert.equal(today.tileSource(TEMP, {}), TEMP);
    });

    test('a tile without a stand-in always shows its own metric', () => {
        for (const id of today.TODAY_TILES.filter(t => t !== TEMP)) {
            assert.equal(today.tileSource(id, { [id]: null, [RAW]: 0.4 }), id);
        }
    });

    test('the stand-in tile says where its value comes from, also to a screen reader', () => {
        const render = (metrics: Record<string, number | null>) => renderToStaticMarkup(createElement(key.KeyMetrics, {
            day: '2026-12-08', metrics, baselines: undefined, byId: undefined, onOpen: noop,
        }));
        const standIn = render({ [TEMP]: null, [RAW]: 0.4 });
        assert.match(standIn, /aria-label="Temperature: [^"]+\. From raw readings"/);
        assert.equal(standIn.match(/From raw readings/g)?.length, 2, 'the note and the aria label, once each');
        assert.doesNotMatch(render({ [TEMP]: 0.2, [RAW]: 0.4 }), /From raw readings/);
    });
});
