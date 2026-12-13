import sharp from 'sharp';
import { fileURLToPath } from 'node:url';
import { dirname, join } from 'node:path';

const __dirname = dirname(fileURLToPath(import.meta.url));
const out = join(__dirname, '../public/og.png');

const svg = `<?xml version="1.0" encoding="UTF-8"?>
<svg xmlns="http://www.w3.org/2000/svg" width="1200" height="630" viewBox="0 0 1200 630">
  <rect width="1200" height="630" fill="#F7F7F2"/>
  <rect width="1200" height="18" fill="#F4EC48"/>
  <rect x="72" y="88" width="36" height="36" fill="none" stroke="#171917" stroke-width="3"/>
  <rect x="80" y="96" width="20" height="20" fill="none" stroke="#171917" stroke-width="2.4"/>
  <rect x="86" y="102" width="8" height="8" fill="#F4EC48" stroke="#171917" stroke-width="1.6"/>
  <text x="124" y="114" fill="#171917" font-family="ui-sans-serif, system-ui, sans-serif" font-size="28" font-weight="600">pg_slow</text>
  <text x="72" y="280" fill="#171917" font-family="ui-sans-serif, system-ui, sans-serif" font-size="64" font-weight="700">Your database is slow.</text>
  <rect x="68" y="308" width="420" height="78" fill="#F4EC48"/>
  <text x="72" y="368" fill="#171917" font-family="ui-sans-serif, system-ui, sans-serif" font-size="64" font-weight="700">Find out why.</text>
  <text x="72" y="470" fill="#60655B" font-family="ui-monospace, monospace" font-size="20">1.0.3 · Apache-2.0 · PostgreSQL 14–18 · SELECT * FROM pg_slow_investigate();</text>
</svg>`;

await sharp(Buffer.from(svg)).png().toFile(out);
console.log('Wrote', out);
