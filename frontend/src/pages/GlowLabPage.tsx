import { useState } from 'react';
import { Moon, Sparkles } from 'lucide-react';
import {
    DateNav,
    DeltaChip,
    EmptyState,
    GlassCard,
    PageHeader,
    Reveal,
    RevealGroup,
    ScoreRing,
    SegmentedControl,
    Sheet,
    Skeleton,
    StatTile,
    SyncStatusPill,
    todayDay,
} from '@/components/glow';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Label } from '@/components/ui/label';
import { Switch } from '@/components/ui/switch';

/**
 * Dev-only gallery of the Night glow primitives (`#/glow-lab`, not in production builds).
 * Every value here is made up.
 */
export default function GlowLabPage() {
    const [range, setRange] = useState<'7d' | '30d' | '90d'>('30d');
    const [day, setDay] = useState(todayDay());
    const [sheetOpen, setSheetOpen] = useState(false);
    const [ringsKey, setRingsKey] = useState(0);
    const [toggle, setToggle] = useState(true);

    return (
        <>
            <PageHeader
                title="Glow lab"
                subtitle="Night glow primitives with made-up values"
                right={
                    <>
                        <DateNav day={day} onChange={setDay} max={todayDay()} />
                        <SyncStatusPill />
                    </>
                }
            />

            <RevealGroup className="space-y-5">
                <Reveal>
                    <GlassCard className="p-5 md:p-8">
                        <div className="mb-6 flex items-center justify-between gap-3">
                            <h2 className="eyebrow">Score rings</h2>
                            <Button variant="ghost" size="sm" onClick={() => setRingsKey(k => k + 1)}>
                                Replay
                            </Button>
                        </div>
                        <div key={ringsKey} className="flex flex-wrap items-start justify-around gap-6">
                            <ScoreRing kind="sleep" value={84} delta={6} size="lg" onClick={() => setSheetOpen(true)} />
                            <ScoreRing kind="readiness" value={71} delta={-4} size="lg" />
                            <ScoreRing kind="activity" value={93} delta={0} size="lg" />
                        </div>
                        <div className="mt-8 flex flex-wrap items-start justify-around gap-6 border-t border-white/[0.06] pt-6">
                            <ScoreRing kind="sleep" value={62} size="md" />
                            <ScoreRing kind="readiness" value={null} size="md" />
                            <ScoreRing kind="activity" value={48} size="sm" />
                            <ScoreRing kind="sleep" value={100} size="sm" animate={false} />
                        </div>
                    </GlassCard>
                </Reveal>

                <Reveal className="grid grid-cols-2 gap-3 md:grid-cols-4 md:gap-4">
                    <StatTile label="HRV" value={52} unit="ms" accent="var(--g-hrv)" delta={{ value: 6, good: true, label: 'vs usual' }} />
                    <StatTile label="Lowest HR" value={48} unit="bpm" accent="var(--g-hr)" delta={{ value: 4, good: false, label: 'vs usual' }} />
                    <StatTile label="Total sleep" value="7h 24m" accent="var(--g-sleep)" delta={{ value: -3, good: false }} onClick={() => setSheetOpen(true)} />
                    <StatTile label="Temperature" value={null} unit="°C" accent="var(--g-temp)" />
                </Reveal>

                <Reveal className="grid gap-4 md:grid-cols-3">
                    <GlassCard glow="readiness" className="space-y-4 p-5">
                        <h2 className="eyebrow">Controls</h2>
                        <SegmentedControl
                            aria-label="Range"
                            options={[
                                { value: '7d', label: '7 days' },
                                { value: '30d', label: '30 days' },
                                { value: '90d', label: '90 days' },
                            ]}
                            value={range}
                            onChange={setRange}
                        />
                        <div className="flex flex-wrap gap-2">
                            <DeltaChip value={12.4} suffix="%" decimals={1} good />
                            <DeltaChip value={-3} suffix=" ms" good={false} />
                            <DeltaChip value={0.2} />
                            <DeltaChip value={-8} suffix=" bpm" good />
                        </div>
                        <div className="flex flex-wrap gap-2">
                            <Button>
                                <Sparkles /> Primary
                            </Button>
                            <Button variant="secondary">Secondary</Button>
                            <Button variant="outline">Outline</Button>
                            <Button variant="ghost">Ghost</Button>
                        </div>
                    </GlassCard>
                    <GlassCard className="space-y-4 p-5">
                        <h2 className="eyebrow">Form</h2>
                        <div className="space-y-2">
                            <Label htmlFor="lab-input">Label</Label>
                            <Input id="lab-input" placeholder="Placeholder" className="h-11" />
                        </div>
                        <div className="flex items-center justify-between">
                            <Label htmlFor="lab-switch">A switch</Label>
                            <Switch id="lab-switch" checked={toggle} onCheckedChange={setToggle} />
                        </div>
                        <Button className="h-11 w-full" onClick={() => setSheetOpen(true)}>
                            Open sheet
                        </Button>
                    </GlassCard>
                    <GlassCard glow="activity" className="space-y-3 p-5">
                        <h2 className="eyebrow">Loading</h2>
                        <Skeleton className="h-6 w-2/3" />
                        <Skeleton className="h-24 w-full" />
                        <div className="flex gap-2">
                            <Skeleton className="h-10 w-10 rounded-full" />
                            <Skeleton className="h-10 flex-1" />
                        </div>
                    </GlassCard>
                </Reveal>

                <Reveal>
                    <GlassCard glow="sleep">
                        <EmptyState
                            icon={<Moon />}
                            tone="sleep"
                            title="No night recorded"
                            body="Wear your ring to bed and sync in the morning to see your sleep here."
                            action={<Button variant="secondary">Sync now</Button>}
                        />
                    </GlassCard>
                </Reveal>
            </RevealGroup>

            <Sheet
                open={sheetOpen}
                onOpenChange={setSheetOpen}
                title="Sleep score"
                description="What went into last night's 84"
                footer={
                    <Button className="h-11 w-full" onClick={() => setSheetOpen(false)}>
                        Done
                    </Button>
                }
            >
                <div className="space-y-3">
                    {[
                        ['Total sleep', 88],
                        ['Efficiency', 92],
                        ['Restfulness', 74],
                        ['REM sleep', 81],
                        ['Deep sleep', 69],
                        ['Latency', 95],
                        ['Timing', 78],
                    ].map(([label, value]) => (
                        <div key={label} className="space-y-1.5">
                            <div className="flex justify-between text-sm">
                                <span className="text-glow-muted">{label}</span>
                                <span className="font-semibold tabular-nums">{value}</span>
                            </div>
                            <div className="h-1.5 overflow-hidden rounded-full bg-white/[0.07]">
                                <div
                                    className="h-full rounded-full"
                                    style={{
                                        width: `${value}%`,
                                        background: 'linear-gradient(90deg, var(--g-sleep), var(--g-sleep-2))',
                                    }}
                                />
                            </div>
                        </div>
                    ))}
                </div>
            </Sheet>
        </>
    );
}
