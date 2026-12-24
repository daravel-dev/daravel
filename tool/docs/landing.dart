import 'dart:io';

import 'includes.dart';
import 'site.dart';

/// The test whose regions are the Dart side of the landing's tabs: the
/// `showcase-*` regions it runs. The table of README.md shows them too, and
/// that test compares it with them.
const String showcaseTest =
    'packages/daravel/test/docs/showcase_examples_test.dart';

/// The README whose table gives the PHP side of the tabs, and the heading of
/// that table.
const String showcaseReadme = 'README.md';
const String showcaseHeading = '## Laravel ↔ Daravel at a glance';

/// A Laravel ⇄ Daravel pair shown on the landing page: the PHP of [row] of
/// the README table (counted from 0), and as Dart the [regions] of
/// [showcaseTest] joined by an empty line, as the README cell of that row
/// joins them. The landing shows the code of the README, which the suite
/// runs.
final class _Pair {
  const _Pair(this.id, this.tab, this.row, this.regions, this.note);

  final String id;
  final Map<String, String> tab;
  final int row;
  final List<String> regions;
  final Map<String, String> note;
}

/// The code of every tab, in order. Throws a [StateError] for a region that
/// [showcaseTest] does not have or a row that the table of [showcaseReadme]
/// does not have (`generate.dart --check` calls it).
List<({String php, String dart})> landingCode() {
  final source = File(showcaseTest).readAsStringSync();
  final readme = File(showcaseReadme).readAsStringSync();
  final start = readme.indexOf('$showcaseHeading\n');
  if (start == -1) {
    throw StateError('No "$showcaseHeading" in $showcaseReadme.');
  }
  final end = readme.indexOf('\n## ', start + showcaseHeading.length);
  final table = readme.substring(start, end == -1 ? null : end);
  List<String> cells(String language) => [
    for (final block in RegExp(
      '^```$language\\n(.*?)\\n```\$',
      multiLine: true,
      dotAll: true,
    ).allMatches(table))
      block[1]!,
  ];
  final php = cells('php');
  final dart = cells('dart');
  return [
    for (final pair in _pairs)
      if (pair.row >= php.length || pair.row >= dart.length)
        throw StateError(
          'The table of $showcaseReadme has no row ${pair.row + 1}.',
        )
      else
        (
          php: php[pair.row],
          dart: _checked(
            [
              for (final region in pair.regions)
                extractRegion(source, region, showcaseTest),
            ].join('\n\n'),
            dart[pair.row],
            pair,
          ),
        ),
  ];
}

/// [code], when it is [shown], the Dart cell of [pair]'s row of the README
/// table; otherwise the tab would pair the PHP of one row with the Dart of
/// another.
String _checked(String code, String shown, _Pair pair) => code == shown
    ? code
    : throw StateError(
        'The Dart of row ${pair.row + 1} of the table of $showcaseReadme is '
        'not ${pair.regions.join(' + ')} of $showcaseTest (tab "${pair.id}").',
      );

