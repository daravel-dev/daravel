import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// `schedule:list` shows a sub-minute task as Laravel does, and
/// `schedule:interrupt` leaves its signal in the default cache store
/// (#530).
void main() {
  late Directory root;

  setUp(() {
    root = Directory.systemTemp.createTempSync('dartisan_schedule');
    File(p.join(root.path, 'pubspec.yaml')).writeAsStringSync('name: demo\n');
    Directory(p.join(root.path, 'bootstrap')).createSync();
  });
  tearDown(() => root.deleteSync(recursive: true));

  Application createApp(String cacheStore) =>
      Application.configure(basePath: root.path)
          .withEnv({
            'APP_ENV': 'testing',
            'DB_DATABASE': p.join(root.path, 'database.sqlite'),
            'CACHE_STORE': cacheStore,
          })
          .withSchedule((schedule) {
            schedule.call(() {}).everyTenSeconds().named('drain');
            schedule.call(() {}).hourly().named('report');
          })
          .create();

  Future<(int, String, String)> run(
    List<String> args, {
    String cacheStore = 'file',
  }) async {
    // ignore: close_sinks (stdout of the zone, never opened)
    final out = _Capture();
    // ignore: close_sinks (stderr of the zone, never opened)
    final err = _Capture();
    final code = await IOOverrides.runZoned(
      () => DartisanRunner(() => createApp(cacheStore)).execute(args),
      getCurrentDirectory: () => root,
      stdout: () => out,
      stderr: () => err,
    );
    return (code, '${out.buffer}', '${err.buffer}');
  }

  test('schedule:list shows the repeat of a sub-minute task', () async {
    final (code, out, _) = await run(['schedule:list']);
    expect(code, 0);
    final drain = out.split('\n').singleWhere((l) => l.contains('drain'));
    expect(drain, contains('* * * * * 10s'));
    final report = out.split('\n').singleWhere((l) => l.contains('report'));
    expect(report, contains('0 * * * *'));
    expect(report, isNot(contains('s ')));
  });

  test('schedule:interrupt leaves the signal in the default cache '
      'store', () async {
    final (code, out, _) = await run(['schedule:interrupt']);
    expect(code, 0);
    expect(out, contains('Broadcasting schedule interrupt signal.'));
    final app = createApp('file');
    await app.boot();
    try {
      await app.run(() async {
        expect(await Cache.get<bool>(Scheduler.interruptKey), isTrue);
      });
    } finally {
      await app.shutdown();
    }
  });

  test('schedule:interrupt refuses a store in the process memory', () async {
    final (code, _, err) = await run([
      'schedule:interrupt',
    ], cacheStore: 'memory');
    expect(code, 1);
    expect(err, contains('CACHE_STORE'));
  });
}

/// Collects what a command prints.
final class _Capture implements Stdout {
  final StringBuffer buffer = StringBuffer();

  @override
  void write(Object? object) => buffer.write(object);

  @override
  void writeln([Object? object = '']) => buffer.writeln(object);

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}
