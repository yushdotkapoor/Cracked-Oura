import { format } from 'date-fns';
import RGL, { WidthProvider, type Layout, type LayoutItem } from 'react-grid-layout/legacy';
import 'react-grid-layout/css/styles.css';
import 'react-resizable/css/styles.css';
import { WidgetCard } from './WidgetCard';
import { WidgetRegistry } from '../WidgetRegistry';
import type { WidgetInstance } from '@/types';
import { cn, isIntradayKey } from '@/lib/utils';
import { useIsDesktop } from '@/hooks/useMediaQuery';

import { DateRangeSelector } from './DateRangeSelector';

import { ErrorBoundary } from '../ErrorBoundary';
import { EmptyState, GlassCard } from '@/components/glow';
import { LayoutDashboard } from 'lucide-react';

const GridLayout = WidthProvider(RGL);

const ROW_HEIGHT = 60;
const MARGIN = 16;
// Phone stack: keep charts tall enough to read, and cap very tall widgets so a single
// card (often with its own inner scroller) never swallows the whole screen.
const MOBILE_MIN_HEIGHT_COMPACT = 160; // score / metric
const MOBILE_MIN_HEIGHT_CHART = 260;
const MOBILE_MAX_HEIGHT = 640;
// Padding inside the dashed edit frame (offset by a matching negative margin).
const EDIT_PADDING = 12;

interface DashboardGridProps {
    widgets: WidgetInstance[];
    layout: LayoutItem[];
    isEditing: boolean;
    onLayoutChange: (layout: Layout) => void;
    onEditWidget?: (widget: WidgetInstance) => void;
    onWidgetChange?: (widget: WidgetInstance) => void;
    onDeleteWidget?: (widgetId: string) => void;

    data?: unknown;
    selectedDate: Date;
}

/** Height a widget gets in the single-column phone layout, derived from its grid rows. */
function mobileHeight(widget: WidgetInstance, item: LayoutItem): number {
    const rows = Math.max(1, item.h || 1);
    const gridHeight = rows * ROW_HEIGHT + (rows - 1) * MARGIN;
    const compact = widget.type === 'score' || widget.type === 'metric';
    const min = compact ? MOBILE_MIN_HEIGHT_COMPACT : MOBILE_MIN_HEIGHT_CHART;
    return Math.min(Math.max(gridHeight, min), MOBILE_MAX_HEIGHT);
}

/** Reading order of the desktop grid: top to bottom, then left to right. */
function byPosition(a: LayoutItem, b: LayoutItem): number {
    // New widgets are added at y: Infinity (persisted as null) until the grid compacts them.
    const ay = Number.isFinite(a.y) ? a.y : Number.MAX_SAFE_INTEGER;
    const by = Number.isFinite(b.y) ? b.y : Number.MAX_SAFE_INTEGER;
    return ay - by || (a.x || 0) - (b.x || 0);
}

