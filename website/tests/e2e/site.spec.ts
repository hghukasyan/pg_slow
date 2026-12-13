import { test, expect } from '@playwright/test';

test.describe('pg_slow website', () => {
  test('home loads without console errors', async ({ page }) => {
    const errors: string[] = [];
    page.on('pageerror', (err) => errors.push(err.message));
    page.on('console', (msg) => {
      if (msg.type() === 'error') errors.push(msg.text());
    });

    await page.goto('./');
    await expect(page.getByRole('heading', { level: 1 })).toContainText('pg_slow');
    expect(errors.filter((e) => !e.includes('favicon'))).toEqual([]);
  });

  test('homepage playground shows simulated investigation', async ({ page }) => {
    await page.goto('./');
    const out = page.locator('[data-term-scroll]');
    await expect(out).toContainText('pg_slow_investigate', { timeout: 10_000 });
    await expect(out).toContainText('ROOT_BLOCKER_OBSERVED');
    await expect(page.getByText('simulated', { exact: false }).first()).toBeVisible();
  });

  test('primary navigation links resolve', async ({ page }) => {
    await page.goto('./');
    const paths = ['features/', 'architecture/', 'benchmarks/', 'docs/', 'releases/', 'roadmap/', 'about/', 'playground/'];
    for (const path of paths) {
      const res = await page.request.get(path);
      expect(res.ok(), path).toBeTruthy();
    }
  });

  test('theme toggle switches data-theme', async ({ page }) => {
    await page.goto('./');
    const html = page.locator('html');
    const before = await html.getAttribute('data-theme');
    await page.getByRole('button', { name: /toggle color theme/i }).click();
    const after = await html.getAttribute('data-theme');
    expect(after).not.toEqual(before);
    expect(['dark', 'light']).toContain(after);
  });

  test('copy-to-clipboard on install command', async ({ page, context }) => {
    await context.grantPermissions(['clipboard-read', 'clipboard-write']);
    await page.goto('./');
    const copyBtn = page.locator('.copy-btn').first();
    await copyBtn.click();
    await expect(copyBtn.locator('.copy-label')).toHaveText(/Copied/i, { timeout: 3000 });
  });

  test('SQL specimen is present', async ({ page }) => {
    await page.goto('./#playground');
    await expect(page.getByText('SELECT * FROM pg_slow_investigate()').first()).toBeVisible();
  });

  test('docs search UI is present', async ({ page }) => {
    await page.goto('./docs/');
    await expect(page.getByRole('heading', { level: 1 })).toBeVisible();
    const count = await page.locator('button').filter({ hasText: /Search/i }).count();
    const hasShortcut = await page.locator('button[aria-label*="Search" i], button[data-open-modal]').count();
    expect(count + hasShortcut).toBeGreaterThan(0);
  });

  test('404 page renders', async ({ page }) => {
    const res = await page.goto('./404/');
    await page.waitForLoadState('domcontentloaded');
    expect(res?.ok() || res?.status() === 404).toBeTruthy();
    await expect(page.getByRole('heading', { level: 1 })).toContainText(/404|not found/i);
  });

  test('base path assets resolve', async ({ page }) => {
    const favicon = await page.request.get('./favicon.svg');
    expect(favicon.ok()).toBeTruthy();
    const robots = await page.request.get('./robots.txt');
    expect(robots.ok()).toBeTruthy();
  });
});
