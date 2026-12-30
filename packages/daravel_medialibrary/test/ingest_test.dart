import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel_medialibrary/daravel_medialibrary.dart';
import 'package:image/image.dart' as img;
import 'package:test/test.dart';

/// A model whose `media` relation can be eager loaded.
final class Album extends Model with InteractsWithMedia {
  static final ModelDefinition<Album> definition = ModelDefinition<Album>(
    table: 'albums',
    factory: Album.new,
    fillable: ['title'],
    observers: [MediaObserver<Album>()],
    relations: {
      'media': () =>
          MorphMany<Media>(() => Media.definition, morphName: 'model'),
    },
  );

  @override
  ModelDefinition<Album> get modelDefinition => Album.definition;

  @override
  void registerMediaCollections() {
    addMediaCollection('cover').singleFile().useFallbackUrl('/cover.png');
    addMediaCollection('photos').useDisk('tracked');
    addMediaCollection('small')
        .useDisk('tracked')
        .acceptsFile((file) => file.size < 10);
  }

  @override
  void registerMediaConversions([Media? media]) {
    addMediaConversion('thumb').width(10).nonQueued();
    // On the queue, which is `sync` here: the job saves its own instance
    // of the row.
    addMediaConversion('queued').width(5).performOnCollections(['cover']);
    addMediaConversion('kept')
        .format(ImageFormat.png)
        .keepOriginalImageFormat()
        .performOnCollections(['kept'])
        .nonQueued();
  }
}

/// A model on the albums table whose `media` relation is to other
/// albums, not to its files.
final class Scrapbook extends Model with InteractsWithMedia {
  static final ModelDefinition<Scrapbook> definition =
      ModelDefinition<Scrapbook>(
        table: 'albums',
        factory: Scrapbook.new,
        fillable: ['title'],
        relations: {
          // No album's title is an id: always empty.
          'media': () =>
              HasMany<Album>(() => Album.definition, foreignKey: 'title'),
        },
      );

  @override
  ModelDefinition<Scrapbook> get modelDefinition => Scrapbook.definition;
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

/// A local disk that records how it is used: what reached `put` whole,
/// how far a stream given to `putStream` ran behind its source, and what
/// was copied or read.
final class TrackedDisk implements Disk {
  TrackedDisk(this._inner);

  final LocalDisk _inner;

  /// Bytes the source under test has produced (set by the test).
  int produced = 0;

  /// The most bytes the source was ahead of what `putStream` consumed.
  int largestGap = 0;

  /// The paths `put` wrote whole.
  final List<String> puts = [];
  int putStreamCalls = 0;
  final List<(String, String)> copies = [];

  /// Bytes read through `readStream`.
  int streamed = 0;

  @override
  String get name => 'tracked';

  @override
  Future<void> put(String path, Object contents) {
    puts.add(path);
    return _inner.put(path, contents);
  }

  @override
  Future<void> putStream(String path, Stream<List<int>> stream) {
    putStreamCalls++;
    var consumed = 0;
    return _inner.putStream(
      path,
      stream.map((chunk) {
        consumed += chunk.length;
        largestGap = math.max(largestGap, produced - consumed);
        return chunk;
      }),
    );
  }

  @override
  Stream<List<int>> readStream(String path) =>
      _inner.readStream(path).map((chunk) {
        streamed += chunk.length;
        return chunk;
      });

  @override
  Future<Uint8List> getBytes(String path) => _inner.getBytes(path);

  @override
  Future<void> copy(String from, String to) {
    copies.add((from, to));
    return _inner.copy(from, to);
  }

