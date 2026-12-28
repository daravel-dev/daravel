import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:daravel/daravel.dart';
import 'package:daravel_mcp/daravel_mcp.dart';

import '../mcp/docs_server.dart' show BuildInfo, DocsSearch;
import '../mcp/guide.dart' show guideLocales, localeName;
import '../mcp/search.dart' show maxQueryLength, maxQueryWords, minQueryLength;
import 'aurora_css.dart';
import 'home_js.dart';

/// Where the stylesheet ([auroraCss]) of the home page is served.
const String homeCssPath = '/assets/aurora.css';

/// Where the script ([homeJs]) of the home page is served.
const String homeJsPath = '/assets/home.js';

/// Where the Daravel logo of the page, also its icon, is served
/// ([daravelLogoDataUri] decoded).
const String homeLogoPath = '/assets/logo.png';

/// A file of the home page: its [bytes], served at [path] as
/// [contentType], and linked as [url], [path] with a hash of the bytes
/// (`?v=` and 12 hex digits of their SHA-256), so a changed file has a
/// new URL and the old one can be cached for good.
final class HomeAsset {
  /// [bytes] at [path].
  HomeAsset(this.path, this.contentType, this.bytes)
    : url = '$path?v=${sha256.convert(bytes).toString().substring(0, 12)}';

  /// Where it is served.
  final String path;

  /// Its `Content-Type`.
  final String contentType;

  /// Its bytes.
  final List<int> bytes;

  /// [path] with the hash of [bytes].
  final String url;
}

/// The stylesheet, script and logo of the home page, encoded and hashed
/// once per call: a route file builds them when it registers the routes.
({HomeAsset css, HomeAsset js, HomeAsset logo}) homeAssets() => (
  css: HomeAsset(
    homeCssPath,
    'text/css; charset=utf-8',
    utf8.encode(auroraCss),
  ),
  js: HomeAsset(
    homeJsPath,
    'text/javascript; charset=utf-8',
    utf8.encode(homeJs),
  ),
  logo: HomeAsset(
    homeLogoPath,
    'image/png',
    UriData.parse(daravelLogoDataUri).contentAsBytes(),
  ),
);

/// The `Content-Security-Policy` of the home page: nothing but the site
/// itself, no inline script or style, `fetch` only to the site (its
/// `/mcp`), no framing, no `<base>`.
final String homePageCsp =
    (Csp()
          ..defaultSrc(['none'])
          ..scriptSrc(['self'])
          ..styleSrc(['self'])
          ..imgSrc(['self'])
          ..connectSrc(['self'])
          ..baseUri(['none'])
          ..formAction(['self'])
          ..frameAncestors(['none']))
        .render();

/// Whether [request]'s `Accept` prefers `text/html` to `application/json`:
/// it names `text/html` with a weight above 0, and `application/json` not
/// at all, with a lower weight, or with the same weight but after it. A
/// browser's `text/html,...,*/*;q=0.8` does; `*/*`, a missing `Accept` and
/// `application/json` do not.
bool prefersHtml(Request request) {
  double? html;
  double? json;
  var htmlFirst = false;
  for (final line in request.headers.all('accept')) {
    for (final range in line.split(',')) {
      final parts = range.split(';');
      final media = parts.first.trim().toLowerCase();
      var q = 1.0;
      for (final parameter in parts.skip(1)) {
        final [name, ...value] = parameter.split('=');
        if (name.trim().toLowerCase() == 'q' && value.length == 1) {
          q = double.tryParse(value.single.trim()) ?? 0;
        }
      }
      if (media == 'text/html' && html == null) {
        html = q;
        htmlFirst = json == null;
      } else if (media == 'application/json' && json == null) {
        json = q;
      }
    }
  }
  if (html == null || html <= 0) {
    return false;
  }
  return json == null || html > json || (html == json && htmlFirst);
}

/// `& < > " '` escaped, `/` kept: safe in text and in quoted attributes,
/// and the endpoint stays readable in the source.
const HtmlEscape _escape = HtmlEscape(
  HtmlEscapeMode(
    name: 'text and attributes',
    escapeLtGt: true,
    escapeQuot: true,
    escapeApos: true,
  ),
);

String _e(Object? value) => _escape.convert('$value');

