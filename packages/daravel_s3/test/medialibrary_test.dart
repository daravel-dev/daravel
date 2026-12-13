import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel_medialibrary/daravel_medialibrary.dart';
import 'package:daravel_s3/daravel_s3.dart';
import 'package:test/test.dart';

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
  }
}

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
    dir.deleteSync(recursive: true);
  });

  Uint8List pdf(int length) {
    final bytes = Uint8List(length);
    bytes.setAll(0, utf8.encode('%PDF-1.7\n'));
    return bytes;
  }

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
