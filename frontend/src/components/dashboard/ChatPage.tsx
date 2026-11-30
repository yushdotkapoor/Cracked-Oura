import { useRef, useEffect, useState } from "react";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { ScrollArea } from "@/components/ui/scroll-area";
import { Send, Loader2, Bot, User, Trash2 } from "lucide-react";
import { cn } from "@/lib/utils";
import type { Message } from "@/hooks/useChat";
import { ThoughtsDisplay } from "@/components/dashboard/ThoughtsDisplay";
import { useIsDesktop } from "@/hooks/useMediaQuery";

const SUGGESTED_QUESTIONS = [
    // Trends & Aggregations
    "How is my sleep score trending over the last 90 days?",
    "Which month had the highest average activity score in 2024?",
    "What is my average HRV on weekends vs weekdays?",

    // Complex Joins
    "What is my average sleep efficiency on days with high activity (score > 85)?",
    "List days where sleep score was < 70 but readiness was > 80",
    "On days where I worked out, what was my average sleep latency?",

    // Correlations & Insights
    "Is there a correlation between my total calories and deep sleep?",
    "How does my readiness compare on days with high vs low stress?",
    "Do I sleep longer on weekends?",

    // Specific Data Points
    "Show me my lowest heart rate during sleep for the last 30 days",
    "What was my best sleep score in 2024 and what day was it?",
    "List all tags I used last month",

    // Advanced/Tricky
    "What is my average readiness score when previous night's sleep was bad (< 70)?",
    "Show me the distribution of my sleep scores (Low, Medium, High)",
    "What is my average vascular age trend?",
    "How often does my ring battery drop below 20%?",
    "Compare my average deep sleep in winter (Dec-Feb) vs summer (Jun-Aug)",
    "What is my average bedtime on weekends?"
];
// On phones show a shorter list so the input stays within reach.
const MOBILE_SUGGESTION_COUNT = 6;

interface ChatPageProps {
    messages: Message[];
    isLoading: boolean;
    onSend: (message: string) => void;
    onClear: () => void;
}

