import 'dart:async';

import 'package:args/command_runner.dart';
import 'package:daravel/daravel.dart';
import 'package:test/test.dart' as t;

import '../daravel_test.dart';
import 'command.dart' as command show dartisan;

/// One application per test file with migrations run once and every test
/// wrapped in a transaction that is rolled back (Laravel `RefreshDatabase`).
///
/// ```dart
/// final db = refreshDatabase(
///   () => createApp(basePath: Directory.current.path, env: testEnv()),
/// );
///
/// void main() {
///   db.test('creates a user', () async {
///     (await db.client.post('/api/users', json: {...})).assertCreated();
///     await assertDatabaseHas('users', {'email': 'ana@example.com'});
///   });
/// }
/// ```
///
/// Fakes (`Event.fake()`, `Queue.fake()`) and the [Clock] are restored after
/// every test. Those of `Mail`, `Notifications`, `Broadcast`, `Storage` and
/// `Http` go back to what they were before it: what the test or a `setUp`
/// faked is taken out, what a `setUpAll` faked for its tests stays, and so
/// with a disk that is registered with `Storage.manager.extend`. Application
/// transactions inside a test become savepoints and their after-commit
/// callbacks still fire.
final class DatabaseTestHarness {
  DatabaseTestHarness._(this._create, {this.seed = false});

  final Application Function() _create;

  /// Runs the root seeder once after migrating.
  final bool seed;

  Application? _app;

  /// The booted application (available inside tests and `setUp`).
  Application get app {
    final app = _app;
    if (app == null) {
      throw StateError(
        'The application is booted in setUpAll; use it inside tests.',
      );
    }
    return app;
  }

  /// A client for [app].
  TestClient get client => TestClient(app);

  /// Runs a `dartisan` command in [app], inside the test's transaction
  /// (see the top-level `dartisan`):
  ///
  /// ```dart
  /// (await db.dartisan(commands, ['data:purge']))
  ///     .assertExitCode(1)
  ///     .expectsErrorOutputToContain('--force');
  /// ```
  PendingCommand dartisan(
    List<Command<int> Function(Application Function() createApp)> commands,
    List<String> args,
  ) => command.dartisan(app, commands, args);

  Future<void> _setUpAll() async {
    // Known before anything can fail: tearDownAll, which runs also when this
    // fails, closes it. A boot that fails closes it on its own.
    final app = _app = _create();
    await app.boot();
    // Behind the callbacks of the application: what those set up stays.
    app.container
      ..resolving<StorageManager>((disks, _) => _putBack.add(disks.hold()))
      ..resolving<HttpClientFactory>((http, _) => _putBack.add(http.hold()));
    await app.run(() async {
      await App.make<Migrator>().run();
      if (seed) {
        await App.make<SeederRegistry>().run();
      }
    });
  }

  // ignore_for_file: invalid_use_of_internal_member (the fakes in place)
  List<void Function()> _putBack = [];

  /// Remembers which fakes and which disks are in place. Nothing is made for
  /// it: a mailer that has not been made yet has no fake, and the disks and
  /// the HTTP client of a test that is the first to use them are remembered as
  /// they are made.
  void _setUp() {
    final container = app.container;
    final mail = container.resolved<Mailer>()?.faked;
    final notifications = container.resolved<NotificationManager>()?.faked;
    final broadcasts = container.resolved<BroadcastManager>()?.faked;
    _putBack = [
      () {
        container.resolved<Mailer>()?.faked = mail;
        container.resolved<NotificationManager>()?.faked = notifications;
        container.resolved<BroadcastManager>()?.faked = broadcasts;
      },
      ?container.resolved<StorageManager>()?.hold(),
      ?container.resolved<HttpClientFactory>()?.hold(),
    ];
  }

  void _tearDown() {
    for (final putBack in _putBack) {
      putBack();
    }
  }

  Future<void> _tearDownAll() async {
    await _app?.shutdown();
    _app = null;
  }

  /// Runs [body] in the app scope inside a rolled-back transaction.
  Future<T> transaction<T>(FutureOr<T> Function() body) async {
    try {
      return await app.run(
        () => App.make<DatabaseManager>().rollbackAfter(() async => body()),
      );
    } finally {
      await app.run(() async {
        App.make<EventDispatcher>().restore();
        App.make<QueueManager>().restore();
      });
      Clock.restore();
    }
  }

