import 'dart:async';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../daravel/test/support/temp_directory.dart';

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

/// [TagCommand], also called `tag:say`.
final class AliasedTagCommand extends TagCommand {
  AliasedTagCommand(super._);

  @override
  List<String> get aliases => const ['tag:say'];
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
  tearDown(() => deleteTempDirectory(root));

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

  test('a command added to the runner after it was built runs too, one run '
      'at a time', () async {
    TagCommand.release = Completer<void>();
    TagCommand.seen.clear();
    final runner = DartisanRunner(() => createApp('file'))
      ..addCommand(TagCommand((() => createApp('file'))));
    final a = runner.runNamed('tag:echo', ['--tag=a']);
    final b = runner.runNamed('tag:echo', ['--tag=b']);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(TagCommand.seen, isEmpty);
    TagCommand.release.complete();
    expect(await Future.wait([a, b]), [0, 0]);
    expect(TagCommand.seen, ['a', 'b']);
  });

  test('a command added after it was built, called by its name and by an '
      'alias, runs one call at a time', () async {
    TagCommand.release = Completer<void>();
    TagCommand.seen.clear();
    final runner = DartisanRunner(() => createApp('file'))
      ..addCommand(AliasedTagCommand((() => createApp('file'))));
    final a = runner.runNamed('tag:echo', ['--tag=a']);
    final b = runner.runNamed('tag:say', ['--tag=b']);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(TagCommand.seen, isEmpty);
    TagCommand.release.complete();
    expect(await Future.wait([a, b]), [0, 0]);
    expect(TagCommand.seen, ['a', 'b']);
  });

  test(
    'the command factories are the ones the runner was built with',
    () async {
      TagCommand.release = Completer<void>()..complete();
      TagCommand.seen.clear();
      final factories = <CommandFactory>[TagCommand.new];
      final runner = DartisanRunner(
        () => createApp('file'),
        commands: factories,
      );
      factories.clear();
      expect(await runner.runNamed('tag:echo', ['--tag=kept']), 0);
      expect(TagCommand.seen, ['kept']);
    },
  );

  group('a stop signal bounds schedule:run', () {
    late void Function() signal;
    late Completer<int> exited;

    Future<int> scheduleRun(
      void Function(Schedule schedule) tasks, {
      void Function(ApplicationBuilder builder)? configure,
      String command = 'schedule:run',
    }) {
      exited = Completer<int>();
      Application factory() {
        final builder = Application.configure(basePath: root.path)
            .withEnv({
              'APP_ENV': 'testing',
              'DB_DATABASE': p.join(root.path, 'database.sqlite'),
              'CACHE_STORE': 'file',
            })
            .withSchedule(tasks);
        configure?.call(builder);
        return builder.create();
      }

      Future<void> Function() watchSignals(void Function() stop) {
        signal = stop;
        return () async {};
      }

      void exitProcess(int code) {
        if (!exited.isCompleted) {
          exited.complete(code);
        }
      }

      const drain = Duration(milliseconds: 50);
      const cleanup = Duration(milliseconds: 200);
      final runner = CommandRunner<int>('dartisan', 'test')
        ..addCommand(
          ScheduleRunCommand.withHooks(
            factory,
            DartisanRunner(factory),
            watchSignals: watchSignals,
            drain: drain,
            cleanup: cleanup,
            exitProcess: exitProcess,
          ),
        )
        ..addCommand(
          ScheduleWorkCommand.withHooks(
            factory,
            DartisanRunner(factory),
            watchSignals: watchSignals,
            drain: drain,
            cleanup: cleanup,
            exitProcess: exitProcess,
          ),
        );
      // ignore: close_sinks (stdout of the zone, never opened)
      final out = _Capture();
      return IOOverrides.runZoned(
        () async => await runner.run([command]) ?? 0,
        getCurrentDirectory: () => root,
        stdout: () => out,
        stderr: () => out,
      );
    }

    // Frozen at the start of a minute: on the real clock a first tick
    // landing at a minute's end is skipped as late, and nothing starts.
    void freezeClock() {
      Clock.fake(DateTime.utc(2026, 10, 24, 3, 0));
      addTearDown(Clock.restore);
    }

    // A bound, so a run that never starts fails instead of hanging.
    const bound = Duration(seconds: 10);

    test('a foreground task that never returns', () async {
      freezeClock();
      final started = Completer<void>();
      final code = scheduleRun((schedule) {
        schedule
            .call(() {
              if (!started.isCompleted) {
                started.complete();
              }
              return Completer<void>().future;
            })
            .everySecond()
            .withoutOverlapping()
            .named('stalled');
      });
      await started.future.timeout(bound);
      signal();
      expect(await code.timeout(const Duration(seconds: 3)), 1);
      expect(await exited.future.timeout(bound), 1);
    });

    test('schedule:work: a foreground task that never returns', () async {
      freezeClock();
      final started = Completer<void>();
      final code = scheduleRun(command: 'schedule:work', (schedule) {
        schedule
            .call(() {
              if (!started.isCompleted) {
                started.complete();
              }
              return Completer<void>().future;
            })
            .everySecond()
            .withoutOverlapping()
            .named('stalled');
      });
      await started.future.timeout(bound);
      signal();
      expect(await code.timeout(const Duration(seconds: 3)), 0);
      expect(await exited.future.timeout(bound), 0);
    });

    test('a filter that never answers', () async {
      freezeClock();
      final started = Completer<void>();
      final code = scheduleRun((schedule) {
        schedule
            .call(() {})
            .everySecond()
            .when(() {
              if (!started.isCompleted) {
                started.complete();
              }
              return Completer<bool>().future;
            })
            .named('stalled filter');
      });
      await started.future.timeout(bound);
      signal();
      expect(await code.timeout(const Duration(seconds: 3)), 1);
      expect(await exited.future.timeout(bound), 1);
    });

    test(
      'schedule:work: a shutdown that never ends after the drain gave up',
      () async {
        freezeClock();
        final started = Completer<void>();
        unawaited(
          scheduleRun(
            command: 'schedule:work',
            (schedule) {
              schedule
                  .call(() {
                    if (!started.isCompleted) {
                      started.complete();
                    }
                    return Completer<void>().future;
                  })
                  .everySecond()
                  .withoutOverlapping()
                  .named('stalled');
            },
            configure: (builder) =>
                builder.withShutdown((_) => Completer<void>().future),
          ),
        );
        await started.future.timeout(bound);
        signal();
        expect(await exited.future.timeout(const Duration(seconds: 3)), 0);
      },
    );

    test('a shutdown that never ends after the drain gave up', () async {
      final started = Completer<void>();
      unawaited(
        scheduleRun(
          (schedule) {
            schedule
                .call(() {
                  started.complete();
                  return Completer<void>().future;
                })
                .everyMinute()
                .named('stalled');
          },
          configure: (builder) =>
              builder.withShutdown((_) => Completer<void>().future),
        ),
      );
      await started.future.timeout(bound);
      signal();
      expect(await exited.future.timeout(const Duration(seconds: 3)), 1);
    });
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
  Future<void> flush() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}
