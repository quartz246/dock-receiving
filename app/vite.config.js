import { defineConfig } from 'vite';
export default defineConfig({
  // one app: the front page (index), receiving, paperwork (office), and the print station
  build: { rollupOptions: { input: { main: 'index.html', receiving: 'receiving.html', office: 'office.html', print: 'print.html' } } },
  preview: { allowedHosts: ['firebase.viaboxwarehouse.com'] },
  server: { allowedHosts: ['firebase.viaboxwarehouse.com'] },
});
