import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/temp_directory.dart';

LogRecord record(DateTime time, String message) => LogRecord(
  time: time,
  level: LogLevel.info,
  message: message,
  channel: 'daily',
);

Future<void> _logMany(String directory, DateTime day, int isolate) async {
  final handler = DailyFileHandler(directory);
  for (var i = 0; i < 100; i++) {
    handler.handle(record(day, '$isolate-$i'));
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
  await handler.close();
}

List<String> messagesIn(File file) => [
  for (final line in file.readAsLinesSync())
    (jsonDecode(line) as Map<String, Object?>)['message']! as String,
];

void main() {
  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('daravel_log_output_');
  });
  tearDown(() async {
    if (dir.existsSync()) {
      await deleteTempDirectory(dir);
    }
  });

  group('DailyFileHandler', () {
    test('a file that could not be opened is opened again once retryAfter has '
        'passed, not before', () async {
      final day = DateTime.utc(2026, 11, 6, 12);
      const pause = Duration(milliseconds: 600);
      final handler = DailyFileHandler(dir.path, retryAfter: pause);
      final path = handler.pathFor(day);
      Directory(path).createSync();
      final failed = Stopwatch()..start();
      handler.handle(record(day, 'lost'));
      await handler.flush();
      Directory(path).deleteSync();
      handler.handle(record(day, 'too early'));
      await handler.flush();
      final early = failed.elapsed < pause;
      await Future<void>.delayed(pause);
      handler.handle(record(day, 'kept'));
      await handler.close();
      if (early) {
        expect(messagesIn(File(path)), ['kept']);
        expect(handler.dropped, 2);
      }
      expect(messagesIn(File(path)), contains('kept'));
    });

    test('a file that cannot be opened is no uncaught error, and later lines '
        'land once it can be', () async {
      final day = DateTime.utc(2026, 11, 6, 12);
      final handler = DailyFileHandler(dir.path, retryAfter: Duration.zero);
      final path = handler.pathFor(day);
      // A directory where the file should be: opening it fails (EISDIR on
      // Linux and macOS, access denied on Windows).
      Directory(path).createSync();
      final errors = <Object>[];
      await runZonedGuarded(() async {
        for (var i = 0; i < 5; i++) {
          handler.handle(record(day, 'lost $i'));
        }
        await handler.flush();
      }, (error, _) => errors.add(error));
      expect(errors, isEmpty);
      expect(handler.dropped, 5);
      expect(handler.pendingBytes, 0);

      Directory(path).deleteSync();
      await runZonedGuarded(() async {
        handler
          ..handle(record(day, 'kept 1'))
          ..handle(record(day, 'kept 2'));
        await handler.close();
      }, (error, _) => errors.add(error));
      expect(errors, isEmpty);
      expect(messagesIn(File(path)), ['kept 1', 'kept 2']);
    });

    test('a line that a full disk or a kill cut short takes none of the '
        'later ones with it', () async {
      final day = DateTime.utc(2026, 11, 6, 12);
      final handler = DailyFileHandler(dir.path);
      final file = File(handler.pathFor(day))
        ..writeAsStringSync('{"message":"whole"}\n{"message":"to');
      handler
        ..handle(record(day, 'kept 1'))
        ..handle(record(day, 'kept 2'));
      await handler.flush();
      // By another process, while this one has the file open.
      file.writeAsStringSync('{"mess', mode: FileMode.append);
      handler.handle(record(day, 'kept 3'));
      await handler.close();
      final lines = file.readAsLinesSync();
      expect(lines.take(2), ['{"message":"whole"}', '{"message":"to']);
      expect(lines.removeAt(4), '{"mess');
      expect(
        [
          for (final line in lines.skip(2))
            (jsonDecode(line) as Map<String, Object?>)['message'],
        ],
        ['kept 1', 'kept 2', 'kept 3'],
      );
    });

    test('a file that was deleted, or moved away by logrotate, takes no more '
        'lines: they go to a new one', () async {
      final day = DateTime.utc(2026, 11, 6, 12);
      final logs = Directory('${dir.path}/logs');
      final handler = DailyFileHandler(logs.path);
      final file = File(handler.pathFor(day));
      Future<void> log(String message) async {
        // The file is looked at once a second at most.
        await Future<void>.delayed(const Duration(milliseconds: 1100));
        handler.handle(record(day, message));
        await handler.flush();
      }

      handler.handle(record(day, 'first'));
      await log('second');
      final moved = file.renameSync('${file.path}.1');
      await log('after the move');
      expect(messagesIn(moved), ['first', 'second']);
      expect(messagesIn(file), ['after the move']);

      // As logrotate with `create`.
      file.renameSync('${file.path}.2');
      file.createSync();
      await log('after the next move');
      expect(messagesIn(file), ['after the next move']);

      // As logrotate with `copytruncate`.
      file.writeAsStringSync('');
      await log('after the cut');
      expect(messagesIn(file), ['after the cut']);

      logs.deleteSync(recursive: true);
      await log('after the deletion');
      await handler.close();
      expect(messagesIn(file), ['after the deletion']);
      expect(handler.dropped, 0);
    }, testOn: '!windows');

    test('a line of an earlier day deletes no newer file', () async {
      final day = DateTime.utc(2026, 12, 29, 12);
      DateTime before(int days) => day.subtract(Duration(days: days));
      for (final days in [1, 2]) {
        final handler = DailyFileHandler('${dir.path}/$days', days: days);
        File file(int before_) => File(handler.pathFor(before(before_)));
        handler
          ..handle(record(before(1), 'yesterday'))
          ..handle(record(day, 'today'));
        await handler.flush();
        // The clock was set back, or another process is behind.
        handler.handle(record(before(5), 'late'));
        await handler.close();

        expect(messagesIn(file(0)), ['today'], reason: '$days');
        expect(file(1).existsSync(), days == 2, reason: '$days');
        expect(messagesIn(file(5)), ['late'], reason: '$days');

        // The next one to look finds it older than the days that are kept.
        final next = DailyFileHandler(handler.directory, days: days)
          ..handle(record(day, 'today too'));
        await next.close();
        expect(messagesIn(file(0)), ['today', 'today too'], reason: '$days');
        expect(file(5).existsSync(), isFalse, reason: '$days');
      }
    });

    test('the file of the day before, moved away in the night, does not come '
        'back empty', () async {
      final day = DateTime.utc(2026, 11, 6, 12);
      final handler = DailyFileHandler(dir.path, days: 2);
      final older = File(handler.pathFor(day.subtract(const Duration(days: 1))))
        ..writeAsStringSync('{"message":"older"}\n');
      handler.handle(record(day, 'first'));
      await handler.flush();
      final file = File(handler.pathFor(day));
      final moved = file.renameSync('${file.path}.1');
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      final next = day.add(const Duration(days: 1));
      handler.handle(record(next, 'the next day'));
      await handler.close();
      expect(file.existsSync(), isFalse);
      expect(messagesIn(moved), ['first']);
      expect(messagesIn(File(handler.pathFor(next))), ['the next day']);
      // One of the two days that are kept: an empty file took its place.
      expect(older.existsSync(), isTrue);
    }, testOn: '!windows');

    test('a file whose path cannot be opened again takes the lines as long as '
        'it is open', () async {
      final day = DateTime.utc(2026, 11, 6, 12);
      final logs = Directory('${dir.path}/logs');
      final handler = DailyFileHandler(logs.path)..handle(record(day, 'first'));
      await handler.flush();
      final file = File(handler.pathFor(day));
      // As a directory that another user took over: no way to the file now.
      final aside = logs.renameSync('${dir.path}/aside');
      final inTheWay = File(logs.path)..createSync();
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      handler.handle(record(day, 'second'));
      await handler.flush();
      expect(handler.dropped, 0);
      expect(messagesIn(File('${aside.path}/${p.basename(file.path)}')), [
        'first',
        'second',
      ]);

      inTheWay.deleteSync();
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      handler.handle(record(day, 'third'));
      await handler.close();
      expect(messagesIn(file), ['third']);
    }, testOn: '!windows');

    test('isolates that write to one file lose no line', () async {
      final day = DateTime.utc(2026, 11, 6, 12);
      final path = dir.path;
      await Future.wait([
        for (var i = 0; i < 4; i++) Isolate.run(() => _logMany(path, day, i)),
      ]);
      final lines = messagesIn(File(DailyFileHandler(path).pathFor(day)));
      expect(lines, hasLength(400));
      expect(lines.toSet(), hasLength(400));
    });

    test('several writers of one file, as the isolates and processes of a '
        'server are, keep all their lines', () async {
      final day = DateTime.utc(2026, 11, 6, 12);
      final writers = [for (var i = 0; i < 4; i++) DailyFileHandler(dir.path)];
      // Each has the file open before the others go on.
      for (final (i, writer) in writers.indexed) {
        writer.handle(record(day, '$i: first'));
        await writer.flush();
      }
      for (var line = 0; line < 50; line++) {
        for (final (i, writer) in writers.indexed) {
          writer.handle(record(day, '$i: $line'));
        }
        await Future<void>.delayed(Duration.zero);
      }
      await Future.wait([for (final writer in writers) writer.close()]);
      expect(
        messagesIn(File(writers.first.pathFor(day))),
        unorderedEquals([
          for (var i = 0; i < 4; i++) ...[
            '$i: first',
            for (var line = 0; line < 50; line++) '$i: $line',
          ],
        ]),
      );
    });

    test('memory waiting for the disk is bounded: lines past the limit are '
        'dropped and counted', () async {
      const limit = 64 * 1024;
      final handler = DailyFileHandler(dir.path, maxPendingBytes: limit);
      final day = DateTime.utc(2026, 11, 6);
      final before = LogLineQueue.droppedTotal;
      var peak = 0;
      const lines = 20000;
      for (var i = 0; i < lines; i++) {
        handler.handle(record(day, 'line $i'));
        if (handler.pendingBytes > peak) {
          peak = handler.pendingBytes;
        }
      }
      expect(peak, lessThanOrEqualTo(limit));
      expect(handler.dropped, greaterThan(0));
      expect(LogLineQueue.droppedTotal - before, handler.dropped);
      await handler.close();
      final written = messagesIn(File(handler.pathFor(day)));
      expect(written, hasLength(lines - handler.dropped));
      // What was kept is in order and starts at the first line.
      expect(written.first, 'line 0');
    });

    test('rotation writes every line of the previous day before close '
        'returns', () async {
      final handler = DailyFileHandler(dir.path, days: 0);
      final first = DateTime.utc(2026, 11, 5, 23, 59);
      final second = DateTime.utc(2026, 11, 6, 0, 1);
      for (var i = 0; i < 1000; i++) {
        handler.handle(record(first, 'a$i'));
      }
      handler.handle(record(second, 'b0'));
      await handler.close();
      expect(messagesIn(File(handler.pathFor(first))), hasLength(1000));
      expect(messagesIn(File(handler.pathFor(second))), ['b0']);
      expect(handler.dropped, 0);
    });
  });

  // Windows deletes no directory with an open file in it.
  group('the log of a process whose release a deploy deleted', () {
    final today = DateTime.utc(2026, 11, 6, 12);
    final tomorrow = DateTime.utc(2026, 11, 7, 12);
    late Directory release;
    late LogHandler handler;
    late List<String> err;

    Future<void> log(DateTime time, String message) async {
      handler.handle(record(time, message));
      await (handler as DailyFileHandler).flush();
    }

    /// [body] with the daily log of an application in [release], as the
    /// supervisor has it.
    Future<void> run(
      Future<void> Function() body, {
      LoggingConfig config = const LoggingConfig(
        channel: 'daily',
        path: 'storage/logs',
      ),
    }) async {
      err = [];
      await IOOverrides.runZoned(() async {
        final logger = Logger.fromConfig(config, basePath: release.path);
        handler = logger.handlers.whereType<DailyFileHandler>().single;
        await body();
        await logger.close();
      }, stderr: () => _Stderr(err));
    }

    setUp(() => release = Directory(p.join(dir.path, 'r1'))..createSync());

    test('it goes to stderr, and the directory is not made again', () async {
      await run(() async {
        await log(today, 'served');
        expect(messagesIn(File((handler as DailyFileHandler).pathFor(today))), [
          'served',
        ]);
        await deleteTempDirectory(release);
        // Into the deleted file, until the directory is looked up again.
        await log(today, 'lost');
        await Future<void>.delayed(const Duration(seconds: 5));
        await log(today, 'swapping');
        await log(tomorrow, 'swapped');
      });
      expect(release.existsSync(), isFalse);
      expect((handler as DailyFileHandler).dropped, 0);
      expect(err.first, contains('is gone: its log lines go to stderr now'));
      expect(
        [for (final line in err.skip(1)) (jsonDecode(line) as Map)['message']],
        ['swapping', 'swapped'],
      );
    });

    for (final beside in ['console', 'json', 'null']) {
      test(
        'beside `$beside` in LOG_STACK, each line is written once',
        () async {
          await run(
            () async {
              await log(today, 'served');
              await deleteTempDirectory(release);
              // Given to the daily handler only: the other one has written it.
              await log(tomorrow, 'swapped');
            },
            config: LoggingConfig(
              channel: 'stack',
              stack: ['daily', beside],
              path: 'storage/logs',
            ),
          );
          expect(release.existsSync(), isFalse);
          expect(
            err.first,
            contains(beside == 'null' ? 'stderr now' : 'the other channels'),
          );
          expect(err.skip(1), hasLength(beside == 'null' ? 1 : 0));
        },
      );
    }

    test('its first line, after the release was deleted, goes to the shared '
        'storage', () async {
      final logs = Directory(p.join(dir.path, 'shared', 'logs'))
        ..createSync(recursive: true);
      Link(p.join(release.path, 'storage')).createSync(logs.parent.path);
      await run(() async {
        await deleteTempDirectory(release);
        await log(tomorrow, 'late');
      });
      expect(release.existsSync(), isFalse);
      expect(err, isEmpty);
      expect(messagesIn(File(p.join(logs.path, 'daravel-2026-11-07.log'))), [
        'late',
      ]);
    });

    test('it stays in the shared storage that the release linked to', () async {
      final shared = Directory(p.join(dir.path, 'shared'))..createSync();
      Link(p.join(release.path, 'storage')).createSync(shared.path);
      await run(() async {
        await log(today, 'served');
        await deleteTempDirectory(release);
        await log(tomorrow, 'swapped');
      });
      expect(release.existsSync(), isFalse);
      expect(err, isEmpty);
      final logs = p.join(shared.path, 'logs');
      expect(messagesIn(File(p.join(logs, 'daravel-2026-11-06.log'))), [
        'served',
      ]);
      expect(messagesIn(File(p.join(logs, 'daravel-2026-11-07.log'))), [
        'swapped',
      ]);
    });
  }, testOn: '!windows');

  test('LogLineQueue keeps order per target and flushes', () async {
    final written = <(Object?, String)>[];
    final queue = LogLineQueue((bytes, target) async {
      written.add((target, utf8.decode(bytes)));
    });
    queue
      ..add('a', target: 'x')
      ..add('b', target: 'x')
      ..add('c', target: 'y');
    expect(queue.isIdle, isFalse);
    await queue.flush();
    expect(queue.isIdle, isTrue);
    // Batches never mix targets; how lines are batched is up to the loop.
    expect(written.map((w) => w.$2).join(), 'a\nb\nc\n');
    expect(written.where((w) => w.$1 == 'y').map((w) => w.$2), ['c\n']);
  });

  test('a failing writer drops its lines without an uncaught error', () async {
    final errors = <Object>[];
    late LogLineQueue queue;
    await runZonedGuarded(() async {
      queue = LogLineQueue((_, _) => Future<void>.error(StateError('disk')));
      queue
        ..add('a')
        ..add('b');
      await queue.flush();
    }, (error, _) => errors.add(error));
    expect(errors, isEmpty);
    expect(queue.dropped, 2);
    expect(queue.pendingBytes, 0);
  });

  test('the console handler never blocks on a stdout nobody reads', () async {
    const lines = 20000;
    final child = await Process.start(Platform.resolvedExecutable, [
      p.join('test', 'logging', 'console_flood_main.dart'),
      '$lines',
    ]);
    // stdout is not read until the child says logging returned: with a
    // blocking write the pipe fills after a few KB and the child hangs.
    final stderrLines = StreamIterator(
      child.stderr.transform(utf8.decoder).transform(const LineSplitter()),
    );
    Future<String> next(String start, Duration within) => () async {
      while (await stderrLines.moveNext()) {
        if (stderrLines.current.startsWith(start)) {
          return stderrLines.current;
        }
      }
      fail('the child ended without a line "$start"');
    }().timeout(within);
    // It compiles Daravel first, a minute on a busy machine: that is not
    // the time in which logging has to return.
    await next('started', const Duration(minutes: 3));
    expect(await next('logged ', const Duration(seconds: 60)), 'logged 0');
    await stderrLines.cancel();
    final out = await child.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .where((line) => line.contains('[INFO] line '))
        .length;
    expect(await child.exitCode, 0);
    expect(out, lines);
  }, timeout: const Timeout(Duration(minutes: 5)));
}

/// Keeps the lines written to standard error.
final class _Stderr implements Stdout {
  _Stderr(this.lines);

  final List<String> lines;

  @override
  void writeln([Object? object = '']) => lines.add('$object');

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
