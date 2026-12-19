import 'dart:math';
import 'dart:typed_data';

import 'package:daravel_medialibrary/daravel_medialibrary.dart';
// The walk the conversion follows before decoding; not exported.
import 'package:daravel_medialibrary/src/jpeg_walk.dart';
import 'package:image/image.dart' as img;
import 'package:test/test.dart';

/// Limits a conversion checks before it decodes that the pixel limit does
/// not cover: an image read, or made by a manipulation, has sides of at
/// most 65 535 (a long side costs time with few pixels), and a JPEG has at
/// most as many scans as its size allows (each scan is a pass over the
/// frame).
void main() {
  /// Converts [bytes] with [manipulations]; a refusal taking longer than
  /// [within] fails the test, since each refusal here comes before any
  /// large image is made.
  Object? convert(
    Uint8List bytes,
    Map<String, List<Object?>> manipulations, {
    int maxPixels = MediaLibraryConfig.defaultMaxImagePixels,
    Duration within = const Duration(seconds: 2),
  }) {
    final watch = Stopwatch()..start();
    Object? outcome;
    try {
      outcome = convertImageSync(bytes, manipulations, maxPixels: maxPixels);
    } on ImageConversionException catch (error) {
      outcome = error;
      expect(watch.elapsed, lessThan(within), reason: '$manipulations');
    }
    return outcome;
  }

  Uint8List png(int width, int height) =>
      img.encodePng(img.Image(width: width, height: height));

  final refused = isA<ImageTooLargeException>();
  final converted = isA<Uint8List>();

  test('a side longer than 65 535 is refused before decoding; 65 535 '
      'converts', () {
    expect(convert(png(1, 70000), {}), refused);
    expect(convert(png(70000, 1), {}), refused);
    expect(convert(png(1, 65535), {}), converted);
    // PNG holds such a side; it is refused all the same.
    expect(
      convert(png(1, 70000), {
        'format': ['png'],
      }),
      refused,
    );
  });

  test('a manipulation that would make a side longer than 65 535 is '
      'refused before it runs; 65 535 converts', () {
    for (final fit in [
      ['stretch', 70000, 1],
      ['stretch', 1, 70000],
      ['fill', 70000, 1],
    ]) {
      expect(
        convert(png(10, 1), {
          'fit': fit,
          'format': ['png'],
        }),
        refused,
        reason: '$fit',
      );
    }
    expect(
      convert(png(10, 1), {
        'fit': ['stretch', 65535, 1],
        'format': ['png'],
      }),
      converted,
    );
  });

  group('JPEG scans', () {
    test('an ordinary progressive JPEG of 10 scans converts', () {
      final jpeg = _progressiveJpeg(64, 48, 10);
      expect(img.JpegDecoder().decode(jpeg), isNotNull);
      expect(
        convert(jpeg, {
          'width': [32],
        }),
        converted,
      );
    });

    test('more scans than its size allows: refused before decoding', () {
      // 8 000 x 5 000 allows 16 scans at the default limit.
      expect(convert(_scansOnly(8000, 5000, 16), {}), isNot(refused));
      expect(convert(_scansOnly(8000, 5000, 17), {}), refused);
      // A small image allows many more.
      expect(convert(_scansOnly(64, 48, 17), {}), isNot(refused));
    });

    test('a second frame header after the first scan is not converted', () {
      // The first frame is 64 x 48; a second header of 8 000 x 5 000 comes
      // after the first scan, where every byte is looked at.
      expect(convert(_scansOnly(64, 48, 17), {}), isNot(refused));
      expect(
        convert(
          _scansOnly(64, 48, 17, afterFirstScan: _frameHeader(8000, 5000)),
          {},
        ),
        isNot(converted),
      );
    });

    // What a segment before the first scan carries is skipped by its
    // length.
    for (final (segment, marker) in [('APP1', 0xE1), ('COM', 0xFE)]) {
      test('20 FF DA pairs inside $segment do not count as scans', () {
        final inside = [
          for (var i = 0; i < 20; i++) ...[0xFF, 0xDA, 0x00],
        ];
        expect(
          convert(_scansOnly(8000, 5000, 1, segment: (marker, inside)), {}),
          isNot(refused),
        );
      });

      test(
        'a frame header inside $segment before the first scan is skipped',
        () {
          expect(
            convert(
              _scansOnly(
                64,
                48,
                17,
                segment: (marker, _frameHeader(8000, 5000)),
              ),
              {},
            ),
            isNot(refused),
          );
        },
      );
    }

    // `FF 00` is no marker (ITU-T T.81 B.1.1.3): the segment after it
    // (`FF FE 00 02`, an empty comment) is read.
    const stuffed = [0xFF, 0x00, 0xFF, 0xFE, 0x00, 0x02];
    for (final (name, afterStart, beforeScans) in [
      ('once before the frame header', stuffed, const <int>[]),
      ('chained before the frame header', [...stuffed, ...stuffed], <int>[]),
      ('once before the first scan', const <int>[], stuffed),
      ('chained before the first scan', <int>[], [...stuffed, ...stuffed]),
      ('alone before the frame header', [0xFF, 0x00], <int>[]),
      ('between fill bytes', [0xFF, 0xFF, 0x00, 0xFF], <int>[]),
    ]) {
      test('a stuffed byte pair $name: the scans still count', () {
        expect(
          convert(
            _scansOnly(
              8000,
              5000,
              17,
              afterStart: afterStart,
              beforeScans: beforeScans,
            ),
            {},
          ),
          isA<ImageTooLargeException>().having(
            (e) => e.message,
            'message',
            contains('scans'),
          ),
        );
      });
    }

    test('the walk counts at least the scans decoding reads (500 random '
        'headers)', () {
      // An 8 x 8 progressive JPEG of 1 001 scans: decoding stops at its
      // 1 001st ('Too many JPEG scans'), so reaching it shows it read them
      // all, and the walk must count at least as many. Random pieces go
      // after the start of image or before the first scan.
      final random = Random(406);
      final body = _progressiveJpeg(8, 8, 1001).sublist(2);
      final firstScan = _indexOf(body, const [0xFF, 0xDA]);
      List<int> content() => [
        for (var i = random.nextInt(12); i > 0; i--)
          ...switch (random.nextInt(6)) {
            0 => const [0xFF, 0xDA],
            1 => const [0xFF, 0xC2],
            2 => const [0xFF, 0x00],
            3 => const [0xFF, 0xD9],
            4 => const [0xFF],
            _ => [random.nextInt(255)],
          },
      ];
      List<int> piece() {
        switch (random.nextInt(11)) {
          case 0:
            return const [0xFF, 0x00];
          case 1:
            return stuffed;
          case 2:
            return const [0xFF];
          case 3:
            return [0xFF, 0xD0 + random.nextInt(8)];
          case 4:
            return const [0xFF, 0x01];
          case 5:
            return [random.nextInt(255)];
          case 6:
            return const [0xFF, 0xDD, 0x00, 0x04, 0x00, 0x00];
          case 7:
            return [0xFF, 0xDC + random.nextInt(4), 0x00, 0x02];
          case 8:
            return [0xFF, 0xF0 + random.nextInt(14), 0x00, 0x02];
          default:
            final inside = content();
            final marker = random.nextBool() ? 0xFE : 0xE0 + random.nextInt(16);
            return [0xFF, marker, ..._be16(2 + inside.length), ...inside];
        }
      }

      var decoderReadAll = 0;
      for (var i = 0; i < 500; i++) {
        final header = [
          for (var k = 1 + random.nextInt(4); k > 0; k--) ...piece(),
        ];
        final bytes = Uint8List.fromList(
          random.nextBool()
              ? [0xFF, 0xD8, ...header, ...body]
              : [
                  0xFF,
                  0xD8,
                  ...body.sublist(0, firstScan),
                  ...header,
                  ...body.sublist(firstScan),
                ],
        );
        var readAll = false;
        try {
          img.JpegDecoder().decode(bytes);
        } on img.ImageException catch (e) {
          readAll = e.message == 'Too many JPEG scans';
        } on Object {
          // Refused otherwise: fewer were read.
        }
        if (readAll) {
          decoderReadAll++;
          final pieces = header.map((b) => b.toRadixString(16)).join(' ');
          final (scans, _, _) = jpegScanBound(bytes, 8, 8, 40000000);
          expect(scans, greaterThanOrEqualTo(1001), reason: pieces);
          // And so the conversion refuses it before decoding: at a limit
          // of 1 000 pixels an 8 x 8 frame allows 250 scans (or the
          // the file is refused as no JPEG first), never by decoding
          // 1 000 scans first.
          expect(
            () => convertImageSync(bytes, {}, maxPixels: 1000),
            throwsA(
              isA<ImageConversionException>().having(
                (e) => e.message,
                'message',
                anyOf(
                  startsWith('The JPEG holds up to'),
                  startsWith('The file is not a known image'),
                ),
              ),
            ),
            reason: pieces,
          );
        }
      }
      print('decoding read all 1 001 scans of $decoderReadAll of 500');
      // The comparison ran on enough files to mean something.
      expect(decoderReadAll, greaterThan(100));
    });

    test('the tiles of a JPEG-compressed TIFF share one budget of scans', () {
      // A 64 x 48 tile at a limit of its pixels allows 16 scans: the
      // decoder of a tile allows 100.
      for (final compression in [7, 6]) {
        expect(
          convert(
            _jpegTiff(64, 48, [
              _progressiveJpeg(64, 48, 16),
            ], compression: compression),
            {},
            maxPixels: 64 * 48,
          ),
          converted,
          reason: 'compression $compression',
        );
        expect(
          convert(
            _jpegTiff(64, 48, [
              _progressiveJpeg(64, 48, 17),
            ], compression: compression),
            {},
            maxPixels: 64 * 48,
          ),
          isA<ImageTooLargeException>().having(
            (e) => e.message,
            'message',
            contains('scans'),
          ),
          reason: 'compression $compression',
        );
      }
      // Two tiles: 17 and 15 scans are the budget of the page, 17 and 17
      // past it, though each tile alone is within it.
      expect(
        convert(
          _jpegTiff(128, 48, [
            _progressiveJpeg(64, 48, 17),
            _progressiveJpeg(64, 48, 15),
          ]),
          {},
          maxPixels: 128 * 48,
        ),
        converted,
      );
      expect(
        convert(
          _jpegTiff(128, 48, [
            _progressiveJpeg(64, 48, 17),
            _progressiveJpeg(64, 48, 17),
          ]),
          {},
          maxPixels: 128 * 48,
        ),
        isA<ImageTooLargeException>().having(
          (e) => e.message,
          'message',
          contains('scans'),
        ),
      );
    });

    test('JPEG tiles of a TIFF that share their bytes are refused before '
        'they are walked', () {
      final tile = _progressiveJpeg(64, 48, 2);
      expect(convert(_jpegTiff(128, 96, [tile]), {}), converted);
      expect(
        convert(_jpegTiff(128, 96, [tile], shared: true), {}),
        isA<ImageTooLargeException>().having(
          (e) => e.message,
          'message',
          contains('share their bytes'),
        ),
      );
    });

    test('an EXIF thumbnail (a JPEG inside APP1) is not counted with the '
        'image', () {
      // 16 scans is what 8 000 x 5 000 allows; the thumbnail has 16 more.
      final thumbnail = _scansOnly(160, 120, 16);
      final exif = [...'Exif'.codeUnits, 0, 0, ...thumbnail];
      expect(
        convert(_scansOnly(8000, 5000, 16, segment: (0xE1, exif)), {}),
        isNot(refused),
      );
      // The image's own scans still count: one more is refused.
      expect(
        convert(_scansOnly(8000, 5000, 17, segment: (0xE1, exif)), {}),
        refused,
      );
    });
  });
}

