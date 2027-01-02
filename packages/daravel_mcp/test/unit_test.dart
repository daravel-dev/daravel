import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mcp/commands.dart';
import 'package:daravel_mcp/daravel_mcp.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:test/test.dart';

import '../../daravel/test/support/growth.dart';
import 'support.dart';

void main() {
  group('McpUriTemplate', () {
    test('matches and decodes simple and reserved expressions', () {
      final simple = McpUriTemplate('docs://products/{sku}/v{version}');
      expect(simple.variables, ['sku', 'version']);
      expect(simple.match('docs://products/TEA%2001/v2'), {
        'sku': 'TEA 01',
        'version': '2',
      });
      expect(simple.match('docs://products/a/b/v2'), isNull);
      // One value, however its separators are written.
      expect(simple.match('docs://products/a%2Fb/v2'), isNull);
      expect(simple.match('docs://products/a%2fb/v2'), isNull);
      expect(simple.match('docs://products/a%5Cb/v2'), isNull);
      expect(simple.match(r'docs://products/a\b/v2'), isNull);
      // Where the path of a file ends for the system.
      expect(simple.match('docs://products/a%00/v2'), isNull);
      expect(simple.match('docs://products/a\x00b/v2'), isNull);
      // Bytes that are no UTF-8.
      expect(simple.match('docs://products/%FF/v2'), isNull);
      expect(simple.match('docs://products/%C0%AF/v2'), isNull);
      expect(simple.match('docs://products/a/v2?x'), isNull);
      expect(simple.match('docs://products/%E0%A4%A/v2'), isNull);
      expect(simple.match('other://products/a/v2'), isNull);

      final reserved = McpUriTemplate('files://{+path}');
      expect(reserved.match('files://a/b/c.txt'), {'path': 'a/b/c.txt'});
      expect(reserved.match('files://a%2Fb'), {'path': 'a/b'});
      expect(reserved.expand({'path': 'a/b c'}), 'files://a/b%20c');
      expect(
        simple.expand({'sku': 'a/b', 'version': '1'}),
        'docs://products/a%2Fb/v1',
      );

      final fixed = McpUriTemplate('docs://about');
      expect(fixed.match('docs://about'), isEmpty);
      expect(fixed.match('docs://about/x'), isNull);

      final suffix = McpUriTemplate('docs://{name}.json');
      expect(suffix.match('docs://a.b.json'), {'name': 'a.b'});
    });

    test('refuses malformed templates', () {
      for (final template in ['a{b', 'a}b', '{a}{b}', '{a}/{a}', '{a-b}']) {
        expect(
          () => McpUriTemplate(template),
          throwsArgumentError,
          reason: template,
        );
      }
    });

    test('hostile URIs match in linear time', () async {
      final template = McpUriTemplate('x://{a}-{b}-{c}-{d}.json');
      for (final tail in ['', '.jso']) {
        await expectLinear(200000, within: const Duration(milliseconds: 250), (
          n,
        ) {
          final hostile = 'x://${'-' * n}$tail';
          expect(template.match(hostile), isNull);
          return () => template.match(hostile);
        });
      }
    });
  });

  group('jsonNestingOf', () {
    test('counts nesting, skipping strings and escapes', () {
      expect(jsonNestingOf(utf8.encode('{"a":[1,{"b":2}]}'), limit: 64), 3);
      expect(jsonNestingOf(utf8.encode(r'{"a":"[[[\"[[["}'), limit: 64), 1);
      expect(jsonNestingOf(utf8.encode('[' * 100000), limit: 64), 65);
      expect(jsonNestingOf(utf8.encode('7'), limit: 64), 0);
    });
  });

  group('McpServerDefinition', () {
    test('refuses bad and duplicate names at boot', () {
      final add = AddNumbers();
      expect(
        () => McpServerDefinition(name: 'x', tools: [add, AddNumbers()]),
        throwsArgumentError,
      );
      expect(
        () => McpServerDefinition(
          name: 'x',
          tools: [
            McpServerTool.from(
              name: 'has space',
              description: 'd',
              handle: (_, _) => null,
            ),
          ],
        ),
        throwsArgumentError,
      );
      expect(() => McpServerDefinition(name: 'bad name'), throwsArgumentError);
      expect(
        () => McpServerDefinition(name: 'x', pageSize: 0),
        throwsArgumentError,
      );
      expect(
        () => McpServerDefinition(
          name: 'x',
          tools: [
            McpServerTool.from(
              name: 'bad_rules',
              description: 'd',
              rules: const {'a': 'no_such_rule'},
              handle: (_, _) => null,
            ),
          ],
        ),
        throwsA(anything),
      );
    });

    test('dispatches without a transport (custom transports)', () async {
      final server = McpServerDefinition(
        name: 'bare',
        tools: [
          McpServerTool.from(
            name: 'echo',
            description: 'Echoes.',
            rules: const {'text': 'required|string'},
            handle: (input, _) => input.string('text'),
          ),
        ],
      );
      final app = buildApp(server: server);
      await app.boot();
      addTearDown(app.shutdown);
      final session = McpSession.fresh(server);
      final answers = await app.run(
        () async => [
          ...await server.handleMessage({
            'jsonrpc': '2.0',
            'id': 1,
            'method': 'initialize',
            'params': {'protocolVersion': '2025-11-25'},
          }, McpExchange(session: session)),
          ...await server.handleMessage({
            'jsonrpc': '2.0',
            'id': 2,
            'method': 'tools/call',
            'params': {
              'name': 'echo',
              'arguments': {'text': 'hi'},
            },
          }, McpExchange(session: session)),
        ],
      );
      expect(answers.last['result'], {
        'content': [
          {'type': 'text', 'text': 'hi'},
        ],
        'isError': false,
      });
      expect(session.initialized, isTrue);
      expect(session.toJson()['protocolVersion'], '2025-11-25');
    });
  });

  group('content', () {
    test('results convert by type and by revision', () {
      expect(McpToolResult.from(null).toJson('2025-11-25'), {
        'content': <Object?>[],
        'isError': false,
      });
      expect(McpToolResult.from([1, 2]).toJson('2025-11-25')['content'], [
        {'type': 'text', 'text': '[1,2]'},
      ]);
      final link = const McpContent.resourceLink(
        'docs://a',
        name: 'a',
        mimeType: 'text/plain',
      );
      expect(link.toJson('2025-06-18'), {
        'type': 'resource_link',
        'uri': 'docs://a',
        'name': 'a',
        'mimeType': 'text/plain',
      });
      expect(link.toJson('2025-03-26'), {
        'type': 'text',
        'text': 'Resource: docs://a',
      });
      final image = McpContent.image(
        [1, 2, 3],
        mimeType: 'image/png',
        annotations: const McpAnnotations(
          audience: [McpRole.user],
          priority: 0.5,
        ),
      );
      expect(image.toJson('2025-11-25'), {
        'type': 'image',
        'data': 'AQID',
        'mimeType': 'image/png',
        'annotations': {
          'audience': ['user'],
          'priority': 0.5,
        },
      });
      expect(image.toJson('2024-11-05').containsKey('annotations'), isFalse);
      expect(
        McpContent.audio([
          0,
        ], mimeType: 'audio/wav').toJson('2024-11-05')['type'],
        'text',
      );
      expect(
        McpContent.resource(
          McpResourceContents.blob('docs://b', [255], mimeType: 'image/png'),
        ).toJson('2025-11-25'),
        {
          'type': 'resource',
          'resource': {
            'uri': 'docs://b',
            'mimeType': 'image/png',
            'blob': '/w==',
          },
        },
      );
      expect(() => McpPromptResult.from(42), throwsStateError);
    });
  });

  group('McpConfig', () {
    test('reads MCP_* and checks it', () {
      final env = Env.fromMap({
        'MCP_ALLOWED_ORIGINS': 'https://a.example,*',
        'MCP_SESSION_STORE': 'memory',
        'MCP_SESSION_TTL': '30m',
        'MCP_MAX_BODY': '100',
        'MCP_MAX_BATCH': '0',
        'APP_ISOLATES': '4',
        'APP_ENV': 'production',
      });
      final config = ConfigRepository()
        ..register<McpConfig>(McpConfig.fromEnv(env));
      final mcp = config.section<McpConfig>();
      expect(mcp.allowedOrigins, ['https://a.example', '*']);
      expect(mcp.sessionTtl, const Duration(minutes: 30));
      expect(mcp.toMap()['session_store'], 'memory');
      final issues = McpConfig.check(env, config).toList();
      expect(
        issues.where((i) => i.level == ConfigIssueLevel.error),
        hasLength(2),
      );
      // MCP_SESSION_STORE=memory is told by the server's isolate advice
      // (withIsolateState), not in every isolate's boot.
      expect(
        issues.where((i) => i.level == ConfigIssueLevel.warning).single.message,
        contains('MCP_ALLOWED_ORIGINS'),
      );
    });

    group('a session store kept in each isolate', () {
      /// The HTTP isolates of an unset APP_ISOLATES here.
      final auto = planServerSizing(
        isolates: null,
        pool: null,
        server: true,
        hashing: 1,
        processors: usableProcessors,
        memory: usableMemory,
        budget: isolateRunBudget(),
      ).isolates;

      Future<Application> served(
        Map<String, String> env, {
        void Function(Router router)? routes,
      }) async {
        var builder = Application.configure(basePath: Directory.systemTemp.path)
            .withEnv({
              'APP_ENV': 'production',
              'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
              'DB_CONNECTION': 'pgsql',
              'LOG_CHANNEL': 'null',
              ...env,
            })
            .withMcp();
        if (routes != null) {
          builder = builder.withRouting(api: routes);
        }
        final app = builder.create()..sizeForServing();
        await app.boot();
        addTearDown(app.shutdown);
        return app;
      }

      test('holds an unset APP_ISOLATES to one isolate', () async {
        final app = await served(const {'MCP_SESSION_STORE': 'memory'});
        expect(app.env.integer('APP_ISOLATES'), 1);
        expect(app.serverSizing!.isolateState, ['MCP_SESSION_STORE=memory']);
      });

      test('not the default process store', () async {
        final app = await served(const {});
        expect(app.env.integer('APP_ISOLATES'), auto);
        expect(app.isolateScopedSettings(), isEmpty);
      });

      test('with a number of isolates: the advice', () async {
        final app = await served(const {
          'MCP_SESSION_STORE': 'memory',
          'APP_ISOLATES': '4',
        });
        final advice = app.isolateLocalState(4).single;
        expect(advice.setting, 'MCP_SESSION_STORE=memory');
        expect(advice.advice, contains('404'));
      });

      const memoryEndpoint = "router.mcp('/api/mcp', sessionStore: 'memory')";

      test('a stateful endpoint that names a store of each isolate: held '
          'after boot', () async {
        final app = await served(
          const {},
          routes: (router) => router
            ..mcp('/mcp', server: testServer(), sessionStore: 'memory')
            ..mcp(
              '/mcp/public',
              server: testServer(),
              stateless: true,
              sessionStore: 'array',
            ),
        );
        expect(app.env.integer('APP_ISOLATES'), auto);
        expect(app.holdForIsolateState(), [memoryEndpoint]);
        expect(app.serverSizing!.isolates, 1);
      }, skip: (auto ?? 1) > 1 ? null : 'one isolate here anyway');

      test('a stateful endpoint that names a store of each isolate: the '
          'advice to a number of isolates', () async {
        final app = await served(
          const {'APP_ISOLATES': '4'},
          routes: (router) =>
              router.mcp('/mcp', server: testServer(), sessionStore: 'memory'),
        );
        final advice = app.isolateLocalState(4).single;
        expect(advice.setting, memoryEndpoint);
        expect(advice.advice, contains('404'));
      });

      test('several processes: the process store of the stateful endpoints '
          'is told, not that of stateless ones', () async {
        final stateful = await served(
          const {},
          routes: (router) => router.mcp('/mcp', server: testServer()),
        );
        expect(stateful.isolateLocalState(4), isEmpty);
        expect(
          [for (final kept in stateful.processLocalState(2)) kept.setting],
          ['MCP_SESSION_STORE=process'],
        );
        final stateless = await served(
          const {},
          routes: (router) =>
              router.mcp('/mcp', server: testServer(), stateless: true),
        );
        expect(stateless.processLocalState(2), isEmpty);
        final shared = await served(
          const {},
          routes: (router) => router.mcp(
            '/mcp',
            server: testServer(),
            sessionStore: 'database',
          ),
        );
        expect(shared.processLocalState(2), isEmpty);
      });
    });
  });

  group('sessions across processes', () {
    test('two applications on one file store share a session', () async {
      final dir = await Directory.systemTemp.createTemp('mcp_store_');
      addTearDown(() => dir.delete(recursive: true));
      final env = {'MCP_SESSION_STORE': 'file', 'CACHE_PATH': dir.path};
      final server = testServer();
      final one = buildApp(server: server, env: env);
      final two = buildApp(server: server, env: env);
      await one.boot();
      await two.boot();
      addTearDown(one.shutdown);
      addTearDown(two.shutdown);

      McpSessionStore store() => McpSessionStore(
        server,
        cache: Cache.store('file'),
        ttl: const Duration(minutes: 5),
      );
      final session = McpSession.fresh(
        server,
        id: McpSessionStore.newId(),
        principal: 'Member:1',
      );
      await one.run(() => store().save(session));
      final found = await two.run(() => store().find(session.id!));
      expect(found?.principal, 'Member:1');
      expect(await two.run(() => store().push(session.id!, {'a': 1})), 1);
      expect(await one.run(() => store().push(session.id!, {'a': 2})), 2);
      final events = await one.run(() => store().eventsAfter(session.id!, 0));
      expect(events.events.map((e) => e.$1), [1, 2]);
      expect(await two.run(() => store().delete(session.id!)), isTrue);
      expect(await one.run(() => store().find(session.id!)), isNull);
    });

    test('a message of cancelled work leaves no gap, which would hold back '
        'every later one', () async {
      final server = testServer();
      final app = buildApp(server: server, env: {'DB_DATABASE': ':memory:'});
      await app.boot();
      addTearDown(app.shutdown);
      await app.run(() async {
        await const CreateCacheTable().up(await Schema.builder());
        final store = McpSessionStore(
          server,
          cache: CacheRepository(DatabaseStore(DB.manager)),
          ttl: const Duration(minutes: 5),
        );
        final id = McpSessionStore.newId();
        final token = CancellationToken();
        final stop = DB.listen((event) {
          if (event.sql.toLowerCase().startsWith('insert')) {
            token.cancel('timeout');
          }
        });
        await token.run(() => store.push(id, {'a': 1}));
        stop();
        expect(token.isCancelled, isTrue);
        await store.push(id, {'a': 2});
        final (:events, :gap) = await store.eventsAfter(id, 0);
        expect(events.map((e) => e.$1), [1, 2]);
        expect(gap, isNull);
      });
    });

    test('a session ended in another isolate is gone at once, past the '
        'near cache of the process store', () async {
      final coordinator = createStandardCoordinator();
      addTearDown(coordinator.close);
      final server = testServer();
      // Two isolates: each a process store with its near copy
      // (CACHE_PROCESS_L1_TTL), on one coordinator.
      McpSessionStore isolate() => McpSessionStore(
        server,
        cache: CacheRepository(
          ProcessStore(
            LocalCoordinatorChannel(coordinator),
            l1Ttl: const Duration(minutes: 5),
          ),
        ),
        ttl: const Duration(minutes: 5),
      );
      final one = isolate();
      final two = isolate();
      final session = McpSession.fresh(
        server,
        id: McpSessionStore.newId(),
        principal: 'Member:1',
      );
      // The save leaves its near copy in this isolate.
      await one.save(session);
      expect((await two.find(session.id!))?.principal, 'Member:1');
      expect(await two.delete(session.id!), isTrue);
      expect(await one.find(session.id!), isNull);
      expect((one.cache.store as ProcessStore).l1Ttl, isNull);
    });

    test('session ids are 256-bit and never stored as keys', () async {
      final ids = {for (var i = 0; i < 100; i++) McpSessionStore.newId()};
      expect(ids, hasLength(100));
      expect(ids.every(McpSessionStore.plausibleId), isTrue);
      final dir = await Directory.systemTemp.createTemp('mcp_keys_');
      addTearDown(() => dir.delete(recursive: true));
      final server = testServer();
      final app = buildApp(
        server: server,
        env: {'MCP_SESSION_STORE': 'file', 'CACHE_PATH': dir.path},
      );
      await app.boot();
      addTearDown(app.shutdown);
      final id = ids.first;
      await app.run(
        () => McpSessionStore(
          server,
          cache: Cache.store('file'),
          ttl: const Duration(minutes: 1),
        ).save(McpSession.fresh(server, id: id)),
      );
      final written = await dir
          .list(recursive: true)
          .where((e) => e is File)
          .cast<File>()
          .asyncMap((f) async => '${f.path}\n${await f.readAsString()}')
          .join('\n');
      expect(written, isNot(contains(id)));
    });
  });

  group('mcp:app', () {
    test('needs a registered server, and a name among several', () async {
      final none = DartisanRunner(
        () =>
            Application.configure(basePath: Directory.current.path)
                .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
                .withLogLevel(LogLevel.critical)
                .create(),
        commands: mcpAppCommands,
      );
      expect(await none.run(['mcp:app']), 1);

      final two = DartisanRunner(
        () =>
            Application.configure(basePath: Directory.current.path)
                .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
                .withLogLevel(LogLevel.critical)
                .withMcp(
                  servers: [
                    McpServerDefinition(name: 'one'),
                    McpServerDefinition(name: 'two'),
                  ],
                )
                .create(),
        commands: mcpAppCommands,
      );
      expect(await two.run(['mcp:app']), 1);
      expect(await two.run(['mcp:app', 'three']), 1);
      expect(two.commands['mcp:app'], isA<McpAppCommand>());
      expect(two.commands['mcp:serve'], isNotNull, reason: 'both coexist');
    });

    test('--user with an id nobody has ends it, rather than serving a guest; '
        'one deleted meanwhile is no guest either', () async {
      final members = _Members({'7'});
      final runner = DartisanRunner(
        () =>
            Application.configure(basePath: Directory.current.path)
                .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
                .withLogLevel(LogLevel.emergency)
                .withMcp(servers: [testServer()])
                .withAuth(
                  (auth) => auth.register(
                    'token',
                    ClosureGuard<Member>(
                      name: 'token',
                      resolver: (_) => null,
                      provider: members,
                    ),
                  ),
                )
                .create(),
        commands: mcpAppCommands,
      );
      Future<(int?, String, String)> run(
        String user,
        Stream<String> lines,
      ) async {
        // ignore: close_sinks (in memory)
        final out = _Output();
        // ignore: close_sinks (in memory)
        final err = _Output();
        final code = await IOOverrides.runZoned(
          () => runner.run(['mcp:app', '--user=$user']),
          stdin: () => _Input(lines),
          stdout: () => out,
          stderr: () => err,
        );
        return (code, '$out', '$err');
      }

      final (code, out, err) = await run('99', const Stream.empty());
      expect(err, contains('no user with the id "99"'));
      expect((code, out), (1, ''));

      String call(int id) =>
          '{"jsonrpc":"2.0","id":$id,"method":"tools/call",'
          '"params":{"name":"whoami","arguments":{}}}\n';
      final (served, answers, _) = await run('7', () async* {
        yield '{"jsonrpc":"2.0","id":1,"method":"initialize","params":'
            '{"protocolVersion":"2025-06-18","capabilities":{},'
            '"clientInfo":{"name":"t","version":"1"}}}\n';
        await Future<void>.delayed(const Duration(milliseconds: 50));
        members.ids.clear();
        yield call(2);
      }());
      expect(served, 0);
      expect(answers, contains('"id":1,"result"'));
      expect(answers, contains('"id":2,"error"'));
    });
  });
}

/// Members by the ids that exist now.
final class _Members implements UserProvider<Member> {
  _Members(this.ids);

  final Set<String> ids;

  @override
  Future<Member?> retrieveById(Object id) async =>
      ids.contains('$id') ? Member(int.parse('$id')) : null;

  @override
  Object? noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}

final class _Input extends Stream<List<int>> implements Stdin {
  _Input(this.lines);

  final Stream<String> lines;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => lines
      .transform(utf8.encoder)
      .listen(
        onData,
        onError: onError,
        onDone: onDone,
        cancelOnError: cancelOnError,
      );

  @override
  Object? noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}

final class _Output implements Stdout {
  final StringBuffer _written = StringBuffer();

  @override
  void add(List<int> data) => _written.write(utf8.decode(data));

  @override
  void writeln([Object? object = '']) => _written.writeln(object);

  @override
  Future<void> flush() async {}

  @override
  String toString() => '$_written';

  @override
  Object? noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}
