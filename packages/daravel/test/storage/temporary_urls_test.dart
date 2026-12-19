import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

void main() {
  final expiration = DateTime.utc(2030, 1, 2, 3, 4, 5);
  final seconds = expiration.millisecondsSinceEpoch ~/ 1000;

  group('a Storage.fake() disk (Laravel: Storage::fake)', () {
    final disk = MemoryDisk('s3', baseUrl: '/storage/s3');

    test('provides temporary URLs and temporary upload URLs', () {
      expect(disk, isA<TemporaryUrlDisk>());
      expect(disk, isA<TemporaryUploadDisk>());
      expect(disk.providesTemporaryUrls, isTrue);
      expect(disk.providesTemporaryUploadUrls, isTrue);
    });

    test('a temporary URL is a placeholder with the expiry', () {
      expect(
        disk.temporaryUrl('a/b.pdf', expiration: expiration),
        '/storage/s3/a/b.pdf?expiration=$seconds',
      );
      expect(
        disk.temporaryUrl(
          'a/../b.pdf',
          expiration: expiration,
          responseContentDisposition: 'attachment',
        ),
        '/storage/s3/b.pdf?expiration=$seconds',
      );
    });

    test('a temporary upload URL carries the content type', () {
      final upload = disk.temporaryUploadUrl(
        'v.mp4',
        expiration: expiration,
        contentType: 'video/mp4',
        contentLength: 10,
      );
      expect(upload.method, 'PUT');
      expect(upload.url, '/storage/s3/v.mp4?expiration=$seconds');
      expect(upload.headers, {'content-type': 'video/mp4'});
      expect(upload.toJson(), {
        'method': 'PUT',
        'url': '/storage/s3/v.mp4?expiration=$seconds',
        'headers': {'content-type': 'video/mp4'},
      });
    });

    test('a temporary upload form names the key', () {
      final form = disk.temporaryUploadForm(
        'up/v.mp4',
        expiration: expiration,
        maxSize: 10,
        contentType: 'video/mp4',
        visibility: 'private',
      );
      expect(form.url, '/storage/s3/up/v.mp4?expiration=$seconds');
      expect(form.fields, {'key': 'up/v.mp4', 'Content-Type': 'video/mp4'});
      expect(form.toJson(), {
        'method': 'POST',
        'url': '/storage/s3/up/v.mp4?expiration=$seconds',
        'fields': {'key': 'up/v.mp4', 'Content-Type': 'video/mp4'},
      });
    });

    test('a path escaping the disk is refused', () {
      expect(
        () => disk.temporaryUrl('../x', expiration: expiration),
        throwsA(isA<StorageException>()),
      );
      expect(
        () => disk.temporaryUploadForm('', expiration: expiration),
        throwsA(isA<StorageException>()),
      );
    });

    test('Storage.fake() gives such a disk', () {
      final manager = StorageManager(
        const StorageConfig(),
        basePath: Directory.systemTemp.path,
      )..withDefaultDisks();
      final fake = manager.fake('s3');
      expect(fake.providesTemporaryUrls, isTrue);
      expect(
        (manager.disk('s3') as TemporaryUrlDisk).temporaryUrl(
          'x.txt',
          expiration: expiration,
        ),
        '/storage/s3/x.txt?expiration=$seconds',
      );
    });
  });

  group('a local disk', () {
    late Directory root;
    setUp(() => root = Directory.systemTemp.createTempSync('daravel_tmp_url'));
    tearDown(() => root.deleteSync(recursive: true));

    test('provides neither, as Laravel without a serving route', () {
      final disk = LocalDisk('local', root.path, baseUrl: '/storage');
      expect(disk, isNot(isA<TemporaryUrlDisk>()));
      expect(disk, isNot(isA<TemporaryUploadDisk>()));
      expect(disk.providesTemporaryUrls, isFalse);
      expect(disk.providesTemporaryUploadUrls, isFalse);
    });
  });

  test('a read-through disk provides neither', () {
    final disk = ReadThroughDisk(
      primary: MemoryDisk('a'),
      fallback: MemoryDisk('b'),
    );
    expect(disk.providesTemporaryUrls, isFalse);
    expect(disk.providesTemporaryUploadUrls, isFalse);
  });

  test('PresignedRequest and PresignedPost as JSON', () {
    expect(const PresignedRequest('PUT', 'https://x/y', {'a': 'b'}).toJson(), {
      'method': 'PUT',
      'url': 'https://x/y',
      'headers': {'a': 'b'},
    });
    expect(const PresignedPost('https://x', {'key': 'k'}).toJson(), {
      'method': 'POST',
      'url': 'https://x',
      'fields': {'key': 'k'},
    });
  });
}
