import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel_medialibrary/src/loaded_media.dart';
import 'package:daravel_medialibrary/commands.dart';
import 'package:daravel_medialibrary/daravel_medialibrary.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:image/image.dart' as img;
import 'package:test/test.dart';

/// Notes each statement that reads `media`.
final class _Reads extends ServiceProvider {
  const _Reads(this.reads);

  final List<String> reads;

  @override
  void boot(Container container) =>
      container.make<DatabaseManager>().listen((query) {
        final sql = query.sql.toLowerCase();
        if (sql.startsWith('select') && sql.contains('from "media"')) {
          reads.add(sql);
        }
      });
}

/// Spatie's README model: an avatar, documents, a thumb now and a preview
/// on the queue.
final class Post extends Model with InteractsWithMedia {
  static final ModelDefinition<Post> definition = ModelDefinition<Post>(
    table: 'posts',
    factory: Post.new,
    fillable: ['title'],
    observers: [MediaObserver<Post>()],
  );

  @override
  ModelDefinition<Post> get modelDefinition => Post.definition;

  int get id => getAttr<num>('id').toInt();

  @override
  void registerMediaCollections() {
    addMediaCollection('avatars').singleFile().useFallbackUrl('/avatar.png');
    addMediaCollection('documents').acceptsMimeTypes(['application/pdf']);
  }

  @override
  void registerMediaConversions([Media? media]) {
    addMediaConversion('thumb').fit(Fit.crop, 100, 100).nonQueued();
    addMediaConversion('preview').width(300).performOnCollections(['default']);
  }
}

/// Keeps a paid draft, whatever deletes it.
final class DraftGuard extends ModelObserver<Draft> {
  const DraftGuard();

  @override
  Future<bool?> deleting(Draft model) async =>
      model.getAttr<String>('title') == 'paid' ? false : null;
}

/// Soft deletes: its media stay until a force delete.
final class Draft extends Model with InteractsWithMedia {
  static final ModelDefinition<Draft> definition = ModelDefinition<Draft>(
    table: 'drafts',
    factory: Draft.new,
    fillable: ['title'],
    softDeletes: true,
    observers: [const DraftGuard(), MediaObserver<Draft>()],
  );

  @override
  ModelDefinition<Draft> get modelDefinition => Draft.definition;
}

final class CreateTables extends Migration {
  const CreateTables();

  @override
  String get name => '2026_01_01_000000_create_test_tables';

  @override
  Future<void> up(SchemaBuilder schema) async {
    await schema.create('posts', (table) {
      table.id();
      table.string('title');
      table.timestamps();
    });
    await schema.create('drafts', (table) {
      table.id();
      table.string('title');
      table.timestamps();
      table.softDeletes();
    });
  }

  @override
  Future<void> down(SchemaBuilder schema) async {
    await schema.dropIfExists('drafts');
    await schema.dropIfExists('posts');
  }
}

Uint8List jpeg(int width, int height) {
  final image = img.Image(width: width, height: height);
  img.fill(image, color: img.ColorRgb8(200, 30, 30));
  return img.encodeJpg(image);
}

(int, int) sizeOf(List<int> bytes) {
  final image = img.decodeImage(Uint8List.fromList(bytes))!;
  return (image.width, image.height);
}

