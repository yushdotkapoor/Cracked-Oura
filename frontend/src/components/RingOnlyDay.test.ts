/**
 * Tests for what a day recorded by the ring alone shows: a night without stages on the Sleep page,
 * the Today temperature tile standing in with the deviation computed from raw readings, and our own
 * scores standing in for Oura's missing ones (get_day's `own_scores`, design WP-OS6).
 *
 * Run from `frontend/` with `npm test`. Like RingCard.test.ts this uses Node's own runner and loads
 * the sources through Vite's server-side module loader (no port is opened, nothing is fetched).
 */
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { readFileSync, writeFileSync } from 'node:fs';
import path from 'node:path';
import { after, before, describe, test } from 'node:test';
import { createElement } from 'react';
import { renderToStaticMarkup } from 'react-dom/server';
import { createServer, type ViteDevServer } from 'vite';

type Stages = typeof import('@/components/sleep/StageBreakdown');
type Today = typeof import('@/components/today/data');
type Key = typeof import('@/components/today/KeyMetrics');
type Hero = typeof import('@/components/today/ScoreHero');
type Panels = typeof import('@/components/sleep/NightPanels');
type Sheet = typeof import('@/components/drilldown/MetricDrilldownSheet');
type Visual = typeof import('@/components/advisor/ToolVisual');
type AdvisorApi = typeof import('@/lib/advisor-api');
type AdvisorData = typeof import('@/components/advisor/useAdvisorData');
type Suggestions = typeof import('@/components/advisor/suggestions');
type Metrics = typeof import('@/components/drilldown/metrics');
type Hooks = typeof import('@/components/today/pageHooks');
type Query = typeof import('@/components/drilldown/query');
type DayDetail = import('@/lib/data-api').DayDetail;
type OwnScore = import('@/lib/data-api').OwnScore;
type NightSession = import('@/lib/data-api').NightSession;
type BaselineMetric = import('@/lib/insights-api').BaselineMetric;

let vite: ViteDevServer;
let stages: Stages;
let today: Today;
let key: Key;
let hero: Hero;
let panels: Panels;
let sheet: Sheet;
let visual: Visual;
let advisorApi: AdvisorApi;
let advisorData: AdvisorData;
let suggestions: Suggestions;
let metrics: Metrics;
let hooks: Hooks;
let query: Query;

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
    hero = await vite.ssrLoadModule('/src/components/today/ScoreHero.tsx') as Hero;
    panels = await vite.ssrLoadModule('/src/components/sleep/NightPanels.tsx') as Panels;
    sheet = await vite.ssrLoadModule('/src/components/drilldown/MetricDrilldownSheet.tsx') as Sheet;
    visual = await vite.ssrLoadModule('/src/components/advisor/ToolVisual.tsx') as Visual;
    advisorApi = await vite.ssrLoadModule('/src/lib/advisor-api.ts') as AdvisorApi;
    advisorData = await vite.ssrLoadModule('/src/components/advisor/useAdvisorData.ts') as AdvisorData;
    suggestions = await vite.ssrLoadModule('/src/components/advisor/suggestions.ts') as Suggestions;
    metrics = await vite.ssrLoadModule('/src/components/drilldown/metrics.ts') as Metrics;
    hooks = await vite.ssrLoadModule('/src/components/today/pageHooks.ts') as Hooks;
    query = await vite.ssrLoadModule('/src/components/drilldown/query.ts') as Query;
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

// --- Own scores (WP-OS6) ------------------------------------------------------------------------

const DAY = '2026-12-20';
const OWN_SLEEP = 'own.sleep_score';
const OWN_READY = 'own.readiness_score';

function own(kind: 'sleep' | 'readiness', score: number | null, extra: Partial<OwnScore> = {}): OwnScore {
    return { id: `own.${kind}_score`, score, calibrating: false, reason: null, contributors: [], ...extra };
}

