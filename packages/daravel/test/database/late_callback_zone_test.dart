import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

final class Plain extends Job {
  const Plain();
  @override
  String get jobName => 'plain';
  @override
  Map<String, Object?> toJson() => const {};
  @override
  Future<void> handle(JobContext ctx) async {}
}

/// Work that a transaction on `legacy` leaves for after its end leaves the
/// transactions around it that are over, and nothing else: what the
/// application opened between them (a container scope, a zone of its own)
/// stays around it.
void main() {
  late Application app;
  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('late_callback_zone_');
    ConnectionConfig sqlite(String name) => ConnectionConfig(
      driver: 'sqlite',
      database: p.join(dir.path, '$name.sqlite'),
    );
    app = Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': p.join(dir.path, 'main.sqlite'),
          'QUEUE_CONNECTION': 'database',
        })
        .withDatabaseConnection('legacy', (_) => sqlite('legacy'))
        .withDatabaseConnection('middle', (_) => sqlite('middle'))
        .withMigrations(const [CreateJobsTable(), CreateCacheTable()])
        .withJobs([JobDefinition('plain', (_) => const Plain())])
        .create();
    await app.boot();
    await app.run(() async {
      await App.make<Migrator>().fresh();
      await DB.statement('create table notes (body text)');
      await DB.statement(
        'create trigger gone before insert on notes '
        "when new.body = 'gone' "
        "begin select raise(rollback, 'taken back'); end",
      );
    });
  });

  tearDown(() async {
    await app.shutdown();
    try {
      await dir.delete(recursive: true);
    } on FileSystemException {
      // Windows may still hold a file.
    }
  });

  Future<void> pause() =>
      Future<void>.delayed(const Duration(milliseconds: 300));

  /// Runs [inside] in a transaction on [connection] that times out meanwhile,
  /// and waits for [inside].
  Future<void> outlived(
    Future<void> Function() inside, {
    String? connection,
  }) async {
    final done = Completer<void>();
    await expectLater(
      DB.transaction(
        () async {
          try {
            await inside();
          } finally {
            done.complete();
          }
        },
        connection: connection,
        timeout: const Duration(milliseconds: 100),
      ),
      throwsA(isA<TransactionTimeoutException>()),
    );
    await done.future;
  }

  const key = #lateCallbackZoneTest;

  test('the container scope and the zone between the two stay', () async {
    await app.run(() async {
      final seen = <String>[];
      void see(String what) => seen.add(
        '$what: ${Container.current.currentScope?.name} ${Zone.current[key]}',
      );
      for (final fails in [false, true]) {
        await outlived(
          () => runZoned(
            () => Container.current.runScoped('import', (_) async {
              Context.add('import', 7);
              try {
                await DB.transaction(() async {
                  await DB.afterCommit(() => see('commit'));
                  DB.afterRollback(() => see('rollback'));
                  await Queue.dispatch(const Plain());
                  await pause();
                  if (fails) {
                    throw const FormatException('no');
                  }
                }, connection: 'legacy');
              } on FormatException {
                // As asked.
              }
            }),
            zoneValues: {key: 'mine'},
          ),
        );
      }
      expect(seen, ['commit: import mine', 'rollback: import mine']);
      final job = await DB.table('jobs').first();
      expect(job!['payload'], contains('"import":7'));
    });
  });

  test('so they do when the callback waits for the end of a broken '
      'transaction', () async {
    await app.run(() async {
      Object? seen;
      await expectLater(
        DB.transaction(() async {
          await expectLater(
            DB.transaction(() => DB.table('notes').insert({'body': 'gone'})),
            throwsA(isA<QueryException>()),
          );
          await runZoned(
            () => DB.transaction(
              () => DB.afterCommit(() async {
                await DB.table('notes').insert({'body': 'after'});
                seen = Zone.current[key];
              }),
              connection: 'legacy',
            ),
            zoneValues: {key: 'mine'},
          );
        }),
        throwsStateError,
      );
      expect(seen, 'mine');
      expect(await DB.table('notes').count(), 1);
    });
  });

  test('a scope that has ended by then is opened again, with its '
      'context', () async {
    await app.run(() async {
      await expectLater(
        DB.transaction(() async {
          await expectLater(
            DB.transaction(() => DB.table('notes').insert({'body': 'gone'})),
            throwsA(isA<QueryException>()),
          );
          await Container.current.runScoped('import', (_) async {
            Context.add('import', 7);
            await DB.transaction(
              () => Queue.dispatch(const Plain()),
              connection: 'legacy',
            );
          });
        }),
        throwsStateError,
      );
      final job = await DB.table('jobs').first();
      expect(job?['payload'], contains('"import":7'));
    });
  });

  test('it is in no transaction when none is around that one', () async {
    await app.run(() async {
      Object? depth;
      await outlived(
        () => DB.transaction(() async {
          await DB.afterCommit(() => depth = DB.manager.transactionDepth);
          await pause();
        }, connection: 'legacy'),
      );
      expect(depth, 0);
    });
  });

  test('it belongs to the transaction around the one that is over', () async {
    await app.run(() async {
      final seen = <Object?>[];
      await expectLater(
        DB.transaction(() async {
          await outlived(
            () => DB.transaction(() async {
              await DB.afterCommit(() async {
                seen.addAll([
                  DB.manager.inTransactionOn(),
                  DB.manager.inTransactionOn('middle'),
                  DB.transactionLevel(),
                  DB.manager.transactionLevel(connection: 'middle'),
                  DB.manager.transactionDepth,
                ]);
                await DB.table('notes').insert({'body': 'plain'});
                await DB.transaction(
                  () => DB.table('notes').insert({'body': 'savepoint'}),
                );
                DB.afterRollback(() => seen.add('rolled back'));
              });
              await pause();
            }, connection: 'legacy'),
            connection: 'middle',
          );
          expect(await DB.table('notes').count(), 2);
          throw const FormatException('no');
        }),
        throwsFormatException,
      );
      expect(seen, [true, false, 1, 0, 1, 'rolled back']);
      expect(await DB.table('notes').count(), 0);
    });
  }, timeout: const Timeout(Duration(seconds: 8)));
}
