import { defineConfig } from 'vite';
// The print station alone, for Hosting: nothing else of the web app is published.
export default defineConfig({ publicDir: false, build: { outDir: 'dist-print', emptyOutDir: true, rollupOptions: { input: { print: 'print.html' } } } });
