'use strict';
(() => {
  const post = (msg) => { try { window.webkit.messageHandlers.ask.postMessage(msg); } catch (_) {} };
  const $ = (id) => document.getElementById(id);
  const esc = (s) => String(s).replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));

  // ---------------------------------------------------------------- Markdown
  // The height of the strip along the window's top where a press moves the window. The app gives it (DragStrip).
  const STRIP = window.AskStrip || 20;
  const md = window.markdownit({ html: false, linkify: true, breaks: true, typographer: false });
  md.linkify.set({ fuzzyLink: false, fuzzyEmail: false });

  // Bold and italics beside Chinese, Japanese or Korean text. CommonMark decides whether ** may open or close from
  // the characters around it, with spaces between words in mind: in "**提示：**中间" the closing ** has punctuation
  // before it and a letter after it, so it is not taken as a closer and the asterisks stay on screen. Here a CJK
  // character beside the asterisks, or full-width punctuation just inside them, counts like a space would. This
  // only ever lets more markers pair up.
  {
    const scan = md.inline.State.prototype.scanDelims;
    const { isWhiteSpace, isPunctChar, isMdAsciiPunct } = md.utils;
    const cjk = (c) => (c >= 0x3040 && c <= 0x30ff) || (c >= 0x3400 && c <= 0x4dbf) || (c >= 0x4e00 && c <= 0x9fff) ||
      (c >= 0xac00 && c <= 0xd7af) || (c >= 0xf900 && c <= 0xfaff) || (c >= 0x20000 && c <= 0x3134f);
    const wide = (c) => (c >= 0x3000 && c <= 0x303f) || (c >= 0xff00 && c <= 0xffef);
    const punct = (c) => isMdAsciiPunct(c) || isPunctChar(String.fromCodePoint(c));
    md.inline.State.prototype.scanDelims = function (start, canSplitWord) {
      const r = scan.call(this, start, canSplitWord);
      // Bold only: a lone * beside full-width brackets is more often a multiplication sign than italics.
      if (this.src.charCodeAt(start) !== 0x2a || r.length < 2) return r;
      const before = Array.from(this.src.slice(Math.max(0, start - 2), start)).pop();
      const last = before ? before.codePointAt(0) : 0x20;
      const end = start + r.length;
      const next = end < this.posMax ? this.src.codePointAt(end) : 0x20;
      const lastSpace = isWhiteSpace(last), nextSpace = isWhiteSpace(next);
      const lastPunct = punct(last), nextPunct = punct(next);
      if (!r.can_open && !nextSpace && nextPunct && (cjk(last) || wide(next))) r.can_open = true;
      if (!r.can_close && !lastSpace && lastPunct && (cjk(next) || wide(last))) r.can_close = true;
      return r;
    };
  }

  // Math: \( \) and \[ \] (preferred), $$ $$, and strict $ $.
  const mathCache = new Map();
  function renderMath(tex, display) {
    const key = (display ? 'D' : 'I') + tex;
    let html = mathCache.get(key);
    if (html === undefined) {
      try {
        html = katex.renderToString(tex, { displayMode: display, throwOnError: false, strict: 'ignore', trust: false, output: 'htmlAndMathml' });
      } catch (_) {
        html = '<code>' + esc(tex) + '</code>';
      }
      if (mathCache.size > 2000) mathCache.clear();
      mathCache.set(key, html);
    }
    return html;
  }

  md.inline.ruler.before('escape', 'math_inline', (state, silent) => {
    const src = state.src, pos = state.pos, max = state.posMax;
    const ch = src.charCodeAt(pos);
    if (ch === 0x5c /* \ */) {
      const next = src[pos + 1];
      if (next !== '(' && next !== '[') return false;
      const close = next === '(' ? '\\)' : '\\]';
      const end = src.indexOf(close, pos + 2);
      if (end < 0 || end + 2 > max) return false;
      if (!silent) {
        const t = state.push('math_inline', 'math', 0);
        t.content = src.slice(pos + 2, end);
        t.markup = next === '(' ? 'i' : 'd';
      }
      state.pos = end + 2;
      return true;
    }
    if (ch !== 0x24 /* $ */) return false;
    if (src[pos + 1] === '$') {
      const end = src.indexOf('$$', pos + 2);
      if (end < 0 || end + 2 > max || end === pos + 2) return false;
      if (!silent) {
        const t = state.push('math_inline', 'math', 0);
        t.content = src.slice(pos + 2, end);
        t.markup = 'd';
      }
      state.pos = end + 2;
      return true;
    }
    // Single dollar: not "$5", not "$ x", closing not followed by a digit.
    const after = src[pos + 1];
    if (!after || /[\s\d$]/.test(after)) return false;
    if (pos > 0 && src[pos - 1] === '\\') return false;
    let end = pos + 1;
    for (;;) {
      end = src.indexOf('$', end);
      if (end < 0 || end >= max) return false;
      if (src[end - 1] === '\\') { end++; continue; }
      break;
    }
    const content = src.slice(pos + 1, end);
    if (/\s$/.test(content) || /\d/.test(src[end + 1] || '') || content.includes('\n\n')) return false;
    if (!silent) {
      const t = state.push('math_inline', 'math', 0);
      t.content = content;
      t.markup = 'i';
    }
    state.pos = end + 1;
    return true;
  });

  md.block.ruler.before('fence', 'math_block', (state, startLine, endLine, silent) => {
    let pos = state.bMarks[startLine] + state.tShift[startLine];
    let max = state.eMarks[startLine];
    if (state.sCount[startLine] - state.blkIndent >= 4) return false;
    const first = state.src.slice(pos, max);
    let open, close;
    if (first.startsWith('$$')) { open = '$$'; close = '$$'; }
    else if (first.startsWith('\\[')) { open = '\\['; close = '\\]'; }
    else return false;
    const rest = first.slice(open.length);
    let content = '';
    let last = startLine;
    const sameLine = rest.indexOf(close);
    if (sameLine >= 0) {
      if (rest.slice(sameLine + close.length).trim() !== '') return false;
      content = rest.slice(0, sameLine);
    } else {
      content = rest.trim() ? rest + '\n' : '';
      let found = false;
      for (let line = startLine + 1; line < endLine; line++) {
        pos = state.bMarks[line] + state.tShift[line];
        max = state.eMarks[line];
        if (pos < max && state.sCount[line] < state.blkIndent) break;
        const text = state.src.slice(pos, max);
        const ci = text.indexOf(close);
        if (ci >= 0) {
          content += text.slice(0, ci);
          last = line;
          found = true;
          break;
        }
        content += text + '\n';
      }
      if (!found) return false;
    }
    if (silent) return true;
    state.line = last + 1;
    const t = state.push('math_block', 'math', 0);
    t.block = true;
    t.content = content;
    t.map = [startLine, state.line];
    return true;
  }, { alt: ['paragraph', 'reference', 'blockquote', 'list'] });

  md.renderer.rules.math_inline = (tokens, idx) => {
    const t = tokens[idx];
    return t.markup === 'd' ? '<span class="math-block">' + renderMath(t.content, true) + '</span>' : renderMath(t.content, false);
  };
  md.renderer.rules.math_block = (tokens, idx) => '<div class="math-block">' + renderMath(tokens[idx].content, true) + '</div>\n';

  // Code blocks with a language label and a copy control.
  const COPY_ICON = '<svg viewBox="0 0 16 16"><rect x="5.5" y="5.5" width="8" height="8" rx="2" fill="none" stroke="currentColor" stroke-width="1.3"/><path d="M10.5 3.5v-.5a1.5 1.5 0 0 0-1.5-1.5H4A1.5 1.5 0 0 0 2.5 3v5A1.5 1.5 0 0 0 4 9.5h.5" fill="none" stroke="currentColor" stroke-width="1.3"/></svg>';
  const CHECK_ICON = '<svg viewBox="0 0 16 16"><path d="M3.5 8.5l3 3 6-7" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"/></svg>';
  const hlCache = new Map();
  function highlight(code, lang) {
    if (!lang || !window.hljs || !hljs.getLanguage(lang)) return esc(code);
    const key = lang + '\u0000' + code;
    let html = hlCache.get(key);
    if (html === undefined) {
      try { html = hljs.highlight(code, { language: lang, ignoreIllegals: true }).value; } catch (_) { html = esc(code); }
      if (hlCache.size > 300) hlCache.clear();
      hlCache.set(key, html);
    }
    return html;
  }
  md.renderer.rules.fence = (tokens, idx) => {
    const t = tokens[idx];
    const lang = (t.info || '').trim().split(/\s+/)[0].toLowerCase();
    const code = t.content.replace(/\n$/, '');
    return '<div class="code"><div class="code-head"><span>' + esc(lang || 'text') + '</span><span class="copy" data-copy>' + COPY_ICON + '</span></div>' +
      '<pre><code class="hljs">' + highlight(code, lang) + '</code></pre></div>\n';
  };
  md.renderer.rules.code_block = (tokens, idx) =>
    '<div class="code"><pre><code>' + esc(tokens[idx].content.replace(/\n$/, '')) + '</code></pre></div>\n';
  md.renderer.rules.table_open = () => '<div class="table-wrap"><table>\n';
  md.renderer.rules.table_close = () => '</table></div>\n';

  // Web citations: "([site](url))" becomes a small pill.
  // Hosts whose subdomains are separate sites ("ecb.europa.eu" is the ECB, not "europa").
  const UMBRELLA = /^(europa|stackexchange|github|gitlab|substack|blogspot|wordpress|tumblr|medium|readthedocs|wixsite|sharepoint|appspot|herokuapp|vercel|netlify|notion)$/;
  // Gemini links its sources through a redirect of Google's and gives the real site as the link's title.
  const REDIRECT = /(^|\.)vertexaisearch\.cloud\.google\.com$/;
  function siteLabel(url, title) {
    let host = '';
    try { host = new URL(url).hostname.toLowerCase(); } catch (_) { return 'source'; }
    if (REDIRECT.test(host) && title) {
      const t = title.trim().toLowerCase();
      if (!/^[a-z0-9-]+(\.[a-z0-9-]+)+$/.test(t)) return title.trim().length > 24 ? title.trim().slice(0, 23) + '…' : title.trim();
      host = t;
    }
    host = host.replace(/^(www\d?|m|amp|mobile|en)\./, '');
    const p = host.split('.');
    let n = p.length - 1;
    if (p.length >= 3 && p[n].length === 2 && /^(co|com|org|gov|ac|edu|net|ne|or|go|gob|gouv|nic|mil|ltd|plc|sch)$/.test(p[n - 1])) n--;
    const rest = p.slice(0, Math.max(1, n));
    if (rest.length >= 2 && UMBRELLA.test(rest[rest.length - 1])) return rest.slice(-2).join('.');
    return rest[rest.length - 1];
  }
  function isCitation(href, env) {
    return !!href && ((env.cites && env.cites.has(href)) || /[?&]utm_source=openai\b/.test(href));
  }
  md.core.ruler.push('citations', (state) => {
    for (const block of state.tokens) {
      if (block.type !== 'inline' || !block.children) continue;
      const kids = block.children;
      const out = [];
      for (let i = 0; i < kids.length; i++) {
        const t = kids[i];
        if (t.type === 'link_open' && isCitation(t.attrGet('href'), state.env)) {
          let j = i + 1;
          while (j < kids.length && kids[j].type !== 'link_close') j++;
          const cite = new state.Token('cite', '', 0);
          cite.attrSet('href', t.attrGet('href'));
          out.push(cite);
          i = j;
          continue;
        }
        out.push(t);
      }
      // Merge runs of citations into one pill ("site +2") and drop the "(" ")" and separators around them.
      const merged = [];
      for (let i = 0; i < out.length; i++) {
        if (out[i].type !== 'cite') { merged.push(out[i]); continue; }
        const urls = [out[i].attrGet('href')];
        let j = i;
        while (j + 2 < out.length && out[j + 1].type === 'text' && /^[\s,;，、]*$/.test(out[j + 1].content) && out[j + 2].type === 'cite') {
          const u = out[j + 2].attrGet('href');
          if (!urls.includes(u)) urls.push(u);
          j += 2;
        }
        const pill = out[i];
        pill.meta = { urls };
        const before = merged[merged.length - 1], after = out[j + 1];
        if (before && before.type === 'text' && after && after.type === 'text' && /[(（]\s*$/.test(before.content) && /^\s*[)）]/.test(after.content)) {
          before.content = before.content.replace(/\s*[(（]\s*$/, '');
          after.content = after.content.replace(/^\s*[)）]/, '');
        }
        merged.push(pill);
        i = j;
      }
      // Pills that ended up side by side ("(a) (b)") become one.
      const final = [];
      for (const t of merged) {
        const prev = final[final.length - 1], prev2 = final[final.length - 2];
        if (t.type === 'cite' && prev && prev.type === 'cite') {
          for (const u of t.meta.urls) if (!prev.meta.urls.includes(u)) prev.meta.urls.push(u);
          continue;
        }
        if (t.type === 'cite' && prev && prev.type === 'text' && /^\s*$/.test(prev.content) && prev2 && prev2.type === 'cite') {
          final.pop();
          for (const u of t.meta.urls) if (!prev2.meta.urls.includes(u)) prev2.meta.urls.push(u);
          continue;
        }
        final.push(t);
      }
      block.children = final;
    }
  });
  const citeUrls = (t) => (t.meta && t.meta.urls) || [t.attrGet('href')];
  function citeLabel(t, env) {
    const urls = citeUrls(t);
    return siteLabel(urls[0], env.titles && env.titles[urls[0]]) + (urls.length > 1 ? ' +' + (urls.length - 1) : '');
  }
  md.renderer.rules.cite = (tokens, idx, opts, env) => {
    const urls = citeUrls(tokens[idx]);
    return '<a class="cite" href="' + esc(urls[0]) + '" data-urls="' + esc(urls.join(' ')) + '">' + esc(citeLabel(tokens[idx], env)) + '</a>';
  };

  // Column widths. The browser shares out a table's width by how long each column's text would be on one line, and
  // Chinese may break between any two characters: beside a long column, a short label was left one character wide.
  // So every column gets a least width: its longest cell, up to a limit that still lets all the columns fit.
  const TABLE = { width: 400, em: 13.5, gap: 14, indent: 15, most: 11, least: 4, scrolled: 7 };  // app.css .md table
  const WIDE = /[\u1100-\u115f\u2e80-\ua4cf\uac00-\ud7a3\uf900-\ufaff\ufe30-\ufe6f\uff00-\uff60\uffe0-\uffe6]|[\ud800-\udbff][\udc00-\udfff]/g;
  /// About how wide a line of text is, in ems (a little generous, so that a cell meant to fit does).
  function textEms(s) {
    let n = 0;
    const rest = s.replace(WIDE, () => { n += 1; return ''; });
    for (const c of rest) n += c === ' ' ? 0.3 : /[A-Z0-9%@&—→…]/.test(c) ? 0.68 : /[mw]/.test(c) ? 0.85 : /[iljtfr.,:;'|!()[\]]/.test(c) ? 0.36 : 0.59;
    return n;
  }
  /// The width of a cell's longest line and of its longest unbreakable piece, in ems.
  function cellEms(inline, env) {
    let line = 0, most = 0, word = 0;
    for (const t of inline.children || []) {
      if (t.type === 'softbreak' || t.type === 'hardbreak') { line = 0; continue; }
      if (t.type === 'cite') {
        const pill = Math.min(12.6, textEms(citeLabel(t, env)) * 0.78 + 1.6);
        line += pill; word = Math.max(word, pill);
      } else if (t.content) {
        const code = t.type === 'code_inline';
        line += code ? t.content.length * 0.56 + 0.7 : textEms(t.content);
        for (const w of t.content.replace(WIDE, ' ').split(/[\s-]+/)) word = Math.max(word, code ? w.length * 0.56 : textEms(w));
      }
      most = Math.max(most, line);
    }
    return { line: most, word };
  }
  /// The least width of each column in pixels, from its widest line and word. `level` is how deep the table is nested
  /// in lists and quotes, which take room from it. A pixel per column is kept for rounding up.
  function columnWidths(cols, level) {
    const room = (TABLE.width - TABLE.indent * level - cols.length - TABLE.gap * (cols.length - 1)) / TABLE.em;
    const at = (limit) => cols.map((c) => Math.max(c.word, Math.min(c.line, limit)));
    let limit = TABLE.most;
    while (limit >= TABLE.least && at(limit).reduce((a, b) => a + b, 0) > room) limit -= 0.25;
    // Too many columns to fit: the table scrolls sideways, so they may as well be readable.
    return at(limit < TABLE.least ? TABLE.scrolled : limit).map((w) => Math.ceil(w * TABLE.em));
  }
  md.core.ruler.push('column_widths', (state) => {
    let heads = [], cols = [], at = -1;
    state.tokens.forEach((t, i) => {
      if (t.type === 'table_open') { heads = []; cols = []; }
      else if (t.type === 'tr_open') at = -1;
      else if (t.type === 'th_open' || t.type === 'td_open') {
        at++;
        if (t.type === 'th_open') { heads.push(t); cols.push({ line: 0, word: 0 }); }
        const c = cellEms(state.tokens[i + 1], state.env);
        if (cols[at]) cols[at] = { line: Math.max(cols[at].line, c.line), word: Math.max(cols[at].word, c.word) };
      } else if (t.type === 'table_close') {
        columnWidths(cols, t.level).forEach((w, k) => heads[k].attrJoin('style', ';min-width:' + w + 'px'));
      }
    });
  });

  /// Renders Markdown into `el`, replacing only the top-level blocks that changed (keeps selection and avoids flicker).
  function renderMarkdown(el, src, env) {
    const tokens = md.parse(src, env);
    const blocks = [];
    let cur = [], level = 0;
    for (const t of tokens) {
      cur.push(t);
      level += t.nesting;
      if (level <= 0) { blocks.push(cur); cur = []; level = 0; }
    }
    if (cur.length) blocks.push(cur);
    const kids = el.children;
    let i = 0, prev = null;
    for (const b of blocks) {
      const html = md.renderer.render(b, md.options, env);
      if (!html) continue;
      let k = kids[i];
      if (!k || k.__html !== html) {
        const div = document.createElement('div');
        div.className = 'blk';
        div.innerHTML = html;
        div.__html = html;
        if (k) el.replaceChild(div, k); else el.appendChild(div);
        k = div;
      }
      if (prev) markBeforeList(prev, /^<[uo]l[\s>]/.test(html));
      prev = k;
      i++;
    }
    if (prev) markBeforeList(prev, false);
    while (kids.length > i) el.removeChild(el.lastChild);
  }

  /// A paragraph that introduces a list sits closer to it. Marked here rather than with a CSS :has() rule: with
  /// :has(), every update of a streaming answer re-checked all its blocks, so long answers slowed to a crawl.
  function markBeforeList(blk, on) {
    if (blk.__beforeList === on) return;
    blk.__beforeList = on;
    blk.classList.toggle('before-list', on);
  }

  // ---------------------------------------------------------------- Transcript state
  const S = {
    turns: new Map(),
    mode: 'chat',
    // The view stays on the newest line until the reader scrolls up; coming back to the bottom picks it up again.
    follow: true,
    // Where this script last put the scroll position, to tell its own scrolling from the reader's.
    auto: 0,
    gliding: false,
    // The glide to the bottom: its speed (pixels per 60th of a second) and the time of its last frame.
    speed: 0,
    glideAt: 0,
    // Scroll position of the chat while the history or the settings are showing (-1: at the bottom).
    chatY: -1,
    dirty: new Set(),
    raf: false,
    // The question being edited in the input box, if any.
    editing: null,
  };
  const turnsEl = $('turns'), chatEl = $('chat'), down = $('down');

  function markEditing() {
    for (const rec of S.turns.values()) rec.el.classList.toggle('editing', rec.id === S.editing);
  }

  function imageSize(im, many) {
    if (many) return [96, 96];
    const w = im.width || 240, h = im.height || 180;
    const s = Math.min(1, 240 / w, 180 / h);
    return [Math.max(24, Math.round(w * s)), Math.max(24, Math.round(h * s))];
  }

  // A picture whose file is gone is drawn as missing, at its size, rather than as an empty box (or, loaded before
  // the file went, as if it were still there).
  function markGone(img) {
    const gone = document.createElement('div');
    gone.className = 'missing';
    gone.style.width = img.width + 'px';
    gone.style.height = img.height + 'px';
    gone.title = "This image can't be read";
    gone.setAttribute('role', 'img');
    gone.setAttribute('aria-label', "Image can't be read");
    gone.innerHTML = '<svg width="20" height="20" viewBox="0 0 20 20" aria-hidden="true"><path d="M10 2.6 18.2 17H1.8L10 2.6Z" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linejoin="round"/><path d="M10 8v4.2" stroke="currentColor" stroke-width="1.7" stroke-linecap="round"/><circle cx="10" cy="14.6" r="1" fill="currentColor"/></svg>';
    img.replaceWith(gone);
  }

  function buildTurn(t) {
    const el = document.createElement('div');
    el.className = 'turn';
    el.dataset.id = t.id;
    const u = document.createElement('div');
    u.className = 'user';
    const images = t.images || [];
    if (images.length) {
      const many = images.length > 2;
      const box = document.createElement('div');
      box.className = 'images' + (many ? ' many' : '');
      for (const im of images) {
        const img = document.createElement('img');
        const [w, h] = imageSize(im, many);
        img.width = w; img.height = h;
        img.src = 'ask://image/' + encodeURIComponent(im.id);
        img.dataset.image = im.id;
        img.draggable = false;
        img.addEventListener('error', () => markGone(img), { once: true });
        box.appendChild(img);
      }
      u.appendChild(box);
    }
    if (t.userText) {
      const b = document.createElement('div');
      b.className = 'bubble';
      b.textContent = t.userText;
      u.appendChild(b);
    }
    const a = document.createElement('div');
    a.className = 'assistant';
    const status = document.createElement('div');
    status.className = 'status';
    const label = document.createElement('span');
    label.className = 'shimmer';
    label.textContent = 'Thinking';
    status.appendChild(label);
    const mdEl = document.createElement('div');
    mdEl.className = 'md';
    const err = document.createElement('div');
    err.className = 'error';
    err.hidden = true;
    if (t.tag) {
      // Where the conversation passes from one model to the other, the answer is headed with its writer's name.
      const who = document.createElement('div');
      who.className = 'who ' + t.provider;
      who.textContent = t.tag;
      a.appendChild(who);
    }
    a.append(status, mdEl, err);
    el.append(u, a);
    return { id: t.id, el, statusEl: status, label, mdEl, errEl: err, text: '', shown: 0, painted: null, status: 'streaming', error: null, searching: false, cites: new Set() };
  }

  function applyTurn(rec, t, instant) {
    rec.text = t.answer || '';
    rec.status = t.status;
    rec.error = t.error || null;
    rec.cites = new Set((t.citations || []).map((c) => c.url));
    rec.titles = {};
    for (const c of t.citations || []) if (c.title) rec.titles[c.url] = c.title;
    rec.painted = null;
    if (instant || rec.shown > rec.text.length) rec.shown = rec.text.length;
  }

  // While an answer streams, hold back a trailing fragment that would show as raw markup and then collapse
  // (a lone list/heading/table/fence marker, unfinished math, an unfinished link or citation), so text never jumps.
  function unclosedMath(s, re, open) {
    let at = -1, m;
    re.lastIndex = 0;
    while ((m = re.exec(s))) {
      if (m.index > 0 && s[m.index - 1] === '\\') continue;
      if (m[0] === open) { if (at < 0) at = m.index; } else at = -1;
    }
    return at;
  }
  function trimPartial(s) {
    const inFence = ((s.match(/^ {0,3}(?:```|~~~)/gm) || []).length % 2) === 1;
    if (!inFence) {
      // A table's first row is plain text until the line of dashes under it is complete: hold both back.
      const para = s.lastIndexOf('\n\n');
      const start = para < 0 ? 0 : para + 2;
      const rows = s.slice(start).split('\n');
      if (rows.length < 3 && /^\s*\|/.test(rows[0])) return s.slice(0, start);
    }
    const nl = s.lastIndexOf('\n') + 1;
    const tail = s.slice(nl);
    if (tail && /^\s*(?:#{1,6}|[-*+]|\d{1,3}[.)]|>+|\|[\s|:-]*|`{3,}[\w+#.-]*|~{3,}[\w+#.-]*|\${1,2}|\\\[)?\s*$/.test(tail)) return s.slice(0, nl);
    if (inFence) return s;
    const cut = (i) => s.slice(0, i).replace(/[(（]\s*$/, '');
    let o = unclosedMath(s, /\\[\[\]]/g, '\\[');
    if (o >= 0 && s.length - o < 4000) return cut(o);
    o = unclosedMath(s, /\\[()]/g, '\\(');
    if (o >= 0 && s.length - o < 1000) return cut(o);
    const dd = [...s.matchAll(/\$\$/g)].filter((m) => m.index === 0 || s[m.index - 1] !== '\\');
    if (dd.length % 2 === 1 && s.length - dd[dd.length - 1].index < 4000) return cut(dd[dd.length - 1].index);
    const lb = tail.lastIndexOf('[');
    if (lb >= 0 && tail.length - lb < 400 && tail[lb - 1] !== '\\' && ((tail.slice(0, lb).match(/`/g) || []).length % 2) === 0 &&
        /^\[[^\]]*(\](\([^)\s]*)?)?$/.test(tail.slice(lb))) return cut(nl + lb);
    return s.replace(/[(（]\s*$/, '');
  }

  function paint(rec) {
    let text = rec.text.slice(0, rec.shown);
    if (rec.status === 'streaming' || rec.shown < rec.text.length) text = trimPartial(text);
    const thinking = rec.status === 'streaming' && text.length === 0;
    rec.statusEl.hidden = !thinking;
    if (thinking) rec.label.textContent = rec.searching ? 'Searching the web' : 'Thinking';
    if (text !== rec.painted) {
      renderMarkdown(rec.mdEl, text, { cites: rec.cites, titles: rec.titles });
      rec.painted = text;
    }
    const revealing = rec.shown < rec.text.length;
    const showErr = !!rec.error && rec.status !== 'streaming' && !revealing;
    rec.errEl.hidden = !showErr;
    if (showErr) rec.errEl.textContent = rec.error;
  }

  function schedule(rec) {
    if (rec) S.dirty.add(rec);
    if (!S.raf) { S.raf = true; requestAnimationFrame(frame); }
  }

  function frame() {
    S.raf = false;
    let again = false;
    for (const rec of S.dirty) {
      const pending = rec.text.length - rec.shown;
      if (pending > 0) {
        const step = rec.status === 'streaming' ? Math.max(3, Math.ceil(pending * 0.16)) : Math.max(24, Math.ceil(pending * 0.4));
        let n = Math.min(rec.text.length, rec.shown + step);
        const c = rec.text.charCodeAt(n - 1);
        if (c >= 0xd800 && c <= 0xdbff && n < rec.text.length) n++;
        rec.shown = n;
      }
      paint(rec);
      if (rec.shown < rec.text.length) again = true;
    }
    if (!again) S.dirty.clear();
    layoutChanged();
    if (again) schedule();
  }

  // ---------------------------------------------------------------- Scrolling
  // The window has a fixed size, so a growing answer scrolls. While following, the view moves with some momentum:
  // its speed eases toward a share of the way left, so lines arriving one by one give a steady glide rather than a
  // jump and a stop for each. Timed by the clock, so a 120 Hz screen moves as a 60 Hz one does, and kept in
  // fractions of a pixel between frames.
  function maxScroll() {
    return Math.max(0, document.documentElement.scrollHeight - window.innerHeight);
  }
  function atBottom() {
    const m = maxScroll();
    return m <= 0 || window.scrollY >= m - 2;
  }

  function glide() {
    if (S.gliding || !S.follow || S.mode !== 'chat') return;
    S.gliding = true;
    requestAnimationFrame((t) => {
      S.gliding = false;
      if (!S.follow || S.mode !== 'chat') { S.speed = 0; S.glideAt = 0; return; }
      const target = maxScroll();
      // This script's own position, unless the view was moved some other way since.
      const y = Math.abs(window.scrollY - S.auto) < 1 ? S.auto : window.scrollY, d = target - y;
      if (d <= 0.3) {
        if (d > 0) window.scrollTo(0, target);
        S.auto = d > 0 ? target : window.scrollY;
        S.speed = 0; S.glideAt = 0;
        updateDown();
        return;
      }
      const f = S.glideAt ? Math.min(4, (t - S.glideAt) / (1000 / 60)) : 1;
      S.glideAt = t;
      S.speed += (d * GLIDE.pull - S.speed) * (1 - Math.pow(1 - GLIDE.ease, f));
      S.auto = y + Math.min(d, Math.max(0.15, S.speed) * f);
      window.scrollTo(0, S.auto);
      glide();
    });
  }
  // Per 60th of a second: the share of the way left the speed aims at, and how quickly the speed gets there.
  const GLIDE = { pull: 0.12, ease: 0.2 };

  function jumpToBottom() {
    S.follow = true;
    S.auto = maxScroll();
    S.speed = 0; S.glideAt = 0;
    window.scrollTo(0, S.auto);
    updateDown();
  }

  function updateDown() {
    const hidden = S.mode !== 'chat' || S.follow || atBottom();
    if (down.hidden !== hidden) down.hidden = hidden;
  }

  function layoutChanged() {
    if (S.follow) glide();
    updateDown();
  }

  new ResizeObserver(() => layoutChanged()).observe(document.body);
  // The input box grew or shrank a line: what was at the bottom stays at the bottom.
  window.addEventListener('resize', () => { if (S.mode === 'chat' && S.follow) jumpToBottom(); else updateDown(); });

  function chatScrollY() {
    if (S.mode !== 'chat') return S.chatY;
    return S.follow ? -1 : Math.round(window.scrollY);
  }

  let scrollTimer = null;
  window.addEventListener('scroll', () => {
    if (S.mode === 'chat') {
      if (atBottom()) S.follow = true;
      else if (window.scrollY < S.auto - 3) S.follow = false;
    }
    // Near the end of a history that has more rows to give: they are asked for before the end is reached.
    if (S.mode === 'history' && window.scrollY + window.innerHeight >= document.documentElement.scrollHeight - 400) moreHistory();
    updateDown();
    clearTimeout(scrollTimer);
    scrollTimer = setTimeout(() => { if (S.mode === 'chat') post({ type: 'scroll', y: chatScrollY() }); }, 250);
  }, { passive: true });
  // A list inside the page that scrolls up and down on its own (the sources) and holds the element.
  function innerList(el) {
    for (; el && el !== document.body && el !== document.documentElement; el = el.parentElement) {
      if (el.scrollHeight > el.clientHeight + 1 && /auto|scroll/.test(getComputedStyle(el).overflowY)) return el;
    }
    return null;
  }
  // Scrolling the conversation up, however little, means "let me read": stop following at once. Over a list of
  // its own the wheel moves that list; should the conversation move after all, its own scrolling says so above.
  window.addEventListener('wheel', (e) => {
    if (S.mode !== 'chat' || e.deltaY >= 0 || window.scrollY <= 0 || innerList(e.target)) return;
    S.follow = false;
    updateDown();
  }, { passive: true });

  down.addEventListener('click', () => { S.follow = true; glide(); updateDown(); });

  // ---------------------------------------------------------------- Interaction
  // Grouped citations open a small list of their sources.
  let sourcesEl = null;
  function closeSources() { if (sourcesEl) { sourcesEl.remove(); sourcesEl = null; } }
  function openSources(pill, urls, titles) {
    closeSources();
    sourcesEl = document.createElement('div');
    sourcesEl.id = 'sources';
    for (const u of urls) {
      const a = document.createElement('a');
      a.href = u;
      const site = document.createElement('span');
      site.className = 's-site';
      let redirect = false;
      try { const h = new URL(u).hostname; redirect = REDIRECT.test(h); site.textContent = h.replace(/^www\./, ''); } catch (_) { site.textContent = u; }
      const t = document.createElement('span');
      t.className = 's-title';
      t.textContent = (titles && titles[u]) || site.textContent;
      // A Gemini source's title is its site already; the address is only Google's redirect.
      if (redirect && titles && titles[u]) a.append(t); else a.append(t, site);
      sourcesEl.appendChild(a);
    }
    document.body.appendChild(sourcesEl);
    // Below the source if it fits there, else on whichever side has more room, never past the window's edges:
    // a long list gets the room there is and scrolls inside. Its top stays clear of the strip along the window's
    // top, where a press moves the window instead of reaching a link.
    const r = pill.getBoundingClientRect();
    const w = sourcesEl.offsetWidth;
    const left = Math.min(Math.max(8, r.left + window.scrollX), document.documentElement.clientWidth - w - 8);
    const top = STRIP + 4;
    const below = window.innerHeight - Math.max(r.bottom + 4, top) - 8, above = r.top - 4 - top;
    const h = sourcesEl.offsetHeight;
    const down = h <= below || below >= above;
    sourcesEl.style.maxHeight = Math.max(60, down ? below : above) + 'px';
    const shown = sourcesEl.offsetHeight;
    sourcesEl.style.left = left + 'px';
    sourcesEl.style.top = Math.max(top, down ? r.bottom + 4 : r.top - shown - 4) + window.scrollY + 'px';
  }
  window.addEventListener('scroll', closeSources, { passive: true });
  window.addEventListener('resize', closeSources);

  document.addEventListener('click', (e) => {
    const pill = e.target.closest('a.cite');
    if (pill && !e.target.closest('#sources')) {
      e.preventDefault();
      const urls = (pill.dataset.urls || pill.href).split(' ').filter(Boolean);
      if (urls.length > 1) {
        const turn = pill.closest('.turn');
        const rec = turn && S.turns.get(turn.dataset.id);
        openSources(pill, urls, rec && rec.titles);
      } else {
        post({ type: 'open', url: urls[0] });
      }
      return;
    }
    if (!e.target.closest('#sources')) closeSources();
    const copy = e.target.closest('[data-copy]');
    if (copy) {
      const code = copy.closest('.code').querySelector('pre code');
      post({ type: 'copy', text: code ? code.innerText : '' });
      copy.innerHTML = CHECK_ICON;
      setTimeout(() => { copy.innerHTML = COPY_ICON; }, 1400);
      return;
    }
    const img = e.target.closest('img[data-image]');
    if (img) { post({ type: 'image', id: img.dataset.image }); return; }
    const a = e.target.closest('a[href]');
    if (a) { e.preventDefault(); post({ type: 'open', url: a.href }); return; }
    if (e.target.closest('.h-more')) { moreHistory(true); return; }
    const again = e.target.closest('.h-retry');
    if (again) {
      post({ type: 'historyRetry', id: again.closest('.h-row').dataset.id, action: again.dataset.action, gen: S.historyGen });
      return;
    }
    const row = e.target.closest('.h-row');
    if (row) { post({ type: 'historyOpen', id: row.dataset.id, gen: S.historyGen }); }
  });
  // In the history the row under the pointer becomes the selection, but only when the pointer itself moves: a list
  // that scrolls or redraws under a resting pointer keeps the selection the keys gave it.
  // The pointer's place is followed on every page, so the history knows a real move from an event WebKit sends
  // when the page changes under a pointer at rest. The app keeps the selection and draws it (historySelect).
  document.addEventListener('mousemove', (e) => {
    const at = e.screenX + ',' + e.screenY;
    const moved = S.pointer != null && at !== S.pointer;
    S.pointer = at;
    if (!moved || S.mode !== 'history') return;
    const row = e.target.closest && e.target.closest('.h-row');
    if (!row || row.classList.contains('sel')) return;
    post({ type: 'historyHover', id: row.dataset.id, gen: S.historyGen });
  });
  // The window's top edge is a drag strip the app lays over the page (DragStrip): an arrow there, not a text cursor.
  document.addEventListener('mousemove', (e) => {
    document.documentElement.classList.toggle('in-strip', e.clientY < STRIP);
  }, true);
  document.addEventListener('mouseleave', () => document.documentElement.classList.remove('in-strip'));
  document.addEventListener('contextmenu', (e) => {
    if (!String(window.getSelection() || '') && !e.target.closest('a[href]')) e.preventDefault();
  });
  document.addEventListener('keydown', (e) => {
    if (e.key === 'Escape') {
      e.preventDefault();
      if (sourcesEl) { closeSources(); return; }
      post({ type: 'escape' });
    }
  });
  document.addEventListener('dragstart', (e) => { if (e.target.closest && e.target.closest('img')) e.preventDefault(); });

  // ---------------------------------------------------------------- Modes
  function setMode(mode) {
    closeSources();
    S.mode = mode;
    chatEl.hidden = mode !== 'chat';
    $('history').hidden = mode !== 'history';
    $('settings').hidden = mode !== 'settings';
  }

  /// Leaving the chat for the history or the settings remembers where it was; coming back returns there.
  function leaveChat() {
    if (S.mode === 'chat') S.chatY = chatScrollY();
  }
  function restoreChat(y) {
    if (typeof y === 'number' && y >= 0 && y < maxScroll() - 2) {
      S.follow = false;
      S.auto = y;
      window.scrollTo(0, y);
      updateDown();
    } else {
      jumpToBottom();
    }
  }

  // ---------------------------------------------------------------- Settings page
  function settingsPage(s) {
    const page = $('settings');
    page.innerHTML = '';
    let root = null;
    const card = () => {
      root = document.createElement('div');
      root.className = 's-card';
      page.appendChild(root);
    };
    let rows = 0;
    const row = (label, control) => {
      const r = document.createElement('div');
      r.className = 's-row';
      const l = document.createElement('label');
      l.textContent = label;
      // Tied to its control, so a click on the name works the control and VoiceOver reads them together.
      const field = control.matches('input, select, textarea') ? control : null;
      if (field) { field.id = field.id || 's-field-' + (++rows); l.htmlFor = field.id; }
      else control.setAttribute('aria-label', label);
      r.append(l, control);
      root.appendChild(r);
      return control;
    };
    card();
    const select = (options, value, key) => {
      const sel = document.createElement('select');
      for (const o of options) {
        const opt = document.createElement('option');
        opt.value = o.value; opt.textContent = o.label;
        if (o.value === value) opt.selected = true;
        sel.appendChild(opt);
      }
      sel.addEventListener('change', () => post({ type: 'setting', key, value: sel.value }));
      return sel;
    };
    const check = (value, key) => {
      const c = document.createElement('input');
      c.type = 'checkbox';
      c.checked = !!value;
      c.addEventListener('change', () => post({ type: 'setting', key, value: c.checked }));
      return c;
    };

    const keyField = (has, name) => {
      const key = document.createElement('input');
      key.type = 'password';
      key.autocomplete = 'off';
      key.spellcheck = false;
      key.dataset.key = name;
      key.placeholder = has ? '••••••••••••' : (name === 'geminiKey' ? 'AIza…' : 'sk-…');
      const save = () => {
        const v = key.value.trim();
        if (!v) return;
        post({ type: 'setting', key: name, value: v });
        key.value = '';
        key.placeholder = '••••••••••••';
        key.blur();
      };
      key.addEventListener('keydown', (e) => { if (e.key === 'Enter') { e.preventDefault(); save(); } });
      key.addEventListener('change', save);
      return key;
    };
    // One card per service: its key and its model.
    // The three menus read "Model" on screen; VoiceOver names whose model each one is.
    const named = (el, name) => { el.setAttribute('aria-label', name); return el; };
    row('OpenAI key', keyField(s.hasKey, 'apiKey'));
    row('Model', named(select(s.models, s.model, 'model'), 'ChatGPT model'));
    card();
    row('Claude key', keyField(s.hasClaudeKey, 'claudeKey'));
    row('Model', named(select(s.claudeModels, s.claudeModel, 'claudeModel'), 'Claude model'));
    card();
    row('Gemini key', keyField(s.hasGeminiKey, 'geminiKey'));
    row('Model', named(select(s.geminiModels, s.geminiModel, 'geminiModel'), 'Gemini model'));
    card();

    row('Reasoning', select(s.efforts.map((v) => ({ value: v, label: v[0].toUpperCase() + v.slice(1) })), s.effort, 'effort'));
    row('Style', select(s.styles, s.style, 'style'));
    row('Web search', check(s.webSearch, 'webSearch'));
    card();
    // About me: notes every model is given in every chat. Saved as it is typed; the field grows with its text.
    const about = document.createElement('textarea');
    about.id = 'about';
    about.value = s.aboutMe || '';
    about.placeholder = 'Where you live, what you do, how you like answers';
    about.spellcheck = false;
    const fitAbout = () => {
      about.style.height = 'auto';
      about.style.height = Math.min(about.scrollHeight, 220) + 'px';
    };
    about.addEventListener('input', () => { fitAbout(); post({ type: 'setting', key: 'aboutMe', value: about.value }); });
    row('About me', about).parentElement.classList.add('s-tall');
    fitAbout();
    card();
    // Shortcut: Sayso's recorder. Click the field, then press the keys; the app records them natively.
    const hk = document.createElement('div');
    hk.className = 'hk';
    hk.innerHTML = '<span class="hk-info" id="hk-info">' + ICON.info + '<span class="hk-pop" id="hk-pop"></span></span>'
      + '<button class="hk-reset" id="hk-reset" aria-label="Reset shortcut">' + ICON.reset + '</button>'
      + '<div class="hk-field" id="hk-field" role="button" tabindex="0" aria-label="Record shortcut"></div>';
    row('Shortcut', hk);
    $('hk-reset').addEventListener('click', () => post({ type: 'hotkey', action: 'reset' }));
    // A button for the keyboard too: Tab reaches it, and Return or Space starts recording.
    const field = $('hk-field');
    field.addEventListener('click', () => post({ type: 'hotkey', action: 'toggle' }));
    field.addEventListener('keydown', (e) => {
      if ((e.key === 'Enter' || e.key === ' ') && !e.metaKey && !e.ctrlKey && !e.altKey) {
        e.preventDefault();
        post({ type: 'hotkey', action: 'toggle' });
      }
    });
    const notes = document.createElement('div');
    notes.className = 'hk-notes';
    notes.id = 'hk-notes';
    root.appendChild(notes);
    const perm = document.createElement('button');
    perm.className = 's-btn';
    perm.textContent = 'Open Settings';
    perm.addEventListener('click', () => post({ type: 'hotkey', action: 'permission' }));
    row('Input Monitoring', perm).parentElement.id = 'hk-perm';
    renderHotkey(s.hotkey);
    card();
    row('Open at login', check(s.launchAtLogin, 'launchAtLogin'));
  }

  const ICON = {
    info: '<svg width="13" height="13" viewBox="0 0 16 16"><circle cx="8" cy="8" r="6.6" fill="none" stroke="currentColor" stroke-width="1.3"/>'
      + '<path d="M8 7.3v4.1" stroke="currentColor" stroke-width="1.5" stroke-linecap="round"/><circle cx="8" cy="4.9" r=".95" fill="currentColor"/></svg>',
    reset: '<svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round">'
      + '<path d="M2.9 8.6A5.2 5.2 0 1 0 4.5 4.3"/><path d="M4.8 1.5 4.5 4.3 7.3 4.6"/></svg>',
    warning: '<svg width="11" height="11" viewBox="0 0 16 16"><path d="M8 1.2 15.3 14.3H.7z" fill="currentColor" stroke="currentColor" stroke-width="1" stroke-linejoin="round"/>'
      + '<path d="M8 5.9v4" stroke="#fff" stroke-width="1.7" stroke-linecap="round"/><circle cx="8" cy="12.1" r=".95" fill="#fff"/></svg>',
    error: '<svg width="11" height="11" viewBox="0 0 16 16"><path d="M5.2 1h5.6L15 5.2v5.6L10.8 15H5.2L1 10.8V5.2z" fill="currentColor"/>'
      + '<path d="M5.7 5.7l4.6 4.6M10.3 5.7l-4.6 4.6" stroke="#fff" stroke-width="1.7" stroke-linecap="round"/></svg>',
  };

  function keyCap(label) {
    const c = document.createElement('span');
    c.className = 'hk-cap' + (label.length > 1 ? ' wide' : '') + (label === '⌃' ? ' top' : '');
    c.textContent = label;
    return c;
  }

  /// Draws the shortcut field from the app's recorder state.
  function renderHotkey(st) {
    const f = $('hk-field');
    if (!f || !st) return;
    $('hk-info').hidden = !st.info;
    $('hk-pop').textContent = st.info || '';
    const reset = $('hk-reset');
    reset.hidden = !st.reset;
    reset.title = st.reset || '';
    f.classList.toggle('rec', !!st.recording);
    f.classList.toggle('bad', !!st.refused);
    f.title = st.recording ? '' : st.tip;
    const kids = [];
    if (st.caps) {
      for (const m of st.caps.mods) kids.push(keyCap(m));
      if (st.caps.key) kids.push(keyCap(st.caps.key));
      if (st.caps.double) {
        const x = document.createElement('span');
        x.className = 'hk-x2';
        x.textContent = '×2';
        kids.push(x);
      }
    } else {
      const p = document.createElement('span');
      p.className = 'hk-ph';
      p.textContent = 'Type shortcut';
      kids.push(p);
    }
    f.replaceChildren(...kids);
    const notes = $('hk-notes');
    notes.replaceChildren(...st.notes.map((n) => {
      const d = document.createElement('div');
      d.className = 'hk-note ' + n.level;
      d.innerHTML = ICON[n.level] || '';
      const t = document.createElement('span');
      t.textContent = n.text;
      d.appendChild(t);
      return d;
    }));
    $('hk-perm').hidden = !st.permission;
  }

  /// Adds rows to the history, each day under its heading, and then the line that says there are more.
  /// To a screen reader each day is a list under a heading. A row's title is what is pressed to open its chat, and
  /// it is the title that says which row is selected (historySelect): the row itself only holds things, among them
  /// "Try again", which a row that was itself the thing to press would hide.
  /// The page says what things are; what happens (the keys moved to another row, a search found this many, a chat
  /// could not be opened) the app says itself, once, since the keyboard is in its search box and not in this page.
  function addHistoryRows(items, total) {
    const root = $('history');
    const old = root.querySelector('.h-more');
    if (old) old.remove();
    for (const it of items) {
      if (it.group !== S.historyGroup || !S.historyDay) {
        S.historyGroup = it.group;
        const g = document.createElement('div');
        g.className = 'h-group';
        g.setAttribute('role', 'heading');
        g.setAttribute('aria-level', '2');
        g.textContent = it.group;
        S.historyDay = document.createElement('div');
        S.historyDay.className = 'h-day';
        S.historyDay.setAttribute('role', 'list');
        S.historyDay.setAttribute('aria-label', it.group);
        root.append(g, S.historyDay);
      }
      const r = document.createElement('div');
      r.className = 'h-row';
      r.setAttribute('role', 'listitem');
      r.dataset.id = it.id;
      const main = document.createElement('div');
      main.className = 'h-main';
      const title = document.createElement('div');
      title.className = 'h-title';
      title.setAttribute('role', 'button');
      title.textContent = it.title;
      main.appendChild(title);
      if (it.preview) {
        const p = document.createElement('div');
        p.className = 'h-preview';
        p.textContent = it.preview;
        main.appendChild(p);
      }
      const date = document.createElement('div');
      date.className = 'h-date';
      date.textContent = it.date;
      r.append(main, date);
      if (it.unsaved) markUnsaved(r, true);
      S.historyDay.appendChild(r);
    }
    // More chats than rows: how many are listed, of how many. Scrolling to the end, the Down key on the last row or
    // a click on the line brings the next ones.
    const shown = root.querySelectorAll('.h-row').length;
    S.historyMore = total > shown;
    S.historyAsked = false;
    if (!S.historyMore) return;
    const more = document.createElement('div');
    more.className = 'h-more';
    more.textContent = shown.toLocaleString('en-US') + ' of ' + total.toLocaleString('en-US');
    more.setAttribute('role', 'button');
    more.setAttribute('aria-label', 'Show more chats: ' + more.textContent);
    root.appendChild(more);
  }
  /// `pressed`: the line under the rows was pressed (the app then says what came); otherwise the list was scrolled
  /// near its end.
  function moreHistory(pressed) {
    if (S.mode !== 'history' || !S.historyMore || S.historyAsked) return;
    S.historyAsked = true;
    post({ type: 'historyMore', gen: S.historyGen, pressed: !!pressed });
  }
  /// The mark, before a row's date, of a chat whose latest version is not on disk yet.
  function markUnsaved(row, on) {
    const date = row.querySelector('.h-date');
    const mark = date.querySelector('.h-unsaved');
    if (!on) { if (mark) mark.remove(); return; }
    if (mark) return;
    const m = document.createElement('span');
    m.className = 'h-unsaved';
    m.setAttribute('role', 'img');
    m.setAttribute('aria-label', 'Not saved yet');
    m.title = 'Not saved yet';
    m.innerHTML = ICON.warning;
    date.prepend(m);
  }

  // ---------------------------------------------------------------- Native API
  window.Ask = {
    load(data) {
      closeSources();
      // Behind the history or the settings the page stays as it is; the chat comes back at its end.
      if (data.behind && S.mode !== 'chat') S.chatY = -1; else setMode('chat');
      S.turns.clear();
      S.dirty.clear();
      turnsEl.innerHTML = '';
      for (const t of data.turns) {
        const rec = buildTurn(t);
        applyTurn(rec, t, true);
        S.turns.set(t.id, rec);
        turnsEl.appendChild(rec.el);
        paint(rec);
      }
      this.setEditing(data.editing || null);
      if (S.mode === 'chat') restoreChat(data.scrollY);
    },

    begin(t, replacing) {
      setMode('chat');
      // A note that answering again failed belongs to that moment; a new question takes it away.
      if (!replacing) {
        for (const r of S.turns.values()) if (r.transient) { r.transient = false; r.error = null; r.painted = null; schedule(r); }
      }
      let rec = S.turns.get(t.id);
      if (rec && replacing) {
        const fresh = buildTurn(t);
        rec.el.replaceWith(fresh.el);
        rec = fresh;
      } else if (!rec) {
        rec = buildTurn(t);
        turnsEl.appendChild(rec.el);
      }
      S.turns.set(t.id, rec);
      markEditing();
      applyTurn(rec, t, true);
      rec.searching = false;
      paint(rec);
      // Bring the new question into view, then stay with the answer as it is written.
      S.follow = true;
      S.auto = window.scrollY;
      layoutChanged();
    },

    /// Pictures whose files could not be read when a question was sent: the page stops showing its own copy of them.
    imagesGone(ids) {
      for (const img of turnsEl.querySelectorAll('img[data-image]')) if (ids.includes(img.dataset.image)) markGone(img);
    },

    append(id, delta) {
      const rec = S.turns.get(id);
      if (!rec) return;
      rec.text += delta;
      schedule(rec);
    },

    rewrite(id, text) {
      const rec = S.turns.get(id);
      if (!rec) return;
      // The same answer with its sources set in: what was already shown stays shown.
      const done = rec.shown >= rec.text.length;
      rec.text = text;
      if (done || rec.shown > text.length) rec.shown = text.length;
      schedule(rec);
    },

    searching(id, on) {
      const rec = S.turns.get(id);
      if (!rec) return;
      rec.searching = on;
      schedule(rec);
    },

    /// The first try came to nothing and the question is being asked once more: the answer starts from nothing,
    /// without the sources or the mark of a search the first try left.
    startOver(id) {
      const rec = S.turns.get(id);
      if (!rec) return;
      rec.text = '';
      rec.shown = 0;
      rec.cites = new Set();
      rec.titles = {};
      rec.searching = false;
      rec.painted = null;
      schedule(rec);
    },

    cite(id, c) {
      const rec = S.turns.get(id);
      if (!rec) return;
      rec.cites.add(c.url);
      if (c.title) { rec.titles = rec.titles || {}; rec.titles[c.url] = c.title; }
      rec.painted = null;
      schedule(rec);
    },

    finish(t) {
      let rec = S.turns.get(t.id);
      if (!rec) return;
      if (t.restored) {
        // The earlier answer is back: drawn afresh, whole, under its own writer's name.
        const fresh = buildTurn(t);
        rec.el.replaceWith(fresh.el);
        rec = fresh;
        S.turns.set(t.id, rec);
        markEditing();
      }
      applyTurn(rec, t, !!t.restored);
      // A remark for this moment only (the earlier answer is back; a picture was missing): the next question takes it away.
      rec.transient = !!t.error && (!!t.restored || !!t.passing);
      rec.searching = false;
      schedule(rec);
    },

    /// The question being edited in the input box (null: none). The mark stays with the question when it is drawn
    /// afresh (answered again, or put back after an edit that failed).
    setEditing(id) {
      S.editing = id || null;
      markEditing();
    },

    showChat() {
      if (S.mode === 'chat') return;
      setMode('chat');
      restoreChat(S.chatY);
    },

    /// `searching`: the list answers a search, so an empty one says nothing matched (and otherwise that there are
    /// no chats yet). `total`: how many chats there are when `items` is only the first of them. `still`: the list
    /// was drawn again because a chat changed, and is not scrolled to the selected row (`sel` -1: none is).
    showHistory(items, sel, keepScroll, gen, searching, total, still) {
      leaveChat();
      const y = S.mode === 'history' ? window.scrollY : 0;
      setMode('history');
      S.historyGen = gen;
      S.historyGroup = null;
      S.historyDay = null;
      const root = $('history');
      root.innerHTML = '';
      root.classList.remove('pending');
      root.removeAttribute('aria-busy');
      addHistoryRows(items, total);
      if (!items.length) {
        const none = document.createElement('div');
        none.className = 'h-empty';
        none.textContent = searching ? 'No matches' : 'No chats yet';
        root.appendChild(none);
      }
      window.scrollTo(0, keepScroll ? y : 0);
      this.historySelect(sel, still ? false : undefined);
    },

    /// The next rows of the same list, under the ones there.
    historyMore(items, total, gen) {
      if (S.mode === 'history' && gen === S.historyGen) addHistoryRows(items, total);
    },

    /// Which of the chats listed have a version that could not be written to disk yet.
    historyUnsaved(ids) {
      for (const row of $('history').querySelectorAll('.h-row')) markUnsaved(row, ids.includes(row.dataset.id));
    },

    /// A chat could not be opened or moved to the Trash: its row says so where its second line was, with a way to
    /// try again. One row at a time; a list drawn afresh starts without.
    historyProblem(id, text, action) {
      const root = $('history');
      for (const old of root.querySelectorAll('.h-problem')) {
        old.closest('.h-row').classList.remove('failed');
        old.remove();
      }
      const row = Array.from(root.querySelectorAll('.h-row')).find((r) => r.dataset.id === id);
      if (!row) return;
      const p = document.createElement('div');
      p.className = 'h-problem';
      const again = document.createElement('span');
      again.className = 'h-retry';
      again.setAttribute('role', 'button');
      again.dataset.action = action;
      again.textContent = 'Try again';
      p.append(text + ' ', again);
      row.classList.add('failed');
      row.querySelector('.h-main').appendChild(p);
    },

    /// A search is under way: the list on screen is the previous one, dimmed if the wait is noticeable.
    historyPending(on) {
      const root = $('history');
      root.classList.toggle('pending', !!on);
      if (on) root.setAttribute('aria-busy', 'true'); else root.removeAttribute('aria-busy');
    },

    /// Draws the selection the app keeps; `scroll` false for a row the pointer is on, which is in view already.
    historySelect(i, scroll) {
      const rows = $('history').querySelectorAll('.h-row');
      for (let k = 0; k < rows.length; k++) rows[k].classList.toggle('sel', k === i);
      // What the highlight shows, said for those who can't see it (one row at most; none when none is selected).
      for (const was of $('history').querySelectorAll('.h-title[aria-current]')) was.removeAttribute('aria-current');
      if (rows[i]) rows[i].querySelector('.h-title').setAttribute('aria-current', 'true');
      if (scroll === false) return;
      if (i <= 0) window.scrollTo(0, 0);
      else if (rows[i]) rows[i].scrollIntoView({ block: 'nearest' });
    },

    /// Whether a row of the history is wholly in view.
    historyRowVisible(i) {
      const row = $('history').querySelectorAll('.h-row')[i];
      if (!row) return false;
      const r = row.getBoundingClientRect();
      return r.top >= 0 && r.bottom <= window.innerHeight;
    },

    showSettings(s) {
      leaveChat();
      setMode('settings');
      settingsPage(s);
      window.scrollTo(0, 0);
    },

    /// A key the Keychain did not take: the field says so for a moment, then shows again whether one is stored
    /// (the one stored before is kept).
    keyState(name, has, failed) {
      const key = document.querySelector('input[data-key="' + name + '"]');
      if (!key) return;
      const rest = has ? '••••••••••••' : (name === 'geminiKey' ? 'AIza…' : 'sk-…');
      if (!failed) { key.placeholder = rest; return; }
      key.placeholder = 'Not saved';
      key.classList.add('bad');
      clearTimeout(key.badTimer);
      key.badTimer = setTimeout(() => { key.classList.remove('bad'); key.placeholder = rest; }, 2500);
    },

    /// Closes what floats over the page (a list of sources); whether there was anything to close.
    closeOverlay() {
      const open = !!sourcesEl;
      closeSources();
      return open;
    },

    /// The chat on screen could not be written to disk (null once it has been).
    saveProblem(text) {
      let note = $('save-note');
      if (!text) { if (note) note.remove(); return; }
      if (!note) {
        note = document.createElement('div');
        note.id = 'save-note';
        note.className = 'error';
        note.setAttribute('role', 'status');
        chatEl.appendChild(note);
      }
      note.textContent = text;
    },

    hotkeyState(st) {
      renderHotkey(st);
    },

    scrollToBottom() { S.follow = true; glide(); updateDown(); },
    /// Where the chat is scrolled to; -1 while it is at the bottom.
    scrollY() { return chatScrollY(); },
  };

  post({ type: 'ready' });
})();
