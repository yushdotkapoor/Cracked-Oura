import { useState, useEffect } from 'react';

import { api, isAbortError, isRetryableError } from '@/lib/api';
import type { DayData } from '@/types/api';

const MAX_ATTEMPTS = 10;
const RETRY_DELAY_MS = 1000;

type SleepSessionData = NonNullable<DayData['sleep_sessions']>[number];

export const useOuraData = (date: string) => {
    const [data, setData] = useState<DayData | null>(null);

    useEffect(() => {
        if (!date) return;

        const controller = new AbortController();
        let retryTimer: number | undefined;
        let attempts = 0;

        // Retry only while the backend is unreachable/starting (network error or 5xx).
        // A 4xx (e.g. 401 -> login screen) won't fix itself by retrying.
        const fetchData = () => {
            api.getDailyData(date, { signal: controller.signal })
                .then(setData)
                .catch(err => {
                    if (isAbortError(err)) return;
                    attempts++;
                    if (isRetryableError(err) && attempts < MAX_ATTEMPTS) {
                        retryTimer = window.setTimeout(fetchData, RETRY_DELAY_MS);
                    } else {
                        // Don't keep showing the previous day's data for this date.
                        setData(null);
                    }
                });
        };
        fetchData();

        return () => {
            controller.abort();
            window.clearTimeout(retryTimer);
        };
    }, [date]);

    return {
        // Pass through the raw data structure but add formatted helpers where needed
        ...data,
        // Adapter: Find primary sleep session (longest one) for widgets expecting singular 'sleep_session'
        sleep_session: data?.sleep_sessions?.reduce<SleepSessionData | null>((longest, current) => {
            if (!longest) return current;
            return (current.total_sleep_duration || 0) > (longest.total_sleep_duration || 0) ? current : longest;
        }, null),
        sleepSessions: data?.sleep_sessions || [],
        readiness: data?.readiness ? {
            ...data.readiness,
        } : null,
        activity: data?.activity ? {
            ...data.activity,
            steps: data.activity.steps
        } : null,
        sleep: data?.sleep ? {
            ...data.sleep,
            total: data.sleep.total_sleep_duration ? Math.round(data.sleep.total_sleep_duration / 60) : 0, // in minutes
            average_spo2: data.sleep.average_spo2,
            breathing_disturbance_index: data.sleep.breathing_disturbance_index
        } : null,
        resilience: data?.resilience ? [data.resilience] : [], // Adapter for array expectation if needed
    };
};
