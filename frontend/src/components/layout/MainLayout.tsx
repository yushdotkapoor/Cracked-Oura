import { useEffect, useRef, useState } from "react";
import { AppSidebar } from "./AppSidebar";
import { MobileNavDrawer } from "./MobileNavDrawer";
import { Button } from "@/components/ui/button";
import { Sparkles, Calendar as CalendarIcon, ChevronLeft, ChevronRight, Menu } from "lucide-react";
import { Calendar } from "@/components/ui/calendar";
import { Popover, PopoverContent, PopoverTrigger } from "@/components/ui/popover";
import { addDays, format } from "date-fns";
import { cn } from "@/lib/utils";
import type { Dashboard } from "@/types";
import { ModeToggle } from "@/components/mode-toggle";
import { useIsDesktop } from "@/hooks/useMediaQuery";
import { useHorizontalSwipe } from "@/hooks/useHorizontalSwipe";

interface MainLayoutProps {
    children: React.ReactNode;
    rightPanel?: React.ReactNode;
    /** Called on Escape while the right panel is shown as a full-screen overlay (phones). */
    onRightPanelClose?: () => void;
    onChatToggle?: () => void;
    isChatOpen?: boolean;
    selectedDate?: Date;
    onDateChange?: (date: Date | undefined) => void;
    onSettingsClick?: () => void;
    headerActions?: React.ReactNode;
    /** Phones only: swipe left/right on the main content to change the selected day. */
    enableDaySwipe?: boolean;

    // Dashboard Props
    dashboards: Dashboard[];
    activeDashboardId: string;
    onDashboardSelect: (id: string) => void;
    onDashboardAdd: () => void;
    onDashboardDelete: (id: string) => void;
    onDashboardRename: (id: string, newName: string) => void;

    // Navigation
    activeView?: 'dashboard' | 'chat-page';
    onChatPageSelect?: () => void;
}

