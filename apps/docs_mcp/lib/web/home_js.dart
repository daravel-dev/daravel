/// The script of the home page (`GET /assets/home.js`): the copy buttons,
/// the pointer glow of the cards and the "Try a search" box, which calls
/// the server's own MCP endpoint (`tools/call` of `docs_search`) and shows
/// the sections it returns. Text from the server is only ever set with
/// `textContent`. The query's length comes from the input's `minlength`,
/// and the number of results is the tool's default. Without the script
/// the page shows everything but the search box and the copy buttons.
const String homeJs = r'''
(() => {
  'use strict';
  document.documentElement.classList.add('js');

  const flash = (button, text) => {
    const before = button.dataset.label || button.textContent;
    button.dataset.label = before;
    button.textContent = text;
    setTimeout(() => { button.textContent = before; }, 1600);
  };

  // Copy buttons: data-copy names the element whose text is copied.
  if (navigator.clipboard && window.isSecureContext) {
    for (const button of document.querySelectorAll('button[data-copy]')) {
      const source = document.getElementById(button.dataset.copy);
      if (!source) continue;
      button.hidden = false;
      button.addEventListener('click', async () => {
        try {
          await navigator.clipboard.writeText(source.textContent.trim());
          flash(button, 'Copied');
        } catch (_) {
          flash(button, 'Copy failed');
        }
      });
    }
  }

  // The glow under the pointer, where the pointer can hover.
  const calm = window.matchMedia('(prefers-reduced-motion: reduce)');
  const hover = window.matchMedia('(hover: hover)');
  if (hover.matches) {
    for (const card of document.querySelectorAll('.card.lift')) {
      card.addEventListener('pointermove', (event) => {
        if (calm.matches) return;
        const box = card.getBoundingClientRect();
        card.style.setProperty('--x', `${event.clientX - box.left}px`);
        card.style.setProperty('--y', `${event.clientY - box.top}px`);
      });
    }
  }

  // Try a search.
  const form = document.getElementById('try-form');
  if (!form || !window.fetch) return;
  const status = document.getElementById('try-status');
  const list = document.getElementById('try-results');
  const button = form.querySelector('button[type="submit"]');
  const endpoint = form.dataset.endpoint;
  const protocol = form.dataset.protocol;
  const tool = form.dataset.tool;
  const excerpt = 700;
  let nextId = 1;
  form.hidden = false;

  const say = (text, error) => {
    status.textContent = text;
    status.classList.toggle('error', Boolean(error));
  };

  const element = (tag, className, text) => {
    const node = document.createElement(tag);
    if (className) node.className = className;
    if (text !== undefined) node.textContent = text;
    return node;
  };

  // A JSON-RPC answer, from a JSON body or the event stream of one.
  const answerOf = async (response, id) => {
    const type = (response.headers.get('content-type') || '').toLowerCase();
    if (!type.includes('text/event-stream')) return response.json();
    const text = await response.text();
    for (const event of text.split(/\r?\n\r?\n/)) {
      const data = event.split(/\r?\n/)
        .filter((line) => line.startsWith('data:'))
        .map((line) => line.slice(5).replace(/^ /, ''))
        .join('\n');
      if (!data) continue;
      const message = JSON.parse(data);
      if (message && message.id === id) return message;
    }
    throw new Error('no answer in the event stream');
  };

  const render = (results) => {
    list.replaceChildren();
    for (const result of results) {
      const item = element('li', 'card result');
      item.append(element('p', 'page', String(result.page)));
      item.append(element('h3', '', String(result.section)));
      let text = String(result.text);
      if (text.length > excerpt) text = `${text.slice(0, excerpt).trimEnd()} [...]`;
      const pre = element('pre', '', text);
      pre.tabIndex = 0;
      item.append(pre);
      if (Array.isArray(result.missing) && result.missing.length) {
        item.append(element('p', 'missing',
          `Not found: ${result.missing.map(String).join(', ')}`));
      }
      list.append(item);
    }
  };

  form.addEventListener('submit', async (event) => {
    event.preventDefault();
    const query = form.elements.query.value.trim();
    const locale = form.elements.locale.value;
    const min = form.elements.query.minLength;
    if (query.length < min) {
      say(`Type at least ${min} characters.`, true);
      return;
    }
    const id = nextId++;
    button.disabled = true;
    say('Searching...');
    try {
      const response = await fetch(endpoint, {
        method: 'POST',
        credentials: 'omit',
        cache: 'no-store',
        headers: {
          'Content-Type': 'application/json',
          'Accept': 'application/json, text/event-stream',
          'MCP-Protocol-Version': protocol,
        },
        body: JSON.stringify({
          jsonrpc: '2.0',
          id,
          method: 'tools/call',
          params: { name: tool, arguments: { query, locale } },
        }),
      });
      if (response.status === 429) {
        const wait = response.headers.get('retry-after');
        say(`Too many requests from your address this minute${wait ? `; try again in ${wait} s` : ''}.`, true);
        return;
      }
      if (!response.ok) {
        say(`The server answered ${response.status}.`, true);
        return;
      }
      const answer = await answerOf(response, id);
      if (answer.error) {
        say(String(answer.error.message || 'The server refused the call.'), true);
        return;
      }
      const result = answer.result || {};
      if (result.isError) {
        const text = (result.content || [])
          .filter((part) => part && part.type === 'text')
          .map((part) => String(part.text))
          .join(' ');
        say(text || 'The search failed.', true);
        list.replaceChildren();
        return;
      }
      const results = (result.structuredContent && result.structuredContent.results) || [];
      render(results);
      say(results.length
        ? `${results.length} section${results.length === 1 ? '' : 's'} of the guide.`
        : 'Nothing in the guide matches. Try other words.');
    } catch (_) {
      say('The search could not reach the server.', true);
    } finally {
      button.disabled = false;
    }
  });
})();
''';
