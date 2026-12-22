import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../support/temp_directory.dart';

/// #735: a disk that the instances of a clustered application must share,
/// but that keeps its files on one machine.
void main() {
  late Directory base;

  setUp(() async {
    base = await Directory.systemTemp.createTemp('daravel_local_disk_');
  });
  tearDown(() async {
    Container.setRoot(null);
    await deleteTempDirectory(base);
  });

  /// A booted application with [env], whose media are on `MEDIA_DISK`
  /// (`public` unless set) and whose uploads are on `FILESYSTEM_DISK` when
  /// [uploads].
  Future<Application> boot(
    Map<String, String> env, {
    bool uploads = false,
    void Function(ApplicationBuilder builder)? configure,
  }) async {
    final builder = Application.configure(basePath: base.path)
        .withEnv({
          'APP_KEY': 'base64:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
          'DB_CONNECTION': 'sqlite',
          'DB_DATABASE': ':memory:',
          'LOG_CHANNEL': 'null',
          ...env,
        })
        .withSharedDisk(
          'MEDIA_DISK',
          (config) => env['MEDIA_DISK'] ?? 'public',
          holds: 'media files',
        );
    if (uploads) {
      builder.withSharedDisk(
        'FILESYSTEM_DISK',
        (config) => config.section<StorageConfig>().defaultDisk,
        holds: 'uploads',
      );
    }
    configure?.call(builder);
    final app = builder.create();
    await app.boot();
    addTearDown(app.shutdown);
    return app;
  }

  List<String> settings(Application app) => [
    for (final kept in app.localDisksAcrossInstances()) kept.setting,
  ];

  group('APP_CLUSTERED=true', () {
    for (final appEnv in ['production', 'local']) {
      test('names a declared disk on this machine, APP_ENV=$appEnv', () async {
        final app = await boot({'APP_CLUSTERED': 'true', 'APP_ENV': appEnv});
        final kept = app.localDisksAcrossInstances().single;
        expect(kept.setting, 'MEDIA_DISK=public');
        expect(
          kept.advice,
          'APP_CLUSTERED=true with MEDIA_DISK=public, a disk on this '
          'machine: media files written by one instance are not on the '
          'others (a link another instance serves answers 404, and the files '
          'go with the instance). Use a disk every instance shares (s3), or '
          'name it in FILESYSTEM_SHARED_DISKS if its directory is a volume '
          'they all mount.',
        );
      });
    }

    test('the default disk counts only where the application declares it, '
        'and each setting is named once', () async {
      expect(settings(await boot({'APP_CLUSTERED': 'true'})), [
        'MEDIA_DISK=public',
      ]);
      expect(settings(await boot({'APP_CLUSTERED': 'true'}, uploads: true)), [
        'MEDIA_DISK=public',
        'FILESYSTEM_DISK=local',
      ]);
      expect(
        settings(
          await boot(
            {'APP_CLUSTERED': 'true'},
            configure: (b) => b.withSharedDisk(
              'MEDIA_DISK',
              (config) => 'public',
              holds: 'media files',
            ),
          ),
        ),
        ['MEDIA_DISK=public'],
        reason: 'declared twice',
      );
    });

    test('a disk named in FILESYSTEM_SHARED_DISKS, a disk that is not on '
        'this machine and a disk that is not defined say nothing', () async {
      expect(
        settings(
          await boot({
            'APP_CLUSTERED': 'true',
            'FILESYSTEM_SHARED_DISKS': ' public , other',
          }, uploads: true),
        ),
        ['FILESYSTEM_DISK=local'],
      );
      expect(
        settings(
          await boot(
            {'APP_CLUSTERED': 'true', 'MEDIA_DISK': 'bucket'},
            configure: (b) => b.withBindings(
              (c) => c.extend<StorageManager>(
                (manager, _) => manager..extend('bucket', _RemoteDisk.new),
              ),
            ),
          ),
        ),
        isEmpty,
      );
      expect(
        settings(await boot({'APP_CLUSTERED': 'true', 'MEDIA_DISK': 'none'})),
        isEmpty,
      );
      // A disk or a setting that fails to be read says nothing either.
      expect(
        settings(
          await boot(
            {'APP_CLUSTERED': 'true', 'MEDIA_DISK': 'broken'},
            configure: (b) => b
                .withBindings(
                  (c) => c.extend<StorageManager>(
                    (manager, _) => manager
                      ..extend('broken', () => throw StateError('no bucket')),
                  ),
                )
                .withSharedDisk(
                  'OTHER_DISK',
                  (config) => throw StateError('no section'),
                  holds: 'reports',
                ),
          ),
        ),
        isEmpty,
      );
    });

    test('the in-memory disk of Storage.fake keeps its files in one '
        'isolate', () async {
      final app = await boot({'APP_CLUSTERED': 'true'});
      app.container.make<StorageManager>().fake('public');
      expect(settings(app), ['MEDIA_DISK=public']);
    });

    test('APP_PROCESSES_ALLOW_UNSHARED_STATE=true accepts it', () async {
      final app = await boot({
        'APP_CLUSTERED': 'true',
        'APP_PROCESSES_ALLOW_UNSHARED_STATE': 'true',
      });
      expect(settings(app), isEmpty);
    });
  });

  group('APP_CLUSTERED unset', () {
    test('APP_ENV=production names a declared disk on this machine, and '
        'says how to silence it', () async {
      final app = await boot({'APP_ENV': 'production'});
      expect(
        app.localDisksAcrossInstances().single.advice,
        'APP_ENV=production with MEDIA_DISK=public, a disk on this machine: '
        'if this app runs as several replicas, media files written by one '
        'are not on the others. Use a disk they share (s3) and set '
        'APP_CLUSTERED=true, name it in FILESYSTEM_SHARED_DISKS if they all '
        'mount its directory, or set APP_CLUSTERED=false if it is a single '
        'instance.',
      );
    });

    test('another environment says nothing', () async {
      expect(settings(await boot({'APP_ENV': 'local'})), isEmpty);
    });
  });

  test('APP_CLUSTERED=false, or a value that is not a boolean (refused when '
      'serving), says nothing', () async {
    for (final value in ['false', 'maybe']) {
      expect(
        settings(await boot({'APP_CLUSTERED': value, 'APP_ENV': 'production'})),
        isEmpty,
        reason: value,
      );
    }
  });

  test('APP_PROCESSES alone says nothing: its processes share the machine '
      'and its disk', () async {
    expect(
      settings(await boot({'APP_PROCESSES': '2', 'APP_ENV': 'local'})),
      isEmpty,
    );
  });

  test('serve logs each as a warning and starts', () async {
    final spy = MemoryHandler();
    Application? probe;
    final served = Application.serveWith(
      () => probe = Application.configure(basePath: base.path)
          .withEnv({
            'APP_KEY': 'base64:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
            'DB_CONNECTION': 'sqlite',
            'DB_DATABASE': ':memory:',
            'LOG_CHANNEL': 'null',
            'APP_CLUSTERED': 'true',
            'CACHE_STORE': 'database',
            'CACHE_LIMITER': 'database',
            'QUEUE_UNIQUE_LOCK_STORE': 'database',
          })
          .withSharedDisk(
            'MEDIA_DISK',
            (config) => 'public',
            holds: 'media files',
          )
          .withProviders([_SpyProvider(spy)])
          .create(),
      host: '127.0.0.1',
      port: 0,
      isolates: 1,
    );
    final deadline = DateTime.now().add(const Duration(seconds: 30));
    while (probe?.engine?.port == null) {
      if (DateTime.now().isAfter(deadline)) {
        fail('the server did not start');
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    await probe!.shutdown();
    expect(await served, 0);
    expect(
      [
        for (final record in spy.matching(LogLevel.warning))
          if (record.message.contains('MEDIA_DISK')) record.message,
      ],
      [startsWith('APP_CLUSTERED=true with MEDIA_DISK=public')],
    );
  });
}

/// Adds [handler] to the application's logger once it is booted.
final class _SpyProvider extends ServiceProvider {
  const _SpyProvider(this.handler);

  final MemoryHandler handler;

  @override
  void boot(Container container) =>
      container.make<Logger>().addHandler(handler);
}

/// A disk elsewhere (object storage): nothing to say about it.
final class _RemoteDisk implements Disk {
  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
