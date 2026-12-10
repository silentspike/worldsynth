import { svelte } from '@sveltejs/vite-plugin-svelte';
import path from 'node:path';
import { defineConfig } from 'vite';
import { layoutSavePlugin } from './vite-plugin-layout-save';

export default defineConfig({
  plugins: [svelte(), layoutSavePlugin()],
  resolve: {
    alias: {
      $lib: path.resolve('./src/lib'),
    },
  },
  server: {
    port: 5173,
  },
  base: './',
  build: {
    outDir: 'dist',
  },
});
