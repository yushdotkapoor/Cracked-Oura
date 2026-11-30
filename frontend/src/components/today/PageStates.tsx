/** Whole-page states shared by Today and Sleep: empty database, a day without data, a failed load. */
import type { ReactNode } from 'react';
import { CalendarX2, CloudOff, RotateCw, Settings, Sparkles } from 'lucide-react';
import { EmptyState, GlassCard, formatDayLabel, type GlowTone } from '@/components/glow';
import { Button } from '@/components/ui/button';
import { errorMessage } from '@/lib/api';
import { Link } from '@/lib/router';

/** Nothing imported yet: point to Settings to sync or import. */
export function Onboarding({ tone = 'readiness' }: { tone?: GlowTone }) {
    return (
        <GlassCard glow={tone} className="overflow-hidden">
            <EmptyState
                icon={<Sparkles />}
                tone={tone}
                title="Let's bring in your data"
                body={
                    <>
                        Connect your Oura account in Settings to sync every morning, or import an Oura data export.
                        Your scores, nights and trends will show up here.
                    </>
                }
                className="py-14 md:py-20"
                action={
                    <Button asChild className="h-11 rounded-full px-5">
                        <Link to="/settings">
                            <Settings /> Open Settings
                        </Link>
                    </Button>
                }
            />
        </GlassCard>
    );
}

export function NoDataForDay({ day, latest, base, title, body, icon, tone = 'none', extra }: {
    day: string;
    latest?: string | null;
    base: '/today' | '/sleep';
    title?: string;
    body?: ReactNode;
    icon?: ReactNode;
    tone?: GlowTone;
    extra?: ReactNode;
}) {
    return (
        <GlassCard glow={tone === 'none' ? undefined : tone}>
            <EmptyState
                icon={icon ?? <CalendarX2 />}
                tone={tone}
                title={title ?? `Nothing recorded on ${formatDayLabel(day)}`}
                body={body ?? "Your ring didn't record any data for this day. Use the arrows or swipe to another day."}
                className="py-12"
                action={
                    <div className="flex flex-wrap justify-center gap-2">
                        {extra}
                        {latest && latest !== day && (
                            <Button asChild variant="secondary" className="h-11 rounded-full px-5">
                                <Link to={base} replace>
                                    Go to the latest day
                                </Link>
                            </Button>
                        )}
                    </div>
                }
            />
        </GlassCard>
    );
}

export function PageError({ error, onRetry, what = 'this day' }: { error: unknown; onRetry: () => void; what?: string }) {
    return (
        <GlassCard role="alert">
            <EmptyState
                icon={<CloudOff />}
                tone="hr"
                title={`Couldn't load ${what}`}
                body={errorMessage(error, 'The server could not be reached. Check your connection and try again.')}
                className="py-12"
                action={
                    <Button onClick={onRetry} className="h-11 rounded-full px-5">
                        <RotateCw /> Try again
                    </Button>
                }
            />
        </GlassCard>
    );
}
