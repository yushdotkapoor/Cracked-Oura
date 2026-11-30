import { useEffect } from "react";

export const THEME_COLOR_DARK = "#0f1115";
export const THEME_COLOR_LIGHT = "#ffffff";

/**
 * Keeps `<meta name="theme-color">` (browser/status bar tint on mobile) in sync
 * with the app's own light/dark class on <html>, which can differ from the OS setting.
 */
export function useThemeColorMeta() {
    useEffect(() => {
        const root = document.documentElement;
        let meta = document.querySelector<HTMLMetaElement>('meta[name="theme-color"]');
        if (!meta) {
            meta = document.createElement("meta");
            meta.name = "theme-color";
            document.head.appendChild(meta);
        }
        const themeMeta = meta;

        const apply = () => {
            themeMeta.content = root.classList.contains("dark") ? THEME_COLOR_DARK : THEME_COLOR_LIGHT;
        };
        apply();

        const observer = new MutationObserver(apply);
        observer.observe(root, { attributes: true, attributeFilter: ["class"] });
        return () => observer.disconnect();
    }, []);
}
