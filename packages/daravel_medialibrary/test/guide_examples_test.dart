// The regions between `// #region name` and `// #endregion name` are copied
// into docs/guide/medialibrary.md and this package's README by
// `dart run tool/docs/generate.dart`: they compile and run here, so the
// guide never shows code that does not work.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel_medialibrary/daravel_medialibrary.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:image/image.dart' as img;
import 'package:test/test.dart';

// #region media-model
final class Post extends Model with InteractsWithMedia {
  static final ModelDefinition<Post> definition = ModelDefinition<Post>(
    table: 'posts',
    factory: Post.new,
    observers: [MediaObserver<Post>()],
    relations: {'media': InteractsWithMedia.mediaRelation},
  );

  @override
  ModelDefinition<Post> get modelDefinition => Post.definition;

  static ModelQuery<Post> query() => definition.query();
  static Future<Post> findOrFail(Object id) => query().findOrFail(id);

  @override
  void registerMediaCollections() {
    addMediaCollection('cover').singleFile();
    addMediaCollection('attachments')
        .acceptsMimeTypes(['application/pdf', 'image/jpeg', 'image/png']);
  }

  @override
  void registerMediaConversions([Media? media]) {
    addMediaConversion('thumb').fit(Fit.crop, 300, 200).nonQueued();
    addMediaConversion('preview').width(1200).performOnCollections(['cover']);
  }
}
// #endregion media-model

// #region media-add
// routes/api.dart
void apiRoutes(Router router) {
  router.post('/posts/{post}/cover', (request) async {
    final post = await Post.findOrFail(request.param<int>('post'));
    final data = await request.validate({'cover': Rules.required().image()});
    final media = await post
        .addMedia(data.file('cover'))
        .usingName('Cover')
        .withCustomProperties({'alt': 'The harbour at dawn'})
        .toMediaCollection('cover');
    return {'url': media.url(), 'thumb': media.url('thumb')};
  });
}
// #endregion media-add

// #region media-direct-upload
// routes/api.dart
void directUploadRoutes(Router router) {
  // 1. The client asks for a ticket for its file.
  router.post('/posts/{post}/uploads', (request) async {
    final data = await request.validate({
      'name': Rules.required().string().max(255),
      'size': Rules.required().integer().min(0),
    });
    final upload = await MediaLibrary.presignUpload(
      fileName: data.string('name'),
      size: data.integer('size'),
      disk: 's3',
    );
    return upload.toJson(); // method, url, fields, token, expires_at
  });

  // 2. It posts the file to the bucket with the form, then hands back the
  // token.
  router.post('/posts/{post}/attachments', (request) async {
    final post = await Post.findOrFail(request.param<int>('post'));
    final data = await request.validate({'token': Rules.required().string()});
    try {
      final media = await (await post.addMediaFromPresignedUpload(
        data.string('token'),
      )).toMediaCollection('attachments');
      return {'id': media.id, 'download': media.temporaryUrl()};
    } on FileCannotBeAdded catch (error) {
      // A token changed or expired, a file missing, too big, of a type
      // the collection refuses, or added already.
      return Response.json({'message': error.message}, status: 422);
    }
  });
}
// #endregion media-direct-upload

/// The guide's reading and deleting example; returns the cover's URL.
Future<String> readAndDelete(Post post, int mediaId) async {
  // #region media-read
  final cover = await post.getFirstMediaUrl('cover', 'thumb');
  for (final file in await post.getMedia('attachments')) {
    Log.info('${file.fileName} (${file.humanReadableSize}) ${file.url()}');
  }
  await post.clearMediaCollection('attachments');
  await post.deleteMedia(mediaId);
  // #endregion media-read
  return cover;
}

/// The guide's page of posts with their thumbs.
Future<List<String>> thumbs() async {
  // #region media-page
  final page = await Post.query().with_(['media']).paginate(perPage: 20);
  final thumbs = [
    for (final post in page.items)
      await post.getFirstMediaUrl('cover', 'thumb'),
  ];
  // #endregion media-page
  return thumbs;
}