const List<_Pair> _pairs = [
  _Pair(
    'routes',
    {'en': 'Routes and validation', 'id': 'Route dan validasi'},
    1,
    ['showcase-routes', 'showcase-routes-handler'],
    {
      'en':
          'The form request runs before the handler, answers 403 or 422 in '
          'Laravel’s format, and the same declaration documents the route in '
          'OpenAPI.',
      'id':
          'Form request dijalankan sebelum handler, menjawab 403 atau 422 '
          'dalam format Laravel, dan deklarasi yang sama mendokumentasikan '
          'route di OpenAPI.',
    },
  ),
  _Pair(
    'orm',
    {'en': 'Models and relations', 'id': 'Model dan relasi'},
    2,
    ['showcase-models'],
    {
      'en':
          'The same query builder, eager loading and pagination JSON, with '
          'columns and relations the compiler checks. `with` is a reserved '
          'word in Dart, hence `with_`.',
      'id':
          'Query builder, eager loading, dan JSON paginasi yang sama, dengan '
          'kolom dan relasi yang diperiksa compiler. `with` adalah kata kunci '
          'di Dart, jadi namanya `with_`.',
    },
  ),
  _Pair(
    'transactions',
    {'en': 'Transactions and queues', 'id': 'Transaksi dan queue'},
    3,
    ['showcase-transactions'],
    {
      'en':
          'Transactions follow the request’s zone: nested calls become '
          'savepoints, and jobs wait for the outer commit or are dropped on '
          'rollback.',
      'id':
          'Transaksi mengikuti zone request: panggilan bertingkat menjadi '
          'savepoint, dan job menunggu commit terluar atau dibuang saat '
          'rollback.',
    },
  ),
  _Pair(
    'cache',
    {'en': 'Cache, locks and limits', 'id': 'Cache, lock, dan limit'},
    5,
    ['showcase-cache', 'showcase-throttle'],
    {
      'en':
          'With several worker isolates, locks, the process cache and rate '
          'limits are kept by a coordinator in the main isolate: 60 per minute '
          'means 60 for the whole server, without Redis.',
      'id':
          'Dengan beberapa worker isolate, lock, cache proses, dan rate limit '
          'dijaga oleh coordinator di main isolate: 60 per menit berarti 60 '
          'untuk seluruh server, tanpa Redis.',
    },
  ),
  _Pair(
    'testing',
    {'en': 'Testing', 'id': 'Pengujian'},
    6,
    ['showcase-testing'],
    {
      'en':
          'Feature tests run the real kernel in memory, roll the database back '
          'after each test, and fake queues, events, storage, HTTP and time.',
      'id':
          'Feature test menjalankan kernel sungguhan di memori, me-rollback '
          'database setelah setiap test, dan memalsukan queue, event, storage, '
          'HTTP, dan waktu.',
    },
  ),
];

/// The test whose regions are the panel "Strings or typed": for each pair,
/// the region `strings-<id>` and the region `typed-<id>`. The test runs
/// both and checks that they do the same thing; the guide's "Getting
/// started" page includes the same regions.
const String waysTest =
    'packages/daravel/test/docs/strings_and_typed_test.dart';

/// A pair of the panel "Strings or typed": a [title], the labels of its two
/// sides ([strings], [typed]) and a [note], per language.
final class _Way {
  const _Way(this.id, this.title, this.strings, this.typed, this.note);

  final String id;
  final Map<String, String> title;
  final Map<String, String> strings;
  final Map<String, String> typed;
  final Map<String, String> note;
}

/// The code of every pair of the panel, in order. Throws a [StateError]
/// for a region that [waysTest] does not have (`generate.dart --check`
/// calls it).
List<({String strings, String typed})> waysCode() {
  final source = File(waysTest).readAsStringSync();
  return [
    for (final way in _ways)
      (
        strings: extractRegion(source, 'strings-${way.id}', waysTest),
        typed: extractRegion(source, 'typed-${way.id}', waysTest),
      ),
  ];
}

