import { defineConfig } from "vite";

// Minimal Vite setup for a Tauri front-end. Fixed port so tauri.conf.json can
// point devUrl at it; no framework, just an index.html entry.
export default defineConfig({
  clearScreen: false,
  server: { port: 5173, strictPort: true },
  build: { outDir: "dist", emptyOutDir: true },
});
