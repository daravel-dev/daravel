// The baseline of daravel_medialibrary's uploads and image conversions
// (Blueprint #175, M0), measured before any change to the library.
//
// ```bash
// cd bench
// dart build cli -t bin/medialibrary_bench.dart -o build/medialibrary_bench
// B=build/medialibrary_bench/bundle/bin/medialibrary_bench
// $B generate --out=build/media-input          # the 24 MP JPEG, the 64 MiB file
// $B all --input=build/media-input --out=results/<date>-medialibrary/raw
// $B report --raw=results/<date>-medialibrary/raw
// ```
//
// `all` runs every scenario in processes of its own (`--processes`, 3 each
// by default), one after the other with a pause between them, so the peak
// RSS a process reports (`ProcessInfo.maxRss`, the high-water mark of the
// whole process) is that scenario's alone. It stops when the machine has
// less than `--min-available-mib` (2048) of available memory. Each process
// writes one JSON line; `report` turns the lines into the tables of the
// results README.
//
// - A: one 24 MP JPEG (6000 x 4000) added to a model with three non-queued
//   conversions (`fit(Fit.crop, 300, 200)`, `width(800)`, `width(1600)`).
// - B: eight of those uploads at once (`--concurrency`); conversions run
//   at most `MEDIA_MAX_CONCURRENT_CONVERSIONS` (`--max-concurrent`, 2 by
//   default) at a time on `Concurrency`'s workers (`--workers`, the
//   framework's default `min(CPUs, 4)` when not given).
// - C: a 64 MiB file that is not an image, to the local disk; C1 makes
//   one such upload per process, for the peak of a single upload.
// - D: a page of 20 models, `getFirstMediaUrl('cover', 'thumb')` on each;
//   the queries are counted. DE loads the page with `with_(['media'])`,
//   DA with `Model.automaticallyEagerLoad` on instead.
// - E: `package:image` alone, the calls `convertImageSync` makes, timed
//   apart: decode, resize, encode, for each of the three conversions, and
//   `convertImageSync` itself as the check of their sum.
//
// SQLite and the `public` disk live in a temporary directory (`--work`,
// the system's temporary directory by default) that is deleted after each
// process. No other database is touched.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel_medialibrary/daravel_medialibrary.dart';
import 'package:image/image.dart' as img;

const String _photoName = 'photo-24mp.jpg';
const String _blobName = 'blob-64mib.bin';
const int _photoWidth = 6000;
const int _photoHeight = 4000;
const int _blobBytes = 64 * 1024 * 1024;

/// The conversions every scenario uses, as a model declares them.
List<Conversion> _conversions() => [
  Conversion('thumb').fit(Fit.crop, 300, 200).nonQueued(),
  Conversion('w800').width(800).performOnCollections(['photos']).nonQueued(),
  Conversion('w1600').width(1600).performOnCollections(['photos']).nonQueued(),
];

final class Post extends Model with InteractsWithMedia {
  static final ModelDefinition<Post> definition = ModelDefinition<Post>(
    table: 'posts',
    factory: Post.new,
    fillable: ['title'],
    observers: [MediaObserver<Post>()],
    // As `InteractsWithMedia.mediaRelation` declares it; spelled out so
    // the same bench builds against a library without that name.
    relations: {
      'media': () =>
          MorphMany<Media>(() => Media.definition, morphName: 'model'),
    },
  );

  @override
  ModelDefinition<Post> get modelDefinition => Post.definition;

  @override
  void registerMediaConversions([Media? media]) {
    addMediaConversion('thumb').fit(Fit.crop, 300, 200).nonQueued();
    addMediaConversion('w800')
        .width(800)
        .performOnCollections(['photos'])
        .nonQueued();
    addMediaConversion('w1600')
        .width(1600)
        .performOnCollections(['photos'])
        .nonQueued();
  }
}

final class CreatePosts extends Migration {
  const CreatePosts();

  @override
  String get name => '2026_01_01_000000_create_posts';

  @override
  Future<void> up(SchemaBuilder schema) => schema.create('posts', (table) {
    table.id();
    table.string('title');
    table.timestamps();
  });

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('posts');
}

