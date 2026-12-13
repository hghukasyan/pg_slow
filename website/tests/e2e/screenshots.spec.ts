import { test } from '@playwright/test';
import { mkdirSync } from 'node:fs';
import { join } from 'node:path';

const outDir = join(process.cwd(), 'test-results', 'screenshots');

const viewports = [
  { name: 'desktop-1920', width: 1920, height: 1080 },
  { name: 'desktop-1440', width: 1440, height: 900 },
  { name: 'laptop-1024', width: 1024, height: 768 },
  { name: 'tablet-768', width: 768, height: 1024 },
  { name: 'mobile-390', width: 390, height: 844 },
];

test.describe('screenshots', () => {
  test.beforeAll(() => {
    mkdirSync(outDir, { recursive: true });
  });

  for (const vp of viewports) {
    test(`home ${vp.name}`, async ({ page }) => {
      await page.addInitScript(() => localStorage.setItem('pg_slow-theme', 'light'));
      await page.setViewportSize({ width: vp.width, height: vp.height });
      await page.goto('./');
      await page.waitForTimeout(400);
      await page.screenshot({
        path: join(outDir, `home-${vp.name}.png`),
        fullPage: true,
      });
      await page.screenshot({
        path: join(outDir, `home-viewport-${vp.name}.png`),
      });
    });
  }

  test('playground desktop-1440', async ({ page }) => {
    await page.addInitScript(() => localStorage.setItem('pg_slow-theme', 'light'));
    await page.setViewportSize({ width: 1440, height: 900 });
    await page.goto('./playground/');
    await page.locator('[data-term-scroll]').waitFor();
    await page.waitForTimeout(600);
    await page.screenshot({
      path: join(outDir, 'playground-desktop-1440.png'),
      fullPage: true,
    });
  });

  test('docs desktop-1440', async ({ page }) => {
    await page.addInitScript(() => localStorage.setItem('pg_slow-theme', 'light'));
    await page.setViewportSize({ width: 1440, height: 900 });
    await page.goto('./docs/');
    await page.waitForTimeout(400);
    await page.screenshot({
      path: join(outDir, 'docs-desktop-1440.png'),
      fullPage: true,
    });
  });
});
