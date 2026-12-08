import 'dart:convert';

import 'package:daravel/daravel.dart'
    show daravelFaviconDataUri, daravelLogoDataUri;

/// Renders the welcome landing page served at `/`.
///
/// Views are plain Dart until the Blade-compatible compiler lands (ADR-018).
/// Every dynamic value passes through [escape] so the page is XSS-safe.
///
/// The "Aurora" look: a dark canvas with three slowly drifting, blurred
/// blobs behind glass cards. The page is self-contained (inline CSS, no
/// script, no web fonts): the font names fall back to the system's. The
/// blobs move only under `prefers-reduced-motion: no-preference`, and on
/// screens of 640px and less they neither blur nor move.
String welcomePage({
  required String appName,
  required String environment,
  required String dartVersion,
  required String frameworkVersion,
  required String requestId,
}) {
  final name = escape(appName);
  return '''
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="color-scheme" content="dark">
<title>$name</title>
<link rel="icon" type="image/png" href="$daravelFaviconDataUri">
<style>
  :root {
    --obsidian: #040207; --ink: #0b0712; --ink-2: #120b1c; --mist: #f9f6fa;
    --indigo: #4632c9; --violet: #9965e8; --lavender: #af98e4; --plum: #41234e;
    --terracotta: #c96b4b; --terracotta-light: #e28a69;
    --fg: #f3eef8; --fg-muted: #a79cb6; --on-mist: #1b1325; --on-mist-muted: #4a3f58;
    --success: #7fd69a; --line: rgb(255 255 255 / .1);
    --sans: "Inter", ui-sans-serif, system-ui, -apple-system, "Segoe UI", Roboto, sans-serif;
    --display: "Plus Jakarta Sans", ui-sans-serif, system-ui, -apple-system, "Segoe UI", Roboto, sans-serif;
    --mono: "Geist Mono", ui-monospace, SFMono-Regular, Menlo, Consolas, monospace;
  }
  * { box-sizing: border-box; }
  html { background: var(--ink); color-scheme: dark; }
  body { margin: 0; min-height: 100vh; color: var(--fg); font: 16px/1.6 var(--sans);
         -webkit-font-smoothing: antialiased; }
  a { color: var(--lavender); text-decoration: none; text-underline-offset: 3px; }
  a:hover { text-decoration: underline; }
  :focus-visible { outline: 2px solid var(--lavender); outline-offset: 2px; }
  code { font-family: var(--mono); font-size: .875em; background: var(--ink-2);
         border: 1px solid var(--line); border-radius: .375rem; padding: .1em .35em; }

  .aurora { position: fixed; inset: 0; z-index: -10; pointer-events: none; overflow: hidden;
            background: radial-gradient(70% 50% at 50% -12%, rgb(153 101 232 / .16), transparent 72%); }
  .aurora i { position: absolute; display: block; border-radius: 9999px; }
  .aurora i:nth-child(1) { top: -38vmax; left: -24vmax; width: 76vmax; height: 76vmax;
    background: radial-gradient(closest-side, rgb(153 101 232 / .3), rgb(153 101 232 / .09) 55%, transparent); }
  .aurora i:nth-child(2) { top: 6vh; right: -42vmax; width: 86vmax; height: 86vmax;
    background: radial-gradient(closest-side, rgb(65 35 78 / .8), rgb(65 35 78 / .28) 55%, transparent); }
  .aurora i:nth-child(3) { bottom: -44vmax; left: 16vw; width: 66vmax; height: 66vmax;
    background: radial-gradient(closest-side, rgb(201 107 75 / .15), transparent); }
  @media (min-width: 641px) {
    .aurora i { filter: blur(48px); }
  }
  @media (min-width: 641px) and (prefers-reduced-motion: no-preference) {
    .aurora i { animation: aurora-drift 34s ease-in-out infinite alternate; will-change: transform; }
    .aurora i:nth-child(2) { animation-duration: 43s; animation-direction: alternate-reverse; }
    .aurora i:nth-child(3) { animation-duration: 38s; animation-delay: -14s; }
  }
  @keyframes aurora-drift {
    0% { transform: translate3d(0, 0, 0) scale(1); }
    50% { transform: translate3d(4vw, 3vh, 0) scale(1.06); }
    100% { transform: translate3d(-3vw, 6vh, 0) scale(.96); }
  }

  .glass { position: relative; border: 1px solid var(--line); border-radius: 1rem;
    background: linear-gradient(to bottom, rgb(255 255 255 / .04), transparent 7rem), rgb(255 255 255 / .05);
    -webkit-backdrop-filter: blur(24px); backdrop-filter: blur(24px);
    box-shadow: 0 32px 64px -24px var(--obsidian), 0 0 80px -24px rgb(153 101 232 / .45); }
  @supports not ((backdrop-filter: blur(1px)) or (-webkit-backdrop-filter: blur(1px))) {
    .glass, .agent.glass { background: var(--ink); }
  }

  .nav { position: sticky; top: .75rem; z-index: 10; width: min(1088px, calc(100% - 1.5rem));
    margin: .75rem auto 0; display: flex; align-items: center; gap: .75rem;
    padding: .375rem .5rem .375rem .375rem; border-radius: 9999px; color: var(--on-mist);
    background: rgb(249 246 250 / .9);
    -webkit-backdrop-filter: blur(16px) saturate(1.4); backdrop-filter: blur(16px) saturate(1.4);
    box-shadow: inset 0 1px 0 rgb(255 255 255 / .8), 0 0 0 1px rgb(255 255 255 / .1),
      0 12px 32px -12px rgb(4 2 7 / .9), 0 0 56px -14px rgb(153 101 232 / .6); }
  .nav :focus-visible { outline-color: var(--indigo); }
  .brand { display: flex; align-items: center; gap: .625rem; min-width: 0;
           font: 700 1rem/1.2 var(--display); letter-spacing: -.01em; }
  .brand span { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  .tile { flex: none; width: 2.5rem; height: 2.5rem; border-radius: .75rem; overflow: hidden;
          background: var(--obsidian);
          box-shadow: 0 0 0 1px rgb(4 2 7 / .2), 0 6px 20px -6px rgb(70 50 201 / .8); }
  .tile img { display: block; width: 100%; height: 100%; }
  .links { display: flex; gap: .125rem; margin-left: auto; }
  .links a { color: var(--on-mist); font-size: .9375rem; font-weight: 500;
             padding: .4375rem .875rem; border-radius: 9999px; }
  .links a:hover { color: var(--indigo); background: rgb(70 50 201 / .08); text-decoration: none; }
  .env { flex: none; display: inline-flex; align-items: center; gap: .5rem;
         padding: .4375rem .875rem; border-radius: 9999px; font-size: .875rem;
         color: var(--on-mist-muted); background: rgb(27 19 37 / .06); }
  .dot { width: .5rem; height: .5rem; border-radius: 9999px; background: var(--success);
         box-shadow: 0 0 0 3px rgb(127 214 154 / .25); }

  main { width: min(1088px, calc(100% - 2.5rem)); margin: 0 auto;
         padding: clamp(3.5rem, 9vw, 6.5rem) 0 2.5rem; }
  .status { display: inline-flex; align-items: center; gap: .625rem; padding: .375rem .875rem;
            border-radius: 9999px; font-size: .875rem; color: var(--fg); }
  h1 { font: 800 clamp(2.5rem, 6.4vw, 4.5rem)/1.04 var(--display); letter-spacing: -.035em;
       margin: 1.5rem 0 1.25rem; color: var(--lavender); }
  @supports ((-webkit-background-clip: text) or (background-clip: text)) {
    h1 span { background: linear-gradient(100deg, var(--lavender) 10%, var(--terracotta-light) 95%);
              -webkit-background-clip: text; background-clip: text; color: transparent; }
  }
  .lead { font-size: clamp(1.0625rem, 1.6vw, 1.1875rem); color: var(--fg-muted);
          max-width: 36rem; margin: 0 0 2rem; }
  .actions { display: flex; flex-wrap: wrap; gap: .75rem; }
  .btn { display: inline-flex; align-items: center; padding: .75rem 1.25rem; border-radius: .75rem;
         font-weight: 600; font-size: .9375rem; color: var(--fg); }
  .btn:hover { text-decoration: none; }
  .btn-primary { background: var(--indigo);
    box-shadow: inset 0 1px 0 rgb(255 255 255 / .18), 0 12px 32px -12px rgb(70 50 201 / .9); }
  .btn.glass { border-radius: .75rem; }

  .agent { display: grid; grid-template-columns: minmax(0, 1fr) minmax(0, 1.2fr); gap: .5rem 3rem;
           align-items: end; margin-top: clamp(2.5rem, 6vw, 4rem); padding: 1.75rem 2rem;
           border-color: rgb(175 152 228 / .38);
           background: linear-gradient(110deg, rgb(70 50 201 / .2), rgb(153 101 232 / .08) 45%, rgb(201 107 75 / .1)),
             rgb(255 255 255 / .04);
           box-shadow: 0 32px 64px -24px var(--obsidian), 0 0 96px -20px rgb(153 101 232 / .6); }
  .agent::before { content: ""; position: absolute; top: -1px; left: 2rem; right: 2rem; height: 1px;
    background: linear-gradient(90deg, transparent, var(--lavender), var(--terracotta-light), transparent); }
  .agent .tag { display: inline-flex; align-items: center; gap: .5rem; margin: 0 0 .625rem; padding: .25rem .75rem;
         border-radius: 9999px; font-size: .8125rem; font-weight: 600; color: var(--lavender);
         background: rgb(175 152 228 / .12); border: 1px solid rgb(175 152 228 / .25); }
  .agent h2 { font: 800 clamp(1.5rem, 2.6vw, 1.875rem)/1.15 var(--display); letter-spacing: -.02em;
              margin: 0 0 .625rem; color: var(--fg); }
  .agent p { margin: 0; color: var(--fg-muted); font-size: .9375rem; }
  .agent .connect { grid-column: 1 / -1; margin-top: 1rem; }
  .agent .label { display: block; margin-bottom: .375rem; font-size: .8125rem; font-weight: 600; color: var(--fg-muted); }
  .agent pre { width: fit-content; max-width: 100%; margin: 0 0 .75rem; border-color: rgb(175 152 228 / .3); }
  .agent pre code { -webkit-user-select: all; user-select: all; }
  .agent pre span { white-space: nowrap; }
  .agent .more { font-size: .875rem; }
  .agent .more a { font-weight: 600; }

  .grid { display: grid; gap: 1rem; margin-top: clamp(3rem, 7vw, 5rem);
          grid-template-columns: repeat(2, minmax(0, 1fr)) minmax(0, 1.1fr); }
  .card { display: flex; flex-direction: column; gap: .375rem; padding: 1.375rem 1.5rem 1.5rem;
          color: var(--fg); overflow: hidden; }
  .card h2 { font: 700 1.0625rem/1.35 var(--display); letter-spacing: -.01em; margin: 0; }
  .card p { margin: 0; color: var(--fg-muted); font-size: .9375rem; }
  a.card:hover { text-decoration: none; border-color: rgb(255 255 255 / .2); }
  a.card::after { content: ""; position: absolute; inset: 0; border-radius: inherit; pointer-events: none;
    background: radial-gradient(70% 90% at 80% 0%, rgb(175 152 228 / .14), transparent 70%); opacity: 0; }
  a.card:hover::after { opacity: 1; }
  .card .to { margin-top: auto; padding-top: .75rem; color: var(--lavender); font-size: .875rem; font-weight: 500; }
  a.card:hover .to { text-decoration: underline; }
  .steps { grid-column: 3; grid-row: 1 / span 2; }
  .api { grid-column: 1 / -1; }
  pre { margin: .5rem 0 0; padding: 1rem 1.25rem; overflow-x: auto; background: var(--obsidian);
        border: 1px solid var(--line); border-radius: .75rem; font: .8125rem/1.8 var(--mono); color: var(--fg); }
  pre code { font-size: inherit; background: none; border: 0; padding: 0; }
  pre .c { color: var(--fg-muted); }

  footer { width: min(1088px, calc(100% - 2.5rem)); margin: 0 auto; padding: 1.5rem 0 2.5rem;
           display: flex; flex-wrap: wrap; justify-content: space-between; gap: .5rem 1.5rem;
           border-top: 1px solid var(--line); color: var(--fg-muted); font-size: .875rem; }
  footer div { display: flex; flex-wrap: wrap; gap: .5rem 1.25rem; }

  @media (prefers-reduced-motion: no-preference) {
    .agent, .grid > * { animation: rise .22s cubic-bezier(.2, .8, .2, 1) both; }
    a.card::after { transition: opacity .2s ease; }
  }
  @media (hover: hover) and (prefers-reduced-motion: no-preference) {
    a.card, .btn { transition: translate .2s ease, border-color .2s ease, box-shadow .2s ease; }
    a.card:hover { translate: 0 -2px;
      box-shadow: 0 32px 64px -24px var(--obsidian), 0 0 96px -20px rgb(153 101 232 / .6); }
    .btn:hover { translate: 0 -1px; }
  }
  @keyframes rise { from { opacity: 0; transform: translate(0, .5rem) scale(.96); } }
  @media (max-width: 960px) {
    .agent { grid-template-columns: minmax(0, 1fr); align-items: start; }
    .agent .connect { margin-top: .5rem; }
    .grid { grid-template-columns: repeat(2, minmax(0, 1fr)); }
    .steps { grid-column: 1 / -1; grid-row: auto; }
  }
  @media (max-width: 640px) {
    .glass { -webkit-backdrop-filter: blur(16px); backdrop-filter: blur(16px); }
    .links { display: none; }
    .env { margin-left: auto; }
    .grid { grid-template-columns: minmax(0, 1fr); }
    .agent { padding: 1.375rem 1.25rem; }
    .agent::before { left: 1.25rem; right: 1.25rem; }
    .agent pre { white-space: pre-wrap; }
  }
</style>
</head>
<body>
<div class="aurora" aria-hidden="true"><i></i><i></i><i></i></div>

<header class="nav">
  <div class="brand"><div class="tile"><img src="$daravelLogoDataUri" alt="Daravel logo" width="40" height="40"></div><span>$name</span></div>
  <nav class="links" aria-label="Daravel">
    <a href="https://daravel.dev">Guide</a>
    <a href="https://mcp.daravel.dev">MCP</a>
    <a href="https://github.com/daravel-dev/daravel">GitHub</a>
  </nav>
  <div class="env" title="APP_ENV"><span class="dot"></span>${escape(environment)}</div>
</header>

<main>
  <div class="status glass"><span class="dot"></span>Running on Daravel ${escape(frameworkVersion)}</div>
  <h1><span>Batteries included,<br>compiled to native Dart.</span></h1>
  <p class="lead">Your application is up. Read the guide, give your coding agent the docs, or
  scaffold your first model with <code>dartisan</code>.</p>
  <div class="actions">
    <a class="btn btn-primary" href="https://daravel.dev">Read the guide</a>
    <a class="btn glass" href="https://github.com/daravel-dev/daravel">Browse the source</a>
  </div>

  <section class="agent glass" aria-labelledby="agent">
    <div>
      <p class="tag">MCP &middot; free, no account</p>
      <h2 id="agent">Give your coding agent the Daravel docs</h2>
    </div>
    <p>The latest guide, from the main branch, in English and Indonesian, as a read-only MCP server at
    <code>https://mcp.daravel.dev/mcp</code>. Your agent searches and reads it with
    <code>docs_search</code>, <code>docs_read</code>, <code>docs_pages</code> and <code>conventions</code>.</p>
    <div class="connect">
      <span class="label">Add it to Claude Code</span>
<pre><code><span>claude mcp add</span> <span>--scope user</span> <span>--transport http</span> <span>daravel-docs</span> <span>https://mcp.daravel.dev/mcp</span></code></pre>
      <p class="more">Other clients take the URL as a remote (Streamable HTTP) server.
      <a href="https://mcp.daravel.dev">mcp.daravel.dev</a> shows the rest.</p>
    </div>
  </section>

  <div class="grid">
    <a class="card glass" href="https://daravel.dev">
      <h2>Guide</h2>
      <p>Routing, validation, the ORM, auth, queues, testing and deployment, in English and Indonesian.</p>
      <span class="to">daravel.dev</span>
    </a>
    <a class="card glass" href="https://daravel.dev/docs/1.x/dartisan.html#ai-coding-agents-mcp">
      <h2>This project, to your agent</h2>
      <p><code>dartisan mcp:serve</code> is the local counterpart: it also knows this project's routes, schema, models and logs.</p>
      <span class="to">daravel.dev/docs/1.x/dartisan.html</span>
    </a>
    <a class="card glass" href="https://daravel.dev/parity.html">
      <h2>Laravel &harr; Daravel</h2>
      <p>Routing, validation, migrations and tests, side by side.</p>
      <span class="to">daravel.dev/parity.html</span>
    </a>
    <a class="card glass" href="https://github.com/daravel-dev/daravel">
      <h2>Source on GitHub</h2>
      <p>The framework, the <code>dartisan</code> CLI, the testing toolkit and this starter.</p>
      <span class="to">github.com/daravel-dev/daravel</span>
    </a>
    <div class="card glass steps">
      <h2>Next steps</h2>
<pre><code><span class="c"># serve, with hot reload</span>
dartisan serve --watch

<span class="c"># a model with its migration,</span>
<span class="c"># factory, seeder and controller</span>
dartisan make:model Post --all
dartisan migrate --seed

dartisan route:list
dartisan test
dartisan build <span class="c"># native AOT bundle</span></code></pre>
    </div>
    <div class="card glass api">
      <h2>Try the API</h2>
      <p><a href="/api/ping"><code>GET /api/ping</code></a>, <a href="/up"><code>GET /up</code></a> and
      <a href="/up/ready"><code>GET /up/ready</code></a> answer JSON with a request id.
      Locally, <a href="/docs/api">/docs/api</a> lists every route with its schemas and lets you send requests.</p>
    </div>
  </div>
</main>

<footer>
  <div>
    <span>Daravel ${escape(frameworkVersion)}</span>
    <span>Dart ${escape(dartVersion)}</span>
    <span>APP_ENV=${escape(environment)}</span>
    <span>Request ${escape(requestId)}</span>
  </div>
  <span>This page is <code>lib/resources/views/welcome_page.dart</code></span>
</footer>
</body>
</html>
''';
}

/// HTML-escapes [value] (same character set as Laravel's `e()` helper).
String escape(String value) =>
    const HtmlEscape(HtmlEscapeMode.element)
        .convert(value)
        .replaceAll('"', '&quot;')
        .replaceAll("'", '&#39;');
