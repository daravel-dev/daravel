import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_medialibrary/daravel_medialibrary.dart';
import 'package:test/test.dart';

/// A COMMIT whose answer was lost: the row of a media may be there, or appear
/// yet, so its files stay, and the log names them.
void main() {
  late Directory dir;
  late Application app;
  late _LosingSqlite db;
  late _Album album;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('daravel_unknown_');
    app = Application.configure(basePath: dir.path)
        .withDatabaseDriver(
          'sqlite',
          (name, config) =>
              db = _LosingSqlite(SqliteDriver.fromConfig(name, config)),
        )
        .withMediaLibrary()
        .withEnv({
          'APP_ENV': 'testing',
          'LOG_CHANNEL': 'null',
          'QUEUE_CONNECTION': 'sync',
          'MEDIA_DISK': 'own',
          'DB_DATABASE': '${dir.path}/app.sqlite',
        })
        .withModels([_Album.definition])
        .create();
    await app.boot();
    await app.run(() async {
      App.make<StorageManager>().extend(
        'own',
        () => LocalDisk('own', '${dir.path}/own'),
      );
      final schema = SchemaBuilder(await DB.manager.connection());
      for (final migration in const [_CreateAlbums(), CreateMediaTable()]) {
        await migration.up(schema);
      }
      album = await _Album.definition.query().create({'title': 'A'});
    });
  });

  tearDown(() async {
    await app.shutdown();
    dir.deleteSync(recursive: true);
  });

  Future<Media> add(String name) => album
      .addMediaFromBytes(utf8.encode(name), fileName: name)
      .toMediaCollection('photos');

  Future<List<String>> files() => Storage.disk('own').files('', true);

  List<LogRecord> warnings(MemoryHandler log) => [
    for (final record in log.records)
      if (record.level == LogLevel.warning) record,
  ];

  for (final isThere in [true, false]) {
    test('leaves the files of a media whose row is '
        '${isThere ? '' : 'not '}there', () async {
      await app.run(() async {
        final log = Log.spy();
        late Media media;
        await expectLater(
          DB.transaction(() async {
            // A savepoint of the application goes with it.
            media = await DB.transaction(() => add('1.txt'));
            db.loses = isThere;
          }),
          throwsA(isA<UnknownCommitException>()),
        );
        expect(await Media.query().count(), isThere ? 1 : 0);
        expect(await files(), [media.path()]);
        expect(
          warnings(log).single.message,
          allOf(contains('media ${media.id} '), contains('[own]')),
        );
      });
    });

    test('leaves those of a media that was deleted, and is '
        '${isThere ? 'gone' : 'still there'}', () async {
      await app.run(() async {
        final media = await add('1.txt');
        final log = Log.spy();
        await expectLater(
          DB.transaction(() async {
            await media.delete();
            db.loses = isThere;
          }),
          throwsA(isA<UnknownCommitException>()),
        );
        expect(await files(), [media.path()]);
        expect(warnings(log).single.message, contains('media ${media.id} '));
      });
    });
  }

  test('a rollback still takes them away, without a word', () async {
    await app.run(() async {
      final log = Log.spy();
      await expectLater(
        DB.transaction(() async {
          await add('1.txt');
          throw StateError('no');
        }),
        throwsStateError,
      );
      expect(await files(), isEmpty);
      // Also a savepoint that was rolled back before the unknown COMMIT.
      await expectLater(
        DB.transaction(() async {
          await expectLater(
            DB.transaction(() async {
              await add('2.txt');
              throw StateError('no');
            }),
            throwsStateError,
          );
          db.loses = true;
        }),
        throwsA(isA<UnknownCommitException>()),
      );
      expect(await files(), isEmpty);
      expect(warnings(log), isEmpty);
    });
  });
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

final class _Lost implements UnknownCommitException {
  @override
  Object get cause => 'the network';

  @override
  String toString() => 'Lost during COMMIT';
}

/// SQLite whose next COMMIT has no answer once [loses] is set: with the work
/// there (true), or not.
final class _LosingSqlite implements DatabaseDriver {
  _LosingSqlite(this._inner);

  final SqliteDriver _inner;
  bool? loses;

  @override
  Future<T> transaction<T>(Future<T> Function(QueryExecutor tx) body) async {
    final result = await _inner.transaction((tx) async {
      final result = await body(tx);
      if (loses == false) {
        loses = null;
        throw _Lost();
      }
      return result;
    });
    if (loses ?? false) {
      loses = null;
      throw _Lost();
    }
    return result;
  }

  @override
  SqlDialect get dialect => _inner.dialect;
  @override
  String get name => _inner.name;
  @override
  bool get isConnected => _inner.isConnected;
  @override
  Future<void> connect() => _inner.connect();
  @override
  Future<void> close() => _inner.close();
  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _inner.select(sql, bindings);
  @override
  Future<int> execute(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _inner.execute(sql, bindings);
  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _inner.insertGetId(sql, bindings);
}
