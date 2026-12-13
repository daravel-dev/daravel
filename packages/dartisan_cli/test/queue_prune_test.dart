import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:test/test.dart';

/// `queue:prune-batches` and `queue:prune-failed`, as Laravel's
/// `PruneBatchesCommand` and `PruneFailedJobsCommand`: the options and
/// their defaults, the cutoff from `Clock.now()`, the lines printed, and
/// both run by the scheduler.
void main() {
  late Directory dir;
  late String db;
  // Midnight: `daily()` tasks are due.
  final now = DateTime.utc(2026, 12, 14);
  int hoursAgo(num hours) =>
      now.millisecondsSinceEpoch ~/ 1000 - (hours * 3600).round();

  Application queueApp({void Function(Schedule schedule)? schedule}) {
    final builder = Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'production',
          'DB_DATABASE': db,
          'QUEUE_CONNECTION': 'database',
        })
        .withLogLevel(LogLevel.critical)
        .withMigrations(const [CreateJobsTable()]);
    return (schedule == null ? builder : builder.withSchedule(schedule))
        .create();
  }

  Future<T> inApp<T>(Future<T> Function() body) async {
    final app = queueApp();
    await app.boot();
    try {
      return await app.run(body);
    } finally {
      await app.shutdown();
    }
  }

  Future<void> batch(
    String id, {
    required int createdAt,
    int? finishedAt,
    int? cancelledAt,
  }) => DB.table('job_batches').insert({
    'id': id,
    'name': '',
    'total_jobs': 1,
    'pending_jobs': 0,
    'failed_jobs': 0,
    'failed_job_ids': '[]',
    'cancelled_at': cancelledAt,
    'created_at': createdAt,
    'finished_at': finishedAt,
  });

  Future<void> failed(String uuid, DateTime failedAt) =>
      DB.table('failed_jobs').insert({
        'uuid': uuid,
        'connection': 'database',
        'queue': 'default',
        'payload': '{}',
        'exception': 'StateError: boom',
        'failed_at': failedAt,
      });

  Future<List<String>> left(String table, String column) => inApp(
    () async => [
      for (final row in await DB.table(table).orderBy(column).get())
        row[column]! as String,
    ],
  );

  setUp(() async {
    Clock.fake(now);
    dir = Directory.systemTemp.createTempSync('queue_prune_');
    db = '${dir.path}${Platform.pathSeparator}app.sqlite';
    await inApp(() async {
      await App.make<Migrator>().run();
      final old = hoursAgo(1000);
      // Finished: 23 and 25 hours ago, and 47 and 49.
      await batch('f23', createdAt: old, finishedAt: hoursAgo(23));
      await batch('f25', createdAt: old, finishedAt: hoursAgo(25));
      await batch('f47', createdAt: old, finishedAt: hoursAgo(47));
      await batch('f49', createdAt: old, finishedAt: hoursAgo(49));
      // Unfinished, created 71 and 73 hours ago.
      await batch('u71', createdAt: hoursAgo(71));
      await batch('u73', createdAt: hoursAgo(73));
      // Cancelled and finished, created 71 and 73 hours ago (cancelled
      // just now, which Laravel does not look at).
      await batch(
        'x71',
        createdAt: hoursAgo(71),
        finishedAt: hoursAgo(1),
        cancelledAt: hoursAgo(0),
      );
      await batch(
        'x73',
        createdAt: hoursAgo(73),
        finishedAt: hoursAgo(1),
        cancelledAt: hoursAgo(0),
      );
      await failed('j23', now.subtract(const Duration(hours: 23)));
      await failed('j25', now.subtract(const Duration(hours: 25)));
      await failed('j49', now.subtract(const Duration(hours: 49)));
    });
  });

  tearDown(() {
    Clock.restore();
    dir.deleteSync(recursive: true);
  });

  Future<(int, String, String)> run(List<String> args) async {
    // ignore: close_sinks (stdout of the zone, never opened)
    final out = _Capture();
    // ignore: close_sinks (stderr of the zone, never opened)
    final err = _Capture();
    final code = await IOOverrides.runZoned(
      () => DartisanRunner(queueApp).execute(args),
      stdout: () => out,
      stderr: () => err,
    );
    return (code, '$out', '$err');
  }

  test(
    'queue:prune-batches: --hours defaults to 24, finished batches only',
    () async {
      expect(await run(['queue:prune-batches']), (
        0,
        '3 entries deleted.\n',
        '',
      ));
      expect(await left('job_batches', 'id'), [
        'f23',
        'u71',
        'u73',
        'x71',
        'x73',
      ]);
    },
  );

  test('queue:prune-batches --hours=48 --unfinished=72 --cancelled=72: one '
      'line each, unfinished by created_at, cancelled by created_at', () async {
    expect(
      await run([
        'queue:prune-batches',
        '--hours=48',
        '--unfinished=72',
        '--cancelled=72',
      ]),
      (
        0,
        '1 entries deleted.\n'
            '1 unfinished entries deleted.\n'
            '1 cancelled entries deleted.\n',
        '',
      ),
    );
    expect(await left('job_batches', 'id'), [
      'f23',
      'f25',
      'f47',
      'u71',
      'x71',
    ]);
  });

  test('queue:prune-batches --unfinished=0 / --cancelled=0: everything '
      'started before now; --hours=0 every finished batch', () async {
    expect(
      await run([
        'queue:prune-batches',
        '--hours=0',
        '--unfinished=0',
        '--cancelled=0',
      ]),
      (
        0,
        '6 entries deleted.\n'
            '2 unfinished entries deleted.\n'
            '0 cancelled entries deleted.\n',
        '',
      ),
    );
    expect(await left('job_batches', 'id'), isEmpty);
  });

  test(
    'the cutoff follows Clock (time travel); a row right at it is kept',
    () async {
      // 24 hours ago is now when f23 finished and j23 failed.
      Clock.travel(const Duration(hours: 1));
      expect(await run(['queue:prune-batches']), (
        0,
        '3 entries deleted.\n',
        '',
      ));
      expect(await run(['queue:prune-failed']), (
        0,
        '2 entries deleted.\n',
        '',
      ));
      Clock.travel(const Duration(seconds: 1));
      expect(await run(['queue:prune-batches']), (
        0,
        '1 entries deleted.\n',
        '',
      ));
      expect(await run(['queue:prune-failed']), (
        0,
        '1 entries deleted.\n',
        '',
      ));
    },
  );

  for (final option in ['hours', 'unfinished', 'cancelled']) {
    for (final value in [
      'abc',
      '-1',
      '1.5',
      '',
      ' ',
      '24h',
      '0x10',
      '+5',
      '876001',
      '5124095576',
      '9223372036854775807',
      '99999999999999999999',
    ]) {
      test('queue:prune-batches --$option="$value" is a usage error and '
          'deletes nothing', () async {
        final (code, out, err) = await run([
          'queue:prune-batches',
          '--$option=$value',
        ]);
        expect(code, 64);
        expect(out, isEmpty);
        expect(
          err,
          contains('--$option takes a whole number of hours from 0 to 876000'),
        );
        expect(await left('job_batches', 'id'), hasLength(8));
      });
    }
  }

  test(
    '--hours=876000 (100 years), the most taken, deletes nothing here',
    () async {
      expect(
        await run([
          'queue:prune-batches',
          '--hours=876000',
          '--unfinished=876000',
          '--cancelled=876000',
        ]),
        (
          0,
          '0 entries deleted.\n'
              '0 unfinished entries deleted.\n'
              '0 cancelled entries deleted.\n',
          '',
        ),
      );
      expect(await run(['queue:prune-failed', '--hours=876000']), (
        0,
        '0 entries deleted.\n',
        '',
      ));
      expect(await left('job_batches', 'id'), hasLength(8));
      expect(await left('failed_jobs', 'uuid'), hasLength(3));
    },
  );

  test('queue:prune-failed: --hours defaults to 24', () async {
    expect(await run(['queue:prune-failed']), (0, '2 entries deleted.\n', ''));
    expect(await left('failed_jobs', 'uuid'), ['j23']);
  });

  test('queue:prune-failed --hours=48', () async {
    expect(await run(['queue:prune-failed', '--hours=48']), (
      0,
      '1 entries deleted.\n',
      '',
    ));
    expect(await left('failed_jobs', 'uuid'), ['j23', 'j25']);
  });

  for (final value in [
    'abc',
    '0x10',
    '+5',
    '876001',
    '5124095576',
    '9223372036854775807',
  ]) {
    test('queue:prune-failed --hours=$value is a usage error and deletes '
        'nothing', () async {
      final (code, out, err) = await run([
        'queue:prune-failed',
        '--hours=$value',
      ]);
      expect(code, 64);
      expect(out, isEmpty);
      expect(
        err,
        contains('--hours takes a whole number of hours from 0 to 876000'),
      );
      expect(await left('failed_jobs', 'uuid'), hasLength(3));
    });
  }

  test('both are scheduled as Laravel writes them, '
      "schedule.command('queue:prune-batches --hours=48').daily()", () async {
    final app = queueApp(
      schedule: (schedule) {
        schedule.command('queue:prune-batches --hours=48').daily();
        schedule.command('queue:prune-failed', const ['--hours=48']).daily();
      },
    );
    await app.boot();
    try {
      final dartisan = DartisanRunner(queueApp);
      final results = await IOOverrides.runZoned(
        () => app.run(
          () => app.scheduler(commandRunner: dartisan.runNamed).run(now),
        ),
        stdout: _Capture.new,
        stderr: _Capture.new,
      );
      expect(
        [for (final r in results) (r.task.name, r.ran, r.error)],
        [
          ('queue:prune-batches --hours=48', true, null),
          ('queue:prune-failed --hours=48', true, null),
        ],
      );
    } finally {
      await app.shutdown();
    }
    expect(await left('job_batches', 'id'), [
      'f23',
      'f25',
      'f47',
      'u71',
      'u73',
      'x71',
      'x73',
    ]);
    expect(await left('failed_jobs', 'uuid'), ['j23', 'j25']);
  });
}

final class _Capture implements Stdout {
  final StringBuffer _buffer = StringBuffer();

  @override
  void write(Object? object) => _buffer.write(object);

  @override
  void writeln([Object? object = '']) => _buffer.writeln(object);

  @override
  String toString() => '$_buffer';

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}
