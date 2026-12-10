import 'dart:io' show ZLibCodec;
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:daravel_medialibrary/daravel_medialibrary.dart';
import 'package:daravel_medialibrary/src/image_checks.dart';
import 'package:image/image.dart' as img;
import 'package:test/test.dart';

import 'conversion_limits_test.dart' show crc32, pngHeader;

/// A little-endian TIFF of one page with [tags] (tag: type 3 SHORT, 4
/// LONG, 5 RATIONAL or 10 SRATIONAL, each value over 1, and values) and
/// [data] in
/// [strips] strips of equal length.
Uint8List tiffTags(
  Map<int, (int, List<int>)> tags,
  List<int> data, {
  int strips = 1,
}) {
  final stripLength = data.length ~/ strips;
  final all = {
    ...tags,
    273: (4, List.filled(strips, 0)), // StripOffsets, set below
    279: (4, List.filled(strips, stripLength)), // StripByteCounts
  };
  final keys = all.keys.toList()..sort();
  final ifdSize = 2 + keys.length * 12 + 4;
  int bytesOf(int type) => switch (type) {
    3 => 2,
    5 || 10 => 8,
    _ => 4,
  };
  int sizeOf(int tag) => all[tag]!.$2.length * bytesOf(all[tag]!.$1);
  final dataAt =
      8 +
      ifdSize +
      keys.map(sizeOf).where((size) => size > 4).fold<int>(0, (s, n) => s + n);
  all[273] = (4, [for (var i = 0; i < strips; i++) dataAt + i * stripLength]);
  final ifd = ByteData(ifdSize)..setUint16(0, keys.length, Endian.little);
  final values = BytesBuilder();
  var outside = 8 + ifdSize;
  var at = 2;
  for (final tag in keys) {
    final (type, list) = all[tag]!;
    final size = bytesOf(type);
    final bytes = ByteData(list.length * size);
    for (final (i, v) in list.indexed) {
      switch (type) {
        case 3:
          bytes.setUint16(i * size, v, Endian.little);
        case 5 || 10:
          bytes
            ..setUint32(i * size, v, Endian.little)
            ..setUint32(i * size + 4, 1, Endian.little);
        default:
          bytes.setUint32(i * size, v, Endian.little);
      }
    }
    ifd
      ..setUint16(at, tag, Endian.little)
      ..setUint16(at + 2, type, Endian.little)
      ..setUint32(at + 4, list.length, Endian.little);
    if (bytes.lengthInBytes > 4) {
      ifd.setUint32(at + 8, outside, Endian.little);
      values.add(bytes.buffer.asUint8List());
      outside += bytes.lengthInBytes;
    } else {
      for (var i = 0; i < bytes.lengthInBytes; i++) {
        ifd.setUint8(at + 8 + i, bytes.getUint8(i));
      }
    }
    at += 12;
  }
  return (BytesBuilder()
        ..add(const [0x49, 0x49, 42, 0, 8, 0, 0, 0])
        ..add(ifd.buffer.asUint8List())
        ..add(values.takeBytes())
        ..add(data))
      .takeBytes();
}

/// A TIFF page of [width] x [height] (8 x 8 by default) of [samples]
/// samples of [bits] bits, of [sampleFormat] and [photometric], in
/// strips of [rowsPerStrip] rows, with a ColorMap of [colorMap] entries.
Uint8List tiffVariant({
  required int bits,
  int samples = 1,
  int sampleFormat = 1,
  int photometric = 1,
  int width = 8,
  int height = 8,
  int? rowsPerStrip,
  int colorMap = 0,
}) {
  final bytesPerSample = (bits + 7) ~/ 8;
  final rows = rowsPerStrip ?? height;
  return tiffTags(strips: height ~/ rows, {
    256: (4, [width]),
    257: (4, [height]),
    258: (3, [bits]),
    259: (3, [1]), // no compression
    262: (3, [photometric]),
    277: (3, [samples]),
    278: (4, [rows]),
    339: (3, [sampleFormat]),
    if (colorMap > 0) 320: (3, List.filled(3 * colorMap, 0)),
  }, Uint8List(width * height * samples * bytesPerSample));
}

/// A PNG of [width] x [height] (8 x 8) of [colorType] and [bits], with a
/// tRNS chunk of [transparency] when given, and zero pixel data.
Uint8List pngVariant({
  required int bits,
  required int colorType,
  List<int>? transparency,
  int width = 8,
  int height = 8,
}) {
  final channels = switch (colorType) {
    0 || 3 => 1,
    2 => 3,
    4 => 2,
    _ => 4,
  };
  final row = 1 + (width * channels * bits + 7) ~/ 8;
  final out = BytesBuilder()..add(const [137, 80, 78, 71, 13, 10, 26, 10]);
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
  if (colorType == 3) {
    chunk('PLTE', List.filled(3 * 4, 0));
  }
  if (transparency != null) {
    chunk('tRNS', transparency);
  }
  chunk('IDAT', ZLibCodec().encode(Uint8List(row * height)));
  chunk('IEND', const []);
  return out.takeBytes();
}