/// A progressive frame header of [width] x [height], one component.
List<int> _frameHeader(int width, int height) => [
  0xFF, 0xC2, ..._be16(11), 8, ..._be16(height), ..._be16(width), 1, //
  1, 0x11, 0,
];

List<int> _be16(int value) => [(value >> 8) & 0xFF, value & 0xFF];

/// A grey progressive JPEG of [width] x [height] (one component) in
/// [scans] scans: DC, then AC with an end of block in every block, then
/// AC refinements.
Uint8List _progressiveJpeg(int width, int height, int scans) {
  final blocks = ((width + 7) ~/ 8) * ((height + 7) ~/ 8);
  // One bit a block, padded with ones.
  final data = Uint8List((blocks + 7) ~/ 8);
  if (blocks % 8 != 0) {
    data[data.length - 1] = (1 << (8 - blocks % 8)) - 1;
  }
  final out = BytesBuilder()
    ..add([0xFF, 0xD8])
    ..add([0xFF, 0xDB, ..._be16(67), 0, ...List.filled(64, 1)])
    ..add([
      0xFF, 0xC2, ..._be16(11), 8, ..._be16(height), ..._be16(width), 1, //
      1, 0x11, 0,
    ])
    // DC: one code of one bit, a difference of 0. AC: one code of one bit,
    // end of block.
    ..add([0xFF, 0xC4, ..._be16(19), 0x00, 1, ...List.filled(15, 0), 0x00])
    ..add([0xFF, 0xC4, ..._be16(19), 0x10, 1, ...List.filled(15, 0), 0x00])
    ..add([0xFF, 0xDA, ..._be16(8), 1, 1, 0x00, 0, 0, 0x00])
    ..add(data);
  for (var scan = 1; scan < scans; scan++) {
    out
      ..add([0xFF, 0xDA, ..._be16(8), 1, 1, 0x00, 1, 63, scan == 1 ? 1 : 0x10])
      ..add(data);
  }
  out.add([0xFF, 0xD9]);
  return out.takeBytes();
}