Future<void> main(List<String> args) async {
  if (args.isEmpty) {
    stderr.writeln(
      'usage: medialibrary_bench generate|scenario|all|report [--options]',
    );
    exitCode = 64;
    return;
  }
  final options = _options(args.skip(1));
  switch (args.first) {
    case 'generate':
      await _generate(options['out'] ?? 'build/media-input');
    case 'scenario':
      stdout.writeln(jsonEncode(await _scenario(options)));
    case 'all':
      await _all(options);
    case 'report':
      stdout.write(_report(options['raw'] ?? 'raw'));
    default:
      stderr.writeln('unknown command ${args.first}');
      exitCode = 64;
  }
}

Map<String, String> _options(Iterable<String> args) => {
  for (final arg in args)
    if (arg.startsWith('--'))
      arg.substring(2).split('=').first: arg.contains('=')
          ? arg.substring(arg.indexOf('=') + 1)
          : 'true',
};

// ---------------------------------------------------------------------------
// Input files, generated the same way every time.

/// xorshift32: the same numbers on every machine.
final class _Random {
  _Random(this._state);

  int _state;

  int next() {
    var x = _state;
    x ^= (x << 13) & 0xffffffff;
    x ^= x >> 17;
    x ^= (x << 5) & 0xffffffff;
    return _state = x & 0xffffffff;
  }
}

Future<void> _generate(String out) async {
  Directory(out).createSync(recursive: true);
  final photo = File('$out/$_photoName');
  final watch = Stopwatch()..start();
  photo.writeAsBytesSync(_photo());
  stderr.writeln(
    'wrote ${photo.path}: ${photo.lengthSync()} bytes '
    'in ${watch.elapsed.inMilliseconds} ms',
  );
  final random = _Random(0x9e3779b9);
  final blob = Uint8List(_blobBytes);
  final words = blob.buffer.asUint32List();
  for (var i = 0; i < words.length; i++) {
    words[i] = random.next();
  }
  // Not an image or any type the content detection knows.
  blob.setAll(0, ascii.encode('DARAVEL-BENCH-BLOB'));
  File('$out/$_blobName').writeAsBytesSync(blob);
  stderr.writeln('wrote $out/$_blobName: ${blob.length} bytes');
}

/// A 6000 x 4000 photo-like JPEG: smooth gradients, large soft shapes and
/// fine grain, so it compresses as a photo does and not as a flat colour.
Uint8List _photo() {
  const w = _photoWidth;
  const h = _photoHeight;
  final image = img.Image(width: w, height: h);
  final bytes = image.data!.buffer.asUint8List();
  final random = _Random(0x2545f491);
  // Soft discs of colour, as objects in a scene.
  final discs = [
    for (var i = 0; i < 40; i++)
      (
        x: random.next() % w,
        y: random.next() % h,
        r: 200 + random.next() % 900,
        c: [random.next() % 256, random.next() % 256, random.next() % 256],
      ),
  ];
  var o = 0;
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      var r = 40 + 160 * x / w;
      var g = 30 + 150 * y / h;
      var b = 90 + 60 * math.sin(x / 270 + y / 410);
      for (final d in discs) {
        final dx = x - d.x;
        final dy = y - d.y;
        final dist2 = dx * dx + dy * dy;
        final r2 = d.r * d.r;
        if (dist2 < r2) {
          final t = 1 - dist2 / r2;
          r += (d.c[0] - r) * t * 0.6;
          g += (d.c[1] - g) * t * 0.6;
          b += (d.c[2] - b) * t * 0.6;
        }
      }
      // Texture: a fine pattern and sensor-like grain.
      final texture = 10 * math.sin(x / 3.1) * math.cos(y / 2.7);
      final n = random.next();
      r += texture + ((n & 0x1f) * 3 >> 2) - 12;
      g += texture + (((n >> 8) & 0x1f) * 3 >> 2) - 12;
      b += texture + (((n >> 16) & 0x1f) * 3 >> 2) - 12;
      bytes[o++] = r.round().clamp(0, 255);
      bytes[o++] = g.round().clamp(0, 255);
      bytes[o++] = b.round().clamp(0, 255);
    }
  }
  return img.encodeJpg(image, quality: 90);
}

// ---------------------------------------------------------------------------
// One scenario in this process.

