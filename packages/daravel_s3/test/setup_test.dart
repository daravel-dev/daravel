import 'package:daravel/daravel.dart';
import 'package:daravel_s3/daravel_s3.dart';
import 'package:test/test.dart';

import 'support/fake_s3.dart';

void main() {
  late FakeS3 s3;

  setUp(() async => s3 = await FakeS3.start());
  tearDown(() => s3.close());

  Map<String, String> env([Map<String, String> extra = const {}]) => {
    'APP_ENV': 'testing',
    'DB_DATABASE': ':memory:',
    'AWS_ACCESS_KEY_ID': s3.signer.accessKey,
    'AWS_SECRET_ACCESS_KEY': s3.signer.secretKey,
    'AWS_DEFAULT_REGION': s3.signer.region,
    'AWS_BUCKET': s3.bucket,
    'AWS_ENDPOINT': s3.endpoint,
    'AWS_USE_PATH_STYLE_ENDPOINT': 'true',
    ...extra,
  };

  Future<Application> boot(Map<String, String> env) async {
    final app = Application.configure(basePath: '.')
        .withEnv(env)
        .withS3()
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    return app;
  }

  test("withS3 reads Laravel's AWS_* names into the s3 disk", () async {
    final app = await boot(env());
    await app.run(() async {
      final disk = Storage.disk('s3');
      expect(disk, isA<S3Disk>());
      await disk.put('avatars/1.png', [137, 80, 78, 71]);
      expect(s3.objects.keys, ['avatars/1.png']);
      expect(
        App.make<ConfigRepository>().section<S3Config>().toMap()['secret'],
        '********',
      );
      // The local disks are still there.
      expect(Storage.disk('local'), isA<LocalDisk>());
    });
  });

  test('an application that shuts down leaves the disk of another one, from '
      'the same builder, open', () async {
    final builder = Application.configure(basePath: '.')
        .withEnv(env())
        .withS3();
    final one = builder.create();
    final other = builder.create();
    await one.boot();
    await other.boot();
    addTearDown(other.shutdown);
    // The connection each request comes on: a client that was closed opens
    // another one.
    final connections = <int>[];
    s3.fault = (request) async {
      connections.add(request.connectionInfo!.remotePort);
      return false;
    };
    final disk = other.container.make<StorageManager>().disk('s3');
    await disk.put('a.txt', 'a');
    await one.container.make<StorageManager>().disk('s3').exists('a.txt');
    await one.shutdown();
    expect(await disk.get('a.txt'), 'a');
    expect(connections, hasLength(3));
    expect(connections.last, connections.first);
  });

  test('FILESYSTEM_DISK=s3 makes the Storage facade use the bucket', () async {
    final app = await boot(env({'FILESYSTEM_DISK': 's3'}));
    await app.run(() async {
      await Storage.put('hello.txt', 'from the facade');
      expect(await Storage.get('hello.txt'), 'from the facade');
      expect(s3.objects, contains('hello.txt'));
    });
  });

  test('an s3 default disk without credentials does not boot', () async {
    final app = Application.configure(basePath: '.')
        .withEnv(const {
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'FILESYSTEM_DISK': 's3',
          'AWS_VISIBILITY': 'world',
        })
        .withS3()
        .create();
    await expectLater(
      app.boot(),
      throwsA(
        isA<ConfigException>().having(
          (e) => e.message,
          'message',
          allOf(
            contains('AWS_ACCESS_KEY_ID'),
            contains('AWS_BUCKET'),
            contains('AWS_VISIBILITY'),
          ),
        ),
      ),
    );
  });

  test('nor does one of another name', () async {
    Application configured(String disk) => Application.configure(basePath: '.')
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'FILESYSTEM_DISK': disk,
        })
        .withS3(disk: 'media')
        .create();
    await expectLater(
      configured('media').boot(),
      throwsA(
        isA<ConfigException>().having(
          (e) => e.message,
          'message',
          contains('FILESYSTEM_DISK is media but AWS_BUCKET is empty'),
        ),
      ),
    );
    final app = configured('local');
    await app.boot();
    await app.shutdown();
  });

  test('temporary URLs work on Storage.fake disks for tests', () async {
    final app = await boot(env());
    await app.run(() async {
      Storage.fake('s3');
      final expiration = DateTime.utc(2030);
      expect(
        Storage.disk('s3').temporaryUrl('a.pdf', expiration: expiration),
        '/storage/s3/a.pdf?expiration=${expiration.millisecondsSinceEpoch ~/ 1000}',
      );
      final upload = Storage.disk('s3').temporaryUploadUrl(
        'b.mp4',
        expiration: expiration,
        contentType: 'video/mp4',
      );
      expect(upload.headers, {'content-type': 'video/mp4'});
      expect(
        () => Storage.disk('local').temporaryUrl('a', expiration: expiration),
        throwsA(isA<StorageException>()),
      );
    });
  });

  test('the Disk extension serves any disk of the core interfaces', () async {
    final app = await boot(env());
    await app.run(() async {
      App.make<StorageManager>().extend('custom', _SignedDisk.new);
      final expiration = DateTime.utc(2030);
      final disk = Storage.disk('custom');
      expect(
        disk.temporaryUrl(
          'a.pdf',
          expiration: expiration,
          responseContentDisposition: 'attachment',
        ),
        'signed:a.pdf:attachment',
      );
      expect(disk.temporaryUploadUrl('b', expiration: expiration).url, 'put:b');
      final form = disk.temporaryUploadForm(
        'c',
        expiration: expiration,
        maxSize: 9,
        visibility: 'private',
      );
      expect(form.fields, {'max': '9', 'visibility': 'private'});
      expect(
        () =>
            Storage.disk('local')
                .temporaryUploadForm('a', expiration: expiration),
        throwsA(
          isA<StorageException>().having(
            (e) => e.message,
            'message',
            'Disk [local] does not support temporary upload forms.',
          ),
        ),
      );
    });
  });
}

/// A disk of another package that signs its own URLs.
final class _SignedDisk extends _Unused
    implements TemporaryUrlDisk, TemporaryUploadDisk {
  @override
  String get name => 'custom';

  @override
  String temporaryUrl(
    String path, {
    required DateTime expiration,
    String? responseContentType,
    String? responseContentDisposition,
  }) => 'signed:$path:$responseContentDisposition';

  @override
  PresignedRequest temporaryUploadUrl(
    String path, {
    required DateTime expiration,
    String? contentType,
    int? contentLength,
  }) => PresignedRequest('PUT', 'put:$path', const {});

  @override
  PresignedPost temporaryUploadForm(
    String path, {
    required DateTime expiration,
    int? maxSize,
    int minSize = 0,
    String? contentType,
    String? contentTypePrefix,
    String? visibility,
  }) => PresignedPost('post:$path', {
    'max': '$maxSize',
    'visibility': ?visibility,
  });
}

abstract class _Unused {
  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
