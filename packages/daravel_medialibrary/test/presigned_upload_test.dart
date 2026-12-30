import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:daravel/daravel.dart';
import 'package:daravel_medialibrary/daravel_medialibrary.dart';
import 'package:daravel_medialibrary/src/conversion_gate.dart';
import 'package:image/image.dart' as img;
import 'package:test/test.dart';

final class Gallery extends Model with InteractsWithMedia {
  static final ModelDefinition<Gallery> definition = ModelDefinition<Gallery>(
    table: 'galleries',
    factory: Gallery.new,
    fillable: ['title'],
    observers: [MediaObserver<Gallery>()],
  );

  @override
  ModelDefinition<Gallery> get modelDefinition => Gallery.definition;

  @override
  void registerMediaCollections() {
    addMediaCollection('photos').acceptsMimeTypes(['image/jpeg']);
    addMediaCollection('files');
    addMediaCollection('elsewhere').useDisk('public');
    addMediaCollection('tiny').acceptsFile((file) => file.size < 10);
    addMediaCollection('latest').onlyKeepLatest(2);
  }

  @override
  void registerMediaConversions([Media? media]) {
    addMediaConversion('thumb')
        .width(10)
        .nonQueued()
        .performOnCollections(['photos']);
  }
}

/// Runs [then] once the row of a media named [fileName] is inserted.
final class _Created extends ModelObserver<Media> {
  _Created(this.fileName, this.then);

  final String fileName;
  final Future<void> Function() then;

  @override
  Future<bool?> created(Media media) async {
    if (media.fileName == fileName) {
      await then();
    }
    return null;
  }
}

final class CreateGalleries extends Migration {
  const CreateGalleries();

  @override
  String get name => '2026_01_01_000000_create_galleries';

  @override
  Future<void> up(SchemaBuilder schema) => schema.create('galleries', (table) {
    table.id();
    table.string('title');
    table.timestamps();
  });

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('galleries');
}

Uint8List jpeg(int width, int height) {
  final image = img.Image(width: width, height: height);
  img.fill(image, color: img.ColorRgb8(20, 30, 200));
  return img.encodeJpg(image);
}

const html = '<!DOCTYPE html><html><script>alert(1)</script></html>';

/// A token for [payload] whose MAC is made with the raw bytes of [appKey],
/// without the key derived for these tokens.
String rawKeyToken(Map<String, Object?> payload, String appKey) {
  final body = base64Url.encode(utf8.encode(jsonEncode(payload)));
  final mac = Hmac(
    sha256,
    Encrypter.parseKey(appKey),
  ).convert(utf8.encode(body)).bytes;
  return '$body.${base64Url.encode(mac)}';
}

/// A token for [payload] as the media library signs one with [appKey]: the
/// JSON, then an HMAC-SHA256 of it under a key derived from [appKey] for
/// this use only. [label] changes that use.
String signedToken(
  Map<String, Object?> payload,
  String appKey, {
  String label = 'daravel_medialibrary.presigned_upload.v1',
}) {
  final derived = Hmac(
    sha256,
    Encrypter.parseKey(appKey),
  ).convert(utf8.encode(label)).bytes;
  final body = base64Url.encode(utf8.encode(jsonEncode(payload)));
  final mac = Hmac(sha256, derived).convert(utf8.encode(body)).bytes;
  return '$body.${base64Url.encode(mac)}';
}

