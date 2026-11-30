import { PageHeader } from '@/components/glow';
import { SettingsView } from '@/components/dashboard/SettingsPanel';

/** `#/settings` — Oura sync, dashboard layout backup and account, as a full page. */
export function SettingsPage() {
    return (
        <>
            <PageHeader title="Settings" subtitle="Oura sync, layout and account" />
            <SettingsView layout="page" />
        </>
    );
}
