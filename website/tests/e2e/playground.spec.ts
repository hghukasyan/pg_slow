import { test, expect } from '@playwright/test';

test.describe('playground terminal', () => {
  test('loads production report with blocking finding', async ({ page }) => {
    const errors: string[] = [];
    page.on('pageerror', (err) => errors.push(err.message));
    await page.goto('./playground/');
    await expect(page.getByRole('heading', { level: 1 })).toContainText(/simulated cluster/i);
    const out = page.locator('[data-term-scroll]');
    await expect(out).toContainText('PLAYGROUND REPORT', { timeout: 10_000 });
    await expect(out).toContainText('MULTI_LEVEL_BLOCKING_CHAIN');
    await expect(out).toContainText('PID 4821');
    await expect(out).toContainText('not a native PostgreSQL');
    expect(errors).toEqual([]);
  });

  test('executes pg_slow_investigate', async ({ page }) => {
    await page.goto('./playground/');
    await expect(page.locator('[data-term-scroll]')).toContainText('PLAYGROUND REPORT');
    const input = page.locator('[data-term-input]');
    await input.fill('SELECT * FROM pg_slow_investigate();');
    await input.press('Enter');
    await expect(page.locator('[data-term-scroll]')).toContainText('pg_slow_investigate');
    await expect(page.locator('[data-term-scroll]')).toContainText('ROOT_BLOCKER_OBSERVED');
  });

  test('unknown command errors usefully', async ({ page }) => {
    await page.goto('./playground/');
    const input = page.locator('[data-term-input]');
    await input.fill('DROP TABLE orders;');
    await input.press('Enter');
    await expect(page.locator('[data-term-scroll]')).toContainText('unsupported playground statement');
  });

  test('help and native version', async ({ page }) => {
    await page.goto('./playground/');
    const input = page.locator('[data-term-input]');
    await input.fill('help');
    await input.press('Enter');
    await expect(page.locator('[data-term-scroll]')).toContainText('pg_slow playground');
    await input.fill('SELECT version();');
    await input.press('Enter');
    await expect(page.locator('[data-term-scroll]')).toContainText('PostgreSQL 17.11');
  });

  test('healthy scenario has no significant signal', async ({ page }) => {
    await page.goto('./playground/');
    await page.locator('[data-term-scenario]').selectOption('healthy');
    await expect(page.locator('[data-term-scroll]')).toContainText('NO_SIGNIFICANT_SIGNAL_OBSERVED');
    await expect(page.locator('[data-term-scroll]')).not.toContainText('MULTI_LEVEL_BLOCKING_CHAIN');
  });

  test('queryid is consistent across ranking and report', async ({ page }) => {
    await page.goto('./playground/');
    const report = await page.locator('[data-term-scroll]').innerText();
    const id = report.match(/918273645102938/);
    expect(id).toBeTruthy();
    const input = page.locator('[data-term-input]');
    await input.fill('SELECT * FROM pg_slow(20, 5);');
    await input.press('Enter');
    await expect(page.locator('[data-term-scroll]')).toContainText('918273645102938');
  });

  test('tab completes a command', async ({ page }) => {
    await page.goto('./playground/');
    const input = page.locator('[data-term-input]');
    await input.fill('sel');
    await input.press('Tab');
    await expect(input).toHaveValue(/SELECT/i);
  });
});
