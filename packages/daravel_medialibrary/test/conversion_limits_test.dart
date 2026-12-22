import 'dart:async';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel_medialibrary/daravel_medialibrary.dart';
import 'package:image/image.dart' as img;
import 'package:test/test.dart';

/// The header of a PNG that declares [width] x [height] pixels of
/// [colorType] (RGBA by default) and [bits] a sample, and no pixel data: a
/// header is all the size check reads.
Uint8List pngHeader(int width, int height, {int bits = 8, int colorType = 6}) {
  final out = BytesBuilder(copy: false)
    ..add(const [137, 80, 78, 71, 13, 10, 26, 10]);
  void chunk(String type, List<int> data) {
    final body = [...type.codeUnits, ...data];
    out
      ..add((ByteData(4)..setUint32(0, data.length)).buffer.asUint8List())
      ..add(body)
      ..add((ByteData(4)..setUint32(0, crc32(body))).buffer.asUint8List());
  }

  chunk(
    'IHDR',
    (ByteData(13)
          ..setUint32(0, width)
          ..setUint32(4, height)
          ..setUint8(8, bits)
          ..setUint8(9, colorType))
        .buffer
        .asUint8List(),
  );
  chunk('IEND', const []);
  return out.takeBytes();
}

/// The CRC-32 of [bytes], as PNG chunks carry it.
int crc32(List<int> bytes) {
  var crc = 0xffffffff;
  for (final byte in bytes) {
    crc ^= byte;
    for (var k = 0; k < 8; k++) {
      crc = (crc & 1) != 0 ? 0xedb88320 ^ (crc >> 1) : crc >> 1;
    }
  }
  return crc ^ 0xffffffff;
}

/// A little-endian TIFF of 8-bit grey pages of the given sizes. Only the
/// first page's pixels are in the file: the header is what is checked.
Uint8List tiff(List<(int, int)> pages) {
  final out = BytesBuilder()..add(const [0x49, 0x49, 42, 0, 8, 0, 0, 0]);
  var offset = 8;
  for (final (index, (width, height)) in pages.indexed) {
    const entries = 8;
    final ifdSize = 2 + entries * 12 + 4;
    final data = offset + ifdSize;
    final last = index == pages.length - 1;
    final ifd = ByteData(ifdSize)..setUint16(0, entries, Endian.little);
    var at = 2;
    void entry(int tag, int value) {
      ifd
        ..setUint16(at, tag, Endian.little)
        ..setUint16(at + 2, 4, Endian.little) // LONG
        ..setUint32(at + 4, 1, Endian.little)
        ..setUint32(at + 8, value, Endian.little);
      at += 12;
    }

    entry(256, width); // ImageWidth
    entry(257, height); // ImageLength
    entry(258, 8); // BitsPerSample
    entry(259, 1); // Compression: none
    entry(262, 1); // PhotometricInterpretation: BlackIsZero
    entry(273, data); // StripOffsets
    entry(278, height); // RowsPerStrip
    entry(279, width * height); // StripByteCounts
    final pixels = index == 0 ? width * height : 0;
    ifd.setUint32(at, last ? 0 : data + pixels, Endian.little);
    out
      ..add(ifd.buffer.asUint8List())
      ..add(Uint8List(pixels));
    offset = data + pixels;
  }
  return out.takeBytes();
}

/// A little-endian TIFF of one page with [tags] (each a LONG) and [data],
/// whose offset and length go in [offsetsTag] and [countsTag]: strips
/// (273, 279) or tiles (324, 325).
Uint8List tiffPage(
  Map<int, int> tags,
  List<int> data, {
  int offsetsTag = 273,
  int countsTag = 279,
}) {
  final all = {...tags, offsetsTag: 0, countsTag: data.length};
  final ifdSize = 2 + all.length * 12 + 4;
  final ifd = ByteData(ifdSize)..setUint16(0, all.length, Endian.little);
  var at = 2;
  for (final tag in all.keys.toList()..sort()) {
    ifd
      ..setUint16(at, tag, Endian.little)
      ..setUint16(at + 2, 4, Endian.little) // LONG
      ..setUint32(at + 4, 1, Endian.little)
      ..setUint32(
        at + 8,
        tag == offsetsTag ? 8 + ifdSize : all[tag]!,
        Endian.little,
      );
    at += 12;
  }
  return (BytesBuilder()
        ..add(const [0x49, 0x49, 42, 0, 8, 0, 0, 0])
        ..add(ifd.buffer.asUint8List())
        ..add(data))
      .takeBytes();
}

/// A one-page RGB(A) TIFF of [width] x [height] pixels of [samples]
/// samples of [bits] bits, of [sampleFormat] (1 unsigned, 3 floating
/// point), in one LZW strip that holds no data: the decoder reads zeros.
Uint8List tiffOf(
  int width,
  int height, {
  required int bits,
  int samples = 4,
  int sampleFormat = 1,
}) => tiffPage(
  {
    256: width, // ImageWidth
    257: height, // ImageLength
    258: bits, // BitsPerSample
    259: 5, // Compression: LZW
    262: 2, // PhotometricInterpretation: RGB
    277: samples, // SamplesPerPixel
    278: height, // RowsPerStrip
    339: sampleFormat, // SampleFormat
  },
  const [0x80, 0x40, 0x40], // LZW: clear, end of information
);

