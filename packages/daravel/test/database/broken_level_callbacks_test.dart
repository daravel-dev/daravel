import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

final class Only extends Job {
  const Only(this.id);
  final String id;
  @override
  String get jobName => 'only';
  @override
  String? get uniqueId => id;
  @override
  Map<String, Object?> toJson() => {'id': id};
  @override
  Future<void> handle(JobContext ctx) async {}
}

final class Plain extends Job {
  const Plain();
  @override
  String get jobName => 'plain';
  @override
  Map<String, Object?> toJson() => const {};
  @override
  Future<void> handle(JobContext ctx) async {}
}

final class _Log extends ServiceProvider {
  _Log(this.log);
  final MemoryHandler log;
  @override
  void register(Container container) =>
      container.instance<Logger>(Logger(handlers: [log]));
}

typedef _Queries = List<(DatabaseManager, String?)>;

/// SQLite ends the whole transaction by itself at some errors. The savepoint
/// it was in cannot roll back then, and the level around it is closed while
/// its body goes on and still holds the only connection. A callback that
/// needs that connection waits for the end of the body, and must not make the
/// body wait for it.
void main() {
  late Application app;
  late Directory dir;
  late MemoryHandler log;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('broken_level_');
    log = MemoryHandler();
    app = Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': p.join(dir.path, 'main.sqlite'),
          'QUEUE_CONNECTION': 'database',
        })
        .withDatabaseConnection(
          'legacy',
          (_) => ConnectionConfig(
            driver: 'sqlite',
            database: p.join(dir.path, 'legacy.sqlite'),
          ),
        )
        .withMigrations(const [CreateJobsTable(), CreateCacheTable()])
        .withProviders([_Log(log)])
        .withJobs([
          JobDefinition('only', (j) => Only(j['id']! as String)),
          JobDefinition('plain', (_) => const Plain()),
        ])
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

  Future<void> note(String body) => DB.table('notes').insert({'body': body});
  Future<List<Object?>> notes() async => [
    for (final row in await DB.table('notes').get()) row['body'],
  ];
  Future<int> queued() =>
      app.container.make<QueueManager>().connection('database').size('default');
  Iterable<String> errors() => [
    for (final record in log.records)
      if (record.level == LogLevel.error) '${record.message} ${record.error}',
  ];

  // Shorter than the five seconds a query waits for the connection.
  const limit = Timeout(Duration(seconds: 4));

  /// Fills the database up to its last page.
  Future<void> full() async {
    final pages =
        (await DB.select('PRAGMA page_count')).single.values.single! as int;
    await DB.statement('PRAGMA max_page_count = $pages');
    for (var i = 0; i < 64; i++) {
      await note('x' * 4096);
    }
  }

  for (final (how, breaks) in <(String, Future<void> Function())>[
    ('RAISE(ROLLBACK)', () => note('gone')),
    ('SQLITE_FULL', full),
  ]) {
    test('$how in a savepoint: its rollback callback can open a '
        'transaction', () async {
      await app.run(() async {
        final seen = <String>[];
        await expectLater(
          DB.transaction(() async {
            await note('outer');
            DB.afterRollback(() => seen.add('outer'));
            await DB.transaction(() async {
              DB.afterRollback(
                () => DB.transaction(() async {
                  expect(await notes(), isEmpty);
                  await DB.table('notes').delete();
                  seen.add('savepoint');
                }),
              );
              await breaks();
            });
          }),
          throwsA(isA<QueryException>()),
        );
        expect(seen, ['savepoint', 'outer'], reason: 'before it returned');
        expect(errors(), isEmpty);
        expect(await notes(), isEmpty);
      });
    }, timeout: limit);
  }

  test('a body that catches the error goes on, and the callback runs when it '
      'has ended', () async {
    await app.run(() async {
      final seen = <String>[];
      await expectLater(
        DB.transaction(() async {
          await expectLater(
            DB.transaction(() async {
              DB.afterRollback(
                () => DB.transaction(() async => seen.add('callback')),
              );
              await note('gone');
            }),
            throwsA(isA<QueryException>()),
          );
          seen.add('body');
        }),
        throwsStateError,
      );
      expect(seen, ['body', 'callback']);
    });
  }, timeout: limit);

  test('a savepoint that never ends leaves its callback to the transaction '
      'around it', () async {
    await app.run(() async {
      final seen = <String>[];
      final broken = Completer<void>();
      await expectLater(
        DB.transaction(() async {
          DB.transaction(() async {
            await expectLater(
              DB.transaction(() async {
                DB.afterRollback(
                  () => DB.transaction(() async => seen.add('callback')),
                );
                await note('gone');
              }),
              throwsA(isA<QueryException>()),
            );
            broken.complete();
            await Completer<void>().future;
          }).ignore();
          await broken.future;
          seen.add('body');
        }),
        throwsStateError,
      );
      expect(seen, ['body', 'callback']);
    });
  }, timeout: limit);

  test('the unique lock on the database is given back, at once', () async {
    await app.run(() async {
      await expectLater(
        DB.transaction(
          () => DB.transaction(() async {
            await Queue.dispatch(const Only('a'));
            await note('gone');
          }),
        ),
        throwsA(isA<QueryException>()),
      );
      await Queue.dispatch(const Only('a'));
      expect(await queued(), 1);
    });
  }, timeout: limit);

  test('what a transaction on another connection leaves for after its commit '
      'runs when the broken one around it has ended', () async {
    await app.run(() async {
      final seen = <String>[];
      await expectLater(
        DB.transaction(() async {
          await expectLater(
            DB.transaction(() => note('gone')),
            throwsA(isA<QueryException>()),
          );
          await DB.transaction(() async {
            await DB.afterCommit(
              () => DB.transaction(() async {
                await note('after');
                seen.add('callback');
              }),
            );
            await Queue.dispatch(const Plain());
          }, connection: 'legacy');
          seen.add('body');
        }),
        throwsStateError,
      );
      expect(seen, ['body', 'callback']);
      expect(await notes(), ['after']);
      expect(await queued(), 1, reason: 'the one on legacy committed');
      expect(errors(), isEmpty);
    });
  }, timeout: limit);

  test('one that fails then is logged as what it is, and the others '
      'run', () async {
    await app.run(() async {
      final seen = <String>[];
      await expectLater(
        DB.transaction(() async {
          await expectLater(
            DB.transaction(() => note('gone')),
            throwsA(isA<QueryException>()),
          );
          await DB.transaction(() async {
            await DB.afterCommit(() => throw StateError('mine'));
            await DB.afterCommit(() => seen.add('next'));
          }, connection: 'legacy');
        }),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('can no longer be used'),
          ),
        ),
      );
      expect(seen, ['next']);
      expect(errors(), [
        allOf(contains('An after-commit callback failed'), contains('mine')),
      ]);
    });
  }, timeout: limit);

  test('work that says where its queries go waits only for a broken '
      'transaction there', () async {
    await app.run(() async {
      final seen = <String>[];
      final db = DB.manager;
      final namesake = DatabaseManager(db.config);
      addTearDown(namesake.closeAll);
      await expectLater(
        DB.transaction(() async {
          await expectLater(
            DB.transaction(() => note('gone')),
            throwsA(isA<QueryException>()),
          );
          for (final (where, queries) in <(String, _Queries)>[
            ('here', [(db, null)]),
            ('here, by its name', [(db, db.config.defaultConnection)]),
            ('also here', [(db, 'legacy'), (db, null)]),
            ('on legacy', [(db, 'legacy')]),
            ('of another manager', [(namesake, null)]),
            ('nowhere', []),
          ]) {
            await DatabaseManager.afterwards(
              () => seen.add(where),
              queries: queries,
            );
          }
          seen.add('body');
        }),
        throwsStateError,
      );
      expect(seen, [
        'on legacy',
        'of another manager',
        'nowhere',
        'body',
        'here',
        'here, by its name',
        'also here',
      ]);
    });
  }, timeout: limit);

  test('it waits for a broken one around a broken one on another '
      'connection', () async {
    await app.run(() async {
      final seen = <String>[];
      await expectLater(
        DB.transaction(() async {
          await expectLater(
            DB.transaction(() => note('gone')),
            throwsA(isA<QueryException>()),
          );
          await expectLater(
            DB.transaction(() async {
              await expectLater(
                DB.transaction(() async {
                  await DB.manager.unprepared('ROLLBACK', 'legacy');
                  throw const FormatException('the savepoint');
                }, connection: 'legacy'),
                throwsFormatException,
              );
              await DatabaseManager.afterwards(() async {
                await note('after');
                seen.add('callback');
              }, queries: [(DB.manager, null)]);
              seen.add('body on legacy');
            }, connection: 'legacy'),
            throwsStateError,
          );
          seen.add('body');
        }),
        throwsStateError,
      );
      expect(seen, ['body on legacy', 'body', 'callback']);
      expect(await notes(), ['after']);
      expect(errors(), isEmpty);
    });
  }, timeout: limit);
}
