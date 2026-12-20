import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_medialibrary/daravel_medialibrary.dart';
import 'package:test/test.dart';

/// #735: the media library's disk is one every instance must share.
void main() {
  late Directory dir;

  setUp(() => dir = Directory.systemTemp.createTempSync('media_shared_'));
  tearDown(() {
    Container.setRoot(null);
    dir.deleteSync(recursive: true);
  });

  Future<List<String>> kept(Map<String, String> env) async {
    final app = Application.configure(basePath: dir.path)
        .withMediaLibrary()
        .withEnv({
          'APP_ENV': 'testing',
          'APP_KEY': Encrypter.generateKey(),
          'LOG_CHANNEL': 'null',
          'DB_DATABASE': ':memory:',
          ...env,
        })
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    return [for (final k in app.localDisksAcrossInstances()) k.setting];
  }

  test('MEDIA_DISK on this machine is named when several instances serve, '
      'and not once it is a disk they share', () async {
    expect(await kept({'APP_CLUSTERED': 'true'}), ['MEDIA_DISK=public']);
    expect(await kept({'APP_CLUSTERED': 'true', 'MEDIA_DISK': 'local'}), [
      'MEDIA_DISK=local',
    ]);
    expect(
      await kept({
        'APP_CLUSTERED': 'true',
        'FILESYSTEM_SHARED_DISKS': 'public',
      }),
      isEmpty,
    );
  });
}