/// A PNG of [width] x [height] pixels of [numChannels] channels of 16 bits.
Uint8List png16(int width, int height, {int numChannels = 4}) {
  final bytes = img.encodePng(
    img.Image(
      width: width,
      height: height,
      format: img.Format.uint16,
      numChannels: numChannels,
    ),
  );
  final info = img.PngDecoder().startDecode(bytes)! as img.PngInfo;
  expect(info.bits, 16);
  return bytes;
}

/// The header of a GIF of [width] x [height] pixels, without frames.
Uint8List gifHeader(int width, int height) => Uint8List.fromList([
  ...'GIF89a'.codeUnits,
  width & 0xff, width >> 8, // logical screen width
  height & 0xff, height >> 8, // logical screen height
  0, 0, 0, // no global color table, background, aspect ratio
  0x3b, // trailer
]);

/// A little-endian TIFF structure of [directories] directories of
/// [tags] entries each, every entry a RATIONAL that points at the same
/// [shared] bytes, as a file or as an EXIF block.
Uint8List sharedTiff(
  int directories,
  int shared, {
  List<int> tags = const [
    256, 257, 258, 259, 262, 266, 273, 277, 278, 279, 292, 293, 317, //
    320, 322, 338, 339,
  ],
}) {
  final count = shared ~/ 8;
  final ifdSize = 2 + 12 * tags.length + 4;
  final sharedAt = 8 + directories * ifdSize;
  final out = BytesBuilder()..add(const [0x49, 0x49, 42, 0, 8, 0, 0, 0]);
  for (var i = 0; i < directories; i++) {
    final ifd = ByteData(ifdSize)..setUint16(0, tags.length, Endian.little);
    var at = 2;
    for (final tag in tags) {
      ifd
        ..setUint16(at, tag, Endian.little)
        ..setUint16(at + 2, 5, Endian.little) // RATIONAL
        ..setUint32(at + 4, count, Endian.little)
        ..setUint32(at + 8, sharedAt, Endian.little);
      at += 12;
    }
    ifd.setUint32(
      at,
      i == directories - 1 ? 0 : 8 + (i + 1) * ifdSize,
      Endian.little,
    );
    out.add(ifd.buffer.asUint8List());
  }
  final values = ByteData(count * 8);
  for (var i = 0; i < count; i++) {
    values
      ..setUint32(i * 8, 1, Endian.little)
      ..setUint32(i * 8 + 4, 1, Endian.little);
  }
  return (out..add(values.buffer.asUint8List())).takeBytes();
}

/// A little-endian TIFF of [directories] pages of 1 x 1 8-bit grey, each
/// with [entries] directory entries, most of them filler tags.
Uint8List tiffDense(int directories, int entries) {
  const page = {
    256: 1, 257: 1, 258: 8, 259: 1, 262: 1, 273: 8, 277: 1, 278: 1, 279: 1, //
  };
  final tags = [
    ...page.keys,
    for (var tag = 1000; tag < 1000 + entries - page.length; tag++) tag,
  ];
  final ifdSize = 2 + 12 * entries + 4;
  final out = BytesBuilder()..add(const [0x49, 0x49, 42, 0, 8, 0, 0, 0]);
  for (var i = 0; i < directories; i++) {
    final ifd = ByteData(ifdSize)..setUint16(0, entries, Endian.little);
    var at = 2;
    for (final tag in tags) {
      ifd
        ..setUint16(at, tag, Endian.little)
        ..setUint16(at + 2, 3, Endian.little) // SHORT
        ..setUint32(at + 4, 1, Endian.little)
        ..setUint32(at + 8, page[tag] ?? 1, Endian.little);
      at += 12;
    }
    ifd.setUint32(
      at,
      i == directories - 1 ? 0 : 8 + (i + 1) * ifdSize,
      Endian.little,
    );
    out.add(ifd.buffer.asUint8List());
  }
  return out.takeBytes();
}

/// A PNG chunk of [type] and [data], with its length and CRC.
List<int> pngChunk(String type, List<int> data) {
  final body = [...type.codeUnits, ...data];
  return [
    ...(ByteData(4)..setUint32(0, data.length)).buffer.asUint8List(),
    ...body,
    ...(ByteData(4)..setUint32(0, crc32(body))).buffer.asUint8List(),
  ];
}

/// An animation of [frames] frames of 1 x 1.
img.Image animationOf(int frames) {
  final animation = img.Image(width: 1, height: 1, numChannels: 4);
  for (var i = 1; i < frames; i++) {
    animation.addFrame(img.Image(width: 1, height: 1, numChannels: 4));
  }
  return animation;
}

