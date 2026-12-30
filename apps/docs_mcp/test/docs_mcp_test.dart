import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:daravel/daravel.dart';
import 'package:daravel_mcp/daravel_mcp.dart';
import 'package:daravel_mcp/testing.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:dartisan_cli/dartisan_cli.dart'
    show daravelConventions, guidePages, searchGuide;
import 'package:docs_mcp/build_info.dart';
import 'package:docs_mcp/mcp/docs_server.dart';
import 'package:docs_mcp/mcp/guide.dart' show guideLocales, mainGuide;
import 'package:docs_mcp/mcp/search.dart';
import 'package:docs_mcp/web/home_page.dart';
import 'package:test/test.dart';

import '../bootstrap/app.dart';

void main() {
  late Application app;
  late TestClient http;
  late McpTestClient mcp;

  Future<void> boot([
    Map<String, String> env = const {},
    BuildInfo build = buildInfo,
  ]) async {
    app = await bootTestApp(
      ({basePath, env}) =>
          createApp(basePath: basePath, env: env, build: build),
      env: {
        'APP_URL': 'https://mcp.daravel.dev',
        'DOCS_MCP_VERSIONS_DIR': '',
        ...env,
      },
    );
    http = TestClient(app);
    mcp = McpTestClient(http);
  }

  Future<void> expectVersions(List<String> versions) async {
    final tools = (await mcp.listTools()).result!['tools'] as List;
    for (final tool in tools.cast<Map<String, Object?>>()) {
      if (tool['name'] == 'conventions') continue;
      final input = tool['inputSchema'] as Map;
      expect(input['required'] ?? const <String>[], isNot(contains('version')));
      final properties = input['properties'] as Map;
      expect((properties['version'] as Map)['enum'], versions);
      expect((tool['outputSchema'] as Map)['required'], contains('version'));
    }
  }

  group('/mcp', () {
    tearDown(() => app.shutdown());
    setUp(() async {
      await boot();
      (await mcp.initialize()).assertSuccessful();
    });

    test('initialize: the server, its instructions, no session', () {
      expect(mcp.sessionId, isNull);
      final info = mcp.serverInfo!;
      expect(info['serverInfo'], containsPair('name', 'daravel-docs'));
      expect(info['serverInfo'], containsPair('version', daravelVersion));
      expect(info['instructions'], isNot(contains('Revision:')));
      expect(info['instructions'], isNot(contains('Built at')));
      expect(info['instructions'], contains('docs_search'));
      expect(info['instructions'], contains('from its main branch'));
    });

    test('a client of 2026-07-28 needs no initialize', () async {
      final modern = McpTestClient(http, protocolVersion: '2026-07-28');
      final discovered = await modern.request('server/discover');
      discovered.assertSuccessful();
      expect(discovered.result!['supportedVersions'], contains('2026-07-28'));
      expect(
        discovered.result!['instructions'],
        mcp.serverInfo!['instructions'],
      );
      (await modern.listTools()).assertToolExists('docs_search');
      (await modern.callTool('docs_search', {'query': 'rate limit'}))
        ..assertToolSucceeded()
        ..assertStructured({
          'version': 'main',
          'results': searchGuide('rate limit'),
        });
      final pages = await modern.listResources();
      final uri = ((pages.result!['resources']! as List).first as Map)['uri'];
      (await modern.readResource(uri as String)).assertSuccessful();
      expect(modern.sessionId, isNull);
    });

    test('tools/list: four read-only, idempotent tools', () async {
      await expectVersions(['main']);
      (await mcp.callTool('docs_pages', {'version': '1.29'}))
        ..assertToolFailed()
        ..assertTextContains('Choose one of: main.');
      final list = await mcp.listTools();
      list.assertSuccessful();
      expect(list.toolNames, [
        'docs_search',
        'docs_read',
        'docs_pages',
        'conventions',
      ]);
      final search = (list.result!['tools']! as List)
          .cast<Map<String, Object?>>()
          .firstWhere((tool) => tool['name'] == 'docs_search');
      expect(
        search['description'],
        allOf(contains('the main branch'), isNot(contains(daravelVersion))),
      );
      for (final tool
          in (list.result!['tools']! as List).cast<Map<String, Object?>>()) {
        expect(
          tool['annotations'],
          allOf(
            containsPair('readOnlyHint', true),
            containsPair('idempotentHint', true),
          ),
          reason: '${tool['name']}',
        );
        expect(
          tool['outputSchema'],
          isA<Map<String, Object?>>(),
          reason: '${tool['name']}',
        );
      }
    });

    test('docs_search returns what searchGuide finds', () async {
      final english = await mcp.callTool('docs_search', {
        'query': 'rate limit',
        'limit': 3,
      });
      english
        ..assertToolSucceeded()
        ..assertStructured({
          'version': 'main',
          'results': searchGuide('rate limit', limit: 3),
        });
      final results = english.structured!['results']! as List;
      expect(results, hasLength(3));
      expect(english.text, contains('## '));

      final indonesian = await mcp.callTool('docs_search', {
        'query': 'validasi',
        'locale': 'id',
      });
      indonesian.assertToolSucceeded();
      final pages = [
        for (final result in indonesian.structured!['results']! as List)
          (result as Map)['page'],
      ];
      expect(pages, isNotEmpty);
      expect(pages, everyElement(startsWith('id/')));
    });

    test('docs_search validates its arguments', () async {
      (await mcp.callTool('docs_search', {
        'query': 'x',
      })).assertToolValidationErrors(['query']);
      (await mcp.callTool(
        'docs_search',
        {},
      )).assertToolValidationErrors(['query']);
      (await mcp.callTool('docs_search', {
        'query': 'q' * 101,
      })).assertToolValidationErrors(['query']);
      (await mcp.callTool('docs_search', {
        'query': 'routing',
        'limit': 11,
        'locale': 'fr',
      })).assertToolValidationErrors(['limit', 'locale'], exact: true);
      (await mcp.callTool('docs_search', {
        'query': 'routing',
        'limit': 0,
      })).assertToolValidationErrors(['limit']);
    });

    test('docs_search looks for at most 8 distinct words', () async {
      // Nine words of two characters or more: refused before searching.
      (await mcp.callTool('docs_search', {
          'query': 'aa bb cc dd ee ff gg hh ii',
        }))
        ..assertToolValidationErrors(['query'])
        ..assertTextContains('The query has 9 words; at most 8');
      // Repeated words and one-letter ones are not counted (as searched).
      (await mcp.callTool('docs_search', {
        'query': 'aa bb cc dd ee ff gg hh AA x y z',
      })).assertToolSucceeded();
      (await mcp.callTool('docs_search', {
        'query': 'route model binding validation rules queue job retry',
      })).assertToolSucceeded();
    });

    test(
      'docs_read: a whole page, by name or as docs_search names it',
      () async {
        final read = await mcp.callTool('docs_read', {'page': 'routing'});
        read
          ..assertToolSucceeded()
          ..assertStructured({
            'page': 'routing',
            'locale': 'en',
            'title': 'Routing',
            'markdown': guidePages['routing.md'],
          });
        expect(
          read.text,
          'Daravel guide (main)\n\n${guidePages['routing.md']}',
        );

        (await mcp.callTool('docs_read', {
          'page': 'routing.md',
        })).assertStructured({'page': 'routing', 'locale': 'en'});
        (await mcp.callTool('docs_read', {
          'page': 'id/routing.md',
        })).assertStructured({
          'page': 'routing',
          'locale': 'id',
          'markdown': guidePages['id/routing.md'],
        });
        (await mcp.callTool('docs_read', {
          'page': 'feature-flags',
          'locale': 'id',
        })).assertStructured({'locale': 'id'});
      },
    );

    test('docs_read: one section', () async {
      final section = await mcp.callTool('docs_read', {
        'page': 'mcp',
        'section': 'Tools',
      });
      section.assertToolSucceeded();
      final markdown = section.structured!['markdown']! as String;
      expect(markdown, startsWith('## Tools\n'));
      expect(markdown, contains('### The request\'s zone'));
      expect(markdown, isNot(contains('## Resources, templates and prompts')));
      expect(guidePages['mcp.md'], contains(markdown));

      // As docs_search returns a heading, and with its #s.
      final sub = await mcp.callTool('docs_read', {
        'page': 'mcp.md',
        'section': '### progress, logs and CANCELLATION',
      });
      expect(
        sub.structured!['markdown'],
        startsWith('### Progress, logs and cancellation\n'),
      );
      expect(sub.structured!['markdown'], isNot(contains('## Resources')));
    });

    test('docs_read: unknown pages and sections are tool errors', () async {
      (await mcp.callTool('docs_read', {'page': 'nope'}))
        ..assertToolFailed()
        ..assertTextContains('There is no page "nope" in the English guide')
        ..assertTextContains('docs_pages');
      (await mcp.callTool('docs_read', {
        'page': '../pubspec',
      })).assertToolFailed();
      (await mcp.callTool('docs_read', {'page': 'id/parity.md'}))
        ..assertToolFailed()
        ..assertTextContains(
          'There is no page "id/parity.md" in the Indonesian',
        )
        ..assertTextContains('with page "parity" and locale "en"');
      (await mcp.callTool('docs_read', {'page': 'mcp', 'section': 'Nowhere'}))
        ..assertToolFailed()
        ..assertTextContains('has no heading "Nowhere"')
        ..assertTextContains('- Serving');
      (await mcp.callTool(
        'docs_read',
        {},
      )).assertToolValidationErrors(['page']);
      (await mcp.callTool('docs_read', {
        'page': 'routing',
        'locale': 'jv',
      })).assertToolValidationErrors(['locale']);
    });

    test('docs_pages lists every page of a locale with its title', () async {
      final english = await mcp.callTool('docs_pages');
      english.assertToolSucceeded();
      final pages = (english.structured!['pages']! as List)
          .cast<Map<String, Object?>>();
      expect(
        pages.length,
        guidePages.keys.where((key) => !key.contains('/')).length,
      );
      expect(pages, contains(equals({'page': 'routing', 'title': 'Routing'})));
      expect(english.text, contains('- getting-started: '));

      final indonesian = await mcp.callTool('docs_pages', {'locale': 'id'});
      final idPages = (indonesian.structured!['pages']! as List)
          .cast<Map<String, Object?>>();
      expect(
        idPages.length,
        guidePages.keys.where((key) => key.startsWith('id/')).length,
      );
      expect(
        idPages,
        contains(equals({'page': 'index', 'title': 'Dokumentasi Daravel'})),
      );
      (await mcp.callTool('docs_pages', {
        'locale': 'xx',
      })).assertToolValidationErrors(['locale']);
    });

    test('conventions', () async {
      (await mcp.callTool('conventions'))
        ..assertToolSucceeded()
        ..assertStructured({'markdown': daravelConventions});
    });

    test('resources: the index and a page template', () async {
      final resources = await mcp.listResources();
      expect(resources.result.toString(), contains('daravel://guide/index'));
      final templates = await mcp.listResourceTemplates();
      expect(
        templates.result.toString(),
        contains('daravel://guide/{locale}/{page}'),
      );

      final index = await mcp.readResource('daravel://guide/index');
      index.assertSuccessful();
      final indexText =
          ((index.result!['contents']! as List).single as Map)['text']!
              as String;
      expect(indexText, contains('(daravel://guide/en/routing) (`routing`)'));
      expect(indexText, startsWith('# Daravel guide (main)'));
      expect(indexText, isNot(contains(daravelVersion)));
      expect(indexText, isNot(contains('daravel://guide/en/id/')));

      final page = await mcp.readResource('daravel://guide/id/routing');
      page.assertSuccessful();
      final contents = (page.result!['contents']! as List).single as Map;
      expect(
        contents['text'],
        'Daravel guide (main)\n\n${guidePages['id/routing.md']}',
      );
      expect(contents['mimeType'], 'text/markdown');

      (await mcp.readResource('daravel://guide/en/nope'))
          .assertError(McpErrorCode.resourceNotFound);
      (await mcp.readResource('daravel://guide/fr/routing'))
          .assertError(McpErrorCode.invalidParams);
    });

    test('GET is refused: the endpoint is stateless', () async {
      final get = await http.get(
        '/mcp',
        headers: {'accept': 'text/event-stream'},
      );
      expect(get.status, 405);
    });
  });

  test('build metadata agrees across JSON, HTML and MCP', () async {
    const revision = '0123456789abcdef0123456789abcdef01234567';
    const builtAt = '2026-12-01T01:02:03Z';
    await boot({}, (revision: revision, builtAt: builtAt));
    addTearDown(app.shutdown);
    final json = (await http.get('/')).jsonMap;
    expect(json['revision'], revision);
    expect(json['built_at'], builtAt);
    final html = (await http.get('/', headers: {'accept': 'text/html'})).body;
    expect(
      html,
      contains(
        'https://github.com/daravel-dev/daravel/commit/$revision">01234567</a>',
      ),
    );
    expect(html, contains(builtAt));
    await mcp.initialize();
    expect(
      mcp.serverInfo!['instructions'],
      allOf(contains(revision), contains(builtAt)),
    );
  });

  group('guide versions', () {
    late Directory dir;
    File write(String path, String text) => File('${dir.path}/$path')
      ..createSync(recursive: true)
      ..writeAsStringSync(text);

    setUp(() {
      dir = Directory.systemTemp.createTempSync('docs_versions_');
      write('1.29/routing.md', '# Old routing\n## Example\noldmarker\n');
      write('1.29/id/routing.md', '# Rute lama\npenandalama\n');
      write('1.29/nested/hidden.md', '# Nested');
      write('1.29/extra.dart', 'no code');
      write('main/routing.md', '# Wrong main');
      write('invalid/page.md', '# Invalid version');
      if (!Platform.isWindows) {
        Link('${dir.path}/1.29/link.md')
            .createSync('${dir.path}/main/routing.md');
        Link('${dir.path}/2.0').createSync('${dir.path}/main');
      }
    });
    tearDown(() => dir.deleteSync(recursive: true));

    Future<void> start() async {
      await boot({'DOCS_MCP_VERSIONS_DIR': dir.path});
      addTearDown(app.shutdown);
      // No request (including initialize) should need the files again.
      Directory('${dir.path}/1.29').deleteSync(recursive: true);
      await mcp.initialize();
    }

    test('tools isolate releases, locales and main at startup', () async {
      await start();
      await expectVersions(['main', '1.29']);
      final pages = await mcp.callTool('docs_pages', {'version': '1.29'});
      expect(pages.structured, {
        'version': '1.29',
        'locale': 'en',
        'pages': [
          {'page': 'routing', 'title': 'Old routing'},
        ],
      });
      expect(pages.text, contains('1.29'));
      (await mcp.callTool('docs_read', {
          'version': '1.29',
          'page': 'routing',
          'section': 'Example',
        }))
        ..assertStructured({
          'version': '1.29',
          'markdown': '## Example\noldmarker',
        })
        ..assertTextContains('1.29');
      (await mcp.callTool('docs_read', {
        'version': '1.29',
        'page': 'id/routing.md',
      })).assertStructured({'version': '1.29', 'title': 'Rute lama'});
      (await mcp.callTool('docs_read', {
        'version': '1.29',
        'page': 'mcp',
      })).assertToolFailed();
      (await mcp.callTool('docs_read', {'page': 'routing'})).assertStructured({
        'version': 'main',
        'markdown': guidePages['routing.md'],
      });
      (await mcp.callTool('docs_search', {
        'version': 'main',
        'query': 'oldmarker',
      })).assertStructured({'version': 'main', 'results': []});
      final found = await mcp.callTool('docs_search', {
        'version': '1.29',
        'query': 'penandalama',
        'locale': 'id',
      });
      found
        ..assertTextContains('1.29')
        ..assertTextContains('id/routing.md');
      expect(found.structured!['version'], '1.29');
      (await mcp.callTool('docs_search', {
        'version': '1.29',
        'query': 'penandalama',
      })).assertStructured({'version': '1.29', 'results': []});
    });

    test('unknown versions list the choices and never fall back', () async {
      await start();
      for (final version in ['1.28', '../main', '', 1.29]) {
        for (final tool in ['docs_search', 'docs_read', 'docs_pages']) {
          (await mcp.callTool(tool, {
              'version': version,
              if (tool == 'docs_search') 'query': 'routing',
              if (tool == 'docs_read') 'page': 'routing',
            }))
            ..assertToolFailed()
            ..assertTextContains('main, 1.29');
        }
      }
    });

    test('resource links keep the version and validate each lookup', () async {
      await start();
      const root = 'daravel://guide';
      const suffix = '?version=1.29';
      final templates = await mcp.listResourceTemplates();
      expect(
        templates.result.toString(),
        contains('$root/index?version={version}'),
      );
      expect(
        templates.result.toString(),
        contains('$root/{locale}/{page}?version={version}'),
      );
      final index = await mcp.readResource('$root/index$suffix');
      expect(index.result.toString(), contains('($root/en/routing$suffix)'));
      final page = await mcp.readResource('$root/id/routing$suffix');
      final text = ((page.result!['contents'] as List).single as Map)['text'];
      expect(text, allOf(contains('1.29'), contains('Rute lama')));
      (await mcp.readResource('$root/en/routing?version=main'))
          .assertSuccessful();
      (await mcp.readResource('$root/en/mcp$suffix'))
          .assertError(McpErrorCode.resourceNotFound);
      (await mcp.readResource('$root/en/..%2Frouting$suffix'))
          .assertError(McpErrorCode.resourceNotFound);
      (await mcp.readResource('$root/en/..$suffix'))
          .assertError(McpErrorCode.invalidParams);
      for (final uri in ['$root/index', '$root/en/routing']) {
        final bad = await mcp.readResource('$uri?version=1.28');
        bad.assertError(McpErrorCode.invalidParams);
        expect(bad.error!['message'], contains('main, 1.29'));
      }
    });

    test('the total size limit spans releases and locales', () {
      final halfMiB = 'x' * (512 * 1024);
      for (var i = 0; i < 32; i++) {
        write('1.28/id/page$i.md', halfMiB);
      }
      expect(() => docsServer(versionsDir: dir.path), throwsStateError);
    });

    test('oversized Markdown fails startup', () {
      write('1.29/big.md', 'x' * (512 * 1024 + 1));
      expect(() => docsServer(versionsDir: dir.path), throwsStateError);
    });
  });

  group('/', () {
    setUp(boot);
    tearDown(() => app.shutdown());

    test('says what the server is and how to connect', () async {
      final response = await http.get('/');
      expect(response.status, 200);
      expect(response.jsonMap, {
        'name': 'daravel-docs',
        'title': 'Daravel documentation',
        'version': daravelVersion,
        'mcp': 'https://mcp.daravel.dev/mcp',
        'transport': 'streamable-http',
        'connect': {
          'claude_code':
              'claude mcp add --scope user --transport http daravel-docs '
              'https://mcp.daravel.dev/mcp',
          'json': {
            'mcpServers': {
              'daravel-docs': {
                'type': 'http',
                'url': 'https://mcp.daravel.dev/mcp',
              },
            },
          },
        },
      });
      expect(response.headers.first('vary'), 'Accept');
      expect(response.headers.first('cache-control'), 'no-cache');
      expect((await http.get('/up')).status, 200);
    });

    test('JSON unless the Accept prefers HTML', () async {
      for (final accept in [
        '*/*',
        'application/json',
        'application/json, text/html',
        'text/html;q=0.5, application/json',
        'text/html;q=0, */*',
      ]) {
        final response = await http.get('/', headers: {'accept': accept});
        expect(response.status, 200, reason: accept);
        expect(
          response.headers.contentType,
          startsWith('application/json'),
          reason: accept,
        );
        expect(response.jsonMap['mcp'], 'https://mcp.daravel.dev/mcp');
      }
    });
  });

  group('home page', () {
    const browser =
        'text/html,application/xhtml+xml,application/xml;q=0.9,'
        'image/avif,image/webp,*/*;q=0.8';

    setUp(boot);
    tearDown(() => app.shutdown());

    Future<TestResponse> page() => http.get('/', headers: {'accept': browser});

    test('a browser gets the page: endpoint, tools, version, limits', () async {
      final response = await page();
      expect(response.status, 200);
      expect(response.headers.contentType, 'text/html; charset=utf-8');
      expect(response.headers.first('vary'), 'Accept');
      expect(response.headers.first('cache-control'), 'no-cache');
      final html = response.body;
      expect(html, isNot(contains('<dt>Build</dt>')));
      expect(html, contains('Daravel documentation over MCP'));
      expect(html, contains('<code id="endpoint">https://mcp.daravel.dev/mcp'));
      expect(
        html,
        contains(
          'claude mcp add --scope user --transport http daravel-docs '
          'https://mcp.daravel.dev/mcp',
        ),
      );
      final docs = docsServer();
      for (final tool in docs.tools) {
        expect(html, contains('<code>${tool.name}</code>'));
        expect(html, contains(tool.title!));
      }
      expect(html, contains('daravel://guide/index'));
      expect(html, contains('daravel://guide/{locale}/{page}'));
      expect(html, contains('from the <strong>main</strong> branch'));
      expect(
        html,
        contains('title="The version of this server">v$daravelVersion'),
      );
      expect(html, contains('120 requests a minute'));
      expect(html, contains('One JSON-RPC message per request'));
      expect(docsMaxBatchSize, 1);
      expect(
        html,
        contains('minlength="$minQueryLength" maxlength="$maxQueryLength"'),
      );
      expect(html, contains('$maxQueryWords distinct words'));
      for (final locale in guideLocales) {
        expect(html, contains('<option value="$locale"'));
      }
      expect(
        html,
        contains('English and Indonesian (<code>locale: "id"</code>)'),
      );
      // Nothing from another site, and no inline script or style.
      expect(html, isNot(contains('<script>')));
      expect(html, isNot(contains('<style')));
      expect(html, isNot(contains(' style=')));
      expect(html, isNot(matches(RegExp(r'''src="(https?:)?//'''))));
      expect(html, isNot(matches(RegExp(r'''<link[^>]+href="(https?:)?//'''))));
    });

    test('the limits shown are the configured ones', () async {
      await app.shutdown();
      await boot({'DOCS_MCP_RATE_LIMIT': '7'});
      expect((await page()).body, contains('7 requests a minute'));
    });

    test('a strict Content-Security-Policy and nosniff', () async {
      final response = await page();
      final csp = response.headers.first('content-security-policy')!;
      expect(csp, contains("default-src 'none'"));
      expect(csp, contains("script-src 'self'"));
      expect(csp, contains("style-src 'self'"));
      expect(csp, contains("connect-src 'self'"));
      expect(csp, contains("frame-ancestors 'none'"));
      expect(csp, isNot(contains('unsafe')));
      expect(response.headers.first('x-content-type-options'), 'nosniff');
      // The JSON answer has no policy of its own.
      expect(
        (await http.get('/')).headers.first('content-security-policy'),
        isNull,
      );
    });

    test(
      'its stylesheet, script and logo, by the hash of their bytes',
      () async {
        final html = (await page()).body;
        Future<TestResponse> linked(String path) async {
          final match = RegExp(
            '(?:href|src)="(${RegExp.escape(path)})\\?v=([0-9a-f]{12})"',
          ).firstMatch(html);
          expect(match, isNotNull, reason: path);
          final response = await http.get('${match![1]}?v=${match[2]}');
          expect(response.status, 200, reason: path);
          expect(
            sha256.convert(response.bodyBytes).toString(),
            startsWith(match[2]!),
            reason: path,
          );
          expect(
            response.headers.first('cache-control'),
            'public, max-age=31536000, immutable',
          );
          expect(response.headers.first('x-content-type-options'), 'nosniff');
          return response;
        }

        final css = await linked(homeCssPath);
        expect(css.headers.contentType, 'text/css; charset=utf-8');
        expect(css.body, contains('@keyframes aurora-drift'));
        expect(css.body, contains('prefers-reduced-motion: no-preference'));
        final js = await linked(homeJsPath);
        expect(js.headers.contentType, 'text/javascript; charset=utf-8');
        expect(js.body, isNot(contains('innerHTML')));
        final logo = await linked(homeLogoPath);
        expect(logo.headers.contentType, 'image/png');
        expect(logo.bodyBytes.take(4), [0x89, 0x50, 0x4e, 0x47]);
        // Another `v` (an older page) gets the current bytes.
        expect((await http.get('$homeCssPath?v=000000000000')).body, css.body);
      },
    );

    test('HEAD of / answers as GET without a body', () async {
      final html = await http.send('HEAD', '/', headers: {'accept': browser});
      expect(html.status, 200);
      expect(html.headers.contentType, 'text/html; charset=utf-8');
      expect(html.headers.first('content-security-policy'), isNotNull);
      expect(html.headers.first('cache-control'), 'no-cache');
      expect(html.bodyBytes, isEmpty);
      final json = await http.send('HEAD', '/');
      expect(json.status, 200);
      expect(json.headers.contentType, startsWith('application/json'));
      expect(json.headers.first('vary'), 'Accept');
      expect(json.bodyBytes, isEmpty);
    });

    // The page's search, sent as its fetch sends it (no initialize, the
    // page's own origin), and from [others], which are refused.
    Future<void> searchFromThePage({List<String> others = const []}) async {
      final html = (await page()).body;
      String attribute(String name) =>
          RegExp('$name="([^"]*)"').firstMatch(html)![1]!;
      final endpoint = attribute('data-endpoint');
      final protocol = attribute('data-protocol');
      final tool = attribute('data-tool');
      expect(endpoint, '/mcp');
      expect(tool, 'docs_search');
      expect(mcpServerProtocolVersions, contains(protocol));

      Future<TestResponse> search(String origin) => http.send(
        'POST',
        endpoint,
        body: jsonEncode(
          McpTestClient.jsonRpcRequest(1, 'tools/call', {
            'name': tool,
            'arguments': {'query': 'rate limit', 'limit': 5, 'locale': 'en'},
          }),
        ),
        headers: {
          'origin': origin,
          'content-type': 'application/json',
          'accept': 'application/json, text/event-stream',
          'mcp-protocol-version': protocol,
        },
      );
      final response = await search('https://mcp.daravel.dev');
      expect(response.status, 200);
      expect(response.headers.contentType, startsWith('application/json'));
      final result = response.jsonMap['result']! as Map<String, Object?>;
      expect(result['isError'], isNot(true));
      expect(
        (result['structuredContent']! as Map)['results'],
        searchGuide('rate limit', limit: 5),
      );
      for (final origin in others) {
        expect((await search(origin)).status, 403, reason: origin);
      }
    }

    test('its search goes through /mcp from the page origin', () async {
      await searchFromThePage(others: ['https://evil.example']);
    });

    test('and so it does in production', () async {
      await app.shutdown();
      await boot({
        'APP_ENV': 'production',
        'APP_DEBUG': 'false',
        'APP_KEY': 'base64:${base64Encode(List.generate(32, (i) => i + 7))}',
        'MCP_ALLOWED_ORIGINS': '',
      });
      expect(Config.section<AppConfig>().env, 'production');
      await searchFromThePage(
        others: [
          'https://evil.example',
          'http://mcp.daravel.dev',
          'http://localhost:8080',
        ],
      );
    });
  });

  group('protection', () {
    tearDown(() => app.shutdown());

    test('throttle:docs counts per client address, behind the proxy', () async {
      await boot({'DOCS_MCP_RATE_LIMIT': '3'});
      await mcp.initialize(); // initialize + notifications/initialized
      expect((await mcp.ping()).status, 200);
      expect((await mcp.ping()).status, 429);
      expect((await mcp.callTool('conventions')).status, 429);

      // The trusted proxy (127.0.0.1) forwards another client.
      final other = McpTestClient(
        http.withHeaders({'x-forwarded-for': '203.0.113.7'}),
      );
      expect((await other.initialize()).status, 200);
      expect((await other.ping()).status, 200);
      expect((await other.ping()).status, 429);
      // An address the client wrote itself in front does not reset it.
      final spoofed = McpTestClient(
        http.withHeaders({'x-forwarded-for': '198.51.100.1, 203.0.113.7'}),
      );
      expect((await spoofed.ping()).status, 429);
    });

    test('and clients of 2026-07-28 with the others', () async {
      await boot({'DOCS_MCP_RATE_LIMIT': '3'});
      final modern = McpTestClient(http, protocolVersion: '2026-07-28');
      expect((await modern.request('server/discover')).status, 200);
      expect((await modern.callTool('conventions')).status, 200);
      // One that is refused counts, too.
      expect((await modern.ping()).status, 404);
      expect((await modern.callTool('conventions')).status, 429);
      expect((await mcp.ping()).status, 429);
    });

    test('an IPv6 client is counted by its /64', () async {
      await boot({'DOCS_MCP_RATE_LIMIT': '3'});
      McpTestClient from(String ip) =>
          McpTestClient(http.withHeaders({'x-forwarded-for': ip}));
      final first = from('2001:db8:1:2::1');
      expect((await first.initialize()).status, 200);
      expect((await first.ping()).status, 200);
      expect((await first.ping()).status, 429);
      // Another address of the same /64 shares the limit.
      expect((await from('2001:db8:1:2:ffff::9').ping()).status, 429);
      // Another /64 has its own.
      expect((await from('2001:db8:1:3::1').ping()).status, 200);
    });

    test('clientKey', () {
      expect(clientKey('203.0.113.7'), '203.0.113.7');
      expect(clientKey('::ffff:203.0.113.7'), '203.0.113.7');
      expect(clientKey('2001:db8:1:2::1'), '2001:db8:1:2::/64');
      expect(clientKey('2001:0DB8:0001:0002:aaaa::'), '2001:db8:1:2::/64');
      expect(clientKey('not an address'), 'not an address');
    });

    test('a JSON-RPC batch holds one message', () async {
      await boot();
      // Batches exist up to MCP 2025-03-26.
      final old = McpTestClient(http, protocolVersion: '2025-03-26');
      (await old.initialize()).assertSuccessful();
      Map<String, Object?> search(int id) =>
          McpTestClient.jsonRpcRequest(id, 'tools/call', {
            'name': 'docs_search',
            'arguments': {'query': 'routing'},
          });
      final two = await old.post([search(1), search(2)]);
      expect(two.status, 400);
      expect(two.body, contains('A batch holds 1 to 1 messages'));
      final one = await old.post([search(3)]);
      expect(one.status, 200);
    });

    test('a body above MCP_MAX_BODY is a 413', () async {
      await boot({'MCP_MAX_BODY': '2048'});
      final response = await mcp.post(
        McpTestClient.jsonRpcRequest(1, 'tools/call', {
          'name': 'docs_search',
          'arguments': {'query': 'x' * 4096},
        }),
      );
      expect(response.status, 413);
    });
  });

  group('GuideSearch', () {
    // The app's prepared index answers as dartisan_cli's searchGuide.
    const queries = [
      'rate limit',
      'validation rules',
      'queue redis horizon',
      'xyzzy routing',
      'makevisible',
      'validasi',
      'migrasi database',
      ':memory: sqlite',
      'mcp',
      'the',
      'qqqq zzzz',
      'th er in an on re at en',
      'a. :: __ .. e. s. t. 0.',
      'eee ooo ...',
      'database.sqlite app_key',
      'withratelimits throttle:docs',
      'dokumentasi panduan',
    ];
    for (final locale in ['en', 'id']) {
      for (final query in queries) {
        test('$locale: $query', () {
          expect(
            mainGuide.search(query, limit: 10, locale: locale),
            searchGuide(query, limit: 10, locale: locale),
          );
        });
      }
    }

    test('every excerpt is at most excerptLength and the markers', () {
      for (final result in mainGuide.search('database', limit: 10)) {
        expect(
          (result['text']! as String).length,
          lessThanOrEqualTo(excerptLength + '[...]\n\n[...]'.length),
        );
      }
      for (final result in mainGuide.search('makevisible', limit: 10)) {
        expect(
          (result['text']! as String).length,
          lessThanOrEqualTo(excerptLength + '[...]\n\n[...]'.length),
        );
      }
    });
  });

  group('missingDefaults', () {
    late Directory dir;

    setUp(() => dir = Directory.systemTemp.createTempSync('docs_mcp_'));
    tearDown(() => dir.deleteSync(recursive: true));

    test('fills only what the environment leaves out', () async {
      File('${dir.path}/.env')
          .writeAsStringSync('APP_PORT=9000\nDB_CONNECTION=pgsql\n');
      final defaults = await missingDefaults(basePath: dir.path);
      expect(defaults, isNot(contains('APP_PORT')));
      expect(defaults.keys, isNot(contains(startsWith('DB_'))));
      if (!Platform.environment.containsKey('MCP_MAX_BODY')) {
        expect(defaults['MCP_MAX_BODY'], '65536');
      }
    });

    test('an empty project gets port 8080 and SQLite in memory', () async {
      final defaults = await missingDefaults(basePath: dir.path);
      final env = Platform.environment;
      if (!env.containsKey('APP_PORT') && !env.containsKey('PORT')) {
        expect(defaults['APP_PORT'], '8080');
      }
      if (!env.containsKey('DB_CONNECTION') && !env.containsKey('DB_URL')) {
        expect(defaults, containsPair('DB_DATABASE', ':memory:'));
      }
      expect(jsonEncode(defaults), isNot(contains('APP_KEY')));
    });
  });
}
