import { useState, useEffect, useCallback } from 'react';
import type { Dashboard } from '../types';

import { api, isRetryableError } from "@/lib/api";

const MAX_ATTEMPTS = 10;
const RETRY_DELAY_MS = 1000;

export const useDashboardPersistence = () => {
    const [savedDashboards, setSavedDashboards] = useState<Dashboard[] | null>(null);
    const [savedActiveDashboardId, setSavedActiveDashboardId] = useState<string | null>(null);

    // Load dashboards from server, retrying while the backend is still starting
    useEffect(() => {
        let cancelled = false;
        let retryTimer: number | undefined;
        let attempts = 0;

        const loadConfig = () => {
            api.getLayout()
                .then(data => {
                    if (cancelled) return;
                    if (data.dashboards && Array.isArray(data.dashboards)) {
                        setSavedDashboards(data.dashboards);
                        setSavedActiveDashboardId(data.activeDashboardId || data.dashboards[0]?.id || null);
                    } else if (data.widgets && data.layout) {
                        // Migration
                        const defaultDashboard: Dashboard = {
                            id: 'default',
                            name: 'Daily Overview',
                            widgets: data.widgets,
                            layout: data.layout
                        };
                        setSavedDashboards([defaultDashboard]);
                        setSavedActiveDashboardId('default');
                    }
                })
                .catch(err => {
                    if (cancelled) return;
                    attempts++;
                    // Only network errors / 5xx are worth retrying; a 401 is handled by the auth gate.
                    if (isRetryableError(err) && attempts < MAX_ATTEMPTS) {
                        retryTimer = window.setTimeout(loadConfig, RETRY_DELAY_MS);
                    } else {
                        console.error("Failed to load dashboard config:", err);
                    }
                });
        };

        loadConfig();
        return () => {
            cancelled = true;
            window.clearTimeout(retryTimer);
        };
    }, []);

    const saveDashboards = useCallback((dashboards: Dashboard[], activeDashboardId: string) => {
        api.saveLayout({ dashboards, activeDashboardId })
            .catch(err => console.error("Error saving dashboard config:", err));

        // Optimistic update
        setSavedDashboards(dashboards);
        setSavedActiveDashboardId(activeDashboardId);
    }, []);

    return { savedDashboards, savedActiveDashboardId, saveDashboards };
};