/// Where [part] first appears in [bytes].
int _indexOf(List<int> bytes, List<int> part) {
  for (var i = 0; i + part.length <= bytes.length; i++) {
    var found = true;
    for (var k = 0; k < part.length && found; k++) {
      found = bytes[i + k] == part[k];
    }
    if (found) {
      return i;
    }
  }
  return -1;
}

/// A JPEG header of [width] x [height] followed by [scans] empty scans: the
/// count is checked before anything is decoded. [afterStart] (bytes) goes
/// right after the start of image, [segment] (a marker and its content)
/// after the frame header, [beforeScans] (bytes) right before the first
/// scan, [afterFirstScan] (bytes) right after it.
Uint8List _scansOnly(
  int width,
  int height,
  int scans, {
  List<int> afterStart = const [],
  (int, List<int>)? segment,
  List<int> beforeScans = const [],
  List<int> afterFirstScan = const [],
}) => Uint8List.fromList([
  0xFF, 0xD8, //
  ...afterStart,
  0xFF, 0xDB, ..._be16(67), 0, ...List.filled(64, 1),
  ..._frameHeader(width, height),
  if (segment case (final marker, final content)) ...[
    0xFF,
    marker,
    ..._be16(2 + content.length),
    ...content,
  ],
  ...beforeScans,
  for (var i = 0; i < scans; i++) ...[
    0xFF, 0xDA, ..._be16(8), 1, 1, 0x00, 0, 0, 0x00, //
    if (i == 0) ...afterFirstScan,
  ],
  0xFF, 0xD9,
]);

