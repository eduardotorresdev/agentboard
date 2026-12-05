// Loaded into every frame of a browser card's page, in a content world of the board's own (the
// page can't see or change it). The browser tools call `__agentboard` with callAsyncJavaScript:
// snapshots that give each element a ref (e12; f1e3 in the first iframe), and the element a ref
// or CSS selector names. Refs come from the latest snapshot of their frame.
(() => {
  if (globalThis.__agentboard) return;
  let refs = new Map();
  let next = 0;

  const implicit = {
    A: el => (el.hasAttribute('href') ? 'link' : null),
    ARTICLE: () => 'article', ASIDE: () => 'complementary', BUTTON: () => 'button', DIALOG: () => 'dialog',
    DETAILS: () => 'group', SUMMARY: () => 'button', FIELDSET: () => 'group', FIGURE: () => 'figure',
    FOOTER: () => 'contentinfo', FORM: () => 'form', HEADER: () => 'banner', HR: () => 'separator',
    H1: () => 'heading', H2: () => 'heading', H3: () => 'heading', H4: () => 'heading', H5: () => 'heading', H6: () => 'heading',
    IFRAME: () => 'iframe', IMG: el => (el.getAttribute('alt') === '' ? null : 'img'), LI: () => 'listitem', MAIN: () => 'main',
    NAV: () => 'navigation', OL: () => 'list', UL: () => 'list', OPTION: () => 'option', PROGRESS: () => 'progressbar',
    SECTION: el => (el.hasAttribute('aria-label') || el.hasAttribute('aria-labelledby') ? 'region' : null),
    SELECT: el => (el.multiple || el.size > 1 ? 'listbox' : 'combobox'), TABLE: () => 'table', TR: () => 'row',
    TD: () => 'cell', TH: () => 'columnheader', TEXTAREA: () => 'textbox', P: () => 'paragraph',
    INPUT: el => {
      const type = (el.getAttribute('type') || 'text').toLowerCase();
      if (type === 'hidden') return null;
      return { checkbox: 'checkbox', radio: 'radio', range: 'slider', number: 'spinbutton', search: 'searchbox',
               button: 'button', submit: 'button', reset: 'button', image: 'button' }[type] || 'textbox';
    },
  };
  // Roles whose name is their text: their text isn't listed again under them.
  const namedByContent = new Set(['button', 'link', 'heading', 'option', 'tab', 'menuitem', 'cell', 'columnheader',
                                  'checkbox', 'radio', 'listitem', 'paragraph', 'switch', 'treeitem']);

  const role = el => el.getAttribute('role')?.split(' ')[0] || implicit[el.tagName]?.(el) || null;
  const squeeze = text => (text || '').replace(/\s+/g, ' ').trim();
  const clip = text => (text.length > 120 ? text.slice(0, 119) + '…' : text);

  function name(el, kind) {
    const label = el.getAttribute('aria-label');
    if (label) return squeeze(label);
    const by = el.getAttribute('aria-labelledby');
    if (by) return squeeze(by.split(/\s+/).map(id => document.getElementById(id)?.textContent ?? '').join(' '));
    if (el.labels?.length) return squeeze([...el.labels].map(l => l.textContent).join(' '));
    for (const attribute of ['alt', 'title', 'placeholder']) if (el.getAttribute(attribute)) return squeeze(el.getAttribute(attribute));
    if (el.tagName === 'INPUT' && ['button', 'submit', 'reset'].includes(el.type)) return squeeze(el.value);
    if (namedByContent.has(kind)) return squeeze(el.innerText ?? el.textContent);
    return '';
  }

  function hidden(el) {
    if (el.hidden || el.getAttribute('aria-hidden') === 'true') return true;
    const style = getComputedStyle(el);
    return style.display === 'none' || style.visibility === 'hidden';
  }

  function describe(el, kind, label) {
    let line = kind + (label ? ` ${JSON.stringify(clip(label))}` : '');
    if (kind === 'heading') line += ` [level=${el.getAttribute('aria-level') || el.tagName.slice(1)}]`;
    if (el.checked || el.getAttribute('aria-checked') === 'true') line += ' [checked]';
    if (el.disabled || el.getAttribute('aria-disabled') === 'true') line += ' [disabled]';
    if (el.getAttribute('aria-expanded')) line += ` [expanded=${el.getAttribute('aria-expanded')}]`;
    if (el.getAttribute('aria-selected') === 'true' || (el.tagName === 'OPTION' && el.selected)) line += ' [selected]';
    if (el.tagName === 'A' && el.href) line += ` [url=${el.href}]`;
    return line;
  }

  function walk(node, depth, maxDepth, prefix, out, skipText) {
    if (out.length > 4000) return;
    for (const child of node.childNodes) {
      if (child.nodeType === Node.TEXT_NODE) {
        const text = squeeze(child.textContent);
        if (text && !skipText) out.push(`${'  '.repeat(depth)}- text: ${JSON.stringify(clip(text))}`);
        continue;
      }
      if (child.nodeType !== Node.ELEMENT_NODE || ['SCRIPT', 'STYLE', 'NOSCRIPT', 'TEMPLATE', 'HEAD'].includes(child.tagName)) continue;
      if (hidden(child)) continue;
      const kind = role(child);
      if (!kind || kind === 'presentation' || kind === 'none' || kind === 'generic') {
        walk(child.shadowRoot ?? child, depth, maxDepth, prefix, out, skipText);
        continue;
      }
      const ref = `e${++next}`;
      refs.set(ref, child);
      const label = name(child, kind);
      let line = `${'  '.repeat(depth)}- ${describe(child, kind, label)} [ref=${prefix}${ref}]`;
      if (['textbox', 'searchbox', 'combobox', 'spinbutton', 'slider'].includes(kind) && child.value) line += `: ${JSON.stringify(clip(child.value))}`;
      out.push(line);
      if (maxDepth === undefined || depth + 1 < maxDepth) {
        walk(child.shadowRoot ?? child, depth + 1, maxDepth, prefix, out, namedByContent.has(kind) && Boolean(label));
      }
    }
  }

  function find(target) {
    const element = /^e\d+$/.test(target) ? refs.get(target) : document.querySelector(target);
    if (!element || !element.isConnected) throw new Error(`No element for ${target}: take a new browser_snapshot.`);
    return element;
  }

  function visible(element) {
    if (!element?.isConnected || hidden(element)) return false;
    const box = element.getBoundingClientRect();
    return box.width > 0 && box.height > 0;
  }

  globalThis.__agentboard = {
    /** The frame's tree as text, refs numbered afresh; `root` limits it to an element's subtree. */
    snapshot(prefix, root, maxDepth) {
      if (!root) { refs = new Map(); next = 0; }
      const out = [];
      const scope = root ? find(root) : document.body ?? document.documentElement;
      if (scope) walk(scope, 0, maxDepth ?? undefined, prefix, out, false);
      if (out.length > 4000) out.push('- … (cut: snapshot an element with `target` for the rest)');
      return out.join('\n');
    },
    /** Scrolls the element into view; its box in the frame's viewport, in CSS pixels. */
    box(target) {
      const element = find(target);
      element.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
      const box = element.getBoundingClientRect();
      return { x: box.left, y: box.top, width: box.width, height: box.height };
    },
    focus(target, select) {
      const element = find(target);
      element.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
      element.focus();
      if (!select) return;
      if (typeof element.select === 'function') element.select();
      else if (element.isContentEditable) getSelection().selectAllChildren(element);
    },
    /** A click without the pointer, for elements inside iframes. */
    click(target) {
      const element = find(target);
      element.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
      element.focus?.();
      element.click();
    },
    scrollIntoView(target) {
      find(target).scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
    },
    /** For browser_wait: whether the element is there (and shows), by ref or selector. */
    state(target) {
      let element = null;
      try { element = find(target); } catch {}
      return { attached: Boolean(element), visible: visible(element) };
    },
    scrollPosition() {
      return [scrollX, scrollY];
    },
    /** Scrolls the scrollable element under a point (the page if none) by dx, dy. */
    scrollUnder(x, y, dx, dy) {
      let element = document.elementFromPoint(x, y);
      while (element && element !== document.scrollingElement) {
        const style = getComputedStyle(element);
        if ((element.scrollHeight > element.clientHeight && /auto|scroll/.test(style.overflowY))
          || (element.scrollWidth > element.clientWidth && /auto|scroll/.test(style.overflowX))) break;
        element = element.parentElement;
      }
      if (!element || element === document.scrollingElement || element === document.body) scrollBy(dx, dy);
      else element.scrollBy(dx, dy);
    },
        hasText(text) {
      return (document.body?.innerText ?? '').includes(text);
    },
  };
})();
