import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel_medialibrary/daravel_medialibrary.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:image/image.dart' as img;
import 'package:test/test.dart';

/// What `generated_conversions` says after conversions that fail, or that two
/// workers make at the same time, and the names of their files. On SQLite, and
/// with `DARAVEL_TEST_PG` and `DARAVEL_TEST_MYSQL` on those servers: they drop
/// and create the tables `scans` and `media`.
void main() {
  final pg = Platform.environment['DARAVEL_TEST_PG'];
  final mysql = Platform.environment['DARAVEL_TEST_MYSQL'];
  tearDownAll(Concurrency.shutdown);
  group('SQLite', () => _tests((dir) => {'DB_DATABASE': '$dir/app.sqlite'}));
  group(
    'PostgreSQL',
    () => _tests((_) => {'DB_CONNECTION': 'pgsql', 'DB_URL': pg!}),
    skip: pg == null ? 'no PostgreSQL server given' : false,
  );
  group('MySQL', () {
    _tests((_) {
      final uri = Uri.parse(mysql!);
      final user = uri.userInfo.split(':');
      return {
        'DB_CONNECTION': 'mysql',
        'DB_HOST': uri.host,
        'DB_PORT': '${uri.hasPort ? uri.port : 3306}',
        'DB_DATABASE': uri.pathSegments.isEmpty ? '' : uri.pathSegments.first,
        'DB_USERNAME': user.first,
        'DB_PASSWORD': user.length > 1 ? user[1] : '',
      };
    });
  }, skip: mysql == null ? 'no MySQL server given' : false);
}