final class CreatePosts extends Migration {
  const CreatePosts();

  @override
  String get name => '2026_01_01_000000_create_posts';

  @override
  Future<void> up(SchemaBuilder schema) => schema.create('posts', (table) {
    table.id();
    table.timestamps();
  });

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('posts');
}

Uint8List jpeg(int width, int height) {
  final image = img.Image(width: width, height: height);
  img.fill(image, color: img.ColorRgb8(20, 90, 160));
  return img.encodeJpg(image);
}

(int, int) sizeOf(List<int> bytes) {
  final image = img.decodeImage(Uint8List.fromList(bytes))!;
  return (image.width, image.height);
}

void main() {
  late Directory dir;
  late Application app;
  late TestClient client;

  File stored(String path) => File('${dir.path}/storage/app/public/$path');

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('daravel_media_guide_');
    app = Application.configure(basePath: dir.path)
        .withMediaLibrary()
        .withEnv({
          'APP_ENV': 'testing',
          'APP_URL': 'https://example.test',
          'DB_DATABASE': '${dir.path}/app.sqlite',
          'QUEUE_CONNECTION': 'sync',
          'APP_KEY': Encrypter.generateKey(),
          'LOG_CHANNEL': 'null', // Log.spy() reads the records
        })
        .withLogLevel(LogLevel.info)
        .withMigrations(const [
          CreatePosts(),
          CreateJobsTable(),
          CreateMediaTable(),
        ])
        .withModels([Post.definition])
        .withRouting(
          apiPrefix: '',
          api: (router) {
            apiRoutes(router);
            directUploadRoutes(router);
          },
        )
        .create();
    await app.boot();
    await app.run(() => App.make<Migrator>().run());
    client = TestClient(app);
  });

  tearDown(() async {
    await app.shutdown();
    dir.deleteSync(recursive: true);
  });

  Future<Post> post() => app.run(() => Post.query().create({}));

  group('adding a cover', () {
    Future<TestResponse> upload(Object id, UploadedFile cover) =>
        client.post('/posts/$id/cover', files: {'cover': cover});

    test('stores it with its name, alt text and conversions', () async {
      final id = (await post()).getAttr<int>('id');
      final response = await upload(
        id,
        UploadedFile.fromBytes(jpeg(1600, 900), name: 'harbour.jpg'),
      );
      response.assertOk();
      final media = await app.run(
        () async => (await Post.findOrFail(id)).getFirstMedia('cover'),
      );
      expect(media, isNotNull);
      media!;
      expect(response.json, {
        'url': 'https://example.test/storage/${media.id}/harbour.jpg',
        'thumb':
            'https://example.test/storage/${media.id}/conversions/harbour-thumb.jpg',
      });
      expect(media.name, 'Cover');
      expect(media.getCustomProperty('alt'), 'The harbour at dawn');
      // The thumb at once, the preview on the (sync) queue.
      expect(
        sizeOf(
          stored('${media.id}/conversions/harbour-thumb.jpg').readAsBytesSync(),
        ),
        (300, 200),
      );
      expect(
        sizeOf(
          stored('${media.id}/conversions/harbour-preview.jpg')
              .readAsBytesSync(),
        ),
        (1200, 675),
      );
    });

    test('a single-file collection keeps the last cover only', () async {
      final id = (await post()).getAttr<int>('id');
      for (final name in ['first.jpg', 'second.jpg']) {
        (await upload(
          id,
          UploadedFile.fromBytes(jpeg(40, 40), name: name),
        )).assertOk();
      }
      final names = await app.run(() async {
        final post = await Post.findOrFail(id);
        return [for (final m in await post.getMedia('cover')) m.fileName];
      });
      expect(names, ['second.jpg']);
    });

    test('answers 404 for an unknown post and 422 for a bad file', () async {
      (await upload(
        99,
        UploadedFile.fromBytes(jpeg(40, 40), name: 'a.jpg'),
      )).assertNotFound();
      final id = (await post()).getAttr<int>('id');
      (await client.post(
        '/posts/$id/cover',
        form: {},
      )).assertJsonValidationErrors(['cover']);
      (await upload(
        id,
        UploadedFile.fromBytes(utf8.encode('%PDF-1.4'), name: 'cover.pdf'),
      )).assertJsonValidationErrors(['cover']);
    });
  });

  test('a page of posts and their thumbs in two queries, three when the '
      'page is full', () async {
    await app.run(() async {
      for (var i = 0; i < 5; i++) {
        await (await Post.query().create({}))
            .addMediaFromBytes(jpeg(40, 40), fileName: 'cover$i.jpg')
            .toMediaCollection('cover');
      }
      final (urls, count, _) = await DB.withQueryCount(thumbs);
      // The page and its media: a first page that is not full needs no count.
      expect(count, 2);
      expect(urls, [
        for (var i = 0; i < 5; i++)
          'https://example.test/storage/${i + 1}/conversions/cover$i-thumb.jpg',
      ]);
      for (var i = 0; i < 15; i++) {
        await Post.query().create({});
      }
      final (_, full, _) = await DB.withQueryCount(thumbs);
      expect(full, 3);
    });
  });

  test(
    'a direct upload: a ticket, the file in the bucket, the token back',
    () async {
      final s3 = await app.run(() async => Storage.fake('s3'));
      final id = (await post()).getAttr<int>('id');
      final pdf = utf8.encode('%PDF-1.4 notes');
      final ticket = await client.post(
        '/posts/$id/uploads',
        json: {'name': 'notes.pdf', 'size': pdf.length},
      );
      ticket.assertOk();
      final fields = ticket.jsonMap['fields']! as Map<String, Object?>;
      // What the bucket would do with the form.
      await s3.put(fields['key']! as String, pdf);

      final added = await client.post(
        '/posts/$id/attachments',
        json: {'token': ticket.jsonMap['token']},
      );
      added.assertOk();
      final mediaId = added.jsonMap['id']! as int;
      expect(
        added.jsonMap['download'],
        startsWith('/storage/s3/$mediaId/notes.pdf?expiration='),
      );
      expect(await s3.get('$mediaId/notes.pdf'), '%PDF-1.4 notes');
      // Once only.
      (await client.post(
        '/posts/$id/attachments',
        json: {'token': ticket.jsonMap['token']},
      )).assertStatus(422).assertJson({
        'message': 'The upload was already added.',
      });
    },
  );

  test('reading and deleting', () async {
    await app.run(() async {
      final log = Log.spy();
      final post = await Post.query().create({});
      final cover = await post
          .addMediaFromBytes(jpeg(600, 400), fileName: 'cover.jpg')
          .toMediaCollection('cover');
      await post
          .addMediaFromBytes(utf8.encode('%PDF-1.4'), fileName: 'notes.pdf')
          .toMediaCollection('attachments');
      await post
          .addMediaFromBytes(jpeg(10, 10), fileName: 'map.jpg')
          .toMediaCollection('attachments');

      final url = await readAndDelete(post, cover.id);

      expect(
        url,
        'https://example.test/storage/${cover.id}/conversions/cover-thumb.jpg',
      );
      expect(
        [for (final r in log.records) r.message],
        [
          'notes.pdf (8 B) https://example.test/storage/2/notes.pdf',
          matches(RegExp(r'^map\.jpg \(\d+ B\) .*/storage/3/map\.jpg$')),
        ],
      );
      expect(await post.getMedia('attachments'), isEmpty);
      expect(await post.getMedia('cover'), isEmpty);
      expect(stored('${cover.id}/cover.jpg').existsSync(), isFalse);
      // An empty collection gives '' without a fallback URL.
      expect(await post.getFirstMediaUrl('cover', 'thumb'), '');
    });
  });
}