/// The home page for people who open the server in a browser: what it is,
/// its [endpoint], how to connect, the tools and resources of [server]
/// (their names and titles), where the guide comes from, the limits
/// ([rateLimit] requests a minute, [maxBatchSize] messages a request, the
/// length and words of a query) and a search box that calls its
/// [DocsSearch] tool on [mcpPath] with [protocolVersion] (unless given, the
/// newest whose requests need no metadata). It links [assets] by their
/// hashed URLs. Every value is escaped.
String homePage({
  required McpServerDefinition server,
  required BuildInfo build,
  required String endpoint,
  required int rateLimit,
  required int maxBatchSize,
  required ({HomeAsset css, HomeAsset js, HomeAsset logo}) assets,
  String mcpPath = '/mcp',
  String? protocolVersion,
}) {
  final protocol = protocolVersion ?? mcpServerProtocolVersions.first;
  final version = _e(server.version);
  final revision = build.revision;
  final provenance = [
    if (revision.isNotEmpty)
      '<a href="https://github.com/daravel-dev/daravel/commit/${_e(revision)}">'
          '${_e(revision.substring(0, revision.length.clamp(0, 8)))}</a>',
    if (build.builtAt.isNotEmpty) _e(build.builtAt),
  ].join(' · ');
  final name = _e(server.name);
  final url = _e(endpoint);
  final json = _e(
    const JsonEncoder.withIndent('  ').convert({
      'mcpServers': {
        server.name: {'type': 'http', 'url': endpoint},
      },
    }),
  );
  final search = server.tools.whereType<DocsSearch>();
  final readOnly = server.tools.every(
    (t) =>
        t.annotations?.readOnlyHint == true &&
        t.annotations?.idempotentHint == true,
  );
  final structured = server.tools.every((t) => t.outputSchema != null);
  final toolsLead = [
    if (readOnly || structured)
      'Every tool ${[if (readOnly) 'is read-only and idempotent', if (structured) 'returns structured output'].join(' and ')}.',
    'A tool that takes arguments validates them before it runs.',
  ].join(' ');
  final messages = maxBatchSize == 1
      ? 'One JSON-RPC message per request: a batch of two or more is refused'
      : 'At most ${_e(maxBatchSize)} JSON-RPC messages per request';
  final languages = _e(
    [for (final locale in guideLocales) localeName(locale)].join(' and '),
  );
  final otherLocales = [
    for (final locale in guideLocales.skip(1))
      '<code>locale: "${_e(locale)}"</code>',
  ].join(', ');
  final locales = [
    for (final locale in guideLocales)
      '<option value="${_e(locale)}"${locale == guideLocales.first ? ' selected' : ''}>${_e(localeName(locale))}</option>',
  ].join('\n          ');
  final tools = [
    for (final tool in server.tools)
      '<li><code>${_e(tool.name)}</code><span>${_e(tool.title ?? '')}</span></li>',
  ].join('\n          ');
  final resources = [
    for (final resource in server.resources)
      '<li><code>${_e(resource.uri)}</code><span>${_e(resource.title ?? resource.description ?? '')}</span></li>',
    for (final template in server.resourceTemplates)
      '<li><code>${_e(template.uriTemplate)}</code><span>${_e(template.title ?? template.description ?? '')}</span></li>',
  ].join('\n          ');

  return '''
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>${_e(server.title ?? server.name)} over MCP</title>
<meta name="description" content="Search and read the Daravel guide from any MCP client at $url.">
<meta name="color-scheme" content="dark">
<meta name="theme-color" content="#0B0712">
<link rel="icon" type="image/png" href="${_e(assets.logo.url)}">
<link rel="stylesheet" href="${_e(assets.css.url)}">
<script src="${_e(assets.js.url)}" defer></script>
</head>
<body>
<div class="aurora" aria-hidden="true"><span class="blob blob-1"></span><span class="blob blob-2"></span><span class="blob blob-3"></span></div>
<header class="nav-wrap">
  <nav class="nav" aria-label="Page">
    <a class="brand" href="/"><span class="logo"><img src="${_e(assets.logo.url)}" alt="" width="24" height="24"></span>Daravel docs MCP</a>
    <ul class="nav-links">
      <li><a href="#connect">Connect</a></li>
      <li><a href="#tools">Tools</a></li>
      <li><a href="#limits">Limits</a></li>
      ${search.isEmpty ? '' : '<li><a href="#try">Try it</a></li>'}
    </ul>
    <span class="version-pill" title="The version of this server">v$version</span>
  </nav>
</header>
<main>
  <section class="hero" aria-labelledby="title">
    <p class="eyebrow">Model Context Protocol · Streamable HTTP · read-only</p>
    <h1 id="title" class="gradient">Daravel documentation over MCP</h1>
    <p class="lead">Search and read the Daravel guide in $languages, from any MCP client. No account and no key: add the endpoint and ask.</p>
    <div class="card endpoint">
      <span class="label">Endpoint</span>
      <code id="endpoint">$url</code>
      <button class="btn" type="button" data-copy="endpoint" hidden>Copy</button>
    </div>
  </section>

  <section id="connect" aria-labelledby="connect-title">
    <h2 id="connect-title" class="gradient">Connect</h2>
    <p class="section-lead">The server speaks Streamable HTTP without sessions; any client that takes a remote MCP server by URL can use it.</p>
    <div class="grid">
      <article class="card lift">
        <div class="card-head">
          <h3>Claude Code</h3>
          <button class="btn secondary small" type="button" data-copy="cmd-claude-code" hidden>Copy</button>
        </div>
        <p class="muted">One command adds it as <code>$name</code>.</p>
        <pre class="cmd" id="cmd-claude-code" tabindex="0">claude mcp add --scope user --transport http $name $url</pre>
      </article>
      <article class="card lift">
        <div class="card-head">
          <h3>Claude (claude.ai and desktop)</h3>
          <button class="btn secondary small" type="button" data-copy="cmd-connector" hidden>Copy</button>
        </div>
        <p class="muted">Add a custom connector in the settings, under Connectors, with this URL:</p>
        <pre class="cmd" id="cmd-connector" tabindex="0">$url</pre>
      </article>
      <article class="card lift">
        <div class="card-head">
          <h3>Other clients</h3>
          <button class="btn secondary small" type="button" data-copy="cmd-json" hidden>Copy</button>
        </div>
        <p class="muted">Clients configured with JSON take the endpoint as:</p>
        <pre class="cmd" id="cmd-json" tabindex="0">$json</pre>
      </article>
    </div>
  </section>

  <section id="tools" aria-labelledby="tools-title">
    <h2 id="tools-title" class="gradient">What it offers</h2>
    <p class="section-lead">$toolsLead</p>
    <div class="grid">
      <article class="card lift">
        <h3>Tools</h3>
        <ul class="prim">
          $tools
        </ul>
      </article>
      <article class="card lift">
        <h3>Resources</h3>
        <ul class="prim">
          $resources
        </ul>
      </article>
    </div>
  </section>

  <section id="limits" aria-labelledby="limits-title">
    <h2 id="limits-title" class="gradient">Version and limits</h2>
    <div class="card">
      <dl class="facts">
        <div><dt>Guide</dt><dd>By default from the <strong>main</strong> branch, $languages${otherLocales.isEmpty ? '' : ' ($otherLocales)'}</dd></div>
        ${provenance.isEmpty ? '' : '<div><dt>Build</dt><dd>$provenance</dd></div>'}
        <div><dt>Rate limit</dt><dd>${_e(rateLimit)} requests a minute per client on <code>${_e(mcpPath)}</code> (an IPv4 address, or an IPv6 /64), then <code>429</code></dd></div>
        <div><dt>Messages</dt><dd>$messages</dd></div>
        <div><dt>Searches</dt><dd>${_e(minQueryLength)} to ${_e(maxQueryLength)} characters and at most ${_e(maxQueryWords)} distinct words a query</dd></div>
        <div><dt>Sessions</dt><dd>None: every request stands alone. The only state kept is the rate limit's count of the current minute for each IPv4 address or IPv6 /64</dd></div>
      </dl>
    </div>
  </section>
${search.isEmpty ? '' : '''

  <section id="try" aria-labelledby="try-title">
    <h2 id="try-title" class="gradient">Try a search</h2>
    <p class="section-lead">This box calls <code>${_e(search.first.name)}</code> on <code>${_e(mcpPath)}</code> as an MCP client would, and counts towards your rate limit.</p>
    <div class="card">
      <p class="nojs">The search box and the copy buttons need JavaScript; everything else on this page works without it.</p>
      <form id="try-form" class="search" role="search" data-endpoint="${_e(mcpPath)}" data-protocol="${_e(protocol)}" data-tool="${_e(search.first.name)}" hidden>
        <input id="try-query" class="field" type="search" name="query" placeholder="rate limit, validation rules, queue retry..." minlength="${_e(minQueryLength)}" maxlength="${_e(maxQueryLength)}" required aria-label="Search the guide" autocomplete="off">
        <select class="field" name="locale" aria-label="Language of the guide">
          $locales
        </select>
        <button class="btn" type="submit">Search</button>
      </form>
      <p id="try-status" class="status" role="status" aria-live="polite"></p>
      <ol id="try-results" class="results"></ol>
    </div>
  </section>'''}
</main>
<footer>
  <p>The <code>$name</code> server ${_e(server.version)}, built with Daravel. MCP clients use <code>${_e(mcpPath)}</code>; <code>/</code> answers JSON to clients that do not ask for HTML.</p>
  <p><a href="https://daravel.dev">daravel.dev</a></p>
</footer>
</body>
</html>
''';
}
