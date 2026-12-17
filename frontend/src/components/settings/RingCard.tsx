import { useCallback, useEffect, useRef, useState, type ReactNode, type Ref } from 'react';
import { AlertCircle, AlertTriangle, CircleDot, Info, RefreshCw } from 'lucide-react';
import { ErrorBoundary } from '@/components/ErrorBoundary';
import { GlassCard, Skeleton } from '@/components/glow';
import { Button } from '@/components/ui/button';
import {
    DEVICES_UNREADABLE,
    loadRingCardState,
    type RingCardModel,
    type RingCardState,
    type RingFact,
    type RingNotice,
    type RingNoticeTone,
    type RingView,
} from '@/lib/ring-api';
import { cn } from '@/lib/utils';

const NOTICE_STYLE: Record<RingNoticeTone, { icon: typeof Info; box: string; iconColor: string; label: string }> = {
    problem: { icon: AlertCircle, box: 'border-glow-bad/30 bg-glow-bad/[0.08]', iconColor: 'text-glow-bad', label: 'Problem' },
    warning: { icon: AlertTriangle, box: 'border-glow-warn/30 bg-glow-warn/[0.07]', iconColor: 'text-glow-warn', label: 'Warning' },
    info: { icon: Info, box: 'border-white/[0.08] bg-white/[0.04]', iconColor: 'text-glow-muted', label: 'Note' },
};

const STATE_DOT: Record<RingView['state'], string> = {
    authorised: 'text-glow-warn',
    registered: 'text-glow-good',
    ended: 'text-glow-muted',
};

/** One of the card's own lines, with `commands` in backticks drawn as code. Never given server text. */
function NoticeText({ text }: { text: string }) {
    return (
        <>
            {text.split('`').map((part, i) => (i % 2 === 1
                ? <code key={i} className="break-all rounded bg-white/[0.08] px-1 py-0.5 font-mono text-[12px]">{part}</code>
                : <span key={i}>{part}</span>))}
        </>
    );
}

/**
 * A group of lines. It is announced when it appears (the card fills in after the page has loaded):
 * at once when a line is a problem, otherwise when the reader is idle.
 */
function Notices({ notices }: { notices: RingNotice[] }) {
    if (notices.length === 0) return null;
    const urgent = notices.some(notice => notice.tone === 'problem');
    return (
        <div role={urgent ? 'alert' : 'status'}>
            <ul className="space-y-2">
                {notices.map(notice => {
                    const style = NOTICE_STYLE[notice.tone];
                    const Icon = style.icon;
                    return (
                        <li
                            key={notice.id}
                            data-notice={notice.id}
                            className={cn('flex items-start gap-2.5 rounded-xl border px-3 py-2.5 text-[13px] leading-relaxed text-glow-text', style.box)}
                        >
                            <Icon className={cn('mt-0.5 h-4 w-4 shrink-0', style.iconColor)} aria-hidden="true" />
                            <p className="min-w-0 break-words">
                                <span className="sr-only">{style.label}: </span>
                                {notice.verbatim ? notice.text : <NoticeText text={notice.text} />}
                            </p>
                        </li>
                    );
                })}
            </ul>
        </div>
    );
}

function Facts({ facts }: { facts: RingFact[] }) {
    return (
        <dl className="grid gap-x-6 gap-y-3 sm:grid-cols-2 xl:grid-cols-3">
            {facts.map(fact => (
                <div key={fact.id} data-fact={fact.id} className="min-w-0">
                    <dt className="text-[12px] text-glow-muted">{fact.label}</dt>
                    <dd className="break-words text-sm font-medium text-glow-text">{fact.value}</dd>
                    {fact.detail && <dd className="break-words text-[12px] text-glow-faint">{fact.detail}</dd>}
                </div>
            ))}
        </dl>
    );
}

function Ring({ ring }: { ring: RingView }) {
    return (
        <div className="space-y-4" data-ring={ring.serial}>
            <div className="flex flex-wrap items-center gap-x-3 gap-y-1">
                <p className="font-mono text-[15px] font-semibold text-glow-text">{ring.serial}</p>
                <p className="flex items-center gap-1.5 text-[13px] text-glow-muted">
                    <CircleDot className={cn('h-3.5 w-3.5', STATE_DOT[ring.state])} aria-hidden="true" />
                    {ring.stateLabel}
                </p>
            </div>
            <Notices notices={ring.notices} />
            <Facts facts={ring.facts} />
        </div>
    );
}

function Quiet({ title, children }: { title: string; children?: ReactNode }) {
    return (
        <div>
            <p className="text-sm font-medium text-glow-text">{title}</p>
            {children && <p className="mt-1 text-[13px] leading-relaxed text-glow-muted">{children}</p>}
        </div>
    );
}

