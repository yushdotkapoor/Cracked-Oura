import { useEffect } from "react";

/** Browser/status-bar tint on mobile: the Night glow background (`--g-bg-0`). */
export const THEME_COLOR_DARK = "#06070f";
/** Kept for compatibility; the app no longer has a light theme. */
export const THEME_COLOR_LIGHT = THEME_COLOR_DARK;

/**
 * Makes sure `<meta name="theme-color">` matches the Night glow background. index.html already
 * ships the right value; this repairs it if something (an old cached page, an extension) changed it.
 */
export function useThemeColorMeta(color: string = THEME_COLOR_DARK) {
    useEffect(() => {
        let meta = document.querySelector<HTMLMetaElement>('meta[name="theme-color"]');
        if (!meta) {
            meta = document.createElement("meta");
            meta.name = "theme-color";
            document.head.appendChild(meta);
        }
        meta.content = color;
    }, [color]);
}
