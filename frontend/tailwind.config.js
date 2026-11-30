/**
 * Night glow tokens live in src/styles/tokens.css (`--g-*`). `glow.*` colours map onto them via
 * color-mix, so opacity modifiers work too: `bg-glow-sleep/15`, `border-glow-border-strong`.
 * The shadcn colours (`bg-card`, `text-muted-foreground`...) read the HSL variables in index.css,
 * which are mapped onto the same palette.
 */
const g = (name) => `color-mix(in srgb, var(--g-${name}) calc(<alpha-value> * 100%), transparent)`;

const GLOW_COLORS = [
  'bg-0', 'bg-1', 'bg-2',
  'surface', 'surface-strong', 'surface-hover', 'surface-solid', 'surface-raised',
  'border', 'border-strong',
  'text', 'text-muted', 'text-faint',
  'sleep', 'sleep-2', 'readiness', 'readiness-2', 'activity', 'activity-2',
  'hrv', 'hr', 'temp', 'steps', 'breath', 'spo2',
  'good', 'bad', 'warn', 'neutral',
  'stage-deep', 'stage-light', 'stage-rem', 'stage-awake',
  'accent', 'accent-strong', 'accent-2',
];

/** @type {import('tailwindcss').Config} */
module.exports = {
  darkMode: ["class"],
  content: [
    './index.html',
    './src/**/*.{ts,tsx}',
  ],
  theme: {
    container: {
      center: true,
      padding: "2rem",
      screens: {
        "2xl": "1400px",
      },
    },
    extend: {
      fontFamily: {
        sans: [
          '"Inter Variable"',
          'Inter',
          'ui-sans-serif',
          'system-ui',
          '-apple-system',
          '"Segoe UI"',
          'Roboto',
          'sans-serif',
        ],
        mono: ['ui-monospace', 'SFMono-Regular', 'Menlo', 'Consolas', 'monospace'],
      },
      colors: {
        glow: {
          ...Object.fromEntries(GLOW_COLORS.map(name => [name, g(name)])),
          // Short aliases for text colours: text-glow-muted, text-glow-faint.
          muted: g('text-muted'),
          faint: g('text-faint'),
        },
        border: "hsl(var(--border))",
        input: "hsl(var(--input))",
        ring: "hsl(var(--ring))",
        background: "hsl(var(--background))",
        foreground: "hsl(var(--foreground))",
        primary: {
          DEFAULT: "hsl(var(--primary))",
          foreground: "hsl(var(--primary-foreground))",
        },
        secondary: {
          DEFAULT: "hsl(var(--secondary))",
          foreground: "hsl(var(--secondary-foreground))",
        },
        destructive: {
          DEFAULT: "hsl(var(--destructive))",
          foreground: "hsl(var(--destructive-foreground))",
        },
        muted: {
          DEFAULT: "hsl(var(--muted))",
          foreground: "hsl(var(--muted-foreground))",
        },
        accent: {
          DEFAULT: "hsl(var(--accent))",
          foreground: "hsl(var(--accent-foreground))",
        },
        popover: {
          DEFAULT: "hsl(var(--popover))",
          foreground: "hsl(var(--popover-foreground))",
        },
        card: {
          DEFAULT: "hsl(var(--card))",
          foreground: "hsl(var(--card-foreground))",
        },
      },
      borderRadius: {
        lg: "var(--radius)",
        md: "calc(var(--radius) - 2px)",
        sm: "calc(var(--radius) - 4px)",
        card: "var(--g-radius-card)",
        chip: "var(--g-radius-chip)",
      },
      boxShadow: {
        glass: "var(--g-shadow-card)",
        float: "var(--g-shadow-float)",
        "glow-accent": "inset 0 1px 0 0 rgba(255,255,255,0.22), 0 8px 24px -10px rgba(109,93,242,0.85)",
      },
      transitionTimingFunction: {
        glow: "var(--g-ease)",
        "glow-out": "var(--g-ease-out)",
      },
      keyframes: {
        "accordion-down": {
          from: { height: 0 },
          to: { height: "var(--radix-accordion-content-height)" },
        },
        "accordion-up": {
          from: { height: "var(--radix-accordion-content-height)" },
          to: { height: 0 },
        },
        shimmer: {
          from: { transform: "translateX(-100%)" },
          to: { transform: "translateX(100%)" },
        },
        "glow-pulse": {
          "0%, 100%": { opacity: 1, transform: "scale(1)" },
          "50%": { opacity: 0.45, transform: "scale(0.85)" },
        },
      },
      animation: {
        "accordion-down": "accordion-down 0.2s ease-out",
        "accordion-up": "accordion-up 0.2s ease-out",
        shimmer: "shimmer 1.6s var(--g-ease) infinite",
        "glow-pulse": "glow-pulse 1.6s ease-in-out infinite",
      },
    },
  },
  plugins: [require("tailwindcss-animate")],
}
