/*
 * Chart lab (dev only, #/chart-lab): every chart-kit component with generated data, including
 * edge cases. No real health data; everything below comes from a seeded generator.
 */
import { useMemo, useState, type ReactNode } from 'react';
import {
    ComparisonBars,
    ScatterPlot,
    SleepTimeline,
    Sparkline,
    TimeSeriesChart,
    toDateTimeString,
    toDayString,
    type Band,
    type HypnogramPoint,
    type Marker,
    type Point,
    type Series,
    type Stage,
    type TimeRange,
} from '@/components/charts';
import { BarChartCanvas } from '@/components/widgets/BarChartCanvas';
import { RadarChartCanvas } from '@/components/widgets/RadarChartCanvas';
import { TrendChartCanvas } from '@/components/widgets/TrendChartCanvas';

const DAY = 86_400_000;
const MIN = 60_000;
const END = Date.UTC(2026, 10, 29); // wall-clock "UTC" encoding, like the chart kit

function rng(seed: number) {
    let s = seed >>> 0;
    return () => {
        s = (Math.imul(s, 1664525) + 1013904223) >>> 0;
        return s / 4294967296;
    };
}

function gauss(r: () => number): number {
    const u = Math.max(1e-9, r());
    const v = r();
    return Math.sqrt(-2 * Math.log(u)) * Math.cos(2 * Math.PI * v);
}

const round = (v: number, d = 0) => Math.round(v * 10 ** d) / 10 ** d;

interface LabData {
    hrv: Point[];
    rhr: Point[];
    band: Band;
    markers: Marker[];
    sleepScore: Point[];
    readiness: Point[];
    steps: Point[];
    weight: Point[];
    intradayHr: Point[];
    gaps: Point[];
    single: Point[];
    allNull: Point[];
    scatter: { x: number; y: number; t: string }[];
    night: { hypnogram: HypnogramPoint[]; hr: Point[]; hrv: Point[]; start: string; end: string };
}

function generate(): LabData {
    const r = rng(20261129);
    const n = 180;
    const hrv: Point[] = [];
    const rhr: Point[] = [];
    const sleepScore: Point[] = [];
    const readiness: Point[] = [];
    const steps: Point[] = [];
    const weight: Point[] = [];
    const markers: Marker[] = [];
    const scatter: LabData['scatter'] = [];
    const illness = new Set([62, 63, 64, 65, 131, 132, 133, 134]);
    for (let i = 0; i < n; i++) {
        const t = toDayString(END - (n - 1 - i) * DAY);
        const alcohol = i % 9 === 4 && r() < 0.8;
        const ill = illness.has(i);
        const missing = r() < 0.03;
        let h = 46 + (8 * i) / n + 3 * Math.sin(i / 5) + gauss(r) * 4;
        let hr = 55 - (2 * i) / n + gauss(r) * 1.4;
        if (alcohol) { h *= 0.82; hr += 5; }
        if (ill) { h *= 0.75; hr += 7; }
        hrv.push({ t, v: missing ? null : round(h, 1) });
        rhr.push({ t, v: missing ? null : round(hr) });
        const total = 7.1 + gauss(r) * 0.75 - (alcohol ? 0.4 : 0);
        const ss = Math.max(40, Math.min(98, 32 + total * 7 + gauss(r) * 4 - (ill ? 8 : 0)));
        sleepScore.push({ t, v: missing ? null : round(ss) });
        readiness.push({ t, v: missing ? null : round(Math.max(35, Math.min(99, ss * 0.6 + 32 + gauss(r) * 5 - (alcohol ? 9 : 0) - (ill ? 14 : 0)))) });
        steps.push({ t, v: round(Math.max(1200, 8200 + gauss(r) * 2600 + (i % 7 === 5 ? 3500 : 0))) });
        if (i % 3 === 0) weight.push({ t, v: round(72 + Math.sin(i / 30) * 1.2 + gauss(r) * 0.3, 1) });
        if (alcohol) markers.push({ t, label: 'Alcohol', color: 'var(--g-activity-2)' });
        if (ill && !illness.has(i - 1)) markers.push({ t, label: 'Possible illness', color: 'var(--g-temp)' });
        if (!missing && i >= n - 120) scatter.push({ x: round(total, 2), y: round(ss), t });
    }

    // Personal baseline: median and quartiles of the previous 28 days.
    const bandPts: Band['points'] = hrv.map((p, i) => {
        const win = hrv.slice(Math.max(0, i - 28), i).map(q => q.v).filter((v): v is number => v !== null).sort((a, b) => a - b);
        if (win.length < 7) return { t: p.t, low: null, high: null };
        const q = (f: number) => win[Math.min(win.length - 1, Math.floor(f * (win.length - 1)))];
        return { t: p.t, low: q(0.25), high: q(0.75) };
    });

    // 7 days of 5-minute heart rate (2,016 points)
    const intradayHr: Point[] = [];
    const startIntra = END - 6 * DAY;
    for (let k = 0; k < 7 * 288; k++) {
        const ms = startIntra + k * 5 * MIN;
        const hourOfDay = (ms % DAY) / (60 * MIN);
        const asleep = hourOfDay < 6.5 || hourOfDay > 23.2;
        const base = asleep ? 52 : 70 + 8 * Math.sin((hourOfDay - 8) / 3);
        const burst = !asleep && r() < 0.02 ? 45 : 0;
        intradayHr.push({ t: toDateTimeString(ms), v: r() < 0.015 ? null : round(base + gauss(r) * 3 + burst) });
    }

    const gaps: Point[] = Array.from({ length: 40 }, (_, i) => {
        const t = toDayString(END - (39 - i) * DAY);
        const gap = (i > 8 && i < 13) || i === 20 || (i > 27 && i < 30) || i === 32 || i === 34;
        return { t, v: gap ? null : round(60 + 10 * Math.sin(i / 4) + gauss(r) * 3) };
    });
    const single: Point[] = [{ t: toDayString(END), v: 71 }];
    const allNull: Point[] = Array.from({ length: 14 }, (_, i) => ({ t: toDayString(END - (13 - i) * DAY), v: null }));

    return { hrv, rhr, band: { points: bandPts, label: 'Usual range', color: 'var(--g-hrv)' }, markers, sleepScore, readiness, steps, weight, intradayHr, gaps, single, allNull, scatter, night: makeNight(r) };
}