/** The end of the phone's sync log. The phone wrote it, so it is drawn as plain text and nothing else. */
function LastLines({ syncLog }: { syncLog: RingCardModel['syncLog'] }) {
    if (!syncLog || syncLog.tail.length === 0) return null;
    return (
        <details>
            <summary className="cursor-pointer text-[13px] text-glow-muted">Last lines</summary>
            <pre className="mt-2 whitespace-pre-wrap break-words font-mono text-[12px] text-glow-muted">{syncLog.tail.join('\n')}</pre>
        </details>
    );
}

function Body({ state, onRetry }: { state: RingCardState; onRetry?: () => void }) {
    if (state.phase === 'loading') {
        return (
            <div role="status" aria-label="Loading ring status">
                <Skeleton className="h-16" />
            </div>
        );
    }
    if (state.phase === 'absent') {
        return <Quiet title="No ring connected">This server does not accept ring uploads yet.</Quiet>;
    }
    if (state.phase === 'error') {
        return (
            <div className="flex flex-wrap items-center justify-between gap-3">
                <div role="alert">
                    <Quiet title="Ring status is not available">{state.message}</Quiet>
                </div>
                {onRetry && (
                    <Button type="button" variant="outline" size="sm" onClick={onRetry}>
                        <RefreshCw />
                        Try again
                    </Button>
                )}
            </div>
        );
    }

    const { model } = state;
    const syncLogFacts = model.syncLog ? [model.syncLog.fact] : [];
    if (model.rings.length === 0) {
        // Only the device list's problem: before the first ring, while phones are added, is when it matters most.
        const facts = [...(model.devices?.value === DEVICES_UNREADABLE ? [model.devices] : []), ...syncLogFacts];
        return (
            <>
                <Quiet title="No ring connected">
                    No ring is allowed to upload to this server yet. Readings come from Oura exports only.
                </Quiet>
                <Notices notices={model.serverNotices} />
                {facts.length > 0 && <Facts facts={facts} />}
                <LastLines syncLog={model.syncLog} />
            </>
        );
    }
    const serverFacts = [model.backupFact, ...(model.devices ? [model.devices] : []), ...syncLogFacts];
    return (
        <>
            {model.scratch && (
                <p className="text-[13px] text-glow-warn" data-notice="scratch">
                    This is a scratch instance. Nothing here is real data.
                </p>
            )}
            {model.rings.map((ring, i) => (
                <div key={ring.serial} className={cn(i > 0 && 'border-t border-white/[0.06] pt-4')}>
                    <Ring ring={ring} />
                </div>
            ))}
            <div className="space-y-4 border-t border-white/[0.06] pt-4">
                <Notices notices={[...model.backupNotices, ...model.serverNotices]} />
                <Facts facts={serverFacts} />
                <LastLines syncLog={model.syncLog} />
            </div>
        </>
    );
}

interface RingCardViewProps {
    state: RingCardState;
    onRetry?: () => void;
    /** The card's own element, which can take keyboard focus from a script (not from the Tab key). */
    cardRef?: Ref<HTMLElement>;
}

/** The card for a given state. No fetching; RingCard supplies the state. */
export function RingCardView({ state, onRetry, cardRef }: RingCardViewProps) {
    return (
        <GlassCard ref={cardRef} tabIndex={-1} as="section" aria-label="Ring" className="space-y-4 p-5 sm:p-6">
            <h3 className="eyebrow">Ring</h3>
            <Body state={state} onRetry={onRetry} />
        </GlassCard>
    );
}

type LoadRingCardState = typeof loadRingCardState;

function RingCardLoader({ load }: { load: LoadRingCardState }) {
    const [state, setState] = useState<RingCardState>({ phase: 'loading' });
    const [attempt, setAttempt] = useState(0);
    const cardRef = useRef<HTMLElement>(null);

    useEffect(() => {
        const controller = new AbortController();
        void load(controller.signal).then(next => {
            if (next && !controller.signal.aborted) setState(next);
        });
        return () => controller.abort();
    }, [attempt, load]);

    const retry = useCallback(() => {
        // "Try again" leaves the page with the error. Keyboard focus moves to the card, where the
        // answer appears, rather than being dropped to the top of the page.
        cardRef.current?.focus();
        setState({ phase: 'loading' });
        setAttempt(n => n + 1);
    }, []);

    return <RingCardView state={state} onRetry={retry} cardRef={cardRef} />;
}

/**
 * Settings card for the ring that uploads to this server: last upload, newest data, battery,
 * decode state, key copies and backup age. A failure here never takes the Settings page down.
 * `load` is the status call; it is a prop only so that a test can stand in for the server.
 */
export function RingCard({ load = loadRingCardState }: { load?: LoadRingCardState }) {
    return (
        <ErrorBoundary fallback={<RingCardView state={{ phase: 'error', message: 'The ring status could not be shown.' }} />}>
            <RingCardLoader load={load} />
        </ErrorBoundary>
    );
}
