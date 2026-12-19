import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel_medialibrary/daravel_medialibrary.dart';
import 'package:daravel_medialibrary/src/file_adder.dart'
    show guardNameMatchesContent;
import 'package:test/test.dart';

/// A model with an image collection, a collection that takes any file,
/// and one that takes SVG.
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
    addMediaCollection('images').acceptsMimeTypes(['image/png', 'image/jpeg']);
    addMediaCollection('files');
    addMediaCollection('logos').acceptsMimeTypes(['image/svg+xml']);
    addMediaCollection('pages').acceptsMimeTypes(['text/html']);
  }
}

final class CreateGalleries extends Migration {
  const CreateGalleries();

  @override
  String get name => '2026_01_01_000000_create_galleries';

  @override
  Future<void> up(SchemaBuilder schema) => schema.create('galleries', (t) {
    t.id();
    t.string('title');
    t.timestamps();
  });

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('galleries');
}

/// A 1x1 PNG.
final Uint8List png = base64.decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGA'
  'WjR9awAAAABJRU5ErkJggg==',
);

/// PNG magic, then a page: an image to a check of the content, a page to a
/// browser told it is `text/html`.
final Uint8List pngThenScript = Uint8List.fromList([
  ...png.sublist(0, 16),
  ...utf8.encode('<script>alert(document.domain)</script>'),
]);

/// A refusal for the file's name, not for its collection.
final Matcher byName = isA<FileCannotBeAdded>().having(
  (e) => e.message,
  'message',
  contains('is only added under a name of its own type'),
);