void _tests(Map<String, String> Function(String dir) env) {
  late Directory dir;
  late Application app;
  late _GatedDisk disk;
  late _Scan scan;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('media_records_');
    app = Application.configure(basePath: dir.path)
        .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
        .withMediaLibrary()
        .withEnv({
          'APP_ENV': 'testing',
          'LOG_LEVEL': 'error',
          'QUEUE_CONNECTION': 'sync',
          'MEDIA_DISK': 'gated',
          ...env(dir.path),
        })
        .withModels([_Scan.definition, _Logo.definition])
        .create();
    await app.boot();
    await app.run(() async {
      disk = _GatedDisk(LocalDisk('gated', '${dir.path}/gated'));
      App.make<StorageManager>().extend('gated', () => disk);
      final schema = SchemaBuilder(await DB.manager.connection());
      // A rollback keeps a table with rows, as a test on a server leaves it.
      await schema.dropIfExists('media');
      for (final migration in const [_CreateScans(), CreateMediaTable()]) {
        await migration.down(schema);
        await migration.up(schema);
      }
      Queue.fake();
      scan = await _Scan.definition.query().create({'title': 'A'});
    });
  });

  tearDown(() async {
    await app.shutdown();
    dir.deleteSync(recursive: true);
  });

  /// A media without conversions yet.
  Future<Media> add(String collection) => scan
      .addMediaFromBytes(_png(), fileName: 'a.png')
      .toMediaCollection(collection);

  Future<Media> read(Media media) => Media.query().findOrFail(media.id);

  test('two workers that each make a conversion of a media record '
      'both', () async {
    await app.run(() async {
      final media = await add('plain');
      final (a, b) = (await read(media), await read(media));
      await MediaLibrary.performConversions(a, only: ['thumb'], now: true);
      await MediaLibrary.performConversions(b, only: ['preview'], now: true);
      expect((await read(media)).generatedConversions, {
        'thumb': true,
        'preview': true,
      });
      expect(b.generatedConversions, {'thumb': true, 'preview': true});
    });
  });

  test('an upload that makes one itself leaves the record of a worker beside '
      'it', () async {
    await app.run(() async {
      final waiting = disk.hold('thumb');
      final added = add('thumb at once');
      await waiting;
      final row = (await Media.query().first())!;
      await MediaLibrary.performConversions(row, only: ['preview'], now: true);
      disk.release();
      final media = await added;
      expect(media.generatedConversions, {'preview': true, 'thumb': true});
      expect(
        (await read(media)).generatedConversions,
        media.generatedConversions,
      );
    });
  });

  test('the record is written beside what else was not saved', () async {
    await app.run(() async {
      final media = await read(await add('plain'));
      final other = await read(media);
      await MediaLibrary.performConversions(other, only: ['thumb'], now: true);
      media
        ..setCustomProperty('alt', 'A')
        ..markAsConversionNotGenerated('old');
      await MediaLibrary.performConversions(
        media,
        only: ['preview'],
        now: true,
      );
      final row = await read(media);
      expect(row.generatedConversions, {
        'thumb': true,
        'preview': true,
        'old': false,
      });
      expect(row.getCustomProperty('alt'), 'A');
    });
  });

  test('and only what of it was changed, not a flag that another worker has '
      'changed since', () async {
    await app.run(() async {
      final media = await add('plain');
      await (media..markAsConversionNotGenerated('thumb')).save();
      final (a, b) = (await read(media), await read(media));
      await MediaLibrary.performConversions(a, only: ['thumb'], now: true);
      b.markAsConversionNotGenerated('old');
      await MediaLibrary.performConversions(b, only: ['preview'], now: true);
      expect((await read(media)).generatedConversions, {
        'thumb': true,
        'old': false,
        'preview': true,
      });
    });
  });

  test('conversions made before one that fails are recorded', () async {
    await app.run(() async {
      final media = await add('broken');
      await expectLater(
        MediaLibrary.performConversions(media, now: true),
        throwsA(isA<ImageConversionException>()),
      );
      final row = await read(media);
      expect(await disk.exists(row.path('thumb')), isTrue);
      expect(row.generatedConversions, {'thumb': true});
    });
  });

  test('conversions written before the disk fails are recorded', () async {
    await app.run(() async {
      final media = await add('plain');
      disk.failing = 'preview';
      await expectLater(
        MediaLibrary.performConversions(media, now: true),
        throwsA(isA<StorageException>()),
      );
      expect((await read(media)).generatedConversions, {'thumb': true});
    });
  });

  test('conversions that were written are recorded in cancelled work '
      'too', () async {
    await app.run(() async {
      final media = await add('plain');
      final waiting = disk.hold('preview');
      final token = CancellationToken();
      final made = token
          .run(() => MediaLibrary.performConversions(media, now: true))
          .then<Object?>((_) => null, onError: (Object error) => error);
      await waiting;
      token.cancel('timeout');
      disk.release();
      await made;
      expect(await disk.exists(media.path('preview')), isTrue);
      expect((await read(media)).generatedConversions, {
        'thumb': true,
        'preview': true,
      });
    });
  });

  test('a media deleted while it is converted leaves no file', () async {
    await app.run(() async {
      final media = await add('plain');
      final waiting = disk.hold('preview');
      final made = MediaLibrary.performConversions(
        await read(media),
        now: true,
      );
      await waiting;
      await (await read(media)).delete();
      disk.release();
      await made;
      expect(await disk.files('', true), isEmpty);
      expect(await disk.directories(), isEmpty);
      expect(await Media.query().count(), 0);
    });
  });

  test('nor when a conversion of it fails: deleted while its original was '
      'written', () async {
    await app.run(() async {
      final waiting = disk.hold('held');
      final added = scan
          .addMediaFromBytes(_png(), fileName: 'a-held.png')
          .toMediaCollection('broken at once')
          .then<Object?>((media) => media, onError: (Object error) => error);
      await waiting;
      await (await Media.query().first())!.delete();
      disk.release();
      expect(await added, isA<ImageConversionException>());
      expect(await disk.files('', true), isEmpty);
      expect(await Media.query().count(), 0);
    });
  });

  test('a media renamed while it is converted has its conversions under the '
      'new name', () async {
    await app.run(() async {
      final media = await add('plain');
      final waiting = disk.hold('preview');
      final made = MediaLibrary.performConversions(
        await read(media),
        now: true,
      );
      await waiting;
      await ((await read(media))..setAttr('file_name', 'b.png')).save();
      disk.release();
      await made;
      expect(await disk.files('${media.id}', true), [
        '${media.id}/b.png',
        '${media.id}/conversions/b-preview.jpg',
        '${media.id}/conversions/b-thumb.jpg',
      ]);
    });
  });

  test('the file of a conversion is named by the definition for its own '
      'media', () async {
    await app.run(() async {
      final owner = await _Logo.definition.query().create({'title': 'A'});
      Future<Media> of(String collection) => owner
          .addMediaFromBytes(_png(), fileName: 'a.png')
          .toMediaCollection(collection);
      final (logo, photo) = (await of('logos'), await of('photos'));
      // Another request asks for a photo while the logo is converted.
      disk.whileReading = () => MediaLibrary.conversionsOf(owner, photo);
      await MediaLibrary.performConversions(await read(logo), now: true);
      expect(await disk.files('${logo.id}/conversions'), [
        '${logo.id}/conversions/a-thumb.png',
      ]);

      // Read without its model, as in an isolate that has not seen it yet.
      final row = await read(logo);
      MediaLibrary.conversionsOf(owner, photo);
      expect(row.path('thumb'), endsWith('a-thumb.png'));
      expect((await read(photo)).path('thumb'), endsWith('a-thumb.jpg'));
      expect(await disk.exists(row.path('thumb')), isTrue);
    });
  });

  test('of two definitions with one name, by that of its own '
      'collection', () async {
    await app.run(() async {
      final owner = await _Logo.definition.query().create({'title': 'A'});
      for (final (collection, extension) in [('png', 'png'), ('jpg', 'jpg')]) {
        final media = await read(
          await owner
              .addMediaFromBytes(_png(), fileName: 'a.png')
              .toMediaCollection(collection),
        );
        await MediaLibrary.performConversions(media, now: true);
        final path = '${media.id}/conversions/a-both.$extension';
        expect(await disk.files('${media.id}/conversions'), contains(path));
        expect((await read(media)).path('both'), path);
      }
    });
  });

  test('and by the model it was read from', () async {
    await app.run(() async {
      final owners = [
        for (final title in ['png', 'gif'])
          await _Logo.definition.query().create({'title': title}),
      ];
      for (final owner in owners) {
        await owner
            .addMediaFromBytes(_png(), fileName: 'a.png')
            .toMediaCollection('titled');
      }
      final [png, gif] = [
        for (final owner in owners) (await owner.getMedia('titled')).single,
      ];
      expect(png.path('thumb'), endsWith('a-thumb.png'));
      expect(gif.path('thumb'), endsWith('a-thumb.gif'));
      // Without it, the definitions that need no attribute of the model.
      expect((await read(gif)).path('small'), endsWith('a-small.jpg'));
    });
  });
}