/// An APNG of [frames] frames with [chunks] inserted after its IHDR.
Uint8List apngWith(int frames, List<List<int>> chunks) {
  final png = img.encodePng(animationOf(frames));
  const ihdrEnd = 8 + 4 + 4 + 13 + 4;
  final out = BytesBuilder()..add(png.sublist(0, ihdrEnd));
  chunks.forEach(out.add);
  return (out..add(png.sublist(ihdrEnd))).takeBytes();
}

/// An animated WebP of [frames] frames with a chunk of [type] and [data]
/// after its RIFF header.
Uint8List webpWith(int frames, String type, List<int> data) {
  final webp = img.encodeWebP(animationOf(frames));
  final out =
      (BytesBuilder()
            ..add(webp.sublist(0, 12))
            ..add(type.codeUnits)
            ..add(
              (ByteData(
                4,
              )..setUint32(0, data.length, Endian.little)).buffer.asUint8List(),
            )
            ..add(data)
            ..add(data.length.isOdd ? const [0] : const <int>[])
            ..add(webp.sublist(12)))
          .takeBytes();
  ByteData.sublistView(out).setUint32(4, out.length - 8, Endian.little);
  return out;
}

/// A JPEG of 8 x 8 with an APP1 segment of [exif] after its SOI.
Uint8List jpegWithExif(List<int> exif) {
  final jpeg = img.encodeJpg(img.Image(width: 8, height: 8));
  final length = 2 + 6 + exif.length;
  return (BytesBuilder()
        ..add(const [0xff, 0xd8, 0xff, 0xe1])
        ..add([length >> 8, length & 0xff])
        ..add('Exif'.codeUnits)
        ..add(const [0, 0])
        ..add(exif)
        ..add(jpeg.sublist(2)))
      .takeBytes();
}

Uint8List png(int width, int height) {
  final image = img.Image(width: width, height: height);
  img.fill(image, color: img.ColorRgb8(30, 120, 200));
  return img.encodePng(image);
}

/// An animated GIF of [frames] frames of [width] x [height].
Uint8List gif(int width, int height, int frames) {
  final animation = img.Image(width: width, height: height);
  for (var i = 1; i < frames; i++) {
    animation.addFrame(img.Image(width: width, height: height));
  }
  return img.encodeGif(animation);
}

(int, int) sizeOf(Uint8List bytes) {
  final image = img.decodeImage(bytes)!;
  return (image.width, image.height);
}

const Map<String, List<Object?>> toWidth100 = {
  'width': [100],
};

