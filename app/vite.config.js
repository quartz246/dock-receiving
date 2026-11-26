import { defineConfig } from 'vite';
export default defineConfig({
  preview: { allowedHosts: ['firebase.viaboxwarehouse.com'] },
  server: { allowedHosts: ['firebase.viaboxwarehouse.com'] },
});
