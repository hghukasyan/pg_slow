export type Tone =
  | 'dim'
  | 'txt'
  | 'kw'
  | 'id'
  | 'num'
  | 'head'
  | 'hi'
  | 'med'
  | 'lo'
  | 'ok'
  | 'err'
  | 'sep';

export function esc(s: string): string {
  return s
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;');
}

export function span(tone: Tone, s: string): string {
  return `<span class="t-${tone}">${esc(s)}</span>`;
}

export function sep(width = 92, ch = '─'): string {
  return span('sep', ch.repeat(width));
}

export function section(n: string, title: string): string {
  return [
    '',
    span('sep', `── ${n}  ${'─'.repeat(Math.max(8, 86 - n.length))}──`),
    span('head', title),
  ].join('\n');
}

export function kv(rows: Array<[string, string]>, keyWidth = 28): string {
  return rows
    .map(([k, v]) => `${span('dim', k.padEnd(keyWidth))} ${v}`)
    .join('\n');
}

export type Align = 'l' | 'r';

export function table(
  headers: string[],
  rows: Array<Array<string | number | null | undefined>>,
  opts?: { align?: Align[]; tones?: Array<(cell: string, col: number, row: number) => Tone | null> },
): string {
  const align = opts?.align ?? headers.map(() => 'l' as Align);
  const strRows = rows.map((r) =>
    r.map((c) => (c == null || c === '' ? 'NULL' : String(c))),
  );
  const widths = headers.map((h, i) =>
    Math.max(h.length, ...strRows.map((r) => (r[i] ?? '').length), 3),
  );

  const fmt = (cells: string[], rowIdx: number, isHead: boolean) =>
    cells
      .map((c, i) => {
        const pad = align[i] === 'r' ? c.padStart(widths[i]) : c.padEnd(widths[i]);
        if (isHead) return span('dim', pad);
        const tone = opts?.tones?.[i]?.(c, i, rowIdx);
        return tone ? span(tone, pad) : span(c === 'NULL' ? 'dim' : 'txt', pad);
      })
      .join('  ');

  const rule = span('sep', widths.map((w) => '─'.repeat(w)).join('  '));
  return [fmt(headers, -1, true), rule, ...strRows.map((r, i) => fmt(r, i, false))].join('\n');
}

export function bar(pct: number, width = 18): string {
  const n = Math.max(0, Math.min(width, Math.round((pct / 100) * width)));
  return span('lo', '█'.repeat(n)) + span('sep', '░'.repeat(width - n));
}

export function colorSql(sql: string): string {
  const keywords =
    /^(SELECT|FROM|WHERE|AND|OR|JOIN|LEFT|RIGHT|INNER|OUTER|ON|GROUP|BY|ORDER|LIMIT|INSERT|INTO|VALUES|UPDATE|SET|DELETE|WITH|AS|CASE|WHEN|THEN|ELSE|END|NULL|NOT|IN|EXISTS|BETWEEN|LIKE|ILIKE|RETURNING|DISTINCT|HAVING|UNION|ALL|TRUE|FALSE)$/i;
  return sql
    .split(/(\s+|,|\(|\))/g)
    .map((tok) => {
      if (!tok) return '';
      if (keywords.test(tok)) return span('kw', tok.toUpperCase());
      if (/^\d+(\.\d+)?$/.test(tok)) return span('num', tok);
      return span('id', tok);
    })
    .join('');
}

export function fmtNum(n: number, digits = 1): string {
  if (!Number.isFinite(n)) return 'NULL';
  if (Math.abs(n) >= 1_000_000) return `${(n / 1_000_000).toFixed(2)}m`;
  if (Math.abs(n) >= 10_000) return `${Math.round(n).toLocaleString('en-US')}`;
  return n.toFixed(digits).replace(/\.0$/, '');
}

export function fmtMs(n: number): string {
  if (n >= 60_000) return `${(n / 60_000).toFixed(1)} min`;
  if (n >= 1000) return `${(n / 1000).toFixed(2)} s`;
  return `${n.toFixed(1)} ms`;
}

export function fmtBytes(n: number): string {
  if (n >= 1 << 30) return `${(n / (1 << 30)).toFixed(1)} GB`;
  if (n >= 1 << 20) return `${(n / (1 << 20)).toFixed(1)} MB`;
  if (n >= 1 << 10) return `${(n / (1 << 10)).toFixed(1)} kB`;
  return `${n} B`;
}

export function priorityTone(p: string): Tone {
  if (p === 'CRITICAL' || p === 'HIGH') return 'hi';
  if (p === 'MEDIUM') return 'med';
  if (p === 'INFO') return 'lo';
  return 'txt';
}

export function asciiPct(delta: number): string {
  const sign = delta > 0 ? '+' : '';
  const s = `${sign}${delta.toFixed(1)}%`;
  if (delta > 5) return span('hi', s);
  if (delta < -5) return span('ok', s);
  return span('med', s);
}