Future<Map<String, Object?>> _scenario(Map<String, String> options) async {
  final id = options['id']!;
  final input = options['input'] ?? 'build/media-input';
  final iterations = int.parse(options['iterations'] ?? '10');
  final warmup = int.parse(options['warmup'] ?? '1');
  if (id == 'E') {
    return _stages(input, iterations, warmup);
  }
  final work = Directory(options['work'] ?? Directory.systemTemp.path)
      .createTempSync('daravel_media_bench_');
  final maxConcurrent = options['max-concurrent'] ?? '2';
  if (options['workers'] case final workers?) {
    Concurrency.maxWorkers = int.parse(workers);
  }
  final app = Application.configure(basePath: work.path)
      .withMediaLibrary()
      .withEnv({
        'APP_ENV': 'local',
        'APP_URL': 'https://example.test',
        'LOG_LEVEL': 'error',
        'DB_CONNECTION': 'sqlite',
        'DB_DATABASE': '${work.path}/app.sqlite',
        'FILESYSTEM_PUBLIC_ROOT': '${work.path}/public',
        'QUEUE_CONNECTION': 'sync',
        'MEDIA_MAX_FILE_SIZE': '${128 * 1024 * 1024}',
        'MEDIA_MAX_CONCURRENT_CONVERSIONS': maxConcurrent,
      })
      .withMigrations(const [CreatePosts(), CreateMediaTable()])
      .withModels([Post.definition])
      .create();
  try {
    await app.boot();
    return await app.run(() async {
      await App.make<Migrator>().run();
      final result = switch (id) {
        'A' => await _uploads(input, iterations, warmup, concurrency: 1),
        'B' => await _uploads(
          input,
          iterations,
          warmup,
          concurrency: int.parse(options['concurrency'] ?? '8'),
        ),
        'C' => await _blob(input, iterations, warmup),
        'D' => await _page(iterations, warmup, eager: options['eager']),
        _ => throw ArgumentError('unknown scenario $id'),
      };
      return {
        'scenario': id,
        'iterations': iterations,
        'warmup': warmup,
        'max_concurrent_conversions': int.parse(maxConcurrent),
        'concurrency_workers': Concurrency.maxWorkers,
        ...result,
        'max_rss': ProcessInfo.maxRss,
      };
    });
  } finally {
    await app.shutdown();
    work.deleteSync(recursive: true);
  }
}

UploadedFile _upload(String path, String name, String mime) {
  final file = File(path);
  final raf = file.openSync();
  final header = raf.readSync(UploadedFile.headerLength);
  raf.closeSync();
  // As the multipart parser hands it over: streamed to a file, its first
  // bytes kept.
  return UploadedFile.temporary(
    path: path,
    clientName: name,
    clientMimeType: mime,
    size: file.lengthSync(),
    header: header,
  );
}

/// A and B: [concurrency] uploads of the 24 MP JPEG at once, per iteration.
Future<Map<String, Object?>> _uploads(
  String input,
  int iterations,
  int warmup, {
  required int concurrency,
}) async {
  final path = '$input/$_photoName';
  final latencies = <int>[];
  final batches = <int>[];
  final queries = <int>{};
  final rssBoot = ProcessInfo.currentRss;
  for (var i = 0; i < warmup + iterations; i++) {
    final posts = [
      for (var j = 0; j < concurrency; j++)
        await Post.definition.query().create({'title': 'post $i-$j'}),
    ];
    final batch = Stopwatch()..start();
    final results = await Future.wait([
      for (final post in posts)
        () async {
          final watch = Stopwatch()..start();
          final (media, count, _) = await DB.withQueryCount(
            () => post
                .addMedia(_upload(path, 'photo.jpg', 'image/jpeg'))
                .toMediaCollection('photos'),
          );
          return (media, watch.elapsedMicroseconds, count);
        }(),
    ]);
    batch.stop();
    if (i == 0) {
      await _verify(results.first.$1);
    }
    if (i >= warmup) {
      batches.add(batch.elapsedMicroseconds);
      for (final (_, us, count) in results) {
        latencies.add(us);
        queries.add(count);
      }
    }
    for (final (media, _, _) in results) {
      await media.delete();
    }
  }
  return {
    'concurrency': concurrency,
    'latencies_us': latencies,
    'batches_us': batches,
    'queries_per_upload': queries.toList()..sort(),
    'rss_boot': rssBoot,
    'input_bytes': File(path).lengthSync(),
  };
}