/** A get_day body; `ownScores` undefined leaves the key out (a server before WP-OS5b). */
function dayBody(oura: { sleep?: number | null; readiness?: number | null; activity?: number | null }, ownScores?: DayDetail['own_scores']): DayDetail {
    const block = (score: number | null | undefined) => ({ score: score ?? null, contributors: [] });
    return {
        day: DAY, prev_day: null, next_day: null,
        scores: { sleep: block(oura.sleep), readiness: { ...block(oura.readiness), temperature_deviation: null }, activity: block(oura.activity) },
        ...(ownScores === undefined ? {} : { own_scores: ownScores }),
        metrics: {}, night: null, tags: [], night_tags: [], workouts: [], resilience: null,
    };
}

const ownBlock = (sleep: OwnScore | null, readiness: OwnScore | null) => ({ version: 'own-1', sleep, readiness, activity: null });

/** A usual of `base` (range base ± 5) from `n` values. */
function usual(id: string, base: number, n = 28): BaselineMetric {
    return { id, label: id, unit: '', value: null, baseline: base, low: base - 5, high: base + 5, z: null, status: 'normal', good: null, n };
}

const OURA_BASELINES = [usual('sleep.score', 60), usual('readiness.score', 61), usual('activity.score', 62)];

function heroMarkup(detail: DayDetail, ownBaselines?: BaselineMetric[], baselines: BaselineMetric[] = OURA_BASELINES): string {
    return renderToStaticMarkup(createElement(hero.ScoreHero, { detail, baselines, ownBaselines, baselinesPending: false, onOpen: noop }));
}

function stagesMarkup(detail: DayDetail, ownBaselines?: BaselineMetric[], baselines: BaselineMetric[] = OURA_BASELINES): string {
    // At bb09971 (the switch-off capture) shownScore does not exist yet: Oura's score, as SleepPage passed it then.
    const picked = metrics.shownScore?.(detail, 'sleep') ?? { score: detail.scores.sleep.score, own: null };
    return renderToStaticMarkup(createElement(panels.ScoreStagesCard, {
        score: picked.score, info: undefined, baselines, own: picked.own, ownBaselines,
        session: night({ total_sleep_s: 27_000 }), isMain: true, onOpen: noop,
    }));
}

function dayVisualMarkup(payload: unknown): string {
    const data = advisorApi.toToolData(payload)!;
    return renderToStaticMarkup(createElement(visual.ToolVisual, { step: { id: 's', name: 'get_day', args: {}, state: 'ok' }, data }));
}

const OWN_ARIA = /aria-label="Own sleep score, computed by this app, not Oura&#x27;s: 82 out of 100\. Show details"/;
const FOOTNOTE = 'Rings marked “own” are computed by this app from your ring&#x27;s data where Oura has no score. They are not Oura&#x27;s scores and not on Oura&#x27;s scale.';
/** The change-vs-usual chips under the rings, in order, as read out ("Up 7"). */
const chips = (markup: string) => markup.split('title="Change vs your usual (28-day median)"').slice(1)
    .map(part => /class="sr-only">([^<]*)</.exec(part)![1].replace(/, (better|worse)$/, ''));

/**
 * Switch off (rule 1): every body a server sends with own scores hidden or absent. The markup was captured at
 * bb09971 (before WP-OS6) with OWN_SWITCH_OFF_WRITE=1 and must stay byte-identical; the fixture keeps its SHA-256.
 */
const SWITCH_OFF_FIXTURE = path.resolve(process.cwd(), 'src/components/own-scores-switch-off.json');
const SWITCH_OFF_BODIES: [string, DayDetail][] = [];
for (const [name, oura] of [['oura', { sleep: 71, readiness: 66, activity: 80 }], ['no oura', {}]] as const) {
    SWITCH_OFF_BODIES.push(
        [`${name}, no own_scores key`, dayBody(oura)],
        [`${name}, own_scores null`, dayBody(oura, null)],
        [`${name}, own_scores hidden`, dayBody(oura, ownBlock(null, null))],
    );
}