export function ChatPage({ messages, isLoading, onSend, onClear }: ChatPageProps) {
    const [input, setInput] = useState("");
    const scrollRef = useRef<HTMLDivElement>(null);
    const isDesktop = useIsDesktop();

    useEffect(() => {
        if (scrollRef.current) {
            scrollRef.current.scrollIntoView({ behavior: "smooth" });
        }
    }, [messages]);

    const handleSend = () => {
        if (!input.trim() || isLoading) return;
        onSend(input.trim());
        setInput("");
    };

    return (
        <div className="flex flex-col h-full max-w-4xl mx-auto md:p-6">
            <div className="flex items-center justify-between gap-3 mb-3 md:mb-6">
                <div className="min-w-0">
                    <h1 className="text-lg md:text-2xl font-bold flex items-center gap-2">
                        <Bot className="h-6 w-6 md:h-8 md:w-8 text-primary shrink-0" />
                        AI Data Analyst
                    </h1>
                    <p className="hidden sm:block text-muted-foreground">Deep dive into your health metrics with natural language.</p>
                </div>
                <Button
                    variant="outline"
                    size="sm"
                    onClick={onClear}
                    className="shrink-0 w-9 px-0 md:w-auto md:px-3 text-destructive hover:text-destructive"
                    aria-label="Clear History"
                >
                    <Trash2 className="h-4 w-4 md:mr-2" />
                    <span className="hidden md:inline">Clear History</span>
                </Button>
            </div>

            <div className="flex-1 min-h-0 bg-card border rounded-xl shadow-sm overflow-hidden flex flex-col">
                <ScrollArea className="flex-1 p-3 md:p-6">
                    <div className="space-y-4 md:space-y-6">
                        {messages.length === 0 && (
                            <div className="text-center text-muted-foreground py-6 md:py-20">
                                <Bot className="h-10 w-10 md:h-12 md:w-12 mx-auto mb-3 md:mb-4 opacity-50" />
                                <h3 className="text-lg font-medium">No messages yet</h3>
                                <p className="mb-4 md:mb-6">Start a conversation to analyze your data.</p>
                                <div className="grid grid-cols-1 md:grid-cols-2 gap-2 max-w-2xl mx-auto text-sm">
                                    <div className="grid grid-cols-1 md:grid-cols-2 lg:grid-cols-3 gap-2 max-w-4xl mx-auto text-xs">
                                        {(isDesktop ? SUGGESTED_QUESTIONS : SUGGESTED_QUESTIONS.slice(0, MOBILE_SUGGESTION_COUNT)).map((q, i) => (
                                            <button
                                                key={i}
                                                onClick={() => onSend(q)}
                                                className="p-3 bg-muted/50 hover:bg-muted rounded-lg text-left transition-colors border border-transparent hover:border-border"
                                            >
                                                "{q}"
                                            </button>
                                        ))}
                                    </div>
                                </div>
                            </div>
                        )}

                        {messages.map((msg, index) => (
                            <div
                                key={index}
                                className={cn(
                                    "flex gap-2 md:gap-4",
                                    msg.role === 'user' ? "flex-row-reverse" : "flex-row"
                                )}
                            >
                                <div className={cn(
                                    "w-8 h-8 md:w-10 md:h-10 rounded-full flex items-center justify-center shrink-0 shadow-sm",
                                    msg.role === 'user' ? "bg-primary text-primary-foreground" : "bg-muted"
                                )}>
                                    {msg.role === 'user' ? <User className="h-4 w-4 md:h-5 md:w-5" /> : <Bot className="h-4 w-4 md:h-5 md:w-5" />}
                                </div>
                                <div className={cn(
                                    "max-w-[85%] md:max-w-[80%] min-w-0 space-y-2",
                                    msg.role === 'user' ? "items-end flex flex-col" : "items-start"
                                )}>
                                    <div className={cn(
                                        "p-3 md:p-4 rounded-2xl shadow-sm text-[15px] md:text-base break-words",
                                        msg.role === 'user'
                                            ? "bg-primary text-primary-foreground rounded-tr-none"
                                            : "bg-muted rounded-tl-none"
                                    )}>
                                        <div className="whitespace-pre-wrap leading-relaxed">
                                            {msg.content}
                                        </div>
                                    </div>

                                    {msg.role === 'assistant' && msg.thoughts && msg.thoughts.length > 0 && (
                                        <ThoughtsDisplay thoughts={msg.thoughts} />
                                    )}
                                </div>
                            </div>
                        ))}

                        {isLoading && (
                            <div className="flex gap-2 md:gap-4">
                                <div className="w-8 h-8 md:w-10 md:h-10 rounded-full bg-muted flex items-center justify-center shrink-0">
                                    <Bot className="h-4 w-4 md:h-5 md:w-5" />
                                </div>
                                <div className="bg-muted p-3 md:p-4 rounded-2xl rounded-tl-none flex items-center gap-3">
                                    <Loader2 className="h-4 w-4 animate-spin" />
                                    <span className="text-sm text-muted-foreground">Analyzing data...</span>
                                </div>
                            </div>
                        )}
                        <div ref={scrollRef} />
                    </div>
                </ScrollArea>

                <div className="p-2 md:p-4 border-t bg-background/50 backdrop-blur">
                    <form
                        onSubmit={(e) => {
                            e.preventDefault();
                            handleSend();
                        }}
                        className="flex gap-2 max-w-4xl mx-auto"
                    >
                        <Input
                            value={input}
                            onChange={(e) => setInput(e.target.value)}
                            placeholder={isDesktop ? "Ask detailed questions about your health data..." : "Ask about your health data..."}
                            disabled={isLoading}
                            className="flex-1 h-11 md:h-12 text-base"
                            enterKeyHint="send"
                            aria-label="Message"
                        />
                        <Button type="submit" size="icon" className="h-11 w-11 md:h-12 md:w-12 shrink-0" disabled={isLoading || !input.trim()} aria-label="Send">
                            <Send className="h-5 w-5" />
                        </Button>
                    </form>
                </div>
            </div>
        </div>
    );
}