/// The three conversions were made, at the sizes they should have.
Future<void> _verify(Media media) async {
  final expected = {
    'thumb': (300, 200),
    'w800': (800, 533),
    'w1600': (1600, 1067),
  };
  for (final MapEntry(key: name, value: size) in expected.entries) {
    if (!media.hasGeneratedConversion(name)) {
      throw StateError('conversion $name was not generated');
    }
    final decoded = img.decodeJpg(Uint8List.fromList(await media.bytes(name)))!;
    if ((decoded.width, decoded.height) != size) {
      throw StateError(
        '$name is ${decoded.width} x ${decoded.height}, not $size',
      );
    }
  }
}

/// C: the 64 MiB file, one upload per iteration.
Future<Map<String, Object?>> _blob(
  String input,
  int iterations,
  int warmup,
) async {
  final path = '$input/$_blobName';
  final latencies = <int>[];
  final queries = <int>{};
  final rssBoot = ProcessInfo.currentRss;
  final post = await Post.definition.query().create({'title': 'files'});
  String? mime;
  for (var i = 0; i < warmup + iterations; i++) {
    final watch = Stopwatch()..start();
    final (media, count, _) = await DB.withQueryCount(
      () => post
          .addMedia(_upload(path, 'archive.bin', 'application/octet-stream'))
          .toMediaCollection('files'),
    );
    watch.stop();
    mime = media.mimeType;
    if (media.size != _blobBytes) {
      throw StateError('stored ${media.size} bytes');
    }
    if (i >= warmup) {
      latencies.add(watch.elapsedMicroseconds);
      queries.add(count);
    }
    await media.delete();
  }
  return {
    'latencies_us': latencies,
    'queries_per_upload': queries.toList()..sort(),
    'rss_boot': rssBoot,
    'input_bytes': _blobBytes,
    'mime': mime,
  };
}

/// D: 100 models with a cover each; a page of 20, the thumb URL of each.
/// [eager] `with` loads the page with `with_(['media'])`, `auto` turns
/// `Model.automaticallyEagerLoad` on.
Future<Map<String, Object?>> _page(
  int iterations,
  int warmup, {
  String? eager,
}) async {
  final small = img.Image(width: 64, height: 48);
  img.fill(small, color: img.ColorRgb8(90, 140, 200));
  final jpeg = img.encodeJpg(small);
  for (var i = 0; i < 100; i++) {
    final post = await Post.definition.query().create({'title': 'post $i'});
    await post
        .addMedia(UploadedFile.fromBytes(jpeg, name: 'cover.jpg'))
        .toMediaCollection('cover');
  }
  final latencies = <int>[];
  final queries = <int>{};
  var urls = <String>[];
  final rssBoot = ProcessInfo.currentRss;
  for (var i = 0; i < warmup + iterations; i++) {
    final watch = Stopwatch()..start();
    Model.automaticallyEagerLoad = eager == 'auto';
    final (found, count, _) = await DB.withQueryCount(() async {
      final query = Post.definition.query();
      final page = await (eager == 'with' ? query.with_(['media']) : query)
          .paginate(page: 2, perPage: 20, path: '/posts');
      return [
        for (final post in page.items)
          await post.getFirstMediaUrl('cover', 'thumb'),
      ];
    });
    watch.stop();
    urls = found;
    if (i >= warmup) {
      latencies.add(watch.elapsedMicroseconds);
      queries.add(count);
    }
  }
  if (urls.length != 20 || urls.any((u) => !u.endsWith('cover-thumb.jpg'))) {
    throw StateError('unexpected URLs: ${urls.take(2)}');
  }
  return {
    'latencies_us': latencies,
    'queries_per_page': queries.toList()..sort(),
    'rss_boot': rssBoot,
    'models_per_page': urls.length,
  };
}

