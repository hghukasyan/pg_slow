import { test } from '@playwright/test';
import { mkdirSync } from 'node:fs';
import { join } from 'node:path';

const outDir = join(process.cwd(), 'test-results', 'screenshots');

const viewports = [
  { name: 'desktop-1440', width: 1440, height: 900 },
  { name: 'desktop-1920', width: 1920, height: 1080 },
  { name: 'tablet-768', width: 768, height: 1024 },
  { name: 'mobile-390', width: 390, height: 844 },
];

test.describe('screenshots', () => {
  test.beforeAll(() => {
    mkdirSync(outDir, { recursive: true });
  });

  for (const vp of viewports) {
    test(`home ${vp.name}`, async ({ page }) => {
      await page.setViewportSize({ width: vp.width, height: vp.height });
      await page.goto('./');
      await page.waitForTimeout(800);
      await page.screenshot({
        path: join(outDir, `home-${vp.name}.png`),
        fullPage: true,
      });
    });
  }

  test('docs desktop-1440', async ({ page }) => {
    await page.setViewportSize({ width: 1440, height: 900 });
    await page.goto('./docs/');
    await page.waitForTimeout(500);
    await page.screenshot({
      path: join(outDir, 'docs-desktop-1440.png'),
      fullPage: true,
    });
  });
});
