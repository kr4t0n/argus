import { defineConfig } from 'astro/config';
import sitemap from '@astrojs/sitemap';

export default defineConfig({
  site: 'https://argus.dev',
  base: process.env.ASTRO_BASE || '/',
  trailingSlash: 'ignore',
  // Keeps the space between inline elements on separate lines, which
  // Astro's default JSX rules drop.
  compressHTML: true,
  integrations: [
    sitemap(),
  ],
  build: {
    inlineStylesheets: 'auto',
  },
  vite: {
    build: {
      // Keeps -webkit- prefixes for these browsers. Astro's default
      // target, esnext, strips them.
      cssTarget: ['chrome111', 'edge111', 'firefox114', 'safari16.4', 'ios16.4'],
    },
  },
});