/// E: what `convertImageSync` does for each conversion, timed by stage,
/// with `package:image` called as the library calls it.
Future<Map<String, Object?>> _stages(
  String input,
  int iterations,
  int warmup,
) async {
  final bytes = File('$input/$_photoName').readAsBytesSync();
  final rssBoot = ProcessInfo.currentRss;
  // The size each conversion resizes to, by the library's rules for a
  // 6000 x 4000 image: fit(crop, 300, 200) is width(300), as the aspect
  // ratios are equal, and its canvas is then the image itself.
  const targets = {
    'thumb': (300, 200),
    'w800': (800, 533),
    'w1600': (1600, 1067),
  };
  final conversions = {for (final c in _conversions()) c.name: c};
  final stages = <String, Map<String, List<int>>>{
    for (final name in targets.keys)
      name: {'decode': [], 'resize': [], 'encode': [], 'library': []},
  };
  for (var i = 0; i < warmup + iterations; i++) {
    for (final MapEntry(key: name, value: (width, height)) in targets.entries) {
      final watch = Stopwatch()..start();
      // convertImageSync: checkedImageDecoder(...).decode(bytes), which for
      // a JPEG is a JpegDecoder held to MEDIA_MAX_IMAGE_PIXELS.
      final decoded = img.JpegDecoder(
        maxPixels: MediaLibraryConfig.defaultMaxImagePixels,
      ).decode(bytes)!;
      final exif = decoded.exif.imageIfd;
      if (exif.hasOrientation && exif.orientation != 1) {
        throw StateError('the generated photo has no orientation to bake');
      }
      exif.orientation = null;
      final decode = watch.elapsedMicroseconds;
      watch.reset();
      // _Pixels.resize.
      final resized = img.copyResize(
        decoded,
        width: width,
        height: height,
        interpolation: img.Interpolation.cubic,
      );
      final resize = watch.elapsedMicroseconds;
      watch.reset();
      // GD's default quality, as the library encodes a JPEG.
      final encoded = img.encodeJpg(resized, quality: 75);
      final encode = watch.elapsedMicroseconds;
      watch.reset();
      // The library itself, for the same conversion.
      final library = convertImageSync(bytes, conversions[name]!.manipulations);
      final whole = watch.elapsedMicroseconds;
      if (i == 0) {
        final check = img.decodeJpg(library)!;
        if ((check.width, check.height) != (width, height) || encoded.isEmpty) {
          throw StateError(
            '$name: the library made ${check.width} x ${check.height}',
          );
        }
      }
      if (i >= warmup) {
        stages[name]!['decode']!.add(decode);
        stages[name]!['resize']!.add(resize);
        stages[name]!['encode']!.add(encode);
        stages[name]!['library']!.add(whole);
      }
    }
  }
  return {
    'scenario': 'E',
    'iterations': iterations,
    'warmup': warmup,
    'stages_us': stages,
    // MediaLibrary._generate calls convertImage once per conversion, and
    // each call decodes the original: one decode per conversion.
    'decodes_per_conversion_set': targets.length,
    'input_bytes': bytes.length,
    'rss_boot': rssBoot,
    'max_rss': ProcessInfo.maxRss,
  };
}

// ---------------------------------------------------------------------------
// Every scenario, each in processes of its own.

/// The scenarios `all` runs: id, label, arguments, processes, iterations,
/// warm-up iterations. A process repeats its scenario `iterations` times.
const List<(String, String, List<String>, int, int)> _plan = [
  ('E', 'E', [], 10, 1),
  ('A', 'A', [], 20, 1),
  ('B', 'B', ['--concurrency=8', '--max-concurrent=2'], 4, 1),
  ('B', 'B4', ['--concurrency=8', '--max-concurrent=4'], 4, 1),
  ('C', 'C', [], 20, 1),
  // One upload per process: the peak of a single 64 MiB upload, without
  // the buffers earlier uploads left for the collector.
  ('C', 'C1', [], 1, 0),
  ('D', 'D', [], 200, 20),
  ('D', 'DE', ['--eager=with'], 200, 20),
  ('D', 'DA', ['--eager=auto'], 200, 20),
];

