import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel_medialibrary/daravel_medialibrary.dart';
import 'package:daravel_medialibrary/src/url_download.dart';
import 'package:daravel_s3/daravel_s3.dart';
import 'package:test/test.dart';

import '../../daravel/test/support/temp_directory.dart';
import 'support/fake_s3.dart';
import 'support/post_form.dart';

/// The media library on a bucket: temporary URLs, and uploads straight to
/// the bucket added with a token.
final class Album extends Model with InteractsWithMedia {
  static final ModelDefinition<Album> definition = ModelDefinition<Album>(
    table: 'albums',
    factory: Album.new,
    fillable: ['title'],
    observers: [MediaObserver<Album>()],
  );

  @override
  ModelDefinition<Album> get modelDefinition => Album.definition;

  @override
  void registerMediaCollections() {
    addMediaCollection('pdfs').acceptsMimeTypes(['application/pdf']);
    addMediaCollection('files');
    addMediaCollection('images').acceptsMimeTypes(['image/png', 'image/jpeg']);
    addMediaCollection('photos').acceptsMimeTypes(['image/png']);
  }

  @override
  void registerMediaConversions([Media? media]) {
    addMediaConversion('thumb')
        .format(ImageFormat.png)
        .nonQueued()
        .performOnCollections(['photos']);
  }
}

/// A 1x1 PNG.
final Uint8List png = base64.decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGA'
  'WjR9awAAAABJRU5ErkJggg==',
);

final class CreateAlbums extends Migration {
  const CreateAlbums();

  @override
  String get name => '2026_01_01_000000_create_albums';

  @override
  Future<void> up(SchemaBuilder schema) => schema.create('albums', (table) {
    table.id();
    table.string('title');
    table.timestamps();
  });

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('albums');
}