describe('own scores: switch off renders as before WP-OS6', () => {
    test('Today rings, the Sleep score card and the advisor day visual are unchanged', () => {
        const actual: Record<string, string> = {};
        for (const [name, body] of SWITCH_OFF_BODIES) {
            actual[`hero: ${name}`] = heroMarkup(body);
            actual[`sleep card: ${name}`] = stagesMarkup(body);
            const payload = { kind: 'day', day: DAY, scores: { sleep: body.scores.sleep.score, readiness: body.scores.readiness.score, activity: body.scores.activity.score } };
            actual[`advisor: ${name}`] = dayVisualMarkup(payload);
            actual[`advisor data: ${name}`] = JSON.stringify(advisorApi.toToolData(payload));
        }
        for (const k of Object.keys(actual)) actual[k] = createHash('sha256').update(actual[k]).digest('hex');
        if (process.env.OWN_SWITCH_OFF_WRITE === '1') writeFileSync(SWITCH_OFF_FIXTURE, `${JSON.stringify(actual, null, 1)}\n`);
        const expected = JSON.parse(readFileSync(SWITCH_OFF_FIXTURE, 'utf8'));
        assert.deepEqual(Object.keys(actual), Object.keys(expected));
        for (const k of Object.keys(expected)) assert.equal(actual[k], expected[k], k);
    });

    test('no own baselines are requested (R3a) and no own ring is picked', () => {
        for (const [name, body] of SWITCH_OFF_BODIES) {
            assert.equal(hooks.wantsOwnBaselines(DAY, body), false, name);
            for (const kind of ['sleep', 'readiness', 'activity'] as const) assert.equal(metrics.shownScore(body, kind).own, null, name);
        }
    });
});

