import sharp from 'sharp';
import { fileURLToPath } from 'node:url';
import { dirname, join } from 'node:path';

const __dirname = dirname(fileURLToPath(import.meta.url));
const out = join(__dirname, '../public/og.png');

const svg = `<?xml version="1.0" encoding="UTF-8"?>
<svg xmlns="http://www.w3.org/2000/svg" width="1200" height="630" viewBox="0 0 1200 630">
  <rect width="1200" height="630" fill="#F4F3EB"/>
  <g fill="none" stroke="#26392D" stroke-width="1.2">
    <ellipse cx="900" cy="315" rx="280" ry="160" opacity="0.25"/>
    <ellipse cx="900" cy="315" rx="200" ry="110" opacity="0.4"/>
    <ellipse cx="900" cy="315" rx="120" ry="60" opacity="0.55"/>
    <ellipse cx="900" cy="315" rx="50" ry="22"/>
  </g>
  <circle cx="980" cy="230" r="7" fill="#A65B3C"/>
  <text x="72" y="220" fill="#26392D" font-family="Georgia, serif" font-size="28">pg_slow</text>
  <text x="72" y="320" fill="#26392D" font-family="Georgia, serif" font-size="54">Find the reason behind</text>
  <text x="72" y="388" fill="#242724" font-family="Georgia, serif" font-size="54" font-style="italic">a slow database.</text>
  <text x="72" y="470" fill="#6B736C" font-family="ui-monospace, monospace" font-size="18">1.0.3 · Apache-2.0 · PostgreSQL 14–18</text>
</svg>`;

await sharp(Buffer.from(svg)).png().toFile(out);
console.log('Wrote', out);
