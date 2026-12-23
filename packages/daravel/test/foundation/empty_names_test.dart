import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// `KEY=` in `.env`, the line kept and its value taken out, is the same as
/// no line.
void main() {
  late Directory dir;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('empty_names_');
  });

  tearDown(() => dir.deleteSync(recursive: true));

  test(
    'QUEUE_SIGNAL_STORE= and REVERB_SCALING_CONNECTION= name nothing',
    () async {
      Future<void> boot(Map<String, String> env) async {
        final app = Application.configure(basePath: dir.path)
            .withEnv({
              'APP_ENV': 'testing',
              'DB_CONNECTION': 'sqlite',
              'DB_DATABASE': '${dir.path}/app.sqlite',
              'LOG_CHANNEL': 'null',
              'REVERB_APP_ID': 'app',
              'REVERB_APP_KEY': 'key',
              'REVERB_APP_SECRET': 'secret',
              'REVERB_SCALING_ENABLED': 'true',
              ...env,
            })
            .withBroadcasting()
            .withMigrations(const [CreateBroadcastingTables()])
            .create();
        await app.boot();
        try {
          await app.run(() async {
            await App.make<Migrator>().run();
            App.make<QueueManager>();
            await Broadcast.send('posted', ['news'], const {'id': 1});
            expect(await DB.table('broadcast_messages').count(), 1);
          });
        } finally {
          await app.shutdown();
        }
      }

      await boot(const {
        'QUEUE_SIGNAL_STORE': '',
        'REVERB_SCALING_CONNECTION': '',
      });
    },
  );
}
