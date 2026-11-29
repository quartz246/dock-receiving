import { defineConfig } from 'vite';
// The back office and the print station for Hosting. The older voice-driven receiving page (index.html) and the
// public/ folder (demo label photos, voice clips) are not part of this build.
export default defineConfig({ publicDir: false, build: { outDir: 'dist-office', emptyOutDir: true, rollupOptions: { input: { office: 'office.html', print: 'print.html' } } } });
