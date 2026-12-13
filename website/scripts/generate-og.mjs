import sharp from 'sharp';
import { fileURLToPath } from 'node:url';
import { dirname, join } from 'node:path';

const __dirname = dirname(fileURLToPath(import.meta.url));
const out = join(__dirname, '../public/og.png');
const wordmarkPath = join(__dirname, '../src/assets/logo-wordmark.png');

const wordmark = await sharp(wordmarkPath)
  .resize({ width: 560, background: { r: 0, g: 0, b: 0, alpha: 0 } })
  .png()
  .toBuffer();

const frame = Buffer.from(`<?xml version="1.0" encoding="UTF-8"?>
<svg xmlns="http://www.w3.org/2000/svg" width="1200" height="630" viewBox="0 0 1200 630">
  <rect width="1200" height="630" fill="#F7F7F2"/>
  <rect width="1200" height="18" fill="#F4EC48"/>
  <text x="72" y="300" fill="#171917" font-family="ui-sans-serif, system-ui, sans-serif" font-size="58" font-weight="700">Your database is slow.</text>
  <rect x="68" y="328" width="420" height="74" fill="#F4EC48"/>
  <text x="72" y="384" fill="#171917" font-family="ui-sans-serif, system-ui, sans-serif" font-size="58" font-weight="700">Find out why.</text>
  <text x="72" y="490" fill="#60655B" font-family="ui-monospace, monospace" font-size="20">1.0.3 · Apache-2.0 · PostgreSQL 14–18 · SELECT * FROM pg_slow_investigate();</text>
  <text x="72" y="540" fill="#60655B" font-family="ui-monospace, monospace" font-size="18">https://hghukasyan.github.io/pg_slow/</text>
</svg>`);

await sharp(frame)
  .png()
  .composite([{ input: wordmark, left: 56, top: 56 }])
  .toFile(out);

console.log('Wrote', out);
