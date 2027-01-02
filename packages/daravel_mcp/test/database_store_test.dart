import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mcp/daravel_mcp.dart';
import 'package:daravel_mcp/testing.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

import 'support.dart';

/// Sessions with `MCP_SESSION_STORE=database`, on a SQLite file, and on
/// PostgreSQL when `DARAVEL_TEST_PG` is set.
void main() {
  final pgUrl = Platform.environment['DARAVEL_TEST_PG'];

  Future<void> check(Map<String, String> database) async {
    final server = testServer();
    final app = buildApp(
      server: server,
      env: {...database, 'MCP_SESSION_STORE': 'database'},
    );
    await app.boot();
    addTearDown(app.shutdown);
    Future<SchemaBuilder> dropped() async {
      final schema = await Schema.builder();
      await schema.dropIfExists('cache');
      await schema.dropIfExists('cache_locks');
      return schema;
    }

    await app.run(() async => const CreateCacheTable().up(await dropped()));
    addTearDown(() => app.run(dropped));
    final mcp = McpTestClient(TestClient(app));
    // Without `notifications/initialized`, which is one of the changes.
    final started = await mcp.post(
      McpTestClient.jsonRpcRequest(1, 'initialize', {
        'protocolVersion': '2025-11-25',
      }),
    );
    expect(started.status, 200);
    final id = mcp.sessionId = started.headers.first('mcp-session-id')!;
    final answers = await [
      mcp.notify('notifications/initialized'),
      for (var i = 0; i < 4; i++)
        mcp.post(
          McpTestClient.jsonRpcRequest(i + 2, 'logging/setLevel', {
            'level': 'debug',
          }),
        ),
    ].wait;
    expect(answers.map((a) => a.status), [202, 200, 200, 200, 200]);
    await app.run(() async {
      final sessions = McpSessionStore(
        server,
        cache: Cache.store('database'),
        ttl: const Duration(minutes: 5),
      );
      final session = (await sessions.find(id))!;
      expect(session.clientReady, isTrue);
      expect(session.logLevel, McpLogLevel.debug);
      await sessions.push(id, {'a': 1});
      final longId = 'ü' * 1000;
      await sessions.flagCancel(id, longId, 'enough');
      expect(await sessions.cancelFlag(id, longId), 'enough');
      expect(await sessions.cancelFlag(id, longId), isNull);
      // What has ended is not written again.
      expect(await sessions.delete(id), isTrue);
      await sessions.save(session);
      expect(await sessions.find(id), isNull);
    });
  }

  test('two requests at once, a long id and an end, on SQLite', () async {
    final folder = await Directory.systemTemp.createTemp('mcp_database_');
    addTearDown(() => folder.delete(recursive: true));
    await check({'DB_DATABASE': '${folder.path}/mcp.sqlite'});
  });

  test(
    'two requests at once, a long id and an end, on PostgreSQL',
    () => check({'DB_CONNECTION': 'pgsql', 'DB_URL': pgUrl!}),
    skip: pgUrl == null || pgUrl.isEmpty ? 'needs DARAVEL_TEST_PG' : false,
  );
}
