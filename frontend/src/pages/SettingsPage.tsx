import { PageHeader } from '@/components/glow';
import { SettingsView } from '@/components/dashboard/SettingsPanel';
import { RingCard } from '@/components/settings/RingCard';

/** `#/settings` — Oura sync, dashboard layout backup and account, as a full page, with the ring's status below. */
export function SettingsPage() {
    return (
        <>
            <PageHeader title="Settings" subtitle="Oura sync, layout and account" />
            <SettingsView layout="page" />
            <div className="mt-4 md:mt-5">
                <RingCard />
            </div>
        </>
    );
}
