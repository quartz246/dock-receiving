import { defineConfig } from 'vite';
export default defineConfig({
  // three pages, one app: receiving (index), paperwork (office), and the print station
  build: { rollupOptions: { input: { main: 'index.html', office: 'office.html', print: 'print.html' } } },
  preview: { allowedHosts: ['firebase.viaboxwarehouse.com'] },
  server: { allowedHosts: ['firebase.viaboxwarehouse.com'] },
});
