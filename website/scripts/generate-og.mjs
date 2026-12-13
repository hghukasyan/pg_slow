import sharp from 'sharp';
import { fileURLToPath } from 'node:url';
import { dirname, join } from 'node:path';

const __dirname = dirname(fileURLToPath(import.meta.url));
const out = join(__dirname, '../public/og.png');

const svg = `<?xml version="1.0" encoding="UTF-8"?>
<svg xmlns="http://www.w3.org/2000/svg" width="1200" height="630" viewBox="0 0 1200 630">
  <defs>
    <linearGradient id="bg" x1="0" y1="0" x2="1" y2="1">
      <stop offset="0%" stop-color="#0a0e14"/>
      <stop offset="100%" stop-color="#121a24"/>
    </linearGradient>
  </defs>
  <rect width="1200" height="630" fill="url(#bg)"/>
  <g stroke="#34d399" stroke-opacity="0.06">
    ${Array.from({ length: 25 }, (_, i) => `<line x1="${i * 48}" y1="0" x2="${i * 48}" y2="630"/>`).join('')}
    ${Array.from({ length: 14 }, (_, i) => `<line x1="0" y1="${i * 48}" x2="1200" y2="${i * 48}"/>`).join('')}
  </g>
  <rect x="80" y="160" width="72" height="72" rx="14" fill="none" stroke="#34d399" stroke-width="3"/>
  <text x="100" y="208" fill="#34d399" font-family="ui-monospace,monospace" font-size="36" font-weight="700">ps</text>
  <text x="180" y="210" fill="#e8eef7" font-family="ui-sans-serif,system-ui,sans-serif" font-size="64" font-weight="700">pg_slow</text>
  <text x="80" y="300" fill="#94a3b8" font-family="ui-sans-serif,system-ui,sans-serif" font-size="32">Stop guessing. Understand slow queries.</text>
  <text x="80" y="360" fill="#64748b" font-family="ui-sans-serif,system-ui,sans-serif" font-size="22">SQL-native PostgreSQL performance investigation · Apache-2.0 · PG 14–18</text>
  <rect x="80" y="420" width="220" height="40" rx="8" fill="#34d39922" stroke="#34d39955"/>
  <text x="100" y="446" fill="#34d399" font-family="ui-monospace,monospace" font-size="18">v1.0.3 stable</text>
</svg>`;

await sharp(Buffer.from(svg)).png().toFile(out);
console.log('Wrote', out);
