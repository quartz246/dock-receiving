import { defineConfig } from 'vite';
export default defineConfig({
  // two pages: the dock app and the print station
  build: { rollupOptions: { input: { main: 'index.html', print: 'print.html' } } },
  preview: { allowedHosts: ['firebase.viaboxwarehouse.com'] },
  server: { allowedHosts: ['firebase.viaboxwarehouse.com'] },
});
