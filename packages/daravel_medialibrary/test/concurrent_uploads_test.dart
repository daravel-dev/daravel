import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_medialibrary/daravel_medialibrary.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

/// Uploads to one collection at the same time, and in a transaction. On
/// SQLite, and with `DARAVEL_TEST_PG=postgres://user:secret@127.0.0.1:5432/db`
/// and `DARAVEL_TEST_MYSQL=mysql://user:secret@127.0.0.1:3306/db` on those:
/// they drop and create the tables `albums` and `media`.
void main() {
  final pg = Platform.environment['DARAVEL_TEST_PG'];
  final mysql = Platform.environment['DARAVEL_TEST_MYSQL'];
  group('SQLite', () => _tests((dir) => {'DB_DATABASE': '$dir/app.sqlite'}));
  group(
    'PostgreSQL',
    () =>
        _tests((_) => {'DB_CONNECTION': 'pgsql', 'DB_URL': pg!}, server: true),
    skip: pg == null ? 'no PostgreSQL server given' : false,
  );
  group(
    'MySQL',
    () => _tests((_) => _mysql(mysql!), server: true),
    skip: mysql == null ? 'no MySQL server given' : false,
  );
}

Map<String, String> _mysql(String url) {
  final uri = Uri.parse(url);
  final user = uri.userInfo.split(':');
  return {
    'DB_CONNECTION': 'mysql',
    'DB_HOST': uri.host,
    'DB_PORT': '${uri.hasPort ? uri.port : 3306}',
    'DB_DATABASE': uri.pathSegments.isEmpty ? '' : uri.pathSegments.first,
    'DB_USERNAME': user.first,
    'DB_PASSWORD': user.length > 1 ? user[1] : '',
  };
}

/// With [server], also the tests of a write beside an open transaction,
/// which on SQLite waits for that transaction.
void _tests(
  Map<String, String> Function(String dir) env, {
  bool server = false,
}) {
  late Directory dir;
  late Application app;
  late _HeldDisk disk;
  late _Album album;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('daravel_uploads_');
    app = Application.configure(basePath: dir.path)
        .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
        .withMediaLibrary()
        .withEnv({
          'APP_ENV': 'testing',
          'LOG_LEVEL': 'error',
          'QUEUE_CONNECTION': 'sync',
          'MEDIA_DISK': 'held',
          ...env(dir.path),
        })
        .withModels([_Album.definition])
        .create();
    await app.boot();
    await app.run(() async {
      disk = _HeldDisk(LocalDisk('held', '${dir.path}/held'));
      App.make<StorageManager>().extend('held', () => disk);
      final schema = SchemaBuilder(await DB.manager.connection());
      for (final migration in const [_CreateAlbums(), CreateMediaTable()]) {
        await migration.down(schema);
        await migration.up(schema);
      }
      album = await _Album.definition.query().create({'title': 'A'});
    });
  });

  tearDown(() async {
    await app.shutdown();
    dir.deleteSync(recursive: true);
  });

  /// Adds [name], whose content is its name, as the cover; answers the
  /// error instead of throwing it.
  Future<Object?> add(String name) => album
      .addMediaFromBytes(utf8.encode(name), fileName: name)
      .toMediaCollection('cover')
      .then<Object?>((media) => media, onError: (Object e) => e);

  Future<Object> names() =>
      Media.query().builder.orderBy('id').pluck('file_name');

  for (final olderEndsFirst in [true, false]) {
    for (final otherFails in [true, false]) {
      test('two at once to a single-file collection, the '
          '${olderEndsFirst ? 'older' : 'newer'} ending first and the other '
          '${otherFails ? 'failing' : 'too'}, leave one', () async {
        await app.run(() async {
          disk.hold(['1.txt', '2.txt']);
          final one = add('1.txt');
          await disk.reached('1.txt');
          final two = add('2.txt');
          await disk.reached('2.txt');
          final (first, firstEnds, second, secondEnds) = olderEndsFirst
              ? ('1.txt', one, '2.txt', two)
              : ('2.txt', two, '1.txt', one);
          disk.release(first);
          expect(await firstEnds, isA<Media>());
          disk.release(second, error: otherFails ? StateError('full') : null);
          expect(await secondEnds, otherFails ? isStateError : isA<Media>());

          final kept = otherFails ? first : '2.txt';
          expect(await names(), [kept]);
          final media = (await Media.query().first())!;
          expect(await disk.get(media.path()), kept);
        });
      });
    }
  }

  test('a transaction that rolls back takes the files added in it '
      'away', () async {
    await app.run(() async {
      final old = await add('old.txt') as Media;
      late Media media;
      await expectLater(
        DB.transaction(() async {
          media = await add('1.txt') as Media;
          expect(await disk.exists(media.path()), isTrue);
          throw StateError('no');
        }),
        throwsStateError,
      );
      expect(await disk.exists(media.path()), isFalse);
      expect(await names(), ['old.txt']);
      expect(await disk.exists(old.path()), isTrue);
    });
  });

  if (!server) {
    return;
  }
  for (final writing in [true, false]) {
    test('to a single-file collection in an open transaction, '
        '${writing ? 'still writing' : 'its file written'} while another one '
        'ends: both stay until the next', () async {
      await app.run(() async {
        disk.hold(['1.txt']);
        final added = Completer<void>();
        final commit = Completer<void>();
        final transaction = DB.transaction(() async {
          expect(await add('1.txt'), isA<Media>());
          added.complete();
          await commit.future;
        });
        await disk.reached('1.txt');
        if (!writing) {
          disk.release('1.txt');
          await added.future;
        }
        expect(await add('2.txt'), isA<Media>());
        if (writing) {
          disk.release('1.txt');
        }
        commit.complete();
        await transaction;
        expect(await names(), ['1.txt', '2.txt']);

        expect(await add('3.txt'), isA<Media>());
        expect(await names(), ['3.txt']);
        expect(await disk.files('', true), hasLength(1));
      });
    });
  }
}

final class _Album extends Model with InteractsWithMedia {
  static final ModelDefinition<_Album> definition = ModelDefinition<_Album>(
    table: 'albums',
    factory: _Album.new,
    fillable: ['title'],
  );

  @override
  ModelDefinition<_Album> get modelDefinition => definition;

  @override
  void registerMediaCollections() => addMediaCollection('cover').singleFile();
}

final class _CreateAlbums extends Migration {
  const _CreateAlbums();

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

/// A local disk that writes a file [hold] names only at its [release].
final class _HeldDisk implements Disk {
  _HeldDisk(this._inner);

  final LocalDisk _inner;
  final Map<String, (Completer<void>, Completer<void>)> _held = {};

  void hold(List<String> names) {
    for (final name in names) {
      _held[name] = (Completer<void>(), Completer<void>());
    }
  }

  /// Until the write of [name] waits.
  Future<void> reached(String name) => _held[name]!.$1.future;

  void release(String name, {Object? error}) => error == null
      ? _held[name]!.$2.complete()
      : _held[name]!.$2.completeError(error);

  @override
  String get name => 'held';

  @override
  Future<void> put(String path, Object contents) async {
    if (_held[path.split('/').last] case (final reached, final released)?) {
      reached.complete();
      await released.future;
    }
    await _inner.put(path, contents);
  }

  @override
  Future<String> get(String path) => _inner.get(path);

  @override
  Future<bool> exists(String path) => _inner.exists(path);

  @override
  Future<List<String>> files([String directory = '', bool recursive = false]) =>
      _inner.files(directory, recursive);

  @override
  Future<bool> deleteDirectory(String path) => _inner.deleteDirectory(path);

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
