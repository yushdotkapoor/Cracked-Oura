import { StrictMode } from 'react'
import { createRoot } from 'react-dom/client'
// Inter (variable, with optical sizes), bundled: no font CDN, the CSP stays 'self'.
import '@fontsource-variable/inter/opsz.css'
import './styles/tokens.css'
import './index.css'
import App from './App.tsx'

import { ThemeProvider } from "@/components/theme-provider"
import { AuthGate } from "@/components/auth/AuthGate"

createRoot(document.getElementById('root')!).render(
  <StrictMode>
    <ThemeProvider>
      <AuthGate>
        <App />
      </AuthGate>
    </ThemeProvider>
  </StrictMode>,
)
