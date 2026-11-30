import { useEffect } from "react";
import type { Layout } from "react-grid-layout/legacy";
import { DashboardProvider, useDashboard } from "@/contexts/DashboardContext";
import { MainLayout } from "@/components/layout/MainLayout";
import { DashboardGrid } from "@/components/dashboard/DashboardGrid";
import { Button } from "@/components/ui/button";
import { Edit2, Check } from "lucide-react";
import { SettingsPanel } from "@/components/dashboard/SettingsPanel";
import { WidgetEditorPanel } from "@/components/dashboard/WidgetEditorPanel";
import { ChatPanel } from "@/components/dashboard/ChatPanel";
import { useChat } from "@/hooks/useChat";
import { ChatPage } from "@/components/dashboard/ChatPage";
import { useIsDesktop } from "@/hooks/useMediaQuery";
import { useThemeColorMeta } from "@/hooks/useThemeColorMeta";

function DashboardApp() {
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
    activeView,
    setActiveView,
    startEditingWidget,
    editingWidget,
    updateEditingWidget,
    saveEditingWidget,
    cancelEditingWidget,
    deleteWidget,
    selectedDate,
    setSelectedDate,
    data
  } = useDashboard();

  // Chat State
  const { messages, isLoading, sendMessage, clearHistory } = useChat();

  const isDesktop = useIsDesktop();
  useThemeColorMeta();

  // Editing a 12-column grid isn't practical on a phone: leave edit mode when the
  // viewport drops below md. `editing` also hides it for the render before the effect runs.
  const editing = isEditing && isDesktop;
  useEffect(() => {
    if (!isDesktop && isEditing) setIsEditing(false);
  }, [isDesktop, isEditing, setIsEditing]);

  const handleLayoutChange = (newLayout: Layout) => {
    updateActiveDashboard({ layout: [...newLayout] });
  };

  const closeRightPanel = () => {
    if (activePanel === 'editor') cancelEditingWidget();
    else setActivePanel('none');
  };

  const renderRightPanel = () => {
    if (activePanel === 'editor') {
      return (
        <WidgetEditorPanel
          key={editingWidget?.id ?? 'new'}
          onClose={cancelEditingWidget}
          onSave={saveEditingWidget}
          onChange={updateEditingWidget}
          widget={editingWidget}
        />
      );
    }
    if (activePanel === 'chat') {
      return (
        <ChatPanel
          onClose={() => setActivePanel('none')}
          messages={messages}
          isLoading={isLoading}
          onSend={sendMessage}
        />
      );
    }
    if (activePanel === 'settings') {
      return (
        <SettingsPanel
          onClose={() => setActivePanel('none')}
        />
      );
    }
    return null;
  };

  return (
    <MainLayout
      rightPanel={renderRightPanel()}
      onRightPanelClose={closeRightPanel}
      enableDaySwipe={activeView === 'dashboard'}
      onChatToggle={() => setActivePanel(activePanel === 'chat' ? 'none' : 'chat')}
      isChatOpen={activePanel === 'chat'}
      selectedDate={selectedDate}
      onDateChange={(date) => date && setSelectedDate(date)}
      onSettingsClick={() => setActivePanel(activePanel === 'settings' ? 'none' : 'settings')}

      // Dashboard Props
      dashboards={dashboards}
      activeDashboardId={activeDashboardId}
      onDashboardSelect={(id) => {
        setActiveDashboardId(id);
        setActiveView('dashboard');
      }}
      onDashboardAdd={addDashboard}
      onDashboardDelete={deleteDashboard}
      onDashboardRename={renameDashboard}

      // Navigation
      activeView={activeView}
      onChatPageSelect={() => setActiveView('chat-page')}

      headerActions={
        activeView === 'dashboard' ? (
          <>
            {editing && (
              <Button onClick={() => startEditingWidget()} variant="secondary" size="sm">
                Add Widget
              </Button>
            )}
            <Button
              variant={editing ? "default" : "outline"}
              size="sm"
              onClick={() => {
                if (editing) {
                  if (activePanel === 'editor') setActivePanel('none');
                }
                setIsEditing(!editing);
              }}
              className="gap-2"
            >
              {editing ? <Check className="h-4 w-4" /> : <Edit2 className="h-4 w-4" />}
              {editing ? "Done Editing" : "Edit Layout"}
            </Button>
          </>
        ) : null
      }
    >

      {activeView === 'dashboard' ? (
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
      ) : (
        <ChatPage
          messages={messages}
          isLoading={isLoading}
          onSend={sendMessage}
          onClear={clearHistory}
        />
      )}
    </MainLayout>
  );
}

function App() {
  return (
    <DashboardProvider>
      <DashboardApp />
    </DashboardProvider>
  );
}

export default App;