const List<_Way> _ways = [
  _Way(
    'middleware',
    {'en': 'Middleware', 'id': 'Middleware'},
    {'en': 'Alias strings', 'id': 'String alias'},
    {'en': 'Mw tokens', 'id': 'Token Mw'},
    {
      'en':
          'Typing `Mw.` lists the aliases and their parameters. A token is '
          'the alias string itself, so both forms mix in one list.',
      'id':
          'Mengetik `Mw.` menampilkan alias dan parameternya. Token adalah '
          'string alias itu sendiri, jadi kedua bentuk bisa dicampur dalam '
          'satu list.',
    },
  ),
  _Way(
    'query',
    {'en': 'Queries', 'id': 'Query'},
    {'en': 'Column names', 'id': 'Nama kolom'},
    {'en': 'Post.cols', 'id': 'Post.cols'},
    {
      'en':
          'The same SQL and bindings. `eq` on a `bool` column takes a `bool`, '
          'and a column renamed in the schema stops compiling after '
          '`dartisan model:sync`.',
      'id':
          'SQL dan binding yang sama. `eq` pada kolom `bool` menerima `bool`, '
          'dan kolom yang diganti namanya di schema berhenti dikompilasi '
          'setelah `dartisan model:sync`.',
    },
  ),
  _Way(
    'eager',
    {'en': 'Eager loading', 'id': 'Eager loading'},
    {'en': 'Relation names', 'id': 'Nama relasi'},
    {'en': 'User.rels', 'id': 'User.rels'},
    {
      'en':
          'The same queries. Each step of `User.rels.posts.comments` is '
          'checked against the models, and typing `User.rels.posts.` lists '
          'the relations of `Post`.',
      'id':
          'Query yang sama. Setiap langkah `User.rels.posts.comments` '
          'diperiksa terhadap model, dan mengetik `User.rels.posts.` '
          'menampilkan relasi `Post`.',
    },
  ),
  _Way(
    'validation',
    {'en': 'Validation', 'id': 'Validasi'},
    {'en': 'Rule strings', 'id': 'String aturan'},
    {'en': 'Rules chain', 'id': 'Rantai Rules'},
    {
      'en':
          'The same 422 and messages. Each rule is a method, so the editor '
          'lists the rules and their parameters, and a misspelt rule does '
          'not compile.',
      'id':
          '422 dan pesan yang sama. Setiap aturan adalah method, jadi editor '
          'menampilkan aturan dan parameternya, dan aturan yang salah eja '
          'tidak dikompilasi.',
    },
  ),
  _Way(
    'duration',
    {'en': 'Durations', 'id': 'Durasi'},
    {'en': 'Duration', 'id': 'Duration'},
    {'en': 'Shorthand', 'id': 'Singkatan'},
    {
      'en':
          '`10.minutes` is the same `Duration`. It is not a constant: where '
          'Dart needs one, write `const Duration(minutes: 10)`.',
      'id':
          '`10.minutes` adalah `Duration` yang sama. Ia bukan konstanta: di '
          'tempat Dart membutuhkannya, tulis `const Duration(minutes: 10)`.',
    },
  ),
];

