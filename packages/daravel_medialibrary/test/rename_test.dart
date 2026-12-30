import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_medialibrary/daravel_medialibrary.dart';
import 'package:image/image.dart' as img;
import 'package:test/test.dart';

/// A media whose `file_name` is changed, as Spatie's
/// `MediaObserver::updating` renames its files.
void main() {
  late Directory dir;
  late Application app;
  late Disk disk;
  late _Card card;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('media_rename_');
    app = Application.configure(basePath: dir.path)
        .withMediaLibrary()
        .withEnv({
          'APP_ENV': 'testing',
          'LOG_LEVEL': 'error',
          'QUEUE_CONNECTION': 'sync',
          'DB_DATABASE': '${dir.path}/app.sqlite',
        })
        .withModels([_Card.definition])
        .create();
    await app.boot();
    await app.run(() async {
      disk = Storage.disk('public');
      final schema = SchemaBuilder(await DB.manager.connection());
      await schema.create('cards', (table) {
        table.id();
        table.string('title');
        table.timestamps();
      });
      await const CreateMediaTable().up(schema);
      card = await _Card.definition.query().create({'title': 'A'});
    });
  });

  tearDown(() async {
    await app.shutdown();
    dir.deleteSync(recursive: true);
  });
  tearDownAll(Concurrency.shutdown);

  Future<Media> photo() => card
      .addMediaFromBytes(
        img.encodePng(img.Image(width: 40, height: 20)),
        fileName: 'a.png',
      )
      .toMediaCollection();

  Future<List<String>> files() async => (await disk.files('', true))..sort();

  test('its file and its conversions go by the new name', () async {
    await app.run(() async {
      final media = await photo();
      expect(await files(), ['1/a.png', '1/conversions/a-thumb.jpg']);
      media.setAttr('file_name', 'my card.png');
      await media.save();
      // Cleaned as the name of an upload.
      expect(media.fileName, 'my-card.png');
      expect(await files(), [
        '1/conversions/my-card-thumb.jpg',
        '1/my-card.png',
      ]);
      final row = await Media.query().findOrFail(media.id);
      expect(await disk.exists(row.path()), isTrue);
      expect(await disk.exists(row.path('thumb')), isTrue);
    });
  });

  test('a new name in other letters only', () async {
    await app.run(() async {
      final media = await photo();
      await (media..setAttr('file_name', 'A.png')).save();
      expect(await files(), ['1/A.png', '1/conversions/A-thumb.jpg']);
    });
  });

  test('in a transaction that rolls back, the files keep the old '
      'one', () async {
    await app.run(() async {
      final media = await photo();
      await expectLater(
        DB.transaction(() async {
          await (media..setAttr('file_name', 'b.png')).save();
          // Another request still reads the row as it was.
          expect(await disk.exists('1/a.png'), isTrue);
          expect(await disk.exists('1/b.png'), isTrue);
          throw StateError('no');
        }),
        throwsStateError,
      );
      expect(await files(), ['1/a.png', '1/conversions/a-thumb.jpg']);
    });
  });

  test('two renames in a transaction that rolls back leave the files under '
      'the old one', () async {
    await app.run(() async {
      final media = await photo();
      await expectLater(
        DB.transaction(() async {
          await (media..setAttr('file_name', 'b.png')).save();
          await (media..setAttr('file_name', 'a.png')).save();
          throw StateError('no');
        }),
        throwsStateError,
      );
      expect(await files(), ['1/a.png', '1/conversions/a-thumb.jpg']);
    });
  });

  test('back to the old one in the same transaction', () async {
    await app.run(() async {
      final media = await photo();
      await DB.transaction(() async {
        await (media..setAttr('file_name', 'b.png')).save();
        await (media..setAttr('file_name', 'a.png')).save();
      });
      expect(await files(), ['1/a.png', '1/conversions/a-thumb.jpg']);
    });
  });

  test('a conversion that media:clean deletes before the commit goes by the '
      'new name all the same', () async {
    await app.run(() async {
      final media = await photo();
      await DB.transaction(() async {
        await (media..setAttr('file_name', 'b.png')).save();
        // The command reads the row as it was: a-thumb.jpg is the only one
        // that it expects.
        await disk.delete('1/conversions/b-thumb.jpg');
      });
      expect(await files(), ['1/b.png', '1/conversions/b-thumb.jpg']);
    });
  });

  test('a media that was read before another request renamed it', () async {
    await app.run(() async {
      final media = await photo();
      final other = await Media.query().findOrFail(media.id);
      await (other..setAttr('file_name', 'b.png')).save();
      await (media..setAttr('file_name', 'c.png')).save();
      expect(await files(), ['1/c.png', '1/conversions/c-thumb.jpg']);
    });
  });

  test('a media that was read before its conversions were made', () async {
    await app.run(() async {
      final media = await photo();
      await DB.table('media').update({'generated_conversions': '[]'});
      final before = await Media.query().findOrFail(media.id);
      await MediaLibrary.performConversions(
        await Media.query().findOrFail(media.id),
        now: true,
      );
      await (before..setAttr('file_name', 'b.png')).save();
      expect(await files(), ['1/b.png', '1/conversions/b-thumb.jpg']);
    });
  });

  test('a name that no upload may have is refused', () async {
    await app.run(() async {
      final media = await photo();
      for (final name in ['a.php', 'a.html', '..']) {
        await expectLater(
          (media..setAttr('file_name', name)).save(),
          throwsA(isA<FileCannotBeAdded>()),
          reason: name,
        );
      }
      final text = await card
          .addMediaFromBytes(utf8.encode('<p >x'), fileName: 'b.txt')
          .toMediaCollection('texts');
      await expectLater(
        (text..setAttr('file_name', 'README')).save(),
        throwsA(isA<FileCannotBeAdded>()),
      );
      expect((await Media.query().builder.orderBy('id').pluck('file_name')), [
        'a.png',
        'b.txt',
      ]);
    });
  });

  test('nor may a file have it that the application has renamed '
      'itself', () async {
    await app.run(() async {
      final text = await card
          .addMediaFromBytes(utf8.encode('<p >x'), fileName: 'b.txt')
          .toMediaCollection('texts');
      await disk.move('1/b.txt', '1/README');
      await expectLater(
        (text..setAttr('file_name', 'README')).save(),
        throwsA(isA<FileCannotBeAdded>()),
      );
      expect((await Media.query().first())!.fileName, 'b.txt');
    });
  });

  test('files that the application has renamed itself stay', () async {
    await app.run(() async {
      final media = await photo();
      await disk.move('1/a.png', '1/b.png');
      await disk.move('1/conversions/a-thumb.jpg', '1/conversions/b-thumb.jpg');
      await (media..setAttr('file_name', 'b.png')).save();
      expect(await files(), ['1/b.png', '1/conversions/b-thumb.jpg']);
    });
  });
}

final class _Card extends Model with InteractsWithMedia {
  static final ModelDefinition<_Card> definition = ModelDefinition<_Card>(
    table: 'cards',
    factory: _Card.new,
    fillable: ['title'],
  );

  @override
  ModelDefinition<_Card> get modelDefinition => definition;

  @override
  void registerMediaConversions([Media? media]) =>
      addMediaConversion('thumb').width(10);
}
