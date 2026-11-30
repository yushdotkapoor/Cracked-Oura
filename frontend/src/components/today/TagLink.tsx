/** A logged tag as a chip that opens the before/after comparison for it (#/compare?mode=tag&tag=…). */
import { Tag } from 'lucide-react';
import { clockFromLocal } from '@/components/drilldown/format';
import type { TagRef } from '@/lib/data-api';
import { Link } from '@/lib/router';

export function TagLink({ tag }: { tag: TagRef }) {
    const time = clockFromLocal(tag.start_time);
    const content = (
        <>
            <Tag className="h-3.5 w-3.5 text-glow-warn" aria-hidden="true" />
            <span className="truncate">{tag.label}</span>
            {time !== '–' && <span className="text-glow-faint">{time}</span>}
        </>
    );
    const cls =
        'inline-flex h-9 max-w-full items-center gap-1.5 rounded-full border border-white/[0.08] bg-white/[0.05] px-3 text-[13px] font-medium text-glow-text';
    if (!tag.code) return <span className={cls}>{content}</span>;
    return (
        <Link
            to={`/compare?mode=tag&tag=${encodeURIComponent(tag.code)}`}
            className={`${cls} relative transition-colors before:absolute before:inset-x-0 before:-inset-y-1 before:content-[''] hover:bg-white/[0.09] focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70`}
            aria-label={`${tag.label}${time !== '–' ? ` at ${time}` : ''}. Compare days with and without it`}
        >
            {content}
        </Link>
    );
}
