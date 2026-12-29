import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../daravel/test/support/temp_directory.dart';

/// A request whose session runs in a transaction, such as one that a
/// middleware opens around the whole route, does not sweep: PostgreSQL refuses
/// every later statement of a transaction in which one has failed, so to go on
/// after a failed sweep would not help there, and the session and what the
/// route wrote would be gone. SQLite, and PostgreSQL with `DARAVEL_TEST_PG`.
void main() {
  final pg = Platform.environment['DARAVEL_TEST_PG'];

  for (final (name, env) in [
    ('SQLite', const <String, String>{}),
    if (pg != null && pg.isNotEmpty)
      ('PostgreSQL', {'DB_CONNECTION': 'pgsql', 'DB_URL': pg}),
  ]) {
    test(
      'a request in a transaction leaves the sweep to another: $name',
      () async {
        final base = Directory.systemTemp.createTempSync('daravel_sweep_tx');
        addTearDown(() => deleteTempDirectory(base));
        final app = Application.configure(basePath: base.path)
            .withEnv({
              'APP_ENV': 'testing',
              'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
              'DB_CONNECTION': 'sqlite',
              'DB_DATABASE': p.join(base.path, 'db.sqlite'),
              'SESSION_DRIVER': 'failing',
              ...env,
            })
            .withLogLevel(LogLevel.emergency)
            .withSession()
            .withMigrations(const [CreateSessionsTable()])
            .withRouting(
              webMiddleware: const [],
              web: (router) {
                for (final (path, middleware) in [
                  ('/in', const <Object>[_InTransaction(), _sweeps]),
                  ('/out', const <Object>[_sweeps]),
                ]) {
                  router.group(
                    (r) => r.post(path, (request) {
                      request.session.put('order', 7);
                      return 'saved';
                    }),
                    middleware: middleware,
                  );
                }
              },
            )
            .create();
        await app.boot();
        addTearDown(app.shutdown);
        final handler = _FailingSweep();
        app.container.make<SessionManager>().extend('failing', (_) => handler);
        await app.run(() async {
          await App.make<Migrator>().run();
          await DB.table('sessions').delete();
        });
        addTearDown(() => app.run(() => DB.table('sessions').delete()));

        final inside = await TestClient(app).post('/in');
        expect(inside.status, 200);
        expect(handler.sweeps, 0);
        expect(await app.run(() => DB.table('sessions').count()), 1);

        final outside = await TestClient(app).post('/out');
        expect(outside.status, 200);
        expect(handler.sweeps, 1);
        expect(await app.run(() => DB.table('sessions').count()), 2);
      },
      tags: name == 'PostgreSQL' ? 'integration' : null,
    );
  }
}

const _sweeps = StartSessionMiddleware(lottery: _AlwaysWin());

final class _InTransaction implements Middleware {
  const _InTransaction();

  @override
  Future<Response> handle(Request request, Next next) =>
      DB.transaction(() => next(request));
}

/// The table, with a sweep that the database refuses.
final class _FailingSweep implements SessionHandler {
  final _table = DatabaseSessionHandler(lifetime: const Duration(hours: 1));
  int sweeps = 0;

  @override
  Future<String?> read(String id) => _table.read(id);

  @override
  Future<void> write(String id, String payload, {Request? request}) =>
      _table.write(id, payload, request: request);

  @override
  Future<void> destroy(String id) => _table.destroy(id);

  @override
  Future<void> gc(Duration lifetime) async {
    sweeps++;
    await DB.table('no_such_table').delete();
  }
}

final class _AlwaysWin implements Random {
  const _AlwaysWin();

  @override
  int nextInt(int max) => 0;

  @override
  bool nextBool() => true;

  @override
  double nextDouble() => 0;
}
