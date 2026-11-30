import { useEffect, useRef } from 'react';
import { createPortal } from 'react-dom';
import { AnimatePresence, motion, useReducedMotion } from 'motion/react';
import type { Layout } from 'react-grid-layout/legacy';
import { Check, Pencil, Plus } from 'lucide-react';
import { useDashboard } from '@/contexts/DashboardContext';
import { DashboardGrid } from '@/components/dashboard/DashboardGrid';
import { WidgetEditorPanel } from '@/components/dashboard/WidgetEditorPanel';
import { DashboardSwitcher } from '@/components/layout/DashboardSwitcher';
import { DateNav, PageHeader, SyncStatusPill, parseDay, shiftDay, toDay, todayDay } from '@/components/glow';
import { Button } from '@/components/ui/button';
import { useIsDesktop } from '@/hooks/useMediaQuery';
import { useHorizontalSwipe } from '@/hooks/useHorizontalSwipe';
import { cn } from '@/lib/utils';

/**
 * `#/trends` — the customizable widget dashboards (formerly the whole app).
 * Layout editing stays desktop-only; on phones the widgets stack and a horizontal swipe changes the day.
 */
export function TrendsPage() {
    const {
        dashboards,
        activeDashboardId,
        setActiveDashboardId,
        addDashboard,
        deleteDashboard,
        renameDashboard,
        widgets,
        layout,
        updateActiveDashboard,
        isEditing,
        setIsEditing,
        activePanel,
        setActivePanel,
        startEditingWidget,
        editingWidget,
        updateEditingWidget,
        saveEditingWidget,
        cancelEditingWidget,
        deleteWidget,
        selectedDate,
        setSelectedDate,
        data,
    } = useDashboard();

    const isDesktop = useIsDesktop();
    const reduceMotion = useReducedMotion();
    const today = todayDay();
    const day = toDay(selectedDate);

    // Editing a 12-column grid isn't practical on a phone: leave edit mode below md.
    // `editing` also hides it for the render before the effect runs.
    const editing = isEditing && isDesktop;
    useEffect(() => {
        if (!isDesktop && isEditing) setIsEditing(false);
    }, [isDesktop, isEditing, setIsEditing]);

    const editorOpen = activePanel === 'editor';

    const setDay = (next: string) => {
        const date = parseDay(next > today ? today : next);
        if (date) setSelectedDate(date);
    };

    const swipe = useHorizontalSwipe({
        enabled: !isDesktop && !editorOpen,
        onSwipeLeft: () => {
            if (day < today) setDay(shiftDay(day, 1));
        },
        onSwipeRight: () => setDay(shiftDay(day, -1)),
    });

    const handleLayoutChange = (newLayout: Layout) => {
        updateActiveDashboard({ layout: [...newLayout] });
    };

    const toggleEditing = () => {
        if (editing && editorOpen) setActivePanel('none');
        setIsEditing(!editing);
    };

    const editorRef = useRef<HTMLDivElement>(null);
    useEffect(() => {
        if (editorOpen) editorRef.current?.focus({ preventScroll: true });
    }, [editorOpen]);

    return (
        <div {...swipe} className={cn(editorOpen && 'md:pr-[424px]')}>
            <PageHeader
                title="Trends"
                subtitle={
                    <DashboardSwitcher
                        dashboards={dashboards}
                        activeId={activeDashboardId}
                        onSelect={id => setActiveDashboardId(id)}
                        onAdd={addDashboard}
                        onRename={renameDashboard}
                        onDelete={deleteDashboard}
                    />
                }
                right={
                    <>
                        <DateNav day={day} max={today} onChange={setDay} />
                        {isDesktop ? (
                            <>
                                {editing && (
                                    <Button variant="secondary" className="h-11 rounded-full px-4" onClick={() => startEditingWidget()}>
                                        <Plus /> Add widget
                                    </Button>
                                )}
                                <Button
                                    variant={editing ? 'default' : 'outline'}
                                    className="h-11 rounded-full px-4"
                                    onClick={toggleEditing}
                                    aria-pressed={editing}
                                >
                                    {editing ? <Check /> : <Pencil />}
                                    {editing ? 'Done' : 'Edit layout'}
                                </Button>
                            </>
                        ) : (
                            <SyncStatusPill />
                        )}
                    </>
                }
            />

            <DashboardGrid
                widgets={widgets}
                layout={layout}
                isEditing={editing}
                onLayoutChange={handleLayoutChange}
                onEditWidget={startEditingWidget}
                onDeleteWidget={deleteWidget}
                onWidgetChange={updateEditingWidget}
                data={data}
                selectedDate={selectedDate}
            />

            {/* Widget editor: a floating glass column beside the grid (non-modal, so edits preview live). */}
            {createPortal(
                <AnimatePresence>
                    {editorOpen && (
                        <motion.div
                            key="editor"
                            ref={editorRef}
                            tabIndex={-1}
                            role="region"
                            aria-label="Widget editor"
                            initial={reduceMotion ? { opacity: 0 } : { opacity: 0, x: 40 }}
                            animate={reduceMotion ? { opacity: 1 } : { opacity: 1, x: 0 }}
                            exit={reduceMotion ? { opacity: 0 } : { opacity: 0, x: 40 }}
                            transition={{ duration: 0.3, ease: [0.22, 1, 0.36, 1] }}
                            onKeyDown={event => {
                                if (event.key === 'Escape' && !event.defaultPrevented) cancelEditingWidget();
                            }}
                            className="glass-raised fixed inset-0 z-40 flex flex-col overflow-hidden pb-safe pt-safe outline-none md:inset-auto md:bottom-3 md:right-3 md:top-3 md:w-[400px] md:rounded-[24px] md:pb-0 md:pt-0"
                        >
                            <WidgetEditorPanel
                                key={editingWidget?.id ?? 'new'}
                                onClose={cancelEditingWidget}
                                onSave={saveEditingWidget}
                                onChange={updateEditingWidget}
                                widget={editingWidget}
                            />
                        </motion.div>
                    )}
                </AnimatePresence>,
                document.body,
            )}
        </div>
    );
}