describe('own scores on Today (R3, R3a)', () => {
    const ownDay = dayBody({ activity: 70 }, ownBlock(own('sleep', 82), own('readiness', null, { calibrating: true, reason: 'Calibrating: 4 of 7 nights' })));

    test('an own ring stands in where Oura has none: caption, dashed stroke, aria-label and footnote', () => {
        const out = heroMarkup(ownDay, [usual(OWN_SLEEP, 75, 10), usual(OWN_READY, 50, 3)]);
        assert.match(out, OWN_ARIA);
        assert.match(out, /aria-label="Own readiness score, computed by this app, not Oura&#x27;s: no data\. Show details"/);
        assert.match(out, /aria-label="Activity score: 70 out of 100\. Show details"/);
        const text = visible(out);
        assert.match(text, /Sleep · own/);
        assert.match(text, /Readiness · own/);
        assert.doesNotMatch(text, /Activity · own/);
        assert.equal(out.match(/border-dashed/g)?.length, 2, 'the two own rings only');
        assert.match(text, /Calibrating: 4 of 7 nights/);
        assert.ok(out.includes(FOOTNOTE));
    });

    test('the own chip compares with the own usual, never with Oura\'s', () => {
        // 82 vs the own usual 75: +7 (vs Oura's 60 it would be +22); activity 70 vs Oura's usual 62: +8.
        assert.deepEqual(chips(heroMarkup(ownDay, [usual(OWN_SLEEP, 75, 10)])), ['Up 7', 'Up 8']);
    });

    test('no own chip before 7 nights of own history', () => {
        assert.deepEqual(chips(heroMarkup(ownDay, [usual(OWN_SLEEP, 75, 6)])), ['Up 8']);
        assert.deepEqual(chips(heroMarkup(ownDay, [usual(OWN_SLEEP, 75, 7)])), ['Up 7', 'Up 8']);
        assert.deepEqual(chips(heroMarkup(ownDay, undefined)), ['Up 8'], 'own baselines not loaded yet');
    });

    test('7-13 nights: shown, marked calibrating', () => {
        const out = visible(heroMarkup(dayBody({}, ownBlock(own('sleep', 82, { calibrating: true }), null)), [usual(OWN_SLEEP, 75, 9)]));
        assert.match(out, /Sleep · own.*Up 7.*Calibrating/);
    });

    test('no night: the own ring says so', () => {
        const out = visible(heroMarkup(dayBody({}, ownBlock(own('sleep', null, { reason: 'No night recorded' }), null))));
        assert.match(out, /Sleep · own.*No night recorded/);
    });

    test('Oura\'s score wins wherever it exists', () => {
        const both = dayBody({ sleep: 64, readiness: 66, activity: 70 }, ownBlock(own('sleep', 82), own('readiness', 90)));
        const out = heroMarkup(both, [usual(OWN_SLEEP, 75, 28), usual(OWN_READY, 75, 28)]);
        assert.doesNotMatch(out, /own|border-dashed|Calibrating/);
        assert.match(out, /aria-label="Sleep score: 64 out of 100/);
        assert.deepEqual(chips(out), ['Up 4', 'Up 5', 'Up 8']);
        assert.equal(metrics.shownScore(both, 'sleep').score, 64);
        assert.equal(hooks.wantsOwnBaselines(DAY, both), false, 'no own ring, no own request');
    });

    test('the own baselines are requested only for the day showing an own ring', () => {
        assert.equal(hooks.wantsOwnBaselines(DAY, ownDay), true);
        assert.equal(hooks.wantsOwnBaselines('2026-12-21', ownDay), false, 'another day\'s body');
        assert.equal(hooks.wantsOwnBaselines(null, ownDay), false);
        assert.equal(hooks.wantsOwnBaselines(DAY, undefined), false);
    });
});

describe('own scores on the Sleep page (R1)', () => {
    test('the own sleep score stands in, with its caption, aria-label and own usual', () => {
        const out = stagesMarkup(dayBody({}, ownBlock(own('sleep', 82), null)), [usual(OWN_SLEEP, 80, 10)]);
        assert.match(out, OWN_ARIA);
        assert.match(out, /border-dashed/);
        assert.match(visible(out), /Sleep · own/);
        assert.match(visible(out), /82 is right in your usual range \(75–85\)\./);
        assert.deepEqual(chips(out), ['Up 2']);
    });

    test('before 7 nights: no chip', () => {
        assert.deepEqual(chips(stagesMarkup(dayBody({}, ownBlock(own('sleep', 82), null)), [usual(OWN_SLEEP, 80, 6)])), []);
    });

    test('without an own usual: the own explanation', () => {
        assert.match(visible(stagesMarkup(dayBody({}, ownBlock(own('sleep', 82), null)), [])), /Our own rating of your night/);
    });

    test('Oura\'s wins', () => {
        const out = stagesMarkup(dayBody({ sleep: 64 }, ownBlock(own('sleep', 82), null)), [usual(OWN_SLEEP, 80, 10)]);
        assert.doesNotMatch(out, /own|border-dashed/i);
        assert.deepEqual(chips(out), ['Up 4']);
    });
});

describe('own scores in the drill-down (R2)', () => {
    const body = (id: string) => renderToStaticMarkup(createElement(sheet.DrilldownBody, {
        info: metrics.OWN_SCORE_INFO[id]
            ?? { id, label: id, unit: '', category: 'readiness', higher_is_better: true, decimals: 0, description: '', kind: 'score' },
        day: DAY, byId: undefined, onDrill: noop, onOpenDay: noop,
    }));

    test('the own ids are score rings with static info', () => {
        assert.equal(metrics.scoreKindOf(OWN_SLEEP), 'sleep');
        assert.equal(metrics.scoreKindOf(OWN_READY), 'readiness');
        assert.equal(metrics.scoreKindOf('own.activity_score'), null);
        assert.equal(metrics.OWN_SCORE_INFO[OWN_SLEEP].label, 'Sleep score (own)');
        assert.equal(metrics.OWN_SCORE_INFO[OWN_READY].label, 'Readiness score (own)');
    });

    test('LinkedMetrics is hidden for own ids (correlations reject them), shown for Oura\'s', () => {
        assert.match(body('readiness.score'), /Linked to/);
        assert.doesNotMatch(body(OWN_SLEEP), /Linked to/);
        assert.doesNotMatch(body(OWN_READY), /Linked to/);
    });

    test('the block is own_scores[kind]: own ring, own contributors, reason', () => {
        query.seedQuery(`day:${DAY}`, dayBody({ readiness: 77 }, ownBlock(null, own('readiness', null, {
            calibrating: true, reason: 'Calibrating: 4 of 7 nights',
            contributors: [{ key: 'resting_heart_rate', label: 'Resting heart rate', score: 88, input: 52, unit: 'bpm' }],
        }))));
        const out = body(OWN_READY);
        assert.match(out, /aria-label="Own readiness score, computed by this app, not Oura&#x27;s: no data"/);
        assert.match(visible(out), /Readiness · own .*Calibrating: 4 of 7 nights/);
        assert.match(visible(out), /Resting heart rate/);
        // Oura's readiness of the same day keeps its sheet: 77, no own marking.
        const oura = body('readiness.score');
        assert.match(oura, /aria-label="Readiness score" aria-valuemin="0" aria-valuemax="100" aria-valuenow="77"/);
        assert.doesNotMatch(oura, /· own|border-dashed|not Oura|Calibrating/);
        assert.match(visible(oura), /No contributors recorded for this day\./);
    });
});

describe('own scores in the advisor (R5, R6, R8)', () => {
    test('R6: own_scores is parsed only when sent', () => {
        const payload = { kind: 'day', day: DAY, scores: { sleep: null, readiness: 70, activity: null }, own_scores: { sleep: 82, readiness: 'x', activity: 5 } };
        assert.deepEqual(advisorApi.toToolData(payload),
            { kind: 'day', day: DAY, scores: { sleep: null, readiness: 70, activity: null }, own_scores: { sleep: 82, readiness: null } });
        assert.deepEqual(advisorApi.toToolData({ kind: 'day', day: DAY, scores: { sleep: 1 } }), { kind: 'day', day: DAY, scores: { sleep: 1 } });
    });

    test('R5: an own ring marked "own" where Oura\'s is null; Oura\'s wins', () => {
        const out = dayVisualMarkup({ kind: 'day', day: DAY, scores: { sleep: null, readiness: 70, activity: null }, own_scores: { sleep: 82, readiness: 90 } });
        assert.match(out, OWN_ARIA);
        assert.match(visible(out), /Sleep · own/);
        assert.match(out, /aria-label="Readiness score: 70 out of 100\. Show details"/);
        assert.doesNotMatch(visible(out), /Readiness · own/);
        assert.equal(out.match(/border-dashed/g)?.length, 1);
    });

    test('R8: the suggestions read Oura\'s readiness only (their 70 / 85 cut-offs are on Oura\'s scale)', () => {
        const ownOnly = dayBody({}, ownBlock(null, own('readiness', 40)));
        assert.deepEqual(advisorData.latestReadiness(ownOnly), { day: DAY, readiness: null });
        const questions = (d: DayDetail) => suggestions.buildSuggestions({
            labels: new Map(), byLabel: new Map(), range: null, topTag: null, latest: advisorData.latestReadiness(d),
        }).map(q => q.text).join(' | ');
        assert.match(questions(ownOnly), /How was my recovery/);
        assert.doesNotMatch(questions(ownOnly), /readiness low/);
        assert.match(questions(dayBody({ readiness: 40 }, ownBlock(null, own('readiness', 90)))), /Why was my readiness low/);
    });
});

// --- The pages' own-score wiring (TodayPage, SleepPage), rendered with seeded queries ------------

describe('own scores through the pages', () => {
    type Pages = { today: typeof import('@/pages/TodayPage'); sleep: typeof import('@/pages/SleepPage') };
    let pages: Pages;
    before(async () => {
        pages = {
            today: await vite.ssrLoadModule('/src/pages/TodayPage.tsx') as Pages['today'],
            sleep: await vite.ssrLoadModule('/src/pages/SleepPage.tsx') as Pages['sleep'],
        };
    });

    // Each test seeds its own day, so the shared query cache never carries one test's data into another.
    const ownSleepDay = (day: string) => ({ ...dayBody({ activity: 70 }, ownBlock(own('sleep', 82), null)), day });
    const baselinesBody = (day: string, metrics: BaselineMetric[]) => ({ day, window_days: 28, metrics });
    const SENTENCE = /<p class="text-\[15px\] leading-snug text-glow-text">([^<]*)<\/p>/;
    const today = (day: string) => renderToStaticMarkup(createElement(pages.today.TodayPage, { day }));
    const sleep = (day: string) => renderToStaticMarkup(createElement(pages.sleep.SleepPage, { day }));

    test('Today, own baselines not loaded: the sentence waits (skeleton) and the own ring has no chip', () => {
        const day = '2026-12-01';
        query.seedQuery(`day:${day}`, ownSleepDay(day));
        query.seedQuery(`baselines:${day}`, baselinesBody(day, OURA_BASELINES));
        const out = today(day);
        assert.match(out, OWN_ARIA);
        assert.doesNotMatch(out, SENTENCE, 'the sentence waits for the own usual');
        assert.deepEqual(chips(out), ['Up 8'], 'activity only');
    });

    test('Today, own baselines loaded (n >= 7): the own chip and the sentence show', () => {
        const day = '2026-12-02';
        query.seedQuery(`day:${day}`, ownSleepDay(day));
        query.seedQuery(`baselines:${day}`, baselinesBody(day, OURA_BASELINES));
        query.seedQuery(`baselines:own:${day}`, baselinesBody(day, [usual(OWN_SLEEP, 75, 10)]));
        const out = today(day);
        assert.deepEqual(chips(out), ['Up 7', 'Up 8']);
        assert.equal(SENTENCE.exec(out)?.[1], 'Own sleep and activity are above your usual.');
    });

    test('Today, switch off: the own baselines are never read', () => {
        const day = '2026-12-03';
        query.seedQuery(`day:${day}`, { ...dayBody({ sleep: 71, readiness: 66, activity: 80 }, ownBlock(null, null)), day });
        query.seedQuery(`baselines:${day}`, baselinesBody(day, OURA_BASELINES));
        // Not seeded: reading baselines:own:<day> would leave the sentence pending.
        const out = today(day);
        assert.equal(SENTENCE.exec(out)?.[1], 'Sleep and activity are above your usual; readiness is in its usual range.');
        assert.doesNotMatch(out, /· own|border-dashed/);
    });

    test('Sleep page: the own score, caption and own chip (n >= 7)', () => {
        const day = '2026-12-04';
        query.seedQuery(`day:${day}`, ownSleepDay(day));
        query.seedQuery(`baselines:sleep:${day}`, baselinesBody(day, OURA_BASELINES));
        query.seedQuery(`baselines:own:${day}`, baselinesBody(day, [usual(OWN_SLEEP, 80, 10)]));
        const out = sleep(day);
        assert.match(out, OWN_ARIA);
        assert.match(visible(out), /Sleep · own/);
        assert.deepEqual(chips(out), ['Up 2']);
    });

    test('Sleep page, switch off: Oura\'s score on Oura\'s usual', () => {
        const day = '2026-12-05';
        query.seedQuery(`day:${day}`, { ...dayBody({ sleep: 64 }, null), day });
        query.seedQuery(`baselines:sleep:${day}`, baselinesBody(day, OURA_BASELINES));
        const out = sleep(day);
        assert.match(out, /aria-label="Sleep score: 64 out of 100/);
        assert.doesNotMatch(out, /· own|border-dashed/);
        assert.deepEqual(chips(out), ['Up 4']);
    });
});

describe('the drill-down of an own id without its block', () => {
    test('shows no block and never Oura\'s', () => {
        const day = '2026-12-06';
        query.seedQuery(`day:${day}`, {
            ...dayBody({ readiness: 77 }, ownBlock(own('sleep', 80), null)), day,
            scores: {
                ...dayBody({}).scores,
                readiness: { score: 77, temperature_deviation: null, contributors: [{ key: 'hrv_balance', label: 'HRV balance', value: 66, id: null }] },
            },
        });
        const out = renderToStaticMarkup(createElement(sheet.DrilldownBody, {
            info: metrics.OWN_SCORE_INFO[OWN_READY], day, byId: undefined, onDrill: noop, onOpenDay: noop,
        }));
        assert.match(out, /aria-label="Own readiness score, computed by this app, not Oura&#x27;s: no data"/);
        assert.doesNotMatch(out, /aria-valuenow="77"|HRV balance/);
        assert.match(visible(out), /No contributors recorded for this day\./);
    });
});