Future<void> _all(Map<String, String> options) async {
  final input = options['input'] ?? 'build/media-input';
  final out = Directory(options['out'] ?? 'raw')..createSync(recursive: true);
  final processes = int.parse(options['processes'] ?? '3');
  final pause = Duration(seconds: int.parse(options['pause'] ?? '20'));
  final minAvailable = int.parse(options['min-available-mib'] ?? '2048');
  final only = options['only']?.split(',').toSet();
  final self = Platform.script.toFilePath();
  final aot = !self.endsWith('.dart');
  for (final (id, label, extra, iterations, warmup) in _plan) {
    if (only != null && !only.contains(label)) {
      continue;
    }
    for (var p = 1; p <= processes; p++) {
      final available = _availableMib();
      if (available != null && available < minAvailable) {
        stderr.writeln(
          'stopping: $available MiB available, below $minAvailable MiB',
        );
        exitCode = 1;
        return;
      }
      final arguments = [
        if (!aot) ...['run', self],
        'scenario',
        '--id=$id',
        '--input=$input',
        '--iterations=$iterations',
        '--warmup=$warmup',
        if (options['work'] case final work?) '--work=$work',
        ...extra,
      ];
      stderr.writeln('$label process $p/$processes ($available MiB available)');
      final result = await Process.run(Platform.resolvedExecutable, arguments);
      if (result.exitCode != 0) {
        stderr
          ..write(result.stdout)
          ..write(result.stderr);
        exitCode = 1;
        return;
      }
      final line = (result.stdout as String).trim().split('\n').last;
      final json = jsonDecode(line) as Map<String, Object?>;
      json['label'] = label;
      File('${out.path}/$label-$p.json')
          .writeAsStringSync('${jsonEncode(json)}\n');
      await Future<void>.delayed(pause);
    }
  }
  stdout.write(_report(out.path));
}

int? _availableMib() {
  try {
    final line = File('/proc/meminfo')
        .readAsLinesSync()
        .firstWhere((l) => l.startsWith('MemAvailable:'));
    return int.parse(line.split(RegExp(r'\s+'))[1]) ~/ 1024;
  } on Object {
    return null;
  }
}

// ---------------------------------------------------------------------------
// The tables.

/// Nearest rank.
int _percentile(List<int> sorted, double p) =>
    sorted[math.max(0, (p / 100 * sorted.length).ceil() - 1)];

String _ms(num us) => (us / 1000).toStringAsFixed(us < 10000 ? 2 : 0);

String _mib(num bytes) => (bytes / 1024 / 1024).toStringAsFixed(0);

