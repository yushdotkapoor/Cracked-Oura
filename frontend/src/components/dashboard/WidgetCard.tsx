import { GripHorizontal, Settings2, Trash2 } from "lucide-react";
import { cn } from "@/lib/utils";

interface WidgetCardProps {
    title: string;
    subtitle?: string;
    children: React.ReactNode;
    isEditing?: boolean;
    onEdit?: () => void;
    onDelete?: () => void;
    className?: string;
    headerContent?: React.ReactNode;
}

const ICON_BUTTON =
    "flex h-8 w-8 items-center justify-center rounded-lg text-glow-muted transition-colors hover:bg-white/[0.08] hover:text-glow-text focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70";

/** Glass frame of a dashboard widget: title row (+ date range, edit controls) and the widget body. */
export function WidgetCard({
    title,
    subtitle,
    children,
    isEditing = false,
    onEdit,
    onDelete,
    className,
    headerContent
}: WidgetCardProps) {
    return (
        <div
            className={cn(
                "glass flex h-full flex-col",
                isEditing && "border-white/[0.14]",
                className
            )}
        >
            {isEditing && (
                <div
                    className="drag-handle absolute left-1/2 top-0 z-[100] flex h-5 w-14 -translate-x-1/2 cursor-move items-center justify-center rounded-b-xl border-x border-b border-white/10 bg-white/[0.08] text-glow-muted opacity-70 shadow-sm transition-opacity hover:bg-white/[0.14] hover:text-glow-text group-hover:opacity-100"
                    title="Drag to move"
                >
                    <GripHorizontal className="h-4 w-4" />
                </div>
            )}
            <div className="relative z-[50] flex items-center justify-between gap-2 px-4 pb-1.5 pt-3.5">
                <div className="flex min-w-0 flex-col">
                    <h3 className="truncate text-[13px] font-semibold tracking-[-0.005em] text-glow-text/90">{title}</h3>
                    {subtitle && <p className="truncate text-[11px] text-glow-muted">{subtitle}</p>}
                </div>
                <div className="relative z-[60] flex shrink-0 items-center gap-1.5">
                    {headerContent}

                    {isEditing && (
                        <div className="flex items-center gap-0.5">
                            <button
                                type="button"
                                className={ICON_BUTTON}
                                onClick={(e) => {
                                    e.stopPropagation();
                                    onEdit?.();
                                }}
                                aria-label={`Edit widget ${title}`}
                                title="Edit widget"
                            >
                                <Settings2 className="h-4 w-4" />
                            </button>
                            <button
                                type="button"
                                className={cn(ICON_BUTTON, "hover:bg-glow-bad/15 hover:text-[#fca5a5]")}
                                onClick={(e) => {
                                    e.stopPropagation();
                                    onDelete?.();
                                }}
                                aria-label={`Delete widget ${title}`}
                                title="Delete widget"
                            >
                                <Trash2 className="h-4 w-4" />
                            </button>
                        </div>
                    )}
                </div>
            </div>
            <div className="relative z-[1] min-h-0 flex-1 px-4 pb-4">
                {children}
            </div>
        </div>
    );
}
