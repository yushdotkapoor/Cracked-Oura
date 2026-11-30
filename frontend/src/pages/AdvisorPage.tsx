/**
 * `#/advisor` — the AI health analyst. Local Ollama models with tool calling, streamed over SSE:
 * answers show which data they looked at (step chips with mini visuals), numbers stand out, and
 * the conversation stays in this browser. `#/advisor?q=...` asks that question on open (once).
 */
import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { AnimatePresence, motion } from 'motion/react';
import { ArrowDown, Database, ShieldCheck, SquarePen } from 'lucide-react';
import { GlassCard } from '@/components/glow';
import { MetricDrilldownSheet } from '@/components/drilldown';
import {
    AdvisorUiContext,
    AssistantMessage,
    Composer,
    EmptyChat,
    ErrorCard,
    ModelChip,
    ModelSheet,
    SuggestionButton,
    UserMessage,
    announcementFor,
    buildSuggestions,
    rangeLabel,
    useAdvisorData,
    useAdvisorModels,
    useKeyboardInset,
    useStickToBottom,
    type AdvisorUi,
    type ComposerHandle,
} from '@/components/advisor';
import { retryAnswer, sendQuestion, useChat, type AssistantTurn } from '@/hooks/useChat';
import { useIsDesktop } from '@/hooks/useMediaQuery';
import { navigate, useRoute } from '@/lib/router';
import { cn } from '@/lib/utils';

const MODEL_ERRORS = new Set(['unreachable', 'no_models', 'model_not_found']);

const CAPABILITIES = [
    'Daily scores and what moved them',
    'Nights: stages, heart rate and HRV',
    'Trends for every metric',
    'Your usual ranges and unusual days',
    'How tags like alcohol affect you',
    'What moves together (correlations)',
    'Week-to-week comparisons',
];

function DataRange({ range, className }: { range: { first: string; last: string }; className?: string }) {
    return (
        <p className={cn('mt-3 flex items-center gap-1.5 border-t border-white/[0.06] pt-3 text-[12px] text-glow-muted', className)}>
            <Database className="h-3.5 w-3.5" aria-hidden="true" />
            Your data: {rangeLabel(range.first, range.last)}
        </p>
    );
}

