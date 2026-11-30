import { useState } from "react";
import { ChevronDown, ChevronRight, Terminal, Database } from "lucide-react";
import { cn } from "@/lib/utils";

/** One step of the advisor's agent trace, as returned by `/api/advisor/chat`. */
export interface Thought {
    step: number;
    type: string;
    tool?: string;
    /** Tool input: an object of named params, or a bare string for single-input tools. */
    params?: Record<string, unknown> | string;
    content?: unknown;
}

function getParam(thought: Thought | undefined, name: string): string | undefined {
    const params = thought?.params;
    if (typeof params === 'string') return params;
    const value = params?.[name];
    return typeof value === 'string' ? value : undefined;
}

function contentToString(content: unknown, pretty = false): string {
    if (typeof content === 'string') return content;
    return JSON.stringify(content, null, pretty ? 2 : undefined) ?? '';
}

export function ThoughtsDisplay({ thoughts }: { thoughts: Thought[] }) {
    const [isOpen, setIsOpen] = useState(false);

    // Find SQL query
    const sqlStep = thoughts.find(t => t.tool === 'run_sql');
    const sqlQuery = getParam(sqlStep, 'query');

    return (
        <div className="w-full max-w-2xl bg-card border rounded-lg overflow-hidden text-sm mt-3">
            {/* SQL Query Preview (Always visible if exists) */}
            {sqlQuery && (
                <div className="bg-muted/30 p-3 border-b font-mono text-xs">
                    <div className="flex items-center gap-2 text-muted-foreground mb-2">
                        <Database className="h-3 w-3" />
                        <span className="font-semibold">SQL Query Executed</span>
                    </div>
                    <div className="text-blue-500 dark:text-blue-400 overflow-x-auto whitespace-pre-wrap bg-background p-2 rounded border">
                        {sqlQuery}
                    </div>
                </div>
            )}

            {/* Python Code Preview (Always visible if exists) */}
            {thoughts.filter(t => t.tool === 'run_python').map((step, i) => {
                // Find the result (usually the next step)
                const resultStep = thoughts.find(t => t.step === step.step + 1 && t.type === 'tool_result');
                return (
                    <div key={i} className="bg-muted/30 p-3 border-b font-mono text-xs">
                        <div className="flex items-center gap-2 text-muted-foreground mb-2">
                            <Terminal className="h-3 w-3 text-yellow-600 dark:text-yellow-500" />
                            <span className="font-semibold">Python Analysis</span>
                        </div>
                        <div className="space-y-2">
                            <div className="text-yellow-600 dark:text-yellow-400 overflow-x-auto whitespace-pre-wrap bg-background p-2 rounded border">
                                {getParam(step, 'code')}
                            </div>
                            {resultStep && (
                                <div className="text-muted-foreground overflow-x-auto whitespace-pre-wrap bg-background/50 p-2 rounded border border-dashed">
                                    <span className="text-[10px] uppercase tracking-wider font-semibold text-muted-foreground/70 block mb-1">Result</span>
                                    {contentToString(resultStep.content)}
                                </div>
                            )}
                        </div>
                    </div>
                );
            })}

            {/* Collapsible Internal Monologue */}
            <div>
                <button
                    onClick={() => setIsOpen(!isOpen)}
                    className="w-full flex items-center justify-between p-2 px-3 bg-muted/10 hover:bg-muted/30 transition-colors text-xs text-muted-foreground"
                >
                    <span className="flex items-center gap-2">
                        <Terminal className="h-3 w-3" />
                        Internal Monologue & Debug Info
                    </span>
                    {isOpen ? <ChevronDown className="h-3 w-3" /> : <ChevronRight className="h-3 w-3" />}
                </button>

                {isOpen && (
                    <div className="p-3 bg-muted/10 space-y-3 border-t">
                        {thoughts.map((step, i) => (
                            <ThoughtStep key={i} step={step} />
                        ))}
                    </div>
                )}
            </div>
        </div>
    );
}

function ThoughtStep({ step }: { step: Thought }) {
    const [isExpanded, setIsExpanded] = useState(false);
    const content = contentToString(step.content, true);
    const isLong = content.split('\n').length > 10;

    return (
        <div className="text-xs">
            <div className="font-semibold text-foreground/80 flex items-center gap-2 mb-1">
                <span className="bg-primary/10 text-primary px-1.5 py-0.5 rounded text-[10px] uppercase tracking-wider">
                    Step {step.step}
                </span>
                {step.type}
            </div>
            <div className="font-mono bg-background p-2 rounded border text-muted-foreground whitespace-pre-wrap overflow-x-auto relative">
                <div className={cn(
                    "overflow-hidden transition-all",
                    !isExpanded && isLong ? "max-h-[150px] mask-linear-fade" : ""
                )}>
                    {content}
                </div>
                {isLong && (
                    <button
                        onClick={() => setIsExpanded(!isExpanded)}
                        className="mt-2 text-[10px] uppercase tracking-wider font-bold text-primary hover:underline flex items-center gap-1"
                    >
                        {isExpanded ? "Show Less" : "Show Full Output"}
                        {isExpanded ? <ChevronDown className="h-3 w-3" /> : <ChevronRight className="h-3 w-3" />}
                    </button>
                )}
            </div>
        </div>
    );
}