void main() {
  tearDownAll(Concurrency.shutdown);

  group('pixel limit', () {
    test('an image declaring more pixels than the limit is refused from its '
        'header', () {
      // 16 000 x 16 000 RGBA: under package:image's own limit of 2^28
      // pixels, 1 GB once decoded. The file holds no pixel data; the
      // check reads only the header.
      expect(
        () => convertImageSync(pngHeader(16000, 16000), toWidth100),
        throwsA(
          isA<ImageTooLargeException>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('16000 x 16000'),
              contains('MEDIA_MAX_IMAGE_PIXELS'),
            ),
          ),
        ),
      );
    });

    test('the limit is width x height, and an image at it converts', () {
      final image = png(300, 200);
      expect(
        () => convertImageSync(image, toWidth100, maxPixels: 59999),
        throwsA(isA<ImageTooLargeException>()),
      );
      expect(sizeOf(convertImageSync(image, toWidth100, maxPixels: 60000)), (
        100,
        67,
      ));
    });

    test('an ImageTooLargeException is an ImageConversionException', () {
      expect(
        () => convertImageSync(png(20, 20), toWidth100, maxPixels: 10),
        throwsA(isA<ImageConversionException>()),
      );
    });

    test('a normal image still converts, here and on a worker', () async {
      final photo = img.encodeJpg(img.Image(width: 600, height: 400));
      expect(sizeOf(convertImageSync(photo, toWidth100)), (100, 67));
      expect(sizeOf(await convertImage(photo, toWidth100)), (100, 67));
      expect(sizeOf(await convertImage(png(600, 400), toWidth100)), (100, 67));
    });

    test('content the media library does not convert is refused before it '
        'is read', () {
      // TGA, like EXR, PSD, ICO, PNM and PVR, is decoded by package:image
      // but is not one of the formats conversions take.
      final tga = img.encodeTga(img.Image(width: 10, height: 10));
      expect(img.findDecoderForData(tga), isA<img.TgaDecoder>());
      expect(
        () => convertImageSync(tga, toWidth100),
        throwsA(
          isA<ImageConversionException>().having(
            (e) => e.message,
            'message',
            'The file is not a known image.',
          ),
        ),
      );
    });
  });

  group('decoded size', () {
    test('at the default limit, a pixel counts the memory it decodes to', () {
      // 6 300 x 6 300 is 39.7 million pixels, under the limit as 8-bit
      // RGBA. Each file is a header and an empty LZW strip, a few hundred
      // bytes; package:image decodes the float64 one to 4.7 GiB.
      final images = {
        'float64': tiffOf(6300, 6300, bits: 64, sampleFormat: 3),
        'float32': tiffOf(6300, 6300, bits: 32, sampleFormat: 3),
        'uint32': tiffOf(6300, 6300, bits: 32),
        '16-bit PNG': pngHeader(6300, 6300, bits: 16),
      };
      for (final MapEntry(key: name, value: bytes) in images.entries) {
        expect(
          () => convertImageSync(bytes, toWidth100),
          throwsA(
            isA<ImageTooLargeException>().having(
              (e) => e.message,
              'message',
              allOf(
                contains('6300 x 6300'),
                contains('8-bit RGBA'),
                contains('MEDIA_MAX_IMAGE_PIXELS'),
              ),
            ),
          ),
          reason: name,
        );
      }
    });

    test('a 16-bit PNG counts twice, or one and a half times without '
        'alpha', () {
      final rgba = png16(100, 100);
      expect(
        () => convertImageSync(rgba, toWidth100, maxPixels: 19999),
        throwsA(isA<ImageTooLargeException>()),
      );
      expect(sizeOf(convertImageSync(rgba, toWidth100, maxPixels: 20000)), (
        100,
        100,
      ));
      final rgb = png16(100, 100, numChannels: 3);
      expect(
        () => convertImageSync(rgb, toWidth100, maxPixels: 14999),
        throwsA(isA<ImageTooLargeException>()),
      );
      expect(sizeOf(convertImageSync(rgb, toWidth100, maxPixels: 15000)), (
        100,
        100,
      ));
    });

    test('a pixel of fewer than 4 bytes still counts as one', () {
      final grey = img.encodePng(
        img.Image(width: 100, height: 100, numChannels: 1),
      );
      expect(
        () => convertImageSync(grey, toWidth100, maxPixels: 9999),
        throwsA(isA<ImageTooLargeException>()),
      );
      expect(sizeOf(convertImageSync(grey, toWidth100, maxPixels: 10000)), (
        100,
        100,
      ));
    });

    test('TIFF samples of 32 bits count four times, of float64 32 times', () {
      // package:image allocates four doubles for each float64 sample.
      for (final (bytes, counted) in [
        (tiffOf(100, 100, bits: 32, sampleFormat: 3), 40000),
        (tiffOf(100, 100, bits: 32), 40000),
        (tiffOf(100, 100, bits: 16), 20000),
        (tiffOf(100, 100, bits: 64, sampleFormat: 3), 320000),
        (tiffOf(100, 100, bits: 8), 10000),
      ]) {
        expect(
          () => convertImageSync(bytes, toWidth100, maxPixels: counted - 1),
          throwsA(isA<ImageTooLargeException>()),
          reason: '$counted',
        );
        expect(
          sizeOf(convertImageSync(bytes, toWidth100, maxPixels: counted)),
          (100, 100),
          reason: '$counted',
        );
      }
    });

    test('a TIFF tile counts the memory of its buffer', () {
      // A 16 x 16 page in one LZW tile of 112 x 112 pixels of four 32-bit
      // samples: a buffer of 16 bytes a pixel, as much as 50 176 pixels of
      // 8-bit RGBA.
      Uint8List tiled(int tile) => tiffPage(
        {
          256: 16, // ImageWidth
          257: 16, // ImageLength
          258: 32, // BitsPerSample
          259: 5, // Compression: LZW
          262: 2, // PhotometricInterpretation: RGB
          277: 4, // SamplesPerPixel
          322: tile, // TileWidth
          323: tile, // TileLength
        },
        const [0x80, 0x40, 0x40],
        offsetsTag: 324,
        countsTag: 325,
      );
      expect(
        () => convertImageSync(tiled(112), toWidth100, maxPixels: 50000),
        throwsA(
          isA<ImageTooLargeException>().having(
            (e) => e.message,
            'message',
            contains('112 x 112'),
          ),
        ),
      );
      expect(
        sizeOf(convertImageSync(tiled(112), toWidth100, maxPixels: 50176)),
        (100, 100),
      );
      // 6 304 x 6 304, 636 MB of buffer for a 16 x 16 page.
      expect(
        () => convertImageSync(tiled(6304), toWidth100),
        throwsA(isA<ImageTooLargeException>()),
      );
    });

    test('sizes past package:image\'s own limit of 2^28 pixels are refused '
        'as too large', () {
      for (final bytes in [
        pngHeader(100000, 100000),
        gifHeader(65535, 65535),
      ]) {
        expect(
          () => convertImageSync(bytes, toWidth100),
          throwsA(
            isA<ImageTooLargeException>().having(
              (e) => e.message,
              'message',
              allOf(
                contains('MEDIA_MAX_IMAGE_PIXELS'),
                isNot(contains('268435456')),
              ),
            ),
          ),
        );
      }
    });

    test('EXIF rotation is still applied', () {
      // A TIFF keeps its Orientation tag in the decoded image (a JPEG is
      // turned by package:image's decoder itself).
      Uint8List photo(int? orientation) => tiffPage({
        256: 40, // ImageWidth
        257: 20, // ImageLength
        258: 8, // BitsPerSample
        259: 1, // Compression: none
        262: 2, // PhotometricInterpretation: RGB
        277: 3, // SamplesPerPixel
        278: 20, // RowsPerStrip
        274: ?orientation, // Orientation
      }, Uint8List(40 * 20 * 3));

      for (final (orientation, size) in [
        (6, (20, 40)),
        (8, (20, 40)),
        (3, (40, 20)),
        (1, (40, 20)),
        (null, (40, 20)),
      ]) {
        expect(
          sizeOf(convertImageSync(photo(orientation), const {})),
          size,
          reason: '$orientation',
        );
      }
    });

    test('an animated WebP canvas past package:image\'s own limit of 2^28 '
        'pixels is refused as too large', () {
      final webp = img.encodeWebP(animationOf(2));
      // VP8X: flags and 3 reserved bytes, then the canvas width and height
      // less one, 24 bits each.
      final vp8x = String.fromCharCodes(webp).indexOf('VP8X');
      final data = ByteData.sublistView(webp);
      for (final at in [vp8x + 12, vp8x + 15]) {
        data
          ..setUint8(at, 19999 & 0xff)
          ..setUint8(at + 1, (19999 >> 8) & 0xff)
          ..setUint8(at + 2, 19999 >> 16);
      }
      expect(
        () => convertImageSync(webp, toWidth100),
        throwsA(
          isA<ImageTooLargeException>().having(
            (e) => e.message,
            'message',
            contains('20000 x 20000'),
          ),
        ),
      );
    });

    test('what package:image throws for a damaged file is an '
        'ImageConversionException', () {
      final damaged = pngHeader(10, 10);
      damaged[29] ^= 0xff; // the CRC of IHDR
      expect(
        () => convertImageSync(damaged, toWidth100),
        throwsA(
          isA<ImageConversionException>()
              .having((e) => e.message, 'message', contains('checksum'))
              .having((e) => e, 'type', isNot(isA<ImageTooLargeException>())),
        ),
      );
    });

    test('an EXR is refused before its header is read', () {
      // EXR decodes its pixels while its header is read, so even reading
      // it is refused. This header makes package:image throw.
      final exr = Uint8List.fromList(const [
        0x76,
        0x2f,
        0x31,
        0x01,
        2,
        0,
        0,
        0,
        0,
      ]);
      expect(img.findDecoderForData(exr), isA<img.ExrDecoder>());
      expect(
        () => img.ExrDecoder().startDecode(exr),
        throwsA(isA<img.ImageException>()),
      );
      expect(
        () => convertImageSync(exr, toWidth100),
        throwsA(
          isA<ImageConversionException>().having(
            (e) => e.message,
            'message',
            'The file is not a known image.',
          ),
        ),
      );
    });
  });

  group('metadata', () {
    Matcher refused(String words) => throwsA(
      isA<ImageTooLargeException>().having(
        (e) => e.message,
        'message',
        contains(words),
      ),
    );

    test('TIFF directories that share their tag values are refused before '
        'package:image reads them', () {
      // 50 directories of 17 RATIONAL tags, each pointing at the same
      // 2 KB: 1.7 MB of values in a file of 12 KB.
      final tiff = sharedTiff(50, 2048);
      expect(tiff.length, lessThan(13000));
      expect(() => convertImageSync(tiff, toWidth100), refused('share'));
    });

    test('a TIFF of more pages than MEDIA_MAX_IMAGE_FRAMES is refused '
        'before its pages are read', () {
      final pages = tiff([(10, 10), (10, 10), (10, 10)]);
      expect(
        () => convertImageSync(pages, toWidth100, maxFrames: 2),
        refused('more than 2 pages'),
      );
      expect(convertImageSync(pages, toWidth100, maxFrames: 3), isNotEmpty);
    });

    test('EXIF directories that share their values are refused, in a JPEG '
        'and in a WebP', () {
      // 64 directories of 4 tags pointing at the same 1 KB: 262 KB of
      // values in a block of 4 KB.
      final exif = sharedTiff(64, 1024, tags: const [270, 271, 272, 305]);
      expect(
        () => convertImageSync(jpegWithExif(exif), toWidth100),
        refused('share'),
      );
      expect(
        () => convertImageSync(webpWith(2, 'EXIF', exif), toWidth100),
        refused('share'),
      );
    });

    test('more than 65 536 directory entries are refused, those of a '
        "WebP's EXIF counted for each frame", () {
      // Two pages of 1 x 1 with 33 000 entries each.
      final dense = tiffDense(2, 33000);
      expect(() => convertImageSync(dense, toWidth100), refused('entries'));
      expect(convertImageSync(tiffDense(2, 30000), toWidth100), isNotEmpty);
      // 100 frames that each parse an EXIF of 700 entries.
      final exif = tiffDense(1, 700);
      expect(
        () => convertImageSync(webpWith(100, 'EXIF', exif), toWidth100),
        refused('entries'),
      );
      expect(
        convertImageSync(webpWith(90, 'EXIF', exif), toWidth100),
        isNotEmpty,
      );
    });

    test('text and ICC profiles kept for every frame of an APNG count '
        'against 16 MiB', () {
      // 300 frames that each keep 1 000 text entries.
      final text = apngWith(300, [
        for (var i = 0; i < 1000; i++)
          pngChunk('tEXt', [...'k$i'.codeUnits, 0]),
      ]);
      expect(() => convertImageSync(text, toWidth100), refused('metadata'));
      // 20 frames that each keep an ICC profile of 1 MiB.
      final icc = apngWith(20, [
        pngChunk('iCCP', [...'icc'.codeUnits, 0, 0, ...Uint8List(1 << 20)]),
      ]);
      expect(() => convertImageSync(icc, toWidth100), refused('metadata'));
    });

    test("a WebP's EXIF counts its rational values as 64 bytes against "
        '16 MiB', () {
      // 300 000 rationals: 2.4 MB, counted as 19.2 MB.
      final rationals = sharedTiff(1, 2400000, tags: const [282]);
      expect(
        () => convertImageSync(webpWith(1, 'EXIF', rationals), toWidth100),
        refused('metadata'),
      );
      final fewer = sharedTiff(1, 1600000, tags: const [282]);
      expect(
        convertImageSync(webpWith(1, 'EXIF', fewer), toWidth100),
        isNotEmpty,
      );
      // 150 000 of them, 9.6 MB counted so, kept with each of two frames.
      final half = sharedTiff(1, 1200000, tags: const [282]);
      expect(
        () => convertImageSync(webpWith(2, 'EXIF', half), toWidth100),
        refused('metadata'),
      );
      expect(
        convertImageSync(webpWith(1, 'EXIF', half), toWidth100),
        isNotEmpty,
      );
    });

    test("a TIFF's EXIF directory counts its rational values as 64 bytes "
        'against 16 MiB', () {
      // A 1 x 1 page whose EXIF directory holds [count] RATIONAL values.
      Uint8List withRationals(int count) {
        // The page's directory has 10 entries: the data starts at 134,
        // the EXIF directory at 136, its values at 154.
        final exif = ByteData(18 + 8 * count)
          ..setUint16(0, 1, Endian.little)
          ..setUint16(2, 282, Endian.little)
          ..setUint16(4, 5, Endian.little)
          ..setUint32(6, count, Endian.little)
          ..setUint32(10, 154, Endian.little);
        for (var i = 0; i < count; i++) {
          exif
            ..setUint32(18 + 8 * i, 1, Endian.little)
            ..setUint32(22 + 8 * i, 1, Endian.little);
        }
        final tiff = tiffPage(
          {256: 1, 257: 1, 258: 8, 259: 1, 262: 1, 278: 1, 279: 1, 0x8769: 136},
          [0, 0, ...exif.buffer.asUint8List()],
          countsTag: 0x9999,
        );
        expect(ByteData.sublistView(tiff).getUint16(8, Endian.little), 10);
        return tiff;
      }

      // 300 000 rationals: 2.4 MB, counted as 19.2 MB.
      expect(
        () => convertImageSync(withRationals(300000), toWidth100),
        refused('metadata'),
      );
      expect(convertImageSync(withRationals(200000), toWidth100), isNotEmpty);
    });

    test('an ICC profile kept for every frame of a WebP counts against '
        '16 MiB', () {
      final icc = webpWith(20, 'ICCP', Uint8List(1 << 20));
      expect(() => convertImageSync(icc, toWidth100), refused('metadata'));
      expect(
        convertImageSync(webpWith(2, 'ICCP', Uint8List(1 << 20)), toWidth100),
        isNotEmpty,
      );
    });

    test('the metadata of a camera photo is converted, and EXIF and ICC '
        'profiles are carried into a JPEG', () {
      final photo = img.Image(width: 400, height: 300);
      photo.exif.imageIfd['Make'] = img.IfdValueAscii('Camera');
      photo.exif.gpsIfd['GPSLatitudeRef'] = img.IfdValueAscii('S');
      photo.iccProfile = img.IccProfile(
        'icc',
        img.IccProfileCompression.none,
        Uint8List(600 * 1024),
      );
      final converted = img.decodeJpg(
        convertImageSync(img.encodeJpg(photo), toWidth100),
      )!;
      expect(converted.exif.imageIfd['Make'].toString(), 'Camera');
      expect(converted.exif.gpsIfd.isEmpty, isFalse);
      expect(converted.iccProfile!.data.length, 600 * 1024);
      // 100 frames of an APNG with an sRGB-sized profile of 3 KB.
      final animation = animationOf(100)
        ..iccProfile = img.IccProfile(
          'icc',
          img.IccProfileCompression.none,
          Uint8List(3000),
        );
      expect(
        convertImageSync(img.encodePng(animation), toWidth100),
        isNotEmpty,
      );
    });
  });

  group('the size a conversion makes', () {
    Matcher refusedAt(String size) => throwsA(
      isA<ImageTooLargeException>().having(
        (e) => e.message,
        'message',
        allOf(contains(size), contains('MEDIA_MAX_IMAGE_PIXELS')),
      ),
    );

    /// A grey PNG of 1 x 40 000 pixels, a few hundred bytes.
    Uint8List tall() =>
        img.encodePng(img.Image(width: 1, height: 40000, numChannels: 1));

    test('a 1 x 40 000 PNG resized to a width of 100 is refused before '
        '100 x 4 000 000 pixels are made', () {
      final bytes = tall();
      expect(bytes.length, lessThan(200));
      final watch = Stopwatch()..start();
      expect(
        () => convertImageSync(bytes, toWidth100),
        refusedAt('100 x 4000000 pixels'),
      );
      expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
      // Fit.crop makes the same image on its way to 100 x 100.
      expect(
        () => convertImageSync(bytes, const {
          'fit': ['crop', 100, 100],
        }),
        refusedAt('100 x 4000000 pixels'),
      );
      // Fit.max does not upsize: 1 x 100.
      expect(
        sizeOf(
          convertImageSync(bytes, const {
            'fit': ['max', 100, 100],
          }),
        ),
        (1, 100),
      );
    });

    test('a 4000 x 3000 photo converts to a width of 100 and with '
        'fit(Fit.max, 100, 100)', () {
      final photo = img.encodeJpg(img.Image(width: 4000, height: 3000));
      expect(sizeOf(convertImageSync(photo, toWidth100)), (100, 75));
      expect(
        sizeOf(
          convertImageSync(photo, const {
            'fit': ['max', 100, 100],
          }),
        ),
        (100, 75),
      );
    });

    test('a size below 1 is refused as an ImageConversionException', () {
      final image = img.encodePng(img.Image(width: 100, height: 100));
      for (final manipulations in <Map<String, List<Object?>>>[
        {
          'width': [0],
        },
        {
          'width': [-5],
        },
        {
          'height': [0],
        },
        {
          'fit': ['stretch', 0, 8000],
        },
        {
          'fit': ['stretch', -1, 8000],
        },
        {
          'fit': ['contain', 0, 8000],
        },
        {
          'fit': ['max', 8000, 0],
        },
        {
          'fit': ['crop', 0, 10],
        },
        {
          'crop': [-5, 10, 'center'],
        },
        {
          'crop': [10, 0, 'center'],
        },
      ]) {
        final watch = Stopwatch()..start();
        expect(
          () => convertImageSync(image, manipulations, maxPixels: 1000000),
          throwsA(
            isA<ImageConversionException>()
                .having((e) => e.message, 'message', contains('at least 1'))
                .having((e) => e, 'type', isNot(isA<ImageTooLargeException>())),
          ),
          reason: '$manipulations',
        );
        expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
      }
      // A side fit() leaves out is the image's own.
      expect(
        sizeOf(
          convertImageSync(image, const {
            'fit': ['max', null, 50],
          }),
        ),
        (50, 50),
      );
    });

    test('every frame resized counts', () {
      // Three frames of 10 x 10 resized to 200 x 200: 120 000 pixels.
      final animation = gif(10, 10, 3);
      const to200 = {
        'width': [200],
      };
      expect(
        () => convertImageSync(animation, to200, maxPixels: 119999),
        refusedAt('200 x 200 pixels in 3 frames'),
      );
      expect(sizeOf(convertImageSync(animation, to200, maxPixels: 120000)), (
        200,
        200,
      ));
    });

    test('a resized pixel counts its bytes over 4, as the decoded one', () {
      // 16-bit RGBA, 8 bytes a pixel: 100 x 100 counts as 20 000.
      final deep = png16(10, 10);
      expect(
        () => convertImageSync(deep, toWidth100, maxPixels: 19999),
        refusedAt('100 x 100 pixels'),
      );
      expect(sizeOf(convertImageSync(deep, toWidth100, maxPixels: 20000)), (
        100,
        100,
      ));
    });

    test('a canvas is one frame of 8-bit RGBA', () {
      // Fit.fill puts the image on a white canvas of 300 x 300: 90 000
      // pixels, whatever the image's samples or frames.
      const fill = {
        'fit': ['fill', 300, 300],
      };
      for (final bytes in [png16(10, 10), gif(10, 10, 3)]) {
        expect(
          () => convertImageSync(bytes, fill, maxPixels: 89999),
          refusedAt('300 x 300 pixels'),
        );
        expect(sizeOf(convertImageSync(bytes, fill, maxPixels: 90000)), (
          300,
          300,
        ));
      }
    });
  });

  group('frames and pages', () {
    test('the pages of a TIFF add up, whatever the size of the first', () {
      // 10 x 10, then 8 000 x 6 000: 48 million pixels in all.
      final pages = tiff([(10, 10), (8000, 6000)]);
      final info = img.findDecoderForData(pages)!.startDecode(pages)!;
      expect((info.width, info.height, info.numFrames), (10, 10, 2));
      expect(
        () => convertImageSync(pages, toWidth100),
        throwsA(isA<ImageTooLargeException>()),
      );
      final small = tiff([(10, 10), (20, 10)]);
      expect(
        () => convertImageSync(small, toWidth100, maxPixels: 299),
        throwsA(isA<ImageTooLargeException>()),
      );
      expect(sizeOf(convertImageSync(tiff([(10, 10)]), toWidth100)), (
        100,
        100,
      ));
    });

    test('every frame counts against the pixel limit', () {
      // Three frames of 100 x 100: 30 000 pixels once decoded.
      final animation = gif(100, 100, 3);
      expect(
        () => convertImageSync(animation, toWidth100, maxPixels: 29999),
        throwsA(isA<ImageTooLargeException>()),
      );
      expect(
        sizeOf(convertImageSync(animation, toWidth100, maxPixels: 30000)),
        (100, 100),
      );
    });

    test('a TIFF tile larger than the limit is refused, whatever the size '
        'of its page', () {
      // A 16 x 16 page in one LZW tile of 16 384 x 16 368 RGBA: under
      // package:image's own limit of 2^28 pixels, a 1 GiB tile buffer.
      final tiled = tiffPage(
        {
          256: 16, // ImageWidth
          257: 16, // ImageLength
          258: 8, // BitsPerSample
          259: 5, // Compression: LZW
          262: 2, // PhotometricInterpretation: RGB
          277: 4, // SamplesPerPixel
          317: 2, // Predictor: horizontal differencing
          322: 16384, // TileWidth
          323: 16368, // TileLength
          338: 2, // ExtraSamples: alpha
        },
        const [0x80, 0x40, 0x40], // LZW: clear, end of information
        offsetsTag: 324,
        countsTag: 325,
      );
      expect(
        () => convertImageSync(tiled, toWidth100),
        throwsA(
          isA<ImageTooLargeException>().having(
            (e) => e.message,
            'message',
            contains('16384 x 16368'),
          ),
        ),
      );
    });

    test('samples beyond four a pixel count against the limit', () {
      // 100 x 100 pixels of 16 samples: the memory of 40 000 pixels.
      final samples = tiffPage({
        256: 100, // ImageWidth
        257: 100, // ImageLength
        258: 8, // BitsPerSample
        259: 1, // Compression: none
        262: 1, // PhotometricInterpretation: BlackIsZero
        277: 16, // SamplesPerPixel
        278: 100, // RowsPerStrip
      }, Uint8List(100 * 100 * 16));
      expect(
        () => convertImageSync(samples, toWidth100, maxPixels: 39999),
        throwsA(isA<ImageTooLargeException>()),
      );
      expect(sizeOf(convertImageSync(samples, toWidth100, maxPixels: 40000)), (
        100,
        100,
      ));
    });

    test('an animation with more frames than the limit is refused', () {
      final animation = gif(10, 10, 3);
      expect(
        () => convertImageSync(animation, toWidth100, maxFrames: 2),
        throwsA(
          isA<ImageTooLargeException>().having(
            (e) => e.message,
            'message',
            contains('MEDIA_MAX_IMAGE_FRAMES'),
          ),
        ),
      );
      expect(convertImageSync(animation, toWidth100, maxFrames: 3), isNotEmpty);
    });
  });

  group('concurrency', () {
    /// Runs [count] conversions at once with [maxConcurrent], and returns
    /// the most that were converting at the same time.
    Future<int> peak(int count, int maxConcurrent) async {
      // Large enough that each conversion takes a while on a worker.
      final photo = img.encodeJpg(img.Image(width: 2000, height: 1500));
      var most = 0;
      final sampler = Timer.periodic(const Duration(milliseconds: 1), (_) {
        if (activeImageConversions > most) {
          most = activeImageConversions;
        }
      });
      try {
        final results = await Future.wait([
          for (var i = 0; i < count; i++)
            convertImage(photo, toWidth100, maxConcurrent: maxConcurrent),
        ]);
        for (final result in results) {
          expect(sizeOf(result), (100, 75));
        }
      } finally {
        sampler.cancel();
      }
      expect(activeImageConversions, 0);
      return most;
    }

    test('simultaneous conversions never exceed the bound', () async {
      expect(await peak(8, 2), 2);
    });

    test('a bound of 1 runs them one after the other', () async {
      expect(await peak(4, 1), 1);
    });

    test('a refused conversion gives its place back', () async {
      await expectLater(
        convertImage(png(20, 20), toWidth100, maxPixels: 10, maxConcurrent: 1),
        throwsA(isA<ImageTooLargeException>()),
      );
      await expectLater(
        convertImage(Uint8List(3), toWidth100, maxConcurrent: 1),
        throwsA(isA<ImageConversionException>()),
      );
      expect(activeImageConversions, 0);
      expect(
        sizeOf(await convertImage(png(200, 100), toWidth100, maxConcurrent: 1)),
        (100, 50),
      );
    });

    test('the limits are at least 1', () async {
      final image = png(20, 20);
      await expectLater(
        convertImage(image, toWidth100, maxConcurrent: 0),
        throwsA(isA<RangeError>()),
      );
      expect(
        () => convertImageSync(image, toWidth100, maxPixels: 0),
        throwsA(isA<RangeError>()),
      );
      expect(
        () => convertImageSync(image, toWidth100, maxFrames: 0),
        throwsA(isA<RangeError>()),
      );
    });
  });
}