Uint8List _png() => img.encodePng(img.Image(width: 60, height: 40));

final class _Scan extends Model with InteractsWithMedia {
  static final ModelDefinition<_Scan> definition = ModelDefinition<_Scan>(
    table: 'scans',
    factory: _Scan.new,
    fillable: ['title'],
  );

  @override
  ModelDefinition<_Scan> get modelDefinition => definition;

  @override
  void registerMediaConversions([Media? media]) {
    if (media?.collectionName == 'broken at once') {
      addMediaConversion('thumb').width(20).nonQueued();
      addMediaConversion('preview').width(0).nonQueued();
      return;
    }
    final thumb = addMediaConversion('thumb').width(20).queued();
    if (media?.collectionName == 'thumb at once') {
      thumb.nonQueued();
    }
    if (media?.collectionName == 'broken') {
      addMediaConversion('preview').width(0).queued();
    } else {
      addMediaConversion('preview').width(30).queued();
    }
  }
}

final class _Logo extends Model with InteractsWithMedia {
  static final ModelDefinition<_Logo> definition = ModelDefinition<_Logo>(
    table: 'scans',
    factory: _Logo.new,
    fillable: ['title'],
  );

  @override
  ModelDefinition<_Logo> get modelDefinition => definition;

  @override
  void registerMediaConversions([Media? media]) {
    for (final format in [ImageFormat.png, ImageFormat.jpg]) {
      addMediaConversion('both')
          .width(20)
          .format(format)
          .queued()
          .performOnCollections([format.name]);
    }
    final thumb = addMediaConversion('thumb').width(20).queued();
    switch (media?.collectionName) {
      case 'logos':
        thumb.format(ImageFormat.png);
      case 'titled':
        thumb.format(ImageFormat.values.byName(getAttr<String>('title')));
    }
  }
}

final class _CreateScans extends Migration {
  const _CreateScans();

  @override
  String get name => '2026_01_01_000000_create_scans';

  @override
  Future<void> up(SchemaBuilder schema) => schema.create('scans', (table) {
    table.id();
    table.string('title');
    table.timestamps();
  });

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('scans');
}

/// A local disk that fails, or waits, at the write of a conversion.
final class _GatedDisk implements Disk {
  _GatedDisk(this._inner);

  final LocalDisk _inner;

  /// The conversion whose write fails.
  String? failing;

  String? _held;
  final Completer<void> _reached = Completer<void>();
  final Completer<void> _released = Completer<void>();

  /// Until the write of [conversion] waits for [release].
  Future<void> hold(String conversion) {
    _held = conversion;
    addTearDown(release);
    return _reached.future;
  }

  void release() {
    if (!_released.isCompleted) {
      _released.complete();
    }
  }

  @override
  String get name => 'gated';

  @override
  Future<void> put(String path, Object contents) async {
    if (failing case final name? when path.contains('-$name.')) {
      throw const StorageException('The disk is full.');
    }
    if (_held case final name? when path.contains('-$name.')) {
      _reached.complete();
      await _released.future;
    }
    await _inner.put(path, contents);
  }

  /// Called while a file is read.
  void Function()? whileReading;

  @override
  Future<Uint8List> getBytes(String path) {
    whileReading?.call();
    return _inner.getBytes(path);
  }

  @override
  Future<bool> exists(String path) => _inner.exists(path);

  @override
  Future<void> copy(String from, String to) => _inner.copy(from, to);

  @override
  Future<void> move(String from, String to) => _inner.move(from, to);

  @override
  Future<bool> delete(Object paths) => _inner.delete(paths);

  @override
  Future<bool> deleteDirectory(String path) => _inner.deleteDirectory(path);

  @override
  Future<List<String>> files([String directory = '', bool recursive = false]) =>
      _inner.files(directory, recursive);

  @override
  Future<List<String>> directories([
    String directory = '',
    bool recursive = false,
  ]) => _inner.directories(directory, recursive);

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
