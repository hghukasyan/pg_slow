import { COMMANDS, createEngine, execute, type EngineState } from './engine';
import type { ScenarioId } from './types';

const HISTORY_KEY = 'pg_slow-playground-history';

function $(sel: string, root: ParentNode = document): HTMLElement {
  const el = root.querySelector(sel);
  if (!el) throw new Error(`missing ${sel}`);
  return el as HTMLElement;
}

export function mountTerminal(root: HTMLElement) {
  let scenario: ScenarioId = 'production';
  let engine: EngineState = createEngine(scenario);
  let history: string[] = [];
  try {
    history = JSON.parse(localStorage.getItem(HISTORY_KEY) || '[]');
  } catch {
    history = [];
  }
  let histIdx = history.length;

  const scroll = $('[data-term-scroll]', root);
  const input = $('[data-term-input]', root) as HTMLTextAreaElement;
  const suggest = $('[data-term-suggest]', root);
  const frame = $('[data-term-frame]', root);
  const scenarioSel = $('[data-term-scenario]', root) as HTMLSelectElement;
  const prompt = $('[data-term-prompt]', root);

  function write(cmd: string | null, html: string, kind = 'ok') {
    if (html === '__CLEAR__') {
      scroll.innerHTML = '';
      return;
    }
    const block = document.createElement('div');
    block.className = 'block';
    if (cmd != null) {
      const p = document.createElement('div');
      p.innerHTML = `<span class="t-ok">${engine.world.datname}=#</span> <span class="t-txt">${escapeHtml(cmd)}</span>`;
      block.appendChild(p);
    }
    const out = document.createElement('div');
    out.className = kind === 'error' ? 't-err' : '';
    out.innerHTML = html;
    block.appendChild(out);
    scroll.appendChild(block);
    block.scrollIntoView({ block: 'start', inline: 'nearest' });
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
      banner();
      return;
    }
    let html = res.html;
    if (engine.timing) {
      html += `\n<span class="t-dim">Playground render: ${(performance.now() - started).toFixed(1)} ms (not PostgreSQL execution)</span>`;
    }
    write(echo ? text : null, html, res.kind);
  }

  function banner() {
    write(
      null,
      [
        `<span class="t-dim">simulated ${engine.world.postgres_version.split(' on')[0]}  pg_slow ${engine.world.extension_version}  db=${engine.world.datname}</span>`,
        `<span class="t-head">${escapeHtml(engine.world.label)}</span>`,
        `<span class="t-dim">${engine.world.sessions.length} sessions · ${engine.world.statements.length} fingerprints · ${engine.world.relations.length} relations · not a live cluster</span>`,
        `<span class="t-dim">Type report for the aggregated playground document, or SELECT * FROM pg_slow_investigate();</span>`,
      ].join('\n'),
    );
  }

  function complete(prefix: string): string | null {
    const p = prefix.trim().toLowerCase();
    if (!p) return COMMANDS[0] ?? null;
    const hits = COMMANDS.filter((c) => c.toLowerCase().startsWith(p) || c.toLowerCase().includes(p));
    return hits[0] ?? null;
  }

  function renderSuggest(q: string) {
    const p = q.trim().toLowerCase();
    if (!p) {
      suggest.innerHTML = '';
      return;
    }
    const hits = COMMANDS.filter((c) => c.toLowerCase().includes(p)).slice(0, 8);
    suggest.innerHTML = hits
      .map((c) => `<button type="button" data-fill="${escapeAttr(c)}">${escapeHtml(c)}</button>`)
      .join('');
  }

  input.addEventListener('keydown', (ev) => {
    if (ev.key === 'Enter' && !ev.shiftKey) {
      ev.preventDefault();
      run(input.value);
      input.value = '';
      renderSuggest('');
      return;
    }
    if (ev.key === 'Tab') {
      ev.preventDefault();
      const c = complete(input.value);
      if (c) input.value = c;
      return;
    }
    if (ev.key === 'ArrowUp') {
      ev.preventDefault();
      if (!history.length) return;
      histIdx = Math.max(0, histIdx - 1);
      input.value = history[histIdx] ?? '';
      return;
    }
    if (ev.key === 'ArrowDown') {
      ev.preventDefault();
      histIdx = Math.min(history.length, histIdx + 1);
      input.value = history[histIdx] ?? '';
      return;
    }
    if (ev.key === 'l' && ev.ctrlKey) {
      ev.preventDefault();
      scroll.innerHTML = '';
      banner();
      return;
    }
    if (ev.key === 'c' && ev.ctrlKey) {
      ev.preventDefault();
      input.value = '';
      write(null, `<span class="t-dim">^C</span>`);
      return;
    }
    if (ev.key === 'f' && (ev.metaKey || ev.ctrlKey) && !ev.shiftKey) {
      // allow native find in output
    }
  });

  input.addEventListener('input', () => {
    input.style.height = 'auto';
    input.style.height = `${Math.min(input.scrollHeight, 140)}px`;
    renderSuggest(input.value);
  });

  suggest.addEventListener('click', (ev) => {
    const t = ev.target as HTMLElement;
    const fill = t.getAttribute('data-fill');
    if (!fill) return;
    run(fill);
    input.value = '';
    renderSuggest('');
    input.focus();
  });

  scroll.addEventListener('click', (ev) => {
    const t = ev.target as HTMLElement;
    const runEl = t.closest('[data-run]') as HTMLElement | null;
    if (runEl?.dataset.run) {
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
    prompt.textContent = `${engine.world.datname}=#`;
    scroll.innerHTML = '';
    banner();
    run('report', true);
  });

  $('[data-term-clear]', root).addEventListener('click', () => {
    scroll.innerHTML = '';
    banner();
  });

  $('[data-term-copy]', root).addEventListener('click', async () => {
    try {
      await navigator.clipboard.writeText(scroll.innerText);
    } catch {
      /* ignore */
    }
  });

  $('[data-term-export-txt]', root).addEventListener('click', () => {
    download('pg_slow-playground.txt', scroll.innerText, 'text/plain');
  });

  $('[data-term-export-json]', root).addEventListener('click', () => {
    const payload = {
      playground: true,
      note: 'Simulated world. report is a playground aggregator, not a native command.',
      scenario: engine.world.scenario,
      extension_version: engine.world.extension_version,
      findings: engine.world.findings,
      statement_count: engine.world.statements.length,
      session_count: engine.world.sessions.length,
    };
    download('pg_slow-playground.json', JSON.stringify(payload, null, 2), 'application/json');
  });

  $('[data-term-full]', root).addEventListener('click', () => {
    frame.classList.toggle('is-full');
  });

  $('[data-term-search]', root).addEventListener('input', (ev) => {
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

  prompt.textContent = `${engine.world.datname}=#`;
  banner();
  run('report', true);
  renderSuggest('');
  input.focus();

}

function escapeHtml(s: string): string {
  return s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
}

function escapeAttr(s: string): string {
  return escapeHtml(s).replace(/"/g, '&quot;');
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