  @override
  Future<void> append(String path, String contents) =>
      _inner.append(path, contents);
  @override
  Future<String> get(String path) => _inner.get(path);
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
  Future<bool> deleteDirectory(String path) async {
    CancellationToken.current?.throwIfCancelled(); // As one over HTTP does.
    return _inner.deleteDirectory(path);
  }
}

Uint8List jpeg(int width, int height) {
  final image = img.Image(width: width, height: height);
  img.fill(image, color: img.ColorRgb8(20, 130, 30));
  return img.encodeJpg(image);
}

/// [total] bytes in chunks of [chunk], counted into [disk] as they are made.
Stream<List<int>> counted(
  TrackedDisk disk,
  int total, {
  int chunk = 16 * 1024,
  List<int> head = const [],
}) async* {
  var sent = 0;
  while (sent < total) {
    final length = math.min(chunk, total - sent);
    final bytes = Uint8List(length);
    for (var i = 0; i < length && sent + i < head.length; i++) {
      bytes[i] = head[sent + i];
    }
    sent += length;
    disk.produced = sent;
    yield bytes;
  }
}

void main() {
  late Directory dir;
  final apps = <Application>[];
  late TrackedDisk tracked;

  Future<Application> migrated([Map<String, String> extra = const {}]) async {
    final app = Application.configure(basePath: dir.path)
        .withMediaLibrary()
        .withEnv({
          'APP_ENV': 'testing',
          'APP_URL': 'https://example.test',
          'LOG_LEVEL': 'error',
          'DB_DATABASE': '${dir.path}/app.sqlite',
          'QUEUE_CONNECTION': 'sync',
          ...extra,
        })
        .withDatabaseConnection(
          'legacy',
          (_) => const ConnectionConfig(driver: 'sqlite', database: ':memory:'),
        )
        .withMigrations(const [CreateAlbums(), CreateMediaTable()])
        .withModels([Album.definition])
        .create();
    await app.boot();
    apps.add(app);
    await app.run(() async {
      await App.make<Migrator>().run();
      tracked = TrackedDisk(LocalDisk('tracked', '${dir.path}/tracked'));
      App.make<StorageManager>().extend('tracked', () => tracked);
    });
    return app;
  }

  List<String> filesUnder(String path) {
    final root = Directory(path);
    return root.existsSync()
        ? [
            for (final entity in root.listSync(recursive: true))
              if (entity is File) entity.path.substring(root.path.length + 1),
          ]
        : const [];
  }

  setUp(() => dir = Directory.systemTemp.createTempSync('daravel_ingest_'));

  tearDown(() async {
    Model.automaticallyEagerLoad = false;
    for (final app in apps) {
      await app.shutdown();
    }
    apps.clear();
    dir.deleteSync(recursive: true);
  });

  group('cancelled work', () {
    /// Runs [work] under a token cancelled once a statement with [sql] ran,
    /// and says whether it was finished.
    Future<bool> cancelledAt(
      String sql,
      Future<Object?> Function() work,
    ) async {
      final token = CancellationToken();
      late final void Function() stop;
      stop = DB.listen((event) {
        if (event.sql.toLowerCase().startsWith(sql)) {
          stop();
          token.cancel('timeout');
        }
      });
      try {
        await token.run(work);
        return true;
      } on OperationCancelledException {
        return false;
      } finally {
        expect(token.isCancelled, isTrue, reason: 'no statement `$sql`');
      }
    }

    test('adds a file with all that belongs to it, or nothing', () async {
      final app = await migrated({'MEDIA_DISK': 'tracked'});
      await app.run(() async {
        final album = await Album.definition.query().create({'title': 'A'});
        Future<Media> add(String name) => album
            .addMediaFromBytes(jpeg(64, 48), fileName: name)
            .toMediaCollection('cover');
        Future<Object> names() =>
            Media.query().builder.orderBy('id').pluck('file_name');
        final old = await add('old.jpg');
        final before = filesUnder(dir.path)..sort();

        expect(
          await cancelledAt('insert into "media"', () => add('no.jpg')),
          isFalse,
        );
        expect(await names(), ['old.jpg']);
        expect(filesUnder(dir.path)..sort(), before);

        // Once the old cover goes, the new one is the cover.
        expect(
          await cancelledAt('delete from "media"', () => add('new.jpg')),
          isTrue,
        );
        expect(await names(), ['new.jpg']);
        final media = (await Media.query().first())!;
        expect(media.generatedConversions, {'thumb': true, 'queued': true});
        expect(await tracked.exists(old.path()), isFalse);
      });
    });

    test(
      'in a transaction keeps the files of the media that come back',
      () async {
        final app = await migrated();
        await app.run(() async {
          final album = await Album.definition.query().create({'title': 'A'});
          Future<Media> add(String name) => album
              .addMediaFromBytes(jpeg(64, 48), fileName: name)
              .toMediaCollection('cover');
          final old = await add('old.jpg');
          final token = CancellationToken();
          await expectLater(
            token.run(
              () => DB.transaction(() async {
                await add('new.jpg');
                token.cancel('timeout');
              }),
            ),
            throwsA(isA<OperationCancelledException>()),
          );
          expect(await Media.query().builder.pluck('file_name'), ['old.jpg']);
          expect(await Storage.disk(old.disk).exists(old.path()), isTrue);
          await DB.transaction(() => add('new.jpg'));
          expect(await Storage.disk(old.disk).exists(old.path()), isFalse);
        });
      },
    );

    test('that deleted a media deletes its files', () async {
      final app = await migrated();
      await app.run(() async {
        final album = await Album.definition.query().create({'title': 'A'});
        final media = await album
            .addMediaFromBytes(jpeg(64, 48), fileName: 'a.jpg')
            .toMediaCollection('photos');
        expect(await cancelledAt('delete from "media"', media.delete), isTrue);
        expect(filesUnder('${dir.path}/tracked'), isEmpty);
      });
    });
  });

  group('a transaction that rolls back', () {
    test('takes the files added in it away', () async {
      final app = await migrated();
      await app.run(() async {
        final album = await Album.definition.query().create({'title': 'A'});
        for (final nested in [false, true]) {
          await DB
              .transaction(() async {
                Future<void> body() async {
                  await album
                      .addMediaFromBytes(jpeg(64, 48), fileName: 'a.jpg')
                      .toMediaCollection('photos');
                  expect(filesUnder('${dir.path}/tracked'), hasLength(2));
                  throw StateError('no');
                }

                await (nested ? DB.transaction(body) : body());
              })
              .then((_) {}, onError: (Object _) {});
          expect(await Media.query().builder.count(), 0);
          expect(filesUnder('${dir.path}/tracked'), isEmpty);
        }
      });
    });

    test('on another connection than the media changes nothing', () async {
      final app = await migrated();
      await app.run(() async {
        final album = await Album.definition.query().create({'title': 'A'});
        Future<Media> add(String name) => album
            .addMediaFromBytes(utf8.encode(name), fileName: name)
            .toMediaCollection('photos');
        final gone = await add('gone.txt');
        late Media kept;
        await expectLater(
          DB.transaction(() async {
            await gone.delete();
            kept = await add('kept.txt');
            throw StateError('no');
          }, connection: 'legacy'),
          throwsStateError,
        );
        expect(await Media.query().builder.pluck('file_name'), ['kept.txt']);
        expect(await tracked.exists(gone.path()), isFalse);
        expect(await tracked.exists(kept.path()), isTrue);
      });
    });

    test(
      'its queued conversions follow the row of the media, not the innermost '
      'transaction',
      () async {
        final app = await migrated({'QUEUE_CONNECTION': 'memory'});
        await app.run(() async {
          final album = await Album.definition.query().create({'title': 'A'});
          final queue = Queue.connection('memory');
          Future<Media> add() => album
              .addMediaFromBytes(jpeg(64, 48), fileName: 'a.jpg')
              .toMediaCollection('cover');
          late Media media;
          await expectLater(
            DB.transaction(() async {
              media = await add();
              throw StateError('no');
            }, connection: 'legacy'),
            throwsStateError,
          );
          expect(await queue.size('default'), 1, reason: 'the row is there');
          await QueueWorker(Queue.manager)
              .runNextJob(queue, const WorkerOptions());
          final disk = Storage.disk(media.conversionsDisk);
          final thumb = img.decodeImage(
            await disk.getBytes(media.path('queued')),
          )!;
          expect(thumb.width, 5);

          // On the connection of the row it waits, and goes with the row.
          await expectLater(
            DB.transaction(() async {
              await add();
              expect(await queue.size('default'), 0);
              throw StateError('no');
            }),
            throwsStateError,
          );
          expect(await queue.size('default'), 0);
          await DB.transaction(add);
          expect(await queue.size('default'), 1);

          // Also from inside a transaction on another connection, which ends
          // first.
          Future<void> addInside() =>
              DB.transaction(() async => add(), connection: 'legacy');
          await expectLater(
            DB.transaction(() async {
              await addInside();
              expect(await queue.size('default'), 1, reason: 'not yet');
              throw StateError('no');
            }),
            throwsStateError,
          );
          expect(await queue.size('default'), 1);
          await DB.transaction(addInside);
          expect(await queue.size('default'), 2);
        });
      },
    );

    test('by itself, in a savepoint, removes the files and does not wait for '
        'itself', () async {
      final app = await migrated();
      await app.run(() async {
        final album = await Album.definition.query().create({'title': 'A'});
        // As at a full disk: SQLite ends the whole transaction.
        await DB.statement(
          'CREATE TRIGGER gone BEFORE UPDATE ON albums '
          "BEGIN SELECT RAISE(ROLLBACK, 'taken back'); END",
        );
        late Media media;
        await expectLater(
          DB.transaction(
            () => DB.transaction(() async {
              media = await album
                  .addMediaFromBytes(utf8.encode('a'), fileName: 'a.txt')
                  .toMediaCollection('photos');
              expect(await tracked.exists(media.path()), isTrue);
              await album.update({'title': 'B'});
            }),
          ),
          throwsA(isA<QueryException>()),
        );
        expect(await tracked.exists(media.path()), isFalse);
        expect(await Media.query().count(), 0);
      });
    }, timeout: const Timeout(Duration(seconds: 10)));

    test('leaves the files of a media that got its number since', () async {
      final app = await migrated();
      await app.run(() async {
        final album = await Album.definition.query().create({'title': 'A'});
        Future<Media> add(String name) => album
            .addMediaFromBytes(utf8.encode(name), fileName: name)
            .toMediaCollection('photos');
        late Media rolledBack;
        late Media since;
        await expectLater(
          DB.transaction(() async {
            // Runs first: SQLite gives the number of the lost row again.
            DB.afterRollback(() async => since = await add('b.txt'));
            rolledBack = await add('a.txt');
            throw StateError('no');
          }),
          throwsStateError,
        );
        expect(since.id, rolledBack.id);
        expect(await tracked.get(since.path()), 'b.txt');
      });
    });
  });

  test(
    'keepOriginalImageFormat writes the format the file is named for',
    () async {
      final app = await migrated();
      await app.run(() async {
        final album = await Album.definition.query().create({'title': 'A'});
        final image = img.Image(width: 8, height: 8);
        for (final (name, bytes, kept, type) in [
          ('a.jpg', img.encodeJpg(image), 'a-kept.jpg', 'image/jpeg'),
          ('a.png', img.encodePng(image), 'a-kept.png', 'image/png'),
          ('a.gif', img.encodeGif(image), 'a-kept.gif', 'image/gif'),
          // Not one of Spatie's formats to keep: the conversion's own.
          ('a.bmp', img.encodeBmp(image), 'a-kept.png', 'image/png'),
        ]) {
          final media = await album
              .addMediaFromBytes(bytes, fileName: name)
              .toMediaCollection('kept');
          expect(media.path('kept'), endsWith(kept));
          final written = await Storage.disk(media.disk)
              .getBytes(media.path('kept'));
          expect(detectMimeType(written), type, reason: name);
        }
      });
    },
  );

  group('streaming', () {
    test('an upload is streamed to the disk, its type read from its '
        'content', () async {
      final app = await migrated();
      await app.run(() async {
        final album = await Album.definition.query().create({'title': 'A'});
        final photo = jpeg(64, 48);
        final file = File('${dir.path}/upload.tmp')..writeAsBytesSync(photo);
        final media = await album
            .addMedia(
              UploadedFile.temporary(
                path: file.path,
                clientName: 'holiday.png',
                clientMimeType: 'image/png',
                size: photo.length,
                header: photo.take(UploadedFile.headerLength).toList(),
              ),
            )
            .toMediaCollection('photos');
        // Only the conversion is written whole.
        expect(tracked.puts, [media.path('thumb')]);
        expect(tracked.putStreamCalls, 1);
        expect(media.mimeType, 'image/jpeg');
        expect(media.size, photo.length);
        expect(await tracked.getBytes(media.path()), photo);
        expect(media.generatedConversions, {'thumb': true});
        // The upload is the caller's: it stays where it was.
        expect(file.existsSync(), isTrue);
      });
    });

    test('a local path is streamed, not read whole', () async {
      final app = await migrated();
      await app.run(() async {
        final album = await Album.definition.query().create({'title': 'P'});
        final file = File('${dir.path}/notes.pdf')
          ..writeAsBytesSync([
            ...utf8.encode('%PDF-1.4\n'),
            ...Uint8List(300000),
          ]);
        final media = await (await album.addMediaFromPath(file.path))
            .toMediaCollection('photos');
        expect(tracked.puts, isEmpty);
        expect(tracked.putStreamCalls, 1);
        expect(media.mimeType, 'application/pdf');
        expect(media.size, file.lengthSync());
        expect(media.fileName, 'notes.pdf');
        expect(file.existsSync(), isTrue);
      });
    });

    test('a file of the same disk is copied there, of another disk '
        'streamed', () async {
      final app = await migrated({'MEDIA_MAX_FILE_SIZE': '400000'});
      await app.run(() async {
        final album = await Album.definition.query().create({'title': 'D'});
        final photo = jpeg(64, 48);
        await tracked.put('incoming/scan.jpg', [
          ...photo,
          ...Uint8List(200000),
        ]);
        tracked.puts.clear();
        final copied = await (await album.addMediaFromDisk(
          'incoming/scan.jpg',
          disk: 'tracked',
        )).toMediaCollection('photos');
        expect(tracked.copies, [('incoming/scan.jpg', copied.path())]);
        expect(tracked.puts, [copied.path('thumb')]);
        expect(tracked.putStreamCalls, 0);
        // Its first bytes, for the type; never the whole file.
        expect(tracked.streamed, lessThan(photo.length + 200000));
        expect(copied.mimeType, 'image/jpeg');
        expect(copied.size, photo.length + 200000);
        expect(await tracked.exists('incoming/scan.jpg'), isTrue);

        // To the public disk: read once, streamed.
        final public = Storage.disk('public');
        final moved = await (await album.addMediaFromDisk(
          'incoming/scan.jpg',
          disk: 'tracked',
        )).toMediaCollection();
        expect(moved.disk, 'public');
        expect(moved.mimeType, 'image/jpeg');
        expect(await public.size(moved.path()), photo.length + 200000);

        await tracked.put('incoming/huge.bin', Uint8List(400001));
        tracked.copies.clear();
        await expectLater(
          (await album.addMediaFromDisk(
            'incoming/huge.bin',
            disk: 'tracked',
          )).toMediaCollection('photos'),
          throwsA(
            isA<FileCannotBeAdded>().having(
              (e) => e.message,
              'message',
              startsWith('File has a size of 390.63 KB which is greater'),
            ),
          ),
        );
        expect(tracked.copies, isEmpty);
        expect(await Media.query().count(), 2);
      });
    });

    test('an upload over MEDIA_MAX_FILE_SIZE is refused before a row is '
        'written', () async {
      final app = await migrated({'MEDIA_MAX_FILE_SIZE': '1000'});
      await app.run(() async {
        final album = await Album.definition.query().create({'title': 'B'});
        await expectLater(
          album
              .addMedia(UploadedFile.fromBytes(Uint8List(1001), name: 'b.bin'))
              .toMediaCollection('photos'),
          throwsA(
            isA<FileCannotBeAdded>().having(
              (e) => e.message,
              'message',
              'File has a size of 1001 B which is greater than the maximum '
                  'allowed 1000 B',
            ),
          ),
        );
        expect(await Media.query().count(), 0);
        expect(tracked.putStreamCalls, 0);
      });
    });
  });

  group('addMediaFromStream', () {
    test('a stream over MEDIA_MAX_FILE_SIZE among its first bytes is read no '
        'further, and no row is written', () async {
      final app = await migrated({'MEDIA_MAX_FILE_SIZE': '4'});
      await app.run(() async {
        final album = await Album.definition.query().create({'title': 'S'});
        Stream<List<int>> source() async* {
          yield [1, 2, 3, 4, 5];
          throw StateError('Read past the limit.');
        }

        await expectLater(
          album.addMediaFromStream(source()).toMediaCollection(),
          throwsA(isA<FileCannotBeAdded>()),
        );
        expect(await Media.query().count(), 0);
        expect(tracked.putStreamCalls, 0);
      });
    });

    test('writes the stream as it arrives, never holding it', () async {
      final app = await migrated({'MEDIA_MAX_FILE_SIZE': '${16 << 20}'});
      await app.run(() async {
        final album = await Album.definition.query().create({'title': 'S'});
        const total = 8 << 20;
        final media = await album
            .addMediaFromStream(
              counted(tracked, total, head: utf8.encode('%PDF-1.7\n')),
              fileName: 'scan.pdf',
            )
            .toMediaCollection('photos');
        // At most the bytes kept to read the type, and a chunk or two in
        // flight: never the 8 MiB.
        expect(
          tracked.largestGap,
          lessThanOrEqualTo(UploadedFile.headerLength + 2 * 16 * 1024),
        );
        expect(media.size, total);
        expect(media.mimeType, 'application/pdf');
        expect(await tracked.size(media.path()), total);
        expect(media.fileName, 'scan.pdf');
        expect(media.name, 'scan');
      });
    });

    test('stops reading past MEDIA_MAX_FILE_SIZE and leaves no file and no '
        'row', () async {
      final app = await migrated({'MEDIA_MAX_FILE_SIZE': '200000'});
      await app.run(() async {
        final album = await Album.definition.query().create({'title': 'L'});
        await expectLater(
          album
              .addMediaFromStream(
                counted(tracked, 1 << 20),
                fileName: 'big.bin',
              )
              .toMediaCollection('photos'),
          throwsA(
            isA<FileCannotBeAdded>().having(
              (e) => e.message,
              'message',
              'File has a size greater than the maximum allowed 195.31 KB',
            ),
          ),
        );
        expect(tracked.produced, lessThan(200000 + 2 * 16 * 1024));
        expect(await Media.query().count(), 0);
        expect(filesUnder('${dir.path}/tracked'), isEmpty);
      });
    });

    test('reads the type from content split in small chunks, and names the '
        'file text.txt as Spatie unless told', () async {
      final app = await migrated();
      await app.run(() async {
        final album = await Album.definition.query().create({'title': 'T'});
        final photo = jpeg(40, 30);
        final media = await album
            .addMediaFromStream(
              Stream.fromIterable([
                for (var i = 0; i < photo.length; i += 7)
                  photo.sublist(i, math.min(i + 7, photo.length)),
              ]),
            )
            .toMediaCollection();
        expect(media.mimeType, 'image/jpeg');
        expect(media.fileName, 'text.txt');
        expect(media.size, photo.length);
        expect(await media.bytes(), photo);
        expect(media.generatedConversions, {'thumb': true});

        final empty = await album
            .addMediaFromStream(const Stream.empty(), fileName: 'empty.txt')
            .toMediaCollection();
        expect(empty.size, 0);
        expect(empty.mimeType, 'application/x-empty');
      });
    });

    test('a stream its collection refuses leaves no file and no row', () async {
      final app = await migrated();
      await app.run(() async {
        final album = await Album.definition.query().create({'title': 'R'});
        // Refused by its name: the stream is never read.
        var listened = false;
        final unread = StreamController<List<int>>(
          onListen: () => listened = true,
        );
        await expectLater(
          album
              .addMediaFromStream(unread.stream, fileName: 'a.php.txt')
              .toMediaCollection('small'),
          throwsA(isA<FileCannotBeAdded>()),
        );
        expect(listened, isFalse);
        // Never listened to: its done event is never delivered.
        unawaited(unread.close());
        // Refused by its size, which is known once it was read.
        await expectLater(
          album
              .addMediaFromStream(
                Stream.value(Uint8List(20)),
                fileName: 'b.bin',
              )
              .toMediaCollection('small'),
          throwsA(
            isA<FileCannotBeAdded>().having(
              (e) => e.message,
              'message',
              contains('size: 20,'),
            ),
          ),
        );
        expect(await Media.query().count(), 0);
        expect(filesUnder('${dir.path}/tracked'), isEmpty);
        final small = await album
            .addMediaFromStream(Stream.value(Uint8List(9)), fileName: 'c.bin')
            .toMediaCollection('small');
        expect(small.size, 9);
      });
    });
  });

  group('addMediaFromBase64', () {
    test('with or without a data URI', () async {
      final app = await migrated();
      await app.run(() async {
        final album = await Album.definition.query().create({'title': 'B'});
        final photo = jpeg(30, 20);
        final encoded = base64.encode(photo);
        final plain = await album
            .addMediaFromBase64(encoded)
            .toMediaCollection();
        expect(plain.mimeType, 'image/jpeg');
        expect(plain.fileName, 'file.jpg');
        expect(await plain.bytes(), photo);
        final uri = await album
            .addMediaFromBase64(
              'data:image/jpeg;base64,$encoded',
              allowedMimeTypes: ['image/jpeg'],
            )
            .usingFileName('photo.jpg')
            .toMediaCollection();
        expect(uri.fileName, 'photo.jpg');
        expect(await uri.bytes(), photo);
        final named = await album
            .addMediaFromBase64(
              base64.encode(utf8.encode('hello')),
              fileName: 'hello.txt',
            )
            .toMediaCollection();
        expect(named.fileName, 'hello.txt');
        expect(named.mimeType, 'text/plain');
      });
    });

    test('refuses invalid base64 and types not allowed', () async {
      final app = await migrated();
      await app.run(() async {
        final album = await Album.definition.query().create({'title': 'I'});
        final invalid = throwsA(
          isA<FileCannotBeAdded>().having(
            (e) => e.message,
            'message',
            'Invalid base64 data provided',
          ),
        );
        // Not base64; padding missing; the URL-safe alphabet; a newline:
        // decoding and encoding again must give the input back.
        for (final data in [
          'not base64!',
          'aGVsbG8',
          '-_-_',
          'aGVs\nbG8=',
          'data:text/plain;base64,%%%',
        ]) {
          expect(() => album.addMediaFromBase64(data), invalid, reason: data);
        }
        expect(
          () => album.addMediaFromBase64(
            base64.encode(utf8.encode('hello')),
            allowedMimeTypes: ['image/png', 'image/jpeg'],
          ),
          throwsA(
            isA<FileCannotBeAdded>().having(
              (e) => e.message,
              'message',
              'File has a mime type of text/plain, while only image/png, '
                  'image/jpeg are allowed',
            ),
          ),
        );
        expect(await Media.query().count(), 0);
      });
    });
  });

  test('Media.setNewOrder numbers the media in the order given', () async {
    final app = await migrated();
    await app.run(() async {
      final album = await Album.definition.query().create({'title': 'O'});
      final added = [
        for (final name in ['a', 'b', 'c'])
          await album
              .addMediaFromBytes(utf8.encode(name), fileName: '$name.txt')
              .toMediaCollection(),
      ];
      final (a, b, c) = (added[0].id, added[1].id, added[2].id);
      Future<Map<int, int?>> orders() async => {
        for (final m in await Media.query().get()) m.id: m.orderColumn,
      };

      await Media.setNewOrder([c, a, b]);
      expect(await orders(), {c: 1, a: 2, b: 3});
      expect((await album.getMedia()).map((m) => m.fileName), [
        'c.txt',
        'a.txt',
        'b.txt',
      ]);
      // An id that is not there takes no number.
      await Media.setNewOrder([b, 999, c, a], 10);
      expect(await orders(), {b: 10, c: 11, a: 12});
      final (_, count, _) = await DB.withQueryCount(
        () => Media.setNewOrder([]),
      );
      expect(count, 0);
    });
  });

  group('a loaded media relation', () {
    Future<List<Album>> seed() async {
      final albums = <Album>[];
      for (var i = 0; i < 3; i++) {
        final album = await Album.definition.query().create({'title': '$i'});
        // Added out of order: the order column, not the id, decides.
        for (final (name, order) in [('b', 2), ('a', 1), ('c', 3), ('b2', 2)]) {
          await album
              .addMediaFromBytes(utf8.encode('$name$i'), fileName: '$name.txt')
              .setOrder(order)
              .toMediaCollection('notes');
        }
        await album
            .addMediaFromBytes(jpeg(20, 20), fileName: 'cover$i.jpg')
            .toMediaCollection('cover');
        albums.add(album);
      }
      return albums;
    }

    Future<Map<String, Object?>> readAll(Album album) async => {
      'notes': [for (final m in await album.getMedia('notes')) m.fileName],
      'filtered': [
        for (final m in await album.getMedia(
          'notes',
          (m) => m.fileName != 'b.txt',
        ))
          m.fileName,
      ],
      'none': await album.getMedia(),
      'hasNotes': await album.hasMedia('notes'),
      'hasDefault': await album.hasMedia(),
      'first': (await album.getFirstMedia('notes'))?.fileName,
      'last': (await album.getLastMedia('notes'))?.fileName,
      'url': await album.getFirstMediaUrl('cover', 'thumb'),
      'path': await album.getFirstMediaPath('cover'),
      'fallback': await album.getFirstMediaUrl('missing'),
      'coverFallback': await album.getFirstMediaUrl('default'),
    };

    test('answers with no query, as the queries would', () async {
      final app = await migrated();
      await app.run(() async {
        await seed();
        final lazy = await Album.definition.query().orderBy('id').get();
        final expected = [for (final album in lazy) await readAll(album)];
        expect(expected.first['notes'], ['a.txt', 'b.txt', 'b2.txt', 'c.txt']);
        expect(expected.first['filtered'], ['a.txt', 'b2.txt', 'c.txt']);
        expect(expected.first['last'], 'c.txt');

        // Loaded newest first, so the order of the relation is not the
        // order of the ids: the reads sort it as the query does.
        final (albums, loading, _) = await DB.withQueryCount(
          () => Album.definition.query().orderBy('id').with_({
            'media': (ModelQuery<Model> query) => query.orderByDesc('id'),
          }).get(),
        );
        expect(loading, 2);
        final (answers, count, _) = await DB.withQueryCount(
          () async => [for (final album in albums) await readAll(album)],
        );
        expect(count, 0);
        expect(answers, expected);
      });
    });

    test(
      'a media relation of other models is not read: the reads query',
      () async {
        final app = await migrated();
        await app.run(() async {
          final album = (await seed()).first;
          album.setRelation('media', ModelCollection<Album>([album]));
          expect((await album.getMedia('notes')).map((m) => m.fileName), [
            'a.txt',
            'b.txt',
            'b2.txt',
            'c.txt',
          ]);
          expect(await album.hasMedia('cover'), isTrue);
        });
      },
    );

    test('an empty media relation of other models is not read: the reads '
        'query', () async {
      final app = await migrated();
      await app.run(() async {
        final book = await Scrapbook.definition.query().create({'title': 'S'});
        await book
            .addMediaFromBytes(utf8.encode('page'), fileName: 'page.txt')
            .toMediaCollection('pages');
        await book.load(['media']);
        expect(book.related<Object?>('media'), isEmpty);
        expect(await book.hasMedia('pages'), isTrue);
        expect((await book.getMedia('pages')).map((m) => m.fileName), [
          'page.txt',
        ]);

        // An empty relation to Media is read: no query.
        await Album.definition.query().create({'title': 'E'});
        final empty = (await Album.definition.query().where('title', 'E').with_(
          ['media'],
        ).first())!;
        final (has, count, _) = await DB.withQueryCount(
          () => empty.hasMedia('notes'),
        );
        expect(has, isFalse);
        expect(count, 0);
      });
    });

    test('Model.automaticallyEagerLoad loads it for the whole page in one '
        'query', () async {
      final app = await migrated();
      await app.run(() async {
        await seed();
        Model.automaticallyEagerLoad = true;
        final albums = await Album.definition.query().orderBy('id').get();
        final (urls, count, _) = await DB.withQueryCount(
          () async => [
            for (final album in albums)
              await album.getFirstMediaUrl('cover', 'thumb'),
          ],
        );
        expect(count, 1);
        expect(urls, hasLength(3));
        expect(urls.every((u) => u.endsWith('-thumb.jpg')), isTrue);
      });
    });

    test('a single-file collection keeps one file when another instance '
        'added one since the relation was loaded', () async {
      final app = await migrated();
      await app.run(() async {
        final created = await Album.definition.query().create({'title': 'S'});
        final loaded = (await Album.definition
            .query()
            .with_(['media'])
            .whereKey(created.key)
            .first())!;
        final other = (await Album.definition
            .query()
            .whereKey(created.key)
            .first())!;
        await other
            .addMediaFromBytes(utf8.encode('one'), fileName: 'one.txt')
            .toMediaCollection('cover');
        final two = await loaded
            .addMediaFromBytes(utf8.encode('two'), fileName: 'two.txt')
            .toMediaCollection('cover');
        final rows = await Media.query()
            .where('collection_name', 'cover')
            .get();
        expect(rows.map((m) => m.id), [two.id]);
        expect((await loaded.getMedia('cover')).map((m) => m.id), [two.id]);
      });
    });

    test('follows what is added and deleted through the model', () async {
      final app = await migrated();
      await app.run(() async {
        final created = (await seed()).first;
        final album = (await Album.definition
            .query()
            .with_(['media'])
            .whereKey(created.key)
            .first())!;
        final added = await album
            .addMediaFromBytes(utf8.encode('d'), fileName: 'd.txt')
            .toMediaCollection('notes');
        final (names, count, _) = await DB.withQueryCount(
          () async => [for (final m in await album.getMedia('notes')) m.id],
        );
        expect(count, 0);
        expect(names.last, added.id);

        // A single file collection deletes the previous cover.
        final cover = await album
            .addMediaFromBytes(jpeg(20, 20), fileName: 'new.jpg')
            .toMediaCollection('cover');
        final covers = await album.getMedia('cover');
        expect(covers.map((m) => m.id), [cover.id]);
        // The row as the queued conversion left it, not the instance that
        // was saved before it ran.
        expect(covers.single.hasGeneratedConversion('queued'), isTrue);

        await album.deleteMedia(added.id);
        expect((await album.getMedia('notes')).map((m) => m.fileName), [
          'a.txt',
          'b.txt',
          'b2.txt',
          'c.txt',
        ]);
        await album.clearMediaCollectionExcept('notes', [
          (await album.getFirstMedia('notes'))!,
        ]);
        expect((await album.getMedia('notes')).map((m) => m.fileName), [
          'a.txt',
        ]);
        await album.clearMediaCollection('notes');
        expect(await album.hasMedia('notes'), isFalse);
        await album.deleteAllMedia();
        expect(await album.hasMedia('cover'), isFalse);
        expect(album.relationLoaded('media'), isTrue);
        expect(await Media.query().where('model_id', album.key).count(), 0);
      });
    });
  });
}
