import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// A debounced job: 30 seconds, and at most 60 for a burst.
final class Settle extends Job {
  const Settle();
  @override
  String get jobName => 'settle';
  @override
  Duration get debounceFor => const Duration(seconds: 30);
  @override
  Duration get debounceMaxWait => const Duration(seconds: 60);
  @override
  String get debounceId => 'one';
  @override
  Map<String, Object?> toJson() => const {};
  @override
  Future<void> handle(JobContext ctx) async {}
}

/// The rollback of a transaction takes a debounced job away that was the
/// first of its burst: whoever joined the burst meanwhile stays in one. For
/// every store of the locks; [boot] gives an application with the `database`
/// queue, its tables, and [Settle] registered. `daravel_mysql` and
/// `daravel_redis` run these too.
void debounceUndoTests(Future<Application> Function() boot) {
  late Application app;

  setUp(() async {
    Clock.fake(DateTime.utc(2026, 12, 22, 8));
    app = await boot();
  });
  tearDown(() async {
    Clock.restore();
    await app.shutdown();
  });

  void travel(int seconds) => Clock.travel(Duration(seconds: seconds));

  /// Dispatches, and answers how long the job waits.
  Future<int> dispatched() async {
    await Queue.dispatch(const Settle());
    final newest = await DB.table('jobs').orderByDesc('id').first();
    final due = newest!['available_at']! as num;
    return due.toInt() - Clock.now().millisecondsSinceEpoch ~/ 1000;
  }

  /// A dispatch at 0 s in a transaction that rolls back at 20 s, and [during]
  /// at 10 s.
  Future<void> rolledBack(Future<void> Function() during) async {
    final pushed = Completer<void>();
    final end = Completer<void>();
    final transaction = expectLater(
      DB.transaction(() async {
        await Queue.dispatch(const Settle()).beforeCommit();
        pushed.complete();
        await end.future;
        throw const FormatException('rolled back');
      }),
      throwsFormatException,
    );
    await pushed.future;
    travel(10);
    // It may have to wait for the transaction: the row, or the lock store.
    final joined = during();
    await Future<void>.delayed(const Duration(milliseconds: 200));
    travel(10);
    end.complete();
    await transaction;
    await joined;
  }

  test('one that joined the burst: debounceMaxWait counts on', () async {
    await app.run(() async {
      await rolledBack(() async => Queue.dispatch(const Settle()));
      travel(15);
      expect(await dispatched(), 30);
      // 61 s after the rollback, for which the one that joined had to wait
      // where the lock store is part of the transaction.
      travel(46);
      expect(await dispatched(), 0, reason: 'the burst has lasted too long');
    });
  }, timeout: const Timeout(Duration(seconds: 20)));

  test('nobody joined: the next one begins a burst', () async {
    await app.run(() async {
      await rolledBack(() async {});
      travel(41);
      expect(await dispatched(), 30);
      travel(59);
      expect(await dispatched(), 30);
      travel(2);
      expect(await dispatched(), 0);
    });
  }, timeout: const Timeout(Duration(seconds: 20)));
}
