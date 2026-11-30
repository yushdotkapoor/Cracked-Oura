import { lazy, Suspense, type ComponentType, type ReactNode } from "react";
import { MotionConfig } from "motion/react";
import { DashboardProvider } from "@/contexts/DashboardContext";
import { AppShell } from "@/components/layout/AppShell";
import { ErrorBoundary } from "@/components/ErrorBoundary";
import { Skeleton } from "@/components/glow";
import { useRoute, type Route } from "@/lib/router";
import { useThemeColorMeta } from "@/hooks/useThemeColorMeta";
import { TodayPage } from "@/pages/TodayPage";
import { NotFoundPage } from "@/pages/NotFoundPage";

// Heavier pages load on demand, so the phone's first screen (Today) stays light.
// Today is the landing page, so it stays in the main bundle; everything else loads on first visit.
const SleepPage = lazy(() => import("@/pages/SleepPage").then(m => ({ default: m.SleepPage })));
const InsightsPage = lazy(() => import("@/pages/InsightsPage").then(m => ({ default: m.InsightsPage })));
const ComparePage = lazy(() => import("@/pages/ComparePage").then(m => ({ default: m.ComparePage })));
const TrendsPage = lazy(() => import("@/pages/TrendsPage").then(m => ({ default: m.TrendsPage })));
const AdvisorPage = lazy(() => import("@/pages/AdvisorPage").then(m => ({ default: m.AdvisorPage })));
const SettingsPage = lazy(() => import("@/pages/SettingsPage").then(m => ({ default: m.SettingsPage })));

/**
 * Dev-only labs (`#/chart-lab`, `#/glow-lab`). The glob resolves to {} in production builds,
 * and a lab that doesn't exist yet simply isn't listed.
 */
const LAB_MODULES: Record<string, () => Promise<Record<string, unknown>>> = import.meta.env.DEV
  ? import.meta.glob<Record<string, unknown>>(["./pages/ChartLabPage.tsx", "./pages/GlowLabPage.tsx"])
  : {};

function lazyLab(file: string): ComponentType | null {
  const load = LAB_MODULES[file];
  if (!load) return null;
  return lazy(() =>
    load().then(mod => {
      const component = (mod.default ?? Object.values(mod).find(v => typeof v === "function")) as ComponentType | undefined;
      return { default: component ?? (() => null) };
    })
  );
}

const ChartLabPage = lazyLab("./pages/ChartLabPage.tsx");
const GlowLabPage = lazyLab("./pages/GlowLabPage.tsx");

function PageFallback() {
  return (
    <div className="space-y-4" role="status" aria-label="Loading">
      <Skeleton className="h-9 w-40" />
      <Skeleton className="h-4 w-56" />
      <div className="grid gap-4 pt-4 md:grid-cols-3">
        <Skeleton className="h-48 rounded-card" />
        <Skeleton className="h-48 rounded-card" />
        <Skeleton className="h-48 rounded-card" />
      </div>
    </div>
  );
}

function renderPage(route: Route): ReactNode {
  switch (route.name) {
    case "today":
      return <TodayPage day={route.params.day} />;
    case "sleep":
      return <SleepPage day={route.params.day} />;
    case "trends":
      return <TrendsPage />;
    case "insights":
      return <InsightsPage />;
    case "compare":
      return <ComparePage />;
    case "advisor":
      return <AdvisorPage />;
    case "settings":
      return <SettingsPage />;
    case "chart-lab":
      return ChartLabPage ? <ChartLabPage /> : <NotFoundPage />;
    case "glow-lab":
      return GlowLabPage ? <GlowLabPage /> : <NotFoundPage />;
    default:
      return <NotFoundPage />;
  }
}

function AppRoutes() {
  const route = useRoute();
  useThemeColorMeta();

  return (
    <AppShell route={route}>
      <ErrorBoundary key={route.name}>
        <Suspense fallback={<PageFallback />}>{renderPage(route)}</Suspense>
      </ErrorBoundary>
    </AppShell>
  );
}

function App() {
  return (
    <MotionConfig reducedMotion="user">
      <DashboardProvider>
        <AppRoutes />
      </DashboardProvider>
    </MotionConfig>
  );
}

export default App;