void main() {
  late FakeS3 s3;
  late Directory dir;
  late Application app;

  setUp(() async {
    s3 = await FakeS3.start();
    dir = Directory.systemTemp.createTempSync('daravel_s3_media_');
    app = Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          'APP_KEY': Encrypter.generateKey(),
          'LOG_LEVEL': 'error',
          'DB_DATABASE': '${dir.path}/app.sqlite',
          'QUEUE_CONNECTION': 'sync',
          'MEDIA_DISK': 's3',
          'AWS_ACCESS_KEY_ID': s3.signer.accessKey,
          'AWS_SECRET_ACCESS_KEY': s3.signer.secretKey,
          'AWS_DEFAULT_REGION': s3.signer.region,
          'AWS_BUCKET': s3.bucket,
          'AWS_ENDPOINT': s3.endpoint,
          'AWS_USE_PATH_STYLE_ENDPOINT': 'true',
          'AWS_VISIBILITY': 'public',
          'MEDIA_DOWNLOADER_ALLOW_HTTP': 'true',
        })
        .withS3()
        .withMediaLibrary()
        .withMigrations(const [CreateAlbums(), CreateMediaTable()])
        .withModels([Album.definition])
        .create();
    await app.boot();
    await app.run(() => App.make<Migrator>().run());
  });

  tearDown(() async {
    await app.shutdown();
    await s3.close();
    await deleteTempDirectory(dir);
  });

  Uint8List pdf(int length) {
    final bytes = Uint8List(length);
    bytes.setAll(0, utf8.encode('%PDF-1.7\n'));
    return bytes;
  }

  test('an image named .html is refused, not stored as a page on the '
      'public bucket', () async {
    await app.run(() async {
      final album = await Album.definition.query().create({'title': 'A'});
      final bytes = [
        ...png.sublist(0, 16),
        ...utf8.encode('<script>alert(document.domain)</script>'),
      ];
      Object? refused;
      try {
        final media = await album
            .addMediaFromBytes(bytes, fileName: 'y.html')
            .toMediaCollection('images');
        final object = s3.objects[media.path()]!;
        fail(
          'stored as ${media.mimeType}, served as ${object.type} '
          '(${s3.acls[media.path()]})',
        );
      } on FileCannotBeAdded catch (error) {
        refused = error;
      }
      expect('$refused', contains('y.html'));
      expect(s3.objects, isEmpty);
    });
  });

  test('every way in stores the type read from the content, and the '
      "disk's ACL", () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      request.response
        ..headers.contentType = ContentType.text
        ..add(png);
      await request.response.close();
    });
    final source = File('${dir.path}/c.bin')..writeAsBytesSync(png);
    // Over a part (8 MiB): a multipart upload.
    final large = Uint8List(9 * 1024 * 1024)..setAll(0, png);
    await app.run(() async {
      // The test server on 127.0.0.1 and its port only: no other service,
      // no outside network.
      App.container.instance<UrlDownloader>(
        UrlDownloader(
          lookup: (host) async => host == 'media.test'
              ? [InternetAddress('127.0.0.1')]
              : throw SocketException('Failed host lookup: $host'),
          allowAddress: (address, port) =>
              address.address == '127.0.0.1' && port == server.port,
        ),
      );
      final album = await Album.definition.query().create({'title': 'A'});
      await Storage.disk('s3').put('incoming/e.bin', png);
      await Storage.disk('local').put('incoming/f.bin', png);
      final adders = <String, Future<FileAdder> Function()>{
        'bytes': () async => album.addMediaFromBytes(png, fileName: 'a.bin'),
        'base64': () async =>
            album.addMediaFromBase64(base64.encode(png), fileName: 'b.bin'),
        'path': () => album.addMediaFromPath(source.path),
        'upload': () async =>
            album.addMedia(UploadedFile.fake.withContent('d.bin', png)),
        'stream': () async =>
            album.addMediaFromStream(Stream.value(png), fileName: 'g.bin'),
        'multipart': () async =>
            album.addMediaFromStream(Stream.value(large), fileName: 'h.bin'),
        'same disk': () => album.addMediaFromDisk('incoming/e.bin', disk: 's3'),
        'other disk': () =>
            album.addMediaFromDisk('incoming/f.bin', disk: 'local'),
        'url': () =>
            album.addMediaFromUrl('http://media.test:${server.port}/i.bin'),
      };
      for (final MapEntry(:key, :value) in adders.entries) {
        final media = await (await value()).toMediaCollection('images');
        expect(media.mimeType, 'image/png', reason: key);
        expect(s3.objects[media.path()]?.type, 'image/png', reason: key);
        expect(s3.acls[media.path()], 'public-read', reason: key);
      }
      // The source of the copy is as it was.
      expect(s3.objects['incoming/e.bin']?.type, 'application/octet-stream');
      expect(s3.log.where((line) => line.contains('?uploads')), hasLength(1));
      expect(
        s3.log.where((line) => line.startsWith('PUT ') && line.contains('?')),
        hasLength(2),
      );
    });
  });

  test('a conversion is stored with the type of what it wrote', () async {
    await app.run(() async {
      final album = await Album.definition.query().create({'title': 'A'});
      final media = await album
          .addMediaFromBytes(png, fileName: 'photo.jpg')
          .toMediaCollection('photos');
      expect(s3.objects[media.path()]?.type, 'image/png');
      expect(s3.objects[media.path('thumb')]?.type, 'image/png');
      expect(s3.acls[media.path('thumb')], 'public-read');
    });
  });

  test('a file posted to the bucket, then added with its token', () async {
    await app.run(() async {
      final album = await Album.definition.query().create({'title': 'A'});
      // Over 64 KiB: only the first bytes are read to know its type.
      final bytes = pdf(300 * 1024);
      final upload = await MediaLibrary.presignUpload(
        fileName: 'report.pdf',
        size: bytes.length,
      );
      expect(upload.url, '${s3.endpoint}/bucket');
      expect(upload.fields['key'], upload.path);
      // Private while it waits, although the disk is public.
      expect(upload.fields, isNot(contains('acl')));
      final policy = jsonDecode(
        utf8.decode(base64.decode(upload.fields['policy']!)),
      ) as Map<String, Object?>;
      expect(
        policy['conditions'],
        containsAll([
          ['content-length-range', 0, bytes.length],
          {'key': upload.path},
        ]),
      );

      // S3 refuses a larger file, another key, and an acl.
      final larger = await postForm(upload.url, upload.fields, [...bytes, 0]);
      expect(larger.status, 400, reason: larger.body);
      for (final tampered in [
        {...upload.fields, 'key': '1/report.pdf'},
        {...upload.fields, 'acl': 'public-read'},
      ]) {
        final response = await postForm(upload.url, tampered, bytes);
        expect(response.status, 403, reason: '$tampered');
      }
      expect(s3.objects, isEmpty);

      final sent = await postForm(upload.url, upload.fields, bytes);
      expect(sent.status, 204, reason: sent.body);

      final media = await (await album.addMediaFromPresignedUpload(
        upload.token,
      )).toMediaCollection('pdfs');
      expect(media.disk, 's3');
      expect(media.mimeType, 'application/pdf');
      expect(media.size, bytes.length);
      expect(s3.objects.keys, ['${media.id}/report.pdf']);
      expect(s3.objects['${media.id}/report.pdf']!.bytes, bytes);
      // The staged object has the type of the form (none: S3's default);
      // the copy has the one read from the content, and the disk's ACL.
      expect(s3.objects['${media.id}/report.pdf']!.type, 'application/pdf');
      expect(s3.acls['${media.id}/report.pdf'], 'public-read');

      final url = media.temporaryUrl(
        responseContentDisposition: 'attachment; filename="report.pdf"',
      );
      expect(url, contains('X-Amz-Signature='));
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final response = await (await client.getUrl(Uri.parse(url))).close();
      expect(response.statusCode, 200);
      final body = BytesBuilder();
      await response.forEach(body.add);
      expect(body.takeBytes(), bytes);

      // The form works until it expires; the token does once.
      expect((await postForm(upload.url, upload.fields, bytes)).status, 204);
      await expectLater(
        (await album.addMediaFromPresignedUpload(upload.token))
            .toMediaCollection('files'),
        throwsA(isA<FileCannotBeAdded>()),
      );
      expect(await Media.query().get(), hasLength(1));
    });
  });

  test(
    'a file of another type is refused and left for the lifecycle rule',
    () async {
      await app.run(() async {
        final album = await Album.definition.query().create({'title': 'A'});
        final upload = await MediaLibrary.presignUpload(
          fileName: 'report.pdf',
          size: 100,
        );
        final html = utf8.encode('<!DOCTYPE html><script>alert(1)</script>');
        expect((await postForm(upload.url, upload.fields, html)).status, 204);
        await expectLater(
          (await album.addMediaFromPresignedUpload(upload.token))
              .toMediaCollection('pdfs'),
          throwsA(isA<FileCannotBeAdded>()),
        );
        expect(s3.objects.keys, [upload.path]);
        expect(await Media.query().get(), isEmpty);
      });
    },
  );
}