export function AdvisorPage() {
    const route = useRoute();
    const chat = useChat();
    const lastAssistant = useMemo(
        () => [...chat.turns].reverse().find((t): t is AssistantTurn => t.role === 'assistant'),
        [chat.turns],
    );
    const modelErrorKey = lastAssistant?.error && MODEL_ERRORS.has(lastAssistant.error.code) ? lastAssistant.id : '';
    const models = useAdvisorModels(modelErrorKey);
    const dataState = useAdvisorData();
    const isDesktop = useIsDesktop();
    const keyboardInset = useKeyboardInset();

    const [draft, setDraft] = useState('');
    const [modelOpen, setModelOpen] = useState(false);
    const [drill, setDrill] = useState<{ id: string | null; day: string | null; open: boolean }>({ id: null, day: null, open: false });
    const listRef = useRef<HTMLDivElement>(null);
    const composerRef = useRef<ComposerHandle>(null);

    const empty = chat.turns.length === 0;
    // Follow answers while they stream. Otherwise growth comes from the reader (a chip opened,
    // "Show all rows") and must not move the page.
    const { away, jump } = useStickToBottom(listRef, chat.busy);
    const { requestModel, refresh: refreshModels, health } = models;
    const modelName = health === 'ok' ? models.data?.current ?? null : null;

    const ask = useCallback(
        (question: string) => {
            if (!sendQuestion(question, { model: requestModel })) return;
            setDraft('');
            jump('auto');
        },
        [requestModel, jump],
    );

    const openModels = useCallback(() => {
        refreshModels();
        setModelOpen(true);
    }, [refreshModels]);

    const ui = useMemo<AdvisorUi>(
        () => ({
            labels: dataState.data?.labels ?? new Map(),
            byLabel: dataState.data?.byLabel ?? new Map(),
            openMetric: (id, day) => setDrill({ id, day: day ?? null, open: true }),
            chooseModel: openModels,
        }),
        [dataState.data, openModels],
    );

    // `?q=` from a drill-down: ask once, then drop it from the URL (a reload won't ask again).
    const askedRef = useRef<string | null>(null);
    const query = route.query.q?.trim() ?? '';
    useEffect(() => {
        if (!query) {
            askedRef.current = null;
            return;
        }
        if (askedRef.current === query) return;
        askedRef.current = query;
        navigate('/advisor', { replace: true });
        // A question from elsewhere wins over an answer still being written.
        if (sendQuestion(query, { model: requestModel, interrupt: true })) jump('auto');
    }, [query, requestModel, jump]);

    // Opening the page with history: show the latest exchange.
    useEffect(() => {
        if (chat.turns.length) jump('auto');
        // Only on mount.
        // eslint-disable-next-line react-hooks/exhaustive-deps
    }, []);

    const retry = useCallback(
        (id: string) => {
            if (retryAnswer(id, { model: requestModel })) jump('auto');
        },
        [requestModel, jump],
    );

    const suggestions = useMemo(() => buildSuggestions(dataState.data), [dataState.data]);
    // null while loading; when the lookup failed, fall back to the default suggestions.
    const hasData = dataState.data ? dataState.data.range !== null : dataState.status === 'error' ? true : null;
    const range = dataState.data?.range ?? null;
    // Progress is announced by the thinking row (role=status); this says how it ended.
    const announcement = announcementFor(lastAssistant);

    return (
        <AdvisorUiContext.Provider value={ui}>
            <div className="flex min-h-[calc(100dvh-var(--shell-pad-top)-var(--shell-pad-bottom))] flex-col">
                <header className="mb-5 md:mb-7">
                    <div className="flex items-center justify-between gap-3">
                        <h1 className="text-[28px] font-semibold leading-[1.15] tracking-[-0.025em] text-glow-text md:text-[32px]">Advisor</h1>
                        <div className="flex min-w-0 items-center gap-2">
                            <ModelChip models={models} onOpen={openModels} />
                            <button
                                type="button"
                                onClick={() => {
                                    chat.newChat();
                                    composerRef.current?.focus();
                                }}
                                disabled={empty}
                                aria-label="New chat"
                                className="glass-raised inline-flex h-11 shrink-0 items-center justify-center gap-2 rounded-full px-3 text-[14px] font-medium text-glow-text transition-colors hover:border-white/[0.16] focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70 disabled:opacity-45 md:px-4"
                            >
                                <SquarePen className="h-[18px] w-[18px]" aria-hidden="true" />
                                <span className="hidden md:inline">New chat</span>
                            </button>
                        </div>
                    </div>
                    <p className="mt-1.5 flex items-start gap-1.5 text-sm text-glow-muted">
                        <ShieldCheck className="mt-0.5 h-4 w-4 shrink-0 text-glow-good" aria-hidden="true" />
                        <span>
                            Runs on your own computer with{' '}
                            {modelName ? <span className="font-mono text-[13px] text-glow-text">{modelName}</span> : 'Ollama'}. Nothing
                            leaves it.
                        </span>
                    </p>
                </header>

                <div className="flex flex-1 flex-col xl:grid xl:grid-cols-[minmax(0,1fr)_300px] xl:items-start xl:gap-8">
                    <div className="mx-auto flex w-full min-w-0 max-w-3xl flex-1 flex-col self-stretch">
                        {(health === 'unreachable' || health === 'no_models') && (
                            <ErrorCard
                                className="mb-5"
                                code={health}
                                message=""
                                host={models.data?.host}
                                onRetry={refreshModels}
                            />
                        )}

                        <div ref={listRef} role="log" aria-label="Conversation" className="flex-1 space-y-5 md:space-y-6">
                            {empty ? (
                                <EmptyChat
                                    suggestions={suggestions}
                                    compact={!isDesktop}
                                    onAsk={q => ask(q)}
                                    hasData={hasData}
                                />
                            ) : (
                                chat.turns.map((turn, index) =>
                                    turn.role === 'user' ? (
                                        <UserMessage key={turn.id} turn={turn} />
                                    ) : (
                                        <AssistantMessage
                                            key={turn.id}
                                            turn={turn}
                                            canRetry={index === chat.turns.length - 1}
                                            onRetry={retry}
                                            ollamaHost={models.data?.host}
                                            bannerCode={health === 'unreachable' || health === 'no_models' ? health : null}
                                        />
                                    ),
                                )
                            )}
                        </div>

                        <div
                            className={cn(
                                'sticky z-30 mt-5',
                                'bottom-[calc(var(--shell-tabbar-bottom)+var(--g-tabbar-h)+12px)] md:bottom-5',
                            )}
                            style={keyboardInset ? { bottom: keyboardInset + 8 } : undefined}
                        >
                            <AnimatePresence>
                                {away && !empty && (
                                    <motion.button
                                        type="button"
                                        initial={{ opacity: 0, y: 8 }}
                                        animate={{ opacity: 1, y: 0 }}
                                        exit={{ opacity: 0, y: 8 }}
                                        transition={{ duration: 0.18 }}
                                        onClick={() => jump('smooth')}
                                        aria-label={chat.busy ? 'Follow the answer' : 'Jump to the latest message'}
                                        className={cn(
                                            'glass-raised absolute -top-[52px] right-2 flex h-11 items-center justify-center gap-1.5 rounded-full text-[13px] font-medium text-glow-text focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70',
                                            chat.busy ? 'px-4' : 'w-11',
                                        )}
                                    >
                                        <ArrowDown className="h-4 w-4" aria-hidden="true" />
                                        {chat.busy && <span aria-hidden="true">Follow</span>}
                                    </motion.button>
                                )}
                            </AnimatePresence>
                            <Composer
                                ref={composerRef}
                                value={draft}
                                onChange={setDraft}
                                onSend={() => ask(draft)}
                                onStop={chat.stop}
                                busy={chat.busy}
                            />
                            <p className="mt-2 hidden text-center text-[12px] text-glow-faint md:block">
                                Enter to send · Shift + Enter for a new line{chat.busy ? ' · Esc to stop' : ''} · Not medical advice
                            </p>
                        </div>
                    </div>

                    <aside className="hidden space-y-4 xl:sticky xl:top-8 xl:block" aria-label="About the advisor">
                        <GlassCard className="p-5">
                            <p className="eyebrow">Model</p>
                            <p className="mt-2 truncate font-mono text-[15px] text-white">{modelName ?? '—'}</p>
                            <p className="mt-1 text-[13px] leading-relaxed text-glow-muted">
                                Local, through Ollama. Your questions and data stay on this computer.
                            </p>
                            <button
                                type="button"
                                onClick={openModels}
                                className="mt-3 inline-flex min-h-[40px] items-center rounded-full border border-white/[0.12] bg-white/[0.04] px-3.5 text-[13px] font-medium text-glow-text hover:bg-white/[0.08] focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70"
                            >
                                Change model
                            </button>
                        </GlassCard>
                        {!empty && hasData !== false && (
                            <GlassCard className="p-5">
                                <p className="eyebrow mb-3">Try asking</p>
                                <div className="space-y-2">
                                    {suggestions.slice(0, 4).map(s => (
                                        <SuggestionButton
                                            key={s.text}
                                            suggestion={s}
                                            onAsk={q => ask(q)}
                                            className="min-h-[48px] text-[14px] [&>span:first-child]:h-8 [&>span:first-child]:w-8"
                                        />
                                    ))}
                                </div>
                            </GlassCard>
                        )}
                        {empty ? (
                            <GlassCard className="p-5">
                                <p className="eyebrow mb-2.5">What it can look at</p>
                                <ul className="space-y-1.5 text-[13px] text-glow-text">
                                    {CAPABILITIES.map(c => (
                                        <li key={c} className="flex gap-2">
                                            <span className="mt-[7px] h-1 w-1 shrink-0 rounded-full bg-glow-accent" aria-hidden="true" />
                                            {c}
                                        </li>
                                    ))}
                                </ul>
                                {range && <DataRange range={range} />}
                            </GlassCard>
                        ) : (
                            range && <DataRange range={range} className="mt-0 border-0 px-1 pt-0" />
                        )}
                    </aside>
                </div>
            </div>

            <div className="sr-only" aria-live="polite" aria-atomic="true">
                {announcement}
            </div>

            <ModelSheet open={modelOpen} onOpenChange={setModelOpen} models={models} busy={chat.busy} />
            <MetricDrilldownSheet
                metricId={drill.id}
                day={drill.day ?? undefined}
                open={drill.open}
                onOpenChange={open => setDrill(d => ({ ...d, open }))}
            />
        </AdvisorUiContext.Provider>
    );
}