void main() {
  late Directory dir;
  late Application app;

  Future<Application> boot([Map<String, String> extra = const {}]) async {
    final app = Application.configure(basePath: dir.path)
        .withMediaLibrary()
        .withEnv({
          'APP_ENV': 'testing',
          'APP_URL': 'https://example.test',
          'APP_KEY': Encrypter.generateKey(),
          'LOG_LEVEL': 'error',
          'DB_DATABASE': '${dir.path}/app.sqlite',
          'QUEUE_CONNECTION': 'sync',
          ...extra,
        })
        .withMigrations(const [CreateGalleries(), CreateMediaTable()])
        .withModels([Gallery.definition])
        .create();
    await app.boot();
    await app.run(() => App.make<Migrator>().run());
    return app;
  }

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('daravel_name_type_');
    app = await boot();
  });

  tearDown(() async {
    await app.shutdown();
    dir.deleteSync(recursive: true);
  });

  List<String> publicFiles() {
    final root = Directory('${dir.path}/storage/app/public');
    return root.existsSync()
        ? [
            for (final entity in root.listSync(recursive: true))
              if (entity is File)
                entity.path
                    .substring(root.path.length + 1)
                    .replaceAll(r'\', '/'),
          ]
        : const [];
  }

  test('an image named .html is refused: the public disk would serve it '
      'as a page', () async {
    await app.run(() async {
      final gallery = await Gallery.definition.query().create({'title': 'A'});
      Object? refused;
      try {
        final media = await gallery
            .addMediaFromBytes(pngThenScript, fileName: 'y.html')
            .toMediaCollection('images');
        // What serves the public disk (Storage.response, a web server on
        // public/storage) takes the type from the name.
        final response = await Storage.disk('public').response(media.path());
        fail(
          'stored as ${media.mimeType}, served as '
          '${response.headers.contentType}',
        );
      } on FileCannotBeAdded catch (error) {
        refused = error;
      }
      expect(
        '$refused',
        allOf(contains('y.html'), contains('text/html'), contains('image/png')),
      );
      expect(publicFiles(), isEmpty);
      expect(await Media.query().get(), isEmpty);
    });
  });

  test('on another disk (a fake in place of S3) the image named .html is '
      'refused before anything is written', () async {
    await app.run(() async {
      final s3 = Storage.fake('s3');
      final gallery = await Gallery.definition.query().create({'title': 'A'});
      await expectLater(
        gallery
            .addMediaFromBytes(pngThenScript, fileName: 'y.html')
            .toMediaCollection('images', 's3'),
        throwsA(byName),
      );
      expect(await s3.allFiles(), isEmpty);
      expect(await Media.query().get(), isEmpty);
    });
  });

  test('on every way in, before anything is written', () async {
    await app.run(() async {
      final gallery = await Gallery.definition.query().create({'title': 'A'});
      final source = File('${dir.path}/y.htm')..writeAsBytesSync(pngThenScript);
      await Storage.disk('local').put('incoming/y.svg', pngThenScript);
      final adders = <String, Future<FileAdder> Function()>{
        'bytes': () async =>
            gallery.addMediaFromBytes(pngThenScript, fileName: 'y.xhtml'),
        'upload': () async => gallery.addMedia(
          UploadedFile.fake.withContent('y.html', pngThenScript),
        ),
        'base64': () async => gallery
            .addMediaFromBase64(base64.encode(pngThenScript))
            .usingFileName('Y.HTML'),
        'stream': () async => gallery.addMediaFromStream(
          Stream.value(pngThenScript),
          fileName: 'y.js',
        ),
        'path': () => gallery.addMediaFromPath(source.path),
        'disk': () => gallery.addMediaFromDisk('incoming/y.svg', disk: 'local'),
      };
      for (final MapEntry(:key, :value) in adders.entries) {
        await expectLater(
          (await value()).toMediaCollection('images'),
          throwsA(byName),
          reason: key,
        );
      }
      expect(publicFiles(), isEmpty);
      expect(await Media.query().get(), isEmpty);
    });
  });

  test('a page, an XML document or a script under the name of another type '
      'is refused, the other way round too', () async {
    await app.run(() async {
      final gallery = await Gallery.definition.query().create({'title': 'A'});
      final cases = {
        // Text: a fragment is no page to the content check.
        'note.html': '<b>hi</b><script>alert(1)</script>',
        'feed.xml': '<b>not xml</b>',
        // A page or XML named as a script.
        'page.js': '<!DOCTYPE html><script>alert(1)</script>',
        'feed.mjs': '<?xml version="1.0"?><a/>',
        // A page, an SVG, an XML document under the name of another type.
        'page.txt': '<!DOCTYPE html><script>alert(1)</script>',
        'logo.png': '<svg xmlns="http://www.w3.org/2000/svg"></svg>',
        'data.json': '<?xml version="1.0"?><a/>',
        'README': '<html><script>alert(1)</script></html>',
      };
      for (final MapEntry(:key, :value) in cases.entries) {
        await expectLater(
          gallery
              .addMediaFromBytes(utf8.encode(value), fileName: key)
              .toMediaCollection('files'),
          throwsA(byName),
          reason: key,
        );
      }
      expect(publicFiles(), isEmpty);
    });
  });

  test('a file whose name and content agree is added: an SVG, a page, XML, '
      'and any other type under any name', () async {
    await app.run(() async {
      final gallery = await Gallery.definition.query().create({'title': 'A'});
      final svg = utf8.encode(
        '<?xml version="1.0"?><svg xmlns="http://www.w3.org/2000/svg"/>',
      );
      final logo = await gallery
          .addMediaFromBytes(svg, fileName: 'logo.svg')
          .toMediaCollection('logos');
      expect(logo.mimeType, 'image/svg+xml');
      final page = await gallery
          .addMediaFromBytes(
            utf8.encode('<!DOCTYPE html><p>Hi</p>'),
            fileName: 'Page.HTM',
          )
          .toMediaCollection('pages');
      expect(page.fileName, 'Page.HTM');
      // Every XML type is one: a GPX track read as XML.
      final track = await gallery
          .addMediaFromBytes(
            utf8.encode('<?xml version="1.0"?><gpx/>'),
            fileName: 'ride.gpx',
          )
          .toMediaCollection('files');
      expect(track.mimeType, 'text/xml');
      // A script is text to the content check: a browser runs none it is
      // sent to, only one a page includes.
      for (final name in ['app.js', 'module.mjs']) {
        final media = await gallery
            .addMediaFromBytes(utf8.encode('alert(1)'), fileName: name)
            .toMediaCollection('files');
        expect(media.mimeType, 'text/plain', reason: name);
      }
      // Three calls of three arguments are CSV to the content check.
      for (final name in ['app.js', 'module.mjs']) {
        final media = await gallery
            .addMediaFromBytes(
              utf8.encode('foo(a, b, c);\nbar(1, 2, 3);\nbaz(x, y, z);\n'),
              fileName: name,
            )
            .toMediaCollection('files');
        expect(media.mimeType, 'text/csv', reason: name);
      }
      // Neither name nor content is a page, an XML document or a script.
      for (final name in ['photo.jpg', 'photo', 'scan.bin', 'notes.txt']) {
        final media = await gallery
            .addMediaFromBytes(png, fileName: name)
            .toMediaCollection('images');
        expect(media.mimeType, 'image/png', reason: name);
      }
    });
  });

  test('every extension of the name counts, as Apache types a file by '
      'each of them', () async {
    await app.run(() async {
      final gallery = await Gallery.definition.query().create({'title': 'A'});
      for (final name in [
        'y.html.fr',
        'y.html.foo',
        'y.html.',
        'y.htm.x',
        'Y.HTML.EN',
        // Extensions of Debian's mime.types that package:mime lacks.
        'y.xhtm',
        'y.xsd.zz',
        // Any segment: Daravel does not know which one a server picks.
        'photo.svg.png',
      ]) {
        await expectLater(
          gallery
              .addMediaFromBytes(pngThenScript, fileName: name)
              .toMediaCollection('images'),
          throwsA(byName),
          reason: name,
        );
      }
      // Compressed: where Apache's `AddEncoding x-gzip .gz` is set, it
      // serves them as XML or a page with a gzip encoding, which the
      // browser undoes.
      final gzip = [0x1F, 0x8B, 0x08, 0x00, 0, 0, 0, 0, 0, 0x03];
      for (final name in ['sitemap.xml.gz', 'index.html.gz']) {
        await expectLater(
          gallery
              .addMediaFromBytes(gzip, fileName: name)
              .toMediaCollection('files'),
          throwsA(byName),
          reason: name,
        );
      }
      expect(publicFiles(), isEmpty);
      final media = await gallery
          .addMediaFromBytes(png, fileName: 'photo.2026.12.png')
          .toMediaCollection('images');
      expect(media.fileName, 'photo.2026.12.png');
    });
  });

  test('text that a browser would take for a page or XML is refused under '
      'a name of no known type', () async {
    await app.run(() async {
      final gallery = await Gallery.definition.query().create({'title': 'A'});
      final markup = {
        'README': '<p>hi</p><script>alert(1)</script>',
        'y.foo': '  <DIV>hi</DIV>',
        'z': '\u{FEFF}<!-- a comment --><svg onload="alert(1)">',
        'w.txt.': '<a href=x>x</a>',
        'v': '<script>alert(1)</script>',
      };
      for (final MapEntry(:key, :value) in markup.entries) {
        await expectLater(
          gallery
              .addMediaFromBytes(utf8.encode(value), fileName: key)
              .toMediaCollection('files'),
          throwsA(byName),
          reason: key,
        );
      }
      // Markup the content check reads as binary (a NUL, invalid UTF-8):
      // a browser still sniffs it.
      final binaryMarkup = [
        ...utf8.encode('<script>alert(document.domain)</script>'),
        0,
      ];
      final invalidUtf8 = [...utf8.encode('<p>hi</p>'), 0xC3, 0x28];
      final binaries = <String, Future<FileAdder> Function()>{
        'y': () async => gallery.addMediaFromBytes(binaryMarkup, fileName: 'y'),
        'y.foo': () async =>
            gallery.addMediaFromBytes(invalidUtf8, fileName: 'y.foo'),
        'upload y': () async =>
            gallery.addMedia(UploadedFile.fake.withContent('y', binaryMarkup)),
      };
      for (final MapEntry(:key, :value) in binaries.entries) {
        await expectLater(
          (await value()).toMediaCollection('files'),
          throwsA(byName),
          reason: key,
        );
      }
      // Binary under a known type, or not starting as markup, is added.
      for (final (name, content) in [
        ('y.pdf', binaryMarkup),
        ('z', [0, ...utf8.encode('<p>')]),
      ]) {
        final media = await gallery
            .addMediaFromBytes(content, fileName: name)
            .toMediaCollection('files');
        expect(media.mimeType, 'application/octet-stream', reason: name);
      }

      // On the ways in that know the type before reading: an upload, and
      // a file copied on its own disk.
      final markupBytes = utf8.encode('<p>hi</p>');
      await Storage.disk('public').put('incoming/README', markupBytes);
      final ways = <String, Future<FileAdder> Function()>{
        'upload': () async => gallery.addMedia(
          UploadedFile.fake.withContent('README', markupBytes),
        ),
        'stream': () async => gallery.addMediaFromStream(
          Stream.value(markupBytes),
          fileName: 'README',
        ),
        'same disk': () =>
            gallery.addMediaFromDisk('incoming/README', disk: 'public'),
      };
      for (final MapEntry(:key, :value) in ways.entries) {
        await expectLater(
          (await value()).toMediaCollection('files'),
          throwsA(byName),
          reason: key,
        );
      }
      expect(publicFiles().where((f) => f.endsWith('README')), [
        'incoming/README',
      ]);
      // A known type that is not a page: served as such, not as markup.
      final added = {
        'notes.txt': '<p>hi</p>',
        'README.md': '<!-- badges -->\n# Title',
        'NOTES': 'plain words, <b>not first</b>',
        'u': '<bx>not a tag of the list</bx>',
      };
      for (final MapEntry(:key, :value) in added.entries) {
        final media = await gallery
            .addMediaFromBytes(utf8.encode(value), fileName: key)
            .toMediaCollection('files');
        expect(media.mimeType, 'text/plain', reason: key);
      }
    });
  });

  test('the names of addMediaFromUrl and addMediaFromStream', () {
    final svg = utf8.encode('<svg xmlns="http://www.w3.org/2000/svg"/>');
    // An SVG URL without an extension is named `<name>.svg+xml`, as
    // Spatie names it: no type a server knows, so it is refused.
    expect(
      () => guardNameMatchesContent('logo.svg+xml', 'image/svg+xml', svg),
      throwsA(byName),
    );
    // addMediaFromStream's default name takes no page, SVG or XML.
    for (final type in ['text/html', 'image/svg+xml', 'text/xml']) {
      expect(
        () => guardNameMatchesContent('text.txt', type, svg),
        throwsA(byName),
        reason: type,
      );
    }
    guardNameMatchesContent('text.txt', 'text/plain', utf8.encode('hi'));
  });

  test('a script is text as PHP reads text: 8-bit and UTF-16 pass, DEL does '
      'not', () async {
    await app.run(() async {
      final gallery = await Gallery.definition.query().create({'title': 'A'});
      for (final (name, bytes) in [
        // Windows-1252: é is one byte.
        (
          'latin.js',
          [...utf8.encode('alert("caf'), 0xE9, ...utf8.encode('")')],
        ),
        (
          'wide.js',
          [
            0xFF,
            0xFE,
            for (final c in 'alert(1)'.codeUnits) ...[c, 0],
          ],
        ),
      ]) {
        final media = await gallery
            .addMediaFromBytes(bytes, fileName: name)
            .toMediaCollection('files');
        expect(media.mimeType, 'text/plain', reason: name);
      }
      await expectLater(
        gallery
            .addMediaFromBytes([
              ...utf8.encode('alert('),
              0x7F,
              ...utf8.encode(')'),
            ], fileName: 'del.js')
            .toMediaCollection('files'),
        throwsA(byName),
      );
    });
  });

  test('an image named as a script is refused', () async {
    await app.run(() async {
      final gallery = await Gallery.definition.query().create({'title': 'A'});
      for (final name in ['y.js', 'y.mjs']) {
        await expectLater(
          gallery
              .addMediaFromBytes(png, fileName: name)
              .toMediaCollection('files'),
          throwsA(byName),
          reason: name,
        );
      }
    });
  });

  test('MEDIA_CHECK_NAME_MATCHES_CONTENT=false turns the check off', () async {
    await app.shutdown();
    dir.deleteSync(recursive: true);
    dir = Directory.systemTemp.createTempSync('daravel_name_type_');
    app = await boot({'MEDIA_CHECK_NAME_MATCHES_CONTENT': 'false'});
    await app.run(() async {
      expect(MediaLibrary.config.checkNameMatchesContent, isFalse);
      expect(
        MediaLibrary.config.toMap(),
        containsPair('check_name_matches_content', false),
      );
      final gallery = await Gallery.definition.query().create({'title': 'A'});
      final media = await gallery
          .addMediaFromBytes(pngThenScript, fileName: 'y.html')
          .toMediaCollection('images');
      expect(media.mimeType, 'image/png');
      // What it turns off: the public disk serves it as a page.
      final response = await Storage.disk('public').response(media.path());
      expect(response.headers.contentType, startsWith('text/html'));
      // A direct upload too.
      final s3 = Storage.fake('s3');
      final upload = await MediaLibrary.presignUpload(
        fileName: 'z.html',
        size: pngThenScript.length,
        disk: 's3',
      );
      await s3.put(upload.path, pngThenScript);
      final claimed = await (await gallery.addMediaFromPresignedUpload(
        upload.token,
      )).toMediaCollection('images');
      expect(claimed.fileName, 'z.html');
      // The collection's own check still runs.
      await expectLater(
        gallery
            .addMediaFromBytes(
              utf8.encode('<!DOCTYPE html>'),
              fileName: 'p.png',
            )
            .toMediaCollection('images'),
        throwsA(isA<FileCannotBeAdded>()),
      );
    });
    expect(
      MediaLibraryConfig.fromEnv(Env.fromMap({})).checkNameMatchesContent,
      isTrue,
    );
  });
}