void main() {
  late Directory dir;
  final apps = <Application>[];
  final key = Encrypter.generateKey();

  Future<Application> migrated([Map<String, String> extra = const {}]) async {
    final app = Application.configure(basePath: dir.path)
        .withMediaLibrary()
        .withEnv({
          'APP_ENV': 'testing',
          'APP_URL': 'https://example.test',
          'APP_KEY': key,
          'LOG_LEVEL': 'error',
          'DB_DATABASE': '${dir.path}/app.sqlite',
          'QUEUE_CONNECTION': 'sync',
          ...extra,
        })
        .withMigrations(const [CreateGalleries(), CreateMediaTable()])
        .withModels([Gallery.definition])
        .create();
    await app.boot();
    apps.add(app);
    await app.run(() => App.make<Migrator>().run());
    return app;
  }

  setUp(() => dir = Directory.systemTemp.createTempSync('daravel_presign_'));

  tearDown(() async {
    Clock.restore();
    for (final app in apps) {
      await app.shutdown();
    }
    apps.clear();
    dir.deleteSync(recursive: true);
  });

  Future<Gallery> gallery() async =>
      await Gallery.definition.query().create({'title': 'Trip'});

  Future<int> mediaCount() async => (await Media.query().get()).length;

  group('MediaLibrary.presignUpload', () {
    test('a form to a staging path, and a token', () async {
      final app = await migrated();
      await app.run(() async {
        final s3 = Storage.fake('s3');
        Clock.fake(DateTime.utc(2030, 1, 2, 3, 4, 5));
        final upload = await MediaLibrary.presignUpload(
          fileName: 'my photo#1.JPG',
          size: 1000,
          disk: 's3',
        );
        expect(
          upload.path,
          matches(RegExp(r'^_media_staging/[0-9a-f-]{36}/my-photo-1\.JPG$')),
        );
        expect(upload.disk, 's3');
        expect(upload.expiresAt, DateTime.utc(2030, 1, 2, 3, 19, 5));
        expect(upload.fields, {'key': upload.path});
        expect(upload.url, startsWith('/storage/s3/${upload.path}?'));
        expect(upload.token, isNot(contains(upload.path)));
        expect(upload.toJson(), {
          'method': 'POST',
          'url': upload.url,
          'fields': upload.fields,
          'token': upload.token,
          'expires_at': '2030-01-02T03:19:05.000Z',
        });
        s3.assertMissing(upload.path);
      });
    });

    test(
      'the default disk is MEDIA_DISK, and expiresIn sets the expiry',
      () async {
        final app = await migrated({'MEDIA_DISK': 's3'});
        await app.run(() async {
          Storage.fake('s3');
          Clock.fake(DateTime.utc(2030));
          final upload = await MediaLibrary.presignUpload(
            fileName: 'a.txt',
            size: 1,
            expiresIn: const Duration(hours: 1),
          );
          expect(upload.disk, 's3');
          expect(upload.expiresAt, DateTime.utc(2030, 1, 1, 1));
        });
      },
    );

    test('refuses what toMediaCollection refuses, before anything', () async {
      final app = await migrated({'MEDIA_MAX_FILE_SIZE': '100'});
      await app.run(() async {
        Storage.fake('s3');
        await expectLater(
          MediaLibrary.presignUpload(fileName: 'a.jpg', size: 101, disk: 's3'),
          throwsA(
            isA<FileCannotBeAdded>().having(
              (e) => e.message,
              'message',
              'File has a size of 101 B which is greater than the maximum '
                  'allowed 100 B',
            ),
          ),
        );
        for (final name in ['shell.php.jpg', '..', '\u0000']) {
          await expectLater(
            MediaLibrary.presignUpload(fileName: name, size: 1, disk: 's3'),
            throwsA(isA<FileCannotBeAdded>()),
            reason: name,
          );
        }
        await expectLater(
          MediaLibrary.presignUpload(fileName: 'a', size: -1, disk: 's3'),
          throwsArgumentError,
        );
        for (final short in [
          Duration.zero,
          const Duration(milliseconds: 1999),
        ]) {
          await expectLater(
            MediaLibrary.presignUpload(
              fileName: 'a',
              size: 1,
              disk: 's3',
              expiresIn: short,
            ),
            throwsArgumentError,
            reason: '$short',
          );
        }
      });
    });

    test('the expiry is rounded up to a whole second', () async {
      final app = await migrated();
      await app.run(() async {
        Storage.fake('s3');
        Clock.fake(DateTime.utc(2030, 1, 1, 0, 0, 0, 500));
        final upload = await MediaLibrary.presignUpload(
          fileName: 'a.txt',
          size: 1,
          disk: 's3',
          expiresIn: const Duration(seconds: 2),
        );
        expect(upload.expiresAt, DateTime.utc(2030, 1, 1, 0, 0, 3));
      });
    });

    test('a disk without presigned forms is refused', () async {
      final app = await migrated();
      await app.run(() async {
        await expectLater(
          MediaLibrary.presignUpload(fileName: 'a', size: 1, disk: 'public'),
          throwsA(
            isA<StorageException>().having(
              (e) => e.message,
              'message',
              'Disk [public] does not support temporary upload forms.',
            ),
          ),
        );
      });
    });
  });

  group('addMediaFromPresignedUpload', () {
    test('adds the uploaded file as any other, and only once', () async {
      final app = await migrated();
      await app.run(() async {
        final s3 = Storage.fake('s3');
        final post = await gallery();
        final bytes = jpeg(40, 20);
        final upload = await MediaLibrary.presignUpload(
          fileName: 'beach.jpg',
          size: bytes.length,
          disk: 's3',
        );
        await s3.put(upload.path, bytes);

        final media = await (await post.addMediaFromPresignedUpload(
          upload.token,
        )).withCustomProperties({'alt': 'Sea'}).toMediaCollection('photos');

        expect(media.uuid, upload.path.split('/')[1]);
        expect(media.disk, 's3');
        expect(media.conversionsDisk, 's3');
        expect(media.fileName, 'beach.jpg');
        expect(media.name, 'beach');
        expect(media.mimeType, 'image/jpeg');
        expect(media.size, bytes.length);
        expect(media.getCustomProperty('alt'), 'Sea');
        expect(await s3.getBytes(media.path()), bytes);
        expect(media.hasGeneratedConversion('thumb'), isTrue);
        s3.assertExists(media.path('thumb'));
        s3.assertMissing(upload.path);
        expect((await post.getMedia('photos')).single.id, media.id);

        // Again: the token is spent, even when the form is used again.
        await expectLater(
          post
              .addMediaFromPresignedUpload(upload.token)
              .then((adder) => adder.toMediaCollection('photos')),
          throwsA(
            isA<FileCannotBeAdded>().having(
              (e) => e.message,
              'message',
              'The upload was already added.',
            ),
          ),
        );
        await s3.put(upload.path, bytes);
        await expectLater(
          post
              .addMediaFromPresignedUpload(upload.token)
              .then((adder) => adder.toMediaCollection('files')),
          throwsA(isA<FileCannotBeAdded>()),
        );
        expect(await mediaCount(), 1);
      });
    });

    test('a transaction that rolls back leaves the uploaded file for '
        'another try', () async {
      final app = await migrated();
      await app.run(() async {
        final s3 = Storage.fake('s3');
        final post = await gallery();
        final upload = await MediaLibrary.presignUpload(
          fileName: 'a.txt',
          size: 5,
          disk: 's3',
        );
        await s3.put(upload.path, 'hello');
        Future<Media> claim() async =>
            (await post.addMediaFromPresignedUpload(upload.token))
                .toMediaCollection('files');
        late Media lost;
        await expectLater(
          DB.transaction(() async {
            lost = await claim();
            throw StateError('no');
          }),
          throwsStateError,
        );
        s3
          ..assertMissing(lost.path())
          ..assertExists(upload.path);

        final media = await DB.transaction(claim);
        expect(await s3.get(media.path()), 'hello');
        s3.assertMissing(upload.path);
      });
    });

    test('a claim that fails has pushed no file out of a collection that '
        'keeps the latest two', () async {
      final app = await migrated();
      await app.run(() async {
        final s3 = Storage.fake('s3');
        final post = await gallery();
        Future<Media> add(String name) => post
            .addMediaFromBytes(utf8.encode('hello'), fileName: name)
            .toMediaCollection('latest', 's3');
        await add('1.txt');
        final upload = await MediaLibrary.presignUpload(
          fileName: '2.txt',
          size: 5,
          disk: 's3',
        );
        await s3.put(upload.path, 'hello');
        // Its row is there, and the insert has not come back yet.
        final observer = _Created('2.txt', () async {
          await add('3.txt');
          await s3.delete(upload.path);
        });
        Media.definition.observers.add(observer);
        addTearDown(() => Media.definition.observers.remove(observer));
        final claim = await post.addMediaFromPresignedUpload(upload.token);
        await expectLater(
          claim.toMediaCollection('latest'),
          throwsA(isA<StorageException>()),
        );
        expect(await Media.query().builder.orderBy('id').pluck('file_name'), [
          '1.txt',
          '3.txt',
        ]);
      });
    });

    test('claims of one token at once add one media, the others are '
        'refused', () async {
      final app = await migrated();
      await app.run(() async {
        final s3 = Storage.fake('s3');
        final post = await gallery();
        final upload = await MediaLibrary.presignUpload(
          fileName: 'a.txt',
          size: 5,
          disk: 's3',
        );
        await s3.put(upload.path, 'hello');
        final results = await Future.wait([
          for (var i = 0; i < 4; i++)
            post
                .addMediaFromPresignedUpload(upload.token)
                .then((adder) => adder.toMediaCollection('files'))
                .then<Object>((media) => media, onError: (Object e) => e),
        ]);
        expect(results.whereType<Media>(), hasLength(1));
        expect(
          results.where((r) => r is! Media),
          everyElement(isA<FileCannotBeAdded>()),
          reason: '$results',
        );
        expect(await mediaCount(), 1);
        final media = results.whereType<Media>().single;
        expect(await s3.get(media.path()), 'hello');
        expect(await s3.allFiles(), [media.path()]);
      });
    });

    test('a full conversion queue refuses the claim before anything is '
        'stored, and the token can be used again', () async {
      final app = await migrated({
        'MEDIA_MAX_CONCURRENT_CONVERSIONS': '1',
        'MEDIA_CONVERSION_MAX_QUEUE': '1',
      });
      await app.run(() async {
        final s3 = Storage.fake('s3');
        final post = await gallery();
        final bytes = jpeg(40, 20);
        final upload = await MediaLibrary.presignUpload(
          fileName: 'beach.jpg',
          size: bytes.length,
          disk: 's3',
        );
        await s3.put(upload.path, bytes);
        final release = Completer<void>();
        // One turn running, one waiting.
        final held = [
          for (var i = 0; i < 2; i++)
            conversionGate.run<void>(
              () => release.future,
              urgent: true,
              maxConcurrent: 1,
            ),
        ];
        try {
          await expectLater(
            (await post.addMediaFromPresignedUpload(upload.token))
                .toMediaCollection('photos'),
            throwsA(isA<ConversionQueueFullException>()),
          );
          expect(await mediaCount(), 0);
          expect(await s3.allFiles(), [upload.path]);
        } finally {
          release.complete();
          await Future.wait(held);
        }
        final media = await (await post.addMediaFromPresignedUpload(
          upload.token,
        )).toMediaCollection('photos');
        expect(media.hasGeneratedConversion('thumb'), isTrue);
      });
    });

    test('a file not uploaded yet is not found, and no row is left', () async {
      final app = await migrated();
      await app.run(() async {
        Storage.fake('s3');
        final post = await gallery();
        final upload = await MediaLibrary.presignUpload(
          fileName: 'a.txt',
          size: 3,
          disk: 's3',
        );
        await expectLater(
          (await post.addMediaFromPresignedUpload(upload.token))
              .toMediaCollection('files'),
          throwsA(
            isA<FileCannotBeAdded>().having(
              (e) => e.message,
              'message',
              allOf(contains('not found'), isNot(contains('_media_staging'))),
            ),
          ),
        );
        expect(await mediaCount(), 0);
      });
    });

    test('the type is read from the content, against the collection', () async {
      final app = await migrated();
      await app.run(() async {
        final s3 = Storage.fake('s3');
        final post = await gallery();
        final upload = await MediaLibrary.presignUpload(
          fileName: 'photo.jpg',
          size: 100,
          disk: 's3',
        );
        await s3.put(upload.path, html);
        await expectLater(
          (await post.addMediaFromPresignedUpload(upload.token))
              .toMediaCollection('photos'),
          throwsA(
            isA<FileCannotBeAdded>().having(
              (e) => e.message,
              'message',
              contains('mime: text/html'),
            ),
          ),
        );
        expect(await mediaCount(), 0);
        // Left for the lifecycle rule; nothing else was written.
        expect(await s3.allFiles(), [upload.path]);

        // A collection that takes any type still refuses a page under
        // the name of an image.
        await expectLater(
          (await post.addMediaFromPresignedUpload(upload.token))
              .toMediaCollection('files'),
          throwsA(
            isA<FileCannotBeAdded>().having(
              (e) => e.message,
              'message',
              contains('`photo.jpg` is served as image/jpeg'),
            ),
          ),
        );
        expect(await mediaCount(), 0);

        final page = await MediaLibrary.presignUpload(
          fileName: 'page.html',
          size: 100,
          disk: 's3',
        );
        await s3.put(page.path, html);
        final media = await (await post.addMediaFromPresignedUpload(page.token))
            .toMediaCollection('files');
        expect(media.mimeType, 'text/html');
      });
    });

    test('a file larger than the size given, or MEDIA_MAX_FILE_SIZE, is '
        'refused', () async {
      final app = await migrated({'MEDIA_MAX_FILE_SIZE': '50'});
      await app.run(() async {
        final s3 = Storage.fake('s3');
        final post = await gallery();
        final upload = await MediaLibrary.presignUpload(
          fileName: 'a.txt',
          size: 10,
          disk: 's3',
        );
        await s3.put(upload.path, 'x' * 11);
        await expectLater(
          (await post.addMediaFromPresignedUpload(upload.token))
              .toMediaCollection('files'),
          throwsA(
            isA<FileCannotBeAdded>().having(
              (e) => e.message,
              'message',
              'File has a size of 11 B which is greater than the maximum '
                  'allowed 10 B',
            ),
          ),
        );
        await s3.put(upload.path, 'x' * 10);
        await expectLater(
          (await post.addMediaFromPresignedUpload(upload.token))
              .toMediaCollection('tiny'),
          throwsA(isA<FileCannotBeAdded>()),
        );
        expect(await mediaCount(), 0);
        s3.assertExists(upload.path);
        final media = await (await post.addMediaFromPresignedUpload(
          upload.token,
        )).toMediaCollection('files');
        expect(media.size, 10);
      });
    });

    test('what was copied is checked, not only what was staged', () async {
      final app = await migrated();
      await app.run(() async {
        final swapping = _SwappingDisk(MemoryDisk('s3', baseUrl: '/s3'));
        App.make<StorageManager>().extend('s3', () => swapping);
        final post = await gallery();
        final photo = jpeg(8, 8);
        final upload = await MediaLibrary.presignUpload(
          fileName: 'photo.jpg',
          size: photo.length + 100,
          disk: 's3',
        );
        await swapping.put(upload.path, photo);
        // The form is used again between the check and the copy.
        swapping.beforeCopy = () => swapping.put(upload.path, html);
        await expectLater(
          (await post.addMediaFromPresignedUpload(upload.token))
              .toMediaCollection('photos'),
          throwsA(
            isA<FileCannotBeAdded>().having(
              (e) => e.message,
              'message',
              contains('mime: text/html'),
            ),
          ),
        );
        expect(await mediaCount(), 0);
        expect(await swapping.allFiles(), [upload.path]);

        // Text replaced by text that starts as a page, under a name of no
        // known type: the same type, still refused.
        final readme = await MediaLibrary.presignUpload(
          fileName: 'README',
          size: 100,
          disk: 's3',
        );
        swapping.beforeCopy = () =>
            swapping.put(readme.path, utf8.encode('<p>hi</p>'));
        await swapping.put(readme.path, utf8.encode('plain words'));
        await expectLater(
          (await post.addMediaFromPresignedUpload(readme.token))
              .toMediaCollection('files'),
          throwsA(
            isA<FileCannotBeAdded>().having(
              (e) => e.message,
              'message',
              contains('`README` is served as application/octet-stream'),
            ),
          ),
        );
        expect(await mediaCount(), 0);
        await swapping.delete(readme.path);

        // Another type the collection takes: the copy was stored with the
        // type that was checked, not its own.
        swapping.beforeCopy = () =>
            swapping.put(upload.path, utf8.encode('plain text'));
        await swapping.put(upload.path, photo);
        await expectLater(
          (await post.addMediaFromPresignedUpload(upload.token))
              .toMediaCollection('files'),
          throwsA(
            isA<FileCannotBeAdded>().having(
              (e) => e.message,
              'message',
              'The uploaded file changed while it was added: it was '
                  'image/jpeg, it is text/plain.',
            ),
          ),
        );
        expect(await mediaCount(), 0);
        expect(await swapping.allFiles(), [upload.path]);

        swapping.beforeCopy = () =>
            swapping.put(upload.path, Uint8List(photo.length + 101));
        await swapping.put(upload.path, photo);
        await expectLater(
          (await post.addMediaFromPresignedUpload(upload.token))
              .toMediaCollection('files'),
          throwsA(
            isA<FileCannotBeAdded>().having(
              (e) => e.message,
              'message',
              contains('greater than the maximum'),
            ),
          ),
        );
        expect(await mediaCount(), 0);
      });
    });

    test('the media goes to the disk of the upload only', () async {
      final app = await migrated();
      await app.run(() async {
        final s3 = Storage.fake('s3');
        final post = await gallery();
        final upload = await MediaLibrary.presignUpload(
          fileName: 'a.txt',
          size: 5,
          disk: 's3',
        );
        await s3.put(upload.path, 'hello');
        for (final (collection, disk) in [
          ('elsewhere', null),
          ('files', 'public'),
        ]) {
          await expectLater(
            (await post.addMediaFromPresignedUpload(upload.token))
                .toMediaCollection(collection, disk),
            throwsA(
              isA<FileCannotBeAdded>().having(
                (e) => e.message,
                'message',
                contains('disk `s3`'),
              ),
            ),
          );
        }
        expect(await mediaCount(), 0);
        // MEDIA_DISK is public; a collection without a disk takes the
        // upload's.
        final media = await (await post.addMediaFromPresignedUpload(
          upload.token,
        )).toMediaCollection('files');
        expect(media.disk, 's3');
      });
    });

    test(
      'a token that was changed, or signed with another key, is refused',
      () async {
        final app = await migrated();
        late PresignedMediaUpload upload;
        await app.run(() async {
          Storage.fake('s3');
          upload = await MediaLibrary.presignUpload(
            fileName: 'a.txt',
            size: 5,
            disk: 's3',
          );
          final post = await gallery();
          final [body, signature] = upload.token.split('.');
          // Signed, not encrypted: the client may read what it holds.
          final claims = jsonDecode(
            utf8.decode(base64Url.decode(body)),
          ) as Map<String, Object?>;
          expect(claims['path'], upload.path);
          expect(claims['size'], 5);
          final larger = base64Url.encode(
            utf8.encode(jsonEncode({...claims, 'size': 5000})),
          );
          final flipped = base64Url.decode(signature)..[0] ^= 1;
          for (final token in [
            '$larger.$signature',
            '$body.${base64Url.encode(flipped)}',
            '$body.',
            body,
            '$body.$signature.$signature',
            upload.token.substring(1),
            'not a token',
            '',
          ]) {
            await expectLater(
              post.addMediaFromPresignedUpload(token),
              throwsA(
                isA<InvalidUploadToken>().having(
                  (e) => e.message,
                  'message',
                  'The upload token is not valid.',
                ),
              ),
            );
          }
        });

        final other = await migrated({'APP_KEY': Encrypter.generateKey()});
        await other.run(() async {
          final post = await gallery();
          await expectLater(
            post.addMediaFromPresignedUpload(upload.token),
            throwsA(isA<InvalidUploadToken>()),
          );
        });

        final rotated = await migrated({
          'APP_KEY': Encrypter.generateKey(),
          'APP_PREVIOUS_KEYS': key,
        });
        await rotated.run(() async {
          final s3 = Storage.fake('s3');
          final post = await gallery();
          await s3.put(upload.path, 'hello');
          final media = await (await post.addMediaFromPresignedUpload(
            upload.token,
          )).toMediaCollection('files');
          expect(media.fileName, 'a.txt');
        });
      },
    );

    test('every field of the token is checked, even when signed', () async {
      final app = await migrated();
      await app.run(() async {
        final s3 = Storage.fake('s3');
        final post = await gallery();
        await s3.put('1/secret.pdf', 'secret');
        const uuid = '0b0e2c3e-8f3a-4c2b-9d7e-1a2b3c4d5e6f';
        final valid = {
          'purpose': 'daravel_medialibrary.presigned_upload',
          'uuid': uuid,
          'disk': 's3',
          'path': '_media_staging/$uuid/a.txt',
          'file_name': 'a.txt',
          'size': 5,
          'expires': Clock.now().millisecondsSinceEpoch ~/ 1000 + 60,
        };
        await s3.put('_media_staging/$uuid/a.txt', 'hello');
        Future<String> seal(Map<String, Object?> payload) async =>
            signedToken(payload, key);

        for (final forged in <Map<String, Object?>>[
          {...valid, 'purpose': 'something.else'},
          {...valid}..remove('purpose'),
          {...valid, 'path': '1/secret.pdf'},
          {...valid, 'uuid': '..', 'path': '_media_staging/../a.txt'},
          {
            ...valid,
            'file_name': '../../1/secret.pdf',
            'path': '_media_staging/$uuid/../../1/secret.pdf',
          },
          {...valid, 'size': '5'},
          {...valid, 'disk': 7},
          {...valid, 'expires': '9999999999'},
          {...valid, 'extra': 1},
        ]) {
          await expectLater(
            post.addMediaFromPresignedUpload(await seal(forged)),
            throwsA(isA<InvalidUploadToken>()),
            reason: '$forged',
          );
        }
        final media = await (await post.addMediaFromPresignedUpload(
          await seal(valid),
        )).toMediaCollection('files');
        expect(media.uuid, uuid);
        expect(await mediaCount(), 1);
      });
    });

    test('a ciphertext made with the application key is refused', () async {
      final app = await migrated();
      await app.run(() async {
        final s3 = Storage.fake('s3');
        final post = await gallery();
        const uuid = '0b0e2c3e-8f3a-4c2b-9d7e-1a2b3c4d5e6f';
        final valid = {
          'purpose': 'daravel_medialibrary.presigned_upload',
          'uuid': uuid,
          'disk': 's3',
          'path': '_media_staging/$uuid/a.txt',
          'file_name': 'a.txt',
          'size': 5,
          'expires': Clock.now().millisecondsSinceEpoch ~/ 1000 + 60,
        };
        await s3.put('_media_staging/$uuid/a.txt', 'hello');
        // What Crypt, a Laravel `encrypted:array` cast sharing the key, or
        // another use of the key would make of the same fields.
        for (final token in [
          await Crypt.encryptString(jsonEncode(valid)),
          await Crypt.encrypt(valid),
          signedToken(valid, key, label: 'another.use'),
          signedToken(valid, key, label: ''),
          rawKeyToken(valid, key),
        ]) {
          await expectLater(
            post.addMediaFromPresignedUpload(token),
            throwsA(isA<InvalidUploadToken>()),
          );
        }
        expect(await mediaCount(), 0);
      });
    });

    test('a token works until it expires, by the clock', () async {
      final app = await migrated();
      await app.run(() async {
        final s3 = Storage.fake('s3');
        final post = await gallery();
        final start = DateTime.utc(2030, 1, 2, 3, 4, 5);
        Clock.fake(start);
        final upload = await MediaLibrary.presignUpload(
          fileName: 'a.txt',
          size: 5,
          disk: 's3',
          expiresIn: const Duration(minutes: 10),
        );
        await s3.put(upload.path, 'hello');
        Clock.fake(start.add(const Duration(minutes: 10, seconds: 1)));
        await expectLater(
          post.addMediaFromPresignedUpload(upload.token),
          throwsA(
            isA<InvalidUploadToken>().having(
              (e) => e.message,
              'message',
              'The upload token has expired.',
            ),
          ),
        );
        Clock.fake(start.add(const Duration(minutes: 10)));
        final media = await (await post.addMediaFromPresignedUpload(
          upload.token,
        )).toMediaCollection('files');
        expect(media.size, 5);
      });
    });
  });

  test(
    'MEDIA_TEMPORARY_URL_DEFAULT_LIFETIME is read in minutes, at least 1',
    () {
      expect(
        MediaLibraryConfig.fromEnv(Env.fromMap({})).temporaryUrlDefaultLifetime,
        const Duration(minutes: 5),
      );
      final set = MediaLibraryConfig.fromEnv(
        Env.fromMap({'MEDIA_TEMPORARY_URL_DEFAULT_LIFETIME': '30'}),
      );
      expect(set.temporaryUrlDefaultLifetime, const Duration(minutes: 30));
      expect(set.toMap(), containsPair('temporary_url_default_lifetime', 30));
      expect(
        () => MediaLibraryConfig.fromEnv(
          Env.fromMap({'MEDIA_TEMPORARY_URL_DEFAULT_LIFETIME': '0'}),
        ),
        throwsA(isA<ConfigException>()),
      );
    },
  );

  group('Media.temporaryUrl', () {
    test("the disk's temporary URL of the file or a conversion", () async {
      final app = await migrated({'MEDIA_DISK': 's3'});
      await app.run(() async {
        Storage.fake('s3');
        final post = await gallery();
        final media = await post
            .addMediaFromBytes(jpeg(30, 30), fileName: 'p.jpg')
            .toMediaCollection('photos');
        final start = DateTime.utc(2030, 1, 2, 3, 4, 5);
        Clock.fake(start);
        final seconds = start.millisecondsSinceEpoch ~/ 1000;
        expect(
          media.temporaryUrl(),
          '/storage/s3/${media.id}/p.jpg?expiration=${seconds + 300}',
        );
        expect(
          media.temporaryUrl(
            expiration: start.add(const Duration(hours: 1)),
            conversion: 'thumb',
            responseContentDisposition: 'attachment',
          ),
          '/storage/s3/${media.id}/conversions/p-thumb.jpg'
          '?expiration=${seconds + 3600}',
        );
      });
    });

    test(
      'MEDIA_TEMPORARY_URL_DEFAULT_LIFETIME, and the conversions disk',
      () async {
        final app = await migrated({
          'MEDIA_DISK': 's3',
          'MEDIA_TEMPORARY_URL_DEFAULT_LIFETIME': '30',
        });
        await app.run(() async {
          Storage.fake('s3');
          Storage.fake('thumbs');
          final post = await gallery();
          final media = await post
              .addMediaFromBytes(jpeg(30, 30), fileName: 'p.jpg')
              .toMediaCollection('photos');
          media.setAttr('conversions_disk', 'thumbs');
          final start = DateTime.utc(2030);
          Clock.fake(start);
          final seconds = start.millisecondsSinceEpoch ~/ 1000;
          expect(
            media.temporaryUrl(conversion: 'thumb'),
            '/storage/thumbs/${media.id}/conversions/p-thumb.jpg'
            '?expiration=${seconds + 1800}',
          );
        });
      },
    );

    test('a disk without temporary URLs throws', () async {
      final app = await migrated();
      await app.run(() async {
        final post = await gallery();
        final media = await post
            .addMediaFromBytes(utf8.encode('hi'), fileName: 'a.txt')
            .toMediaCollection('files');
        expect(
          media.temporaryUrl,
          throwsA(
            isA<StorageException>().having(
              (e) => e.message,
              'message',
              'Disk [public] does not support temporary URLs.',
            ),
          ),
        );
      });
    });
  });
}

