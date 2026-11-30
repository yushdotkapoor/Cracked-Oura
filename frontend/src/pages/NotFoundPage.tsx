import { Compass } from 'lucide-react';
import { EmptyState, GlassCard } from '@/components/glow';
import { Button } from '@/components/ui/button';
import { Link } from '@/lib/router';

/** Unknown `#/…` path. */
export function NotFoundPage() {
    return (
        <GlassCard className="mt-4">
            <EmptyState
                icon={<Compass />}
                title="Page not found"
                body="That link doesn't lead anywhere in Cracked Oura."
                className="py-16"
                action={
                    <Button asChild className="h-11 rounded-full px-5">
                        <Link to="/today">Go to Today</Link>
                    </Button>
                }
            />
        </GlassCard>
    );
}