  /// Declares a test whose body runs in [transaction].
  void test(
    String description,
    FutureOr<void> Function() body, {
    Object? skip,
    t.Timeout? timeout,
  }) => t.test(
    description,
    () => transaction(body),
    skip: skip,
    timeout: timeout,
  );
}

/// Registers `setUpAll`/`tearDownAll` for a shared application and returns
/// the harness. Call it at the top of `main()` (or a `group`).
DatabaseTestHarness refreshDatabase(
  Application Function() create, {
  bool seed = false,
}) {
  final harness = DatabaseTestHarness._(create, seed: seed);
  t.setUpAll(harness._setUpAll);
  t.setUp(harness._setUp);
  t.tearDown(harness._tearDown);
  t.tearDownAll(harness._tearDownAll);
  return harness;
}

/// Fresh migrations for the current app (Laravel `DatabaseMigrations`):
/// drops every table and migrates again. Call inside `app.run`.
Future<void> migrateFresh() => App.make<Migrator>().fresh();

QueryBuilder _where(
  String table,
  Map<String, Object?> data,
  String? connection,
) {
  final query = DB.table(table, connection: connection);
  for (final entry in data.entries) {
    if (entry.value == null) {
      query.whereNull(entry.key);
    } else {
      query.where(entry.key, entry.value);
    }
  }
  return query;
}

/// A row matching [data] exists in [table].
Future<void> assertDatabaseHas(
  String table,
  Map<String, Object?> data, {
  String? connection,
}) async {
  if (!await _where(table, data, connection).exists()) {
    final sample = await DB.table(table, connection: connection).limit(5).get();
    t.fail('No row in [$table] matches $data. First rows: $sample');
  }
}

/// No row matching [data] exists in [table].
Future<void> assertDatabaseMissing(
  String table,
  Map<String, Object?> data, {
  String? connection,
}) async {
  if (await _where(table, data, connection).exists()) {
    t.fail('Found a row in [$table] matching $data.');
  }
}

/// [table] has exactly [count] rows.
Future<void> assertDatabaseCount(
  String table,
  int count, {
  String? connection,
}) async {
  final actual = await DB.table(table, connection: connection).count();
  if (actual != count) {
    t.fail('Expected $count rows in [$table] but found $actual.');
  }
}

/// [table] is empty.
Future<void> assertDatabaseEmpty(String table, {String? connection}) =>
    assertDatabaseCount(table, 0, connection: connection);

/// [modelOrTable] (a model, or a table name with [data] to match) is soft
/// deleted.
Future<void> assertSoftDeleted(
  Object modelOrTable, [
  Map<String, Object?> data = const {},
  String column = 'deleted_at',
]) async {
  final (table, where) = _target(modelOrTable, data);
  final query = _where(table, where, null).whereNotNull(column);
  if (!await query.exists()) {
    t.fail('Expected a soft deleted row in [$table] matching $where.');
  }
}

/// [modelOrTable] (a model, or a table name with [data] to match) is not
/// soft deleted.
Future<void> assertNotSoftDeleted(
  Object modelOrTable, [
  Map<String, Object?> data = const {},
  String column = 'deleted_at',
]) async {
  final (table, where) = _target(modelOrTable, data);
  if (!await _where(table, where, null).whereNull(column).exists()) {
    t.fail('Expected a non-deleted row in [$table] matching $where.');
  }
}

/// The row of [model] exists.
Future<void> assertModelExists(Model model) async {
  final (table, where) = _target(model, const {});
  await assertDatabaseHas(table, where);
}

/// The row of [model] does not exist (hard deleted).
Future<void> assertModelMissing(Model model) async {
  final (table, where) = _target(model, const {});
  await assertDatabaseMissing(table, where);
}

(String, Map<String, Object?>) _target(
  Object modelOrTable,
  Map<String, Object?> data,
) {
  if (modelOrTable is Model) {
    return (
      modelOrTable.table,
      // The row the model was read or last saved as, which its own
      // writes and deletes go by.
      {modelOrTable.modelDefinition.primaryKey: modelOrTable.keyForSaveQuery},
    );
  }
  return (modelOrTable as String, data);
}
