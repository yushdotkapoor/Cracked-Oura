import { createContext, useContext } from 'react';
import { api, ApiError, notifyAuthRequired } from '@/lib/api';
import { clearStoredChatHistory } from '@/hooks/useChat';
import type { AuthStatus } from '@/types/api';

/** Mirrors the backend's minimum (POST /api/auth/setup and change-password). */
export const MIN_PASSWORD_LENGTH = 10;

export interface AuthContextValue {
    status: AuthStatus;
    /** Re-reads /api/auth/status (drops back to the login screen if the session is gone). */
    refresh: () => void;
}

export const AuthContext = createContext<AuthContextValue | null>(null);

/** Auth status of the current viewer; null outside <AuthGate>. */
export function useAuth(): AuthContextValue | null {
    return useContext(AuthContext);
}

/**
 * Ends the web session, wipes health data kept in this browser (chat history)
 * and returns to the login screen. Throws if the server couldn't log us out.
 */
export async function logout(): Promise<void> {
    try {
        await api.authLogout();
    } catch (err) {
        // Already signed out is fine; anything else means the cookie may still be valid.
        if (!(err instanceof ApiError && err.status === 401)) throw err;
    }
    clearStoredChatHistory();
    notifyAuthRequired({ reason: 'logout' });
}
