import sharp from 'sharp';
import { fileURLToPath } from 'node:url';
import { dirname, join } from 'node:path';

const __dirname = dirname(fileURLToPath(import.meta.url));
const out = join(__dirname, '../public/og.png');

const svg = `<?xml version="1.0" encoding="UTF-8"?>
<svg xmlns="http://www.w3.org/2000/svg" width="1200" height="630" viewBox="0 0 1200 630">
  <rect width="1200" height="630" fill="#f6f8fa"/>
  <rect x="0" y="0" width="8" height="630" fill="#336791"/>
  <text x="72" y="240" fill="#336791" font-family="ui-monospace, SFMono-Regular, Menlo, monospace" font-size="28">pg_slow</text>
  <text x="72" y="330" fill="#1f2328" font-family="ui-monospace, SFMono-Regular, Menlo, monospace" font-size="42">SQL-native PostgreSQL</text>
  <text x="72" y="388" fill="#1f2328" font-family="ui-monospace, SFMono-Regular, Menlo, monospace" font-size="42">performance investigation</text>
  <text x="72" y="470" fill="#656d76" font-family="ui-monospace, SFMono-Regular, Menlo, monospace" font-size="18">1.0.3 · Apache-2.0 · PostgreSQL 14–18 · SELECT * FROM pg_slow_investigate();</text>
</svg>`;

await sharp(Buffer.from(svg)).png().toFile(out);
console.log('Wrote', out);