const Map<String, Map<String, String>> _text = {
  'en': {
    'title': 'Daravel: a batteries-included web framework for Dart',
    'h1': 'Write like Laravel. Build with Dart. Accelerated by Rust.',
    'lede':
        'A batteries-included web framework for Dart: your app compiles to a '
        'native bundle you copy to the server. Routes, form requests, an Eloquent-style ORM, Sanctum tokens, queues '
        'and a scheduler, in Dart. The server is compiled ahead of time into '
        'one folder that you copy as is; it uses every core and runs next to '
        'your Laravel application on the same database. Its native HTTP core, '
        'written in Rust, is optional and experimental: one setting turns it '
        'on.',
    'start': 'Get started',
    'migrate': 'Migrating from Laravel',
    'copy': 'Copy',
    'agentTag': 'MCP · free, no account',
    'agentTitle': 'Give your coding agent the Daravel docs',
    'agentText':
        'The latest guide, from the main branch, in English and Indonesian, '
        'as a read-only MCP server at `https://mcp.daravel.dev/mcp`. Your agent '
        'searches and reads it with `docs_search`, `docs_read`, `docs_pages` '
        'and `conventions`.',
    'agentLabel': 'Add it to Claude Code',
    'agentOther':
        'Other clients take the URL as a remote (Streamable HTTP) server.',
    'agentPage': 'shows the rest.',
    'agentLocal':
        'is the local counterpart that also knows your project: its routes, '
        'schema, models and logs.',
    'waysTitle': 'Strings or typed: both are Daravel',
    'waysLede':
        'The strings you know from Laravel work as they are. Most also have a '
        'typed form, which the compiler checks and your editor completes, and '
        'in which a renamed column or relation is a compile error rather '
        'than a failing request. Use either, or mix them: each pair below '
        'runs in the test suite, which checks that both do the same thing.',
    'waysMore': 'The table of equivalents, and what takes only strings so far:',
    'whyTitle': 'What you get from Dart without losing Laravel',
    'whyLede':
        'Every point links to the chapter that explains it, and each is '
        'checked by the test suite.',
    'measuredTitle': 'Measured, not claimed',
    'measuredLede':
        'The benchmark harness builds the servers ahead of time and runs them '
        'next to a plain dart:io server on the same machine.',
    'startup': 'from start to the first answered request',
    'memory': 'idle memory with one worker, 12 MB with four',
    'throughput':
        'of plain dart:io throughput for GET /ping with four isolates',
    'source':
        'GitHub Actions Linux runner, 4 CPUs, benchmark run 40092549095. '
        'Method and every scenario:',
    'packagesTitle': 'Packages',
    'packagesLede': 'Published together on pub.dev under one version.',
    'planned': 'Planned',
    'footerLicense': 'MIT license',
    'footerTrademarks':
        'Laravel is a trademark of Laravel Holdings Inc.; Dart and Flutter are '
        'trademarks of Google LLC. Daravel is independent of both.',
  },
  'id': {
    'title': 'Daravel: framework web Dart yang serba lengkap',
    'h1': 'Write like Laravel. Build with Dart. Accelerated by Rust.',
    'lede':
        'Framework web Dart yang serba lengkap: aplikasi Anda dikompilasi '
        'menjadi bundle native yang tinggal disalin ke server. Route, form request, ORM gaya Eloquent, token Sanctum, queue, dan '
        'scheduler, dalam Dart. Server-nya dikompilasi AOT menjadi satu '
        'folder yang tinggal disalin apa adanya; ia memakai semua core dan '
        'berjalan berdampingan dengan aplikasi Laravel Anda di database yang '
        'sama. Core HTTP native-nya, yang ditulis dalam Rust, opsional dan '
        'masih eksperimental: satu setelan mengaktifkannya.',
    'start': 'Mulai',
    'migrate': 'Migrasi dari Laravel',
    'copy': 'Salin',
    'agentTag': 'MCP · gratis, tanpa akun',
    'agentTitle': 'Berikan dokumentasi Daravel ke coding agent Anda',
    'agentText':
        'Panduan terbaru, dari branch main, dalam bahasa Inggris dan '
        'Indonesia, sebagai server MCP read-only di `https://mcp.daravel.dev/mcp`. Agent Anda '
        'mencari dan membacanya dengan `docs_search`, `docs_read`, '
        '`docs_pages`, dan `conventions`.',
    'agentLabel': 'Tambahkan ke Claude Code',
    'agentOther':
        'Client lain menerima URL-nya sebagai server remote (Streamable HTTP).',
    'agentPage': 'menjelaskan sisanya.',
    'agentLocal':
        'adalah padanan lokalnya yang juga mengenal proyek Anda: route, '
        'schema, model, dan log-nya.',
    'waysTitle': 'String atau bertipe: keduanya Daravel',
    'waysLede':
        'String yang Anda kenal dari Laravel berfungsi apa adanya. Sebagian '
        'besar juga punya bentuk bertipe, yang diperiksa compiler dan '
        'dilengkapi editor Anda, dan di dalamnya kolom atau relasi yang '
        'diganti namanya menjadi error kompilasi, bukan request yang gagal. '
        'Pakai salah satunya, atau campur keduanya: setiap pasangan di bawah '
        'ini dijalankan oleh test suite, yang memeriksa bahwa keduanya '
        'melakukan hal yang sama.',
    'waysMore':
        'Tabel padanannya, dan apa yang untuk sekarang hanya menerima string:',
    'whyTitle': 'Yang Anda dapat dari Dart tanpa kehilangan Laravel',
    'whyLede':
        'Setiap poin menaut ke bab yang menjelaskannya, dan masing-masing '
        'diperiksa oleh test suite.',
    'measuredTitle': 'Diukur, bukan diklaim',
    'measuredLede':
        'Harness benchmark membangun server secara AOT dan menjalankannya '
        'berdampingan dengan server dart:io polos di mesin yang sama.',
    'startup': 'dari start sampai request pertama terjawab',
    'memory': 'memori idle dengan satu worker, 12 MB dengan empat',
    'throughput':
        'dari throughput dart:io polos untuk GET /ping dengan empat isolate',
    'source':
        'Runner Linux GitHub Actions, 4 CPU, run benchmark 40092549095. '
        'Metode dan semua skenario:',
    'packagesTitle': 'Paket',
    'packagesLede': 'Diterbitkan bersama di pub.dev dengan satu versi.',
    'planned': 'Direncanakan',
    'footerLicense': 'Lisensi MIT',
    'footerTrademarks':
        'Laravel adalah merek dagang Laravel Holdings Inc.; Dart dan Flutter '
        'adalah merek dagang Google LLC. Daravel tidak berafiliasi dengan '
        'keduanya.',
  },
};

