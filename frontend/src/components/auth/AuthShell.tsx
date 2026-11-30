import { forwardRef, useState, type ComponentProps, type ReactNode } from 'react';
import { AlertCircle, Eye, EyeOff, Info } from 'lucide-react';
import { Alert, AlertDescription } from '@/components/ui/alert';
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { cn } from '@/lib/utils';

interface AuthShellProps {
    title?: string;
    description?: ReactNode;
    children: ReactNode;
    footer?: ReactNode;
}

/** Centered, phone-friendly card used by the login, setup and startup screens. */
export function AuthShell({ title, description, children, footer }: AuthShellProps) {
    return (
        <main className="flex min-h-dvh w-full items-center justify-center bg-background px-4 py-10 text-foreground">
            <div className="w-full max-w-sm">
                <div className="mb-6 flex flex-col items-center gap-3 text-center">
                    <img src="icon.png" alt="" className="h-14 w-14 rounded-2xl shadow-sm" />
                    <span className="text-lg font-semibold tracking-tight">Cracked Oura</span>
                </div>
                <Card className="shadow-lg">
                    {(title || description) && (
                        <CardHeader className="space-y-2 p-5 sm:p-6">
                            {title && <CardTitle className="text-xl">{title}</CardTitle>}
                            {description && <CardDescription>{description}</CardDescription>}
                        </CardHeader>
                    )}
                    <CardContent className={cn('p-5 sm:p-6', (title || description) && 'pt-0 sm:pt-0')}>
                        {children}
                    </CardContent>
                </Card>
                {footer && <div className="mt-6 text-center text-xs leading-relaxed text-muted-foreground">{footer}</div>}
            </div>
        </main>
    );
}

type PasswordInputProps = Omit<ComponentProps<typeof Input>, 'type'>;

/** Password field with a show/hide toggle (handy on phone keyboards). */
export const PasswordInput = forwardRef<HTMLInputElement, PasswordInputProps>(({ className, ...props }, ref) => {
    const [visible, setVisible] = useState(false);
    return (
        <div className="relative">
            <Input
                ref={ref}
                type={visible ? 'text' : 'password'}
                autoCapitalize="none"
                autoCorrect="off"
                spellCheck={false}
                className={cn('h-12 pr-12 text-base md:text-base', className)}
                {...props}
            />
            <button
                type="button"
                onClick={() => setVisible(v => !v)}
                className="absolute right-1 top-1/2 flex h-10 w-10 -translate-y-1/2 items-center justify-center rounded-md text-muted-foreground transition-colors hover:text-foreground focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring"
                aria-label={visible ? 'Hide password' : 'Show password'}
                aria-pressed={visible}
            >
                {visible ? <EyeOff className="h-5 w-5" /> : <Eye className="h-5 w-5" />}
            </button>
        </div>
    );
});
PasswordInput.displayName = 'PasswordInput';

export function FormMessage({ kind = 'error', children }: { kind?: 'error' | 'info'; children: ReactNode }) {
    const Icon = kind === 'error' ? AlertCircle : Info;
    return (
        <Alert
            variant={kind === 'error' ? 'destructive' : 'default'}
            className={cn('py-3', kind === 'error' && 'dark:text-red-400 dark:[&>svg]:text-red-400')}
        >
            <Icon className="h-4 w-4" />
            <AlertDescription>{children}</AlertDescription>
        </Alert>
    );
}

/** Hidden username field so password managers can file the credential under this app. */
export function HiddenUsername() {
    return (
        <input
            type="text"
            name="username"
            autoComplete="username"
            value="cracked-oura"
            readOnly
            hidden
            aria-hidden="true"
            tabIndex={-1}
        />
    );
}