export function DashboardGrid({
    widgets,
    layout,
    isEditing,
    onLayoutChange,
    onEditWidget,
    onWidgetChange,
    onDeleteWidget,
    data,
    selectedDate
}: DashboardGridProps) {
    const isDesktop = useIsDesktop();

    const renderCard = (widget: WidgetInstance, editing: boolean) => {
        // This ensures the button is always visible for charts that support it, INCLUDING intraday ones (so user can pick "Selected Day")
        const supportsDateRange = widget.type === 'trend' || widget.type === 'bar';
        const showDateSelector = (!!widget.config.dateRange || supportsDateRange) && widget.type !== 'table';

        return (
            <WidgetCard
                title={widget.title}
                subtitle={undefined}
                isEditing={editing}
                onEdit={() => onEditWidget?.(widget)}
                onDelete={() => onDeleteWidget?.(widget.id)}
                className="h-full"
                headerContent={showDateSelector && (
                    <DateRangeSelector
                        widget={widget}
                        onUpdate={(updates) => onWidgetChange?.({ ...widget, ...updates })}
                        selectedDate={selectedDate}
                        isLocked={isIntradayKey(widget.config.dataKey || widget.config.dataKeys?.[0] || '')}
                    />
                )}
            >
                <div className="h-full pt-2">
                    <ErrorBoundary>
                        <WidgetRegistry widget={widget} data={data} date={format(selectedDate, 'yyyy-MM-dd')} />
                    </ErrorBoundary>
                </div>
            </WidgetCard>
        );
    };

    if (!isDesktop) {
        // Phones: one column in the desktop grid's reading order. Layout editing is desktop-only.
        const items = widgets
            .map(widget => ({ widget, item: layout.find(l => l.i === widget.id) }))
            .filter((entry): entry is { widget: WidgetInstance; item: LayoutItem } => !!entry.item)
            .sort((a, b) => byPosition(a.item, b.item));

        if (items.length === 0) {
            return (
                <GlassCard>
                    <EmptyState
                        icon={<LayoutDashboard />}
                        tone="hrv"
                        title="No widgets yet"
                        body={'Add and arrange widgets from a larger screen with "Edit layout".'}
                    />
                </GlassCard>
            );
        }

        return (
            <div className="flex w-full flex-col gap-3">
                {items.map(({ widget, item }) => (
                    <div
                        key={widget.id}
                        className="relative group"
                        style={{ height: mobileHeight(widget, item) }}
                    >
                        {renderCard(widget, false)}
                    </div>
                ))}
            </div>
        );
    }

    if (!isEditing && widgets.length === 0) {
        return (
            <GlassCard>
                <EmptyState
                    icon={<LayoutDashboard />}
                    tone="hrv"
                    title="This dashboard is empty"
                    body={'Choose "Edit layout", then "Add widget" to put charts and scores here.'}
                />
            </GlassCard>
        );
    }

    // Edit mode draws a dashed frame around the grid; the negative margin keeps the
    // cards exactly where they sit outside edit mode.
    return (
        <div
            className={cn(
                "w-full",
                isEditing && "-m-3 w-[calc(100%+1.5rem)] min-h-[240px] rounded-[26px] border border-dashed border-glow-accent/35 bg-glow-accent/[0.03]"
            )}
        >
            {isEditing ? (
                <GridLayout
                    className="layout"
                    layout={layout}
                    cols={12}
                    rowHeight={ROW_HEIGHT}
                    isDraggable={isEditing}
                    isResizable={isEditing}
                    onLayoutChange={onLayoutChange}
                    margin={[MARGIN, MARGIN]}
                    containerPadding={[EDIT_PADDING, EDIT_PADDING]}
                    draggableHandle=".drag-handle"
                    // Render the grid only once its real width is known (no first-frame jump).
                    measureBeforeMount
                >
                    {widgets.map((widget) => {
                        const layoutItem = layout.find(l => l.i === widget.id);
                        if (!layoutItem) return null;

                        return (
                            <div key={widget.id} className="relative group">
                                {renderCard(widget, isEditing)}
                            </div>
                        );
                    })}
                </GridLayout >
            ) : (
                <div
                    className="grid grid-cols-12 gap-4"
                    style={{
                        gridAutoRows: `${ROW_HEIGHT}px`
                    }}
                >
                    {widgets.map((widget) => {
                        const layoutItem = layout.find(l => l.i === widget.id);
                        if (!layoutItem) return null;

                        return (
                            <div
                                key={widget.id}
                                className="relative group"
                                style={{
                                    gridColumn: `${(layoutItem.x || 0) + 1} / span ${layoutItem.w || 1}`,
                                    gridRow: `${(layoutItem.y || 0) + 1} / span ${layoutItem.h || 1}`
                                }}
                            >
                                {renderCard(widget, isEditing)}
                            </div>
                        );
                    })}
                </div >
            )
            }
        </div >
    );
}
