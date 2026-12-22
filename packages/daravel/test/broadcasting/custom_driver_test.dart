import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// A driver under a name of the application's own (`withDatabaseDriver`):
/// what needs the dialect asks the connection, not the driver's name.
void main() {
  late Directory dir;
  late Application app;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('daravel_driver');
    final file = '${dir.path}/app.sqlite';
    app = Application.configure(basePath: dir.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': file})
        .withConfig<DatabaseConfig>(
          (env) =>
              DatabaseConfig.fromEnv(env, basePath: dir.path).withConnections({
                'own': ConnectionConfig(
                  driver: 'custom_sqlite',
                  database: file,
                ),
              }),
        )
        .withDatabaseDriver('custom_sqlite', SqliteDriver.fromConfig)
        .withMigrations(const [CreateBroadcastingTables()])
        .withLogLevel(LogLevel.emergency)
        .create();
    await app.boot();
    await app.run(() => App.make<Migrator>().run());
  });
  tearDown(() async {
    await app.shutdown();
    dir.deleteSync(recursive: true);
  });

  test(
    'a presence channel with a limit takes members',
    () => app.run(() async {
      final state = DatabaseChannelState(
        App.make<DatabaseManager>(),
        server: 'a',
        connection: 'own',
      );
      Future<Object?> join(String id) => state.call('join', {
        'channel': 'presence-room',
        'socket': 's$id',
        'user_id': id,
        'user_info': null,
        'max_members': 1,
      });
      expect((await join('1'))! as Map, containsPair('added', true));
      expect((await join('2'))! as Map, containsPair('full', true));
    }),
  );
}
