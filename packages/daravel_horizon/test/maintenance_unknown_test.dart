import 'dart:async';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:daravel/daravel.dart';
import 'package:daravel_horizon/commands.dart';
import 'package:daravel_horizon/daravel_horizon.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

/// The maintenance store of the servers, which can stop to answer.
final class _Shared implements CacheStore {
  static bool answers = true;

  @override
  StateScope get scope => StateScope.cluster;
  @override
  Future<Object?> get(String key) =>
      answers ? Future.value() : Completer<Object?>().future;
  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Standard output, kept.
final class _Out implements Stdout {
  final StringBuffer text = StringBuffer();

  @override
  void writeln([Object? object = '']) => text.writeln(object);
  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final Directory _base = Directory.systemTemp.createTempSync('horizon_unknown_');

Application _app() => Application.configure(basePath: _base.path)
    .withEnv({
      'APP_ENV': 'testing',
      'DB_DATABASE': '${_base.path}/app.sqlite',
      'QUEUE_CONNECTION': 'database',
      'CACHE_STORE': 'file',
      'APP_MAINTENANCE_DRIVER': 'cache',
      'APP_MAINTENANCE_STORE': 'shared',
      'HORIZON_ALLOW_SQLITE': 'true',
    })
    .withLogLevel(LogLevel.critical)
    .withCacheStore('shared', (_) => _Shared())
    .withMigrations(const [CreateJobsTable()])
    .withHorizon(createApp: _app, plans: const [])
    .create();

/// What only shows whether the application is down says that it does not know
/// when the store does not tell: the workers may have read it before, and
/// work.
void main() {
  late Application app;

  setUp(() async {
    _Shared.answers = true;
    HorizonDashboard.auth((Request request) => true);
    app = _app();
    await app.boot();
    await app.run(() => App.make<Migrator>().run());
  });
  tearDown(() async {
    HorizonDashboard.auth(null);
    await app.shutdown();
  });
  tearDownAll(() => _base.deleteSync(recursive: true));

  test('the dashboard answers within a second or two', () async {
    final client = TestClient(app);
    (await client.get('/horizon')).assertOk();
    _Shared.answers = false;
    final stats = await client
        .get('/horizon/api/stats')
        .timeout(const Duration(seconds: 4));
    expect(stats.status, 200, reason: stats.body);
    expect(stats.jsonMap, containsPair('down', null));
    final page = await client.get('/horizon');
    expect(page.body, contains("s.down===null?' (down: not known)'"));
  });

  test('horizon:status', () async {
    await HorizonSignals.publishStatus(
      app.container.make<QueueManager>().signalStore!,
      'horizon',
      {
        'state': 'running',
        'at': DateTime.now().millisecondsSinceEpoch,
        'supervisors': <String, Object?>{},
      },
    );
    _Shared.answers = false;
    // ignore: close_sinks (keeps what is written, nothing to close)
    final out = _Out();
    final runner = CommandRunner<int>('dartisan', 'test');
    for (final factory in horizonCommands) {
      runner.addCommand(factory(_app));
    }
    final code = await IOOverrides.runZoned(
      () => runner.run(['horizon:status']),
      stdout: () => out,
    ).timeout(const Duration(seconds: 4));
    expect(code, 0);
    expect(
      '${out.text}',
      startsWith(
        'Horizon is running.\n'
        'Whether the application is down is not known: its maintenance store '
        'does not answer.\n',
      ),
    );
  });
}
