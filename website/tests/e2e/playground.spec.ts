import { test, expect } from '@playwright/test';

async function runSql(page: import('@playwright/test').Page, sql: string) {
  const input = page.locator('[data-term-input]');
  await input.fill(sql);
  await page.locator('[data-term-run]').click();
}

test.describe('playground', () => {
  test('loads production investigation', async ({ page }) => {
    const errors: string[] = [];
    page.on('pageerror', (err) => errors.push(err.message));
    await page.goto('./playground/');
    await expect(page.getByRole('heading', { level: 1 })).toContainText(/playground/i);
    const out = page.locator('[data-term-scroll]');
    await expect(out).toContainText('pg_slow_investigate', { timeout: 10_000 });
    await expect(out).toContainText('ROOT_BLOCKER_OBSERVED');
    await expect(out).toContainText('simulated');
    expect(errors).toEqual([]);
  });

  test('runs full playground report example', async ({ page }) => {
    await page.goto('./playground/');
    await page.locator('[data-term-example]').selectOption('report');
    const out = page.locator('[data-term-scroll]');
    await expect(out).toContainText('PLAYGROUND REPORT');
    await expect(out).toContainText('MULTI_LEVEL_BLOCKING_CHAIN');
    await expect(out).toContainText('PID 4821');
    await expect(out).toContainText('not a native PostgreSQL');
  });

  test('unknown command errors usefully', async ({ page }) => {
    await page.goto('./playground/');
    await runSql(page, 'DROP TABLE orders;');
    await expect(page.locator('[data-term-scroll]')).toContainText('unsupported playground statement');
  });

  test('help and native version', async ({ page }) => {
    await page.goto('./playground/');
    await runSql(page, 'help');
    await expect(page.locator('[data-term-scroll]')).toContainText('pg_slow playground');
    await runSql(page, 'SELECT version();');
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
    await page.locator('[data-term-example]').selectOption('report');
    await expect(page.locator('[data-term-scroll]')).toContainText('918273645102938');
    await runSql(page, 'SELECT * FROM pg_slow(20, 5);');
    await expect(page.locator('[data-term-scroll]')).toContainText('918273645102938');
  });

  test('tab completes a command', async ({ page }) => {
    await page.goto('./playground/');
    const input = page.locator('[data-term-input]');
    await input.fill('sel');
    await input.press('Tab');
    await expect(input).toHaveValue(/SELECT/i);
  });

  test('reset restores default example', async ({ page }) => {
    await page.goto('./playground/');
    await runSql(page, 'SELECT version();');
    await page.locator('[data-term-reset]').click();
    await expect(page.locator('[data-term-scroll]')).toContainText('pg_slow_investigate');
  });
});