String _report(String raw) {
  final runs = <String, List<Map<String, Object?>>>{};
  final files = Directory(raw).listSync().whereType<File>().toList()
    ..sort((a, b) => a.path.compareTo(b.path));
  for (final file in files) {
    if (!file.path.endsWith('.json')) {
      continue;
    }
    final json = jsonDecode(file.readAsStringSync()) as Map<String, Object?>;
    runs.putIfAbsent(json['label']! as String, () => []).add(json);
  }
  List<int> ints(Iterable<Map<String, Object?>> of, String key) =>
      [for (final run in of) ...(run[key]! as List<Object?>).cast<int>()]
        ..sort();
  String range(Iterable<Map<String, Object?>> of, String key) {
    final values = [for (final run in of) run[key]! as int]..sort();
    return _mib(values.first) == _mib(values.last)
        ? _mib(values.first)
        : '${_mib(values.first)}–${_mib(values.last)}';
  }

  Set<int> distinct(Iterable<Map<String, Object?>> of, String key) => {
    for (final run in of) ...(run[key]! as List<Object?>).cast<int>(),
  };

  final out = StringBuffer();
  if (runs.keys.any(
    const {'A', 'B', 'B4', 'C', 'C1', 'D', 'DE', 'DA'}.contains,
  )) {
    out
      ..writeln(
        '| Scenario | Processes × iterations | Median | p99 | Throughput | '
        'RSS after boot | Peak RSS | Queries |',
      )
      ..writeln('| :-- | --: | --: | --: | --: | --: | --: | --: |');
  }
  for (final label in ['A', 'B', 'B4', 'C', 'C1', 'D', 'DE', 'DA']) {
    final of = runs[label];
    if (of == null) {
      continue;
    }
    final latencies = ints(of, 'latencies_us');
    final iterations = of.first['iterations'];
    final String throughput;
    final String queries;
    switch (label) {
      case 'B' || 'B4':
        final batches = ints(of, 'batches_us');
        final total = batches.fold<int>(0, (a, b) => a + b);
        final uploads = batches.length * (of.first['concurrency']! as int);
        throughput =
            '${(uploads / (total / 1e6)).toStringAsFixed(2)} uploads/s '
            '(batch of ${of.first['concurrency']}: median '
            '${_ms(_percentile(batches, 50))} ms)';
        queries = '${distinct(of, 'queries_per_upload').join(', ')} per upload';
      case 'D' || 'DE' || 'DA':
        final total = latencies.fold<int>(0, (a, b) => a + b);
        throughput =
            '${(latencies.length / (total / 1e6)).toStringAsFixed(0)} pages/s';
        queries = '${distinct(of, 'queries_per_page').join(', ')} per page';
      default:
        final total = latencies.fold<int>(0, (a, b) => a + b);
        throughput =
            '${(latencies.length / (total / 1e6)).toStringAsFixed(2)} uploads/s';
        queries = '${distinct(of, 'queries_per_upload').join(', ')} per upload';
    }
    out.writeln(
      '| $label | ${of.length} × $iterations | '
      '${_ms(_percentile(latencies, 50))} ms | '
      '${_ms(_percentile(latencies, 99))} ms | $throughput | '
      '${range(of, 'rss_boot')} MiB | ${range(of, 'max_rss')} MiB | '
      '$queries |',
    );
  }
  final e = runs['E'];
  if (e != null) {
    out
      ..writeln()
      ..writeln(
        '| E: conversion | decode | resize | encode | sum | '
        '`convertImageSync` | decode share |',
      )
      ..writeln('| :-- | --: | --: | --: | --: | --: | --: |');
    var sumDecode = 0;
    var sumResize = 0;
    var sumEncode = 0;
    var sumLibrary = 0;
    for (final name in ['thumb', 'w800', 'w1600']) {
      int median(String stage) => _percentile(
        [
          for (final run in e)
            ...(((run['stages_us']! as Map<String, Object?>)[name]!
                        as Map<String, Object?>)[stage]!
                    as List<Object?>)
                .cast<int>(),
        ]..sort(),
        50,
      );
      final decode = median('decode');
      final resize = median('resize');
      final encode = median('encode');
      final library = median('library');
      sumDecode += decode;
      sumResize += resize;
      sumEncode += encode;
      sumLibrary += library;
      final sum = decode + resize + encode;
      out.writeln(
        '| $name | ${_ms(decode)} ms | ${_ms(resize)} ms | ${_ms(encode)} ms | '
        '${_ms(sum)} ms | ${_ms(library)} ms | '
        '${(100 * decode / sum).toStringAsFixed(0)} % |',
      );
    }
    final sum = sumDecode + sumResize + sumEncode;
    out
      ..writeln(
        '| the set of three | ${_ms(sumDecode)} ms | ${_ms(sumResize)} ms | '
        '${_ms(sumEncode)} ms | ${_ms(sum)} ms | ${_ms(sumLibrary)} ms | '
        '${(100 * sumDecode / sum).toStringAsFixed(0)} % |',
      )
      ..writeln()
      ..writeln(
        'E: ${e.length} processes × ${e.first['iterations']} iterations, '
        'medians; decodes per conversion set: '
        '${e.first['decodes_per_conversion_set']}; peak RSS '
        '${range(e, 'max_rss')} MiB (after reading the file: '
        '${range(e, 'rss_boot')} MiB).',
      );
  }
  out.write(_vipsReport(files));
  return out.toString();
}

/// The lines bench/vips/run.sh wrote (`F-*.txt`).
String _vipsReport(List<File> files) {
  final out = StringBuffer();
  final line = RegExp(r'^run=\d+ wall_us=(\d+) max_rss_kb=(\d+)$');
  for (final file in files) {
    final name = file.uri.pathSegments.last;
    if (!name.startsWith('F-') || !name.endsWith('.txt')) {
      continue;
    }
    final lines = file.readAsLinesSync();
    final walls = <int>[];
    var rss = 0;
    for (final text in lines) {
      if (line.firstMatch(text) case final match?) {
        walls.add(int.parse(match[1]!));
        rss = math.max(rss, int.parse(match[2]!));
      }
    }
    if (walls.isEmpty) {
      continue;
    }
    walls.sort();
    if (out.isEmpty) {
      out
        ..writeln()
        ..writeln(
          '| F: libvips CLI (external) | Runs | Median | p99 | '
          'Peak RSS of one vips process |',
        )
        ..writeln('| :-- | --: | --: | --: | --: |');
    }
    final settings = lines.first.replaceFirst(RegExp(r'^# [^:]+: '), '');
    out.writeln(
      '| ${name.substring(0, name.length - 4)} ($settings) | '
      '${walls.length} | ${_ms(_percentile(walls, 50))} ms | '
      '${_ms(_percentile(walls, 99))} ms | '
      '${(rss / 1024).toStringAsFixed(0)} MiB |',
    );
  }
  return out.toString();
}
