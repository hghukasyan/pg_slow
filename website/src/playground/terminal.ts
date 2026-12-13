import { COMMANDS, createEngine, execute, type EngineState } from './engine';
import { colorSql } from './format';
import { DEFAULT_EXAMPLE_ID, PLAYGROUND_EXAMPLES } from './examples';
import type { ScenarioId } from './types';

const HISTORY_KEY = 'pg_slow-playground-history';

function $(sel: string, root: ParentNode): HTMLElement {
  const el = root.querySelector(sel);
  if (!el) throw new Error(`missing ${sel}`);
  return el as HTMLElement;
}

function $opt<T extends Element>(sel: string, root: ParentNode): T | null {
  return root.querySelector(sel);
}

export function mountPlayground(root: HTMLElement) {
  let scenario: ScenarioId = 'production';
  let engine: EngineState = createEngine(scenario);
  let history: string[] = [];
  try {
    history = JSON.parse(localStorage.getItem(HISTORY_KEY) || '[]');
  } catch {
    history = [];
  }
  let histIdx = history.length;

  const input = $('[data-term-input]', root) as HTMLTextAreaElement;
  const scroll = $('[data-term-scroll]', root);
  const frame = $('[data-term-frame]', root);
  const scenarioSel = $('[data-term-scenario]', root) as HTMLSelectElement;
  const exampleSel = $opt<HTMLSelectElement>('[data-term-example]', root);
  const gutter = $opt<HTMLElement>('[data-term-gutter]', root);
  const highlight = $opt<HTMLElement>('[data-term-highlight]', root);
  const status = $opt<HTMLElement>('[data-term-status]', root);

  const defaultSql =
    PLAYGROUND_EXAMPLES.find((e) => e.id === DEFAULT_EXAMPLE_ID)?.sql ??
    'SELECT * FROM pg_slow_investigate();';

  function paint() {
    const val = input.value;
    const lines = val.split('\n').length;
    if (gutter) {
      gutter.textContent = Array.from({ length: lines }, (_, i) => String(i + 1)).join('\n');
    }
    if (highlight) highlight.innerHTML = colorSql(val) + (val.endsWith('\n') ? '\n' : '');
  }

  function syncScroll() {
    if (gutter) gutter.scrollTop = input.scrollTop;
    if (highlight) highlight.scrollTop = input.scrollTop;
    if (highlight) highlight.scrollLeft = input.scrollLeft;
  }

  function setStatus(msg: string) {
    if (status) status.textContent = msg;
  }

  function write(cmd: string | null, html: string, kind = 'ok', replace = true) {
    if (html === '__CLEAR__') {
      scroll.innerHTML = '';
      return;
    }
    if (replace) scroll.innerHTML = '';
    const block = document.createElement('div');
    block.className = 'block';
    if (cmd != null) {
      const p = document.createElement('div');
      p.innerHTML = `<span class="t-ok">${engine.world.datname}=#</span> <span class="t-txt">${escapeHtml(cmd)}</span>`;
      block.appendChild(p);
    }
    const out = document.createElement('div');
    out.className = kind === 'error' ? 't-err' : '';
    const sim = `<span class="t-dim">simulated · db=${engine.world.datname} · pg_slow ${engine.world.extension_version} · not a live database</span>\n`;
    out.innerHTML = sim + html;
    block.appendChild(out);
    scroll.appendChild(block);
    scroll.scrollTop = 0;
  }

  function run(raw: string, echo = true) {
    const text = raw.replace(/\s+$/, '');
    if (!text) return;
    if (text !== history[history.length - 1]) {
      history.push(text);
      if (history.length > 80) history.shift();
      try {
        localStorage.setItem(HISTORY_KEY, JSON.stringify(history));
      } catch {
        /* ignore */
      }
    }
    histIdx = history.length;
    const started = performance.now();
    const res = execute(engine, text);
    if (res.html === '__CLEAR__') {
      write(null, '__CLEAR__');
      return;
    }
    let html = res.html;
    if (engine.timing) {
      html += `\n<span class="t-dim">Playground render: ${(performance.now() - started).toFixed(1)} ms (not PostgreSQL execution)</span>`;
    }
    write(echo ? text : null, html, res.kind, true);
    const note =
      text.trim().toLowerCase() === 'report'
        ? 'Playground aggregator — not a native PostgreSQL or pg_slow command. Simulated.'
        : `Simulated ${engine.world.datname} · pg_slow ${engine.world.extension_version} · not a live database`;
    setStatus(note);
  }

  function complete(prefix: string): string | null {
    const p = prefix.trim().toLowerCase();
    if (!p) return COMMANDS[0] ?? null;
    const hits = COMMANDS.filter((c) => c.toLowerCase().startsWith(p) || c.toLowerCase().includes(p));
    return hits[0] ?? null;
  }

  function loadExample(id: string) {
    const ex = PLAYGROUND_EXAMPLES.find((e) => e.id === id) ?? PLAYGROUND_EXAMPLES[0];
    if (!ex) return;
    input.value = ex.sql;
    paint();
    run(ex.sql, true);
  }

  input.addEventListener('keydown', (ev) => {
    if (ev.key === 'Enter' && (ev.metaKey || ev.ctrlKey)) {
      ev.preventDefault();
      run(input.value);
      return;
    }
    if (ev.key === 'Tab') {
      ev.preventDefault();
      const c = complete(input.value);
      if (c) {
        input.value = c;
        paint();
      }
      return;
    }
    if (ev.key === 'ArrowUp' && ev.altKey) {
      ev.preventDefault();
      if (!history.length) return;
      histIdx = Math.max(0, histIdx - 1);
      input.value = history[histIdx] ?? '';
      paint();
      return;
    }
    if (ev.key === 'ArrowDown' && ev.altKey) {
      ev.preventDefault();
      histIdx = Math.min(history.length, histIdx + 1);
      input.value = history[histIdx] ?? '';
      paint();
      return;
    }
    if (ev.key === 'l' && ev.ctrlKey) {
      ev.preventDefault();
      scroll.innerHTML = '';
      return;
    }
  });

  input.addEventListener('input', () => {
    paint();
  });
  input.addEventListener('scroll', syncScroll);

  scroll.addEventListener('click', (ev) => {
    const t = ev.target as HTMLElement;
    const runEl = t.closest('[data-run]') as HTMLElement | null;
    if (runEl?.dataset.run) {
      input.value = runEl.dataset.run;
      paint();
      run(runEl.dataset.run);
      return;
    }
    const fold = t.closest('[data-fold]') as HTMLElement | null;
    if (fold) {
      const sec = fold.closest('.term-sec');
      sec?.classList.toggle('is-folded');
      fold.textContent = sec?.classList.contains('is-folded') ? 'open' : 'fold';
      return;
    }
    const copySec = t.closest('[data-copy-sec]') as HTMLElement | null;
    if (copySec) {
      const sec = copySec.closest('.term-sec');
      void navigator.clipboard.writeText(sec?.textContent ?? '');
    }
  });

  scenarioSel.addEventListener('change', () => {
    scenario = scenarioSel.value as ScenarioId;
    engine = createEngine(scenario);
    run(input.value || defaultSql, true);
  });

  exampleSel?.addEventListener('change', () => {
    loadExample(exampleSel.value);
  });

  $('[data-term-run]', root).addEventListener('click', () => run(input.value));
  $('[data-term-reset]', root).addEventListener('click', () => {
    if (exampleSel) exampleSel.value = DEFAULT_EXAMPLE_ID;
    input.value = defaultSql;
    paint();
    run(defaultSql, true);
  });
  $('[data-term-copy]', root).addEventListener('click', async () => {
    try {
      await navigator.clipboard.writeText(scroll.innerText);
    } catch {
      /* ignore */
    }
  });

  $opt<HTMLElement>('[data-term-export-txt]', root)?.addEventListener('click', () => {
    download('pg_slow-playground.txt', scroll.innerText, 'text/plain');
  });
  $opt<HTMLElement>('[data-term-export-json]', root)?.addEventListener('click', () => {
    download(
      'pg_slow-playground.json',
      JSON.stringify(
        {
          playground: true,
          note: 'Simulated world. report is a playground aggregator, not a native command.',
          scenario: engine.world.scenario,
          sql: input.value,
          extension_version: engine.world.extension_version,
          findings: engine.world.findings,
        },
        null,
        2,
      ),
      'application/json',
    );
  });
  $opt<HTMLElement>('[data-term-full]', root)?.addEventListener('click', () => {
    frame.classList.toggle('is-full');
  });
  $opt<HTMLInputElement>('[data-term-search]', root)?.addEventListener('input', (ev) => {
    const q = (ev.target as HTMLInputElement).value.trim().toLowerCase();
    scroll.querySelectorAll('.block').forEach((b) => {
      const hit = !q || (b.textContent || '').toLowerCase().includes(q);
      (b as HTMLElement).style.display = hit ? '' : 'none';
    });
  });

  document.addEventListener('keydown', (ev) => {
    if (ev.key === 'Escape' && frame.classList.contains('is-full')) {
      frame.classList.remove('is-full');
    }
  });

  input.value = defaultSql;
  paint();
  run(defaultSql, true);
  input.focus();
}

/** @deprecated alias */
export const mountTerminal = mountPlayground;

function escapeHtml(s: string): string {
  return s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
}

function download(name: string, body: string, type: string) {
  const blob = new Blob([body], { type });
  const url = URL.createObjectURL(blob);
  const a = document.createElement('a');
  a.href = url;
  a.download = name;
  a.click();
  URL.revokeObjectURL(url);
}
