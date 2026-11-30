import { createContext, useContext, useEffect } from "react"

/**
 * Night glow is dark only. The provider pins the `dark` class on <html> (so `dark:` variants
 * keep working) and `useTheme()` stays available for components that still ask for the theme.
 */
type Theme = "dark" | "light" | "system"

type ThemeProviderProps = {
    children: React.ReactNode
    /** Ignored: kept so existing call sites compile. */
    defaultTheme?: Theme
    /** Old localStorage key of the light/dark toggle; removed on mount. */
    storageKey?: string
}

type ThemeProviderState = {
    theme: Theme
    setTheme: (theme: Theme) => void
}

const DARK_ONLY: ThemeProviderState = {
    theme: "dark",
    setTheme: () => undefined,
}

const ThemeProviderContext = createContext<ThemeProviderState>(DARK_ONLY)

export function ThemeProvider({ children, storageKey = "vite-ui-theme" }: ThemeProviderProps) {
    useEffect(() => {
        const root = window.document.documentElement
        root.classList.remove("light")
        root.classList.add("dark")
        root.style.colorScheme = "dark"
        try {
            localStorage.removeItem(storageKey)
        } catch {
            // Storage unavailable (private mode): nothing to clean up.
        }
    }, [storageKey])

    return (
        <ThemeProviderContext.Provider value={DARK_ONLY}>
            {children}
        </ThemeProviderContext.Provider>
    )
}

// eslint-disable-next-line react-refresh/only-export-components
export const useTheme = () => useContext(ThemeProviderContext)
