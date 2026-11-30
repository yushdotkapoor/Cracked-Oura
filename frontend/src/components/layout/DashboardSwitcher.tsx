import { useRef, useState, type FormEvent } from 'react';
import { Check, ChevronDown, LayoutDashboard, Pencil, Plus, Trash2 } from 'lucide-react';
import {
    DropdownMenu,
    DropdownMenuContent,
    DropdownMenuItem,
    DropdownMenuLabel,
    DropdownMenuSeparator,
    DropdownMenuTrigger,
} from '@/components/ui/dropdown-menu';
import { Input } from '@/components/ui/input';
import { cn } from '@/lib/utils';
import type { Dashboard } from '@/types';

interface DashboardSwitcherProps {
    dashboards: Dashboard[];
    activeId: string;
    onSelect: (id: string) => void;
    onAdd: () => void;
    onRename: (id: string, name: string) => void;
    onDelete: (id: string) => void;
    className?: string;
}

/** Picks, adds, renames and deletes the Trends dashboards (what the old sidebar list did). */
export function DashboardSwitcher({ dashboards, activeId, onSelect, onAdd, onRename, onDelete, className }: DashboardSwitcherProps) {
    const active = dashboards.find(d => d.id === activeId) ?? dashboards[0];
    const [renaming, setRenaming] = useState(false);
    const [draft, setDraft] = useState('');
    // Rename starts once the menu has closed, so the menu's focus return doesn't blur the field.
    const renameNext = useRef(false);

    const finishRename = (event?: FormEvent) => {
        event?.preventDefault();
        const name = draft.trim();
        if (active && name && name !== active.name) onRename(active.id, name);
        setRenaming(false);
    };

    if (renaming && active) {
        return (
            <form onSubmit={finishRename} className={cn('flex items-center', className)}>
                <Input
                    autoFocus
                    value={draft}
                    onChange={e => setDraft(e.target.value)}
                    onBlur={() => finishRename()}
                    onKeyDown={e => {
                        if (e.key === 'Escape') {
                            e.preventDefault();
                            setRenaming(false);
                        }
                    }}
                    aria-label="Dashboard name"
                    maxLength={60}
                    className="h-10 w-[min(16rem,70vw)]"
                />
            </form>
        );
    }

    return (
        <DropdownMenu>
            <DropdownMenuTrigger asChild>
                <button
                    type="button"
                    className={cn(
                        '-ml-2.5 inline-flex h-11 max-w-full items-center gap-2 rounded-full px-2.5 text-sm font-medium text-glow-muted outline-none transition-colors hover:bg-white/[0.05] hover:text-glow-text focus-visible:ring-2 focus-visible:ring-glow-accent/70 data-[state=open]:bg-white/[0.06] data-[state=open]:text-glow-text',
                        className,
                    )}
                    aria-label={`Dashboard: ${active?.name ?? 'none'}. Switch or manage dashboards`}
                >
                    <LayoutDashboard className="h-4 w-4 shrink-0 text-glow-hrv" aria-hidden="true" />
                    <span className="truncate">{active?.name ?? 'Dashboard'}</span>
                    <ChevronDown className="h-4 w-4 shrink-0 opacity-70" aria-hidden="true" />
                </button>
            </DropdownMenuTrigger>
            <DropdownMenuContent
                align="start"
                className="w-[min(18rem,calc(100vw-2rem))]"
                onCloseAutoFocus={event => {
                    if (!renameNext.current) return;
                    renameNext.current = false;
                    event.preventDefault();
                    setDraft(active?.name ?? '');
                    setRenaming(true);
                }}
            >
                <DropdownMenuLabel>Dashboards</DropdownMenuLabel>
                {dashboards.map(d => (
                    <DropdownMenuItem key={d.id} onSelect={() => onSelect(d.id)} aria-current={d.id === active?.id ? 'true' : undefined}>
                        <Check className={cn('text-glow-accent', d.id === active?.id ? 'opacity-100' : 'opacity-0')} aria-hidden="true" />
                        <span className="truncate">{d.name}</span>
                    </DropdownMenuItem>
                ))}
                <DropdownMenuSeparator />
                <DropdownMenuItem onSelect={onAdd}>
                    <Plus aria-hidden="true" /> New dashboard
                </DropdownMenuItem>
                <DropdownMenuItem
                    onSelect={() => {
                        renameNext.current = true;
                    }}
                >
                    <Pencil aria-hidden="true" /> Rename dashboard
                </DropdownMenuItem>
                <DropdownMenuItem
                    disabled={dashboards.length <= 1}
                    onSelect={() => {
                        if (!active) return;
                        if (window.confirm(`Delete the dashboard “${active.name}” and its widgets?`)) onDelete(active.id);
                    }}
                    className="text-[#fca5a5] focus:text-[#fecaca]"
                >
                    <Trash2 aria-hidden="true" /> Delete dashboard
                </DropdownMenuItem>
            </DropdownMenuContent>
        </DropdownMenu>
    );
}
