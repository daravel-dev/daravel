import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../daravel/test/support/temp_directory.dart';

final class _Note extends Job {
  const _Note();
  static int handled = 0;
  @override
  String get jobName => 'note';
  @override
  Map<String, Object?> toJson() => const {};
  @override
  Future<void> handle(JobContext ctx) async => handled++;
}

final class _Out implements Stdout {
  _Out(this.text);
  final StringBuffer text;
  @override
  void write(Object? object) => text.write(object);
  @override
  void writeln([Object? object = '']) => text.writeln(object);
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// `queue:work` and `schedule:run` after `dartisan down`.
void main() {
  late Directory root;
  late String db;
  final ran = <String>[];

  Application downApp() => Application.configure(basePath: root.path)
      .withEnv({
        'APP_ENV': 'testing',
        'DB_DATABASE': db,
        'QUEUE_CONNECTION': 'database',
        'CACHE_STORE': 'file',
      })
      .withLogLevel(LogLevel.critical)
      .withMigrations(const [CreateJobsTable()])
      .withJobs([JobDefinition('note', (_) => const _Note())])
      .withSchedule((schedule) {
        schedule.call(() => ran.add('report')).named('report');
        schedule
            .call(() => ran.add('beat'))
            .named('beat')
            .evenInMaintenanceMode();
      })
      .create();

  setUp(() async {
    _Note.handled = 0;
    ran.clear();
    root = Directory.systemTemp.createTempSync('dartisan_down_work');
    db = p.join(root.path, 'app.sqlite');
    final app = downApp();
    await app.boot();
    await app.run(() async {
      await App.make<Migrator>().run();
      await Queue.push(const _Note());
    });
    await app.maintenanceMode.activate(MaintenanceModeDriver.payload());
    await app.shutdown();
  });
  tearDown(() => deleteTempDirectory(root));

  Future<(int, String)> run(List<String> args) async {
    final out = StringBuffer();
    final code = await IOOverrides.runZoned(
      () => DartisanRunner(downApp).execute(args),
      stdout: () => _Out(out),
      stderr: () => _Out(out),
    );
    return (code, '$out');
  }

  test('queue:work takes no job while the application is down', () async {
    final (code, out) = await run(['queue:work', '--stop-when-empty']);
    expect((code, _Note.handled), (0, 0));
    expect(out, contains('Processed 0 job(s).'));
  });

  test('queue:work --force works all the same', () async {
    final (code, out) = await run([
      'queue:work',
      '--stop-when-empty',
      '--force',
    ]);
    expect((code, _Note.handled), (0, 1), reason: out);
  });

  for (final option in [
    'memory',
    'tries',
    'timeout',
    'max-jobs',
    'max-time',
    'sleep',
    'backoff',
  ]) {
    test('queue:work --$option=12x is a usage error and takes no job; an empty '
        'one is as none', () async {
      var (code, out) = await run([
        'queue:work',
        '--stop-when-empty',
        '--force',
        '--$option=12x',
      ]);
      expect((code, _Note.handled), (64, 0), reason: out);
      expect(out, contains('--$option must be'));
      expect(out, contains('got "12x"'));
      // A script with a variable that is not set.
      (code, out) = await run([
        'queue:work',
        '--stop-when-empty',
        '--force',
        '--$option=',
      ]);
      expect((code, _Note.handled), (0, 1), reason: out);
    });
  }

  test('queue:work takes a fraction of a second for --sleep and --max-time, as '
      "Laravel's does", () async {
    final watch = Stopwatch()..start();
    final (code, out) = await run([
      'queue:work',
      '--force',
      '--sleep=0.1',
      '--max-time=0.5',
    ]);
    expect((code, _Note.handled), (0, 1), reason: out);
    expect(watch.elapsed, greaterThan(const Duration(milliseconds: 490)));
    // One wait of `--sleep=3`, the default, would already be longer.
    expect(watch.elapsed, lessThan(const Duration(seconds: 3)));
  });

  for (final option in ['sleep', 'max-time']) {
    for (final value in ['-1', '-0.5', 'NaN', 'Infinity']) {
      test('queue:work --$option=$value is a usage error', () async {
        final (code, out) = await run([
          'queue:work',
          '--stop-when-empty',
          '--force',
          '--$option=$value',
        ]);
        expect((code, _Note.handled), (64, 0), reason: out);
        expect(out, contains('--$option must be a number of seconds'));
        expect(out, contains('got "$value"'));
      });
    }
  }

  test('queue:work --once --max-jobs=12x is a usage error too', () async {
    final (code, out) = await run([
      'queue:work',
      '--once',
      '--force',
      '--max-jobs=12x',
    ]);
    expect((code, _Note.handled), (64, 0), reason: out);
  });

  for (final option in ['max-jobs', 'max-time', 'memory']) {
    test("queue:work --$option=0 is no limit, as Laravel's", () async {
      final app = downApp();
      await app.boot();
      await app.run(() => Queue.push(const _Note()));
      await app.shutdown();
      final (code, out) = await run([
        'queue:work',
        '--stop-when-empty',
        '--force',
        '--$option=0',
      ]);
      expect((code, _Note.handled), (0, 2), reason: out);
    });
  }

  test('schedule:run says what it skips, and runs a task that has '
      'evenInMaintenanceMode', () async {
    final (code, out) = await run(['schedule:run']);
    expect(ran, ['beat']);
    expect(code, 0);
    expect(out, contains('Running [report] ... SKIPPED (maintenance)'));
    expect(out, contains('Running [beat] ... DONE'));
  });
}