function makeNight(r: () => number): LabData['night'] {
    const start = END - 50 * MIN + 12 * MIN; // 23:22 the evening before END
    const samples = 94; // ~7h50m of 5-minute epochs
    const hypnogram: HypnogramPoint[] = [];
    const hr: Point[] = [];
    const hrv: Point[] = [];
    for (let i = 0; i < samples; i++) {
        const ms = start + i * 5 * MIN;
        const f = i / samples;
        const cycle = (i % 18) / 18; // ~90-minute cycles
        let stage: Stage;
        if (i < 2) stage = 'awake';
        else if (cycle < 0.15) stage = 'light';
        else if (cycle < 0.45) stage = f < 0.55 ? 'deep' : 'light';
        else if (cycle < 0.7) stage = 'light';
        else stage = f > 0.25 ? 'rem' : 'light';
        if (r() < 0.04 || i === samples - 1) stage = 'awake';
        hypnogram.push({ t: toDateTimeString(ms), stage });
        const base = 61 - 11 * Math.sin(Math.min(1, f * 1.6) * Math.PI * 0.5) + (f > 0.75 ? (f - 0.75) * 20 : 0);
        hr.push({ t: toDateTimeString(ms), v: round(base + (stage === 'rem' ? 3 : stage === 'awake' ? 6 : 0) + gauss(r) * 1.2) });
        hrv.push({ t: toDateTimeString(ms), v: r() < 0.06 ? null : round(38 + 30 * Math.sin(f * Math.PI) + (stage === 'deep' ? 8 : 0) + gauss(r) * 5) });
    }
    return { hypnogram, hr, hrv, start: toDateTimeString(start), end: toDateTimeString(start + samples * 5 * MIN) };
}

function LabCard({ title, note, children, wide }: { title: string; note?: string; children: ReactNode; wide?: boolean }) {
    return (
        <section
            className={wide ? 'md:col-span-2' : undefined}
            style={{
                background: 'var(--g-surface)',
                border: '1px solid var(--g-border)',
                borderRadius: 'var(--g-radius-card)',
                padding: 16,
                minWidth: 0,
                boxShadow: 'inset 0 1px 0 rgba(255,255,255,0.04)',
            }}
        >
            <h2 style={{ fontSize: 15, fontWeight: 600, color: 'var(--g-text)', margin: 0 }}>{title}</h2>
            {note && <p style={{ fontSize: 12.5, color: 'var(--g-text-muted)', margin: '4px 0 12px' }}>{note}</p>}
            {!note && <div style={{ height: 12 }} />}
            {children}
        </section>
    );
}

