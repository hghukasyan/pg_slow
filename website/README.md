# pg_slow website

Live site: [https://hghukasyan.github.io/pg_slow/](https://hghukasyan.github.io/pg_slow/)

Marketing site and documentation for [pg_slow](https://github.com/hghukasyan/pg_slow), built with Astro, Starlight, Tailwind CSS, and TypeScript.

## Local development

```sh
cd website
npm install
npm run dev
```

Open the URL printed by Astro (default `http://localhost:4321/pg_slow/`).

## Production build

```sh
cd website
npm run build
npm run preview
```

Environment variables:

| Variable | Default | Purpose |
|---|---|---|
| `SITE_URL` | `https://hghukasyan.github.io` | Absolute site origin for canonical URLs / sitemap |
| `BASE_PATH` | `/pg_slow` | Astro `base` (GitHub project Pages). Use `/` for a custom domain at the apex |

Example custom domain build:

```sh
SITE_URL=https://example.com BASE_PATH=/ npm run build
```

## Checks and tests

```sh
npm run check      # Astro / TypeScript
npm test           # Playwright (builds preview via webServer)
npm run screenshots
```

Screenshots land in `test-results/screenshots/`.

## GitHub Pages

1. Repository **Settings → Pages**: Source = **GitHub Actions**.
2. Ensure the `Website` workflow (`.github/workflows/website.yml`) can run with `pages: write` and `id-token: write`.
3. Pushes to `main` that touch `website/` build the site and deploy it to GitHub Pages. Pull requests build and test only.

Custom domain:

1. Build with `BASE_PATH=/` and your `SITE_URL`.
2. Add a `CNAME` file under `website/public/` (or configure the custom domain in Pages settings).
3. Point DNS per GitHub’s custom domain docs.

## Content rules

- Repository docs and SQL are the source of truth.
- Do not invent benchmarks, platforms, or production claims.
- Keep the extension implementation untouched; only `website/` (and the website workflow) should change for site work.
