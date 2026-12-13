import type { APIRoute } from 'astro';
import { releases } from '../data/releases';
import { site } from '../data/site';

export const GET: APIRoute = async ({ site: astroSite }) => {
  const origin = astroSite?.origin ?? site.url;
  const base = import.meta.env.BASE_URL.replace(/\/$/, '');
  const channelLink = `${origin}${base}/releases/`;

  const items = releases
    .map(
      (r) => `    <item>
      <title>pg_slow ${r.version}</title>
      <link>${origin}${base}/releases/</link>
      <guid isPermaLink="false">pg_slow-${r.version}</guid>
      <pubDate>${new Date(r.date).toUTCString()}</pubDate>
      <description><![CDATA[${r.title}. ${r.highlights.join(' ')}]]></description>
    </item>`,
    )
    .join('\n');

  const body = `<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0">
  <channel>
    <title>pg_slow releases</title>
    <link>${channelLink}</link>
    <description>Release history for the pg_slow PostgreSQL extension.</description>
    <language>en-us</language>
${items}
  </channel>
</rss>`;

  return new Response(body, {
    headers: {
      'Content-Type': 'application/rss+xml; charset=utf-8',
    },
  });
};
