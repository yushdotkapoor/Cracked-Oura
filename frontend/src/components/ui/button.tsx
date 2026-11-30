import * as React from "react"
import { Slot } from "@radix-ui/react-slot"
import { cva, type VariantProps } from "class-variance-authority"

import { cn } from "@/lib/utils"

const buttonVariants = cva(
  "inline-flex select-none items-center justify-center gap-2 whitespace-nowrap rounded-xl text-sm font-medium ring-offset-background transition-[background-color,border-color,color,box-shadow,transform,filter,opacity] duration-200 ease-glow focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-glow-accent/70 focus-visible:ring-offset-2 active:scale-[0.98] disabled:pointer-events-none disabled:opacity-45 motion-reduce:transition-none motion-reduce:active:scale-100 [&_svg]:pointer-events-none [&_svg]:size-4 [&_svg]:shrink-0",
  {
    variants: {
      variant: {
        // Brand gradient with a soft violet glow; white text is >= 4.6:1 on both stops.
        default:
          "bg-accent-gradient text-white shadow-glow-accent hover:brightness-110 hover:shadow-[inset_0_1px_0_0_rgba(255,255,255,0.25),0_10px_30px_-10px_rgba(109,93,242,1)]",
        destructive:
          "bg-red-600 text-white shadow-[inset_0_1px_0_0_rgba(255,255,255,0.18),0_8px_24px_-12px_rgba(220,38,38,0.8)] hover:bg-red-600/90",
        outline:
          "border border-white/[0.12] bg-white/[0.03] text-glow-text shadow-[inset_0_1px_0_0_rgba(255,255,255,0.04)] hover:border-white/[0.2] hover:bg-white/[0.07]",
        secondary:
          "border border-white/[0.06] bg-white/[0.08] text-glow-text shadow-[inset_0_1px_0_0_rgba(255,255,255,0.06)] hover:bg-white/[0.12]",
        ghost: "text-glow-text/90 hover:bg-white/[0.07] hover:text-glow-text",
        link: "text-glow-accent underline-offset-4 hover:underline active:scale-100",
      },
      size: {
        default: "h-10 px-4 py-2",
        sm: "h-9 rounded-lg px-3",
        lg: "h-12 rounded-2xl px-8 text-base",
        icon: "h-10 w-10",
      },
    },
    defaultVariants: {
      variant: "default",
      size: "default",
    },
  }
)

export interface ButtonProps
  extends React.ButtonHTMLAttributes<HTMLButtonElement>,
    VariantProps<typeof buttonVariants> {
  asChild?: boolean
}

const Button = React.forwardRef<HTMLButtonElement, ButtonProps>(
  ({ className, variant, size, asChild = false, ...props }, ref) => {
    const Comp = asChild ? Slot : "button"
    return (
      <Comp
        className={cn(buttonVariants({ variant, size, className }))}
        ref={ref}
        {...props}
      />
    )
  }
)
Button.displayName = "Button"

// eslint-disable-next-line react-refresh/only-export-components
export { Button, buttonVariants }
