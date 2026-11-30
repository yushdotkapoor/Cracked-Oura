/**
 * The advisor's answers: Markdown (GFM tables, lists) styled for Night glow. No raw HTML.
 * Numbers with their units are set in a brighter, tabular weight so they stand out, and a
 * soft caret follows the text while it streams.
 */
import { memo, type ComponentPropsWithoutRef } from 'react';
import ReactMarkdown, { type Components } from 'react-markdown';
import remarkGfm from 'remark-gfm';
import { navigate } from '@/lib/router';
import { cn } from '@/lib/utils';
import { balanceStreamingMarkdown, remarkCaret, remarkNumbers } from './markdown-plugins';

const PLUGINS = [remarkGfm, remarkNumbers];
const STREAMING_PLUGINS = [remarkGfm, remarkNumbers, remarkCaret];

// --- Components ---------------------------------------------------------------------------

function MdLink({ href, children, ...rest }: ComponentPropsWithoutRef<'a'>) {
    const internal = typeof href === 'string' && href.startsWith('#/');
    return (
        <a
            {...rest}
            href={href}
            className="font-medium text-[#b9b0ff] underline decoration-[#b9b0ff]/40 underline-offset-[3px] hover:decoration-[#b9b0ff]"
            {...(internal
                ? {
                    onClick: event => {
                        event.preventDefault();
                        navigate(href.slice(1));
                    },
                }
                : { target: '_blank', rel: 'noopener noreferrer' })}
        >
            {children}
        </a>
    );
}

const COMPONENTS: Components = {
    p: ({ children }) => <p className="my-3 first:mt-0 last:mb-0">{children}</p>,
    strong: ({ children }) => <strong className="font-semibold text-white">{children}</strong>,
    em: ({ children }) => <em className="text-glow-text">{children}</em>,
    h1: ({ children }) => <h3 className="mb-2 mt-5 text-[17px] font-semibold tracking-[-0.01em] text-white first:mt-0">{children}</h3>,
    h2: ({ children }) => <h3 className="mb-2 mt-5 text-[16px] font-semibold tracking-[-0.01em] text-white first:mt-0">{children}</h3>,
    h3: ({ children }) => <h4 className="mb-1.5 mt-4 text-[15px] font-semibold text-white first:mt-0">{children}</h4>,
    h4: ({ children }) => <h4 className="mb-1.5 mt-4 text-[15px] font-semibold text-glow-text first:mt-0">{children}</h4>,
    ul: ({ children }) => <ul className="my-3 list-disc space-y-1.5 pl-5 marker:text-glow-accent first:mt-0 last:mb-0">{children}</ul>,
    ol: ({ children }) => <ol className="my-3 list-decimal space-y-1.5 pl-5 marker:text-glow-muted first:mt-0 last:mb-0">{children}</ol>,
    li: ({ children }) => <li className="pl-1">{children}</li>,
    blockquote: ({ children }) => (
        <blockquote className="my-3 border-l-2 border-glow-accent/50 pl-3 text-glow-muted">{children}</blockquote>
    ),
    hr: () => <hr className="my-4 border-white/[0.08]" />,
    a: MdLink,
    // External images can't load (CSP) and aren't wanted: show the alt text.
    img: ({ alt }) => <span className="text-glow-muted">{alt ? `[${alt}]` : ''}</span>,
    pre: ({ children }) => (
        <pre className="my-3 overflow-x-auto rounded-xl border border-white/[0.06] bg-black/30 p-3 text-[13px] leading-relaxed">{children}</pre>
    ),
    code: ({ className, children }) => (
        <code className={cn('rounded-md bg-white/[0.08] px-1.5 py-0.5 font-mono text-[0.88em] text-glow-text [pre_&]:bg-transparent [pre_&]:p-0', className)}>
            {children}
        </code>
    ),
    table: ({ children }) => (
        <div className="my-3 overflow-x-auto rounded-2xl border border-white/[0.08] bg-white/[0.02] first:mt-0 last:mb-0">
            <table className="w-full border-collapse text-[14px] tabular-nums">{children}</table>
        </div>
    ),
    thead: ({ children }) => <thead className="bg-white/[0.04]">{children}</thead>,
    th: ({ children, style }) => (
        <th style={style} className="whitespace-nowrap px-3 py-2 text-left text-[12px] font-semibold uppercase tracking-[0.04em] text-glow-muted">
            {children}
        </th>
    ),
    td: ({ children, style }) => <td style={style} className="border-t border-white/[0.06] px-3 py-2 align-top">{children}</td>,
};

export interface MarkdownProps {
    text: string;
    streaming?: boolean;
    className?: string;
}

/** Rendered answer text. Memoised: finished answers don't re-parse while another one streams. */
export const Markdown = memo(function Markdown({ text, streaming = false, className }: MarkdownProps) {
    return (
        <div className={cn('advisor-md min-w-0 break-words text-[15px] leading-[1.65] text-glow-text md:text-base', className)}>
            <ReactMarkdown
                remarkPlugins={(streaming ? STREAMING_PLUGINS : PLUGINS) as never}
                components={COMPONENTS}
            >
                {streaming ? balanceStreamingMarkdown(text) : text}
            </ReactMarkdown>
        </div>
    );
});