/// (title, text, page) per language.
const Map<String, List<(String, String, String)>> _reasons = {
  'en': [
    (
      'One native bundle',
      'The application compiles ahead of time into machine code, with SQLite bundled. The server needs no SDK, runtime or source code.',
      'deployment.html',
    ),
    (
      'No reflection, no build step',
      'Generators write plain Dart into explicit registries, so the compiler sees exactly the code you read.',
      'architecture.html',
    ),
    (
      'Every core on one port',
      'A supervisor runs worker isolates, respawns crashes and drains on SIGTERM; a coordinator keeps locks and rate limits correct across them.',
      'architecture.html',
    ),
    (
      'Request state stays in its request',
      'Each request, job and command runs in its own zone, so facades and transactions never leak into another request.',
      'architecture.html',
    ),
    (
      'Next to Laravel, on the same database',
      'Tokens, bcrypt hashes, Crypt payloads, error JSON and shared tables are Laravel 12’s. Move one endpoint at a time.',
      'migrating-from-laravel.html',
    ),
    (
      'Routes that document themselves',
      'Declared validation and responses answer 403 and 422 before your handler and generate OpenAPI 3.1.',
      'routing.html',
    ),
    (
      'Guard rails included',
      'Hashing off the event loop, lints against SQL interpolation, and security and Laravel conformance suites in CI.',
      'security.html',
    ),
  ],
  'id': [
    (
      'Satu bundle native',
      'Aplikasi dikompilasi AOT menjadi kode mesin, dengan SQLite terbawa. Server tidak butuh SDK, runtime, atau source code.',
      'deployment.html',
    ),
    (
      'Tanpa reflection, tanpa langkah build',
      'Generator menulis Dart biasa ke registry yang eksplisit, jadi compiler melihat persis kode yang Anda baca.',
      'architecture.html',
    ),
    (
      'Semua core di satu port',
      'Supervisor menjalankan worker isolate, me-respawn yang crash, dan menguras request saat SIGTERM; coordinator menjaga lock dan rate limit tetap benar.',
      'architecture.html',
    ),
    (
      'State request tetap di request-nya',
      'Setiap request, job, dan command berjalan di zone sendiri, jadi facade dan transaksi tidak bocor ke request lain.',
      'architecture.html',
    ),
    (
      'Berdampingan dengan Laravel, di database yang sama',
      'Token, hash bcrypt, payload Crypt, JSON error, dan tabel bersama mengikuti Laravel 12. Pindahkan endpoint satu per satu.',
      'migrating-from-laravel.html',
    ),
    (
      'Route yang mendokumentasikan dirinya',
      'Validasi dan respons yang dideklarasikan menjawab 403 dan 422 sebelum handler, dan menghasilkan OpenAPI 3.1.',
      'routing.html',
    ),
    (
      'Pengaman bawaan',
      'Hashing di luar event loop, lint untuk interpolasi SQL, serta suite keamanan dan konformansi Laravel di CI.',
      'security.html',
    ),
  ],
};

const List<(String, Map<String, String>, bool)> _packages = [
  ('daravel', {'en': 'The framework.', 'id': 'Framework-nya.'}, false),
  (
    'dartisan_cli',
    {
      'en': 'Projects, generators, hot reload, migrations, native builds.',
      'id': 'Proyek, generator, hot reload, migrasi, build native.',
    },
    false,
  ),
  (
    'daravel_test',
    {
      'en':
          'TestClient, database helpers, fakes, Laravel conformance matchers.',
      'id': 'TestClient, helper database, fake, matcher konformansi Laravel.',
    },
    false,
  ),
  (
    'daravel_lints',
    {
      'en': 'Lint rules for Daravel applications.',
      'id': 'Aturan lint untuk aplikasi Daravel.',
    },
    false,
  ),
  (
    'daravel_horizon, daravel_socialite, daravel_reverb',
    {
      'en': 'Queue dashboard, OAuth sign-in, WebSockets.',
      'id': 'Dashboard queue, login OAuth, WebSocket.',
    },
    true,
  ),
  (
    'daragic',
    {
      'en': 'Laravel ⇄ Daravel project generator.',
      'id': 'Generator proyek Laravel ⇄ Daravel.',
    },
    true,
  ),
];

