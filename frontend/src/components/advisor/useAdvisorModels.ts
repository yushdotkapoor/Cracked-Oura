/**
 * The local models (GET /api/advisor/models) and choosing one (POST /api/advisor/settings).
 * The last answer is kept for the session so the header doesn't flicker on revisits.
 */
import { useCallback, useEffect, useRef, useState } from 'react';
import { errorMessage, isAbortError } from '@/lib/api';
import { advisorApi, type AdvisorModels } from '@/lib/advisor-api';

export type ModelsHealth =
    /** Still asking the server. */
    | 'loading'
    /** Couldn't ask our own server. */
    | 'error'
    /** Ollama isn't answering. */
    | 'unreachable'
    /** Ollama answers but has no models. */
    | 'no_models'
    | 'ok';

export interface AdvisorModelsState {
    data: AdvisorModels | null;
    health: ModelsHealth;
    /** Error text when health is 'error'. */
    error: string | null;
    refreshing: boolean;
    /** The model being saved, while saving. */
    saving: string | null;
    saveError: string | null;
    refresh: () => void;
    select: (name: string) => Promise<boolean>;
    /** The model to ask with: only one we know is installed (else the server's default). */
    requestModel: string | undefined;
}

let lastPayload: AdvisorModels | null = null;

function healthOf(data: AdvisorModels | null, error: string | null): ModelsHealth {
    if (!data) return error ? 'error' : 'loading';
    if (!data.reachable) return 'unreachable';
    if (data.models.length === 0) return 'no_models';
    return 'ok';
}

/** `refreshKey`: a new value re-reads the list (e.g. after an answer failed because of Ollama). */
export function useAdvisorModels(refreshKey = ''): AdvisorModelsState {
    const [data, setData] = useState<AdvisorModels | null>(lastPayload);
    const [error, setError] = useState<string | null>(null);
    const [refreshing, setRefreshing] = useState(true);
    const [saving, setSaving] = useState<string | null>(null);
    const [saveError, setSaveError] = useState<string | null>(null);
    const [version, setVersion] = useState(0);
    const mounted = useRef(true);

    useEffect(() => {
        mounted.current = true;
        return () => {
            mounted.current = false;
        };
    }, []);

    useEffect(() => {
        const controller = new AbortController();
        advisorApi
            .models(controller.signal)
            .then(payload => {
                lastPayload = payload;
                setData(payload);
                setError(null);
            })
            .catch(err => {
                if (isAbortError(err)) return;
                setError(errorMessage(err, "Couldn't load the models."));
            })
            .finally(() => {
                if (!controller.signal.aborted) setRefreshing(false);
            });
        return () => controller.abort();
    }, [version, refreshKey]);

    const refresh = useCallback(() => {
        setRefreshing(true);
        setVersion(v => v + 1);
    }, []);

    const select = useCallback(async (name: string) => {
        setSaving(name);
        setSaveError(null);
        try {
            const payload = await advisorApi.setModel(name);
            lastPayload = payload;
            if (mounted.current) setData(payload);
            return true;
        } catch (err) {
            if (mounted.current) setSaveError(errorMessage(err, "Couldn't switch models."));
            return false;
        } finally {
            if (mounted.current) setSaving(null);
        }
    }, []);

    const health = healthOf(data, error);
    const current = data?.current ?? null;
    const requestModel = health === 'ok' && current && data?.models.some(m => m.name === current) ? current : undefined;

    return { data, health, error, refreshing, saving, saveError, refresh, select, requestModel };
}
