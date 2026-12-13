// @ts-check
import { defineConfig } from 'astro/config';
import starlight from '@astrojs/starlight';
import sitemap from '@astrojs/sitemap';
import tailwindcss from '@tailwindcss/vite';

const site = process.env.SITE_URL || 'https://hghukasyan.github.io';
const base = process.env.BASE_PATH || '/pg_slow';

// https://astro.build/config
export default defineConfig({
  site,
  base,
  integrations: [
    starlight({
      title: 'pg_slow',
      description:
        'SQL-native PostgreSQL performance investigation — documentation for the pg_slow extension.',
      favicon: '/favicon.png',
      logo: {
        src: './src/assets/logo-wordmark.png',
        alt: 'pg_slow',
        replacesTitle: true,
      },
      social: [
        {
          icon: 'github',
          label: 'GitHub',
          href: 'https://github.com/hghukasyan/pg_slow',
        },
      ],
      customCss: ['./src/styles/global.css', './src/styles/starlight.css'],
      editLink: {
        baseUrl: 'https://github.com/hghukasyan/pg_slow/edit/main/website/',
      },
      lastUpdated: true,
      expressiveCode: {
        themes: ['min-light', 'min-dark'],
      },
      head: [
        {
          tag: 'script',
          content: `(function(){try{var t=localStorage.getItem('pg_slow-theme');if(t==='light'||t==='dark')document.documentElement.setAttribute('data-theme',t);else if(window.matchMedia('(prefers-color-scheme: dark)').matches)document.documentElement.setAttribute('data-theme','dark');}catch(e){}})();`,
        },
      ],
      sidebar: [
        {
          label: 'Start',
          items: [
            { label: 'Introduction', slug: 'docs' },
            { label: 'Getting Started', slug: 'docs/guides/getting-started' },
            { label: 'Installation', slug: 'docs/guides/installation' },
            { label: 'Configuration', slug: 'docs/guides/configuration' },
            { label: 'Usage', slug: 'docs/guides/usage' },
          ],
        },
        {
          label: 'Reference',
          items: [
            { label: 'SQL API', slug: 'docs/reference/api' },
            { label: 'Architecture', slug: 'docs/reference/architecture' },
            { label: 'Performance', slug: 'docs/reference/performance' },
            { label: 'Benchmarks', slug: 'docs/reference/benchmarks' },
            { label: 'Compatibility', slug: 'docs/reference/compatibility' },
            { label: 'Security', slug: 'docs/reference/security' },
            { label: 'Snapshots', slug: 'docs/reference/snapshots' },
          ],
        },
        {
          label: 'Operations',
          items: [
            { label: 'Troubleshooting', slug: 'docs/guides/troubleshooting' },
            { label: 'Known Limitations', slug: 'docs/reference/limitations' },
            { label: 'Upgrades', slug: 'docs/guides/upgrades' },
            { label: 'FAQ', slug: 'docs/guides/faq' },
          ],
        },
        {
          label: 'Project',
          items: [
            { label: 'Contributing', slug: 'docs/guides/contributing' },
            { label: 'Changelog', slug: 'docs/reference/changelog' },
          ],
        },
      ],
    }),
    sitemap(),
  ],
  vite: {
    plugins: [tailwindcss()],
  },
});