function Presets({ value, onPick }: { value: string; onPick: (k: string) => void }) {
    return (
        <div style={{ display: 'flex', gap: 6, flexWrap: 'wrap', marginBottom: 10 }}>
            {['30d', '90d', 'All'].map(k => (
                <button key={k} type="button" className="gchart-chip" aria-pressed={value === k} onClick={() => onPick(k)}>
                    {k}
                </button>
            ))}
        </div>
    );
}

function StatTileDemo({ label, value, unit, points, color, band }: { label: string; value: string; unit: string; points: Point[]; color: string; band?: Band }) {
    return (
        <div style={{ background: 'var(--g-surface)', border: '1px solid var(--g-border)', borderRadius: 16, padding: 12, minWidth: 0 }}>
            <div style={{ fontSize: 12, color: 'var(--g-text-muted)' }}>{label}</div>
            <div style={{ fontSize: 22, fontWeight: 650, color: 'var(--g-text)', fontVariantNumeric: 'tabular-nums' }}>
                {value} <span style={{ fontSize: 12, fontWeight: 500, color: 'var(--g-text-muted)' }}>{unit}</span>
            </div>
            <Sparkline points={points} color={color} band={band} height={36} />
        </div>
    );
}

export function ChartLabPage() {
    const data = useMemo(() => generate(), []);
    const [preset, setPreset] = useState('90d');
    const [range, setRange] = useState<TimeRange | undefined>(() => ({ start: toDayString(END - 89 * DAY), end: toDayString(END) }));
    const [scrubbed, setScrubbed] = useState<string | null>(null);
    const [nightT, setNightT] = useState<string | null>(null);
    const [picked, setPicked] = useState<string | null>(null);

    const hrvSeries = useMemo((): Series[] => [
        { id: 'hrv', label: 'HRV', color: 'var(--g-hrv)', unit: 'ms', kind: 'area', points: data.hrv, decimals: 0 },
        { id: 'rhr', label: 'Resting HR', color: 'var(--g-hr)', unit: 'bpm', kind: 'line', axis: 'right', points: data.rhr },
    ], [data]);
    const bands = useMemo(() => [data.band], [data]);
    const syncA = useMemo((): Series[] => [{ id: 'sleep', label: 'Sleep score', color: 'var(--g-sleep)', kind: 'area', points: data.sleepScore.slice(-60) }], [data]);
    const syncB = useMemo((): Series[] => [{ id: 'ready', label: 'Readiness', color: 'var(--g-readiness)', kind: 'line', points: data.readiness.slice(-60) }], [data]);
    const stepSeries = useMemo((): Series[] => [{ id: 'steps', label: 'Steps', color: 'var(--g-activity)', kind: 'bar', points: data.steps.slice(-45) }], [data]);
    const stepKinds = useMemo((): Series[] => [
        { id: 'w', label: 'Weight (step)', color: 'var(--g-breath)', unit: 'kg', kind: 'step', points: data.weight.slice(-20), decimals: 1 },
        { id: 'goal', label: 'Goal', color: 'var(--g-text-muted)', unit: 'kg', kind: 'line', dashed: true, points: data.weight.slice(-20).map(p => ({ t: p.t, v: 71.5 })) },
    ], [data]);
    const intra = useMemo((): Series[] => [{ id: 'hr5', label: 'Heart rate', color: 'var(--g-hr)', unit: 'bpm', kind: 'area', points: data.intradayHr }], [data]);
    const gapSeries = useMemo((): Series[] => [{ id: 'g', label: 'With gaps', color: 'var(--g-readiness)', kind: 'area', points: data.gaps }], [data]);
    const singleSeries = useMemo((): Series[] => [{ id: 's', label: 'Single point', color: 'var(--g-sleep)', kind: 'line', unit: 'pts', points: data.single }], [data]);
    const nullSeries = useMemo((): Series[] => [{ id: 'n', label: 'All null', color: 'var(--g-hr)', points: data.allNull }], [data]);

    // Rows shaped like the dashboard's widget data (keyed by data path), for the migrated widgets.
    const widgetRows = useMemo(() => data.sleepScore.slice(-45).map((p, i) => ({
        date: p.t,
        'resilience.sleep_recovery': p.v === null ? null : Math.round(p.v * 0.8),
        'resilience.daytime_recovery': data.readiness[data.readiness.length - 45 + i].v,
        'resilience.stress': Math.round(30 + 20 * Math.sin(i / 4)),
        'activity.steps': data.steps[data.steps.length - 45 + i].v,
    })), [data]);
    const contributors = [
        { name: 'deep sleep', value: 82 }, { name: 'efficiency', value: 91 }, { name: 'latency', value: 74 },
        { name: 'rem sleep', value: 88 }, { name: 'restfulness', value: 69 }, { name: 'timing', value: 95 },
        { name: 'total sleep', value: 86 },
    ];
    const readinessContrib = [
        { subject: 'activity balance', value: 78 }, { subject: 'body temperature', value: 96 },
        { subject: 'hrv balance', value: 71 }, { subject: 'previous day activity', value: 84 },
        { subject: 'previous night', value: 80 }, { subject: 'recovery index', value: 92 },
        { subject: 'resting heart rate', value: 88 }, { subject: 'sleep balance', value: 75 },
    ];

    const pick = (k: string) => {
        setPreset(k);
        if (k === 'All') setRange(undefined);
        else setRange({ start: toDayString(END - (k === '30d' ? 29 : 89) * DAY), end: toDayString(END) });
    };

    return (
        <div style={{ maxWidth: 1200, margin: '0 auto', padding: '20px 16px 80px', color: 'var(--g-text)' }}>
            <header style={{ marginBottom: 16 }}>
                <h1 style={{ fontSize: 24, fontWeight: 700, margin: 0 }}>Chart lab</h1>
                <p style={{ fontSize: 13, color: 'var(--g-text-muted)', margin: '4px 0 0' }}>
                    Every chart-kit component with generated data. Drag to read values; drag (mouse), pinch or ctrl/⌘ + scroll to zoom; double-click or double-tap to reset.
                </p>
            </header>
            <div className="grid grid-cols-1 gap-4 md:grid-cols-2">
                <LabCard
                    wide
                    title="HRV with personal baseline, resting HR on the right axis"
                    note={`Controlled range (presets) · markers for tags · ${scrubbed ? `scrubbing ${scrubbed}` : 'not scrubbing'}${range ? ` · range ${range.start} → ${range.end}` : ' · full range'}`}
                >
                    <Presets value={preset} onPick={pick} />
                    <TimeSeriesChart
                        series={hrvSeries}
                        bands={bands}
                        markers={data.markers}
                        height={260}
                        range={range}
                        onRangeChange={r => { setRange(r ?? undefined); setPreset(r ? 'custom' : 'All'); }}
                        onScrub={setScrubbed}
                    />
                </LabCard>

                <LabCard title="Synced crosshair (syncId)" note="Scrub either chart; both follow.">
                    <TimeSeriesChart series={syncA} syncId="lab-sync" height={150} yDomain={[40, 100]} />
                    <div style={{ height: 10 }} />
                    <TimeSeriesChart series={syncB} syncId="lab-sync" height={150} yDomain={[40, 100]} />
                </LabCard>

                <LabCard title="Bars, steps and dashed lines">
                    <TimeSeriesChart series={stepSeries} height={160} />
                    <div style={{ height: 12 }} />
                    <TimeSeriesChart series={stepKinds} height={160} />
                </LabCard>

                <LabCard wide title="Dense intraday data: 2,016 five-minute points" note="Min/max decimation per pixel; pinch or brush to see single readings.">
                    <TimeSeriesChart series={intra} height={220} />
                </LabCard>

                <LabCard title="Interactive sleep timeline" note={nightT ? `onScrub: ${nightT}` : 'Tap any moment; pinch or brush to zoom.'}>
                    <SleepTimeline
                        hypnogram={data.night.hypnogram}
                        heartRate={data.night.hr}
                        hrv={data.night.hrv}
                        start={data.night.start}
                        end={data.night.end}
                        onScrub={setNightT}
                    />
                </LabCard>

                <LabCard title="Sparklines">
                    <div className="grid grid-cols-2 gap-3">
                        <StatTileDemo label="HRV" value="54" unit="ms" points={data.hrv.slice(-30)} color="var(--g-hrv)" band={{ points: data.band.points.slice(-30), color: 'var(--g-hrv)' }} />
                        <StatTileDemo label="Resting HR" value="53" unit="bpm" points={data.rhr.slice(-30)} color="var(--g-hr)" />
                        <StatTileDemo label="Steps" value="9,412" unit="" points={data.steps.slice(-30)} color="var(--g-activity)" />
                        <StatTileDemo label="With gaps" value="61" unit="" points={data.gaps} color="var(--g-readiness)" />
                        <StatTileDemo label="Single point" value="71" unit="" points={data.single} color="var(--g-sleep)" />
                        <StatTileDemo label="No data" value="–" unit="" points={data.allNull} color="var(--g-hr)" />
                    </div>
                </LabCard>

                <LabCard title="Scatter: sleep duration vs sleep score" note={picked ? `Selected ${picked}` : 'Tap or click a night to select it.'}>
                    <ScatterPlot
                        points={data.scatter}
                        xLabel="Total sleep (h)"
                        yLabel="Sleep score"
                        color="var(--g-sleep)"
                        onPointSelect={p => setPicked(`${p.t}: ${p.x} h, score ${p.y}`)}
                    />
                </LabCard>

                <LabCard title="Compare periods: this week vs last" note="Differences with 95% intervals, centred on zero.">
                    <ComparisonBars
                        zero
                        unit="%"
                        decimals={1}
                        items={[
                            { label: 'HRV', value: 6.2, low: 1.8, high: 10.4, color: 'var(--g-hrv)', sublabel: '52 → 55 ms' },
                            { label: 'Resting HR', value: -2.1, low: -4.0, high: -0.3, color: 'var(--g-hr)', sublabel: '55 → 54 bpm' },
                            { label: 'Deep sleep', value: 8.5, low: -3.2, high: 19.8, color: 'var(--g-stage-deep)' },
                            { label: 'Sleep score', value: 3.4, low: 0.6, high: 6.1, color: 'var(--g-sleep)' },
                            { label: 'Steps', value: -11.8, low: -20.5, high: -3.0, color: 'var(--g-activity)' },
                        ]}
                    />
                </LabCard>

                <LabCard title="Comparison bars (absolute)">
                    <ComparisonBars
                        items={['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'].map((d, i) => ({
                            label: d,
                            value: [78, 81, 80, 83, 76, 71, 74][i],
                            color: i >= 5 ? 'var(--g-activity)' : 'var(--g-sleep)',
                        }))}
                        max={100}
                    />
                </LabCard>

                <LabCard wide title="Dashboard widgets (migrated to the kit, same props as before)" note="TrendChartCanvas with three keys · BarChartCanvas with dates and with contributors · RadarChartCanvas.">
                    <div className="grid grid-cols-1 gap-4 md:grid-cols-2">
                        <div style={{ height: 260 }}>
                            <TrendChartCanvas
                                data={widgetRows}
                                dataKey="resilience.stress"
                                dataKeys={['resilience.sleep_recovery', 'resilience.daytime_recovery', 'resilience.stress']}
                                title="Resilience"
                                color="#8AB4F8"
                            />
                        </div>
                        <div style={{ height: 260 }}>
                            <BarChartCanvas data={widgetRows} dataKey="activity.steps" categoryKey="date" color="#8AB4F8" />
                        </div>
                        <div style={{ height: 260 }}>
                            <BarChartCanvas data={contributors} dataKey="value" categoryKey="name" color="#8AB4F8" />
                        </div>
                        <div style={{ height: 260 }}>
                            <RadarChartCanvas data={readinessContrib} dataKey="value" axisKey="subject" color="#4ade80" />
                        </div>
                    </div>
                </LabCard>

                <LabCard title="Edge cases" note="Gaps for nulls · a single point · an all-null series.">
                    <TimeSeriesChart series={gapSeries} height={140} />
                    <div style={{ height: 10 }} />
                    <TimeSeriesChart series={singleSeries} height={120} />
                    <div style={{ height: 10 }} />
                    <TimeSeriesChart series={nullSeries} height={100} emptyMessage="No readings in the last 14 days" />
                </LabCard>
            </div>
        </div>
    );
}

export default ChartLabPage;
