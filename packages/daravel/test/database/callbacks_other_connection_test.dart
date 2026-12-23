import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

final class Send extends Job {
  const Send(this.id, {this.unique = false});
  final String id;
  final bool unique;
  @override
  String get jobName => 'send';
  @override
  String? get uniqueId => unique ? id : null;
  @override
  Map<String, Object?> toJson() => {'id': id, 'unique': unique};
  @override
  Future<void> handle(JobContext ctx) async {}
}

final class Sent {
  const Sent();
}

/// What waits for a transaction waits for the innermost one, on whatever
/// connection it is, as Laravel's `DatabaseTransactionsManager`: it keeps the
/// open transactions of every connection and gives a callback to the last.
void main() {
  late Application app;
  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('other_connection_');
    app = Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': p.join(dir.path, 'main.sqlite'),
          'QUEUE_CONNECTION': 'memory',
          'CACHE_STORE': 'memory',
        })
        .withDatabaseConnection(
          'legacy',
          (_) => ConnectionConfig(
            driver: 'sqlite',
            database: p.join(dir.path, 'legacy.sqlite'),
          ),
        )
        .withJobs([
          JobDefinition(
            'send',
            (j) => Send(j['id']! as String, unique: j['unique']! as bool),
          ),
        ])
        .create();
    await app.boot();
  });

  tearDown(() async {
    await app.shutdown();
    try {
      await dir.delete(recursive: true);
    } on FileSystemException {
      // Windows may still hold a file.
    }
  });

  Future<int> queued() =>
      app.container.make<QueueManager>().connection('memory').size('default');
  final boom = StateError('boom');

  test('DB.afterCommit waits for the commit, a rollback drops it', () async {
    await app.run(() async {
      final ran = <String>[];
      await DB.transaction(() async {
        await DB.afterCommit(() => ran.add('committed'));
        expect(ran, isEmpty);
      }, connection: 'legacy');
      expect(ran, ['committed']);
      await expectLater(
        DB.transaction(() async {
          await DB.afterCommit(() => ran.add('never'));
          throw boom;
        }, connection: 'legacy'),
        throwsA(same(boom)),
      );
      expect(ran, ['committed']);
    });
  });

  test('DB.afterRollback runs at a rollback only', () async {
    await app.run(() async {
      var undone = 0;
      await DB.transaction(
        () async => DB.afterRollback(() => undone++),
        connection: 'legacy',
      );
      expect(undone, 0);
      await expectLater(
        DB.transaction(() async {
          DB.afterRollback(() => undone++);
          throw boom;
        }, connection: 'legacy'),
        throwsA(same(boom)),
      );
      expect(undone, 1);
    });
  });

  test('inside another connection it is the innermost that counts', () async {
    await app.run(() async {
      final ran = <String>[];
      await DB.transaction(() async {
        await DB.afterCommit(() => ran.add('main'));
        await DB.transaction(() async {
          await DB.afterCommit(() => ran.add('legacy'));
          expect(ran, isEmpty);
        }, connection: 'legacy');
        expect(ran, ['legacy']);
      });
      expect(ran, ['legacy', 'main']);
    });
  });

  test('events and broadcasts wait for the commit', () async {
    await app.run(() async {
      var heard = 0;
      Event.listen<Sent>((_) => heard++);
      final sent = Broadcast.fake();
      await DB.transaction(() async {
        await Event.dispatchAfterCommit(const Sent());
        await Broadcast.send('sent', ['orders'], const {});
        expect((heard, sent.broadcasts.length), (0, 0));
      }, connection: 'legacy');
      expect((heard, sent.broadcasts.length), (1, 1));
    });
  });

  test('a job waits for the commit, awaited or not', () async {
    await app.run(() async {
      await DB.transaction(() async {
        await Queue.dispatch(const Send('a'));
        unawaited(Queue.dispatch(const Send('b')));
        expect(await queued(), 0);
      }, connection: 'legacy');
      expect(await queued(), 2);
      await expectLater(
        DB.transaction(() async {
          await Queue.dispatch(const Send('c'));
          throw boom;
        }, connection: 'legacy'),
        throwsA(same(boom)),
      );
      expect(await queued(), 2);
    });
  });

  test('beforeCommit still pushes at once', () async {
    await app.run(() async {
      await DB.transaction(() async {
        await Queue.dispatch(const Send('a')).beforeCommit();
        expect(await queued(), 1);
      }, connection: 'legacy');
    });
  });

  test('a rollback gives the lock of a unique job back', () async {
    await app.run(() async {
      await expectLater(
        DB.transaction(() async {
          await Queue.dispatch(const Send('u', unique: true));
          throw boom;
        }, connection: 'legacy'),
        throwsA(same(boom)),
      );
      expect(await queued(), 0);
      await Queue.dispatch(const Send('u', unique: true));
      expect(await queued(), 1);
    });
  });
}