/// A little-endian grey TIFF of [width] x [height] in tiles of 64 x 48,
/// each of [tiles] a JPEG stream ([compression] 7, or 6 for old-style
/// JPEG); a tile not given repeats the first. [shared] tiles all point at
/// the bytes of the first, written once.
Uint8List _jpegTiff(
  int width,
  int height,
  List<Uint8List> tiles, {
  int compression = 7,
  bool shared = false,
}) {
  final count = ((width + 63) ~/ 64) * ((height + 47) ~/ 48);
  final streams = [for (var i = 0; i < count; i++) tiles[i % tiles.length]];
  final tags = <int, List<int>>{
    256: [width], // ImageWidth
    257: [height], // ImageLength
    258: [8], // BitsPerSample
    259: [compression], // Compression
    262: [1], // PhotometricInterpretation: BlackIsZero
    277: [1], // SamplesPerPixel
    322: [64], // TileWidth
    323: [48], // TileLength
    324: List.filled(count, 0), // TileOffsets, set below
    325: [for (final stream in streams) stream.length], // TileByteCounts
  };
  final ifdSize = 2 + tags.length * 12 + 4;
  // Arrays of more than one LONG follow the directory, then the tiles.
  var at = 8 + ifdSize;
  final arrays = <int, int>{};
  for (final MapEntry(:key, :value) in tags.entries) {
    if (value.length > 1) {
      arrays[key] = at;
      at += value.length * 4;
    }
  }
  final offsets = <int>[];
  for (final stream in streams) {
    offsets.add(at);
    if (!shared) {
      at += stream.length;
    }
  }
  tags[324] = offsets;
  final out = BytesBuilder()..add(const [0x49, 0x49, 42, 0, 8, 0, 0, 0]);
  final ifd = ByteData(ifdSize)..setUint16(0, tags.length, Endian.little);
  var entry = 2;
  for (final key in tags.keys.toList()..sort()) {
    final value = tags[key]!;
    ifd
      ..setUint16(entry, key, Endian.little)
      ..setUint16(entry + 2, 4, Endian.little) // LONG
      ..setUint32(entry + 4, value.length, Endian.little)
      ..setUint32(
        entry + 8,
        value.length > 1 ? arrays[key]! : value.single,
        Endian.little,
      );
    entry += 12;
  }
  out.add(ifd.buffer.asUint8List());
  for (final key in tags.keys.toList()..sort()) {
    final value = tags[key]!;
    if (value.length > 1) {
      final array = ByteData(value.length * 4);
      for (final (i, v) in value.indexed) {
        array.setUint32(i * 4, v, Endian.little);
      }
      out.add(array.buffer.asUint8List());
    }
  }
  if (shared) {
    out.add(streams.first);
  } else {
    streams.forEach(out.add);
  }
  return out.takeBytes();
}
