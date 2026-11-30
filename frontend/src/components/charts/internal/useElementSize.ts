/* Element size via ResizeObserver, exposed through a callback ref. */
import { useCallback, useState } from 'react';

export interface Size {
    width: number;
    height: number;
}

export function useElementSize<T extends HTMLElement>(): [(el: T | null) => (() => void) | void, Size] {
    const [size, setSize] = useState<Size>({ width: 0, height: 0 });
    const ref = useCallback((el: T | null) => {
        if (!el || typeof ResizeObserver === 'undefined') return;
        const ro = new ResizeObserver(entries => {
            const box = entries[entries.length - 1]?.contentRect;
            if (!box) return;
            const width = Math.floor(box.width);
            const height = Math.floor(box.height);
            setSize(prev => (prev.width === width && prev.height === height ? prev : { width, height }));
        });
        ro.observe(el);
        return () => ro.disconnect();
    }, []);
    return [ref, size];
}
