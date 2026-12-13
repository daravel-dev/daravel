import 'dart:io';

import 'package:daravel/daravel.dart';

/// The `createApp` of a project's `bootstrap/app.dart`, as `dartisan new`
/// writes it, which [bootTestApp] takes as it is.
typedef TestAppFactory = Application Function({
  String? basePath,
  Map<String, String>? env,
});

/// The environment of a test application, with [overrides] applied last,
/// as Laravel's `phpunit.xml` sets it:
///
/// - `APP_ENV=testing`
/// - `DB_CONNECTION=sqlite` and `DB_DATABASE=:memory:`, a fresh in-memory
///   database per application
/// - `DB_URL=` (empty, so ignored): a `DB_URL` in `.env` does not reach
///   the tests
/// - `SESSION_DRIVER=array`: sessions in memory (`daravel_session`), so a
///   test of a web route needs no `sessions` table; give
///   `{'SESSION_DRIVER': 'database'}` to test the table itself
///
/// The database overrides select a connection as in `.env`: `{'DB_DATABASE':
/// 'database/testing.sqlite'}` is a SQLite file, and `{'DB_CONNECTION':
/// 'pgsql', 'DB_HOST': ..., 'DB_DATABASE': 'app_test'}` that server.
/// Without a `DB_DATABASE` override such a server connection keeps the
/// database name `:memory:`, and opening it throws a `ConfigException`
/// before any connection is made, instead of reaching the server `.env`
/// names. A `DB_URL` given here applies to every built-in connection, as
/// in `.env`; `{'DB_URL': 'sqlite::memory:'}` keeps them all on SQLite in
/// memory, as `testEnv` did before 1.29.
///
/// ```dart
/// final app = createApp(env: testEnv({'APP_NAME': 'Starter'}));
/// ```
Map<String, String> testEnv([
  Map<String, String> overrides = const <String, String>{},
]) => <String, String>{
  'APP_ENV': 'testing',
  'DB_CONNECTION': 'sqlite',
  'DB_DATABASE': ':memory:',
  'DB_URL': '',
  'SESSION_DRIVER': 'array',
  ...overrides,
};

/// Creates the application [create] makes, with [testEnv] plus [env] and
/// [basePath] (the current directory unless given: `dart test` runs from
/// the package root), and boots it.
///
/// Shutting it down is the test's own step, so it reads where the test
/// starts it:
///
/// ```dart
/// setUp(() async {
///   app = await bootTestApp(createApp, env: {'APP_NAME': 'Starter'});
///   client = TestClient(app);
/// });
/// tearDown(() => app.shutdown());
/// ```
///
/// For a database that is migrated once per file and rolled back after
/// each test, use `refreshDatabase(() => createApp(basePath:
/// Directory.current.path, env: testEnv()))` instead.
Future<Application> bootTestApp(
  TestAppFactory create, {
  Map<String, String> env = const <String, String>{},
  String? basePath,
}) async {
  final app = create(
    basePath: basePath ?? Directory.current.path,
    env: testEnv(env),
  );
  await app.boot();
  return app;
}