/// What package:image allocates for the image in [bytes]: its pixels and
/// palette.
int allocated(Uint8List bytes) {
  final image = img.decodeImage(bytes)!;
  return image.data!.lengthInBytes + (image.palette?.lengthInBytes ?? 0);
}

void main() {
  group('the weights are what package:image allocates', () {
    test('TIFF pages', () {
      // bits, samples, sample format, photometric, color map entries
      for (final (bits, samples, format, photometric, colors) in [
        (8, 1, 1, 1, 0), // grey
        (8, 3, 1, 2, 0), // RGB
        (16, 3, 1, 2, 0),
        (16, 4, 1, 2, 0),
        (32, 4, 1, 2, 0),
        (32, 4, 3, 2, 0), // float32
        (16, 4, 3, 2, 0), // float16
        (64, 4, 3, 2, 0), // float64: four doubles a sample
        (64, 1, 3, 1, 0),
        (16, 3, 2, 2, 0), // int16
        (8, 3, 2, 2, 0), // int8
        (16, 4, 1, 5, 0), // CMYK: three channels
        (16, 5, 1, 5, 0), // CMYK and alpha: four
        (8, 1, 1, 3, 256), // palette: one index, 256 colors
        (16, 1, 1, 3, 65536), // 16-bit palette: 65 536 colors
        (32, 1, 1, 3, 3), // a 32-bit palette page gets three channels
        (32, 1, 3, 3, 3),
        (64, 1, 3, 3, 3),
        (8, 16, 1, 1, 0), // 16 samples
      ]) {
        final bytes = tiffVariant(
          bits: bits,
          samples: samples,
          sampleFormat: format,
          photometric: photometric,
          colorMap: colors,
        );
        final info = img.TiffDecoder().startDecode(bytes)!;
        final page = info.images.single;
        final int expected;
        if (photometric == 3 && bits >= 32) {
          // TiffImage.decode allocates the image as below, then throws: it
          // has no palette to fill.
          expect(
            () => img.decodeImage(bytes),
            throwsA(isA<img.ImageException>()),
          );
          final imageFormat = format == 3
              ? (bits == 32 ? img.Format.float32 : img.Format.float64)
              : img.Format.uint32;
          final image = img.Image(
            width: 8,
            height: 8,
            format: imageFormat,
            numChannels: 3,
            withPalette: true,
            paletteFormat: imageFormat,
          );
          expected =
              image.data!.lengthInBytes + (image.palette?.lengthInBytes ?? 0);
        } else {
          expected = allocated(bytes);
        }
        final pixels = tiffPixelBytes(page) * 64;
        // tiffPageCount counts a pixel of fewer than 4 bytes as 4.
        final palette = tiffPageCount(page) * 4 - math.max(64 * 4, pixels);
        expect(
          pixels + palette,
          expected,
          reason:
              '$bits bits, $samples samples, format $format, '
              'photometric $photometric',
        );
      }
    });

    test('PNG', () {
      for (final (bits, colorType, transparency) in [
        (8, 0, null), // grey
        (16, 0, null),
        (16, 0, [0, 0]), // 16-bit grey with tRNS: RGBA
        (8, 0, [0, 0]), // 8-bit grey with tRNS: a palette
        (8, 2, null), // RGB
        (16, 2, null),
        (8, 2, [0, 0, 0, 0, 0, 0]), // RGB with tRNS: RGBA
        (16, 2, [0, 0, 0, 0, 0, 0]),
        (8, 4, null), // grey and alpha
        (16, 4, null),
        (8, 6, null), // RGBA
        (16, 6, null),
        (8, 3, null), // palette
      ]) {
        final bytes = pngVariant(
          bits: bits,
          colorType: colorType,
          transparency: transparency,
        );
        final info = img.PngDecoder().startDecode(bytes)! as img.PngInfo;
        final image = img.decodePng(bytes)!;
        expect(
          pngPixelBytes(info) * 64,
          image.data!.lengthInBytes,
          reason: '$bits bits, color type $colorType, tRNS $transparency',
        );
      }
    });
  });

  group('the weights against the limit', () {
    void boundary(Uint8List bytes, int counted, String reason) {
      expect(
        () =>
            checkedImageDecoder(bytes, maxPixels: counted - 1, maxFrames: 1000),
        throwsA(isA<ImageTooLargeException>()),
        reason: reason,
      );
      expect(
        checkedImageDecoder(bytes, maxPixels: counted, maxFrames: 1000),
        isA<img.Decoder>(),
        reason: reason,
      );
    }

    test('a 16-bit PNG with tRNS gains an alpha channel', () {
      // 8 x 8 pixels of 8 bytes: 128 pixels of 8-bit RGBA.
      boundary(
        pngVariant(bits: 16, colorType: 2, transparency: List.filled(6, 0)),
        128,
        'RGB',
      );
      boundary(
        pngVariant(bits: 16, colorType: 0, transparency: const [0, 0]),
        128,
        'grey',
      );
      // Without tRNS: 6 bytes and 2 bytes a pixel.
      boundary(pngVariant(bits: 16, colorType: 2), 96, 'RGB without');
      boundary(pngVariant(bits: 16, colorType: 0), 64, 'grey without');
    });

    test('a TIFF in strips of one row counts its samples', () {
      for (final (bits, format, counted) in [
        (16, 1, 128), // 8 bytes a pixel
        (32, 1, 256),
        (32, 3, 256),
        (64, 3, 2048),
      ]) {
        boundary(
          tiffVariant(
            bits: bits,
            samples: 4,
            sampleFormat: format,
            photometric: 2,
            rowsPerStrip: 1,
          ),
          counted,
          '$bits bits, format $format',
        );
      }
    });

    test('CMYK and palette TIFF pages count their channels', () {
      // CMYK of 16 bits: three channels, 6 bytes; with alpha four, 8.
      boundary(
        tiffVariant(bits: 16, samples: 4, photometric: 5, rowsPerStrip: 1),
        96,
        'CMYK',
      );
      boundary(
        tiffVariant(bits: 16, samples: 5, photometric: 5, rowsPerStrip: 1),
        128,
        'CMYK and alpha',
      );
      // A 16-bit palette page: one index of 2 bytes a pixel (counted as
      // one), and 65 536 colors of three 16-bit channels.
      boundary(
        tiffVariant(bits: 16, photometric: 3, colorMap: 65536),
        64 + 65536 * 6 ~/ 4,
        '16-bit palette',
      );
      // 32 bits: three channels of 4 bytes, no palette.
      boundary(
        tiffVariant(bits: 32, photometric: 3, colorMap: 3),
        192,
        '32-bit palette',
      );
    });
  });

  test('the decoder returned is held to maxPixels', () {
    final images = {
      'jpg': img.encodeJpg(img.Image(width: 4, height: 4)),
      'png': img.encodePng(img.Image(width: 4, height: 4)),
      'gif': img.encodeGif(img.Image(width: 4, height: 4)),
      'bmp': img.encodeBmp(img.Image(width: 4, height: 4)),
      'tiff': img.encodeTiff(img.Image(width: 4, height: 4)),
      'webp': img.encodeWebP(img.Image(width: 4, height: 4)),
    };
    for (final MapEntry(key: name, value: bytes) in images.entries) {
      final decoder = checkedImageDecoder(bytes, maxPixels: 123, maxFrames: 1);
      final held = switch (decoder) {
        img.JpegDecoder(:final maxPixels) => maxPixels,
        img.PngDecoder(:final maxPixels) => maxPixels,
        img.GifDecoder(:final maxPixels) => maxPixels,
        img.BmpDecoder(:final maxPixels) => maxPixels,
        img.TiffDecoder(:final maxPixels) => maxPixels,
        img.WebPDecoder(:final maxPixels) => maxPixels,
        _ => null,
      };
      expect(held, 123, reason: name);
    }
  });

  test('metadata counted for each frame is held to the budget', () {
    // An APNG of 3 frames with one tEXt chunk of 10 bytes: 3 x (10 + 64).
    final animation = img.Image(width: 1, height: 1);
    animation
      ..addFrame(img.Image(width: 1, height: 1))
      ..addFrame(img.Image(width: 1, height: 1))
      ..addTextData({'k': '12345678'});
    final apng = img.encodePng(animation);
    expect(
      () => checkedImageDecoder(
        apng,
        maxPixels: 100,
        maxFrames: 10,
        metadataBudget: 3 * 74 - 1,
      ),
      throwsA(isA<ImageTooLargeException>()),
    );
    expect(
      checkedImageDecoder(
        apng,
        maxPixels: 100,
        maxFrames: 10,
        metadataBudget: 3 * 74,
      ),
      isA<img.PngDecoder>(),
    );
  });

  test('the directories and tag values of a TIFF are held to the budget', () {
    // Ten entries, and StripOffsets and StripByteCounts of 8 values each
    // (32 bytes apiece): 2 + 10 x 12 + 4 + 64 = 190 bytes.
    final bytes = tiffVariant(bits: 8, rowsPerStrip: 1);
    expect(
      () => checkedImageDecoder(
        bytes,
        maxPixels: 100,
        maxFrames: 1,
        metadataBudget: 189,
      ),
      throwsA(isA<ImageTooLargeException>()),
    );
    expect(
      checkedImageDecoder(
        bytes,
        maxPixels: 100,
        maxFrames: 1,
        metadataBudget: 190,
      ),
      isA<img.TiffDecoder>(),
    );
  });

  test('a rational value of a TIFF, signed or not, counts as 64 bytes '
      'against the budget', () {
    // Twelve entries (150 bytes), StripOffsets and StripByteCounts of 8
    // values (64 bytes), an XResolution of 100 rationals (100 x 64) and a
    // ShutterSpeedValue of 10 signed ones (10 x 64).
    final bytes = tiffTags(
      {
        256: (4, [8]),
        257: (4, [8]),
        258: (3, [8]),
        259: (3, [1]),
        262: (3, [1]),
        277: (3, [1]),
        278: (4, [1]),
        282: (5, List.filled(100, 72)),
        339: (3, [1]),
        37377: (10, List.filled(10, 1)),
      },
      Uint8List(64),
      strips: 8,
    );
    const counted = 150 + 64 + 100 * 64 + 10 * 64;
    expect(
      () => checkedImageDecoder(
        bytes,
        maxPixels: 100,
        maxFrames: 1,
        metadataBudget: counted - 1,
      ),
      throwsA(isA<ImageTooLargeException>()),
    );
    expect(
      checkedImageDecoder(
        bytes,
        maxPixels: 100,
        maxFrames: 1,
        metadataBudget: counted,
      ),
      isA<img.TiffDecoder>(),
    );
  });

  test('the directory entries of a TIFF are held to their limit', () {
    // Ten entries in one directory.
    final bytes = tiffVariant(bits: 8);
    expect(
      () => checkedImageDecoder(
        bytes,
        maxPixels: 100,
        maxFrames: 1,
        metadataEntries: 9,
      ),
      throwsA(isA<ImageTooLargeException>()),
    );
    expect(
      checkedImageDecoder(
        bytes,
        maxPixels: 100,
        maxFrames: 1,
        metadataEntries: 10,
      ),
      isA<img.TiffDecoder>(),
    );
  });

  test('an EXIF directory that is another directory reads its values '
      'again', () {
    // A page whose EXIF pointer (0x8769) leads back to its own directory,
    // at 8, with 100 KB of values (ExposureTime, LONG): package:image's
    // EXIF reader reads them twice. The same page without the pointer is
    // converted.
    Uint8List page({required bool loop}) => tiffTags({
      256: (4, [8]),
      257: (4, [8]),
      258: (3, [8]),
      259: (3, [1]),
      262: (3, [1]),
      277: (3, [1]),
      278: (4, [8]),
      33434: (4, List.filled(25000, 1)),
      if (loop) 0x8769: (4, [8]),
    }, Uint8List(64));
    expect(
      () => checkedImageDecoder(page(loop: true), maxPixels: 100, maxFrames: 1),
      throwsA(
        isA<ImageTooLargeException>().having(
          (e) => e.message,
          'message',
          contains('share'),
        ),
      ),
    );
    expect(
      checkedImageDecoder(page(loop: false), maxPixels: 100, maxFrames: 1),
      isA<img.TiffDecoder>(),
    );
  });

  test('greyscale and blur count the channels a palette image is converted '
      'to', () {
    // An 8 x 8 page of 16-bit palette indices resized to 1 000 x 1 000:
    // 2 bytes a pixel, counted as 1 000 000. greyscale converts it to three
    // 16-bit channels, 6 bytes: 1 500 000.
    final page = tiffVariant(bits: 16, photometric: 3, colorMap: 65536);
    const manipulations = {
      'width': [1000],
      'greyscale': <Object?>[],
    };
    expect(
      () => convertImageSync(page, manipulations, maxPixels: 1499999),
      throwsA(
        isA<ImageTooLargeException>().having(
          (e) => e.message,
          'message',
          contains('1000 x 1000 pixels'),
        ),
      ),
    );
    expect(
      convertImageSync(page, manipulations, maxPixels: 1500000),
      isNotEmpty,
    );
    // blur converts it the same way.
    const blurred = {
      'width': [1000],
      'blur': [2],
    };
    expect(
      () => convertImageSync(page, blurred, maxPixels: 1499999),
      throwsA(isA<ImageTooLargeException>()),
    );
    // Without either the indices stay: 1 000 000.
    expect(
      convertImageSync(page, const {
        'width': [1000],
      }, maxPixels: 1000000),
      isNotEmpty,
    );
  });

  test('the format is told from its signature', () {
    expect(imageFormatOf(pngHeader(1, 1)), img.ImageFormat.png);
    expect(imageFormatOf(Uint8List(3)), isNull);
  });
}
