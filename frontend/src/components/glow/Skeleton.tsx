import { cn } from '@/lib/utils';

/** Loading placeholder with a soft shimmer (static with reduced motion). Size it with `className`. */
export function Skeleton({ className }: { className?: string }) {
    return (
        <div aria-hidden="true" className={cn('relative overflow-hidden rounded-xl bg-white/[0.06]', className)}>
            <div className="absolute inset-0 -translate-x-full animate-shimmer bg-gradient-to-r from-transparent via-white/[0.07] to-transparent motion-reduce:hidden" />
        </div>
    );
}
