import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel_medialibrary/commands.dart';
import 'package:daravel_medialibrary/daravel_medialibrary.dart';
import 'package:daravel_medialibrary/src/conversion.dart'
    show convertImages, convertImagesSync, imageCopies, imageDecodes;
import 'package:daravel_medialibrary/src/conversion_gate.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:image/image.dart' as img;
import 'package:test/test.dart';

/// An image of [width] x [height] with every pixel different, so a resize
/// that reads other pixels gives other bytes.
img.Image noisy(int width, int height, {int channels = 3, int seed = 1}) {
  final random = math.Random(seed);
  final image = img.Image(width: width, height: height, numChannels: channels);
  for (final pixel in image) {
    pixel
      ..r = (pixel.x * 7 + random.nextInt(60)) % 256
      ..g = (pixel.y * 5 + random.nextInt(60)) % 256
      ..b = random.nextInt(256);
    if (channels == 4) {
      pixel.a = 128 + random.nextInt(128);
    }
  }
  return image;
}

/// The originals the batch is compared on: a JPEG turned by its EXIF, a
/// PNG with alpha, an animated GIF with a palette, and a TIFF.
Map<String, Uint8List> originals() {
  final turned = noisy(240, 160)..exif.imageIfd.orientation = 6;
  final animation = noisy(90, 60, seed: 2)
    ..addFrame(noisy(90, 60, seed: 3))
    ..addFrame(noisy(90, 60, seed: 4));
  return {
    'jpeg': img.encodeJpg(turned, quality: 90),
    'png': img.encodePng(noisy(200, 130, channels: 4, seed: 5)),
    'gif': img.encodeGif(animation),
    'tiff': img.encodeTiff(noisy(150, 100, seed: 6)),
    'grey png': img.encodePng(grey(160, 110)),
    '16-bit png': img.encodePng(sixteenBit(140, 100)),
    'palette png': img.encodePng(
      img.quantize(noisy(130, 90, seed: 7), numberOfColors: 64),
    ),
  };
}

/// One channel of 8 bits, every pixel different.
img.Image grey(int width, int height) {
  final random = math.Random(8);
  final image = img.Image(width: width, height: height, numChannels: 1);
  for (final pixel in image) {
    pixel.r = (pixel.x * 3 + pixel.y + random.nextInt(40)) % 256;
  }
  return image;
}

/// Three channels of 16 bits, every pixel different.
img.Image sixteenBit(int width, int height) {
  final random = math.Random(9);
  final image = img.Image(
    width: width,
    height: height,
    format: img.Format.uint16,
  );
  for (final pixel in image) {
    pixel
      ..r = (pixel.x * 400 + random.nextInt(9000)) % 65536
      ..g = (pixel.y * 600 + random.nextInt(9000)) % 65536
      ..b = random.nextInt(65536);
  }
  return image;
}

/// Conversions of every kind, in several formats: filters before and after
/// a resize (they change the image they get in place), one that leaves the
/// image as decoded, canvases and cut-outs.
List<Map<String, List<Object?>>> conversions() => [
  (Conversion('thumb')..fit(Fit.crop, 60, 40)).manipulations,
  (Conversion('grey-first')
        ..greyscale()
        ..width(80))
      .manipulations,
  (Conversion('blur-first')
        ..blur(10)
        ..format(ImageFormat.png))
      .manipulations,
  (Conversion('as-is')..format(ImageFormat.png)).manipulations,
  (Conversion('w100')
        ..width(100)
        ..quality(90))
      .manipulations,
  (Conversion('fill')
        ..fit(Fit.fill, 120, 120)
        ..format(ImageFormat.gif))
      .manipulations,
  (Conversion('fill-max')
        ..fit(Fit.fillMax, 50, 90)
        ..format(ImageFormat.bmp))
      .manipulations,
  (Conversion('crop')
        ..crop(40, 30, CropPosition.bottomRight)
        ..greyscale()
        ..format(ImageFormat.tiff))
      .manipulations,
  (Conversion('h50-grey')
        ..height(50)
        ..greyscale()
        ..blur(4))
      .manipulations,
];

final class Shot extends Model with InteractsWithMedia {
  static final ModelDefinition<Shot> definition = ModelDefinition<Shot>(
    table: 'shots',
    factory: Shot.new,
    fillable: ['title'],
    observers: [MediaObserver<Shot>()],
  );

  @override
  ModelDefinition<Shot> get modelDefinition => Shot.definition;

