import path from "path"
import { defineConfig } from 'vite'
import react from '@vitejs/plugin-react'

// https://vite.dev/config/
export default defineConfig({
  base: './',
  plugins: [react()],
  resolve: {
    alias: {
      "@": path.resolve(__dirname, "./src"),
    },
  },
  server: {
    proxy: {
      '/api': {
        // Dev backend; override to run several dev servers side by side (CRACKED_OURA_API_URL=http://127.0.0.1:27501).
        target: process.env.CRACKED_OURA_API_URL || 'http://127.0.0.1:8000',
        // Keep the browser's Host header: the backend's CSRF check compares it with Origin.
        changeOrigin: false,
        secure: false,
      }
    }
  }
})