void main() {
  late Directory dir;
  final apps = <Application>[];

  Map<String, String> env([Map<String, String> extra = const {}]) => {
    'APP_ENV': 'testing',
    'APP_URL': 'https://example.test',
    'LOG_LEVEL': 'error',
    'DB_DATABASE': '${dir.path}/app.sqlite',
    'QUEUE_CONNECTION': 'sync',
    ...extra,
  };

  Application build([Map<String, String> extra = const {}]) =>
      Application.configure(basePath: dir.path)
          .withMediaLibrary()
          .withEnv(env(extra))
          .withMigrations(const [
            CreateTables(),
            CreateJobsTable(),
            CreateMediaTable(),
          ])
          .withModels([Post.definition, Draft.definition])
          .create();

  Future<Application> migrated([Map<String, String> extra = const {}]) async {
    final app = build(extra);
    await app.boot();
    apps.add(app);
    await app.run(() => App.make<Migrator>().run());
    return app;
  }

  File stored(String path) => File('${dir.path}/storage/app/public/$path');

  Directory folder(String path) =>
      Directory('${dir.path}/storage/app/public/$path');

  setUp(() => dir = Directory.systemTemp.createTempSync('daravel_media_'));

  tearDown(() async {
    for (final app in apps) {
      await app.shutdown();
    }
    apps.clear();
    dir.deleteSync(recursive: true);
  });

  test('a file in Spatie\'s row and layout, its conversions', () async {
    final app = await migrated();
    await app.run(() async {
      final post = await Post.definition.query().create({'title': 'Hello'});
      final media = await post
          .addMedia(
            UploadedFile.fromBytes(jpeg(600, 400), name: 'my photo#1.JPG'),
          )
          .withCustomProperties({'alt': 'A red square'})
          .toMediaCollection();

      final row = await DB.table('media').where('id', media.id).first();
      expect(row!['model_type'], r'App\Models\Post');
      expect(row['model_id'], post.id);
      expect(row['collection_name'], 'default');
      expect(row['name'], 'my photo#1');
      expect(row['file_name'], 'my-photo-1.JPG');
      expect(row['mime_type'], 'image/jpeg');
      expect(row['disk'], 'public');
      expect(row['conversions_disk'], 'public');
      expect(row['order_column'], 1);
      expect(row['manipulations'], '[]');
      expect(row['responsive_images'], '[]');
      expect(jsonDecode(row['custom_properties']! as String), {
        'alt': 'A red square',
      });
      expect(jsonDecode(row['generated_conversions']! as String), {
        'thumb': true,
        'preview': true,
      });
      expect(row['uuid'], hasLength(36));

      expect(stored('${media.id}/my-photo-1.JPG').existsSync(), isTrue);
      expect(
        sizeOf(
          stored('${media.id}/conversions/my-photo-1-thumb.jpg')
              .readAsBytesSync(),
        ),
        (100, 100),
      );
      expect(
        sizeOf(
          stored('${media.id}/conversions/my-photo-1-preview.jpg')
              .readAsBytesSync(),
        ),
        (300, 200),
      );
      expect(
        media.url(),
        'https://example.test/storage/${media.id}/my-photo-1.JPG',
      );
      expect(
        await post.getFirstMediaUrl('default', 'thumb'),
        'https://example.test/storage/${media.id}/conversions/my-photo-1-thumb.jpg',
      );
      expect(media.humanReadableSize, endsWith('KB'));
      expect(media.getCustomProperty('alt'), 'A red square');
      expect(media.toJson()['preview_url'], contains('preview'));
    });
  });

  test('a media on a disk without public URLs is JSON all the same', () async {
    final app = await migrated({'MEDIA_DISK': 'local'});
    await app.run(() async {
      final post = await Post.definition.query().create({'title': 'P'});
      final media = await post
          .addMediaFromBytes(jpeg(60, 40), fileName: 'p.jpg')
          .toMediaCollection();
      expect(media.hasGeneratedConversion('preview'), isTrue);
      final json = media.toJson();
      expect(json['file_name'], 'p.jpg');
      expect((json['original_url'], json['preview_url']), ('', ''));
      expect(media.url, throwsA(isA<StorageException>()));
    });
  });

  test('the job of queued conversions has the time that they have', () async {
    for (final (seconds, limit) in [
      (null, const Duration(minutes: 3)),
      ('300', const Duration(minutes: 6)),
      ('0', const Duration(hours: 1)),
    ]) {
      final app = build({'MEDIA_CONVERSION_TIMEOUT': ?seconds});
      await app.boot();
      apps.add(app);
      await app.run(() {
        expect(PerformConversionsJob(1).timeout, limit, reason: seconds);
      });
    }
  });

  test('queued conversions wait for the worker', () async {
    final app = await migrated({'QUEUE_CONNECTION': 'database'});
    await app.run(() async {
      final post = await Post.definition.query().create({'title': 'Q'});
      final media = await post
          .addMediaFromBytes(jpeg(600, 400), fileName: 'q.jpg')
          .toMediaCollection();
      expect(media.generatedConversions, {'thumb': true});
      expect(await DB.table('jobs').count(), 1);
      await QueueWorker(Queue.manager)
          .run(const WorkerOptions(stopWhenEmpty: true));
      final fresh = (await Media.query().whereKey(media.id).first())!;
      expect(fresh.generatedConversions, {'thumb': true, 'preview': true});
      expect(
        stored('${media.id}/conversions/q-preview.jpg').existsSync(),
        isTrue,
      );
    });
  });

  test('a conversion that cannot be made fails its job once, not three '
      'times', () async {
    final app = await migrated({'QUEUE_CONNECTION': 'database'});
    await app.run(() async {
      final post = await Post.definition.query().create({'title': 'R'});
      final media = await post
          .addMediaFromBytes(jpeg(600, 400), fileName: 'r.jpg')
          .toMediaCollection();
      expect(await DB.table('jobs').count(), 1);
      // The stored original is no image any more when the queued
      // conversion runs.
      stored('${media.id}/r.jpg').writeAsStringSync('not an image');
      var tries = 0;
      await QueueWorker(Queue.manager)
          .run(WorkerOptions(stopWhenEmpty: true, onReserved: (_) => tries++));
      expect(tries, 1, reason: 'not released again');
      expect(await DB.table('jobs').count(), 0);
      expect(await DB.table('failed_jobs').count(), 1);
    });
  });

  test('the image limits are read from MEDIA_MAX_IMAGE_PIXELS, '
      'MEDIA_MAX_IMAGE_FRAMES and MEDIA_MAX_CONCURRENT_CONVERSIONS', () {
    final defaults = MediaLibraryConfig.fromEnv(Env.fromMap(const {}));
    expect(defaults.maxImagePixels, 40000000);
    expect(defaults.maxImageFrames, 1000);
    expect(defaults.maxConcurrentConversions, 2);
    final set = MediaLibraryConfig.fromEnv(
      Env.fromMap(const {
        'MEDIA_MAX_IMAGE_PIXELS': '50000',
        'MEDIA_MAX_IMAGE_FRAMES': '3',
        'MEDIA_MAX_CONCURRENT_CONVERSIONS': '1',
      }),
    );
    expect(set.maxImagePixels, 50000);
    expect(set.maxImageFrames, 3);
    expect(set.maxConcurrentConversions, 1);
    expect(set.toMap(), {
      ...defaults.toMap(),
      'max_image_pixels': 50000,
      'max_image_frames': 3,
      'max_concurrent_conversions': 1,
    });
    for (final key in [
      'MEDIA_MAX_IMAGE_PIXELS',
      'MEDIA_MAX_IMAGE_FRAMES',
      'MEDIA_MAX_CONCURRENT_CONVERSIONS',
    ]) {
      expect(
        () => MediaLibraryConfig.fromEnv(Env.fromMap({key: '0'})),
        throwsA(
          isA<ConfigException>().having(
            (e) => e.message,
            'message',
            contains(key),
          ),
        ),
        reason: key,
      );
    }
  });

  test('an image past MEDIA_MAX_IMAGE_PIXELS is stored without '
      'conversions', () async {
    final app = await migrated({'MEDIA_MAX_IMAGE_PIXELS': '4000000'});
    await app.run(() async {
      final post = await Post.definition.query().create({'title': 'L'});
      // 3 000 x 2 000 is 6 million pixels. As with any conversion that
      // fails, the add fails and the original stays stored.
      await expectLater(
        post
            .addMediaFromBytes(jpeg(3000, 2000), fileName: 'big.jpg')
            .toMediaCollection(),
        throwsA(isA<ImageTooLargeException>()),
      );
      final refused = (await Media.query().first())!;
      expect(stored('${refused.id}/big.jpg').existsSync(), isTrue);
      expect(refused.generatedConversions, isEmpty);
      expect(folder('${refused.id}/conversions').existsSync(), isFalse);
    });
  });

  test('an animation past MEDIA_MAX_IMAGE_FRAMES is stored without '
      'conversions', () async {
    final app = await migrated({'MEDIA_MAX_IMAGE_FRAMES': '2'});
    await app.run(() async {
      final post = await Post.definition.query().create({'title': 'F'});
      final animation = img.Image(width: 20, height: 20)
        ..addFrame(img.Image(width: 20, height: 20))
        ..addFrame(img.Image(width: 20, height: 20));
      await expectLater(
        post
            .addMediaFromBytes(img.encodeGif(animation), fileName: 'a.gif')
            .toMediaCollection(),
        throwsA(
          isA<ImageTooLargeException>().having(
            (e) => e.message,
            'message',
            contains('MEDIA_MAX_IMAGE_FRAMES'),
          ),
        ),
      );
      final refused = (await Media.query().first())!;
      expect(stored('${refused.id}/a.gif').existsSync(), isTrue);
      expect(refused.generatedConversions, isEmpty);
    });
  });

  test('conversions run MEDIA_MAX_CONCURRENT_CONVERSIONS at a time', () async {
    final app = await migrated({'MEDIA_MAX_CONCURRENT_CONVERSIONS': '1'});
    await app.run(() async {
      final post = await Post.definition.query().create({'title': 'C'});
      var most = 0;
      final sampler = Timer.periodic(const Duration(milliseconds: 1), (_) {
        if (activeImageConversions > most) {
          most = activeImageConversions;
        }
      });
      try {
        final added = await Future.wait([
          for (var i = 0; i < 4; i++)
            post
                .addMediaFromBytes(jpeg(2000, 2000), fileName: 'ok$i.jpg')
                .toMediaCollection(),
        ]);
        for (final media in added) {
          expect(media.generatedConversions, {'thumb': true, 'preview': true});
        }
      } finally {
        sampler.cancel();
      }
      expect(most, 1);
    });
  });

  test('single file collections, accepted types, file names, size', () async {
    final app = await migrated({'MEDIA_MAX_FILE_SIZE': '200000'});
    await app.run(() async {
      final post = await Post.definition.query().create({'title': 'A'});
      expect(await post.getFirstMediaUrl('avatars'), '/avatar.png');
      final first = await post
          .addMediaFromBytes(jpeg(50, 50), fileName: 'a.jpg')
          .toMediaCollection('avatars');
      final second = await post
          .addMediaFromBytes(jpeg(50, 50), fileName: 'b.jpg')
          .toMediaCollection('avatars');
      expect((await post.getMedia('avatars')).map((m) => m.id), [second.id]);
      expect(folder('${first.id}').existsSync(), isFalse);
      expect(second.orderColumn, 2);

      await expectLater(
        post
            .addMediaFromBytes(utf8.encode('plain'), fileName: 'notes.txt')
            .toMediaCollection('documents'),
        throwsA(isA<FileCannotBeAdded>()),
      );
      await expectLater(
        post
            .addMediaFromBytes(jpeg(10, 10), fileName: 'shell.php.jpg')
            .toMediaCollection(),
        throwsA(isA<FileCannotBeAdded>()),
      );
      await expectLater(
        post
            .addMediaFromBytes(Uint8List(300000), fileName: 'big.bin')
            .toMediaCollection(),
        throwsA(isA<FileCannotBeAdded>()),
      );
      expect(await Media.query().count(), 1);
    });
  });

  test('media go with their model, unless preserved or soft deleted', () async {
    final app = await migrated();
    await app.run(() async {
      final post = await Post.definition.query().create({'title': 'D'});
      final media = await post
          .addMediaFromBytes(jpeg(20, 20), fileName: 'd.jpg')
          .toMediaCollection();
      await post.delete();
      expect(await Media.query().count(), 0);
      expect(folder('${media.id}').existsSync(), isFalse);

      final kept = await Post.definition.query().create({'title': 'K'});
      await kept
          .addMediaFromBytes(jpeg(20, 20), fileName: 'k.jpg')
          .toMediaCollection();
      await kept.deletePreservingMedia();
      expect(await Media.query().count(), 1);

      final draft = await Draft.definition.query().create({'title': 'S'});
      await draft
          .addMediaFromBytes(utf8.encode('%PDF-1.4'), fileName: 's.pdf')
          .toMediaCollection();
      await draft.delete();
      expect(await Media.query().count(), 2);
      await draft.forceDelete();
      expect(await Media.query().count(), 1);
    });
  });

  test('a forceDelete() that an observer before it cancels leaves the media '
      'where they are', () async {
    final app = await migrated();
    await app.run(() async {
      final draft = await Draft.definition.query().create({'title': 'paid'});
      final media = await draft
          .addMediaFromBytes(utf8.encode('%PDF-1.4'), fileName: 'p.pdf')
          .toMediaCollection();
      expect(await draft.forceDelete(), isFalse);
      expect(await Draft.definition.query().count(), 1);
      expect(await Media.query().count(), 1);
      expect(folder('${media.id}').existsSync(), isTrue);

      await draft.update({'title': 'free'});
      expect(await draft.forceDelete(), isTrue);
      expect(await Media.query().count(), 0);
      expect(folder('${media.id}').existsSync(), isFalse);
    });
  });

  test('forceDelete() of a media, or of a model without soft deletes, takes '
      'the files along', () async {
    final app = await migrated();
    await app.run(() async {
      final post = await Post.definition.query().create({'title': 'F'});
      final one = await post
          .addMediaFromBytes(jpeg(20, 20), fileName: 'one.jpg')
          .toMediaCollection();
      final two = await post
          .addMediaFromBytes(jpeg(20, 20), fileName: 'two.jpg')
          .toMediaCollection();
      expect(await one.forceDelete(), isTrue);
      expect(folder('${one.id}').existsSync(), isFalse);
      expect(folder('${two.id}').existsSync(), isTrue);

      expect(await post.forceDelete(), isTrue);
      expect(await Media.query().count(), 0);
      expect(folder('${two.id}').existsSync(), isFalse);
    });
  });

  test('a model or media whose key was changed and not saved deletes the '
      'media and files of the row it deletes', () async {
    final app = await migrated();
    await app.run(() async {
      final first = await Post.definition.query().create({'title': 'A'});
      final second = await Post.definition.query().create({'title': 'B'});
      final a = await first
          .addMediaFromBytes(jpeg(20, 20), fileName: 'a.jpg')
          .toMediaCollection();
      final b = await second
          .addMediaFromBytes(jpeg(20, 20), fileName: 'b.jpg')
          .toMediaCollection();

      first.setAttr('id', second.key);
      await first.delete();
      expect(await Media.query().where('id', a.id).first(), isNull);
      expect(folder('${a.id}').existsSync(), isFalse);
      expect(await Media.query().where('id', b.id).first(), isNotNull);
      expect(folder('${b.id}').existsSync(), isTrue);

      final third = await Post.definition.query().create({'title': 'C'});
      final c = await third
          .addMediaFromBytes(jpeg(20, 20), fileName: 'c.jpg')
          .toMediaCollection();
      final cId = c.id;
      c.setAttr('id', b.id);
      await c.delete();
      expect(await Media.query().where('id', cId).first(), isNull);
      expect(folder('$cId').existsSync(), isFalse);
      expect(await Media.query().where('id', b.id).first(), isNotNull);
      expect(folder('${b.id}').existsSync(), isTrue);
    });
  });

  test('loaded media whose key was changed and not saved: what is kept and '
      'what is forgotten go by the row each was read as', () async {
    final app = await migrated();
    await app.run(() async {
      final post = await Post.definition.query().create({'title': 'L'});
      final one = await post
          .addMediaFromBytes(jpeg(20, 20), fileName: 'one.jpg')
          .toMediaCollection();
      final two = await post
          .addMediaFromBytes(jpeg(20, 20), fileName: 'two.jpg')
          .toMediaCollection();
      final loaded = await post.media().get();
      post.setRelation('media', ModelCollection<Media>(loaded));
      final changed = loaded.firstWhere((m) => m.id == one.id)
        ..setAttr('id', two.id);

      await post.clearMediaCollectionExcept('default', [changed]);
      expect(await Media.query().where('id', one.id).first(), isNotNull);
      expect(await Media.query().where('id', two.id).first(), isNull);
      expect(await post.hasMedia(), isTrue);

      await post.deleteAllMedia();
      expect(await Media.query().where('model_id', post.key).count(), 0);
      expect(await post.hasMedia(), isFalse);

      // Cleared by collection, and a new media that takes the changed id.
      final three = await post
          .addMediaFromBytes(jpeg(20, 20), fileName: 'three.jpg')
          .toMediaCollection();
      final reread = await post.media().get();
      post.setRelation('media', ModelCollection<Media>(reread));
      reread.single.setAttr('id', (three.id) + 1);
      final four = await post
          .addMediaFromBytes(jpeg(20, 20), fileName: 'four.jpg')
          .toMediaCollection();
      // A loaded media saved as text: forgetting the deleted ones skips it.
      final held = loadedMedia(post)!;
      final odd = (await post.media().get()).first;
      post.setRelation('media', ModelCollection<Media>([odd]));
      odd.setAttr('id', '${odd.id}');
      await odd.save();
      forgetLoadedMedia(post, {four.id});
      expect(loadedMedia(post), [odd]);
      // Adding a media beside it keeps it too, and is not refused.
      final five = await post
          .addMediaFromBytes(jpeg(20, 20), fileName: 'five.jpg')
          .toMediaCollection();
      expect(loadedMedia(post), [odd, five]);
      await five.delete();
      post.setRelation('media', ModelCollection<Media>(held));
      expect(four.id, three.id + 1);
      expect((await post.getMedia()).length, 2);
      await post.clearMediaCollection();
      expect(await Media.query().where('model_id', post.key).count(), 0);
      expect(await post.hasMedia(), isFalse);
    });
  });

  test('an owner whose key was changed and not saved reads its media by '
      'the key it holds, as relations do', () async {
    final app = await migrated();
    await app.run(() async {
      final a = await Post.definition.query().create({'title': 'A'});
      final b = await Post.definition.query().create({'title': 'B'});
      await a
          .addMediaFromBytes(jpeg(20, 20), fileName: 'a.jpg')
          .toMediaCollection();
      final fileB = await b
          .addMediaFromBytes(jpeg(20, 20), fileName: 'b.jpg')
          .toMediaCollection();
      a.setAttr('id', b.key);
      expect([for (final m in await a.media().get()) m.id], [fileB.id]);
      expect([for (final m in await a.getMedia()) m.id], [fileB.id]);
    });
  });

  test('a media whose saved id is not a whole number is not deleted: its '
      'files and every other media stay', () async {
    final app = await migrated();
    await app.run(() async {
      final post = await Post.definition.query().create({'title': 'N'});
      final second = await post
          .addMediaFromBytes(jpeg(20, 20), fileName: 'two.jpg')
          .toMediaCollection();
      folder('invoices').createSync(recursive: true);
      for (final id in <Object>[
        'invoices',
        second.id + 0.5,
        1e20,
        // Text that is not an integer's own: refused as well.
        '0${second.id}',
        '+${second.id}',
        '${second.id}.5',
        '1e20',
      ]) {
        final ghost = await post
            .addMediaFromBytes(jpeg(20, 20), fileName: 'ghost.jpg')
            .toMediaCollection();
        // Removed by another query: the save matches no row, and the model
        // does not take the key.
        final row = {...ghost.attributes};
        await Media.query().where('id', ghost.id).delete();
        ghost.setAttr('id', id);
        await expectLater(
          ghost.save(),
          throwsA(isA<ModelNotFoundException>()),
          reason: '$id',
        );
        // One that was read with it all the same.
        final read = Media.definition.hydrate({...row, 'id': id});
        await expectLater(read.delete(), throwsStateError, reason: '$id');
      }
      expect(folder('invoices').existsSync(), isTrue);
      expect(folder('${second.id}').existsSync(), isTrue);
      // The text of its own id is no change (`"2"` and `2` are equivalent),
      // so nothing is written and it is still saved as the integer.
      final text = (await Media.query().where('id', second.id).first())!;
      text.setAttr('id', '${second.id}');
      expect(text.isDirty('id'), isFalse);
      await text.save();
      expect(text.keyForSaveQuery, second.id);
      expect(savedMediaId(text), second.id);
      expect(await text.delete(), isTrue);
      expect(await Media.query().where('id', second.id).first(), isNull);
      expect(folder('${second.id}').existsSync(), isFalse);
      expect(folder('invoices').existsSync(), isTrue);

      // Saved as the text of another integer: that is its row.
      final moved = await post
          .addMediaFromBytes(jpeg(20, 20), fileName: 'moved.jpg')
          .toMediaCollection();
      moved.setAttr('id', '977');
      await moved.save();
      expect(moved.keyForSaveQuery, '977');
      expect(savedMediaId(moved), 977);
      expect(await moved.delete(), isTrue);
      expect(await Media.query().where('id', 977).first(), isNull);
    });
  });

  test('media:regenerate and media:clean', () async {
    final app = await migrated();
    late Media media;
    await app.run(() async {
      final post = await Post.definition.query().create({'title': 'R'});
      media = await post
          .addMediaFromBytes(jpeg(600, 400), fileName: 'r.jpg')
          .toMediaCollection();
    });
    final thumb = stored('${media.id}/conversions/r-thumb.jpg')..deleteSync();
    stored('${media.id}/conversions/r-old.jpg').writeAsBytesSync([1]);
    stored('999/orphan.jpg')
      ..parent.createSync(recursive: true)
      ..writeAsBytesSync([1])
      ..setLastModifiedSync(DateTime.now().subtract(const Duration(hours: 2)));

    Future<int?> dartisan(List<String> args) =>
        DartisanRunner(build, commands: mediaLibraryCommands).run(args);

    expect(await dartisan(['media:regenerate', '--only-missing']), 0);
    expect(thumb.existsSync(), isTrue);
    expect(await dartisan(['media:clean', '--dry-run']), 0);
    expect(folder('999').existsSync(), isTrue);
    expect(await dartisan(['media:clean']), 0);
    expect(folder('999').existsSync(), isFalse);
    expect(stored('${media.id}/conversions/r-old.jpg').existsSync(), isFalse);
    expect(thumb.existsSync(), isTrue);
  });

  // A library of a million files is a million rows.
  test('media:regenerate and media:clean read the rows in parts', () async {
    final app = await migrated();
    late Media media;
    await app.run(() async {
      final post = await Post.definition.query().create({'title': 'R'});
      media = await post
          .addMediaFromBytes(jpeg(60, 40), fileName: 'r.jpg')
          .toMediaCollection();
      final row = (await DB.table('media').first())!..remove('uuid');
      // Of a post that is gone, so that nothing is asked of the disk for them.
      for (var part = 0; part < 6; part++) {
        await DB.table('media').insert([
          for (var i = 1; i <= 100; i++)
            {...row, 'id': 1000 + part * 100 + i, 'model_id': 77},
        ]);
      }
    });
    for (final id in [1001, 1600, 1601]) {
      stored('$id/r.jpg')
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync([1])
        ..setLastModifiedSync(
          DateTime.now().subtract(const Duration(hours: 2)),
        );
    }

    final reads = <String>[];
    Future<int?> dartisan(List<String> args) => DartisanRunner(
      () =>
          Application.configure(basePath: dir.path)
              .withMediaLibrary()
              .withEnv(env(const {}))
              .withModels([Post.definition])
              .withProviders([_Reads(reads)])
              .create(),
      commands: mediaLibraryCommands,
    ).run(args);

    expect(await dartisan(['media:regenerate', '--ids=${media.id}']), 0);
    expect(reads, isNotEmpty);
    expect(reads, everyElement(contains('limit')));
    reads.clear();
    expect(await dartisan(['media:clean']), 0);
    expect(reads, hasLength(greaterThan(2)));
    expect(reads, everyElement(anyOf(contains('limit'), contains('"id" in'))));
    expect(folder('${media.id}').existsSync(), isTrue);
    expect(folder('1001').existsSync(), isTrue);
    expect(folder('1600').existsSync(), isTrue);
    expect(folder('1601').existsSync(), isFalse, reason: 'no row has it');
  });

  group('images', () {
    Map<String, List<Object?>> run(Conversion conversion) =>
        conversion.manipulations;

    (int, int) convert(Conversion conversion, int width, int height) =>
        sizeOf(convertImageSync(jpeg(width, height), run(conversion)));

    test('width and height apply one after the other, as Spatie', () {
      expect(convert(Conversion('a').width(200), 1000, 500), (200, 100));
      expect(convert(Conversion('a').height(100), 1000, 500), (200, 100));
      expect(convert(Conversion('a').width(200).height(200), 1000, 500), (
        400,
        200,
      ));
    });

    test('fit modes', () {
      Conversion fit(Fit f) => Conversion('f').fit(f, 300, 300);
      expect(convert(fit(Fit.contain), 600, 400), (300, 200));
      expect(convert(fit(Fit.contain), 150, 100), (300, 200));
      expect(convert(fit(Fit.max), 150, 100), (150, 100));
      expect(convert(fit(Fit.fill), 600, 400), (300, 300));
      expect(convert(fit(Fit.stretch), 600, 400), (300, 300));
      expect(convert(fit(Fit.crop), 600, 400), (300, 300));
      expect(convert(fit(Fit.fillMax), 150, 100), (300, 300));
      expect(
        convert(Conversion('c').crop(100, 50, CropPosition.topLeft), 600, 400),
        (100, 50),
      );
    });

    test('formats and file names', () {
      final png = Conversion('p').format(ImageFormat.png);
      expect(png.fileName('photo.jpg'), 'photo-p.png');
      expect(
        img.decodePng(convertImageSync(jpeg(10, 10), png.manipulations)),
        isNotNull,
      );
      expect(Conversion('t').fileName('scan.webp'), 'scan-t.jpg');
      expect(
        Conversion('k').keepOriginalImageFormat().fileName('a.png'),
        'a-k.png',
      );
      expect(
        () =>
            convertImageSync(Uint8List.fromList([1, 2, 3]), png.manipulations),
        throwsA(isA<ImageConversionException>()),
      );
    });
  });

  test('sizes read as Spatie prints them', () {
    expect(humanReadableFileSize(0), '0 B');
    expect(humanReadableFileSize(1000), '1000 B');
    expect(humanReadableFileSize(1536), '1.5 KB');
    expect(humanReadableFileSize(10 * 1024 * 1024), '10 MB');
    expect(sanitizeFileName('a\u0000b c#d/e\\f.jpg'), 'ab-c-d-e-f.jpg');
  });

  test('the name of a media is that of its file, without a NUL', () async {
    // PostgreSQL stores no NUL. The rest stays, as in Spatie: a zero-width
    // joiner belongs to many an emoji and to Persian words.
    final app = await migrated();
    await app.run(() async {
      final post = await Post.definition.query().create({'title': 'Names'});
      for (final (file, name) in [
        ('a\x00b c.txt', 'ab c'),
        (
          '\u0645\u06CC\u200C\u062E\u0648\u0627.txt',
          '\u0645\u06CC\u200C\u062E\u0648\u0627',
        ),
        ('👨\u200D👩\u200D👧.txt', '👨\u200D👩\u200D👧'),
      ]) {
        final media = await post
            .addMediaFromBytes(utf8.encode('hello'), fileName: file)
            .toMediaCollection();
        expect((await Media.query().findOrFail(media.id)).name, name);
      }
    });
  });
}