  @override
  void registerMediaCollections() {
    addMediaCollection('cover').singleFile();
  }

  @override
  void registerMediaConversions([Media? media]) {
    // Files of `raw` get only the queued conversion.
    const made = ['default', 'cover'];
    addMediaConversion('thumb')
        .fit(Fit.crop, 60, 40)
        .nonQueued()
        .performOnCollections(made);
    addMediaConversion('grey')
        .greyscale()
        .width(80)
        .nonQueued()
        .performOnCollections(made);
    addMediaConversion('png')
        .format(ImageFormat.png)
        .nonQueued()
        .performOnCollections(made);
    addMediaConversion('later').width(50).queued();
  }
}

final class CreateShots extends Migration {
  const CreateShots();

  @override
  String get name => '2026_01_01_000000_create_shots';

  @override
  Future<void> up(SchemaBuilder schema) => schema.create('shots', (table) {
    table.id();
    table.string('title');
    table.timestamps();
  });

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('shots');
}

(int, int) sizeOfFile(File file) {
  final image = img.decodeImage(file.readAsBytesSync())!;
  return (image.width, image.height);
}

void main() {
  tearDownAll(Concurrency.shutdown);

  group('one decode for every conversion of an image', () {
    test('the image is decoded once, whatever the number of '
        'conversions', () {
      final bytes = originals()['jpeg']!;
      final before = imageDecodes;
      final results = convertImagesSync(bytes, conversions());
      expect(results, hasLength(conversions().length));
      expect(imageDecodes - before, 1);
    });

    for (final MapEntry(key: kind, value: bytes) in originals().entries) {
      test('each conversion of a $kind gives the bytes it gives on its '
          'own', () {
        final expected = [
          for (final manipulations in conversions())
            convertImageSync(bytes, manipulations),
        ];
        expect(convertImagesSync(bytes, conversions()), expected);
        // In the other order too: no conversion leaves its mark on the
        // image the next one starts from.
        expect(
          convertImagesSync(bytes, conversions().reversed.toList()),
          expected.reversed.toList(),
        );
      });
    }

    test('the fixtures decode as their names say', () {
      final decoded = {
        for (final MapEntry(:key, :value) in originals().entries)
          key: img.decodeImage(value)!,
      };
      expect(decoded['grey png']!.numChannels, 1);
      expect(decoded['16-bit png']!.bitsPerChannel, 16);
      expect(decoded['palette png']!.hasPalette, isTrue);
      expect(decoded['palette png']!.numFrames, 1);
      expect(decoded['gif']!.numFrames, 3);
    });

    test('a filter on the decoded image runs last, and copies it only '
        'when another such conversion runs after it', () {
      final bytes = originals()['png']!;
      final greyFirst =
          (Conversion('g')
                ..greyscale()
                ..width(80))
              .manipulations;
      final blurFirst = (Conversion('b')..blur(10)).manipulations;
      final plain = (Conversion('w')..width(80)).manipulations;
      final alone = [
        for (final each in [greyFirst, plain, blurFirst])
          convertImageSync(bytes, each),
      ];
      var copies = imageCopies;
      expect(convertImagesSync(bytes, [greyFirst, plain]), alone.sublist(0, 2));
      expect(imageCopies - copies, 0);
      copies = imageCopies;
      expect(convertImagesSync(bytes, [greyFirst, plain, blurFirst]), alone);
      expect(imageCopies - copies, 1);
      copies = imageCopies;
      expect(convertImagesSync(bytes, [plain]), [alone[1]]);
      expect(imageCopies - copies, 0);
    });

    test('a conversion run later is still made when one after it fails, '
        'and none after the failure is', () async {
      // 1 x 40 000: height(100) gives 1 x 100, width(100) would make
      // 100 x 4 000 000 pixels.
      final tall = img.encodePng(img.Image(width: 1, height: 40000));
      final greyFirst =
          (Conversion('g')
                ..greyscale()
                ..height(100))
              .manipulations;
      final tooLarge = (Conversion('w')..width(100)).manipulations;
      final small = (Conversion('h')..height(50)).manipulations;
      var batch = await convertImages(tall, [greyFirst, tooLarge, small]);
      expect(batch.converted, [convertImageSync(tall, greyFirst)]);
      expect(batch.failure?.$1, isA<ImageTooLargeException>());
      batch = await convertImages(tall, [small, greyFirst, tooLarge, small]);
      expect(batch.converted, [
        convertImageSync(tall, small),
        convertImageSync(tall, greyFirst),
      ]);
      expect(batch.failure?.$1, isA<ImageTooLargeException>());
    });

    test('on a worker, the same bytes come back', () async {
      final bytes = originals()['png']!;
      final batch = await convertImages(bytes, conversions());
      expect(batch.failure, isNull);
      expect(batch.converted, [
        for (final manipulations in conversions())
          convertImageSync(bytes, manipulations),
      ]);
      expect(activeImageConversions, 0);
    });
  });

  group('the limits still hold', () {
    Uint8List png(int width, int height) =>
        img.encodePng(img.Image(width: width, height: height));

    test('an image declaring too many pixels is refused before it is '
        'decoded', () {
      final before = imageDecodes;
      expect(
        () => convertImagesSync(png(300, 200), conversions(), maxPixels: 59999),
        throwsA(isA<ImageTooLargeException>()),
      );
      expect(imageDecodes, before);
      expect(
        convertImagesSync(png(300, 200), conversions(), maxPixels: 60000),
        hasLength(conversions().length),
      );
    });

    test('an animation of too many frames is refused before it is '
        'decoded', () {
      final animation = img.Image(width: 4, height: 4)
        ..addFrame(img.Image(width: 4, height: 4))
        ..addFrame(img.Image(width: 4, height: 4));
      final bytes = img.encodeGif(animation);
      final before = imageDecodes;
      expect(
        () => convertImagesSync(bytes, conversions(), maxFrames: 2),
        throwsA(isA<ImageTooLargeException>()),
      );
      expect(imageDecodes, before);
    });

    test('a conversion that would make too large an image is refused, '
        'the ones before it kept', () async {
      // 159 bytes, 1 x 40 000 pixels: width(100) would make 100 x 4 000 000.
      final tall = png(1, 40000);
      const toWidth100 = {
        'width': [100],
      };
      const toHeight100 = {
        'height': [100],
      };
      expect(
        () => convertImagesSync(tall, [toHeight100, toWidth100]),
        throwsA(isA<ImageTooLargeException>()),
      );
      final batch = await convertImages(tall, [
        toHeight100,
        toWidth100,
        toHeight100,
      ]);
      expect(batch.converted, hasLength(1));
      expect(batch.failure?.$1, isA<ImageTooLargeException>());
      expect(img.decodeImage(batch.converted.single)!.height, 100);
    });

    test('a conversion a full queue refuses is not run', () async {
      final big = img.encodeJpg(noisy(1500, 1000));
      const thumb = {
        'width': [100],
      };
      final first = convertImages(big, [thumb, thumb], maxConcurrent: 1);
      await expectLater(
        convertImages(big, [thumb], maxConcurrent: 1, maxQueue: 0),
        throwsA(isA<ConversionQueueFullException>()),
      );
      expect((await first).converted, hasLength(2));
    });

    test('the timeout bounds the conversions, not the wait for a turn: a '
        'media that waits longer than it still converts', () async {
      final release = Completer<void>();
      final held = conversionGate.run<void>(
        () => release.future,
        urgent: true,
        maxConcurrent: 1,
      );
      final small = img.encodePng(noisy(60, 40));
      final waiting = convertImages(
        small,
        [
          {
            'width': [30],
          },
        ],
        maxConcurrent: 1,
        timeout: const Duration(milliseconds: 200),
      );
      await Future<void>.delayed(const Duration(milliseconds: 600));
      release.complete();
      await held;
      final made = await waiting;
      expect(made.failure, isNull);
      expect(made.converted, hasLength(1));
    });

    test('conversions that run past the timeout fail, and their worker is '
        'stopped', () async {
      final big = img.encodeJpg(noisy(2000, 1500));
      const full = {
        'format': ['png'],
      };
      final clock = Stopwatch()..start();
      await expectLater(
        convertImages(
          big,
          [full, full, full],
          maxConcurrent: 1,
          timeout: const Duration(milliseconds: 50),
        ),
        throwsA(isA<TimeoutException>()),
      );
      expect(clock.elapsed, lessThan(const Duration(seconds: 2)));
      expect(activeImageConversions, 0);
      // The pool goes on with a new worker.
      expect(
        (await convertImages(big, [
          {
            'width': [30],
          },
        ])).converted,
        hasLength(1),
      );
    });
  });

  test('the queue and the timeout are read from MEDIA_CONVERSION_MAX_QUEUE '
      'and MEDIA_CONVERSION_TIMEOUT', () {
    final defaults = MediaLibraryConfig.fromEnv(Env.fromMap(const {}));
    expect(defaults.maxQueuedConversions, 64);
    expect(defaults.conversionTimeout, const Duration(minutes: 2));
    expect(const MediaLibraryConfig().maxQueuedConversions, 64);
    expect(
      const MediaLibraryConfig().conversionTimeout,
      const Duration(minutes: 2),
    );
    expect(
      const MediaLibraryConfig(conversionTimeout: null).conversionTimeout,
      isNull,
    );
    final set = MediaLibraryConfig.fromEnv(
      Env.fromMap(const {
        'MEDIA_CONVERSION_MAX_QUEUE': '3',
        'MEDIA_CONVERSION_TIMEOUT': '30',
      }),
    );
    expect(set.maxQueuedConversions, 3);
    expect(set.conversionTimeout, const Duration(seconds: 30));
    expect(set.toMap(), {
      ...defaults.toMap(),
      'max_queued_conversions': 3,
      'conversion_timeout': 30,
    });
    // No limit, as in 1.28: `none`, or 0 as HASH_QUEUE.
    for (final none in ['none', 'NONE', '0']) {
      final unbounded = MediaLibraryConfig.fromEnv(
        Env.fromMap({'MEDIA_CONVERSION_MAX_QUEUE': none}),
      );
      expect(unbounded.maxQueuedConversions, isNull, reason: none);
      expect(unbounded.toMap()['max_queued_conversions'], 'none');
    }
    expect(
      const MediaLibraryConfig(maxQueuedConversions: null).maxQueuedConversions,
      isNull,
    );
    expect(defaults.toMap()['conversion_timeout'], 120);
    expect(
      MediaLibraryConfig.fromEnv(
        Env.fromMap(const {'MEDIA_CONVERSION_TIMEOUT': '0'}),
      ).conversionTimeout,
      isNull,
    );
    for (final key in [
      'MEDIA_CONVERSION_MAX_QUEUE',
      'MEDIA_CONVERSION_TIMEOUT',
    ]) {
      expect(
        () => MediaLibraryConfig.fromEnv(Env.fromMap({key: '-1'})),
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

  group('through the media library', () {
    late Directory dir;
    late Application app;

    Application build([Map<String, String> extra = const {}]) =>
        Application.configure(basePath: dir.path)
            .withMediaLibrary()
            .withEnv({
              'APP_ENV': 'testing',
              'APP_URL': 'https://example.test',
              'LOG_LEVEL': 'error',
              'DB_DATABASE': '${dir.path}/app.sqlite',
              'QUEUE_CONNECTION': 'sync',
              // Width 60 of a 1 x 20 image makes 60 x 1 200 pixels, width 80
              // 80 x 1 600: the first fits, the second does not.
              'MEDIA_MAX_IMAGE_PIXELS': '100000',
              ...extra,
            })
            .withMigrations(const [
              CreateShots(),
              CreateJobsTable(),
              CreateMediaTable(),
            ])
            .withModels([Shot.definition])
            .create();

    setUp(() async {
      dir = Directory.systemTemp.createTempSync('daravel_media_batch_');
      app = build();
      await app.boot();
      await app.run(() => App.make<Migrator>().run());
    });

    tearDown(() async {
      await app.shutdown();
      dir.deleteSync(recursive: true);
    });

    File stored(String path) => File('${dir.path}/storage/app/public/$path');

    test('the non-queued conversions of an upload decode it once, each '
        'written as it was before, in the urgent lane', () async {
      final bytes = originals()['jpeg']!;
      final urgent = conversionGate.urgentTurns;
      final background = conversionGate.backgroundTurns;
      final decodes = imageDecodes;
      final media = await app.run(
        () => Concurrency.sync(() async {
          final shot = await Shot.definition.query().create({'title': 'a'});
          return shot
              .addMediaFromBytes(bytes, fileName: 'shot.jpg')
              .toMediaCollection();
        }),
      );
      // The three non-queued conversions, then the queued one on the sync
      // queue, which runs as a job while the upload waits: one decode
      // each, both urgent.
      expect(imageDecodes - decodes, 2);
      expect(conversionGate.urgentTurns - urgent, 2);
      expect(conversionGate.backgroundTurns - background, 0);
      final made = '${media.id}/conversions';
      expect(
        stored('$made/shot-thumb.jpg').readAsBytesSync(),
        convertImageSync(
          bytes,
          Conversion('t').fit(Fit.crop, 60, 40).manipulations,
        ),
      );
      expect(
        stored('$made/shot-grey.jpg').readAsBytesSync(),
        convertImageSync(
          bytes,
          Conversion('g').greyscale().width(80).manipulations,
        ),
      );
      expect(
        stored('$made/shot-png.png').readAsBytesSync(),
        convertImageSync(
          bytes,
          Conversion('p').format(ImageFormat.png).manipulations,
        ),
      );
      expect(
        stored('$made/shot-later.jpg').readAsBytesSync(),
        convertImageSync(bytes, Conversion('l').width(50).manipulations),
      );
      expect(media.generatedConversions, {
        'thumb': true,
        'grey': true,
        'png': true,
        'later': true,
      });
    });

    test('media:regenerate runs in the background lane', () async {
      final bytes = originals()['png']!;
      await app.run(() async {
        final shot = await Shot.definition.query().create({'title': 'a'});
        await shot
            .addMediaFromBytes(bytes, fileName: 'shot.png')
            .toMediaCollection();
      });
      final urgent = conversionGate.urgentTurns;
      final background = conversionGate.backgroundTurns;
      final runner = DartisanRunner(build, commands: mediaLibraryCommands);

      expect(await runner.run(['media:regenerate']), 0);
      expect(conversionGate.urgentTurns, urgent);
      expect(conversionGate.backgroundTurns - background, 1);
    });

    test('a conversion that fails keeps the files of those before it, and '
        'throws', () async {
      final media = await app.run(() async {
        final shot = await Shot.definition.query().create({'title': 'a'});
        return shot
            .addMediaFromBytes(originals()['png']!, fileName: 'shot.png')
            .toMediaCollection();
      });
      // A 1 x 20 PNG in place of the stored original: 'thumb' makes it
      // 60 x 1 200 before cutting it, 'grey' 80 x 1 600, past the limit.
      final made = '${media.id}/conversions';
      Directory('${dir.path}/storage/app/public/$made')
          .deleteSync(recursive: true);
      stored('${media.id}/shot.png')
          .writeAsBytesSync(img.encodePng(img.Image(width: 1, height: 20)));
      await expectLater(
        app.run(() => MediaLibrary.performConversions(media, now: true)),
        throwsA(isA<ImageTooLargeException>()),
      );
      expect(sizeOfFile(stored('$made/shot-thumb.jpg')), (60, 40));
      expect(stored('$made/shot-grey.jpg').existsSync(), isFalse);
      expect(stored('$made/shot-png.png').existsSync(), isFalse);
    });

    /// Runs [body] in an application whose `.env` adds [extra], while
    /// another conversion holds the only turn of this isolate.
    Future<void> whileBusy(
      Map<String, String> extra,
      Future<void> Function() body,
    ) async {
      final busy = build({'MEDIA_MAX_CONCURRENT_CONVERSIONS': '1', ...extra});
      await busy.boot();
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
        await busy.run(body);
      } finally {
        release.complete();
        await Future.wait(held);
        await busy.shutdown();
      }
    }

    test(
      'MEDIA_CONVERSION_MAX_QUEUE refuses an upload before it is '
      'stored: no row, no file, and the media it would replace kept',
      () async {
        final first = await app.run(() async {
          final shot = await Shot.definition.query().create({'title': 'a'});
          final media = await shot
              .addMediaFromBytes(originals()['png']!, fileName: 'first.png')
              .toMediaCollection('cover');
          return media;
        });
        await whileBusy({'MEDIA_CONVERSION_MAX_QUEUE': '1'}, () async {
          final shot = await Shot.definition.query().find(1);
          await expectLater(
            shot!
                .addMediaFromBytes(originals()['png']!, fileName: 'second.png')
                .toMediaCollection('cover'),
            throwsA(isA<ConversionQueueFullException>()),
          );
          final rows = await Media.query().get();
          expect([for (final media in rows) media.id], [first.id]);
        });
        expect(
          [
            for (final entry in Directory(
              '${dir.path}/storage/app/public',
            ).listSync())
              entry.uri.pathSegments.where((s) => s.isNotEmpty).last,
          ],
          ['${first.id}'],
        );
        expect(stored('${first.id}/first.png').existsSync(), isTrue);
        expect(
          stored('${first.id}/conversions/first-thumb.jpg').existsSync(),
          isTrue,
        );
      },
    );

    test('a full queue does not refuse an upload with nothing to convert '
        'while it is added', () async {
      await whileBusy(
        {'MEDIA_CONVERSION_MAX_QUEUE': '1', 'QUEUE_CONNECTION': 'database'},
        () async {
          final shot = await Shot.definition.query().create({'title': 'a'});
          await shot
              .addMediaFromBytes(utf8.encode('notes'), fileName: 'notes.txt')
              .toMediaCollection();
          // Only the queued conversion, left on the queue.
          await shot
              .addMediaFromBytes(originals()['png']!, fileName: 'shot.png')
              .toMediaCollection('raw');
          expect(await Media.query().count(), 2);
        },
      );
    });

    for (final (collection, made) in [
      ('default', ['thumb', 'grey', 'png', 'later']),
      // On the sync queue, the queued conversion runs while it is added.
      ('raw', ['later']),
    ]) {
      test('an upload to $collection that found room is not refused when '
          'the queue fills while it is written', () async {
        final busy = build({
          'MEDIA_MAX_CONCURRENT_CONVERSIONS': '1',
          'MEDIA_CONVERSION_MAX_QUEUE': '1',
        });
        await busy.boot();
        final release = Completer<void>();
        Future<void> hold() => conversionGate.run<void>(
          () => release.future,
          urgent: true,
          maxConcurrent: 1,
        );
        // One turn running, none waiting: the upload finds room.
        final held = [hold()];
        final bytes = img.encodePng(noisy(300, 300));
        expect(bytes.length, greaterThan(UploadedFile.headerLength));
        // The first chunk is read for the type, before the check; the rest
        // while the file is written, after it.
        Stream<List<int>> source() async* {
          yield bytes.sublist(0, UploadedFile.headerLength);
          held.add(hold());
          yield bytes.sublist(UploadedFile.headerLength);
        }

        try {
          final upload = busy.run(() async {
            final shot = await Shot.definition.query().create({'title': 'a'});
            return shot
                .addMediaFromStream(source(), fileName: 'shot.png')
                .toMediaCollection(collection);
          });
          var settled = false;
          unawaited(
            upload
                .then<void>((_) {}, onError: (_) {})
                .whenComplete(() => settled = true),
          );
          while (conversionGate.waiting < 2 && !settled) {
            await Future<void>.delayed(const Duration(milliseconds: 5));
          }
          release.complete();
          final media = await upload;
          expect(media.generatedConversions, {
            for (final name in made) name: true,
          });
        } finally {
          if (!release.isCompleted) {
            release.complete();
          }
          await Future.wait(held);
          await busy.shutdown();
        }
      });
    }

    test('an upload in a transaction on the sync queue has its queued '
        'conversion made after the commit, urgent and without the bound, '
        'though the queue filled meanwhile', () async {
      final busy = build({
        'MEDIA_MAX_CONCURRENT_CONVERSIONS': '1',
        'MEDIA_CONVERSION_MAX_QUEUE': '1',
      });
      await busy.boot();
      final release = Completer<void>();
      final held = <Future<void>>[];
      final failures = <Object>[];
      final urgent = conversionGate.urgentTurns;
      final background = conversionGate.backgroundTurns;
      try {
        final added = busy.run(() async {
          Event.listen<JobFailed>((event) => failures.add(event.error));
          Event.listen<JobExceptionOccurred>(
            (event) => failures.add(event.error),
          );
          await DB.transaction(() async {
            final shot = await Shot.definition.query().create({'title': 'a'});
            await shot
                .addMediaFromBytes(originals()['png']!, fileName: 'shot.png')
                .toMediaCollection('raw');
            // Full once the upload passed its check: one turn running, one
            // waiting in the background lane.
            held
              ..add(
                conversionGate.run<void>(
                  () => release.future,
                  urgent: true,
                  maxConcurrent: 1,
                ),
              )
              ..add(
                conversionGate.run<void>(
                  () => release.future,
                  urgent: false,
                  maxConcurrent: 1,
                ),
              );
          });
          return Media.query().first();
        });
        var settled = false;
        unawaited(
          added
              .then<void>((_) {}, onError: (_) {})
              .whenComplete(() => settled = true),
        );
        while (conversionGate.waiting < 2 && !settled) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        release.complete();
        final media = await added;
        expect(failures, isEmpty);
        expect(media!.generatedConversions, {'later': true});
        // The held turn and the job's.
        expect(conversionGate.urgentTurns - urgent, 2);
        expect(conversionGate.backgroundTurns - background, 1);
      } finally {
        if (!release.isCompleted) {
          release.complete();
        }
        await Future.wait(held);
        await busy.shutdown();
      }
    });

    test('a listener run while an upload is added gets no share of its '
        'lane', () async {
      final busy = build({'QUEUE_CONNECTION': 'sync'});
      await busy.boot();
      try {
        await busy.run(() async {
          final shot = await Shot.definition.query().create({'title': 'a'});
          final other = await shot
              .addMediaFromBytes(originals()['png']!, fileName: 'other.png')
              .toMediaCollection('raw');
          int? backgroundTurns;
          Event.listen<JobProcessing>((event) async {
            final before = conversionGate.backgroundTurns;
            await MediaLibrary.performConversions(
              other,
              now: true,
              urgent: false,
            );
            backgroundTurns = conversionGate.backgroundTurns - before;
          }, once: true);
          await shot
              .addMediaFromBytes(originals()['png']!, fileName: 'shot.png')
              .toMediaCollection('raw');
          expect(backgroundTurns, 1);
        });
      } finally {
        await busy.shutdown();
      }
    });

    test('the job of an upload is marked only for the sync queue', () async {
      for (final (connection, marked) in [
        ('sync', true),
        ('database', false),
      ]) {
        final busy = build({'QUEUE_CONNECTION': connection});
        await busy.boot();
        try {
          await busy.run(() async {
            final fake = Queue.fake();
            final shot = await Shot.definition.query().create({'title': 'a'});
            await shot
                .addMediaFromBytes(originals()['png']!, fileName: 'shot.png')
                .toMediaCollection('raw');
            final jobs = fake.pushedJobs<PerformConversionsJob>();
            expect(jobs.single.forCheckedUpload, marked, reason: connection);
            // The application's own call is never marked.
            await MediaLibrary.performConversions(
              (await Media.query().first())!,
            );
            expect(
              fake.pushedJobs<PerformConversionsJob>().last.forCheckedUpload,
              isFalse,
            );
          });
        } finally {
          await busy.shutdown();
        }
      }
    });

    test('a marked job on a queue worker waits in the background lane, '
        'within the bound', () async {
      final media = await app.run(() async {
        final shot = await Shot.definition.query().create({'title': 'a'});
        return shot
            .addMediaFromBytes(originals()['png']!, fileName: 'shot.png')
            .toMediaCollection('raw');
      });
      final job = PerformConversionsJob(
        media.id,
        conversions: ['later'],
        forCheckedUpload: true,
      );
      JobContext context(String connection) => JobContext(
        id: 1,
        attempt: 1,
        queue: 'default',
        connection: connection,
        payload: job.toJson(),
      );
      await whileBusy({'MEDIA_CONVERSION_MAX_QUEUE': '1'}, () async {
        await expectLater(
          job.handle(context('database')),
          throwsA(isA<ConversionQueueFullException>()),
        );
      });
      final background = conversionGate.backgroundTurns;
      await app.run(() => job.handle(context('database')));
      expect(conversionGate.backgroundTurns - background, 1);
      final urgent = conversionGate.urgentTurns;
      await app.run(() => job.handle(context('sync')));
      expect(conversionGate.urgentTurns - urgent, 1);
    });

    test('the mark is in the payload, and a payload without it reads as '
        'unmarked', () {
      final marked = PerformConversionsJob(
        7,
        conversions: ['thumb'],
        forCheckedUpload: true,
      );
      expect(
        PerformConversionsJob.fromJson(marked.toJson()).forCheckedUpload,
        isTrue,
      );
      final unmarked = PerformConversionsJob(7);
      expect(unmarked.toJson(), {
        'media_id': 7,
        'conversions': null,
        'only_missing': false,
      });
      final old = PerformConversionsJob.fromJson({
        'media_id': 7,
        'conversions': ['thumb'],
        'only_missing': true,
      });
      expect(old.forCheckedUpload, isFalse);
      expect(old.conversions, ['thumb']);
      expect(old.onlyMissing, isTrue);
    });

    test('on the sync queue, the queued conversion of an upload goes ahead '
        'of a waiting background turn', () async {
      final busy = build({
        'MEDIA_MAX_CONCURRENT_CONVERSIONS': '1',
        'MEDIA_CONVERSION_MAX_QUEUE': 'none',
      });
      await busy.boot();
      final release = Completer<void>();
      final held = conversionGate.run<void>(
        () => release.future,
        urgent: true,
        maxConcurrent: 1,
      );
      final urgentBefore = conversionGate.urgentTurns;
      int? urgentAhead;
      final background = conversionGate.run<void>(
        () async => urgentAhead = conversionGate.urgentTurns - urgentBefore,
        urgent: false,
        maxConcurrent: 1,
      );
      try {
        final upload = busy.run(() async {
          final shot = await Shot.definition.query().create({'title': 'a'});
          return shot
              .addMediaFromBytes(originals()['png']!, fileName: 'shot.png')
              .toMediaCollection('raw');
        });
        while (conversionGate.waiting < 2) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        release.complete();
        final media = await upload;
        await background;
        expect(media.generatedConversions, {'later': true});
        expect(urgentAhead, 1);
      } finally {
        if (!release.isCompleted) {
          release.complete();
        }
        await held;
        await background;
        await busy.shutdown();
      }
    });

    test('on the sync queue, a full queue refuses an upload with queued '
        'conversions before it is stored', () async {
      await whileBusy({'MEDIA_CONVERSION_MAX_QUEUE': '1'}, () async {
        final shot = await Shot.definition.query().create({'title': 'a'});
        await expectLater(
          shot
              .addMediaFromBytes(originals()['png']!, fileName: 'shot.png')
              .toMediaCollection('raw'),
          throwsA(isA<ConversionQueueFullException>()),
        );
        expect(await Media.query().count(), 0);
      });
    });

    test('MEDIA_CONVERSION_TIMEOUT does not count the wait for a turn: a '
        'media that waits longer than it converts', () async {
      final busy = build({
        'MEDIA_MAX_CONCURRENT_CONVERSIONS': '1',
        'MEDIA_CONVERSION_TIMEOUT': '1',
      });
      await busy.boot();
      final release = Completer<void>();
      final held = conversionGate.run<void>(
        () => release.future,
        urgent: true,
        maxConcurrent: 1,
      );
      final releasing = Future<void>.delayed(
        const Duration(milliseconds: 1500),
        release.complete,
      );
      try {
        final media = await busy.run(() async {
          final shot = await Shot.definition.query().create({'title': 'a'});
          return shot
              .addMediaFromBytes(originals()['png']!, fileName: 'shot.png')
              .toMediaCollection();
        });
        expect(release.isCompleted, isTrue);
        expect(
          stored('${media.id}/conversions/shot-thumb.jpg').existsSync(),
          isTrue,
        );
      } finally {
        await releasing;
        await held;
        await busy.shutdown();
      }
    });

    test('a full queue refuses before the original is read', () async {
      final media = await app.run(() async {
        final shot = await Shot.definition.query().create({'title': 'a'});
        return shot
            .addMediaFromBytes(originals()['png']!, fileName: 'shot.png')
            .toMediaCollection();
      });
      // Reading it now would fail otherwise.
      stored('${media.id}/shot.png').deleteSync();
      await whileBusy({'MEDIA_CONVERSION_MAX_QUEUE': '1'}, () async {
        await expectLater(
          MediaLibrary.performConversions(media, now: true),
          throwsA(isA<ConversionQueueFullException>()),
        );
      });
    });

    test('a full queue answers 503 with Retry-After', () async {
      final web = Application.configure(basePath: dir.path)
          .withMediaLibrary()
          .withEnv({
            'APP_ENV': 'testing',
            'APP_URL': 'https://example.test',
            'LOG_CHANNEL': 'null',
            'DB_DATABASE': '${dir.path}/app.sqlite',
            'QUEUE_CONNECTION': 'sync',
            'MEDIA_MAX_CONCURRENT_CONVERSIONS': '1',
            'MEDIA_CONVERSION_MAX_QUEUE': '1',
          })
          .withModels([Shot.definition])
          .withRouting(
            apiPrefix: '',
            api: (router) => router.post('/shots', (request) async {
              final shot = await Shot.definition.query().create({'title': 'a'});
              await shot
                  .addMediaFromBytes(originals()['png']!, fileName: 'shot.png')
                  .toMediaCollection();
              return {'ok': true};
            }),
          )
          .create();
      await web.boot();
      final release = Completer<void>();
      final held = [
        for (var i = 0; i < 2; i++)
          conversionGate.run<void>(
            () => release.future,
            urgent: true,
            maxConcurrent: 1,
          ),
      ];
      try {
        final response = await TestClient(web).post('/shots');
        response
          ..assertStatus(503)
          ..assertHeader('Retry-After');
        expect(response.headers['Retry-After'], anyOf('1', '2', '3'));
        expect(await web.run(() => Media.query().count()), 0);
      } finally {
        release.complete();
        await Future.wait(held);
        await web.shutdown();
      }
    });
  });
}
