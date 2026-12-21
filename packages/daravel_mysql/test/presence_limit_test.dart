@Tags(['integration'])
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

/// #152 on MySQL and MariaDB: presence joins at once never pass
/// `max_members` in the database's channel state. Runs only with
/// `DARAVEL_TEST_MYSQL`.
void main() {
  final url = Platform.environment['DARAVEL_TEST_MYSQL'];

  test('joins at once never pass the limit', () async {
    final uri = Uri.parse(url!);
    final user = uri.userInfo.split(':');
    final base = Directory.systemTemp.createTempSync('daravel_presence');
    addTearDown(() => base.deleteSync(recursive: true));
    final app = Application.configure(basePath: base.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_CONNECTION': 'mysql',
          'DB_HOST': uri.host,
          'DB_PORT': '${uri.port}',
          'DB_DATABASE': uri.path.replaceFirst('/', ''),
          'DB_USERNAME': user.first,
          'DB_PASSWORD': user[1],
        })
        .withLogLevel(LogLevel.critical)
        .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    await app.run(() async {
      final db = App.make<DatabaseManager>();
      final schema = SchemaBuilder(await db.executor());
      await const CreateBroadcastingTables().down(schema);
      await const CreateBroadcastingTables().up(schema);
      addTearDown(
        () => app.run(() => const CreateBroadcastingTables().down(schema)),
      );
      final state = DatabaseChannelState(db, server: 'a');
      final results = await Future.wait([
        for (var i = 0; i < 40; i++)
          state.call('join', {
            'channel': 'presence-room',
            'socket': 's$i',
            'user_id': '$i',
            'user_info': {'name': 'u$i'},
            'max_members': 4,
          }),
      ]);
      expect(results.where((r) => (r! as Map)['full'] == true), hasLength(36));
      final channel =
          (await state.call('channel', {'channel': 'presence-room'}))! as Map;
      expect(channel['user_count'], 4);
    });
  }, skip: url == null || url.isEmpty ? 'needs DARAVEL_TEST_MYSQL' : false);
}
