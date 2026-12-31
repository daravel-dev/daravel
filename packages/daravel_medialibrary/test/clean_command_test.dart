import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_medialibrary/commands.dart';
import 'package:daravel_medialibrary/daravel_medialibrary.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:test/test.dart';

/// What `media:clean` deletes on a disk that holds more than the library, and
/// while files are added.
void main() {
  late Directory dir;
  late Application app;
  late _Note note;

  Application build() => Application.configure(basePath: dir.path)
      .withMediaLibrary()
      .withEnv({
        'APP_ENV': 'testing',
        'LOG_LEVEL': 'error',
        'QUEUE_CONNECTION': 'sync',
        'DB_DATABASE': '${dir.path}/app.sqlite',
      })
      .withModels([_Note.definition])
      .create();

  File stored(String path) => File('${dir.path}/storage/app/public/$path');

  /// A file that was written two hours ago.
  void old(String path) => stored(path)
    ..parent.createSync(recursive: true)
    ..writeAsStringSync('x')
    ..setLastModifiedSync(DateTime.now().subtract(const Duration(hours: 2)));

  /// `media:clean`, as a process of its own runs it.
  Future<int?> clean() => Zone.root.run(
    () => DartisanRunner(
      build,
      commands: mediaLibraryCommands,
    ).run(['media:clean']),
  );

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('media_clean_');
    app = build();
    await app.boot();
    await app.run(() async {
      final schema = SchemaBuilder(await DB.manager.connection());
      await schema.create('notes', (table) {
        table.id();
        table.string('title');
        table.timestamps();
      });
      await const CreateMediaTable().up(schema);
      note = await _Note.definition.query().create({'title': 'A'});
    });
  });

  tearDown(() async {
    await app.shutdown();
    dir.deleteSync(recursive: true);
  });

  test('the conversions of a media that is renamed meanwhile stay', () async {
    late Media media;
    await app.run(() async {
      media = await note
          .addMediaFromBytes(base64.decode(_png), fileName: 'old.png')
          .toMediaCollection('images');
    });
    // Between the look for the rows and that for their files.
    _Note.read = () => app.run(() async {
      _Note.read = null;
      final row = await Media.query().findOrFail(media.id);
      row.setAttr('file_name', 'new.png');
      await row.save();
    });
    addTearDown(() => _Note.read = null);

    expect(await clean(), 0);
    expect(_Note.read, isNull);
    final directory = '${media.id}/conversions';
    expect(stored('$directory/new-thumb.jpg').existsSync(), isTrue);

    // One that no model defines goes, all the same.
    old('$directory/new-before.jpg');
    expect(await clean(), 0);
    expect(stored('$directory/new-before.jpg').existsSync(), isFalse);
    expect(stored('$directory/new-thumb.jpg').existsSync(), isTrue);
  });

  test('directories that are not of the library stay', () async {
    final others = [
      '2024/invoices/receipt.pdf',
      '2025/january.pdf',
      '2025/february.pdf',
      '0007/report.txt',
      // Without its file, no directory of a media.
      '82/conversions/photo-thumb.jpg',
      '83/responsive-images/chart.png',
    ]..forEach(old);
    final gone = [
      '81/photo.jpg',
      '81/conversions/photo-thumb.jpg',
      '81/responsive-images/photo___media_library_original_10_10.jpg',
    ]..forEach(old);

    expect(await clean(), 0);
    expect(others.where((path) => !stored(path).existsSync()), isEmpty);
    expect(gone.where((path) => stored(path).existsSync()), isEmpty);
  });

  test('a directory stays whose row names the disk otherwise', () async {
    // Laravel beside it calls the same directory `media`.
    old('81/photo.jpg');
    await app.run(() async {
      final media = await note
          .addMediaFromBytes(utf8.encode('x'), fileName: 'photo.txt')
          .toMediaCollection();
      await DB.table('media').where('id', media.id).update({
        'id': 81,
        'disk': 'media',
        'conversions_disk': 'media',
      });
    });

    expect(await clean(), 0);
    expect(stored('81/photo.jpg').existsSync(), isTrue);
  });

  test('a file added in a transaction that has not ended stays', () async {
    late Media media;
    await app.run(
      () => DB.transaction(() async {
        media = await note
            .addMediaFromBytes(utf8.encode('x'), fileName: 'report.txt')
            .toMediaCollection();
        expect(await clean(), 0);
      }),
    );
    expect(stored(media.path()).existsSync(), isTrue);
  });

  test('a file still written in such a transaction stays', () async {
    final source = StreamController<List<int>>();
    late Media media;
    await app.run(
      () => DB.transaction(() async {
        final added = note
            .addMediaFromStream(source.stream, fileName: 'report.txt')
            .toMediaCollection();
        source.add(List.filled(UploadedFile.headerLength, 65));
        final root = Directory('${dir.path}/storage/app/public');
        while (!root.existsSync() ||
            root.listSync(recursive: true).whereType<File>().isEmpty) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(await clean(), 0);
        await source.close();
        media = await added;
      }),
    );
    expect(stored(media.path()).existsSync(), isTrue);
  });
}

const String _png =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk'
    '+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==';

final class _Note extends Model with InteractsWithMedia {
  static final ModelDefinition<_Note> definition = ModelDefinition<_Note>(
    table: 'notes',
    factory: _Note.new,
    fillable: ['title'],
    observers: [const _Reads()],
  );

  /// Runs when a note is read.
  static Future<void> Function()? read;

  @override
  ModelDefinition<_Note> get modelDefinition => definition;

  @override
  void registerMediaConversions([Media? media]) =>
      addMediaConversion('thumb')
          .width(1)
          .nonQueued()
          .performOnCollections(['images']);
}

final class _Reads extends ModelObserver<_Note> {
  const _Reads();

  @override
  Future<bool?> retrieved(_Note note) async {
    await _Note.read?.call();
    return null;
  }
}
