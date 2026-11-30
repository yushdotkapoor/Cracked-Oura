import * as React from "react"

import { cn } from "@/lib/utils"

const Input = React.forwardRef<HTMLInputElement, React.ComponentProps<"input">>(
  ({ className, type, ...props }, ref) => {
    return (
      <input
        type={type}
        className={cn(
          "flex h-10 w-full rounded-xl border border-white/[0.10] bg-white/[0.04] px-3.5 py-2 text-base text-glow-text shadow-[inset_0_1px_2px_rgba(0,0,0,0.3)] transition-[border-color,box-shadow,background-color] duration-200 file:border-0 file:bg-transparent file:text-sm file:font-medium file:text-foreground placeholder:text-glow-faint hover:border-white/[0.16] focus-visible:border-glow-accent/70 focus-visible:bg-white/[0.06] focus-visible:outline-none focus-visible:ring-4 focus-visible:ring-glow-accent/20 aria-[invalid=true]:border-glow-bad/60 aria-[invalid=true]:focus-visible:ring-glow-bad/20 disabled:cursor-not-allowed disabled:opacity-50 md:text-sm",
          className
        )}
        ref={ref}
        {...props}
      />
    )
  }
)
Input.displayName = "Input"

export { Input }