/// A disk with presigned forms that runs [beforeCopy] before a copy, as an
/// upload landing between the check of a file and its copy.
final class _SwappingDisk implements TemporaryUploadDisk {
  _SwappingDisk(this._inner);

  final MemoryDisk _inner;
  Future<void> Function()? beforeCopy;

  @override
  String get name => _inner.name;

  @override
  Future<void> copy(String from, String to) async {
    await beforeCopy?.call();
    await _inner.copy(from, to);
  }

  @override
  PresignedRequest temporaryUploadUrl(
    String path, {
    required DateTime expiration,
    String? contentType,
    int? contentLength,
  }) => _inner.temporaryUploadUrl(path, expiration: expiration);

  @override
  PresignedPost temporaryUploadForm(
    String path, {
    required DateTime expiration,
    int? maxSize,
    int minSize = 0,
    String? contentType,
    String? contentTypePrefix,
    String? visibility,
  }) => _inner.temporaryUploadForm(path, expiration: expiration);

  @override
  Future<void> put(String path, Object contents) => _inner.put(path, contents);
  @override
  Future<void> putStream(String path, Stream<List<int>> stream) =>
      _inner.putStream(path, stream);
  @override
  Future<void> append(String path, String contents) =>
      _inner.append(path, contents);
  @override
  Future<String> get(String path) => _inner.get(path);
  @override
  Future<Uint8List> getBytes(String path) => _inner.getBytes(path);
  @override
  Stream<List<int>> readStream(String path) => _inner.readStream(path);
  @override
  Future<bool> exists(String path) => _inner.exists(path);
  @override
  Future<bool> missing(String path) => _inner.missing(path);
  @override
  Future<bool> delete(Object paths) => _inner.delete(paths);
  @override
  Future<void> move(String from, String to) => _inner.move(from, to);
  @override
  Future<int> size(String path) => _inner.size(path);
  @override
  Future<DateTime> lastModified(String path) => _inner.lastModified(path);
  @override
  String url(String path) => _inner.url(path);
  @override
  Future<List<String>> files([String directory = '', bool recursive = false]) =>
      _inner.files(directory, recursive);
  @override
  Future<List<String>> allFiles([String directory = '']) =>
      _inner.allFiles(directory);
  @override
  Future<List<String>> directories([
    String directory = '',
    bool recursive = false,
  ]) => _inner.directories(directory, recursive);
  @override
  Future<void> makeDirectory(String path) => _inner.makeDirectory(path);
  @override
  Future<bool> deleteDirectory(String path) => _inner.deleteDirectory(path);
}
