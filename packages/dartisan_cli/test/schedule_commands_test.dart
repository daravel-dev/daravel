import 'dart:async';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// Reads its `--tag` only after [release] completes.
final class TagCommand extends Command<int> {
  TagCommand(AppFactory _) {
    argParser.addOption('tag');
  }

  static Completer<void> release = Completer<void>();
  static final List<String?> seen = <String?>[];

  @override
  String get name => 'tag:echo';

  @override
  String get description => 'Echo the tag.';

  @override
  Future<int> run() async {
    await release.future;
    seen.add(argResults!['tag'] as String?);
    return 0;
  }
}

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

  Application createApp(
    String cacheStore, {
    void Function(Schedule schedule)? tasks,
  }) => Application.configure(basePath: root.path)
      .withEnv({
        'APP_ENV': 'testing',
        'DB_DATABASE': p.join(root.path, 'database.sqlite'),
        'CACHE_STORE': cacheStore,
      })
      .withCacheStore('local', (_) => MemoryStore())
      .withSchedule(
        tasks ??
            (schedule) {
              schedule.call(() {}).everyTenSeconds().named('drain');
              schedule.call(() {}).hourly().named('report');
            },
      )
      .create();

  Future<(int, String, String)> run(
    List<String> args, {
    String cacheStore = 'file',
    void Function(Schedule schedule)? tasks,
  }) async {
    // ignore: close_sinks (stdout of the zone, never opened)
    final out = _Capture();
    // ignore: close_sinks (stderr of the zone, never opened)
    final err = _Capture();
    final code = await IOOverrides.runZoned(
      () =>
          DartisanRunner(() => createApp(cacheStore, tasks: tasks))
              .execute(args),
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
        // The time it was raised, which runs started before it compare.
        expect(await Cache.get<int>(Scheduler.interruptKey), isNotNull);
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

  test('schedule:interrupt looks at the store, not at its name', () async {
    final (code, _, err) = await run([
      'schedule:interrupt',
    ], cacheStore: 'local');
    expect(code, 1);
    expect(err, contains('CACHE_STORE'));
  });

  test('two scheduled runs of one command keep their own arguments', () async {
    TagCommand.release = Completer<void>();
    TagCommand.seen.clear();
    final runner = DartisanRunner(
      () => createApp('file'),
      commands: [TagCommand.new],
    );
    final a = runner.runNamed('tag:echo', ['--tag=a']);
    final b = runner.runNamed('tag:echo', ['--tag=b']);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    TagCommand.release.complete();
    expect(await Future.wait([a, b]), [0, 0]);
    expect(TagCommand.seen, unorderedEquals(['a', 'b']));
  });

  test('schedule:run waits for a background task before it shuts down, and '
      'prints each result as it comes', () async {
    var done = false;
    final (code, out, _) = await run(
      ['schedule:run'],
      tasks: (schedule) {
        schedule
            .call(() async {
              await Future<void>.delayed(const Duration(milliseconds: 100));
              done = true;
            })
            .everyMinute()
            .runInBackground()
            .named('background');
      },
    );
    expect(code, 0);
    expect(done, isTrue, reason: 'the application stayed up for it');
    expect(
      out,
      matches(RegExp(r'\d{4}-\d\d-\d\d \d\d:\d\d:\d\d Running \[background\]')),
    );
    expect(out, contains('IN BACKGROUND'));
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
