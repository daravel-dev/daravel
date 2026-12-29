import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_activitylog/daravel_activitylog.dart';
import 'package:test/test.dart';

void main() {
  late Directory dir;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('activitylog_connection_');
  });

  tearDown(() => dir.deleteSync(recursive: true));

  Future<void> within(
    Map<String, String> env,
    Future<void> Function(MemoryHandler logs) body,
  ) async {
    final app = Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_CONNECTION': 'sqlite',
          'DB_DATABASE': '${dir.path}/app.sqlite',
          'LOG_CHANNEL': 'null',
          ...env,
        })
        .withDatabaseConnection(
          'audit',
          (env) => ConnectionConfig(
            driver: 'sqlite',
            database: '${dir.path}/audit.sqlite',
          ),
        )
        .withActivityLog()
        .withMigrations(const [CreateActivityLogTable()])
        .create();
    await app.boot();
    try {
      await app.run(() async => body(Log.spy()));
    } finally {
      await app.shutdown();
    }
  }

  Future<bool> tableOn(String? connection) async =>
      SchemaBuilder(await App.make<DatabaseManager>().executor(connection))
          .hasTable('activity_log');

  const audit = {'ACTIVITY_LOGGER_DB_CONNECTION': 'audit'};

  test('the migration makes the table on ACTIVITY_LOGGER_DB_CONNECTION, where '
      'activities are written, and takes it back there', () async {
    await within(audit, (logs) async {
      await App.make<Migrator>().run();
      expect(await tableOn('audit'), isTrue);
      expect(await tableOn(null), isFalse);
      await activity().log('hello');
      expect(await Activity.query().count(), 1);
      // It empties the default connection only, and runs the migration again.
      await App.make<Migrator>().fresh();
      expect(await Activity.query().count(), 1);
      await Activity.query().delete();
      await App.make<Migrator>().rollback();
      expect(await tableOn('audit'), isFalse);
    });
  });

  test('a rollback on the default connection leaves a table with rows, which '
      'may be Laravel\'s', () async {
    await within(const {}, (logs) async {
      await App.make<Migrator>().run();
      await activity().log('hello');
      await App.make<Migrator>().rollback();
      expect(await Activity.query().count(), 1);

      await App.make<Migrator>().run();
      await Activity.query().delete();
      await App.make<Migrator>().rollback();
      expect(await tableOn(null), isFalse);
    });
  });

  test('a table an earlier release made on the default connection stays, and '
      'the log says what to run', () async {
    await within(const {}, (_) => App.make<Migrator>().run());
    await within(audit, (logs) async {
      expect(await App.make<Migrator>().run(), isEmpty);
      await expectLater(
        activity().log('hello'),
        throwsA(isA<QueryException>()),
      );
      final said = logs.records.map((r) => r.message).join('\n');
      expect(said, contains('connection [audit]'));
      final sql = RegExp('`(delete from migrations [^`]*)`').firstMatch(said);
      expect(sql, isNotNull, reason: said);
      expect(await tableOn(null), isTrue);

      await DB.statement(sql![1]!);
      await App.make<Migrator>().run();
      expect(await tableOn(null), isTrue);
      await activity().log('hello');
      expect(await Activity.query().count(), 1);
    });
  });
}
