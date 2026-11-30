import * as React from "react"
import { ChevronLeft, ChevronRight } from "lucide-react"
import { DayPicker } from "react-day-picker"

import { cn } from "@/lib/utils"
import { buttonVariants } from "@/components/ui/button"

export type CalendarProps = React.ComponentProps<typeof DayPicker>

function Calendar({
    className,
    classNames,
    showOutsideDays = true,
    ...props
}: CalendarProps) {
    return (
        <DayPicker
            showOutsideDays={showOutsideDays}
            className={cn("p-3", className)}
            classNames={{
                months: "flex flex-col sm:flex-row space-y-4 sm:space-x-4 sm:space-y-0",
                month: "space-y-4",
                caption: "flex justify-center pt-1 relative items-center h-10",
                caption_label: "text-sm font-semibold tracking-[-0.01em]",
                nav: "space-x-1 flex items-center",
                nav_button: cn(
                    buttonVariants({ variant: "ghost" }),
                    "h-9 w-9 rounded-full p-0 text-glow-muted hover:text-glow-text"
                ),
                nav_button_previous: "absolute left-0",
                nav_button_next: "absolute right-0",
                table: "w-full border-collapse space-y-1",
                head_row: "flex",
                head_cell:
                    "text-glow-faint rounded-md w-10 font-medium text-[0.75rem] uppercase tracking-[0.04em]",
                row: "flex w-full mt-1.5",
                // Range mode draws a band behind the selected days; single mode shows just the circle.
                cell: "h-10 w-10 text-center text-sm p-0 relative focus-within:relative focus-within:z-20 [&:has(.day-range-middle)]:bg-white/[0.07] [&:has(.day-range-start)]:rounded-l-full [&:has(.day-range-start)]:bg-white/[0.07] [&:has(.day-range-end)]:rounded-r-full [&:has(.day-range-end)]:bg-white/[0.07] first:[&:has(.day-range-middle)]:rounded-l-full last:[&:has(.day-range-middle)]:rounded-r-full",
                day: cn(
                    buttonVariants({ variant: "ghost" }),
                    "h-10 w-10 rounded-full p-0 font-normal tabular-nums active:scale-95 aria-selected:opacity-100"
                ),
                day_range_start: "day-range-start",
                day_range_end: "day-range-end",
                day_selected:
                    "bg-accent-gradient text-white font-semibold shadow-glow-accent hover:text-white focus:text-white",
                day_today: "ring-1 ring-inset ring-glow-accent/60 text-glow-text font-semibold",
                day_outside:
                    "day-outside text-glow-faint opacity-60 aria-selected:bg-white/[0.04] aria-selected:text-glow-muted aria-selected:opacity-40",
                day_disabled: "text-glow-faint opacity-35",
                day_range_middle:
                    "day-range-middle aria-selected:bg-transparent aria-selected:bg-none aria-selected:shadow-none aria-selected:text-glow-text aria-selected:font-normal",
                day_hidden: "invisible",
                ...classNames,
            }}
            components={{
                IconLeft: () => <ChevronLeft className="h-4 w-4" />,
                IconRight: () => <ChevronRight className="h-4 w-4" />,
            }}
            {...props}
        />
    )
}
Calendar.displayName = "Calendar"

export { Calendar }
