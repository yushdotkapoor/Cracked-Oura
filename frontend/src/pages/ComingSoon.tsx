import type { ReactNode } from 'react';
import { ArrowRight } from 'lucide-react';
import { EmptyState, GlassCard, Reveal, type GlowTone } from '@/components/glow';
import { Button } from '@/components/ui/button';
import { Link } from '@/lib/router';

interface ComingSoonProps {
    icon: ReactNode;
    tone: GlowTone;
    title: string;
    body: ReactNode;
}

/** Placeholder body for pages that are built in the next phase. */
export function ComingSoon({ icon, tone, title, body }: ComingSoonProps) {
    return (
        <Reveal>
            <GlassCard glow={tone} className="overflow-hidden">
                <EmptyState
                    icon={icon}
                    tone={tone}
                    title={title}
                    body={body}
                    className="py-16 md:py-24"
                    action={
                        <Button asChild variant="secondary" className="h-11 rounded-full px-5">
                            <Link to="/trends">
                                Open Trends <ArrowRight />
                            </Link>
                        </Button>
                    }
                />
            </GlassCard>
        </Reveal>
    );
}