/// The landing page in [lang]; [docs] leads to the documentation and
/// [prefix] to the site root.
String landingPage({
  required String lang,
  required String docs,
  required String prefix,
  required String releaseVersion,
  required String Function(String page) link,
}) {
  final t = _text[lang]!;
  final tabs = StringBuffer();
  final panels = StringBuffer();
  final code = landingCode();
  for (final (index, pair) in _pairs.indexed) {
    final selected = index == 0;
    tabs.write(
      '<button role="tab" id="tab-${pair.id}" aria-controls="pair-${pair.id}" '
      'aria-selected="$selected" tabindex="${selected ? 0 : -1}" type="button">'
      '${escapeHtml(pair.tab[lang]!)}</button>',
    );
    panels.write(
      '<div class="pair" role="tabpanel" id="pair-${pair.id}" '
      'aria-labelledby="tab-${pair.id}"${selected ? '' : ' hidden'}>'
      '<div class="side"><h3>Laravel</h3><pre><code class="language-php">'
      '${escapeHtml(code[index].php)}</code></pre></div>'
      '<div class="seam" aria-hidden="true"></div>'
      '<div class="side"><h3>Daravel</h3><pre><code class="language-dart">'
      '${escapeHtml(code[index].dart)}</code></pre></div>'
      '<p class="note">${escapeHtml(pair.note[lang]!).replaceAllMapped(RegExp('`([^`]+)`'), (m) => '<code>${m[1]}</code>')}</p>'
      '</div>',
    );
  }
  String inline(String text) =>
      escapeHtml(text)
          .replaceAllMapped(RegExp('`([^`]+)`'), (m) => '<code>${m[1]}</code>');
  final wayCode = waysCode();
  final ways = [
    for (final (index, way) in _ways.indexed)
      '<article class="way" aria-labelledby="way-${way.id}">'
          '<h3 id="way-${way.id}">${escapeHtml(way.title[lang]!)}</h3>'
          '<div class="way-sides">'
          '<div class="way-side"><p class="way-label">'
          '${escapeHtml(way.strings[lang]!)}</p>'
          '<pre><code class="language-dart">'
          '${escapeHtml(wayCode[index].strings)}</code></pre></div>'
          '<div class="way-seam" aria-hidden="true"></div>'
          '<div class="way-side"><p class="way-label">'
          '${escapeHtml(way.typed[lang]!)}</p>'
          '<pre><code class="language-dart">'
          '${escapeHtml(wayCode[index].typed)}</code></pre></div>'
          '</div>'
          '<p class="way-note">${inline(way.note[lang]!)}</p>'
          '</article>',
  ].join();
  final reasons = [
    for (final (title, text, page) in _reasons[lang]!)
      '<div class="card"><dt><a href="${link(page)}">${escapeHtml(title)}</a></dt>'
          '<dd>${escapeHtml(text)}</dd></div>',
  ].join();
  final packages = [
    for (final (name, text, planned) in _packages)
      '<tr${planned ? ' class="planned"' : ''}><td>'
          '${planned ? escapeHtml(name) : '<a href="https://pub.dev/packages/$name">$name</a>'}'
          '</td><td>${escapeHtml(text[lang]!)}'
          '${planned ? ' (${t['planned']})' : ''}</td></tr>',
  ].join();
  const install = 'dart pub global activate dartisan_cli && dartisan new blog';
  // The command, in pieces that a narrow screen never breaks inside.
  const addMcpParts = [
    'claude mcp add',
    '--scope user',
    '--transport http',
    'daravel-docs',
    'https://mcp.daravel.dev/mcp',
  ];
  final addMcp = addMcpParts.join(' ');
  final addMcpHtml = addMcpParts.map((part) => '<span>$part</span>').join(' ');
  final local =
      '${link('dartisan.html')}#${lang == 'en' ? 'ai-coding-agents-mcp' : 'agen-ai-coding-mcp'}';
  return '''
${pageHead(title: t['title']!, prefix: prefix, lang: lang)}
<body>
$auroraCanvas
${topBar(prefix: prefix, docs: docs, lang: lang, releaseVersion: releaseVersion, enHref: '${prefix}index.html', idHref: '${prefix}id/index.html')}
<main id="content">
<section class="hero">
<h1>${escapeHtml(t['h1']!)}</h1>
<p class="lede">${escapeHtml(t['lede']!)}</p>
<div class="actions">
<a class="button primary" href="${docs}getting-started.html">${t['start']}</a>
<a class="button secondary" href="${docs}migrating-from-laravel.html">${t['migrate']}</a>
<span class="install"><code>$install</code><button type="button" data-copy="$install">${t['copy']}</button></span>
</div>
</section>
<section class="agent" aria-labelledby="agent-title">
<div class="agent-head">
<p class="agent-tag">${escapeHtml(t['agentTag']!)}</p>
<h2 id="agent-title">${escapeHtml(t['agentTitle']!)}</h2>
</div>
<p class="agent-text">${inline(t['agentText']!)}</p>
<div class="agent-connect">
<span class="agent-label">${escapeHtml(t['agentLabel']!)}</span>
<span class="install"><code>$addMcpHtml</code><button type="button" data-copy="$addMcp">${t['copy']}</button></span>
<p>${escapeHtml(t['agentOther']!)} <a href="https://mcp.daravel.dev">mcp.daravel.dev</a> ${escapeHtml(t['agentPage']!)}
<a href="$local"><code>dartisan mcp:serve</code></a> ${escapeHtml(t['agentLocal']!)}</p>
</div>
</section>
<section class="compare" aria-label="Laravel and Daravel">
<div class="tabs" role="tablist">$tabs</div>
$panels
</section>
<section class="section ways" aria-labelledby="ways-title">
<h2 id="ways-title">${escapeHtml(t['waysTitle']!)}</h2>
<p>${escapeHtml(t['waysLede']!)}</p>
<div class="way-list">$ways</div>
<p class="source">${escapeHtml(t['waysMore']!)} <a href="${link('getting-started.html')}#${lang == 'en' ? 'strings-or-typed' : 'string-atau-bertipe'}">${lang == 'en' ? 'Getting started' : 'Memulai'}</a>.</p>
</section>
<section class="section">
<h2>${escapeHtml(t['whyTitle']!)}</h2>
<p>${escapeHtml(t['whyLede']!)}</p>
<dl class="reasons">$reasons</dl>
</section>
<section class="section">
<h2>${escapeHtml(t['measuredTitle']!)}</h2>
<p>${escapeHtml(t['measuredLede']!)}</p>
<div class="measures">
<div class="measure card"><strong>14 ms</strong><span>${t['startup']}</span></div>
<div class="measure card"><strong>11 MB</strong><span>${t['memory']}</span></div>
<div class="measure card"><strong>78%</strong><span>${t['throughput']}</span><div class="bar" role="img" aria-label="78%"><i style="width:78%"></i></div></div>
</div>
<p class="source">${t['source']} <a href="${link('performance.html')}">${docs.contains('id/') ? 'Performa' : 'Performance'}</a>.</p>
</section>
<section class="section">
<h2>${t['packagesTitle']}</h2>
<p>${t['packagesLede']}</p>
<div class="packages-card"><table class="packages">$packages</table></div>
</section>
</main>
<footer class="footer">
<span>Daravel $releaseVersion</span>
<a href="https://github.com/daravel-dev/daravel">GitHub</a>
<a href="https://pub.dev/packages/daravel">pub.dev</a>
<a href="https://github.com/daravel-dev/daravel/blob/main/LICENSE">${t['footerLicense']}</a>
<span>${escapeHtml(t['footerTrademarks']!)}</span>
</footer>
${searchDialog(index: '${docs.replaceAll('id/', '')}search-index.json', base: docs.replaceAll('id/', ''), lang: lang)}
</body>
</html>
''';
}