export function MainLayout({
    children,
    rightPanel,
    onRightPanelClose,
    onChatToggle,
    isChatOpen,
    selectedDate = new Date(),
    onDateChange,
    onSettingsClick,
    headerActions,
    enableDaySwipe = false,
    dashboards,
    activeDashboardId,
    onDashboardSelect,
    onDashboardAdd,
    onDashboardDelete,
    onDashboardRename,
    activeView,
    onChatPageSelect
}: MainLayoutProps) {
    const activeDashboardName = dashboards.find(d => d.id === activeDashboardId)?.name || "Dashboard";
    const isDesktop = useIsDesktop();
    const [drawerOpen, setDrawerOpen] = useState(false);
    const menuButtonRef = useRef<HTMLButtonElement>(null);
    const [calendarOpen, setCalendarOpen] = useState(false);

    // Close the drawer if the window grows into the desktop layout while it is open.
    const [wasDesktop, setWasDesktop] = useState(isDesktop);
    if (wasDesktop !== isDesktop) {
        setWasDesktop(isDesktop);
        if (isDesktop) setDrawerOpen(false);
    }

    // Below md the right panel covers the whole screen; the content underneath is made inert.
    const hasPanel = Boolean(rightPanel);
    const panelIsOverlay = hasPanel && !isDesktop;
    const overlayRef = useRef<HTMLDivElement>(null);
    useEffect(() => {
        if (panelIsOverlay) overlayRef.current?.focus({ preventScroll: true });
    }, [panelIsOverlay]);

    const shiftDay = (delta: number) => {
        if (onDateChange && selectedDate) onDateChange(addDays(selectedDate, delta));
    };

    const swipeHandlers = useHorizontalSwipe({
        enabled: enableDaySwipe && !isDesktop && !hasPanel,
        onSwipeLeft: () => shiftDay(1),
        onSwipeRight: () => shiftDay(-1),
    });

    // Close the drawer after navigating somewhere from it.
    const closeDrawerAfter = <A extends unknown[]>(fn?: (...args: A) => void) => (...args: A) => {
        fn?.(...args);
        setDrawerOpen(false);
    };

    const sidebarProps = {
        dashboards,
        activeDashboardId,
        onDashboardDelete,
        onDashboardRename,
        activeView,
    };

    return (
        <div className="flex h-app w-full bg-background text-foreground overflow-hidden pl-safe pr-safe">
            {/* Left Sidebar (desktop) */}
            <AppSidebar
                className="hidden md:flex"
                {...sidebarProps}
                onSettingsClick={onSettingsClick}
                onDashboardSelect={onDashboardSelect}
                onDashboardAdd={onDashboardAdd}
                onChatPageSelect={onChatPageSelect}
            />

            {/* Navigation drawer (phones) */}
            {!isDesktop && (
                <MobileNavDrawer open={drawerOpen} onOpenChange={setDrawerOpen} returnFocusRef={menuButtonRef}>
                    <AppSidebar
                        variant="drawer"
                        {...sidebarProps}
                        onClose={() => setDrawerOpen(false)}
                        onSettingsClick={closeDrawerAfter(onSettingsClick)}
                        onDashboardSelect={closeDrawerAfter(onDashboardSelect)}
                        onDashboardAdd={closeDrawerAfter(onDashboardAdd)}
                        onChatPageSelect={closeDrawerAfter(onChatPageSelect)}
                    />
                </MobileNavDrawer>
            )}

            {/* iOS standalone uses a translucent status bar with white text; give it a dark backdrop in light mode. */}
            <div aria-hidden className="pointer-events-none fixed inset-x-0 top-0 z-[60] h-[env(safe-area-inset-top)] bg-[#0f1115] dark:hidden" />

            {/* Main Content Area */}
            <div className="flex-1 flex flex-col min-w-0">
                {/* Header */}
                <header
                    inert={panelIsOverlay}
                    className="pt-safe bg-card/50 backdrop-blur supports-[backdrop-filter]:bg-card/50"
                >
                    <div className="h-14 md:h-16 border-b flex items-center justify-between gap-2 px-2 md:px-6">
                        <div className="flex items-center gap-1 md:gap-4 min-w-0 flex-1 md:flex-initial">
                            <Button
                                ref={menuButtonRef}
                                variant="ghost"
                                size="icon"
                                className="h-9 w-9 shrink-0 md:hidden"
                                onClick={() => setDrawerOpen(true)}
                                aria-label="Open navigation"
                                aria-expanded={drawerOpen}
                            >
                                <Menu className="h-5 w-5" />
                            </Button>
                            <h1 className="text-base md:text-xl font-semibold truncate min-w-0 flex-1 md:flex-initial">
                                {activeDashboardName}
                            </h1>
                            <div className="hidden md:block h-6 w-px bg-border shrink-0" />

                            <div className="flex items-center gap-0.5 md:gap-1 shrink-0">
                                <Button
                                    variant="outline"
                                    size="icon"
                                    className="h-9 w-8 border-transparent bg-transparent md:w-9 md:border-input md:bg-background"
                                    onClick={() => shiftDay(-1)}
                                    aria-label="Previous day"
                                >
                                    <ChevronLeft className="h-4 w-4" />
                                </Button>

                                <Popover open={calendarOpen} onOpenChange={setCalendarOpen}>
                                    <PopoverTrigger asChild>
                                        <Button
                                            variant={"outline"}
                                            className={cn(
                                                "h-9 px-2.5 justify-center font-normal md:w-[240px] md:px-4 md:justify-start md:text-left",
                                                !selectedDate && "text-muted-foreground"
                                            )}
                                            aria-label={selectedDate ? `Selected date: ${format(selectedDate, "PPPP")}` : "Pick a date"}
                                        >
                                            <CalendarIcon className="mr-2 h-4 w-4 hidden md:block" />
                                            {selectedDate ? (
                                                <>
                                                    <span className="md:hidden">{format(selectedDate, "EEE, MMM d")}</span>
                                                    <span className="hidden md:inline">{format(selectedDate, "PPP")}</span>
                                                </>
                                            ) : <span>Pick a date</span>}
                                        </Button>
                                    </PopoverTrigger>
                                    <PopoverContent
                                        className="w-auto p-0"
                                        align={isDesktop ? "start" : "center"}
                                        collisionPadding={8}
                                    >
                                        <Calendar
                                            mode="single"
                                            selected={selectedDate}
                                            onSelect={(date) => {
                                                onDateChange?.(date);
                                                if (!isDesktop) setCalendarOpen(false);
                                            }}
                                            initialFocus
                                        />
                                    </PopoverContent>
                                </Popover>

                                <Button
                                    variant="outline"
                                    size="icon"
                                    className="h-9 w-8 border-transparent bg-transparent md:w-9 md:border-input md:bg-background"
                                    onClick={() => shiftDay(1)}
                                    aria-label="Next day"
                                >
                                    <ChevronRight className="h-4 w-4" />
                                </Button>
                            </div>
                        </div>

                        <div className="flex items-center gap-1 md:gap-2 shrink-0">
                            {headerActions && (
                                <div className="hidden md:flex items-center gap-2">{headerActions}</div>
                            )}
                            <ModeToggle />
                            <Button
                                variant={isChatOpen ? "secondary" : "outline"}
                                size="sm"
                                className="w-9 px-0 md:w-auto md:px-3"
                                onClick={onChatToggle}
                                aria-label="Ask AI"
                            >
                                <Sparkles className="h-4 w-4 md:mr-2" />
                                <span className="hidden md:inline">Ask AI</span>
                            </Button>
                        </div>
                    </div>
                </header>

                {/* Dashboard Content */}
                <div className="flex-1 flex overflow-hidden">
                    {/* `isolate` keeps the widget cards' z-indexes from painting over overlays and popovers. */}
                    <main
                        inert={panelIsOverlay}
                        className="flex-1 overflow-auto relative isolate p-3 pb-[calc(0.75rem+env(safe-area-inset-bottom))] md:p-6 md:pb-[calc(1.5rem+env(safe-area-inset-bottom))]"
                        {...swipeHandlers}
                    >
                        {children}
                    </main>

                    {/* Right Panel: inline column on desktop, full-screen overlay on phones */}
                    {hasPanel && (
                        <div
                            ref={overlayRef}
                            tabIndex={panelIsOverlay ? -1 : undefined}
                            role={panelIsOverlay ? "dialog" : undefined}
                            aria-modal={panelIsOverlay || undefined}
                            onKeyDown={(e) => {
                                if (panelIsOverlay && e.key === "Escape" && !e.defaultPrevented) {
                                    onRightPanelClose?.();
                                }
                            }}
                            className="fixed inset-0 z-40 flex flex-col bg-card pt-safe pb-safe pl-safe pr-safe outline-none md:contents"
                        >
                            {rightPanel}
                        </div>
                    )}
                </div>
            </div>
        </div>
    );
}
