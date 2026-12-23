import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final class Once extends Job {
  const Once();
  @override
  String get jobName => 'once';
  @override
  String get uniqueId => '1';
  @override
  Map<String, Object?> toJson() => const {};
  @override
  Future<void> handle(JobContext ctx) async {}
}

/// A dispatch in a transaction on `b`, inside one on `a`, whose unique lock is
/// a row on `a`.
void main() {
  late Directory dir;
  late Application app;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('nested_dispatch_');
    addTearDown(() => dir.delete(recursive: true));
    app = Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': '${dir.path}/a.sqlite',
          'CACHE_STORE': 'database',
          'QUEUE_CONNECTION': 'database',
          'QUEUE_AFTER_COMMIT': 'true',
          'LOG_LEVEL': 'emergency',
        })
        .withDatabaseConnection(
          'b',
          (_) => ConnectionConfig(
            driver: 'sqlite',
            database: '${dir.path}/b.sqlite',
          ),
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
  });

  /// Dispatches in b inside a, with the table of the locks gone.
  Future<void> run(void Function(PendingDispatch dispatch) act) =>
      DB.transaction(() async {
        await DB.statement('INSERT INTO marks VALUES (1)');
        await DB.transaction(connection: 'b', () async {
          await DB.manager.statement('INSERT INTO marks VALUES (1)', null, 'b');
          act(Queue.dispatch(const Once()));
        });
      });

  Future<List<int>> marks() async => [
    await DB.table('marks').count(),
    await DB.table('marks', connection: 'b').count(),
  ];

  setUp(
    () => app.run(() async {
      for (final name in [null, 'b']) {
        await DB.manager.statement(
          'CREATE TABLE marks (id integer)',
          null,
          name,
        );
      }
    }),
  );

  test(
    'that is ignored leaves both transactions, without the job',
    () => app.run(() async {
      await run((dispatch) => dispatch.ignore());
      expect(await marks(), [1, 1]);
    }),
  );

  test(
    'that nobody awaits fails both',
    () => app.run(() async {
      await expectLater(
        run((dispatch) => unawaited(dispatch)),
        throwsA(isA<QueryException>()),
      );
      expect(await marks(), [0, 0]);
    }),
  );
}
