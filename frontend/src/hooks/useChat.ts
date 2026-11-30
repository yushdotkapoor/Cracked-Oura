import { useState, useEffect, useCallback } from 'react';
import { api } from '@/lib/api';
import type { ChatMessage } from '@/types/api';

export type Message = ChatMessage;

// Chat history contains health data: it is kept in localStorage for convenience,
// and wiped on logout (see clearStoredChatHistory).
const STORAGE_KEY = 'oura_chat_history';
const CLEARED_EVENT = 'cracked-oura:chat-cleared';

function loadStoredMessages(): Message[] {
    try {
        const saved = localStorage.getItem(STORAGE_KEY);
        if (!saved) return [];
        const parsed: unknown = JSON.parse(saved);
        return Array.isArray(parsed) ? (parsed as Message[]) : [];
    } catch (e) {
        console.error("Failed to load chat history", e);
        return [];
    }
}

/**
 * Removes the persisted chat history and resets any mounted useChat() state.
 * Called on logout and whenever the app finds itself signed out.
 */
export function clearStoredChatHistory() {
    try {
        localStorage.removeItem(STORAGE_KEY);
    } catch {
        // Storage unavailable (private mode etc.): nothing persisted to clear.
    }
    window.dispatchEvent(new Event(CLEARED_EVENT));
}

export function useChat() {
    const [messages, setMessages] = useState<Message[]>(loadStoredMessages);
    const [isLoading, setIsLoading] = useState(false);

    // Save to local storage whenever messages change
    useEffect(() => {
        try {
            if (messages.length > 0) {
                localStorage.setItem(STORAGE_KEY, JSON.stringify(messages));
            } else {
                localStorage.removeItem(STORAGE_KEY);
            }
        } catch (e) {
            console.error("Failed to save chat history", e);
        }
    }, [messages]);

    // Reset in-memory history when it is cleared elsewhere (logout).
    useEffect(() => {
        const onCleared = () => setMessages([]);
        window.addEventListener(CLEARED_EVENT, onCleared);
        return () => window.removeEventListener(CLEARED_EVENT, onCleared);
    }, []);

    const sendMessage = useCallback(async (content: string) => {
        if (!content.trim() || isLoading) return;

        const userMessage: Message = { role: 'user', content };
        setMessages(prev => [...prev, userMessage]);
        setIsLoading(true);

        try {
            const data = await api.sendChatMessage(content, messages);

            const assistantMessage: Message = {
                role: 'assistant',
                content: data.response,
                thoughts: data.thoughts
            };
            setMessages(prev => [...prev, assistantMessage]);
        } catch (error) {
            console.error("Chat error:", error);
            setMessages(prev => [...prev, { role: 'assistant', content: "Sorry, I encountered an error processing your request." }]);
        } finally {
            setIsLoading(false);
        }
    }, [messages, isLoading]);

    const clearHistory = useCallback(() => {
        clearStoredChatHistory();
    }, []);

    return {
        messages,
        isLoading,
        sendMessage,
        clearHistory
    };
}
